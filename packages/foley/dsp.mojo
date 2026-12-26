"""Filters and exponentials of the synthesizer.

LLVM fuses `a * b + c` at -O3 but not at -O0. Every product that reaches a sum in this package
therefore goes through `fma`, so that both levels give the same bits.
"""

from std.memory import bitcast
from math import TileF32, sincos_tile_fast

comptime _INV_LN2: Float32 = 1.4426950408889634


@always_inline
def exp2_lanes[W: SIMDLength](x_in: SIMD[DType.float32, W]) -> SIMD[DType.float32, W]:
    """2^x with a relative error near 2e-7, for `x` clamped to [-126, 126]."""
    comptime F = SIMD[DType.float32, W]
    var x = min(max(x_in, F(-126.0)), F(126.0))
    var k = round(x)
    var f = x - k
    var p = f.fma(F(1.5403530393381608e-4), F(1.3333558146428443e-3))
    p = p.fma(f, F(9.618129107628477e-3)).fma(f, F(5.550410866482158e-2)).fma(f, F(0.2402265069591007))
    p = p.fma(f, F(0.6931471805599453)).fma(f, F(1.0))
    return p * bitcast[DType.float32, W]((k.cast[DType.int32]() + 127) << 23)


struct OnePoleTile(TrivialRegisterPassable):
    """Eight 6 dB/octave low-pass filters."""
    var rate: TileF32
    var state: TileF32

    def __init__(out self):
        """Passes the input through."""
        self.rate = TileF32(1.0)
        self.state = TileF32(0.0)

    @always_inline
    def set_low_pass(mut self, omega: TileF32):
        """Cutoff in radians per sample."""
        self.rate = 1.0 - exp2_lanes(omega * -_INV_LN2)

    @always_inline
    def step(mut self, x: TileF32) -> TileF32:
        self.state = self.rate.fma(x - self.state, self.state)
        return self.state


@fieldwise_init
struct BiquadTile(TrivialRegisterPassable):
    """Eight second-order sections in transposed direct form II."""
    var b0: TileF32
    var b1: TileF32
    var b2: TileF32
    var a1: TileF32
    var a2: TileF32
    var z1: TileF32
    var z2: TileF32

    @staticmethod
    def identity() -> Self:
        var zero = TileF32(0.0)
        return Self(TileF32(1.0), zero, zero, zero, zero, zero, zero)

    @always_inline
    def _set_poles(mut self, omega: TileF32, half_inv_q: TileF32) -> Tuple[TileF32, TileF32, TileF32]:
        """Returns the sine and cosine of `omega` and the reciprocal of a0."""
        var sc = sincos_tile_fast(omega)
        var inv_a0 = 1.0 / sc[0].fma(half_inv_q, TileF32(1.0))
        self.a1 = sc[1] * -2.0 * inv_a0
        self.a2 = (-sc[0]).fma(half_inv_q, TileF32(1.0)) * inv_a0
        return (sc[0], sc[1], inv_a0)

    @always_inline
    def set_low_pass(mut self, omega: TileF32):
        """Butterworth low-pass with its cutoff in radians per sample."""
        var p = self._set_poles(omega, TileF32(0.70710678))
        self.b1 = (1.0 - p[1]) * p[2]
        self.b0 = self.b1 * 0.5
        self.b2 = self.b0

    @always_inline
    def set_band_pass(mut self, omega: TileF32, half_inv_q: TileF32):
        """Band-pass with unit gain at `omega` radians per sample."""
        var p = self._set_poles(omega, half_inv_q)
        self.b0 = p[0] * half_inv_q * p[2]
        self.b1 = TileF32(0.0)
        self.b2 = -self.b0

    @always_inline
    def step(mut self, x: TileF32) -> TileF32:
        var y = self.b0.fma(x, self.z1)
        self.z1 = self.b1.fma(x, (-self.a1).fma(y, self.z2))
        self.z2 = self.b2.fma(x, -(self.a2 * y))
        return y
