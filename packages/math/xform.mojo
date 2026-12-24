from std.math import acos, asin, atan2, cos, round, sin, sqrt
from std.sys import size_of
from math.vec import PI, TILE_WIDTH, TileF32, Vec3f

comptime TileBool = SIMD[DType.bool, TILE_WIDTH]
comptime TileI32 = SIMD[DType.int32, TILE_WIDTH]
comptime TileU32 = SIMD[DType.uint32, TILE_WIDTH]
comptime TileF64 = SIMD[DType.float64, TILE_WIDTH]


@always_inline
def _sincos_poly_quadrant(r: TileF32, q: TileI32) -> Tuple[TileF32, TileF32]:
    var r2 = r * r
    var s_poly = (r * r2).fma(
        r2.fma(
            r2.fma(TileF32(-1.9515295891e-4), TileF32(8.3321608736e-3)),
            TileF32(-1.6666654611e-1),
        ),
        r,
    )
    var c_poly = r2.fma(
        r2.fma(
            r2.fma(
                r2.fma(TileF32(2.443315711809948e-5), TileF32(-1.388731625493765e-3)),
                TileF32(4.166664568298827e-2),
            ),
            TileF32(-0.5),
        ),
        TileF32(1.0),
    )
    var swap = (q & 1).ne(0)
    var s_raw = swap.select(c_poly, s_poly)
    var c_raw = swap.select(s_poly, c_poly)
    var s_out = (q & 2).ne(0).select(-s_raw, s_raw)
    var c_out = ((q + 1) & 2).ne(0).select(-c_raw, c_raw)
    return (s_out, c_out)


@always_inline
def sincos_tile_fast(x: TileF32) -> Tuple[TileF32, TileF32]:
    """
    Pure freestanding 8-wide SIMD FMA Cody-Waite + minimax sincos (zero libm/PLT calls).

    Error bounds against Float64 reference evaluated on the Float32 input:
    - Fast path (|x| <= 8192 rad, including [-2*pi, 2*pi]): max abs error < 2e-7.
    - Large-angle Float64 Cody-Waite fallback (8192 < |x| <= 2e9 rad, including
      +-100_000_000 and +-123_456_792 rad): max abs error < 2e-7, finite in [-1, 1].
    - Beyond |x| > 2e9 rad (where Float32 ULP exceeds 256 rad), lanes are safely
      clamped to a bounded finite phase in [-1, 1] without integer overflow.
    """
    var large = abs(x).gt(TileF32(8192.0))
    var x_fast = large.select(TileF32(0.0), x)
    var k = round(x_fast * TileF32(0.63661977236758134308))
    var r = k.fma(
        TileF32(-7.549789948768648e-8),
        k.fma(
            TileF32(-4.837512969970703125e-4),
            k.fma(TileF32(-1.5703125), x_fast),
        ),
    )
    var fast = _sincos_poly_quadrant(r, k.cast[DType.int32]())
    if not large.reduce_or():
        return fast

    # Extended 3-term Float64 Cody-Waite reduction: P1 + P2 + P3 == pi/2 to 0 ULP,
    # with P1 and P2 truncated to 24-bit mantissas so k*P1 and k*P2 are exact for |k| < 2^29.
    var x64 = x.cast[DType.float64]()
    var in_range = abs(x64).le(TileF64(2.0e9))
    var x_safe = in_range.select(x64, TileF64(0.0))
    var k64 = round(x_safe * TileF64(0.63661977236758134308))
    var r64 = k64.fma(
        TileF64(1.7151244994428829e-15),
        k64.fma(
            TileF64(4.371138828673793e-8),
            k64.fma(TileF64(-1.5707963705062866), x_safe),
        ),
    )
    var q = (k64.cast[DType.int64]() & 3).cast[DType.int32]()
    var sc = _sincos_poly_quadrant(r64.cast[DType.float32](), q)
    var s_clamped = min(max(sc[0], TileF32(-1.0)), TileF32(1.0))
    var c_clamped = min(max(sc[1], TileF32(-1.0)), TileF32(1.0))
    return (large.select(s_clamped, fast[0]), large.select(c_clamped, fast[1]))


