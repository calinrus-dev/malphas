"""What the joints of a tree do in a substep, and the trees that touch nothing through all of them."""

from math.vec import Vec3f
from .dynamics import integrate_positions, integrate_velocities, load_motion
from .jobs import JOINTS_PER_JOB, LoopArgs
from .joint_bank import JOINT_DISTANCE, JOINT_SLIDER, PhysicsJointBank, TreeSpan, joints_at
from .joint_tree import (
    AIM, CLOSE, NODE_MOTION, NODE_SENT, STOP, _row, fold_tree, is_line, move_tree, settle_drives, solve_tree,
)
from .joint_ops import _bend, _gyro_acceleration, _line_normal, _place_anchors, _refresh, _shift
from .joint_tiles import MAX_LOOP_JOBS
from .tree_order import tree_runs
from .world import PhysicsWorld

comptime CLOSED: Float64 = 1e-9   # A smaller correction of a pose, in m and rad, is left out
comptime SHIFTED: Float64 = 1e-6  # A larger one changes how the joints of a tree pull


@always_inline
def _spin_and_change(world: PhysicsWorld, bank: PhysicsJointBank, body: Int32, node: Int32) -> Tuple[Vec3f, Vec3f]:
    """Angular velocity and gyroscopic acceleration of a body of a tree, which its node keeps while the
    joints bend. A fixed body has none."""
    if node < 0:
        return load_motion(world, Int(body)).w, Vec3f(0.0, 0.0, 0.0)
    var r = bank.node(Int(node))[unsafe_offset=NODE_SENT].cast[DType.float32]()
    return Vec3f(r[0], r[1], r[2]), Vec3f(r[4], r[5], r[6])


def bend_tree(world: PhysicsWorld, bank: PhysicsJointBank, tree: TreeSpan, h: Float32, refreshed: Bool):
    """Works out how the paths of the anchors of a tree bend, before any impulse of the substep."""
    if not refreshed:
        refresh_tree(world, bank, tree)
    for n in range(Int(tree.node), Int(tree.node_end)):
        var body = Int(bank.node_bodies()[unsafe_offset=n])
        var w = load_motion(world, body).w
        bank.node(n)[unsafe_offset=NODE_SENT] = _row(w, _gyro_acceleration(world, body, w))
    for l in range(Int(tree.link), Int(tree.link_end)):
        var link = bank.links()[unsafe_offset=l]
        ref s = bank.states()[unsafe_offset=Int(link.joint)]
        var w, g = _spin_and_change(world, bank, link.below, link.node_below)
        var w_up, g_up = _spin_and_change(world, bank, link.above, link.node_above)
        if s.a == link.below:
            _bend(s, w, g, w_up, g_up, h)
        else:
            _bend(s, w_up, g_up, w, g, h)


def refresh_tree(world: PhysicsWorld, bank: PhysicsJointBank, tree: TreeSpan):
    for l in range(Int(tree.link), Int(tree.link_end)):
        var k = Int(bank.links()[unsafe_offset=l].joint)
        ref joint = bank.joints()[unsafe_offset=k]
        ref s = bank.states()[unsafe_offset=k]
        var driven = tree.driven and bank.drives()[unsafe_offset=k].acts()
        if joint.kind != JOINT_DISTANCE or driven:
            _refresh(world, joint, s, driven)
            continue
        _ = _place_anchors(world, s)
        if is_line(joint):
            s.block.normal = _line_normal(s.gap)


def _is_open(bank: PhysicsJointBank, tree: TreeSpan) -> Bool:
    """Whether a joint is so far from closed that closing it should move one of its bodies by more than SHIFTED.
    A wrong guess only costs time. The gap of a line or a slider is not its error, so those do not count."""
    for l in range(Int(tree.link), Int(tree.link_end)):
        var k = Int(bank.links()[unsafe_offset=l].joint)
        ref joint = bank.joints()[unsafe_offset=k]
        ref s = bank.states()[unsafe_offset=k]
        if is_line(joint) or joint.kind == JOINT_SLIDER:
            continue
        if max(s.gap.length_sq(), s.turn.length_sq()) > Float32(4.0 * SHIFTED * SHIFTED):
            return True
    return False


