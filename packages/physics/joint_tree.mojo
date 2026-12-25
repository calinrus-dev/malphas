"""Exact solution of the joints that close no loop.

Gauss-Seidel carries an impulse one joint further per sweep, so a light chain gives under a heavy
load. The joints of a tree are solved together in two passes over its links. From the leaves to the
root, each joint is folded into the body above it, which from then on moves under an impulse as if
everything below were attached. On the way back the impulses from above are known, and with them
the one of each joint. The cost grows with the number of joints, like that of a sweep.

The passes work with compliances, velocity per impulse, because a fixed body has one: zero. They
need Float64: under a heavy load, a compliance is the little that is left of a large one.

A limit or a motor adds one row that comes and goes. A tree is solved with the rows it had in the
last substep, and again with others if an impulse turns out to pull a limit or to exceed a motor.

Folding costs more than solving, and a tree is folded once per substep: where its bodies end up, for
the solutions until they move again.
"""

from std.math import sqrt
from math.vec import TILE_WIDTH, Vec3f
from .dynamics import load_motion, state_row
from .joint_bank import (
    DRIVE_FREE, DRIVE_HIGH, DRIVE_LOW, DRIVE_PULL, DRIVE_PUSH, DRIVE_TRACK, JOINT_HINGE, JOINT_SLIDER, MIN_LENGTH,
    JointDrive, JointState, PhysicsJoint, PhysicsJointBank, Row, RowsPtr, TreeSpan,
)
from .joint_rows import (
    LINK_ABOVE, LINK_BELOW, LINK_FOLLOW, LINK_GIVE, LINK_HOLD, LINK_PULL, MAX_ROWS, NODE_CHANGE, NODE_MOTION,
    NODE_PULL, NODE_PUSH, NODE_START, NODE_STRUCK, _dot, _free_compliance, _give, _give_alone, _give_own,
    _invert, _lane, _lay_rows, _locked_rows, _put_both, _row, ease, is_line,
)
from .world import PhysicsWorld

# A rigid joint closes a large gap, such as a badly placed anchor, no faster than this.
comptime JOINT_MAX_PUSH: Float32 = 10.0  # m/s, and rad/s for the angular rows
# The arc of an anchor is predicted to second order, up to this turn per substep (squared, rad).
comptime ARC_TURN2: Float32 = 0.04

# A drive passes its limit by this much, rad or m, before the limit takes part
comptime LIMIT_SLACK: Float32 = 1e-6
# Solutions of a tree per substep, at most, until its drives agree. In a round of impacts they only let go after these
comptime DRIVE_PASSES: Int = 4

# What drives may do while a tree is solved
comptime CHANGE: Int = 0  # Take part and let go
comptime KEEP: Int = 1    # Nothing
comptime HOLD: Int = 2    # Take part, and let go if they did so just now

# Keeps two joints that want the same solvable: they share the impulse. Relative to the compliance.
comptime SHARE: Float64 = 1e-10


@always_inline
def holds(drive: Int32) -> Bool:
    """Whether a drive in this part takes a row of its joint."""
    return drive == DRIVE_LOW or drive == DRIVE_HIGH or drive == DRIVE_TRACK


def fold_tree(world: PhysicsWorld, bank: PhysicsJointBank, mut tree: TreeSpan, moving: Bool):
    """Prepares a tree for the current pose. With `moving`, springs take part.

    Each link leaves in the node above it the compliance of that body with the branch attached. If the
    tree touches something, the node below gets that of its body with the whole tree attached.
    """
    for n in range(Int(tree.node), Int(tree.node_end)):
        _free_compliance(world, Int(bank.node_bodies()[unsafe_offset=n]), bank.node(n))
    for l in range(Int(tree.link), Int(tree.link_end)):
        ref link = bank.links()[unsafe_offset=l]
        ref s = bank.states()[unsafe_offset=Int(link.joint)]
        link.rows = 0
        if s.impulse_scale != Float32(0.0) and not moving:
            continue
        var driven = tree.driven and bank.drives()[unsafe_offset=Int(link.joint)].acts()
        var count = _lay_rows(bank.joints()[unsafe_offset=Int(link.joint)], s, s.a == link.below, driven, bank.link(l))
        if driven and not holds(s.drive):
            count -= 1
        link.rows = Int32(count)
        comptime for rows in range(1, MAX_ROWS + 1):
            if count == rows:
                _fold_link[rows](world, bank, l, tree.touched)
    tree.folded = moving or not tree.soft
    if not tree.touched:
        return
    # From the root down, the compliance of each body with the whole tree attached
    for l in range(Int(tree.link_end) - 1, Int(tree.link) - 1, -1):
        var link = bank.links()[unsafe_offset=l]
        if link.node_below < 0:
            continue
        comptime for rows in range(1, MAX_ROWS + 1):
            if Int(link.rows) == rows:
                _attach_above[rows](bank.link(l), bank.node(Int(link.node_above)), bank.node(Int(link.node_below)))