@fieldwise_init
struct Quat(TrivialRegisterPassable):
    """Scalar unit quaternion (x, y, z, w) for freestanding 3D transforms & skeletal animation."""
    var x: Float32
    var y: Float32
    var z: Float32
    var w: Float32

    @staticmethod
    @always_inline
    def identity() -> Self:
        return Self(0.0, 0.0, 0.0, 1.0)

    @staticmethod
    @always_inline
    def from_axis_angle(axis: Vec3f, angle_rad: Float32) -> Self:
        var n = axis.normalized()
        var half = angle_rad * Float32(0.5)
        var s = sin(half)
        var c = cos(half)
        return Self(n.x * s, n.y * s, n.z * s, c)

    @staticmethod
    @always_inline
    def from_yaw(yaw_rad: Float32) -> Self:
        var half = yaw_rad * Float32(0.5)
        return Self(0.0, sin(half), 0.0, cos(half))

    @staticmethod
    def from_axes(x: Vec3f, y: Vec3f) -> Self:
        """Rotation that takes +X to `x` and +Y as near to `y` as it gets, at any length. Identity if they are parallel."""
        var c = x.cross(y)
        if c.dot(c) <= Float32(1e-10) * x.dot(x) * y.dot(y):  # Rounding leaves some of the product of parallel axes.
            return Self.identity()
        var a = x.normalized()
        c = c.normalized()
        var b = c.cross(a)
        # Four expressions give the same rotation. The one with the largest divisor keeps the precision.
        if a.x + b.y + c.z > 0.0:
            return Self(b.z - c.y, c.x - a.z, a.y - b.x, 1.0 + a.x + b.y + c.z).normalized()
        if a.x >= b.y and a.x >= c.z:
            return Self(1.0 + a.x - b.y - c.z, a.y + b.x, a.z + c.x, b.z - c.y).normalized()
        if b.y >= c.z:
            return Self(a.y + b.x, 1.0 - a.x + b.y - c.z, b.z + c.y, c.x - a.z).normalized()
        return Self(a.z + c.x, b.z + c.y, 1.0 - a.x - b.y + c.z, a.y - b.x).normalized()

    @staticmethod
    @always_inline
    def from_euler_xyz(pitch_x: Float32, yaw_y: Float32, roll_z: Float32) -> Self:
        var sx = sin(pitch_x * Float32(0.5)); var cx = cos(pitch_x * Float32(0.5))
        var sy = sin(yaw_y * Float32(0.5));   var cy = cos(yaw_y * Float32(0.5))
        var sz = sin(roll_z * Float32(0.5));  var cz = cos(roll_z * Float32(0.5))
        return Self(
            sx * cy * cz + cx * sy * sz,
            cx * sy * cz - sx * cy * sz,
            cx * cy * sz + sx * sy * cz,
            cx * cy * cz - sx * sy * sz,
        ).normalized()

    @staticmethod
    def from_angles(pitch: Float32, yaw: Float32, roll: Float32) -> Self:
        """Radians about X, Y and Z: the roll first, then the pitch and then the yaw, all about the axes of the parent."""
        return Self.from_yaw(yaw).mul(
            Self(sin(pitch * 0.5), 0.0, 0.0, cos(pitch * 0.5)).mul(Self(0.0, 0.0, sin(roll * 0.5), cos(roll * 0.5)))
        )

    def angles(self) -> Vec3f:
        """The pitch, yaw and roll of `from_angles`. Looking straight up or down, all the turn counts as yaw."""
        var x = self.rotate_vec3(Vec3f(1.0, 0.0, 0.0))
        var y = self.rotate_vec3(Vec3f(0.0, 1.0, 0.0))
        var z = self.rotate_vec3(Vec3f(0.0, 0.0, 1.0))
        if abs(z.y) > 0.999999:
            return Vec3f(PI * Float32(-0.5 if z.y > 0.0 else 0.5), atan2(-x.z, x.x), 0.0)
        return Vec3f(asin(-z.y), atan2(z.x, z.z), atan2(x.y, y.y))

    @always_inline
    def dot(self, b: Self) -> Float32:
        return self.x * b.x + self.y * b.y + self.z * b.z + self.w * b.w

    @always_inline
    def normalized(self) -> Self:
        var l2 = self.x * self.x + self.y * self.y + self.z * self.z + self.w * self.w
        if l2 <= Float32(1e-20):
            return Self.identity()
        var inv = Float32(1.0) / sqrt(l2)
        return Self(self.x * inv, self.y * inv, self.z * inv, self.w * inv)

    @always_inline
    def conjugate(self) -> Self:
        return Self(-self.x, -self.y, -self.z, self.w)

    @always_inline
    def mul(self, b: Self) -> Self:
        return Self(
            self.w * b.x + self.x * b.w + self.y * b.z - self.z * b.y,
            self.w * b.y - self.x * b.z + self.y * b.w + self.z * b.x,
            self.w * b.z + self.x * b.y - self.y * b.x + self.z * b.w,
            self.w * b.w - self.x * b.x - self.y * b.y - self.z * b.z,
        )

    @always_inline
    def nlerp(self, b: Self, t: Float32) -> Self:
        var d = self.dot(b)
        var s: Float32 = -1.0 if d < 0.0 else 1.0
        var om = Float32(1.0) - t
        return Self(
            self.x * om + (b.x * s) * t,
            self.y * om + (b.y * s) * t,
            self.z * om + (b.z * s) * t,
            self.w * om + (b.w * s) * t,
        ).normalized()

    @always_inline
    def slerp(self, b: Self, t: Float32) -> Self:
        """Exact spherical linear interpolation with shortest-arc hemisphere alignment."""
        var d = self.dot(b)
        var s: Float32 = -1.0 if d < 0.0 else 1.0
        var ad = abs(d)
        if ad > Float32(0.99995):
            return self.nlerp(b, t)
        var theta = acos(min(ad, Float32(1.0)))
        var inv_sin = Float32(1.0) / sin(theta)
        var w0 = sin((Float32(1.0) - t) * theta) * inv_sin
        var w1 = sin(t * theta) * inv_sin * s
        return Self(
            self.x * w0 + b.x * w1,
            self.y * w0 + b.y * w1,
            self.z * w0 + b.z * w1,
            self.w * w0 + b.w * w1,
        ).normalized()

    @always_inline
    def rotate_vec3(self, v: Vec3f) -> Vec3f:
        var qv = Vec3f(self.x, self.y, self.z)
        var t = qv.cross(v) * Float32(2.0)
        return v + t * self.w + qv.cross(t)

    @always_inline
    def to_mat3x4(self, pos: Vec3f = Vec3f(0.0, 0.0, 0.0), scale: Vec3f = Vec3f(1.0, 1.0, 1.0)) -> Mat3x4:
        var xx = self.x * self.x; var yy = self.y * self.y; var zz = self.z * self.z
        var xy = self.x * self.y; var xz = self.x * self.z; var yz = self.y * self.z
        var wx = self.w * self.x; var wy = self.w * self.y; var wz = self.w * self.z
        return Mat3x4(
            (Float32(1.0) - Float32(2.0) * (yy + zz)) * scale.x,
            (Float32(2.0) * (xy + wz)) * scale.x,
            (Float32(2.0) * (xz - wy)) * scale.x,
            (Float32(2.0) * (xy - wz)) * scale.y,
            (Float32(1.0) - Float32(2.0) * (xx + zz)) * scale.y,
            (Float32(2.0) * (yz + wx)) * scale.y,
            (Float32(2.0) * (xz + wy)) * scale.z,
            (Float32(2.0) * (yz - wx)) * scale.z,
            (Float32(1.0) - Float32(2.0) * (xx + yy)) * scale.z,
            pos.x, pos.y, pos.z,
        )


