"""Utility AI: response curves over blackboard inputs and a selector with hysteresis.

Sums of products are written as `fma`. The compiler fuses them at -O3 but not at -O0, which would change bits.
"""

from std.math import exp, isfinite, isnan
from math import remap_f32, saturate_f32, smoothstep_f32
from .blackboard import Blackboard
from .types import BehaviorError


enum ResponseShape(TrivialRegisterPassable, Equatable):
    case linear
    case power
    case logistic
    case step
    case smoothstep


@fieldwise_init
struct ResponseCurve(TrivialRegisterPassable):
    """Maps an input in [0, 1] to a score in [0, 1] as `saturate(offset + gain * shape(x))`."""

    var shape: ResponseShape
    var a: Float32
    var b: Float32
    var gain: Float32
    var offset: Float32

    @staticmethod
    def linear(slope: Float32 = 1.0, intercept: Float32 = 0.0) -> Self:
        return Self(ResponseShape.linear, 0.0, 0.0, slope, intercept)

    @staticmethod
    def power(exponent: UInt32 = 2) -> Self:
        """`x ** exponent`. Integer exponents multiply, so every target gives the same bits without libm."""
        return Self(ResponseShape.power, Float32(exponent), 0.0, 1.0, 0.0)

    @staticmethod
    def logistic(steepness: Float32 = 10.0, midpoint: Float32 = 0.5) -> Self:
        return Self(ResponseShape.logistic, steepness, midpoint, 1.0, 0.0)

    @staticmethod
    def step(threshold: Float32) -> Self:
        return Self(ResponseShape.step, threshold, 0.0, 1.0, 0.0)

    @staticmethod
    def smoothstep(edge0: Float32 = 0.0, edge1: Float32 = 1.0) -> Self:
        return Self(ResponseShape.smoothstep, edge0, edge1, 1.0, 0.0)

    def scaled(self, gain: Float32, offset: Float32 = 0.0) -> Self:
        """This curve times `gain` plus `offset`, saturated once at the end."""
        return Self(self.shape, self.a, self.b, self.gain * gain, self.offset * gain + offset)

    def inverted(self) -> Self:
        return self.scaled(-1.0, 1.0)

    @always_inline
    def eval(self, x: Float32) -> Float32:
        var y = x
        match self.shape:
            case ResponseShape.linear: pass
            case ResponseShape.power:
                var exp_n = UInt32.max if self.a >= Float32(4294967040.0) else UInt32(max(self.a, Float32(0.0)))
                var base = x
                y = 1.0
                while exp_n > 0:
                    if (exp_n & 1) != 0:
                        y *= base
                    exp_n >>= 1
                    if exp_n > 0:
                        base *= base
            case ResponseShape.logistic: y = Float32(1.0) / (Float32(1.0) + exp(self.a * (self.b - x)))
            case ResponseShape.step: y = 1.0 if x >= self.a else 0.0
            case ResponseShape.smoothstep: y = smoothstep_f32(self.a, self.b, x)
        return saturate_f32(y.fma(self.gain, self.offset))


@fieldwise_init
struct _Consideration(TrivialRegisterPassable):
    var key: Int32
    var lo: Float32
    var hi: Float32
    var curve: ResponseCurve


@fieldwise_init
struct _UtilityAction(TrivialRegisterPassable):
    var weight: Float32
    var first: Int32
    var count: Int32


struct UtilitySelector[max_actions: Int = 16, max_considerations: Int = 64](Copyable, Movable):
    """Picks the action with the highest score. The selector is shared: each agent keeps only its current action."""

    var actions: Array[_UtilityAction, Self.max_actions]
    var considerations: Array[_Consideration, Self.max_considerations]
    var action_count: Int
    var consideration_count: Int
    var hysteresis: Float32

    def __init__(out self, hysteresis: Float32 = 0.1) raises BehaviorError:
        """`hysteresis` is the score lead another action needs to replace the current one."""
        if not isfinite(hysteresis) or hysteresis < 0.0:
            raise BehaviorError.invalid_parameter
        self.actions = Array[_UtilityAction, Self.max_actions](fill=_UtilityAction(0.0, 0, 0))
        self.considerations = Array[_Consideration, Self.max_considerations](
            fill=_Consideration(0, 0.0, 1.0, ResponseCurve.linear())
        )
        self.action_count = 0
        self.consideration_count = 0
        self.hysteresis = hysteresis

    def add_action(mut self, weight: Float32 = 1.0) raises BehaviorError -> Int:
        """Start an action and return its index. Without considerations it always scores `weight`."""
        if self.action_count == Self.max_actions:
            raise BehaviorError.capacity_exceeded
        if not isfinite(weight) or weight <= 0.0:
            raise BehaviorError.invalid_parameter
        self.actions[self.action_count] = _UtilityAction(weight, Int32(self.consideration_count), 0)
        self.action_count += 1
        return self.action_count - 1

    def consider(mut self, key: Int, curve: ResponseCurve, lo: Float32 = 0.0, hi: Float32 = 1.0) raises BehaviorError:
        """Multiply the last action by `curve` of the scalar at `key`, with `lo..hi` mapped to 0..1. The range may
        decrease. An absent key scores 0."""
        if self.consideration_count == Self.max_considerations:
            raise BehaviorError.capacity_exceeded
        var params = SIMD[DType.float32, 8](lo, hi, curve.a, curve.b, curve.gain, curve.offset, hi - lo, 0.0)
        if self.action_count == 0 or lo == hi or not isfinite(params).reduce_and():
            raise BehaviorError.invalid_parameter
        self.considerations[self.consideration_count] = _Consideration(Int32(key), lo, hi, curve)
        self.consideration_count += 1
        self.actions[self.action_count - 1].count += 1

    @always_inline
    def score[capacity: Int](self, action: Int, board: Blackboard[capacity], bonus: Float32 = 0.0) -> Float32:
        """Score of `action` in [0, weight] plus `bonus`, or 0 when any consideration vetoes it."""
        var a = self.actions[action]
        var product = Float32(1.0)
        for i in range(Int(a.first), Int(a.first + a.count)):
            var c = self.considerations[i]
            var value = board.scalar(Int(c.key))
            if not value or isnan(value.value()):
                return 0.0
            product *= c.curve.eval(saturate_f32(remap_f32(value.value(), c.lo, c.hi, 0.0, 1.0)))
            if product == 0.0:
                return 0.0
        # A product of n factors shrinks with n. Recover part of the loss, or detailed actions never win.
        var recovered = (Float32(1.0) - product) * (Float32(1.0) - Float32(1.0) / Float32(max(a.count, 1)))
        product = recovered.fma(product, product)
        return product.fma(a.weight, bonus)

    def select[capacity: Int](ref self, board: Blackboard[capacity], current: Int = -1) -> Int:
        """Index of the best action, or -1 when all score 0. Ties go to the lower index."""
        var best = -1
        var best_score = Float32(0.0)
        for i in range(self.action_count):
            var s = self.score(i, board, self.hysteresis if i == current else 0.0)
            if s > best_score:
                best = i
                best_score = s
        return best