def _fold_link[count: Int](world: PhysicsWorld, bank: PhysicsJointBank, l: Int, touched: Bool):
    var link = bank.links()[unsafe_offset=l]
    ref s = bank.states()[unsafe_offset=Int(link.joint)]
    var rows = bank.link(l)
    var above = bank.node(Int(link.node_above))
    var spring = s.impulse_scale != Float32(0.0)
    var ease_above = ease(world, Int(link.above))
    var ease_below = ease(world, Int(link.below))
    var hold = Array[Row, count](fill=Row(0.0))
    var follow = Array[Row, count](fill=Row(0.0))
    var ups = Array[Row, count](fill=Row(0.0))
    var downs = Array[Row, count](fill=Row(0.0))
    comptime for k in range(count):
        var on_above = rows[unsafe_offset=LINK_ABOVE + k]
        var on_below = rows[unsafe_offset=LINK_BELOW + k]
        ups[k] = _give(above, on_above)
        if link.node_below >= 0:
            downs[k] = _give(bank.node(Int(link.node_below)), on_below)
        rows[unsafe_offset=LINK_GIVE + k] = ups[k]
        # A share of the compliance the joint has between its two bodies alone
        var soft_up = Row(0.0)
        var soft_down = Row(0.0)
        if spring:
            var soft = Float64(s.impulse_scale) / Float64(s.mass_scale)
            soft_up = _give_alone(world, Int(link.above), on_above) * soft
            soft_down = _give_alone(world, Int(link.below), on_below) * soft
        comptime for i in range(k + 1):
            var to_above = rows[unsafe_offset=LINK_ABOVE + i]
            var to_below = rows[unsafe_offset=LINK_BELOW + i]
            var down = _dot(to_below, downs[k])
            if spring:
                down += (to_above * soft_up + to_below * soft_down).reduce_add()
            comptime if i == k:
                down += SHARE * (on_above * on_above * ease_above + on_below * on_below * ease_below).reduce_add()
            var both = down + _dot(to_above, ups[k])
            _put_both(follow, k, i, down)
            _put_both(hold, k, i, both)
    _invert[count](hold)
    var parts = Array[Row, count](fill=Row(0.0))
    comptime for k in range(count):
        rows[unsafe_offset=LINK_HOLD + k] = hold[k]
        var part = Row(0.0)
        comptime for j in range(count):
            part = part + ups[j] * hold[k][j]
        parts[k] = part
    comptime for i in range(6):
        var column = above[unsafe_offset=i]
        comptime for k in range(count):
            column = column - parts[k] * ups[k][_lane(i)]
        above[unsafe_offset=i] = column
    if not touched or link.node_below < 0:
        return
    # The body below while the one above stands still
    _invert[count](follow)
    var below = bank.node(Int(link.node_below))
    comptime for k in range(count):
        var part = Row(0.0)
        comptime for j in range(count):
            part = part + downs[j] * follow[k][j]
        parts[k] = part
        rows[unsafe_offset=LINK_FOLLOW + k] = part
    comptime for i in range(6):
        var column = below[unsafe_offset=i]
        comptime for k in range(count):
            column = column - parts[k] * downs[k][_lane(i)]
        below[unsafe_offset=i] = column


def _attach_above[count: Int](rows: RowsPtr, above: RowsPtr, below: RowsPtr):
    """Adds what the body below gains when the one above gives way, with all that hangs from it."""
    var parts = Array[Row, count](fill=Row(0.0))
    comptime for k in range(count):
        var up = _give(above, rows[unsafe_offset=LINK_ABOVE + k])
        var part = Row(0.0)
        comptime for j in range(count):
            part = part + rows[unsafe_offset=LINK_FOLLOW + j] * _dot(rows[unsafe_offset=LINK_ABOVE + j], up)
        parts[k] = part
    comptime for i in range(6):
        var column = below[unsafe_offset=i]
        comptime for k in range(count):
            column = column + parts[k] * rows[unsafe_offset=LINK_FOLLOW + k][_lane(i)]
        below[unsafe_offset=i] = column


