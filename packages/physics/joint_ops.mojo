"""Shared joint anchor, effective mass, arc bend, and pose-shift helpers."""

from std.math import sqrt
from math.vec import Vec3f
from math.xform import Quat
from .dynamics import load_displacement, load_inv_inertia, load_motion, load_orientation, state_row, store_motion
from .inertia import SymMat3f, integrate_quat, rotation_vector
from .joint_bank import (
    JOINT_DISTANCE, JOINT_FIXED, JOINT_HINGE, JOINT_SLIDER, MIN_LENGTH, JointBlock, JointState, PhysicsJoint,
)
from .joint_tiles import SPIN_KEPT2
from .joint_tree import arc_share, is_line
from .world import PhysicsWorld


@always_inline
def _sym_inverse(m: SymMat3f) -> SymMat3f:
    """Inverse of a positive semidefinite 3x3 matrix. Rows of locked axes, if any, give zero."""
    var cxx = m.yy * m.zz - m.yz * m.yz
    var cxy = m.xz * m.yz - m.xy * m.zz
    var cxz = m.xy * m.yz - m.xz * m.yy
    var det = m.xx * cxx + m.xy * cxy + m.xz * cxz
    var scale = m.xx + m.yy + m.zz
    if det > scale * scale * scale * Float32(1e-12):
        var d = Float32(1.0) / det
        return SymMat3f(
            cxx * d, (m.xx * m.zz - m.xz * m.xz) * d, (m.xx * m.yy - m.xy * m.xy) * d,
            cxy * d, cxz * d, (m.xy * m.xz - m.xx * m.yz) * d,
        )
    var ix = Float32(1.0) / m.xx if m.xx > scale * Float32(1e-6) else Float32(0.0)
    var iy = Float32(1.0) / m.yy if m.yy > scale * Float32(1e-6) else Float32(0.0)
    var iz = Float32(1.0) / m.zz if m.zz > scale * Float32(1e-6) else Float32(0.0)
    return SymMat3f(ix, iy, iz, 0.0, 0.0, 0.0)


