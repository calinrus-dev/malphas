"""Damped springs advanced by the closed-form solution of `x'' = -w^2 x - 2 z w x'`.

A step has no truncation error, so one step of 1 s and 1000 steps of 1 ms differ only by rounding, and no `dt_s` makes a spring diverge.
The target is held constant during a step. Rounding stops a value about `ulp(target) / (2 w dt_s)` short of its target.
"""

from std.math import exp, sqrt
from math import PI, TileF32, sincos_tile_fast

comptime _MAX_STEP_S: Float32 = 1e6


@always_inline
def _bounded(x: Float32, lo: Float32, hi: Float32) -> Float32:
    """Clamps `x`. NaN gives `lo`."""
    return min(x, hi) if x > lo else lo


struct Spring(TrivialRegisterPassable):
    """Stiffness as an undamped frequency, and damping as a ratio: below 1 bounces, 1 settles fastest without
    overshoot, above 1 creeps in."""

    var omega: Float32
    """Undamped angular frequency in rad/s."""
    var damping_ratio: Float32

    def __init__(out self, frequency_hz: Float32, damping_ratio: Float32 = 1.0):
        """Clamps to 0.001..1000 Hz and a ratio of 0..1000. NaN gives the lower limit."""
        self.omega = _bounded(frequency_hz, 1e-3, 1e3) * (2.0 * PI)
        self.damping_ratio = _bounded(damping_ratio, 0.0, 1e3)

    def step(self, dt_s: Float32) -> SpringStep:
        """Coefficients for a step of `dt_s`, shared by every spring with these parameters. A `dt_s` that is NaN or not
        positive leaves springs where they are."""
        var t = Float64(_bounded(dt_s, 0.0, _MAX_STEP_S))
        var w = Float64(self.omega)
        var z = Float64(self.damping_ratio)
        var decay = z * w
        var spread = (1.0 - z) * (1.0 + z)
        # `even` and `odd` are e^(-decay t) times cos and sin(r t) / r, with r^2 = w^2 spread.
        var even: Float64
        var odd: Float64
        if spread > 0.0:
            var r = w * sqrt(spread)
            var sc = sincos_tile_fast(TileF32(Float32(r * t)))
            var e = exp(-decay * t)
            even = e * Float64(sc[1][0])
            odd = e * Float64(sc[0][0]) / r
        elif spread == 0.0:
            even = exp(-decay * t)
            odd = even * t
        else:
            var root = sqrt(-spread)
            var fast = exp(-w * (z + root) * t)
            var slow = exp(-w / (z + root) * t)
            even = 0.5 * (slow + fast)
            odd = 0.5 * (slow - fast) / (w * root)
        return SpringStep(
            Float32(decay.fma(odd, even)),
            Float32(odd),
            Float32(-(w * w) * odd),
            Float32((-decay).fma(odd, even)),
        )


@fieldwise_init
struct SpringStep(TrivialRegisterPassable):
    """Transition matrix of (offset from target, velocity) over one step."""

    var offset_from_offset: Float32
    var offset_from_velocity: Float32
    var velocity_from_offset: Float32
    var velocity_from_velocity: Float32

    @always_inline
    def advance[W: SIMDLength](
        self, mut offset: SIMD[DType.float32, W], mut velocity: SIMD[DType.float32, W]
    ):
        comptime Lanes = SIMD[DType.float32, W]
        var x = offset
        offset = Lanes(self.offset_from_offset).fma(x, Lanes(self.offset_from_velocity) * velocity)
        velocity = Lanes(self.velocity_from_offset).fma(x, Lanes(self.velocity_from_velocity) * velocity)


struct SpringFloat(TrivialRegisterPassable):
    var value: Float32
    var velocity: Float32

    def __init__(out self, value: Float32, velocity: Float32 = 0.0):
        self.value = value
        self.velocity = velocity

    @always_inline
    def advance(mut self, target: Float32, step: SpringStep):
        var offset = self.value - target
        step.advance(offset, self.velocity)
        self.value = target + offset