@always_inline
def follow_above(bank: PhysicsJointBank, l: Int, change: Row) -> Row:
    """How the body below link `l` moves when the one above changes its motion."""
    var rows = bank.link(l)
    var out = Row(0.0)
    for k in range(Int(bank.links()[unsafe_offset=l].rows)):
        out = out + rows[unsafe_offset=LINK_FOLLOW + k] * _dot(rows[unsafe_offset=LINK_ABOVE + k], change)
    return out


@always_inline
def send_above(bank: PhysicsJointBank, l: Int, push: Row) -> Row:
    """The impulse on the body above link `l` that does there what `push` does on the one below."""
    var rows = bank.link(l)
    var out = Row(0.0)
    for k in range(Int(bank.links()[unsafe_offset=l].rows)):
        out = out + rows[unsafe_offset=LINK_ABOVE + k] * _dot(rows[unsafe_offset=LINK_FOLLOW + k], push)
    return out


comptime AIM: Int = 0    # Before the bodies move: velocities that keep rigid joints closed, and the pull of springs
comptime STOP: Int = 1   # Velocities that leave rigid joints at rest
comptime CLOSE: Int = 2  # Displacements that close rigid joints
comptime HIT: Int = 3    # The same as STOP in a round of impacts


@always_inline
def arc_share(turn2: Float32) -> Float32:
    """How much of the bend of an arc to follow when a substep turns by the root of `turn2`."""
    return ARC_TURN2 / turn2 if turn2 > ARC_TURN2 else Float32(1.0)


@always_inline
def capped(v: Vec3f, limit: Float32) -> Vec3f:
    var l2 = v.length_sq()
    return v * (limit / sqrt(l2)) if l2 > limit * limit else v


@always_inline
def _wanted[stage: Int](world: PhysicsWorld, joint: PhysicsJoint, s: JointState, h: Float32) -> Tuple[Vec3f, Vec3f]:
    """What the joint adds to the slip and spin of B against A for them to be zero. Only x counts for a line."""
    var none = Vec3f(0.0, 0.0, 0.0)
    comptime if stage == STOP or stage == HIT:
        return none, none
    var length = s.gap.length()
    comptime if stage == CLOSE:
        var limit = JOINT_MAX_PUSH * h
        if is_line(joint):
            return Vec3f(min(max(length - joint.rest_length, -limit), limit), 0.0, 0.0), none
        return capped(s.gap, limit), capped(s.turn, limit)
    if not is_line(joint):
        return s.bend + s.gap * s.rate, s.bend_turn + s.turn * s.rate
    var ma = load_motion(world, Int(s.a))
    var mb = load_motion(world, Int(s.b))
    var slip = (mb.v + mb.w.cross(s.arm_b)) - (ma.v + ma.w.cross(s.arm_a)) + s.bend
    var more = s.bend.dot(s.block.normal) + (length - joint.rest_length) * s.rate
    if length > MIN_LENGTH:
        # Growth of |gap + h slip| over |gap|, written without their difference
        var growth = (Float32(2.0) * s.gap.dot(slip) + h * slip.dot(slip)) / (length + (s.gap + slip * h).length())
        more += (growth - slip.dot(s.block.normal)) * arc_share(h * h * slip.dot(slip) / (length * length))
    return Vec3f(more, 0.0, 0.0), none


@always_inline
def _wanted_drive[stage: Int](s: JointState, d: JointDrive, h: Float32) -> Float64:
    """The same along the axis of a drive that is held."""
    if s.drive == DRIVE_TRACK:
        return Float64(-d.speed) if stage != CLOSE else 0.0
    comptime if stage == STOP or stage == HIT:
        return 0.0
    var high = d.swing if d.swing > Float32(0.0) else d.high
    var past = s.travel - (d.low if s.drive == DRIVE_LOW else high)
    comptime if stage == AIM:
        return Float64(min(max(past / h, -JOINT_MAX_PUSH), JOINT_MAX_PUSH))
    past = min(past, Float32(0.0)) if s.drive == DRIVE_LOW else max(past, Float32(0.0))
    return Float64(min(max(past, -JOINT_MAX_PUSH * h), JOINT_MAX_PUSH * h))