@always_inline
def _across(axis: Vec3f, m: SymMat3f) -> SymMat3f:
    """Inverse of `m` on the plane perpendicular to a unit `axis`, zero along it."""
    var e = Vec3f(0.0, -axis.z, axis.y) if abs(axis.x) < Float32(0.6) else Vec3f(-axis.y, axis.x, 0.0)
    var t = e.normalized()
    var u = axis.cross(t)
    var mt = m.mul(t)
    var mu = m.mul(u)
    var tt = t.dot(mt)
    var uu = u.dot(mu)
    var tu = t.dot(mu)
    var det = tt * uu - tu * tu
    if det <= Float32(0.0):
        return SymMat3f(0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
    var d = Float32(1.0) / det
    var p = t * (uu * d) - u * (tu * d)
    var q = u * (tt * d) - t * (tu * d)
    return SymMat3f(
        t.x * p.x + u.x * q.x, t.y * p.y + u.y * q.y, t.z * p.z + u.z * q.z,
        t.x * p.y + u.x * q.y, t.x * p.z + u.x * q.z, t.y * p.z + u.y * q.z,
    )


@always_inline
def _line_normal(gap: Vec3f) -> Vec3f:
    var length = gap.length()
    return gap * (Float32(1.0) / length) if length > MIN_LENGTH else Vec3f(0.0, 1.0, 0.0)


def _joint_block(
    joint: PhysicsJoint, inv_ma: Float32, inv_mb: Float32, ia: SymMat3f, ib: SymMat3f,
    arm_a: Vec3f, arm_b: Vec3f, gap: Vec3f, axis: Vec3f,
) -> JointBlock:
    var out = JointBlock.empty()
    var m = inv_ma + inv_mb
    if joint.kind == JOINT_DISTANCE and joint.rest_length > Float32(0.0):
        out.normal = _line_normal(gap)
        var ta = arm_a.cross(out.normal)
        var tb = arm_b.cross(out.normal)
        out.line = Float32(1.0) / (m + ta.dot(ia.mul(ta)) + tb.dot(ib.mul(tb)))
        return out
    var ax = Vec3f(0.0, arm_a.z, -arm_a.y); var bx = Vec3f(0.0, arm_b.z, -arm_b.y)
    var ay = Vec3f(-arm_a.z, 0.0, arm_a.x); var by = Vec3f(-arm_b.z, 0.0, arm_b.x)
    var az = Vec3f(arm_a.y, -arm_a.x, 0.0); var bz = Vec3f(arm_b.y, -arm_b.x, 0.0)
    var gax = ia.mul(ax); var gay = ia.mul(ay); var gaz = ia.mul(az)
    var gbx = ib.mul(bx); var gby = ib.mul(by); var gbz = ib.mul(bz)
    out.spin_x = gax + gbx
    out.spin_y = gay + gby
    out.spin_z = gaz + gbz
    if joint.kind == JOINT_DISTANCE:
        out.point = _sym_inverse(SymMat3f(
            m + ax.dot(gax) + bx.dot(gbx), m + ay.dot(gay) + by.dot(gby), m + az.dot(gaz) + bz.dot(gbz),
            ax.dot(gay) + bx.dot(gby), ax.dot(gaz) + bx.dot(gbz), ay.dot(gaz) + by.dot(gbz),
        ))
        return out
    var s = SymMat3f(ia.xx + ib.xx, ia.yy + ib.yy, ia.zz + ib.zz, ia.xy + ib.xy, ia.xz + ib.xz, ia.yz + ib.yz)
    var inv = _sym_inverse(s)
    var cx = ax - bx; var cy = ay - by; var cz = az - bz
    var px = inv.mul(ib.mul(cx)); var py = inv.mul(ib.mul(cy)); var pz = inv.mul(ib.mul(cz))
    cx = ia.mul(cx); cy = ia.mul(cy); cz = ia.mul(cz)
    var z = Vec3f(0.0, 0.0, 0.0)
    var ease = Float32(0.0)
    if joint.kind == JOINT_FIXED:
        out.angular = inv
    else:
        out.angular = _across(axis, s)
        var pu = inv.mul(axis)
        var along = axis.dot(pu)
        if along > Float32(0.0):
            z = Vec3f(out.spin_x.dot(pu), out.spin_y.dot(pu), out.spin_z.dot(pu))
            ease = Float32(1.0) / along
    out.point = _sym_inverse(SymMat3f(
        m + cx.dot(px) + z.x * z.x * ease,
        m + cy.dot(py) + z.y * z.y * ease,
        m + cz.dot(pz) + z.z * z.z * ease,
        cx.dot(py) + z.x * z.y * ease,
        cx.dot(pz) + z.x * z.z * ease,
        cy.dot(pz) + z.y * z.z * ease,
    ))
    return out


@always_inline
def _turn_between(u: Vec3f, v: Vec3f) -> Vec3f:
    """Rotation vector of the shortest turn from unit vector `u` to `v`."""
    var c = u.cross(v)
    return rotation_vector(Quat(c.x, c.y, c.z, Float32(1.0) + u.dot(v)).normalized())


@always_inline
def _turned_from(reference: Quat, qa: Quat, qb: Quat) -> Vec3f:
    """Rotation vector of B away from its reference against A."""
    return rotation_vector(qb.mul(qa.mul(reference).conjugate()))


@always_inline
def _angular_error(joint: PhysicsJoint, reference: Quat, qa: Quat, qb: Quat, axis_a: Vec3f, axis_b: Vec3f) -> Vec3f:
    if joint.kind == JOINT_FIXED or joint.kind == JOINT_SLIDER:
        return _turned_from(reference, qa, qb)
    if joint.kind == JOINT_HINGE:
        return _turn_between(axis_a, axis_b)
    return Vec3f(0.0, 0.0, 0.0)


@always_inline
def _place_anchors(world: PhysicsWorld, mut s: JointState) -> Tuple[Quat, Quat]:
    """Arms and gap at the current pose. Returns how far the bodies have turned in this step."""
    var da, ta = load_displacement(world, Int(s.a))
    var db, tb = load_displacement(world, Int(s.b))
    s.arm_a = ta.rotate_vec3(s.arm_a0)
    s.arm_b = tb.rotate_vec3(s.arm_b0)
    s.gap = s.gap0 + (db - da) + (s.arm_b - s.arm_b0) - (s.arm_a - s.arm_a0)
    return ta, tb


def _refresh(world: PhysicsWorld, joint: PhysicsJoint, mut s: JointState, driven: Bool = False):
    """Recomputes anchors, errors and effective mass at the current pose of the solver bodies."""
    var a = Int(s.a)
    var b = Int(s.b)
    var ta, tb = _place_anchors(world, s)
    var axis_a = ta.rotate_vec3(s.axis_a0)
    var axis_b = tb.rotate_vec3(s.axis_b0)
    s.turn = _angular_error(
        joint, s.reference, load_orientation(world, a), load_orientation(world, b), axis_a, axis_b
    )
    if joint.kind == JOINT_HINGE:
        s.travel = _turned_from(s.reference, load_orientation(world, a), load_orientation(world, b)).dot(axis_a)
    if s.direct:
        s.axis = axis_a
        if is_line(joint):
            s.block.normal = _line_normal(s.gap)
        elif joint.kind == JOINT_SLIDER:
            s.travel = s.gap.dot(axis_a)
        elif driven and joint.kind == JOINT_DISTANCE:
            var swing = _turn_between(axis_a, axis_b)
            s.travel = swing.length()
            if s.travel > Float32(1e-6):
                s.axis = swing * (Float32(1.0) / s.travel)
        return
    s.block = _joint_block(
        joint, load_motion(world, a).inv_m, load_motion(world, b).inv_m,
        load_inv_inertia(world, a), load_inv_inertia(world, b), s.arm_a, s.arm_b, s.gap, axis_a,
    )


@always_inline
def _bend(mut s: JointState, wa: Vec3f, ga: Vec3f, wb: Vec3f, gb: Vec3f, h: Float32):
    """Where the anchors will be: along an arc, with the spin changing as in `turn_free`."""
    var half = Float32(0.5) * h * arc_share(max(wa.length_sq(), wb.length_sq()) * h * h)
    s.bend = (
        wb.cross(wb.cross(s.arm_b)) + gb.cross(s.arm_b) - wa.cross(wa.cross(s.arm_a)) - ga.cross(s.arm_a)
    ) * half
    s.bend_turn = (gb - ga) * half


@always_inline
def _small_turn(v: Vec3f) -> Quat:
    """Unit quaternion of a rotation vector, by its series up to 0.01 rad."""
    var r2 = v.length_sq()
    if r2 > Float32(1e-4):
        return integrate_quat(Quat.identity(), v, Float32(1.0))
    var s = Float32(0.5) - r2 * Float32(1.0 / 48.0)
    return Quat(v.x * s, v.y * s, v.z * s, Float32(1.0) - r2 * Float32(0.125))


@always_inline
def _turned_by(by: Quat, q: Quat) -> Quat:
    """Product of two quaternions that are unit but for rounding, which one Newton step takes out."""
    var p = by.mul(q)
    var k = Float32(1.5) - Float32(0.5) * p.dot(p)
    return Quat(p.x * k, p.y * k, p.z * k, p.w * k)


def _shift(world: PhysicsWorld, idx: Int, move: Vec3f, turn: Vec3f):
    """Displaces a solver body by a translation and a world rotation vector."""
    var d, t = load_displacement(world, idx)
    var by = _small_turn(turn)
    d = d + move
    t = _turned_by(by, t)
    var before = load_orientation(world, idx)
    var q = _turned_by(by, before)
    var turned = state_row(world, idx, 3)
    var inv = Vec3f(turned[unsafe_offset=4], turned[unsafe_offset=5], turned[unsafe_offset=6])
    if turn.length_sq() > SPIN_KEPT2 and not (inv.x == inv.y and inv.y == inv.z):
        var m = load_motion(world, idx)
        var w = before.conjugate().rotate_vec3(m.w)
        var l = Vec3f(w.x / inv.x, w.y / inv.y, w.z / inv.z)
        var change = q.conjugate().rotate_vec3(before.rotate_vec3(l)) - l
        var most = Float32(2.0) * min(inv.x, min(inv.y, inv.z))
        var u = w + Vec3f(change.x * min(inv.x, most), change.y * min(inv.y, most), change.z * min(inv.z, most))
        var energy = u.x * u.x / inv.x + u.y * u.y / inv.y + u.z * u.z / inv.z
        if energy > Float32(0.0):
            m.w = q.rotate_vec3(u * sqrt(w.dot(l) / energy))
            store_motion(world, idx, m)
    var pose = state_row(world, idx, 1)
    pose[unsafe_offset=0] = d.x; pose[unsafe_offset=1] = d.y; pose[unsafe_offset=2] = d.z
    pose[unsafe_offset=4] = t.x; pose[unsafe_offset=5] = t.y; pose[unsafe_offset=6] = t.z; pose[unsafe_offset=7] = t.w
    turned[unsafe_offset=0] = q.x; turned[unsafe_offset=1] = q.y
    turned[unsafe_offset=2] = q.z; turned[unsafe_offset=3] = q.w


def _gyro_acceleration(world: PhysicsWorld, idx: Int, w: Vec3f) -> Vec3f:
    """Angular acceleration of a free body with angular velocity `w`: inv(I) (I w x w)."""
    var row = state_row(world, idx, 3)
    var inv = Vec3f(row[unsafe_offset=4], row[unsafe_offset=5], row[unsafe_offset=6])
    if inv.x == inv.y and inv.y == inv.z:
        return Vec3f(0.0, 0.0, 0.0)
    var q = load_orientation(world, idx)
    var b = q.conjugate().rotate_vec3(w)
    var i = Vec3f(1.0 / inv.x, 1.0 / inv.y, 1.0 / inv.z)
    return q.rotate_vec3(Vec3f(
        inv.x * (i.y - i.z) * b.y * b.z, inv.y * (i.z - i.x) * b.z * b.x, inv.z * (i.x - i.y) * b.x * b.y
    ))
