"""Easing curves on `[0, 1]`. Every curve maps 0 to exactly 0 and 1 to exactly 1."""

from std.math import exp2
from math import HALF_PI, PI, TILE_WIDTH, TileBool, TileF32, sincos_tile_fast

comptime TileU8 = SIMD[DType.uint8, TILE_WIDTH]

comptime _IN: UInt8 = 0
comptime _OUT: UInt8 = 1
comptime _IN_OUT: UInt8 = 2

comptime _LINEAR: UInt8 = 0
comptime _QUAD: UInt8 = 1
comptime _CUBIC: UInt8 = 2
comptime _QUART: UInt8 = 3
comptime _SINE: UInt8 = 4
comptime _EXPO: UInt8 = 5
comptime _BACK: UInt8 = 6
comptime _ELASTIC: UInt8 = 7
comptime _BOUNCE: UInt8 = 8

comptime _BEZIER_STEPS: Int = 12


struct Ease(TrivialRegisterPassable, Equatable):
    """A curve family and the end it eases, packed as `family * 4 + mode`."""

    var code: UInt8

    comptime LINEAR = Self(_LINEAR, _IN)
    comptime QUAD_IN = Self(_QUAD, _IN)
    comptime QUAD_OUT = Self(_QUAD, _OUT)
    comptime QUAD_IN_OUT = Self(_QUAD, _IN_OUT)
    comptime CUBIC_IN = Self(_CUBIC, _IN)
    comptime CUBIC_OUT = Self(_CUBIC, _OUT)
    comptime CUBIC_IN_OUT = Self(_CUBIC, _IN_OUT)
    comptime QUART_IN = Self(_QUART, _IN)
    comptime QUART_OUT = Self(_QUART, _OUT)
    comptime QUART_IN_OUT = Self(_QUART, _IN_OUT)
    comptime SINE_IN = Self(_SINE, _IN)
    comptime SINE_OUT = Self(_SINE, _OUT)
    comptime SINE_IN_OUT = Self(_SINE, _IN_OUT)
    comptime EXPO_IN = Self(_EXPO, _IN)
    comptime EXPO_OUT = Self(_EXPO, _OUT)
    comptime EXPO_IN_OUT = Self(_EXPO, _IN_OUT)
    comptime BACK_IN = Self(_BACK, _IN)
    comptime BACK_OUT = Self(_BACK, _OUT)
    comptime BACK_IN_OUT = Self(_BACK, _IN_OUT)
    comptime ELASTIC_IN = Self(_ELASTIC, _IN)
    comptime ELASTIC_OUT = Self(_ELASTIC, _OUT)
    comptime ELASTIC_IN_OUT = Self(_ELASTIC, _IN_OUT)
    comptime BOUNCE_IN = Self(_BOUNCE, _IN)
    comptime BOUNCE_OUT = Self(_BOUNCE, _OUT)
    comptime BOUNCE_IN_OUT = Self(_BOUNCE, _IN_OUT)

    @always_inline
    def __init__(out self, family: UInt8, mode: UInt8):
        self.code = family * 4 + mode


@always_inline
def _unit_tile(t: TileF32) -> TileF32:
    """Clamps to `[0, 1]`. NaN gives 0."""
    return t.gt(TileF32(0.0)).select(min(t, TileF32(1.0)), TileF32(0.0))


@always_inline
def _pin_ends(t: TileF32, y: TileF32) -> TileF32:
    return t.le(TileF32(0.0)).select(TileF32(0.0), t.ge(TileF32(1.0)).select(TileF32(1.0), y))


@always_inline
def _bounce_in(x: TileF32) -> TileF32:
    var u = TileF32(1.0) - x
    var hop1 = u.ge(TileF32(1.0 / 2.75))
    var hop2 = u.ge(TileF32(2.0 / 2.75))
    var hop3 = u.ge(TileF32(2.5 / 2.75))
    var center = hop1.select(TileF32(1.5 / 2.75), TileF32(0.0))
    center = hop3.select(TileF32(2.625 / 2.75), hop2.select(TileF32(2.25 / 2.75), center))
    var height = hop1.select(TileF32(0.25), TileF32(1.0))
    height = hop3.select(TileF32(0.015625), hop2.select(TileF32(0.0625), height))
    var d = u - center
    return (d * TileF32(-7.5625)).fma(d, height)


