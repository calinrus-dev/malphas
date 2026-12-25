"""Joint constraints solved inside the contact substeps.

A fixed, hinge or ball joint couples three point rows with three, two or no angular rows. The
whole block is inverted at once through its Schur complement, so a single joint is solved to
rounding error whatever the length of its arms, and Gauss-Seidel only has to agree neighbours.
Impulses are accumulated and carried to the next step.

`stiffness` and `damping` describe the joint independently of the step length. A joint is a
spring of JOINT_HERTZ * stiffness / (1 - stiffness) hertz against its own effective mass, with
damping ratio `damping` (0 undamped, 1 critical): 0.1 gives 3.3 Hz and 0.5 gives 30 Hz. A spring
too fast for the substep to resolve (more than one radian per substep, 76 Hz at 480 Hz) is solved
as a rigid joint, which 1 always is. A rigid joint moves its bodies along the arcs it allows, so
a swinging body keeps its energy, and the drift left by rounding is projected out of the poses.
"""

from std.math import sqrt
from math.vec import Vec3f
from math.xform import Quat
from .dynamics import (
    WARM_ERROR, Motion, load_displacement, load_inv_inertia, load_motion, load_orientation, state_row, store_motion,
)
from .inertia import SymMat3f, integrate_quat, rotation_vector
from .joint_bank import (
    JOINT_DISTANCE, JOINT_FIXED, JOINT_HINGE, JOINT_SLIDER, MIN_LENGTH, _JOINT_FREE, JointBlock, JointState, PhysicsJoint,
    PhysicsJointBank, TreeSpan, joint_bodies,
)
from .joint_tiles import (
    SPIN_KEPT2, aim_joint_tiles, fill_joint_tiles, pose_joint_tiles, relax_joint_tiles, warm_joint_tiles,
)
from .joint_tree import HIT, JOINT_MAX_PUSH, arc_share, capped, close_limits, is_line, settle_drives
from .tree_order import order_trees
from .tree_steps import bend_tree, refresh_tree, solve_joint_tree
from .types import BODY_FLAG_DIRTY_OUT, BODY_FLAG_DYNAMIC, BODY_FLAG_SLEEPING, _f32_finite
from .world import (
    PhysicsWorld, _refresh_body_aabb, _store_vec3, _wake_index, body_inv_inertia, body_quat, load_vec3,
)

comptime JOINT_HERTZ: Float32 = 30.0
# `physics_solve_joints` leaves a sleeping body alone below these errors.
comptime JOINT_REST_GAP: Float32 = 1e-3     # m, rad
comptime JOINT_REST_SPEED: Float32 = 1e-2   # m/s, rad/s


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
    # P = U (U^T m U)^-1 U^T with U = [t u]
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
    # Torque arms r x e_k of a unit force along each world axis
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
    # The Schur complement K - W^T P W as a sum of positive terms. Its difference would lose the
    # masses to rounding once the arms are long for the size of the bodies. With A = ia + ib and
    # c_k = (arm_a - arm_b) x e_k, a fixed joint has m + (ia c)^T A^-1 (ib c), and a free axis u
    # adds (W^T A^-1 u)^2 / (u^T A^-1 u).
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
def _apply(
    mut ma: Motion, mut mb: Motion, ia: SymMat3f, ib: SymMat3f, arm_a: Vec3f, arm_b: Vec3f, f: Vec3f, t: Vec3f
):
    ma.v = ma.v - f * ma.inv_m
    ma.w = ma.w - ia.mul(arm_a.cross(f) + t)
    mb.v = mb.v + f * mb.inv_m
    mb.w = mb.w + ib.mul(arm_b.cross(f) + t)


def _softness(joint: PhysicsJoint, h: Float32) -> Tuple[Float32, Float32, Float32]:
    """Bias rate, mass scale and impulse scale of an implicit spring-damper over `h`."""
    var advance = Float32(6.283185307179586) * JOINT_HERTZ * h * joint.stiffness
    var slack = Float32(1.0) - joint.stiffness
    if advance >= slack:
        return Float32(0.0), Float32(1.0), Float32(0.0)
    advance /= slack
    var a1 = Float32(2.0) * joint.damping + advance
    var a2 = advance * a1
    var a3 = Float32(1.0) / (Float32(1.0) + a2)
    return advance / (a1 * h), a2 * a3, a3