@fieldwise_init
struct QuatTile(TrivialRegisterPassable):
    """8-wide SoA unit quaternion tile (x, y, z, w)."""
    var x: TileF32
    var y: TileF32
    var z: TileF32
    var w: TileF32

    @staticmethod
    @always_inline
    def identity() -> Self:
        return Self(TileF32(0.0), TileF32(0.0), TileF32(0.0), TileF32(1.0))


@fieldwise_init
struct Mat3x4(TrivialRegisterPassable):
    """48-byte column-major 3x4 affine transform (c0..c2 linear basis, c3 translation)."""
    var c0x: Float32
    var c0y: Float32
    var c0z: Float32
    var c1x: Float32
    var c1y: Float32
    var c1z: Float32
    var c2x: Float32
    var c2y: Float32
    var c2z: Float32
    var c3x: Float32
    var c3y: Float32
    var c3z: Float32

    @staticmethod
    @always_inline
    def identity() -> Self:
        return Self(
            1.0, 0.0, 0.0,
            0.0, 1.0, 0.0,
            0.0, 0.0, 1.0,
            0.0, 0.0, 0.0,
        )

    def inverse_affine(self) -> Self:
        """
        Cofactor inverse in Float64. A matrix that is singular to Float32 precision,
        |det| <= 2^-22 times the permanent of the absolute entries, gives identity.
        """
        var a00 = Float64(self.c0x); var a01 = Float64(self.c1x); var a02 = Float64(self.c2x)
        var a10 = Float64(self.c0y); var a11 = Float64(self.c1y); var a12 = Float64(self.c2y)
        var a20 = Float64(self.c0z); var a21 = Float64(self.c1z); var a22 = Float64(self.c2z)

        var i00 = a11 * a22 - a12 * a21
        var i10 = a12 * a20 - a10 * a22
        var i20 = a10 * a21 - a11 * a20
        var det = a00 * i00 + a01 * i10 + a02 * i20
        # Same degree in the scale of the matrix as det, so the test is scale free.
        var perm = (
            abs(a00) * (abs(a11 * a22) + abs(a12 * a21))
            + abs(a01) * (abs(a12 * a20) + abs(a10 * a22))
            + abs(a02) * (abs(a10 * a21) + abs(a11 * a20))
        )
        if not (abs(det) > perm * 2.384185791015625e-7):
            return Self.identity()
        var inv_det = 1.0 / det
        i00 *= inv_det
        i10 *= inv_det
        i20 *= inv_det
        var i01 = (a02 * a21 - a01 * a22) * inv_det
        var i11 = (a00 * a22 - a02 * a20) * inv_det
        var i21 = (a01 * a20 - a00 * a21) * inv_det
        var i02 = (a01 * a12 - a02 * a11) * inv_det
        var i12 = (a02 * a10 - a00 * a12) * inv_det
        var i22 = (a00 * a11 - a01 * a10) * inv_det

        var tx = Float64(self.c3x); var ty = Float64(self.c3y); var tz = Float64(self.c3z)
        return Self(
            Float32(i00), Float32(i10), Float32(i20),
            Float32(i01), Float32(i11), Float32(i21),
            Float32(i02), Float32(i12), Float32(i22),
            Float32(-(i00 * tx + i01 * ty + i02 * tz)),
            Float32(-(i10 * tx + i11 * ty + i12 * tz)),
            Float32(-(i20 * tx + i21 * ty + i22 * tz)),
        )

    @always_inline
    def mul(self, b: Self) -> Self:
        return Self(
            self.c0x * b.c0x + self.c1x * b.c0y + self.c2x * b.c0z,
            self.c0y * b.c0x + self.c1y * b.c0y + self.c2y * b.c0z,
            self.c0z * b.c0x + self.c1z * b.c0y + self.c2z * b.c0z,
            self.c0x * b.c1x + self.c1x * b.c1y + self.c2x * b.c1z,
            self.c0y * b.c1x + self.c1y * b.c1y + self.c2y * b.c1z,
            self.c0z * b.c1x + self.c1z * b.c1y + self.c2z * b.c1z,
            self.c0x * b.c2x + self.c1x * b.c2y + self.c2x * b.c2z,
            self.c0y * b.c2x + self.c1y * b.c2y + self.c2y * b.c2z,
            self.c0z * b.c2x + self.c1z * b.c2y + self.c2z * b.c2z,
            self.c0x * b.c3x + self.c1x * b.c3y + self.c2x * b.c3z + self.c3x,
            self.c0y * b.c3x + self.c1y * b.c3y + self.c2y * b.c3z + self.c3y,
            self.c0z * b.c3x + self.c1z * b.c3y + self.c2z * b.c3z + self.c3z,
        )

    @always_inline
    def transform_point(self, p: Vec3f) -> Vec3f:
        return Vec3f(
            self.c0x * p.x + self.c1x * p.y + self.c2x * p.z + self.c3x,
            self.c0y * p.x + self.c1y * p.y + self.c2y * p.z + self.c3y,
            self.c0z * p.x + self.c1z * p.y + self.c2z * p.z + self.c3z,
        )

    @always_inline
    def transform_dir(self, d: Vec3f) -> Vec3f:
        return Vec3f(
            self.c0x * d.x + self.c1x * d.y + self.c2x * d.z,
            self.c0y * d.x + self.c1y * d.y + self.c2y * d.z,
            self.c0z * d.x + self.c1z * d.y + self.c2z * d.z,
        )


