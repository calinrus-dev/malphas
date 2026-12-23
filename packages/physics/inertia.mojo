"""Analytical local & world inverse inertia tensors, quaternion integration, and rotated AABB extents."""

from std.math import cos, sin, sqrt
from math.vec import TILE_WIDTH, Vec3Lanes, Vec3f
from math.xform import Quat
from .types import (
    ColliderShape,
    SHAPE_BOX,
    SHAPE_CAPSULE,
    SHAPE_PLANE,
    SHAPE_SPHERE,
    collider_shape_from_raw,
)


@always_inline
def is_identity_quat(q: Quat) -> Bool:
    """Whether a unit quaternion turns by less than 2e-7 rad, the Float32 resolution of a rotation.

    The test reads the vector part: `w` cannot tell 0 from 0.16 degrees, which moves the end of
    a 10 m box by 28 mm.
    """
    return q.x * q.x + q.y * q.y + q.z * q.z <= Float32(1e-14)


@always_inline
def _inverse_moment(i: Float32) -> Float32:
    return Float32(1.0) / i if i > Float32(0.0) else Float32(0.0)


def compute_shape_inv_inertia(shape: ColliderShape, mass: Float32) -> Vec3f:
    """Diagonal local-space inverse inertia tensor of a solid `ColliderShape`, exact at any size."""
    if mass <= Float32(0.0):
        return Vec3f(0.0, 0.0, 0.0)
    match shape:
        case ColliderShape.plane(_):
            return Vec3f(0.0, 0.0, 0.0)
        case ColliderShape.sphere(s):
            var inv_s = _inverse_moment(Float32(0.4) * mass * s.radius * s.radius)
            return Vec3f(inv_s, inv_s, inv_s)
        case ColliderShape.capsule(c):
            var r = c.radius
            var hh = c.half_height
            var h = hh * Float32(2.0)
            var r2 = r * r
            var denom = h + Float32(4.0 / 3.0) * r
            var m_cyl = mass * (h / denom)
            var m_sph = mass - m_cyl
            var iy = m_cyl * Float32(0.5) * r2 + m_sph * Float32(0.4) * r2
            var ix = (
                m_cyl * (h * h * Float32(1.0 / 12.0) + Float32(0.25) * r2)
                + m_sph * (Float32(0.4) * r2 + hh * hh + Float32(0.75) * hh * r)
            )
            return Vec3f(_inverse_moment(ix), _inverse_moment(iy), _inverse_moment(ix))
        case ColliderShape.box(b):
            var xx = b.half_extents.x * b.half_extents.x
            var yy = b.half_extents.y * b.half_extents.y
            var zz = b.half_extents.z * b.half_extents.z
            var c = mass * Float32(1.0 / 3.0)
            return Vec3f(_inverse_moment(c * (yy + zz)), _inverse_moment(c * (xx + zz)), _inverse_moment(c * (xx + yy)))


def compute_local_inv_inertia(
    shape: UInt32,
    hx: Float32,
    hy: Float32,
    hz: Float32,
    mass: Float32,
) -> Vec3f:
    """Computes exact analytical diagonal local-space inverse inertia tensor (inv_ix, inv_iy, inv_iz)."""
    return compute_shape_inv_inertia(collider_shape_from_raw(shape, Vec3f(hx, hy, hz)), mass)


@always_inline
def world_inv_inertia_mul(q: Quat, inv_i_local: Vec3f, torque_or_imp: Vec3f) -> Vec3f:
    """Computes exact (R * I_local^-1 * R^T) * v with zero 3x3 matrix storage."""
    if inv_i_local.x <= Float32(0.0) and inv_i_local.y <= Float32(0.0) and inv_i_local.z <= Float32(0.0):
        return Vec3f(0.0, 0.0, 0.0)
    if is_identity_quat(q):
        return Vec3f(
            torque_or_imp.x * inv_i_local.x,
            torque_or_imp.y * inv_i_local.y,
            torque_or_imp.z * inv_i_local.z,
        )
    var local_v = q.conjugate().rotate_vec3(torque_or_imp)
    var scaled = Vec3f(
        local_v.x * inv_i_local.x,
        local_v.y * inv_i_local.y,
        local_v.z * inv_i_local.z,
    )
    return q.rotate_vec3(scaled)