@always_inline
def _motion_row(world: PhysicsWorld, body: Int) -> Row:
    var m = state_row(world, body, 0).unsafe_load[width=TILE_WIDTH](0)
    m[3] = 0.0  # The inverse mass
    return m.cast[DType.float64]()


def _push_drives[stage: Int](bank: PhysicsJointBank, tree: TreeSpan, h: Float32):
    """Adds the drives without a row to the known impulses: before the bodies move, motors that give all they have, and
    in an impact, limits that let go and take back what they gave in the rounds before."""
    for l in range(Int(tree.link), Int(tree.link_end)):
        var link = bank.links()[unsafe_offset=l]
        ref s = bank.states()[unsafe_offset=Int(link.joint)]
        if holds(s.drive) or (s.drive == DRIVE_FREE and s.limit_given == Float32(0.0)):
            continue
        var push = Float64(-s.limit_given)
        comptime if stage == AIM:
            var most = bank.drives()[unsafe_offset=Int(link.joint)].force * h
            push = Float64((most if s.drive == DRIVE_PUSH else -most) - s.motor_given)
        if s.a == link.below:
            push = -push
        var row = _locked_rows(bank.joints()[unsafe_offset=Int(link.joint)])
        var rows = bank.link(l)
        var above = bank.node(Int(link.node_above))
        above[unsafe_offset=NODE_PUSH] = above[unsafe_offset=NODE_PUSH] - rows[unsafe_offset=LINK_ABOVE + row] * push
        if link.node_below >= 0:
            var below = bank.node(Int(link.node_below))
            below[unsafe_offset=NODE_PUSH] = below[unsafe_offset=NODE_PUSH] + rows[unsafe_offset=LINK_BELOW + row] * push


@always_inline
def _wanted_rows[stage: Int](world: PhysicsWorld, bank: PhysicsJointBank, l: Int, h: Float32) -> Row:
    """What the joint of link `l` adds to the slip along each of its rows, B against A."""
    var link = bank.links()[unsafe_offset=l]
    ref joint = bank.joints()[unsafe_offset=Int(link.joint)]
    ref s = bank.states()[unsafe_offset=Int(link.joint)]
    var out = Row(0.0)
    comptime if stage != STOP and stage != HIT:
        var at, turn = _wanted[stage](world, joint, s, h)
        var place = _row(at, turn)
        if joint.kind == JOINT_SLIDER or joint.kind == JOINT_HINGE:
            var rows = bank.link(l)
            var spin = _row(Vec3f(0.0, 0.0, 0.0), turn)
            if joint.kind == JOINT_HINGE:
                out = place
                out[3] = _dot(rows[unsafe_offset=LINK_BELOW + 3], spin)
                out[4] = _dot(rows[unsafe_offset=LINK_BELOW + 4], spin)
            else:
                var along = _row(at, Vec3f(0.0, 0.0, 0.0))
                out = place.shuffle[0, 1, 4, 5, 6, 3, 3, 3]()
                out[0] = _dot(rows[unsafe_offset=LINK_BELOW], along)
                out[1] = _dot(rows[unsafe_offset=LINK_BELOW + 1], along)
        else:
            out = place.shuffle[0, 1, 2, 4, 5, 6, 3, 3]()
    var locked = _locked_rows(joint)
    if Int(link.rows) > locked:
        out[locked] = _wanted_drive[stage](s, bank.drives()[unsafe_offset=Int(link.joint)], h)
    return -out if s.a == link.below else out


@always_inline
def _pull_up[count: Int](rows: RowsPtr, above: RowsPtr, down: Row, wanted: Row):
    """The impulse of a joint if nothing pulled the body above, which then moves by it."""
    var up = above[unsafe_offset=NODE_MOTION]
    var pull = Row(0.0)
    comptime for k in range(count):
        var off = (rows[unsafe_offset=LINK_BELOW + k] * down - rows[unsafe_offset=LINK_ABOVE + k] * up).reduce_add() + wanted[k]
        pull = pull - rows[unsafe_offset=LINK_HOLD + k] * off
    comptime for k in range(count):
        up = up - rows[unsafe_offset=LINK_GIVE + k] * pull[k]
    above[unsafe_offset=NODE_MOTION] = up
    rows[unsafe_offset=LINK_PULL] = pull