def solve_joint_tree(world: PhysicsWorld, bank: PhysicsJointBank, mut tree: TreeSpan, h: Float32, use_bias: Bool):
    """The same as `joints_solve` for the joints of a tree.

    The fold that closes the gaps also serves until the bodies move again, unless closing them moved a
    body by more than SHIFTED. A light link under a heavy load would turn away from a pull that acts where
    the link no longer is. A tree with springs closes without them, so the next bodies need another fold.
    """
    if use_bias:
        settle_drives[AIM](world, bank, tree, h)
        return
    for l in range(Int(tree.link), Int(tree.link_end)):
        bank.states()[unsafe_offset=Int(bank.links()[unsafe_offset=l].joint)].motor_given = 0.0
    refresh_tree(world, bank, tree)
    # Only the last fold before the contacts has to serve them
    var again = not tree.soft and tree.touched and _is_open(bank, tree)
    tree.touched = tree.touched and not again
    fold_tree(world, bank, tree, False)
    tree.touched = tree.touched or again
    solve_tree[CLOSE](world, bank, tree, h)
    var most = 0.0
    for n in range(Int(tree.node), Int(tree.node_end)):
        var move = bank.node(n)[unsafe_offset=NODE_MOTION]
        var size = (move * move).reduce_add()
        if size < CLOSED * CLOSED:
            continue
        most = max(most, size)
        _shift(
            world, Int(bank.node_bodies()[unsafe_offset=n]), Vec3f(Float32(move[0]), Float32(move[1]), Float32(move[2])),
            Vec3f(Float32(move[4]), Float32(move[5]), Float32(move[6])),
        )
    if tree.soft or most > SHIFTED * SHIFTED:
        refresh_tree(world, bank, tree)
        again = not tree.soft
    if again:
        fold_tree(world, bank, tree, False)
    solve_tree[STOP](world, bank, tree, h)
    move_tree(world, bank, tree)


@always_inline
def tree_grain(bank: PhysicsJointBank) -> Int:
    """Trees of one block of a loop over `loose_trees`. Among many, most can be free and take no time."""
    return max(bank.loose_trees // 64, 1)


def bend_trees(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """`bend_tree` for some trees but the free ones. `args.mask` is 1 if their joints are refreshed."""
    ref bank = joints_at(args.at)[]
    for t in range(begin, end):
        ref tree = bank.trees()[unsafe_offset=t]
        if not tree.free:
            bend_tree(world, bank, tree, args.h, args.mask != 0)
    return 0


def solve_joint_trees[use_bias: Bool](world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    ref bank = joints_at(args.at)[]
    for t in range(begin, end):
        ref tree = bank.trees()[unsafe_offset=t]
        if not tree.free:
            solve_joint_tree(world, bank, tree, args.h, use_bias)
    return 0


def count_tree_jobs(bank: PhysicsJointBank, bound: Int) -> Int:
    """Threads for the `bound` joints of the trees that are not free. The largest tree is work for one."""
    var longest = 1
    for t in range(bank.loose_trees):
        ref tree = bank.trees()[unsafe_offset=t]
        if not tree.free:
            longest = max(longest, Int(tree.link_end - tree.link))
    return min(MAX_LOOP_JOBS, bound // JOINTS_PER_JOB, bound // longest)


def step_free_trees(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Takes some runs of free trees through all the substeps of the step."""
    ref bank = joints_at(args.at)[]
    for i in range(begin, end):
        var run = tree_runs(world)[unsafe_offset=i]
        for substep in range(args.first):
            _ = integrate_velocities(world, args, Int(run.tile), Int(run.tile_end))
            for t in range(Int(run.tree), Int(run.tree_end)):
                ref tree = bank.trees()[unsafe_offset=t]
                if tree.free:
                    bend_tree(world, bank, tree, args.h, substep > 0)
                    solve_joint_tree(world, bank, tree, args.h, True)
            _ = integrate_positions(world, args, Int(run.tile), Int(run.tile_end))
            for t in range(Int(run.tree), Int(run.tree_end)):
                ref tree = bank.trees()[unsafe_offset=t]
                if tree.free:
                    solve_joint_tree(world, bank, tree, args.h, False)
    return 0