@fieldwise_init
struct SymMat3f(TrivialRegisterPassable):
    """Symmetric 3x3 matrix, used for world-space inverse inertia."""
    var xx: Float32
    var yy: Float32
    var zz: Float32
    var xy: Float32
    var xz: Float32
    var yz: Float32

    @always_inline
    def mul(self, v: Vec3f) -> Vec3f:
        return Vec3f(
            self.xx * v.x + self.xy * v.y + self.xz * v.z,
            self.xy * v.x + self.yy * v.y + self.yz * v.z,
            self.xz * v.x + self.yz * v.y + self.zz * v.z,
        )


@fieldwise_init
struct SymMat3Lanes[W: SIMDLength](TrivialRegisterPassable):
    """`W` symmetric 3x3 matrices in SoA form."""
    var xx: SIMD[DType.float32, Self.W]
    var yy: SIMD[DType.float32, Self.W]
    var zz: SIMD[DType.float32, Self.W]
    var xy: SIMD[DType.float32, Self.W]
    var xz: SIMD[DType.float32, Self.W]
    var yz: SIMD[DType.float32, Self.W]

    @always_inline
    def mul(self, v: Vec3Lanes[Self.W]) -> Vec3Lanes[Self.W]:
        return Vec3Lanes[Self.W](
            self.xx.fma(v.x, self.xy.fma(v.y, self.xz * v.z)),
            self.xy.fma(v.x, self.yy.fma(v.y, self.yz * v.z)),
            self.xz.fma(v.x, self.yz.fma(v.y, self.zz * v.z)),
        )


comptime SymMat3Tile = SymMat3Lanes[TILE_WIDTH]


@always_inline
def axis_inv_inertia(q: Quat, inv_i_local: Vec3f, axis_world: Vec3f) -> Float32:
    """Exact scalar inverse moment of inertia (1 / (u^T * I_world * u)) for 1-DOF rotation about `axis_world`."""
    if inv_i_local.x <= Float32(0.0) and inv_i_local.y <= Float32(0.0) and inv_i_local.z <= Float32(0.0):
        return Float32(0.0)
    var u_loc = axis_world if is_identity_quat(q) else q.conjugate().rotate_vec3(axis_world)
    var iu = Float32(0.0)
    if inv_i_local.x > Float32(0.0):
        iu += (u_loc.x * u_loc.x) / inv_i_local.x
    if inv_i_local.y > Float32(0.0):
        iu += (u_loc.y * u_loc.y) / inv_i_local.y
    if inv_i_local.z > Float32(0.0):
        iu += (u_loc.z * u_loc.z) / inv_i_local.z
    return Float32(1.0) / iu if iu > Float32(1e-8) else Float32(0.0)


@always_inline
def integrate_quat(q: Quat, w: Vec3f, dt: Float32) -> Quat:
    """Turns `q` by the constant world angular velocity `w` during `dt` (exact exponential map)."""
    var rate = w.length()
    if rate <= Float32(0.0):
        return q
    return rotate_quat_by_axis_angle(q, w * (Float32(1.0) / rate), rate * dt)


def _asin_f32(x: Float32) -> Float32:
    """Cephes minimax arcsine on [0, 1], relative error below 3e-7, no libm call."""
    var far = x > Float32(0.5)
    var z = (Float32(1.0) - x) * Float32(0.5) if far else x * x
    var r = sqrt(z) if far else x
    var p = Float32(4.2163199048e-2)
    p = p * z + Float32(2.4181311049e-2)
    p = p * z + Float32(4.5470025998e-2)
    p = p * z + Float32(7.4953002686e-2)
    p = p * z + Float32(1.6666752422e-1)
    var a = r + r * z * p
    return Float32(1.5707963267948966) - a * Float32(2.0) if far else a