@always_inline
def _capture_reference(joint: PhysicsJoint, mut s: JointState, qa: Quat, qb: Quat):
    if not s.captured:
        s.reference = qa.conjugate().mul(qb).normalized()
        s.captured = True


def joints_prepare(world: PhysicsWorld, mut bank: PhysicsJointBank, h: Float32):
    """Sets up every joint for the substeps of one step.

    `wake_joined_bodies` ran before, so the bodies of a joint are alive, and asleep only together.
    """
    var js = bank.joints()
    var ss = bank.states()
    var flags = world.u32_col(world.off_flags)
    var px = world.f32_col(world.off_px); var py = world.f32_col(world.off_py); var pz = world.f32_col(world.off_pz)
    var rescale = h / bank.last_h if bank.last_h > Float32(0.0) else Float32(0.0)
    bank.last_h = h
    bank.refreshed = False
    for k in range(bank.joint_count):
        var j = js[unsafe_offset=k]
        if j.kind == _JOINT_FREE:
            continue
        ref s = ss[unsafe_offset=k]
        var a, b, moves = joint_bodies(world, bank, k)
        s.active = moves and ((flags[unsafe_offset=a] | flags[unsafe_offset=b]) & BODY_FLAG_SLEEPING) == 0
        if s.active:
            var qa = body_quat(world, a)
            var qb = body_quat(world, b)
            _capture_reference(j, s, qa, qb)
            s.a = Int32(a)
            s.b = Int32(b)
            s.arm_a0 = qa.rotate_vec3(Vec3f(j.anchor_ax, j.anchor_ay, j.anchor_az))
            s.arm_b0 = qb.rotate_vec3(Vec3f(j.anchor_bx, j.anchor_by, j.anchor_bz))
            s.gap0 = Vec3f(
                px[unsafe_offset=b] - px[unsafe_offset=a],
                py[unsafe_offset=b] - py[unsafe_offset=a],
                pz[unsafe_offset=b] - pz[unsafe_offset=a],
            ) + s.arm_b0 - s.arm_a0
            var axis = Vec3f(j.axis_x, j.axis_y, j.axis_z)
            s.axis_a0 = qa.rotate_vec3(axis)
            s.axis_b0 = qb.rotate_vec3(s.reference.conjugate().rotate_vec3(axis))
            s.rate, s.mass_scale, s.impulse_scale = _softness(j, h)
            s.force = s.force * rescale
            s.torque = s.torque * rescale
            # A hinge turned since the last step: keep only the torque it can still carry.
            if j.kind == JOINT_HINGE:
                s.torque = s.torque - s.axis_a0 * s.torque.dot(s.axis_a0)
    order_trees(world, bank)
    fill_joint_tiles(world, bank)


@always_inline
def _is_single(bank: PhysicsJointBank, k: Int) -> Bool:
    """Whether Gauss-Seidel solves joint `k` on its own."""
    ref s = bank.states()[unsafe_offset=k]
    return s.active and not s.direct and not s.tiled


@always_inline
def _force(s: JointState) -> Vec3f:
    return s.block.normal * s.force.x if s.block.line > Float32(0.0) else s.force


@always_inline
def _turn_error(w: Vec3f, arm: Vec3f, f: Vec3f, t: Vec3f, inv_i: SymMat3f) -> Float32:
    """Twice the energy that `f` and `t` add for each second^2 the body turned under them at `w`."""
    var torque = arm.cross(w.cross(f)) + w.cross(t)
    return torque.dot(inv_i.mul(torque))


