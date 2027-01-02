from std.math import acos, asin, atan2, cos, round, sin, sqrt
from std.sys import size_of
from math.vec import PI, TILE_WIDTH, TileF32, Vec3f

comptime TileBool = SIMD[DType.bool, TILE_WIDTH]
comptime TileI32 = SIMD[DType.int32, TILE_WIDTH]
comptime TileU32 = SIMD[DType.uint32, TILE_WIDTH]
comptime TileF64 = SIMD[DType.float64, TILE_WIDTH]
comptime F32x4 = SIMD[DType.float32, 4]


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
    var swap = (q << 31).lt(0)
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
    var large = ~abs(x).le(TileF32(8192.0))
    var k = round(x * TileF32(0.63661977236758134308))
    var r = k.fma(
        TileF32(-7.549789948768648e-8),
        k.fma(
            TileF32(-4.837512969970703125e-4),
            k.fma(TileF32(-1.5703125), x),
        ),
    )
    var k_fast = large.select(TileF32(0.0), k)
    var fast = _sincos_poly_quadrant(r, k_fast.cast[DType.int32]())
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
    def _weighted(self, b: Self, wa: Float32, wb: Float32) -> Self:
        var r = F32x4(self.x, self.y, self.z, self.w) * wa + F32x4(b.x, b.y, b.z, b.w) * wb
        return Self(r[0], r[1], r[2], r[3])

    @always_inline
    def nlerp(self, b: Self, t: Float32) -> Self:
        var d = self.dot(b)
        var s: Float32 = -1.0 if d < 0.0 else 1.0
        return self._weighted(b, Float32(1.0) - t, s * t).normalized()

    @always_inline
    def slerp(self, b: Self, t: Float32) -> Self:
        """Exact spherical linear interpolation with shortest-arc hemisphere alignment."""
        var d = self.dot(b)
        var s: Float32 = -1.0 if d < 0.0 else 1.0
        var ad = abs(d)
        if ad > Float32(0.99995):
            return self.nlerp(b, t)
        var theta = acos(min(ad, Float32(1.0)))
        # `normalized` divides out the common factor 1 / sin(theta) of both weights.
        return self._weighted(b, sin((Float32(1.0) - t) * theta), sin(t * theta) * s).normalized()

    @always_inline
    def rotate_vec3(self, v: Vec3f) -> Vec3f:
        var qv = Vec3f(self.x, self.y, self.z)
        var t = qv.cross(v) * Float32(2.0)
        return v + t * self.w + qv.cross(t)

    @always_inline
    def to_mat3x4(self, pos: Vec3f = Vec3f(0.0, 0.0, 0.0), scale: Vec3f = Vec3f(1.0, 1.0, 1.0)) -> Mat3x4:
        var q = F32x4(self.x, self.y, self.z, self.w)
        var q2 = q + q
        var sq = q * q2
        var diag = Float32(1.0) - (sq.shuffle[1, 0, 0, 3]() + sq.shuffle[2, 2, 1, 3]())
        var cross = q * q2.shuffle[1, 2, 0, 3]()  # xy, yz, zx
        var turn = q2.shuffle[2, 0, 1, 3]() * self.w  # wz, wx, wy
        var p = cross + turn
        var m = cross - turn
        var c0 = F32x4(diag[0], p[0], m[2], 0.0) * scale.x
        var c1 = F32x4(m[0], diag[1], p[1], 0.0) * scale.y
        var c2 = F32x4(p[2], m[1], diag[2], 0.0) * scale.z
        return Mat3x4(c0[0], c0[1], c0[2], c1[0], c1[1], c1[2], c2[0], c2[1], c2[2], pos.x, pos.y, pos.z)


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
        var a0 = F32x4(self.c0x, self.c0y, self.c0z, 0.0)
        var a1 = F32x4(self.c1x, self.c1y, self.c1z, 0.0)
        var a2 = F32x4(self.c2x, self.c2y, self.c2z, 0.0)
        var x = a0.fma(b.c0x, a1.fma(b.c0y, a2 * b.c0z))
        var y = a0.fma(b.c1x, a1.fma(b.c1y, a2 * b.c1z))
        var z = a0.fma(b.c2x, a1.fma(b.c2y, a2 * b.c2z))
        var w = a0.fma(b.c3x, a1.fma(b.c3y, a2.fma(b.c3z, F32x4(self.c3x, self.c3y, self.c3z, 0.0))))
        return Self(x[0], x[1], x[2], y[0], y[1], y[2], z[0], z[1], z[2], w[0], w[1], w[2])

    @always_inline
    def transform_point(self, p: Vec3f) -> Vec3f:
        return Vec3f(
            self.c0x * p.x + self.c1x * p.y + self.c2x * p.z + self.c3x,
            self.c0y * p.x + self.c1y * p.y + self.c2y * p.z + self.c3y,
            self.c0z * p.x + self.c1z * p.y + self.c2z * p.z + self.c3z,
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
    Negates the weight of b in lanes where dot(a, b) < 0 before blending and normalizing.
    """
    var dot = a.x.fma(b.x, a.y.fma(b.y, a.z.fma(b.z, a.w * b.w)))
    var tb = dot.lt(TileF32(0.0)).select(-t, t)
    var ta = TileF32(1.0) - t
    var rx = b.x.fma(tb, a.x * ta)
    var ry = b.y.fma(tb, a.y * ta)
    var rz = b.z.fma(tb, a.z * ta)
    var rw = b.w.fma(tb, a.w * ta)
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