@always_inline
def _pull_down[count: Int](bank: PhysicsJointBank, l: Int):
    """Adds to it what holds the body above, which is known by then, and gives it to both bodies."""
    var link = bank.links()[unsafe_offset=l]
    var rows = bank.link(l)
    var above = bank.node(Int(link.node_above))
    var held = above[unsafe_offset=NODE_PULL]
    var pull = rows[unsafe_offset=LINK_PULL]
    comptime for k in range(count):
        pull = pull + rows[unsafe_offset=LINK_HOLD + k] * _dot(rows[unsafe_offset=LINK_GIVE + k], held)
    rows[unsafe_offset=LINK_PULL] = pull
    comptime for k in range(count):
        held = held - rows[unsafe_offset=LINK_ABOVE + k] * pull[k]
    above[unsafe_offset=NODE_PULL] = held
    if link.node_below < 0:
        return
    var below = bank.node(Int(link.node_below))
    var hangs = below[unsafe_offset=NODE_PULL]
    comptime for k in range(count):
        hangs = hangs + rows[unsafe_offset=LINK_BELOW + k] * pull[k]
    below[unsafe_offset=NODE_PULL] = hangs


def solve_tree[stage: Int](world: PhysicsWorld, bank: PhysicsJointBank, tree: TreeSpan, h: Float32, again: Bool = False):
    """Finds the impulse of every joint of a folded tree, and the motion of its bodies.

    The node of each body keeps its velocity for AIM, STOP and HIT, and its displacement for CLOSE. `again`
    starts from the same velocities as the last solution, with what the contacts did since.
    """
    var known = again or ((stage == AIM or stage == HIT) and tree.driven)  # Impulses, of contacts or drives
    for n in range(Int(tree.node), Int(tree.node_end)):
        var node = bank.node(n)
        node[unsafe_offset=NODE_PULL] = Row(0.0)
        node[unsafe_offset=NODE_PUSH] = Row(0.0)
        comptime if stage == CLOSE:
            node[unsafe_offset=NODE_MOTION] = Row(0.0)
        else:
            if not again:
                node[unsafe_offset=NODE_START] = _motion_row(world, Int(bank.node_bodies()[unsafe_offset=n]))
                node[unsafe_offset=NODE_STRUCK] = Row(0.0)
            node[unsafe_offset=NODE_MOTION] = node[unsafe_offset=NODE_START]
    if known:
        comptime if stage == AIM or stage == HIT:
            _push_drives[stage](bank, tree, h)
        for n in range(Int(tree.node), Int(tree.node_end)):
            var node = bank.node(n)
            node[unsafe_offset=NODE_PUSH] = node[unsafe_offset=NODE_PUSH] + node[unsafe_offset=NODE_STRUCK]
            node[unsafe_offset=NODE_MOTION] = node[unsafe_offset=NODE_START] + _give_own(node, node[unsafe_offset=NODE_PUSH])
    for l in range(Int(tree.link), Int(tree.link_end)):
        var link = bank.links()[unsafe_offset=l]
        if link.rows == 0:
            continue
        var down = Row(0.0)
        if link.node_below >= 0:
            down = bank.node(Int(link.node_below))[unsafe_offset=NODE_MOTION]
        elif stage != CLOSE:
            down = _motion_row(world, Int(link.below))
        var wanted = _wanted_rows[stage](world, bank, l, h)
        comptime for count in range(1, MAX_ROWS + 1):
            if Int(link.rows) == count:
                _pull_up[count](bank.link(l), bank.node(Int(link.node_above)), down, wanted)
    for l in range(Int(tree.link_end) - 1, Int(tree.link) - 1, -1):
        comptime for count in range(1, MAX_ROWS + 1):
            if Int(bank.links()[unsafe_offset=l].rows) == count:
                _pull_down[count](bank, l)
    for n in range(Int(tree.node), Int(tree.node_end)):
        var node = bank.node(n)
        var change = _give_own(node, node[unsafe_offset=NODE_PULL] + node[unsafe_offset=NODE_PUSH])
        comptime if stage == CLOSE:
            node[unsafe_offset=NODE_MOTION] = change
        else:
            node[unsafe_offset=NODE_MOTION] = node[unsafe_offset=NODE_START] + change
            node[unsafe_offset=NODE_CHANGE] = Row(0.0)