def joints_warm_start(world: PhysicsWorld, bank: PhysicsJointBank, h: Float32):
    """Refreshes every joint at the pose the substep starts from and applies its last impulse.

    The bend of the anchor paths comes from the velocities before any impulse, which would throw a
    light body off the arc it follows.
    """
    var js = bank.joints()
    var ss = bank.states()
    for t in range(bank.tree_count):
        var tree = bank.trees()[unsafe_offset=t]
        if not tree.free:
            bend_tree(world, bank, tree, h, bank.refreshed)
    pose_joint_tiles(world, bank, h)
    var singles = bank.joint_count if bank.single_joints > 0 else 0
    for k in range(singles):
        if not _is_single(bank, k):
            continue
        var s = ss[unsafe_offset=k]
        _refresh(world, js[unsafe_offset=k], s)
        var ma = load_motion(world, Int(s.a))
        var mb = load_motion(world, Int(s.b))
        var wa = ma.w
        var wb = mb.w
        var f = _force(s)
        var turn = Vec3f(0.0, 0.0, 0.0)  # Of the impulse itself: that of a rope follows the rope
        if s.block.line > Float32(0.0):
            var slip = (mb.v + wb.cross(s.arm_b)) - (ma.v + wa.cross(s.arm_a))
            turn = s.block.normal.cross(slip) * (Float32(1.0) / max(s.gap.length(), MIN_LENGTH))
        var error = h * h * (
            _turn_error(wa - turn, s.arm_a, f, s.torque, load_inv_inertia(world, Int(s.a)))
            + _turn_error(wb - turn, s.arm_b, f, s.torque, load_inv_inertia(world, Int(s.b)))
        )
        var room = WARM_ERROR * f.length_sq() * (ma.inv_m + mb.inv_m)
        if error > room:
            s.force = s.force * (room / error)
            s.torque = s.torque * (room / error)
        _bend(s, wa, _gyro_acceleration(world, Int(s.a), wa), wb, _gyro_acceleration(world, Int(s.b), wb), h)
        ss[unsafe_offset=k] = s
    warm_joint_tiles(world, bank)
    for k in range(singles):
        if not _is_single(bank, k):
            continue
        var s = ss[unsafe_offset=k]
        var ma = load_motion(world, Int(s.a))
        var mb = load_motion(world, Int(s.b))
        _apply(
            ma, mb, load_inv_inertia(world, Int(s.a)), load_inv_inertia(world, Int(s.b)),
            s.arm_a, s.arm_b, _force(s), s.torque,
        )
        store_motion(world, Int(s.a), ma)
        store_motion(world, Int(s.b), mb)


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
    """Displaces a solver body by a translation and a world rotation vector.

    The turn is a correction and no torque, so the angular momentum stays: carried along with the
    body, the axis of a fast top would sink. On the axis of a thin rod a trace of momentum is a wild
    spin, so there the moment counts as half the largest one, as in a disc. The energy stays too, or
    a chain would gain some with every correction.
    """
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
        var change = q.conjugate().rotate_vec3(before.rotate_vec3(l)) - l  # Seen from the body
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


@always_inline
def _impulse(block: JointBlock, slip: Vec3f, spin: Vec3f) -> Tuple[Vec3f, Vec3f]:
    if block.line > Float32(0.0):
        return block.normal * (-block.line * slip.dot(block.normal)), Vec3f(0.0, 0.0, 0.0)
    return block.solve(slip, spin)


@always_inline
def _closing_impulse(
    s: JointState, ma: Motion, mb: Motion, ia: SymMat3f, ib: SymMat3f, slip: Vec3f, spin: Vec3f
) -> Tuple[Vec3f, Vec3f]:
    """The impulse that stops `slip` and `spin`. Rounding can leave the block too stiff for a small
    body on a long arm, so it is scaled to take out the most energy it can: by 1 for an exact block."""
    var f, t = _impulse(s.block, slip, spin)
    var ta = s.arm_a.cross(f) + t
    var tb = s.arm_b.cross(f) + t
    var work = f.length_sq() * (ma.inv_m + mb.inv_m) + ta.dot(ia.mul(ta)) + tb.dot(ib.mul(tb))
    var share = -(slip.dot(f) + spin.dot(t)) / work if work > Float32(0.0) else Float32(0.0)
    return f * share, t * share


def _project(world: PhysicsWorld, joint: PhysicsJoint, mut s: JointState, h: Float32):
    """Moves both bodies onto a rigid joint. Position errors never feed the impulses, which
    would make long chains oscillate."""
    var gap = s.gap
    if s.block.line > Float32(0.0):
        gap = s.block.normal * (s.gap.length() - joint.rest_length)
    var f, t = _impulse(s.block, capped(gap, JOINT_MAX_PUSH * h), capped(s.turn, JOINT_MAX_PUSH * h))
    var a = Int(s.a)
    var b = Int(s.b)
    _shift(world, a, -(f * load_motion(world, a).inv_m), -load_inv_inertia(world, a).mul(s.arm_a.cross(f) + t))
    _shift(world, b, f * load_motion(world, b).inv_m, load_inv_inertia(world, b).mul(s.arm_b.cross(f) + t))
    _refresh(world, joint, s)