@fieldwise_init
struct Mat3x4Tile(TrivialRegisterPassable):
    """8-wide SoA column-major 3x4 affine transform tile (12 TileF32 registers)."""
    var c0x: TileF32
    var c0y: TileF32
    var c0z: TileF32
    var c1x: TileF32
    var c1y: TileF32
    var c1z: TileF32
    var c2x: TileF32
    var c2y: TileF32
    var c2z: TileF32
    var c3x: TileF32
    var c3y: TileF32
    var c3z: TileF32

    @staticmethod
    @always_inline
    def identity() -> Self:
        var z = TileF32(0.0)
        var o = TileF32(1.0)
        return Self(o, z, z, z, o, z, z, z, o, z, z, z)

    @always_inline
    def extract_lane(self, lane: Int) -> Mat3x4:
        return Mat3x4(
            self.c0x[lane], self.c0y[lane], self.c0z[lane],
            self.c1x[lane], self.c1y[lane], self.c1z[lane],
            self.c2x[lane], self.c2y[lane], self.c2z[lane],
            self.c3x[lane], self.c3y[lane], self.c3z[lane],
        )


@fieldwise_init
struct AabbTile(TrivialRegisterPassable):
    """8-wide SoA axis-aligned bounding box tile."""
    var min_x: TileF32
    var min_y: TileF32
    var min_z: TileF32
    var max_x: TileF32
    var max_y: TileF32
    var max_z: TileF32


