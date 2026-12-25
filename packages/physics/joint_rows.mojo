"""How joints and bodies of a tree are laid out in memory: rows of impulses and compliances, and the algebra on them."""

from math.vec import Vec3f
from .dynamics import load_inv_inertia, load_motion
from .joint_bank import JOINT_DISTANCE, JOINT_FIXED, JOINT_SLIDER, JointState, PhysicsJoint, Row, RowsPtr
from .world import PhysicsWorld

# Rows of a node: the columns of its compliance, its motion, the impulse of its joints and the known
# ones, of motors that give all they have and of contacts, its motion without any of them, and its own
# inverse mass and inertia in the pose of the fold (see `_give_own`). The last two belong to a sweep
# over the contacts (see `tree_contact.mojo`).
comptime NODE_MOTION: Int = 6
comptime NODE_PULL: Int = 7
comptime NODE_PUSH: Int = 8
comptime NODE_STRUCK: Int = 9
comptime NODE_START: Int = 10
comptime NODE_OWN: Int = 11
comptime NODE_CHANGE: Int = 13
comptime NODE_SENT: Int = 14

# Rows of a link, six of each but the last: unit impulses on the body below and above, what the body
# above gives under them, the inverse of the compliance of the joint, how the body below follows the
# one above, and the impulse of the joint
comptime LINK_BELOW: Int = 0
comptime LINK_ABOVE: Int = 6
comptime LINK_GIVE: Int = 12
comptime LINK_HOLD: Int = 18
comptime LINK_FOLLOW: Int = 24
comptime LINK_PULL: Int = 30

comptime MAX_ROWS: Int = 6  # Of a joint. The loops over them are unrolled for each number


@always_inline
def _row(at: Vec3f, turn: Vec3f) -> Row:
    return Row(
        Float64(at.x), Float64(at.y), Float64(at.z), 0.0, Float64(turn.x), Float64(turn.y), Float64(turn.z), 0.0
    )


@always_inline
def _lane(i: Int) -> Int:
    return i + Int(i > 2)


@always_inline
def _dot(a: Row, b: Row) -> Float64:
    return (a * b).reduce_add()


@always_inline
def _give(node: RowsPtr, push: Row) -> Row:
    """Motion of a body under an impulse, with everything below it attached."""
    var out = Row(0.0)
    comptime for i in range(6):
        out = out + node[unsafe_offset=i] * push[_lane(i)]
    return out


@always_inline
def _give_alone(world: PhysicsWorld, body: Int, push: Row) -> Row:
    var m = Float64(load_motion(world, body).inv_m)
    var i = load_inv_inertia(world, body)
    var x = push[4]; var y = push[5]; var z = push[6]
    return Row(
        m * push[0], m * push[1], m * push[2], 0.0,
        Float64(i.xx) * x + Float64(i.xy) * y + Float64(i.xz) * z,
        Float64(i.xy) * x + Float64(i.yy) * y + Float64(i.yz) * z,
        Float64(i.xz) * x + Float64(i.yz) * y + Float64(i.zz) * z,
        0.0,
    )


@always_inline
def is_line(joint: PhysicsJoint) -> Bool:
    """A distance joint that keeps a length has one row, along the line between its anchors."""
    return joint.kind == JOINT_DISTANCE and joint.rest_length > Float32(0.0)


@always_inline
def _lay_rows(joint: PhysicsJoint, s: JointState, swapped: Bool, driven: Bool, rows: RowsPtr) -> Int:
    """Writes a unit impulse on each side for every direction the joint holds, those of a force before
    those of a torque, and the one of the drive last if it is `driven`. Returns their number."""
    # The anchor of B slides along A, which holds it where it is
    var arm_a = s.arm_a + s.gap if joint.kind == JOINT_SLIDER else s.arm_a
    var below = arm_a if swapped else s.arm_b
    var above = s.arm_b if swapped else arm_a
    if is_line(joint):
        rows[unsafe_offset=LINK_BELOW] = _row(s.block.normal, below.cross(s.block.normal))
        rows[unsafe_offset=LINK_ABOVE] = _row(s.block.normal, above.cross(s.block.normal))
        return 1
    if joint.kind != JOINT_SLIDER:
        _lay_place(rows.unsafe_offset(LINK_BELOW), below)
        _lay_place(rows.unsafe_offset(LINK_ABOVE), above)
        if joint.kind == JOINT_DISTANCE and not driven:
            return 3
    var zero = Vec3f(0.0, 0.0, 0.0)
    var axis = s.axis
    var across = Vec3f(0.0, -axis.z, axis.y) if abs(axis.x) < Float32(0.6) else Vec3f(-axis.y, axis.x, 0.0)
    across = across.normalized()
    var count = 3
    if joint.kind == JOINT_SLIDER:
        comptime for k in range(2):
            var e = across if k == 0 else axis.cross(across)
            rows[unsafe_offset=LINK_BELOW + k] = _row(e, below.cross(e))
            rows[unsafe_offset=LINK_ABOVE + k] = _row(e, above.cross(e))
        count = 2
    var torques = count
    if joint.kind == JOINT_FIXED or joint.kind == JOINT_SLIDER:
        comptime for k in range(3):
            rows[unsafe_offset=LINK_BELOW + count + k] = _row(zero, _unit(k))
        count += 3
    elif joint.kind != JOINT_DISTANCE:
        rows[unsafe_offset=LINK_BELOW + count] = _row(zero, across)
        rows[unsafe_offset=LINK_BELOW + count + 1] = _row(zero, axis.cross(across))
        count += 2
    if driven and joint.kind != JOINT_SLIDER:
        rows[unsafe_offset=LINK_BELOW + count] = _row(zero, axis)
        count += 1
    for k in range(torques, count):
        rows[unsafe_offset=LINK_ABOVE + k] = rows[unsafe_offset=LINK_BELOW + k]
    if driven and joint.kind == JOINT_SLIDER:
        rows[unsafe_offset=LINK_BELOW + count] = _row(axis, below.cross(axis))
        rows[unsafe_offset=LINK_ABOVE + count] = _row(axis, above.cross(axis))
        count += 1
    return count


