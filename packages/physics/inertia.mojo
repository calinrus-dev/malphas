"""Analytical local & world inverse inertia tensors, quaternion integration, and rotated AABB extents."""

from std.math import cos, sin, sqrt
from math.vec import Vec3f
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
    """Fast-path predicate checking whether unit quaternion `q` is identity (+-1)."""
    return abs(q.w) > Float32(0.999999)


def compute_shape_inv_inertia(shape: ColliderShape, mass: Float32) -> Vec3f:
    """Exhaustive analytical diagonal local-space inverse inertia tensor over `ColliderShape`."""
    if mass <= Float32(1e-6):
        return Vec3f(0.0, 0.0, 0.0)
    match shape:
        case ColliderShape.plane(_):
            return Vec3f(0.0, 0.0, 0.0)
        case ColliderShape.sphere(s):
            var r2 = max(s.radius * s.radius, Float32(1e-4))
            var i_s = Float32(0.4) * mass * r2
            var inv_s = Float32(1.0) / max(i_s, Float32(1e-5))
            return Vec3f(inv_s, inv_s, inv_s)
        case ColliderShape.capsule(c):
            var r = max(c.radius, Float32(0.01))
            var hh = max(c.half_height, Float32(0.0))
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
            var inv_x = Float32(1.0) / max(ix, Float32(1e-5))
            var inv_y = Float32(1.0) / max(iy, Float32(1e-5))
            return Vec3f(inv_x, inv_y, inv_x)
        case ColliderShape.box(b):
            var ex = max(b.half_extents.x, Float32(0.025))
            var ey = max(b.half_extents.y, Float32(0.025))
            var ez = max(b.half_extents.z, Float32(0.025))
            var c = mass * Float32(1.0 / 3.0)
            var ix = c * (ey * ey + ez * ez)
            var iy = c * (ex * ex + ez * ez)
            var iz = c * (ex * ex + ey * ey)
            return Vec3f(
                Float32(1.0) / max(ix, Float32(1e-5)),
                Float32(1.0) / max(iy, Float32(1e-5)),
                Float32(1.0) / max(iz, Float32(1e-5)),
            )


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
    """Integrates orientation quaternion: q' = normalize(q + 0.5 * dt * Quat(wx, wy, wz, 0) * q)."""
    var half_dt = Float32(0.5) * dt
    var dqx = w.x * q.w + w.y * q.z - w.z * q.y
    var dqy = w.y * q.w + w.z * q.x - w.x * q.z
    var dqz = w.z * q.w + w.x * q.y - w.y * q.x
    var dqw = -(w.x * q.x + w.y * q.y + w.z * q.z)
    return Quat(
        q.x + dqx * half_dt,
        q.y + dqy * half_dt,
        q.z + dqz * half_dt,
        q.w + dqw * half_dt,
    ).normalized()


@always_inline
def rotate_quat_by_axis_angle(q: Quat, unit_axis: Vec3f, angle_rad: Float32) -> Quat:
    """Pre-multiplies unit quaternion `q` by a world-space incremental rotation about `unit_axis`."""
    if abs(angle_rad) <= Float32(1e-7):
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