def rotation_vector(q: Quat) -> Vec3f:
    """Axis times angle of the shortest turn of a unit quaternion (its logarithm, doubled)."""
    var v = Vec3f(q.x, q.y, q.z) if q.w >= Float32(0.0) else Vec3f(-q.x, -q.y, -q.z)
    var c = abs(q.w)
    var s = v.length()
    if s <= Float32(1e-12):
        return v * Float32(2.0)
    # Each half of the range reads the component that still resolves the angle.
    var half = _asin_f32(s) if s < c else Float32(1.5707963267948966) - _asin_f32(c)
    return v * (Float32(2.0) * half / s)


@always_inline
def rotate_quat_by_axis_angle(q: Quat, unit_axis: Vec3f, angle_rad: Float32) -> Quat:
    """Pre-multiplies unit quaternion `q` by a world-space incremental rotation about `unit_axis`."""
    if angle_rad == Float32(0.0):
        return q
    var half = angle_rad * Float32(0.5)
    var s = sin(half)
    var c = cos(half)
    var dq = Quat(unit_axis.x * s, unit_axis.y * s, unit_axis.z * s, c)
    return dq.mul(q).normalized()


@always_inline
def shape_world_aabb_extents(shape: ColliderShape, q: Quat) -> Vec3f:
    """Exhaustive world-space AABB half-extents over `ColliderShape`."""
    match shape:
        case ColliderShape.sphere(s):
            return Vec3f(s.radius, s.radius, s.radius)
        case ColliderShape.plane(p):
            return p.normal
        case ColliderShape.capsule(c):
            if is_identity_quat(q):
                return Vec3f(c.radius, c.half_height + c.radius, c.radius)
            var u = q.rotate_vec3(Vec3f(0.0, 1.0, 0.0))
            return Vec3f(
                abs(u.x) * c.half_height + c.radius,
                abs(u.y) * c.half_height + c.radius,
                abs(u.z) * c.half_height + c.radius,
            )
        case ColliderShape.box(b):
            var hx = b.half_extents.x
            var hy = b.half_extents.y
            var hz = b.half_extents.z
            if is_identity_quat(q):
                return b.half_extents
            var xx = q.x * q.x; var yy = q.y * q.y; var zz = q.z * q.z
            var xy = q.x * q.y; var xz = q.x * q.z; var yz = q.y * q.z
            var wx = q.w * q.x; var wy = q.w * q.y; var wz = q.w * q.z
            var r00 = Float32(1.0) - Float32(2.0) * (yy + zz)
            var r01 = Float32(2.0) * (xy - wz)
            var r02 = Float32(2.0) * (xz + wy)
            var r10 = Float32(2.0) * (xy + wz)
            var r11 = Float32(1.0) - Float32(2.0) * (xx + zz)
            var r12 = Float32(2.0) * (yz - wx)
            var r20 = Float32(2.0) * (xz - wy)
            var r21 = Float32(2.0) * (yz + wx)
            var r22 = Float32(1.0) - Float32(2.0) * (xx + yy)
            return Vec3f(
                abs(r00) * hx + abs(r01) * hy + abs(r02) * hz,
                abs(r10) * hx + abs(r11) * hy + abs(r12) * hz,
                abs(r20) * hx + abs(r21) * hy + abs(r22) * hz,
            )


@always_inline
def body_world_aabb_extents(
    shape: UInt32,
    hx: Float32,
    hy: Float32,
    hz: Float32,
    q: Quat,
) -> Vec3f:
    """Exact world-space AABB half-extents for Sphere, rotated OBB, and oriented Capsule."""
    return shape_world_aabb_extents(collider_shape_from_raw(shape, Vec3f(hx, hy, hz)), q)