@always_inline
def _lay_place(rows: RowsPtr, arm: Vec3f):
    """A unit force along each axis of the world at `arm`."""
    var x = Float64(arm.x); var y = Float64(arm.y); var z = Float64(arm.z)
    rows[unsafe_offset=0] = Row(1.0, 0.0, 0.0, 0.0, 0.0, z, -y, 0.0)
    rows[unsafe_offset=1] = Row(0.0, 1.0, 0.0, 0.0, -z, 0.0, x, 0.0)
    rows[unsafe_offset=2] = Row(0.0, 0.0, 1.0, 0.0, y, -x, 0.0, 0.0)


@always_inline
def _locked_rows(joint: PhysicsJoint) -> Int:
    """Directions a joint always holds."""
    if joint.kind == JOINT_DISTANCE:
        return 1 if is_line(joint) else 3
    return 6 if joint.kind == JOINT_FIXED else 5


@always_inline
def _unit(k: Int) -> Vec3f:
    return Vec3f(1.0, 0.0, 0.0) if k == 0 else (Vec3f(0.0, 1.0, 0.0) if k == 1 else Vec3f(0.0, 0.0, 1.0))


@always_inline
def _put_both[count: Int](mut m: Array[Row, count], k: Int, i: Int, v: Float64):
    """An entry of a symmetric matrix and the one across the diagonal."""
    var line = m[k]
    line[i] = v
    m[k] = line
    line = m[i]
    line[k] = v
    m[i] = line


@always_inline
def _invert[count: Int](mut m: Array[Row, count]):
    """Gauss-Jordan on a matrix of `count` rows. It is positive, so any pivot will do."""
    comptime for k in range(count):
        var pivot = m[k]
        var scale = 1.0 / pivot[k] if pivot[k] > 0.0 else 0.0
        pivot[k] = 1.0
        pivot = pivot * scale
        comptime for i in range(count):
            comptime if i != k:
                var line = m[i]
                var factor = line[k]
                line[k] = 0.0
                m[i] = line - pivot * factor
        m[k] = pivot


@always_inline
def _free_compliance(world: PhysicsWorld, body: Int, node: RowsPtr):
    """The six columns of a body on its own."""
    var m = Float64(load_motion(world, body).inv_m)
    var i = load_inv_inertia(world, body)
    var xy = Float64(i.xy); var xz = Float64(i.xz); var yz = Float64(i.yz)
    var x = Row(0.0, 0.0, 0.0, 0.0, Float64(i.xx), xy, xz, 0.0)
    var y = Row(0.0, 0.0, 0.0, 0.0, xy, Float64(i.yy), yz, 0.0)
    var z = Row(0.0, 0.0, 0.0, 0.0, xz, yz, Float64(i.zz), 0.0)
    node[unsafe_offset=0] = Row(m, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
    node[unsafe_offset=1] = Row(0.0, m, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
    node[unsafe_offset=2] = Row(0.0, 0.0, m, 0.0, 0.0, 0.0, 0.0, 0.0)
    node[unsafe_offset=3] = x
    node[unsafe_offset=4] = y
    node[unsafe_offset=5] = z
    node[unsafe_offset=NODE_OWN] = x + Row(m, m, m, 0.0, 0.0, 0.0, 0.0, 0.0)
    node[unsafe_offset=NODE_OWN + 1] = y.shuffle[4, 5, 6, 7, 12, 13, 14, 15](z)


@always_inline
def _give_own(node: RowsPtr, push: Row) -> Row:
    """Motion of a body on its own under an impulse, in the pose of the fold. A light body between two
    loads hangs on the difference of large impulses, so all of a solution has to come from one pose.

    NODE_OWN keeps the inverse mass three times and the first column of the inverse inertia, and the row
    after it the other two."""
    comptime HALF = SIMD[DType.float64, 4]
    var first = node[unsafe_offset=NODE_OWN]
    var rest = node[unsafe_offset=NODE_OWN + 1]
    var move = first.slice[4, offset=0]() * push.slice[4, offset=0]()
    var turn = (
        first.slice[4, offset=4]() * HALF(push[4]) + rest.slice[4, offset=0]() * HALF(push[5])
        + rest.slice[4, offset=4]() * HALF(push[6])
    )
    return Row(0.0).insert[offset=0](move).insert[offset=4](turn)


@always_inline
def ease(world: PhysicsWorld, body: Int) -> Row:
    """What a body gives on its own at most, for each squared component of an impulse on it."""
    var m = load_motion(world, body).inv_m
    var i = load_inv_inertia(world, body)
    var turn = i.xx + i.yy + i.zz
    return _row(Vec3f(m, m, m), Vec3f(turn, turn, turn))