@always_inline
def _norm_plane(nx: Float32, ny: Float32, nz: Float32, d: Float32) -> SIMD[DType.float32, 4]:
    var len_sq = nx * nx + ny * ny + nz * nz
    if len_sq <= 1e-20:
        return SIMD[DType.float32, 4](0.0, 0.0, 0.0, 0.0)
    var inv = Float32(1.0) / sqrt(len_sq)
    return SIMD[DType.float32, 4](nx * inv, ny * inv, nz * inv, d * inv)


@fieldwise_init
struct FrustumSIMD(TrivialRegisterPassable):
    """
    128-byte (2 cache lines) frustum holding 6 normalized inward-facing planes
    (nx*x + ny*y + nz*z + d >= 0 inside) in lanes 0..5 for 8-wide SIMD culling.
    """
    var nx: TileF32
    var ny: TileF32
    var nz: TileF32
    var d: TileF32

    @staticmethod
    @always_inline
    def from_planes(
        p0_nx: Float32, p0_ny: Float32, p0_nz: Float32, p0_d: Float32,
        p1_nx: Float32, p1_ny: Float32, p1_nz: Float32, p1_d: Float32,
        p2_nx: Float32, p2_ny: Float32, p2_nz: Float32, p2_d: Float32,
        p3_nx: Float32, p3_ny: Float32, p3_nz: Float32, p3_d: Float32,
        p4_nx: Float32, p4_ny: Float32, p4_nz: Float32, p4_d: Float32,
        p5_nx: Float32, p5_ny: Float32, p5_nz: Float32, p5_d: Float32,
    ) -> Self:
        var q0 = _norm_plane(p0_nx, p0_ny, p0_nz, p0_d)
        var q1 = _norm_plane(p1_nx, p1_ny, p1_nz, p1_d)
        var q2 = _norm_plane(p2_nx, p2_ny, p2_nz, p2_d)
        var q3 = _norm_plane(p3_nx, p3_ny, p3_nz, p3_d)
        var q4 = _norm_plane(p4_nx, p4_ny, p4_nz, p4_d)
        var q5 = _norm_plane(p5_nx, p5_ny, p5_nz, p5_d)
        return Self(
            TileF32(q0[0], q1[0], q2[0], q3[0], q4[0], q5[0], 0.0, 0.0),
            TileF32(q0[1], q1[1], q2[1], q3[1], q4[1], q5[1], 0.0, 0.0),
            TileF32(q0[2], q1[2], q2[2], q3[2], q4[2], q5[2], 0.0, 0.0),
            TileF32(q0[3], q1[3], q2[3], q3[3], q4[3], q5[3], 0.0, 0.0),
        )

    @staticmethod
    @always_inline
    def from_box(
        min_x: Float32,
        min_y: Float32,
        min_z: Float32,
        max_x: Float32,
        max_y: Float32,
        max_z: Float32,
    ) -> Self:
        """Constructs an exact axis-aligned 6-plane frustum covering [min, max]."""
        return Self(
            TileF32(1.0, -1.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0),
            TileF32(0.0, 0.0, 1.0, -1.0, 0.0, 0.0, 0.0, 0.0),
            TileF32(0.0, 0.0, 0.0, 0.0, 1.0, -1.0, 0.0, 0.0),
            TileF32(-min_x, max_x, -min_y, max_y, -min_z, max_z, 0.0, 0.0),
        )

    @staticmethod
    @always_inline
    def from_view_proj(
        m0: Float32, m1: Float32, m2: Float32, m3: Float32,
        m4: Float32, m5: Float32, m6: Float32, m7: Float32,
        m8: Float32, m9: Float32, m10: Float32, m11: Float32,
        m12: Float32, m13: Float32, m14: Float32, m15: Float32,
        vulkan_depth: Bool = True,
    ) -> Self:
        """Gribb-Hartmann frustum extraction from a column-major 4x4 ViewProj matrix."""
        var n_nx = m2 if vulkan_depth else (m3 + m2)
        var n_ny = m6 if vulkan_depth else (m7 + m6)
        var n_nz = m10 if vulkan_depth else (m11 + m10)
        var n_d = m14 if vulkan_depth else (m15 + m14)
        return Self.from_planes(
            m3 + m0, m7 + m4, m11 + m8, m15 + m12,   # Left
            m3 - m0, m7 - m4, m11 - m8, m15 - m12,   # Right
            m3 + m1, m7 + m5, m11 + m9, m15 + m13,   # Bottom
            m3 - m1, m7 - m5, m11 - m9, m15 - m13,   # Top
            n_nx, n_ny, n_nz, n_d,                   # Near
            m3 - m2, m7 - m6, m11 - m10, m15 - m14,  # Far
        )