def move_tree(world: PhysicsWorld, bank: PhysicsJointBank, tree: TreeSpan):
    """Gives the bodies the velocities that `solve_tree` found."""
    for n in range(Int(tree.node), Int(tree.node_end)):
        var row = state_row(world, Int(bank.node_bodies()[unsafe_offset=n]), 0)
        var motion = bank.node(n)[unsafe_offset=NODE_MOTION].cast[DType.float32]()
        motion[3] = row[unsafe_offset=3]  # The inverse mass
        row.unsafe_store[width=TILE_WIDTH](0, motion)


def settle_drives[stage: Int](
    world: PhysicsWorld, bank: PhysicsJointBank, mut tree: TreeSpan, h: Float32, again: Bool = False, may: Int = CHANGE
):
    """Solves a tree until its drives agree, and gives its bodies their velocities.

    AIM is for the time before the bodies move, and HIT for an impact. A spring pulls once per substep, with the
    stretch and the arms it has at the start, and so does a motor that gives all it has.
    """
    if may == HOLD:
        for l in range(Int(tree.link), Int(tree.link_end)):
            ref s = bank.states()[unsafe_offset=Int(bank.links()[unsafe_offset=l].joint)]
            s.held = holds(s.drive)
    var attempt = 0
    while True:
        if not tree.folded:
            fold_tree(world, bank, tree, stage == AIM)
        solve_tree[stage](world, bank, tree, h, again or attempt > 0)
        attempt += 1
        if may == KEEP or not tree.driven or (stage == AIM and attempt == DRIVE_PASSES):
            break
        if not _review_drives[stage](world, bank, tree, h, may, attempt < DRIVE_PASSES):
            break
        tree.folded = False
    comptime if stage == HIT:
        if tree.driven:
            _add_up_drives(bank, tree)
    move_tree(world, bank, tree)


def _add_up_drives(bank: PhysicsJointBank, tree: TreeSpan):
    """Adds what limits and motors gave in a round of impacts. A limit only pushes: the motor gives what pulls."""
    for l in range(Int(tree.link), Int(tree.link_end)):
        ref s = bank.states()[unsafe_offset=Int(bank.links()[unsafe_offset=l].joint)]
        var pull = _drive_pull(bank, l) + s.limit_given
        s.limit_given = max(pull, 0.0) if s.drive == DRIVE_LOW else (min(pull, 0.0) if s.drive == DRIVE_HIGH else 0.0)
        if holds(s.drive):
            s.motor_given += pull - s.limit_given


@always_inline
def _drive_pull(bank: PhysicsJointBank, l: Int) -> Float32:
    """Impulse on B along the axis of the drive of link `l`, if that has a row."""
    var link = bank.links()[unsafe_offset=l]
    var row = _locked_rows(bank.joints()[unsafe_offset=Int(link.joint)])
    if Int(link.rows) <= row:
        return 0.0
    var pull = Float32(bank.link(l)[unsafe_offset=LINK_PULL][row])
    return -pull if bank.states()[unsafe_offset=Int(link.joint)].a == link.below else pull


@always_inline
def _drive_rate(world: PhysicsWorld, bank: PhysicsJointBank, l: Int, below: Row, above: Row) -> Float32:
    """Speed of B against A along the axis of the drive of link `l`, for these motions of its bodies."""
    var link = bank.links()[unsafe_offset=l]
    var row = _locked_rows(bank.joints()[unsafe_offset=Int(link.joint)])
    var rows = bank.link(l)
    var rate = Float32(_dot(rows[unsafe_offset=LINK_BELOW + row], below) - _dot(rows[unsafe_offset=LINK_ABOVE + row], above))
    return -rate if bank.states()[unsafe_offset=Int(link.joint)].a == link.below else rate