def joints_solve(world: PhysicsWorld, mut bank: PhysicsJointBank, h: Float32, use_bias: Bool):
    """One Gauss-Seidel sweep over the joints of loops, and the solution of the trees but the free ones.

    The biased sweep runs before the positions move and aims at a closed joint at the end of the
    substep: rigid joints include the curvature of the arcs their anchors describe, springs their
    stretch. The relaxation sweep runs after the positions moved, in the opposite order: it
    projects the remaining error of rigid joints out of the poses and zeroes their velocity
    error, and it repeats the spring equation of the others.
    """
    var js = bank.joints()
    var ss = bank.states()
    if use_bias:
        aim_joint_tiles(world, bank)
    var n = bank.joint_count if bank.single_joints > 0 else 0
    for i in range(n):
        var k = i if use_bias else n - 1 - i
        if not _is_single(bank, k):
            continue
        var j = js[unsafe_offset=k]
        var s = ss[unsafe_offset=k]
        var rigid = s.impulse_scale == Float32(0.0)
        if not use_bias:
            _refresh(world, j, s)
            if rigid:
                _project(world, j, s, h)
        var a = Int(s.a)
        var b = Int(s.b)
        var ma = load_motion(world, a)
        var mb = load_motion(world, b)
        var slip = (mb.v + mb.w.cross(s.arm_b)) - (ma.v + ma.w.cross(s.arm_a))
        var spin = mb.w - ma.w
        if use_bias:
            slip = slip + s.bend
            spin = spin + s.bend_turn
        var f: Vec3f
        var t = Vec3f(0.0, 0.0, 0.0)
        if s.block.line > Float32(0.0):
            var speed = slip.dot(s.block.normal)
            if use_bias:
                var length = s.gap.length()
                s.bias.x = (length - j.rest_length) * s.rate
                if length > MIN_LENGTH:
                    # Growth of |gap + h slip| over |gap|, written without their difference
                    var growth = (Float32(2.0) * s.gap.dot(slip) + h * slip.dot(slip)) / (
                        length + (s.gap + slip * h).length()
                    )
                    speed += (growth - speed) * arc_share(h * h * slip.dot(slip) / (length * length))
            var dj = -s.block.line * s.mass_scale * (speed + s.bias.x) - s.impulse_scale * s.force.x
            s.force.x += dj
            f = s.block.normal * dj
        else:
            if use_bias:
                s.bias = s.gap * s.rate
                s.bias_turn = s.turn * s.rate
            slip = slip + s.bias
            spin = spin + s.bias_turn
            f, t = _closing_impulse(s, ma, mb, load_inv_inertia(world, a), load_inv_inertia(world, b), slip, spin)
            f = f * s.mass_scale - s.force * s.impulse_scale
            t = t * s.mass_scale - s.torque * s.impulse_scale
            s.force = s.force + f
            s.torque = s.torque + t
        _apply(ma, mb, load_inv_inertia(world, a), load_inv_inertia(world, b), s.arm_a, s.arm_b, f, t)
        store_motion(world, a, ma)
        store_motion(world, b, mb)
        ss[unsafe_offset=k] = s
    if not use_bias:
        relax_joint_tiles(world, bank, h)
    for t in range(bank.tree_count):
        if not bank.trees()[unsafe_offset=t].free:
            solve_joint_tree(world, bank, bank.trees()[unsafe_offset=t], h, use_bias)
    bank.refreshed = not use_bias


def joints_follow(world: PhysicsWorld, mut bank: PhysicsJointBank, h: Float32, now: UInt32):
    """Takes the bodies of rigid joints along with an impact, which strikes them too. The joints do not
    keep that impulse: a warm start would repeat the blow."""
    var blow = world.u32_col(world.arrays.mark)
    for k in range(bank.joint_count):
        var j = bank.joints()[unsafe_offset=k]
        var s = bank.states()[unsafe_offset=k]
        if j.kind == _JOINT_FREE or not s.active or s.direct or s.impulse_scale != Float32(0.0):
            continue
        _refresh(world, j, s)
        var a = Int(s.a)
        var b = Int(s.b)
        var ma = load_motion(world, a)
        var mb = load_motion(world, b)
        var ia = load_inv_inertia(world, a)
        var ib = load_inv_inertia(world, b)
        var slip = (mb.v + mb.w.cross(s.arm_b)) - (ma.v + ma.w.cross(s.arm_a))
        var f, t = _closing_impulse(s, ma, mb, ia, ib, slip, mb.w - ma.w)
        _apply(ma, mb, ia, ib, s.arm_a, s.arm_b, f, t)
        store_motion(world, a, ma)
        store_motion(world, b, mb)
        blow[unsafe_offset=a] = now
        blow[unsafe_offset=b] = now
    for t in range(bank.tree_count):
        ref tree = bank.trees()[unsafe_offset=t]
        if tree.free:
            continue
        if not tree.folded:
            refresh_tree(world, bank, tree)
        settle_drives[HIT](world, bank, tree, h)
        _strike_tree(world, bank, tree, now)