@always_inline
def quat_normalize_tile(q: QuatTile) -> QuatTile:
    """8-wide SIMD quaternion normalization with degenerate-zero identity fallback."""
    var len_sq = q.x.fma(q.x, q.y.fma(q.y, q.z.fma(q.z, q.w * q.w)))
    var valid = len_sq.gt(TileF32(1e-20))
    var safe_sq = valid.select(len_sq, TileF32(1.0))
    var inv = TileF32(1.0) / sqrt(safe_sq)
    return QuatTile(
        valid.select(q.x * inv, TileF32(0.0)),
        valid.select(q.y * inv, TileF32(0.0)),
        valid.select(q.z * inv, TileF32(0.0)),
        valid.select(q.w * inv, TileF32(1.0)),
    )


@always_inline
def quat_nlerp_tile(a: QuatTile, b: QuatTile, t: TileF32) -> QuatTile:
    """
    8-wide shortest-path normalized linear quaternion interpolation.
    Flips sign of b lanes where dot(a, b) < 0 before blending and normalizing.
    """
    var dot = a.x.fma(b.x, a.y.fma(b.y, a.z.fma(b.z, a.w * b.w)))
    var flip = dot.lt(TileF32(0.0))
    var bx = flip.select(-b.x, b.x)
    var by = flip.select(-b.y, b.y)
    var bz = flip.select(-b.z, b.z)
    var bw = flip.select(-b.w, b.w)
    var one_m_t = TileF32(1.0) - t
    var rx = bx.fma(t, a.x * one_m_t)
    var ry = by.fma(t, a.y * one_m_t)
    var rz = bz.fma(t, a.z * one_m_t)
    var rw = bw.fma(t, a.w * one_m_t)
    return quat_normalize_tile(QuatTile(rx, ry, rz, rw))


@always_inline
def quat_mul_tile(a: QuatTile, b: QuatTile) -> QuatTile:
    """8-wide SIMD Hamilton product a * b."""
    var rx = a.w.fma(b.x, a.x.fma(b.w, a.y.fma(b.z, -(a.z * b.y))))
    var ry = a.w.fma(b.y, a.y.fma(b.w, a.z.fma(b.x, -(a.x * b.z))))
    var rz = a.w.fma(b.z, a.z.fma(b.w, a.x.fma(b.y, -(a.y * b.x))))
    var rw = a.w.fma(b.w, -(a.x.fma(b.x, a.y.fma(b.y, a.z * b.z))))
    return QuatTile(rx, ry, rz, rw)