def close_limits(world: PhysicsWorld, bank: PhysicsJointBank, mut tree: TreeSpan, h: Float32) -> Bool:
    """Stops the joints that the last impacts drive past a limit they are at, before the next ones are marked. Returns
    whether there was one."""
    var any = False
    for l in range(Int(tree.link), Int(tree.link_end)):
        var link = bank.links()[unsafe_offset=l]
        var d = bank.drives()[unsafe_offset=Int(link.joint)]
        ref s = bank.states()[unsafe_offset=Int(link.joint)]
        s.limit_given = 0.0
        s.stop = DRIVE_FREE
        if not d.acts() or s.impulse_scale != Float32(0.0) or s.drive == DRIVE_LOW or s.drive == DRIVE_HIGH:
            continue
        var high = d.swing if d.swing > Float32(0.0) else d.high
        var at_low = d.low <= d.high and s.travel <= d.low + LIMIT_SLACK
        var at_high = (d.low <= d.high or d.swing > Float32(0.0)) and s.travel >= high - LIMIT_SLACK
        if not (at_low or at_high):
            continue
        if not tree.folded:
            fold_tree(world, bank, tree, False)
        var rate = _drive_rate(
            world, bank, l, _motion_row(world, Int(link.below)), _motion_row(world, Int(link.above))
        )
        if at_low and rate <= Float32(0.0):
            s.drive = DRIVE_LOW
        elif at_high and rate >= Float32(0.0):
            s.drive = DRIVE_HIGH
        else:
            continue
        any = True
    if any:
        tree.folded = False
        settle_drives[HIT](world, bank, tree, h)
    for l in range(Int(tree.link), Int(tree.link_end)):
        ref s = bank.states()[unsafe_offset=Int(bank.links()[unsafe_offset=l].joint)]
        s.limit_given = 0.0
        if s.drive == DRIVE_LOW or s.drive == DRIVE_HIGH:
            s.stop = s.drive
    return any


def _review_drives[stage: Int](
    world: PhysicsWorld, bank: PhysicsJointBank, mut tree: TreeSpan, h: Float32, may: Int, may_stop: Bool
) -> Bool:
    """Looks at what the solved tree asks of its limits and motors. Returns whether one changed its
    part, and the tree has to be solved again.

    A limit only pushes. A motor stays within its force and stops at a limit, unless it can lift
    the joint off it. An impact takes no time, so it only makes them let go, and a limit takes part
    again if the joint was at it before. `may_stop` allows that.
    """
    var changed = False
    for l in range(Int(tree.link), Int(tree.link_end)):
        var link = bank.links()[unsafe_offset=l]
        var d = bank.drives()[unsafe_offset=Int(link.joint)]
        if not d.acts():
            continue
        ref s = bank.states()[unsafe_offset=Int(link.joint)]
        if may == HOLD and s.held:
            continue
        var below = _motion_row(world, Int(link.below))
        if link.node_below >= 0:
            below = bank.node(Int(link.node_below))[unsafe_offset=NODE_MOTION]
        var above = bank.node(Int(link.node_above))[unsafe_offset=NODE_MOTION]
        var rate = _drive_rate(world, bank, l, below, above)
        var pull = _drive_pull(bank, l) + s.limit_given
        var least = -d.force * h - s.motor_given  # What the motor has left
        var most = d.force * h - s.motor_given
        var motor = DRIVE_TRACK if d.force > Float32(0.0) else DRIVE_FREE
        var next = s.drive
        if next == DRIVE_LOW:
            if pull < (least if d.speed <= Float32(0.0) else (most if stage == AIM else Float32(0.0))):
                next = motor
        elif next == DRIVE_HIGH:
            if pull > (most if d.speed >= Float32(0.0) else (least if stage == AIM else Float32(0.0))):
                next = motor
        elif next == DRIVE_TRACK and (pull > most or pull < least):
            next = DRIVE_PUSH if pull > most else DRIVE_PULL
        elif stage == AIM and (
            next == DRIVE_FREE or (next == DRIVE_PUSH and rate > d.speed) or (next == DRIVE_PULL and rate < d.speed)
        ):
            next = motor
        if stage == HIT and may_stop and s.stop != DRIVE_FREE and s.drive != DRIVE_LOW and s.drive != DRIVE_HIGH:
            var side = DRIVE_LOW if rate < Float32(0.0) else DRIVE_HIGH
            if rate != Float32(0.0) and (s.stop == side or d.low == d.high):  # Equal limits stop it both ways
                next = side
        if stage == AIM and s.drive != DRIVE_LOW and s.drive != DRIVE_HIGH:
            var there = s.travel + h * rate
            var high = d.swing if d.swing > Float32(0.0) else d.high
            # A load that a motor cannot hold takes the joint the other way, not on to the limit
            var gives = s.drive == DRIVE_TRACK
            if d.low <= d.high and there < d.low - LIMIT_SLACK and not (gives and next == DRIVE_PULL):
                next = DRIVE_LOW
            elif (d.low <= d.high or d.swing > Float32(0.0)) and there > high + LIMIT_SLACK and not (
                gives and next == DRIVE_PUSH
            ):
                next = DRIVE_HIGH
        tree.redo = tree.redo or (holds(s.drive) and not holds(next))
        changed = changed or next != s.drive
        s.drive = next
    return changed
