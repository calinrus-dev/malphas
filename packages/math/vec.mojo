from std.math import sqrt
from std.memory import bitcast

# Cross-platform deterministic SIMD width (1 AVX2 reg / 2 NEON regs / 32 bytes)
comptime TILE_WIDTH: Int = 8
comptime TileF32 = SIMD[DType.float32, TILE_WIDTH]
comptime PI: Float32 = 3.14159265358979323846
comptime FOUR_PI: Float32 = 12.56637061435917295385
comptime INV_FOUR_PI: Float32 = 0.07957747154594766788
comptime HALF_PI: Float32 = 1.57079632679489661923
comptime QUARTER_PI: Float32 = 0.78539816339744830962


@fieldwise_init
struct Vec2f(TrivialRegisterPassable):
    var x: Float32
    var y: Float32

    @always_inline
    def __add__(self, other: Self) -> Self:
        return Self(self.x + other.x, self.y + other.y)

    @always_inline
    def __sub__(self, other: Self) -> Self:
        return Self(self.x - other.x, self.y - other.y)

    @always_inline
    def __mul__(self, s: Float32) -> Self:
        return Self(self.x * s, self.y * s)

    @always_inline
    def __neg__(self) -> Self:
        return Self(-self.x, -self.y)

    @always_inline
    def dot(self, other: Self) -> Float32:
        return self.x * other.x + self.y * other.y

    @always_inline
    def length_sq(self) -> Float32:
        return self.dot(self)

    @always_inline
    def length(self) -> Float32:
        return sqrt(self.length_sq())

    @always_inline
    def normalized(self) -> Self:
        var l2 = self.length_sq()
        if l2 <= 1e-20:
            return Self(1.0, 0.0)
        var inv = Float32(1.0) / sqrt(l2)
        return Self(self.x * inv, self.y * inv)

    @always_inline
    def lerp(self, other: Self, t: Float32) -> Self:
        return Self(self.x + (other.x - self.x) * t, self.y + (other.y - self.y) * t)

    @always_inline
    def distance(self, other: Self) -> Float32:
        return (other - self).length()