@always_inline
def quat_rotate_vec3_tile(
    q: QuatTile,
    vx: TileF32,
    vy: TileF32,
    vz: TileF32,
) -> Tuple[TileF32, TileF32, TileF32]:
    """8-wide SIMD vector rotation by unit quaternion: v' = v + w*t + cross(q.xyz, t)."""
    var two = TileF32(2.0)
    var tx = two * q.y.fma(vz, -(q.z * vy))
    var ty = two * q.z.fma(vx, -(q.x * vz))
    var tz = two * q.x.fma(vy, -(q.y * vx))
    var cx = q.y.fma(tz, -(q.z * ty))
    var cy = q.z.fma(tx, -(q.x * tz))
    var cz = q.x.fma(ty, -(q.y * tx))
    var rx = q.w.fma(tx, vx + cx)
    var ry = q.w.fma(ty, vy + cy)
    var rz = q.w.fma(tz, vz + cz)
    return (rx, ry, rz)


@always_inline
def quat_from_yaw_tile(yaw: TileF32) -> QuatTile:
    """8-wide SIMD unit quaternion for right-handed rotation around +Y (zero libm)."""
    var sc = sincos_tile_fast(yaw * TileF32(0.5))
    var z = TileF32(0.0)
    return QuatTile(z, sc[0], z, sc[1])


@always_inline
def quat_to_mat3x4_tile(
    q: QuatTile,
    px: TileF32,
    py: TileF32,
    pz: TileF32,
    sx: TileF32,
    sy: TileF32,
    sz: TileF32,
) -> Mat3x4Tile:
    """8-wide SIMD TRS (unit QuatTile + translation + scale) -> column-major Mat3x4Tile."""
    var x2 = q.x + q.x
    var y2 = q.y + q.y
    var z2 = q.z + q.z

    var xx = q.x * x2
    var yy = q.y * y2
    var zz = q.z * z2
    var xy = q.x * y2
    var xz = q.x * z2
    var yz = q.y * z2
    var wx = q.w * x2
    var wy = q.w * y2
    var wz = q.w * z2

    var one = TileF32(1.0)
    return Mat3x4Tile(
        (one - (yy + zz)) * sx, (xy + wz) * sx, (xz - wy) * sx,
        (xy - wz) * sy, (one - (xx + zz)) * sy, (yz + wx) * sy,
        (xz + wy) * sz, (yz - wx) * sz, (one - (xx + yy)) * sz,
        px, py, pz,
    )


@always_inline
def mat3x4_mul_tile(parent: Mat3x4Tile, child: Mat3x4Tile) -> Mat3x4Tile:
    """8-wide SIMD hierarchical affine composition: world = parent * child."""
    var c0x = parent.c0x.fma(child.c0x, parent.c1x.fma(child.c0y, parent.c2x * child.c0z))
    var c0y = parent.c0y.fma(child.c0x, parent.c1y.fma(child.c0y, parent.c2y * child.c0z))
    var c0z = parent.c0z.fma(child.c0x, parent.c1z.fma(child.c0y, parent.c2z * child.c0z))

    var c1x = parent.c0x.fma(child.c1x, parent.c1x.fma(child.c1y, parent.c2x * child.c1z))
    var c1y = parent.c0y.fma(child.c1x, parent.c1y.fma(child.c1y, parent.c2y * child.c1z))
    var c1z = parent.c0z.fma(child.c1x, parent.c1z.fma(child.c1y, parent.c2z * child.c1z))

    var c2x = parent.c0x.fma(child.c2x, parent.c1x.fma(child.c2y, parent.c2x * child.c2z))
    var c2y = parent.c0y.fma(child.c2x, parent.c1y.fma(child.c2y, parent.c2y * child.c2z))
    var c2z = parent.c0z.fma(child.c2x, parent.c1z.fma(child.c2y, parent.c2z * child.c2z))

    var c3x = parent.c0x.fma(child.c3x, parent.c1x.fma(child.c3y, parent.c2x.fma(child.c3z, parent.c3x)))
    var c3y = parent.c0y.fma(child.c3x, parent.c1y.fma(child.c3y, parent.c2y.fma(child.c3z, parent.c3y)))
    var c3z = parent.c0z.fma(child.c3x, parent.c1z.fma(child.c3y, parent.c2z.fma(child.c3z, parent.c3z)))

    return Mat3x4Tile(c0x, c0y, c0z, c1x, c1y, c1z, c2x, c2y, c2z, c3x, c3y, c3z)