def joints_catch(world: PhysicsWorld, bank: PhysicsJointBank, h: Float32, now: UInt32):
    """Lets limits stop what a round of impacts drives past them, which strikes the bodies of their trees."""
    for t in range(bank.tree_count):
        ref tree = bank.trees()[unsafe_offset=t]
        if tree.free or not tree.driven:
            continue
        if not tree.folded:
            refresh_tree(world, bank, tree)
        if close_limits(world, bank, tree, h):
            _strike_tree(world, bank, tree, now)


@always_inline
def _strike_tree(world: PhysicsWorld, bank: PhysicsJointBank, tree: TreeSpan, now: UInt32):
    var blow = world.u32_col(world.arrays.mark)
    for n in range(Int(tree.node), Int(tree.node_end)):
        blow[unsafe_offset=Int(bank.node_bodies()[unsafe_offset=n])] = now


@always_inline
def _world_inv_inertia(world: PhysicsWorld, idx: Int, q: Quat) -> SymMat3f:
    var i = body_inv_inertia(world, idx)
    var x = q.rotate_vec3(Vec3f(1.0, 0.0, 0.0))
    var y = q.rotate_vec3(Vec3f(0.0, 1.0, 0.0))
    var z = q.rotate_vec3(Vec3f(0.0, 0.0, 1.0))
    return SymMat3f(
        x.x * x.x * i.x + y.x * y.x * i.y + z.x * z.x * i.z,
        x.y * x.y * i.x + y.y * y.y * i.y + z.y * z.y * i.z,
        x.z * x.z * i.x + y.z * y.z * i.y + z.z * z.z * i.z,
        x.x * x.y * i.x + y.x * y.y * i.y + z.x * z.y * i.z,
        x.x * x.z * i.x + y.x * y.z * i.y + z.x * z.z * i.z,
        x.y * x.z * i.x + y.y * y.z * i.y + z.y * z.z * i.z,
    )


@fieldwise_init
struct _Pose(TrivialRegisterPassable):
    """Position, orientation and motion of one body read from the SoA columns."""
    var p: Vec3f
    var q: Quat
    var m: Motion
    var i: SymMat3f


def _read_pose(world: PhysicsWorld, idx: Int) -> _Pose:
    var q = body_quat(world, idx)
    return _Pose(
        load_vec3(world, world.off_px, world.off_py, world.off_pz, idx),
        q,
        Motion(
            load_vec3(world, world.off_vx, world.off_vy, world.off_vz, idx),
            load_vec3(world, world.off_wx, world.off_wy, world.off_wz, idx),
            world.f32_col(world.off_inv_mass)[unsafe_offset=idx],
        ),
        _world_inv_inertia(world, idx, q),
    )


def _write_pose(mut world: PhysicsWorld, idx: Int, s: _Pose):
    if (world.u32_col(world.off_flags)[unsafe_offset=idx] & BODY_FLAG_DYNAMIC) == 0:
        return
    _store_vec3(world, idx, world.off_px, world.off_py, world.off_pz, s.p)
    _store_vec3(world, idx, world.off_vx, world.off_vy, world.off_vz, s.m.v)
    _store_vec3(world, idx, world.off_wx, world.off_wy, world.off_wz, s.m.w)
    world.f32_col(world.off_qx)[unsafe_offset=idx] = s.q.x
    world.f32_col(world.off_qy)[unsafe_offset=idx] = s.q.y
    world.f32_col(world.off_qz)[unsafe_offset=idx] = s.q.z
    world.f32_col(world.off_qw)[unsafe_offset=idx] = s.q.w
    world.u32_col(world.off_flags)[unsafe_offset=idx] |= BODY_FLAG_DIRTY_OUT
    _refresh_body_aabb(world, idx)