@fieldwise_init
struct Vec3f(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32

    @always_inline
    def __add__(self, other: Self) -> Self:
        return Self(self.x + other.x, self.y + other.y, self.z + other.z)

    @always_inline
    def __sub__(self, other: Self) -> Self:
        return Self(self.x - other.x, self.y - other.y, self.z - other.z)

    @always_inline
    def __mul__(self, s: Float32) -> Self:
        return Self(self.x * s, self.y * s, self.z * s)

    @always_inline
    def __truediv__(self, s: Float32) -> Self:
        var inv = Float32(1.0) / s
        return Self(self.x * inv, self.y * inv, self.z * inv)

    @always_inline
    def __neg__(self) -> Self:
        return Self(-self.x, -self.y, -self.z)

    @always_inline
    def dot(self, other: Self) -> Float32:
        return self.x * other.x + self.y * other.y + self.z * other.z

    @always_inline
    def cross(self, other: Self) -> Self:
        return Self(
            self.y * other.z - self.z * other.y,
            self.z * other.x - self.x * other.z,
            self.x * other.y - self.y * other.x,
        )

    @always_inline
    def length_sq(self) -> Float32:
        return self.dot(self)

    @always_inline
    def length(self) -> Float32:
        return sqrt(self.length_sq())

    @always_inline
    def normalized(self) -> Self:
        var len_sq = self.dot(self)
        if len_sq <= 1e-20:
            return Self(0.0, 0.0, 1.0)
        var inv = 1.0 / sqrt(len_sq)
        return Self(self.x * inv, self.y * inv, self.z * inv)

    @always_inline
    def lerp(self, other: Self, t: Float32) -> Self:
        return Self(
            self.x + (other.x - self.x) * t,
            self.y + (other.y - self.y) * t,
            self.z + (other.z - self.z) * t,
        )

    @always_inline
    def distance(self, other: Self) -> Float32:
        return (other - self).length()


@fieldwise_init
struct Vec3Lanes[W: SIMDLength](TrivialRegisterPassable):
    """`W` 3D vectors in SoA form (x, y, z)."""
    var x: SIMD[DType.float32, Self.W]
    var y: SIMD[DType.float32, Self.W]
    var z: SIMD[DType.float32, Self.W]

    @always_inline
    def __add__(self, other: Self) -> Self:
        return Self(self.x + other.x, self.y + other.y, self.z + other.z)

    @always_inline
    def __sub__(self, other: Self) -> Self:
        return Self(self.x - other.x, self.y - other.y, self.z - other.z)

    @always_inline
    def __mul__(self, s: SIMD[DType.float32, Self.W]) -> Self:
        return Self(self.x * s, self.y * s, self.z * s)

    @always_inline
    def dot(self, other: Self) -> SIMD[DType.float32, Self.W]:
        return self.x.fma(other.x, self.y.fma(other.y, self.z * other.z))

    @always_inline
    def cross(self, other: Self) -> Self:
        return Self(
            self.y.fma(other.z, -(self.z * other.y)),
            self.z.fma(other.x, -(self.x * other.z)),
            self.x.fma(other.y, -(self.y * other.x)),
        )


comptime Vec3Tile = Vec3Lanes[TILE_WIDTH]


@fieldwise_init
struct Vec4f(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32
    var w: Float32

    @always_inline
    def __add__(self, other: Self) -> Self:
        return Self(self.x + other.x, self.y + other.y, self.z + other.z, self.w + other.w)

    @always_inline
    def __sub__(self, other: Self) -> Self:
        return Self(self.x - other.x, self.y - other.y, self.z - other.z, self.w - other.w)

    @always_inline
    def __mul__(self, s: Float32) -> Self:
        return Self(self.x * s, self.y * s, self.z * s, self.w * s)

    @always_inline
    def __truediv__(self, s: Float32) -> Self:
        var inv = Float32(1.0) / s
        return Self(self.x * inv, self.y * inv, self.z * inv, self.w * inv)

    @always_inline
    def __neg__(self) -> Self:
        return Self(-self.x, -self.y, -self.z, -self.w)

    @always_inline
    def dot(self, other: Self) -> Float32:
        return self.x * other.x + self.y * other.y + self.z * other.z + self.w * other.w

    @always_inline
    def length_sq(self) -> Float32:
        return self.dot(self)

    @always_inline
    def length(self) -> Float32:
        return sqrt(self.length_sq())

    @always_inline
    def normalized(self) -> Self:
        var l2 = self.length_sq()
        if l2 <= Float32(1e-20):
            return Self(0.0, 0.0, 0.0, 1.0)
        var inv = Float32(1.0) / sqrt(l2)
        return Self(self.x * inv, self.y * inv, self.z * inv, self.w * inv)

    @always_inline
    def lerp(self, other: Self, t: Float32) -> Self:
        return Self(
            self.x + (other.x - self.x) * t,
            self.y + (other.y - self.y) * t,
            self.z + (other.z - self.z) * t,
            self.w + (other.w - self.w) * t,
        )

    @always_inline
    def xyz(self) -> Vec3f:
        return Vec3f(self.x, self.y, self.z)


@always_inline
def clamp_f32(x: Float32, lo: Float32, hi: Float32) -> Float32:
    return min(max(x, lo), hi)


@always_inline
def saturate_f32(x: Float32) -> Float32:
    return clamp_f32(x, Float32(0.0), Float32(1.0))


@always_inline
def lerp_f32(a: Float32, b: Float32, t: Float32) -> Float32:
    return a + (b - a) * t


@always_inline
def smoothstep_f32(edge0: Float32, edge1: Float32, x: Float32) -> Float32:
    """Hermite ramp from edge0 to edge1 in either order. Equal edges give a step at the edge."""
    if edge0 == edge1:
        return Float32(0.0) if x < edge0 else Float32(1.0)
    var t = saturate_f32((x - edge0) / (edge1 - edge0))
    return t * t * (Float32(3.0) - Float32(2.0) * t)


@always_inline
def remap_f32(x: Float32, in_lo: Float32, in_hi: Float32, out_lo: Float32, out_hi: Float32) -> Float32:
    """Maps in_lo..in_hi linearly onto out_lo..out_hi. Either range may decrease. An empty input range gives out_lo."""
    if in_lo == in_hi:
        return out_lo
    return lerp_f32(out_lo, out_hi, (x - in_lo) / (in_hi - in_lo))


@fieldwise_init
struct FloatingOriginPos(TrivialRegisterPassable):
    """1 km integer sector + local f32 offset for jitter-free planetary/room scale."""
    var sector_x: Int64
    var sector_y: Int64
    var sector_z: Int64
    var local: Vec3f

    @always_inline
    def relative_to_camera(self, cam_sx: Int64, cam_sy: Int64, cam_sz: Int64, cam_local: Vec3f) -> Vec3f:
        """Camera-relative offset, rounded to Float32 once: a Float32 sum of the locals loses 30 um across a sector border."""
        return Vec3f(
            Self._axis_offset(self.sector_x - cam_sx, self.local.x, cam_local.x),
            Self._axis_offset(self.sector_y - cam_sy, self.local.y, cam_local.y),
            Self._axis_offset(self.sector_z - cam_sz, self.local.z, cam_local.z),
        )

    @staticmethod
    @always_inline
    def _axis_offset(sectors: Int64, local: Float32, cam_local: Float32) -> Float32:
        return Float32(Float64(sectors) * 1000.0 + (Float64(local) - Float64(cam_local)))


@always_inline
def clarberg_oct_encode(dir: Vec3f) -> Vec2f:
    """
    Clarberg (2008) Fast Equal-Area Mapping of the (Hemi)Sphere using SIMD.
    Maps unit sphere S^2 -> [0, 1]^2 with constant Jacobian J == 4*pi everywhere.
    Uses only + - * / and sqrt, the same expressions as its Slang and C twins.
    """
    var d = dir.normalized()
    var ax = abs(d.x)
    var ay = abs(d.y)
    var az = abs(d.z)
    # r = sqrt(1 - az) written without the cancellation near the poles.
    var q = ax * ax + ay * ay
    var len = sqrt(q + az * az)
    var r = min(sqrt(q / max(len * (len + az), Float32(1e-30))), Float32(1.0))
    # t + t (1 - t^2) Q(t^2) approximates (4 / pi) atan(t) on [0, 1].
    var t = min(ax, ay) / max(max(ax, ay), Float32(1e-30))
    var s = t * t
    var poly = Float32(0.0150439) + s * Float32(-0.00307272)
    poly = Float32(-0.0352493) + s * poly
    poly = Float32(0.05656052) + s * poly
    poly = Float32(-0.07696706) + s * poly
    poly = Float32(0.10329859) + s * poly
    poly = Float32(-0.15116404) + s * poly
    poly = Float32(0.27323939) + s * poly
    var v = Float32(0.5) * r * (t + t * (Float32(1.0) - s) * poly)
    var u = r - v

    if d.z < 0.0:
        var tmp = u
        u = Float32(1.0) - v
        v = Float32(1.0) - tmp

    if ax < ay:
        var swap = u
        u = v
        v = swap

    var su = u if d.x >= 0.0 else -u
    var sv = v if d.y >= 0.0 else -v
    return Vec2f(
        min(max(su * 0.5 + 0.5, Float32(0.0)), Float32(1.0)),
        min(max(sv * 0.5 + 0.5, Float32(0.0)), Float32(1.0)),
    )


@always_inline
def clarberg_oct_decode(uv: Vec2f) -> Vec3f:
    """
    Inverse Clarberg (2008) Equal-Area Mapping [0, 1]^2 -> S^2 (J == 4*pi).
    """
    var su = uv.x * 2.0 - 1.0
    var sv = uv.y * 2.0 - 1.0
    var u = abs(su)
    var v = abs(sv)
    var lower = u + v > 1.0
    if lower:
        var tmp = u
        u = Float32(1.0) - v
        v = Float32(1.0) - tmp
    var r = u + v

    # phi = t pi / 2 with t in [0, 1/2], mirrored about the diagonal.
    var t = min(u, v) / max(r, Float32(1e-30))
    var s = t * t
    var sin_poly = Float32(0.0796759) + s * Float32(-0.00459229)
    sin_poly = Float32(-0.64596294) + s * sin_poly
    sin_poly = Float32(1.57079631) + s * sin_poly
    var cos_poly = Float32(0.0208602885) + s * Float32(-9.04021671e-4)
    cos_poly = Float32(-0.253669244) + s * cos_poly
    cos_poly = Float32(1.23370054) + s * cos_poly
    var sin_phi = t * sin_poly
    var cos_phi = Float32(1.0) - s * cos_poly

    var sin_theta = r * sqrt(max(Float32(0.0), Float32(2.0) - r * r))
    var x = (cos_phi if u >= v else sin_phi) * sin_theta
    var y = (sin_phi if u >= v else cos_phi) * sin_theta
    var z = Float32(1.0) - r * r
    if su < 0.0:
        x = -x
    if sv < 0.0:
        y = -y
    return Vec3f(x, y, -z if lower else z).normalized()


@always_inline
def pack_rgb9e5(r_in: Float32, g_in: Float32, b_in: Float32) -> UInt32:
    """Packs linear HDR RGB into RGB9E5 as EXT_texture_shared_exponent does. NaN and negatives give 0."""
    var bits = bitcast[DType.uint32, 4](SIMD[DType.float32, 4](r_in, g_in, b_in, 0.0))
    # Patterns above +Inf are NaN or negative. 0x477F8000 is 65408, the largest code.
    bits = bits.gt(0x7F800000).select(SIMD[DType.uint32, 4](0), min(bits, SIMD[DType.uint32, 4](0x477F8000)))
    # Adding 0x4000 carries into the exponent when the largest mantissa would round to 512.
    var exp_shared = max((bits.reduce_max() + 0x4000) >> 23, UInt32(111)) - 111
    var scaled = bitcast[DType.float32, 4](bits) * bitcast[DType.float32, 1]((151 - exp_shared) << 23)
    var m = scaled.cast[DType.uint32]()
    m += (scaled - m.cast[DType.float32]()).ge(0.5).cast[DType.uint32]()
    return m[0] | (m[1] << 9) | (m[2] << 18) | (exp_shared << 27)