@always_inline
def aabb_transform_tile(m: Mat3x4Tile, aabb: AabbTile) -> AabbTile:
    """8-wide Arvo abs-matrix AABB transform (exact under rotation, shear, negative scale)."""
    var half = TileF32(0.5)
    var cx = (aabb.min_x + aabb.max_x) * half
    var cy = (aabb.min_y + aabb.max_y) * half
    var cz = (aabb.min_z + aabb.max_z) * half
    var ex = (aabb.max_x - aabb.min_x) * half
    var ey = (aabb.max_y - aabb.min_y) * half
    var ez = (aabb.max_z - aabb.min_z) * half

    var tcx = m.c0x.fma(cx, m.c1x.fma(cy, m.c2x.fma(cz, m.c3x)))
    var tcy = m.c0y.fma(cx, m.c1y.fma(cy, m.c2y.fma(cz, m.c3y)))
    var tcz = m.c0z.fma(cx, m.c1z.fma(cy, m.c2z.fma(cz, m.c3z)))

    var tex = abs(m.c0x).fma(ex, abs(m.c1x).fma(ey, abs(m.c2x) * ez))
    var tey = abs(m.c0y).fma(ex, abs(m.c1y).fma(ey, abs(m.c2y) * ez))
    var tez = abs(m.c0z).fma(ex, abs(m.c1z).fma(ey, abs(m.c2z) * ez))

    return AabbTile(tcx - tex, tcy - tey, tcz - tez, tcx + tex, tcy + tey, tcz + tez)


@always_inline
def aabb_overlap_tile(a: AabbTile, b: AabbTile) -> TileBool:
    """8-wide closed-interval AABB overlap predicate."""
    return (
        a.min_x.le(b.max_x)
        & a.max_x.ge(b.min_x)
        & a.min_y.le(b.max_y)
        & a.max_y.ge(b.min_y)
        & a.min_z.le(b.max_z)
        & a.max_z.ge(b.min_z)
    )


@always_inline
def aabb_sphere_overlap_tile(
    aabb: AabbTile,
    cx: TileF32,
    cy: TileF32,
    cz: TileF32,
    radius_sq: TileF32,
) -> TileBool:
    """8-wide AABB-sphere overlap check via clamped closest-point squared distance."""
    var px = min(max(cx, aabb.min_x), aabb.max_x)
    var py = min(max(cy, aabb.min_y), aabb.max_y)
    var pz = min(max(cz, aabb.min_z), aabb.max_z)
    var dx = cx - px
    var dy = cy - py
    var dz = cz - pz
    return dx.fma(dx, dy.fma(dy, dz * dz)).le(radius_sq)


@always_inline
def _frustum_plane_pass(
    aabb: AabbTile,
    nx: Float32,
    ny: Float32,
    nz: Float32,
    d: Float32,
) -> TileBool:
    var px = aabb.max_x if nx >= 0.0 else aabb.min_x
    var py = aabb.max_y if ny >= 0.0 else aabb.min_y
    var pz = aabb.max_z if nz >= 0.0 else aabb.min_z
    return px.fma(TileF32(nx), py.fma(TileF32(ny), pz.fma(TileF32(nz), TileF32(d)))).ge(TileF32(0.0))


@always_inline
def frustum_test_aabb_tile(frustum: FrustumSIMD, aabb: AabbTile) -> TileBool:
    """
    8-wide SIMD frustum-AABB culling via scalar-sign p-vertex selection (18 FMAs total).
    Returns True for each lane whose AABB intersects or lies inside all 6 planes.
    """
    var inside = _frustum_plane_pass(aabb, frustum.nx[0], frustum.ny[0], frustum.nz[0], frustum.d[0])
    inside &= _frustum_plane_pass(aabb, frustum.nx[1], frustum.ny[1], frustum.nz[1], frustum.d[1])
    inside &= _frustum_plane_pass(aabb, frustum.nx[2], frustum.ny[2], frustum.nz[2], frustum.d[2])
    inside &= _frustum_plane_pass(aabb, frustum.nx[3], frustum.ny[3], frustum.nz[3], frustum.d[3])
    inside &= _frustum_plane_pass(aabb, frustum.nx[4], frustum.ny[4], frustum.nz[4], frustum.d[4])
    inside &= _frustum_plane_pass(aabb, frustum.nx[5], frustum.ny[5], frustum.nz[5], frustum.d[5])
    return inside


def verify_xform_layouts():
    comptime assert size_of[Mat3x4]() == 48, "Mat3x4 must be 48 bytes"
    comptime assert size_of[FrustumSIMD]() == 128, "FrustumSIMD must be 128 bytes"
    comptime assert size_of[Vec3f]() == 12, "Vec3f must be 12 bytes"