def _ease_in(family: UInt8, x: TileF32, in_out: TileBool) -> TileF32:
    """The accelerating half of a family. Back and elastic swing wider when it covers half of an in-out curve."""
    if family == _QUAD:
        return x * x
    if family == _CUBIC:
        return x * x * x
    if family == _QUART:
        return (x * x) * (x * x)
    if family == _SINE:
        return TileF32(1.0) - sincos_tile_fast(x * TileF32(HALF_PI))[1]
    if family == _EXPO:
        # Shifted to start at 0. The usual 2^(10x - 10) starts with a jump of 1/1024.
        return (exp2(x * TileF32(10.0)) - TileF32(1.0)) / TileF32(1023.0)
    if family == _BACK:
        var s = in_out.select(TileF32(1.70158 * 1.525), TileF32(1.70158))
        return x * x * (s + TileF32(1.0)).fma(x, -s)
    if family == _ELASTIC:
        var p = x.fma(TileF32(10.0), TileF32(-10.0))
        var rate = in_out.select(TileF32(2.0 * PI / 4.5), TileF32(2.0 * PI / 3.0))
        return exp2(p) * sincos_tile_fast(p * rate)[1]
    if family == _BOUNCE:
        return _bounce_in(x)
    return x


def ease_tile(codes: TileU8, t: TileF32) -> TileF32:
    """Eases 8 lanes, each along its own `Ease.code`. `t` is clamped to `[0, 1]` and NaN counts as 0."""
    var u = _unit_tile(t)
    var mode = codes & 3
    var in_out = mode.eq(_IN_OUT)
    var tail = mode.eq(_OUT) | (in_out & u.gt(TileF32(0.5)))
    # An ease-out is the ease-in turned half a turn, and an in-out curve is both at half size.
    var size = in_out.select(TileF32(2.0), TileF32(1.0))
    var x = u.fma(tail.select(-size, size), tail.select(size, TileF32(0.0)))

    var y = TileF32(0.0)
    var pending = codes >> 2
    var family = pending.reduce_min()
    while family != 255:
        var lanes = pending.eq(family)
        y = lanes.select(_ease_in(family, x, in_out), y)
        pending = lanes.select(TileU8(255), pending)
        family = pending.reduce_min()

    var gain = in_out.select(TileF32(0.5), TileF32(1.0))
    return _pin_ends(u, y.fma(tail.select(-gain, gain), tail.select(TileF32(1.0), TileF32(0.0))))


def ease(curve: Ease, t: Float32) -> Float32:
    """One lane of `ease_tile`, with the same bits."""
    return ease_tile(TileU8(curve.code), TileF32(t))[0]


struct CubicBezier(TrivialRegisterPassable):
    """Timing curve from (0, 0) to (1, 1) with two control points, as in CSS `cubic-bezier(x1, y1, x2, y2)`."""

    var ax: Float32
    var bx: Float32
    var cx: Float32
    var ay: Float32
    var by: Float32
    var cy: Float32

    def __init__(out self, x1: Float32, y1: Float32, x2: Float32, y2: Float32):
        """`x1` and `x2` are clamped to `[0, 1]`, which keeps the curve a function of time."""
        var x = _unit_tile(TileF32(x1, x2, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
        self.cx = Float32(3.0) * x[0]
        self.bx = Float32(3.0).fma(x[1], Float32(-6.0) * x[0])
        self.ax = Float32(3.0).fma(x[0] - x[1], 1.0)
        var sy1 = y1 if (y1 - y1) == 0.0 else Float32(0.0)
        var sy2 = y2 if (y2 - y2) == 0.0 else Float32(0.0)
        self.cy = Float32(3.0) * sy1
        self.by = Float32(3.0).fma(sy2, Float32(-6.0) * sy1)
        self.ay = Float32(3.0).fma(sy1 - sy2, 1.0)

    def eval_tile(self, t: TileF32) -> TileF32:
        """Height of the curve at time `t`. Newton steps that leave the bracket become bisections."""
        var u = _unit_tile(t)
        var lo = TileF32(0.0)
        var hi = TileF32(1.0)
        var s = u
        for _ in range(_BEZIER_STEPS):
            var err = s.fma(s.fma(s.fma(TileF32(self.ax), TileF32(self.bx)), TileF32(self.cx)), -u)
            var slope = s.fma(s.fma(TileF32(3.0 * self.ax), TileF32(2.0 * self.bx)), TileF32(self.cx))
            var above = err.gt(TileF32(0.0))
            hi = above.select(s, hi)
            lo = above.select(lo, s)
            var newton = s - err / slope
            var inside = newton.ge(lo) & newton.le(hi)
            s = inside.select(newton, (lo + hi) * TileF32(0.5))
        var y = s * s.fma(s.fma(TileF32(self.ay), TileF32(self.by)), TileF32(self.cy))
        return _pin_ends(u, y)

    @always_inline
    def eval(self, t: Float32) -> Float32:
        return self.eval_tile(TileF32(t))[0]
