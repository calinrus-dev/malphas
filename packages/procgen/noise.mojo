"""Value, gradient, simplex and cellular noise for any SIMD width, with fractal sums and domain warp.

Lattice values come from a hash, so there are no tables or gathers. A lane depends only on its own
coordinates. Every product that feeds a sum is an explicit `fma`, so the bits do not depend on what the
compiler contracts. Coordinates must be finite and below 2^23.
"""

from std.math import floor, sqrt
from std.memory import bitcast
from .random import PRIME_X, PRIME_Y, PRIME_Z, F32Lanes, U32Lanes, hash_mix


@always_inline
def _lattice[W: SIMDLength, //](cell: F32Lanes[W], prime: UInt32, step: Int = 0) -> U32Lanes[W]:
    return bitcast[DType.uint32](cell.cast[DType.int32]() + Int32(step)) * prime


@always_inline
def _fade[W: SIMDLength, //](t: F32Lanes[W]) -> F32Lanes[W]:
    return t * t * t * t.fma(t.fma(6.0, -15.0), 10.0)


@always_inline
def _lerp[W: SIMDLength, //](a: F32Lanes[W], b: F32Lanes[W], t: F32Lanes[W]) -> F32Lanes[W]:
    return t.fma(b - a, a)


@always_inline
def _flip_sign[W: SIMDLength, //](v: F32Lanes[W], sign: U32Lanes[W]) -> F32Lanes[W]:
    """Negates the lanes whose top bit is set in `sign`."""
    return bitcast[DType.float32](bitcast[DType.uint32](v) ^ (sign & 0x80000000))


@always_inline
def _lattice_value[W: SIMDLength, //](key: U32Lanes[W]) -> F32Lanes[W]:
    return bitcast[DType.int32](hash_mix(key)).cast[DType.float32]() * Float32(4.656612873077392578125e-10)


@always_inline
def _gradient_dot[W: SIMDLength, //](key: U32Lanes[W], x: F32Lanes[W], y: F32Lanes[W]) -> F32Lanes[W]:
    """Dot with one of eight equal-length directions, (1, sqrt(2) - 1) under swaps and signs."""
    var h = hash_mix(key)
    var swap = (h & 1).ne(0)
    var major = _flip_sign(swap.select(y, x), h)
    var minor = _flip_sign(swap.select(x, y), h << 1)
    return minor.fma(0.41421356237309505, major)


@always_inline
def _gradient_dot[W: SIMDLength, //](key: U32Lanes[W], x: F32Lanes[W], y: F32Lanes[W], z: F32Lanes[W]) -> F32Lanes[W]:
    """Dot with one of the twelve cube edge directions, as in improved Perlin noise."""
    var h = hash_mix(key)
    var pick = h & 15
    var u = pick.lt(8).select(x, y)
    var v = pick.lt(4).select(y, (pick.eq(12) | pick.eq(14)).select(x, z))
    return _flip_sign(u, h) + _flip_sign(v, h << 1)


@always_inline
def _add_simplex_corner[W: SIMDLength, //](mut sum: F32Lanes[W], distance_sq: F32Lanes[W], gradient: F32Lanes[W]):
    # A radius of sqrt(1/2) ends each kernel inside its own simplices, so the sum has no steps.
    var t = max(0.5 - distance_sq, F32Lanes[W](0.0))
    var t2 = t * t
    sum = (t2 * t2).fma(gradient, sum)


trait NoiseBasis:
    """Coherent noise in [-1, 1] that `fbm`, `ridged_fbm` and `domain_warp` can sum."""

    @staticmethod
    def eval[W: SIMDLength, //](seed: UInt32, x: F32Lanes[W], y: F32Lanes[W]) -> F32Lanes[W]:
        ...

    @staticmethod
    def eval[W: SIMDLength, //](seed: UInt32, x: F32Lanes[W], y: F32Lanes[W], z: F32Lanes[W]) -> F32Lanes[W]:
        ...


@always_inline
def _value_plane[W: SIMDLength, //](key: U32Lanes[W], x: F32Lanes[W], y: F32Lanes[W]) -> F32Lanes[W]:
    var x0 = floor(x)
    var y0 = floor(y)
    var u = _fade(x - x0)
    var h0 = _lattice(y0, PRIME_Y) ^ key
    var h1 = _lattice(y0, PRIME_Y, 1) ^ key
    var left = _lattice(x0, PRIME_X)
    var right = _lattice(x0, PRIME_X, 1)
    var a = _lerp(_lattice_value(left ^ h0), _lattice_value(right ^ h0), u)
    var b = _lerp(_lattice_value(left ^ h1), _lattice_value(right ^ h1), u)
    return _lerp(a, b, _fade(y - y0))


struct ValueNoise(NoiseBasis):
    """Random lattice values with quintic interpolation. The cheapest basis, and the blockiest."""

    @staticmethod
    @always_inline
    def eval[W: SIMDLength, //](seed: UInt32, x: F32Lanes[W], y: F32Lanes[W]) -> F32Lanes[W]:
        return _value_plane(U32Lanes[W](seed), x, y)

    @staticmethod
    @always_inline
    def eval[W: SIMDLength, //](seed: UInt32, x: F32Lanes[W], y: F32Lanes[W], z: F32Lanes[W]) -> F32Lanes[W]:
        var z0 = floor(z)
        var near = _value_plane(_lattice(z0, PRIME_Z) ^ seed, x, y)
        return _lerp(near, _value_plane(_lattice(z0, PRIME_Z, 1) ^ seed, x, y), _fade(z - z0))


@always_inline
def _gradient_plane[W: SIMDLength, //](
    key: U32Lanes[W], x: F32Lanes[W], y: F32Lanes[W], dz: F32Lanes[W]
) -> F32Lanes[W]:
    """One z layer of 3D gradient noise, `dz` below the sample."""
    var fx = x - floor(x)
    var fy = y - floor(y)
    var u = _fade(fx)
    var hx = _lattice(floor(x), PRIME_X)
    var h0 = _lattice(floor(y), PRIME_Y) ^ key
    var h1 = _lattice(floor(y), PRIME_Y, 1) ^ key
    var a = _lerp(_gradient_dot(hx ^ h0, fx, fy, dz), _gradient_dot((hx + PRIME_X) ^ h0, fx - 1.0, fy, dz), u)
    fy -= 1.0
    var b = _lerp(_gradient_dot(hx ^ h1, fx, fy, dz), _gradient_dot((hx + PRIME_X) ^ h1, fx - 1.0, fy, dz), u)
    return _lerp(a, b, _fade(y - floor(y)))


struct GradientNoise(NoiseBasis):
    """Perlin gradient noise. Zero at every lattice point."""

    @staticmethod
    @always_inline
    def eval[W: SIMDLength, //](seed: UInt32, x: F32Lanes[W], y: F32Lanes[W]) -> F32Lanes[W]:
        var fx = x - floor(x)
        var fy = y - floor(y)
        var u = _fade(fx)
        var hx = _lattice(floor(x), PRIME_X)
        var h0 = _lattice(floor(y), PRIME_Y) ^ seed
        var h1 = _lattice(floor(y), PRIME_Y, 1) ^ seed
        var a = _lerp(_gradient_dot(hx ^ h0, fx, fy), _gradient_dot((hx + PRIME_X) ^ h0, fx - 1.0, fy), u)
        var b = _lerp(_gradient_dot(hx ^ h1, fx, fy - 1.0), _gradient_dot((hx + PRIME_X) ^ h1, fx - 1.0, fy - 1.0), u)
        # Reciprocal of the largest sum the eight directions can reach, 0.71526.
        return _lerp(a, b, _fade(fy)) * 1.398

    @staticmethod
    @always_inline
    def eval[W: SIMDLength, //](seed: UInt32, x: F32Lanes[W], y: F32Lanes[W], z: F32Lanes[W]) -> F32Lanes[W]:
        var z0 = floor(z)
        var fz = z - z0
        var near = _gradient_plane(_lattice(z0, PRIME_Z) ^ seed, x, y, fz)
        var far = _gradient_plane(_lattice(z0, PRIME_Z, 1) ^ seed, x, y, fz - 1.0)
        # Reciprocal of the largest sum the twelve directions can reach, 1.03636.
        return _lerp(near, far, _fade(fz)) * 0.9649


struct SimplexNoise(NoiseBasis):
    """Simplex noise: three corners in 2D and four in 3D, with less axis alignment than a square lattice."""

    @staticmethod
    @always_inline
    def eval[W: SIMDLength, //](seed: UInt32, x: F32Lanes[W], y: F32Lanes[W]) -> F32Lanes[W]:
        comptime UNSKEW: Float32 = 0.21132486540518712  # (3 - sqrt(3)) / 6
        comptime SKEW: Float32 = 0.36602540378443865  # (sqrt(3) - 1) / 2
        var i = floor((x + y).fma(SKEW, x))
        var j = floor((x + y).fma(SKEW, y))
        var x0 = (i + j).fma(UNSKEW, x - i)
        var y0 = (i + j).fma(UNSKEW, y - j)
        var right = x0.gt(y0)
        var x1 = x0 - right.cast[DType.float32]() + UNSKEW
        var y1 = y0 - (~right).cast[DType.float32]() + UNSKEW
        var x2 = x0 - (1.0 - 2.0 * UNSKEW)
        var y2 = y0 - (1.0 - 2.0 * UNSKEW)
        var hx = _lattice(i, PRIME_X)
        var hy = _lattice(j, PRIME_Y)
        var h1 = right.select((hx + PRIME_X) ^ hy, hx ^ (hy + PRIME_Y))
        var h2 = (hx + PRIME_X) ^ (hy + PRIME_Y)
        var sum = F32Lanes[W](0.0)
        _add_simplex_corner(sum, x0.fma(x0, y0 * y0), _gradient_dot(hx ^ hy ^ seed, x0, y0))
        _add_simplex_corner(sum, x1.fma(x1, y1 * y1), _gradient_dot(h1 ^ seed, x1, y1))
        _add_simplex_corner(sum, x2.fma(x2, y2 * y2), _gradient_dot(h2 ^ seed, x2, y2))
        return sum * 92.4  # The largest possible sum is 1 / 92.425.

    @staticmethod
    @always_inline
    def eval[W: SIMDLength, //](seed: UInt32, x: F32Lanes[W], y: F32Lanes[W], z: F32Lanes[W]) -> F32Lanes[W]:
        comptime UNSKEW: Float32 = 1.0 / 6.0
        comptime SKEW: Float32 = 1.0 / 3.0
        var i = floor((x + y + z).fma(SKEW, x))
        var j = floor((x + y + z).fma(SKEW, y))
        var k = floor((x + y + z).fma(SKEW, z))
        var x0 = (i + j + k).fma(UNSKEW, x - i)
        var y0 = (i + j + k).fma(UNSKEW, y - j)
        var z0 = (i + j + k).fma(UNSKEW, z - k)
        var xy = x0.ge(y0)
        var xz = x0.ge(z0)
        var yz = y0.ge(z0)
        # The second corner steps along the largest offset, the third along the two largest.
        var none = SIMD[DType.bool, W](fill=False)
        var steps: Array[SIMD[DType.bool, W], 12] = [
            none, none, none,
            xy & xz, ~xy & yz, ~xz & ~yz,
            xy | xz, ~xy | yz, ~xz | ~yz,
            ~none, ~none, ~none,
        ]
        var hx = _lattice(i, PRIME_X)
        var hy = _lattice(j, PRIME_Y)
        var hz = _lattice(k, PRIME_Z)
        var sum = F32Lanes[W](0.0)
        comptime for c in range(4):
            comptime shift = UNSKEW * Float32(c)
            var dx = x0 - steps[3 * c].cast[DType.float32]() + shift
            var dy = y0 - steps[3 * c + 1].cast[DType.float32]() + shift
            var dz = z0 - steps[3 * c + 2].cast[DType.float32]() + shift
            var key = steps[3 * c].select(hx + PRIME_X, hx) ^ steps[3 * c + 1].select(hy + PRIME_Y, hy)
            key ^= steps[3 * c + 2].select(hz + PRIME_Z, hz) ^ seed
            _add_simplex_corner(sum, dx.fma(dx, dy.fma(dy, dz * dz)), _gradient_dot(key, dx, dy, dz))
        return sum * 76.8  # The largest possible sum is 1 / 76.886.


@fieldwise_init
struct WorleySample[W: SIMDLength](TrivialRegisterPassable):
    """Distances to the nearest and second nearest feature point, in cells."""

    var f1: SIMD[DType.float32, Self.W]
    var f2: SIMD[DType.float32, Self.W]


@always_inline
def _feature_offset[W: SIMDLength, //](word: U32Lanes[W], jitter: Float32, offset: F32Lanes[W]) -> F32Lanes[W]:
    """`offset` from the sample to a cell center, plus a jitter of at most `jitter / 2` from the high bits."""
    return bitcast[DType.int32](word).cast[DType.float32]().fma(jitter * Float32(2.3283064365386962890625e-10), offset)


# The widest jitter for which no feature outside the adjacent cells can be one of the two nearest.
comptime WORLEY_JITTER_2D: Float32 = 2.0 / 3.0
comptime WORLEY_JITTER_3D: Float32 = 0.5


@always_inline
def worley_noise[W: SIMDLength, //](seed: UInt32, x: F32Lanes[W], y: F32Lanes[W]) -> WorleySample[W]:
    """Exact F1 and F2 over one jittered feature point per cell."""
    var x0 = floor(x)
    var y0 = floor(y)
    var f1 = F32Lanes[W](1e9)
    var f2 = f1
    comptime for j in range(-1, 2):
        var hy = _lattice(y0, PRIME_Y, j) ^ seed
        comptime for i in range(-1, 2):
            var h = hash_mix(_lattice(x0, PRIME_X, i) ^ hy)
            var dx = _feature_offset(h, WORLEY_JITTER_2D, (Float32(i) + 0.5) - (x - x0))
            var dy = _feature_offset(h << 16, WORLEY_JITTER_2D, (Float32(j) + 0.5) - (y - y0))
            var d = dx.fma(dx, dy * dy)
            f2 = min(f2, max(f1, d))
            f1 = min(f1, d)
    return WorleySample[W](sqrt(f1), sqrt(f2))


@always_inline
def worley_noise[W: SIMDLength, //](seed: UInt32, x: F32Lanes[W], y: F32Lanes[W], z: F32Lanes[W]) -> WorleySample[W]:
    """Exact F1 and F2 over one jittered feature point per cell."""
    var x0 = floor(x)
    var y0 = floor(y)
    var z0 = floor(z)
    var f1 = F32Lanes[W](1e9)
    var f2 = f1
    comptime for k in range(-1, 2):
        var hz = _lattice(z0, PRIME_Z, k) ^ seed
        comptime for j in range(-1, 2):
            var hy = _lattice(y0, PRIME_Y, j) ^ hz
            comptime for i in range(-1, 2):
                var h = hash_mix(_lattice(x0, PRIME_X, i) ^ hy)
                var dx = _feature_offset(h, WORLEY_JITTER_3D, (Float32(i) + 0.5) - (x - x0))
                var dy = _feature_offset(h << 11, WORLEY_JITTER_3D, (Float32(j) + 0.5) - (y - y0))
                var dz = _feature_offset(h << 22, WORLEY_JITTER_3D, (Float32(k) + 0.5) - (z - z0))
                var d = dx.fma(dx, dy.fma(dy, dz * dz))
                f2 = min(f2, max(f1, d))
                f1 = min(f1, d)
    return WorleySample[W](sqrt(f1), sqrt(f2))