def physics_solve_joints(mut world: PhysicsWorld, bank: PhysicsJointBank, dt: Float32, iterations: Int = 4):
    """Projects joint errors out of positions and velocities without advancing time.

    For assembling a mechanism, after teleports, or when bodies are stepped without their joint
    bank. `stiffness` is the fraction of the position error removed per iteration. Momentum is
    conserved. A sleeping joint within JOINT_REST_GAP and JOINT_REST_SPEED is left asleep. Sliders and
    limits wait for the next step.
    """
    if world.storage_ptr == 0 or bank.joints_ptr == 0 or not _f32_finite(dt) or dt <= Float32(0.0):
        return
    var js = bank.joints()
    var ss = bank.states()
    var flags = world.u32_col(world.off_flags)
    for it in range(max(iterations, 1)):
        for i in range(bank.joint_count):
            var k = i if it % 2 == 0 else bank.joint_count - 1 - i
            var j = js[unsafe_offset=k]
            var a, b, moves = joint_bodies(world, bank, k)
            if not moves or j.kind == JOINT_SLIDER:
                continue
            var pa = _read_pose(world, a)
            var pb = _read_pose(world, b)
            var s = ss[unsafe_offset=k]
            _capture_reference(j, s, pa.q, pb.q)
            ss[unsafe_offset=k] = s
            var anchor_a = Vec3f(j.anchor_ax, j.anchor_ay, j.anchor_az)
            var anchor_b = Vec3f(j.anchor_bx, j.anchor_by, j.anchor_bz)
            var axis = Vec3f(j.axis_x, j.axis_y, j.axis_z)
            var axis_b = s.reference.conjugate().rotate_vec3(axis)
            var asleep = ((flags[unsafe_offset=a] | flags[unsafe_offset=b]) & BODY_FLAG_SLEEPING) != 0

            # Position first, then velocity at the corrected pose
            for stage in range(2):
                var ra = pa.q.rotate_vec3(anchor_a)
                var rb = pb.q.rotate_vec3(anchor_b)
                var gap = (pb.p - pa.p) + rb - ra
                var ua = pa.q.rotate_vec3(axis)
                var block = _joint_block(j, pa.m.inv_m, pb.m.inv_m, pa.i, pb.i, ra, rb, gap, ua)
                var slip = (pb.m.v + pb.m.w.cross(rb)) - (pa.m.v + pa.m.w.cross(ra))
                var spin = pb.m.w - pa.m.w
                if stage == 1:
                    var f, t = _impulse(block, slip, spin)
                    _apply(pa.m, pb.m, pa.i, pb.i, ra, rb, f, t)
                    continue
                var turn = _angular_error(j, s.reference, pa.q, pb.q, ua, pb.q.rotate_vec3(axis_b))
                if block.line > Float32(0.0):
                    gap = block.normal * (gap.dot(block.normal) - j.rest_length)
                    slip = block.normal * slip.dot(block.normal)
                    spin = Vec3f(0.0, 0.0, 0.0)
                elif j.kind == JOINT_HINGE:
                    spin = spin - ua * spin.dot(ua)
                elif j.kind == JOINT_DISTANCE:
                    spin = Vec3f(0.0, 0.0, 0.0)
                if asleep:
                    if (
                        max(gap.length_sq(), turn.length_sq()) <= JOINT_REST_GAP * JOINT_REST_GAP
                        and max(slip.length_sq(), spin.length_sq()) <= JOINT_REST_SPEED * JOINT_REST_SPEED
                    ):
                        break
                    _wake_index(world, a)
                    _wake_index(world, b)
                    asleep = False
                var f, t = _impulse(block, gap * j.stiffness, turn * j.stiffness)
                pa.p = pa.p - f * pa.m.inv_m
                pb.p = pb.p + f * pb.m.inv_m
                pa.q = integrate_quat(pa.q, pa.i.mul(ra.cross(f) + t), Float32(-1.0))
                pb.q = integrate_quat(pb.q, pb.i.mul(rb.cross(f) + t), Float32(1.0))
                pa.i = _world_inv_inertia(world, a, pa.q)
                pb.i = _world_inv_inertia(world, b, pb.q)
            if not asleep:
                _write_pose(world, a, pa)
                _write_pose(world, b, pb)
