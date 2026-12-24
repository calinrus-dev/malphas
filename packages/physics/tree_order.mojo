"""Trees among the joints of a step: which joints close no loop, and in what order they are solved.

A tree that touches nothing moves the same whatever happens outside it. It goes through all the substeps
on its own, together with a few others, so that what they need stays in the cache and threads can share
them. The rest take part in every substep of the scene.
"""

from std.memory import Pointer
from math.vec import TILE_WIDTH, Vec3f
from .bounds import is_driven, scratch_column
from .joint_bank import JOINT_SLIDER, JointState, PhysicsJointBank, TreeLink, TreeSpan, _JOINT_FREE
from .world import PhysicsWorld

# Scratch columns while the solver runs. The first two name the tree and the node of a body.
comptime TREE_COLUMN: Int = 0
comptime NODE_COLUMN: Int = 1
comptime DEGREE_COLUMN: Int = 2  # Joints a body has left
comptime LEFT_COLUMN: Int = 3    # XOR of them: the last one, at a leaf
comptime UNDER_COLUMN: Int = 4   # Joints below a body
comptime BRANCH_COLUMN: Int = 5  # End of the links of its next branch

comptime NONE: UInt32 = 0xFFFFFFFF  # No body, node or tree yet

comptime RUN_BODIES: Int = 32  # Bodies of a run, at least. Fewer would leave many lanes empty


@fieldwise_init
struct TreeRun(TrivialRegisterPassable):
    """Free trees that step together, and the tiles of `arrays.active` that hold their bodies. The trees between
    them that are not free do not count."""
    var tree: Int32
    var tree_end: Int32
    var tile: Int32
    var tile_end: Int32


@always_inline
def _end(s: JointState, side: Int) -> Int:
    return Int(s.a) if side == 0 else Int(s.b)


@always_inline
def _is_free(world: PhysicsWorld, body: Int32) -> Bool:
    return world.f32_col(world.off_inv_mass)[unsafe_offset=Int(body)] > Float32(0.0)


def _peel(world: PhysicsWorld, bank: PhysicsJointBank) -> Tuple[Int, Int]:
    """Lists the active joints that are not part of a loop, each after all those below it, and returns
    how many there are and how many of them, the first, hold a fixed body.

    A body with one joint left is a leaf. Taking leaves away one after another ends at a root, or at
    the bodies of a loop. DEGREE_COLUMN keeps the number of joints a body has left there, so it is not
    zero for the bodies of a loop and all that hangs from one.
    """
    var js = bank.joints()
    var ss = bank.states()
    var links = bank.links()
    var degree = world.u32_col(scratch_column(world, DEGREE_COLUMN))
    var left = world.u32_col(scratch_column(world, LEFT_COLUMN))
    for k in range(bank.joint_count):
        ref s = ss[unsafe_offset=k]
        s.active = s.active and js[unsafe_offset=k].kind != _JOINT_FREE
        s.direct = False
        if s.active:
            for side in range(2):
                degree[unsafe_offset=_end(s, side)] = 0
                left[unsafe_offset=_end(s, side)] = 0
    var n = 0
    for k in range(bank.joint_count):
        var s = ss[unsafe_offset=k]
        if not s.active:
            continue
        var free_a = _is_free(world, s.a)
        if free_a and _is_free(world, s.b):
            for side in range(2):
                degree[unsafe_offset=_end(s, side)] += 1
                left[unsafe_offset=_end(s, side)] ^= UInt32(k)
        else:
            links[unsafe_offset=n] = TreeLink(Int32(k), s.b if free_a else s.a, s.a if free_a else s.b, -1, -1, 0)
            n += 1
    var fixed = n
    for k in range(bank.joint_count):
        if not ss[unsafe_offset=k].active:
            continue
        for side in range(2):
            var below = _end(ss[unsafe_offset=k], side)
            while degree[unsafe_offset=below] == 1:
                var joint = left[unsafe_offset=below]
                var s = ss[unsafe_offset=Int(joint)]
                var above = Int(s.a) if Int(s.b) == below else Int(s.b)
                links[unsafe_offset=n] = TreeLink(Int32(joint), Int32(below), Int32(above), -1, -1, 0)
                n += 1
                degree[unsafe_offset=below] = 0
                degree[unsafe_offset=above] -= 1
                left[unsafe_offset=above] ^= joint
                below = above
    for l in range(n - 1, fixed - 1, -1):
        var link = links[unsafe_offset=l]
        if degree[unsafe_offset=Int(link.above)] != 0:
            degree[unsafe_offset=Int(link.below)] = 1
    return n, fixed


def order_trees(world: PhysicsWorld, mut bank: PhysicsJointBank):
    """Finds the trees among the active joints. Gauss-Seidel solves the rest: all in reach of a loop.
    Of those, a slider or a joint with a drive counts as a tree of its own, after the others.

    The links of a tree lie together, those of a branch too, and the one a branch hangs from comes
    after it. Its nodes run the other way, from the root down. Two trees share no body that moves.
    """
    var ss = bank.states()
    var links = bank.links()
    var spans = bank.trees()
    var degree = world.u32_col(scratch_column(world, DEGREE_COLUMN))
    var tree = world.u32_col(scratch_column(world, TREE_COLUMN))
    var nodes = world.u32_col(scratch_column(world, NODE_COLUMN))
    var under = world.u32_col(scratch_column(world, UNDER_COLUMN))
    var branch = world.u32_col(scratch_column(world, BRANCH_COLUMN))
    for i in range(world.high_water):
        nodes[unsafe_offset=i] = NONE
    var n, fixed = _peel(world, bank)
    for l in range(n):
        for end in range(2):
            var body = Int(links[unsafe_offset=l].below if end == 0 else links[unsafe_offset=l].above)
            tree[unsafe_offset=body] = NONE
            under[unsafe_offset=body] = 0
    for l in range(n):
        ref link = links[unsafe_offset=l]
        link.rows = 1 + (Int32(under[unsafe_offset=Int(link.below)]) if l >= fixed else Int32(0))
        under[unsafe_offset=Int(link.above)] += UInt32(link.rows)
    bank.tree_count = 0
    var next = UInt32(0)
    # Sorted into the rows of the links, which are free until the first fold
    for l in range(n - 1, -1, -1):
        var link = links[unsafe_offset=l]
        var above = Int(link.above)
        if degree[unsafe_offset=above] != 0:
            continue
        if tree[unsafe_offset=above] == NONE:  # Nothing holds it from above
            tree[unsafe_offset=above] = UInt32(bank.tree_count)
            var end = next + under[unsafe_offset=above]
            branch[unsafe_offset=above] = end
            spans[unsafe_offset=bank.tree_count] = TreeSpan(Int32(next), Int32(end), 0, 0, False, False, False, False, False, False, False)
            bank.tree_count += 1
            next = end
        var place = branch[unsafe_offset=above] - 1
        branch[unsafe_offset=above] -= UInt32(link.rows)
        link.node_below = -1
        if l >= fixed:
            link.node_below = 0
            tree[unsafe_offset=Int(link.below)] = tree[unsafe_offset=above]
            branch[unsafe_offset=Int(link.below)] = place
        bank.link(Int(place)).unsafe_bitcast[TreeLink]()[] = link
    var count = 0
    for t in range(bank.tree_count):
        ref span = spans[unsafe_offset=t]
        span.node = Int32(count)
        for l in range(Int(span.link_end) - 1, Int(span.link) - 1, -1):
            var link = bank.link(l).unsafe_bitcast[TreeLink]()[]
            if count == Int(span.node):
                nodes[unsafe_offset=Int(link.above)] = _add_node(bank, link.above, -1, count)
            link.node_above = Int32(nodes[unsafe_offset=Int(link.above)])
            if link.node_below >= 0:
                nodes[unsafe_offset=Int(link.below)] = _add_node(bank, link.below, l, count)
                link.node_below = Int32(nodes[unsafe_offset=Int(link.below)])
            links[unsafe_offset=l] = link
            ref s = ss[unsafe_offset=Int(link.joint)]
            _solve_directly(s)
            span.soft = span.soft or s.impulse_scale != Float32(0.0)
            span.driven = span.driven or bank.drives()[unsafe_offset=Int(link.joint)].acts()
        span.node_end = Int32(count)
    bank.loose_trees = bank.tree_count
    for k in range(bank.joint_count):
        ref s = ss[unsafe_offset=k]
        var needs_rows = bank.joints()[unsafe_offset=k].kind == JOINT_SLIDER or bank.drives()[unsafe_offset=k].acts()
        if not s.active or s.direct or not needs_rows:
            continue
        _solve_directly(s)
        var l = Int32(next)
        var node = Int32(count)
        _ = _add_node(bank, s.a, -1, count)  # A fixed body can only be the one below
        var below = Int32(_add_node(bank, s.b, Int(l), count)) if _is_free(world, s.b) else Int32(-1)
        links[unsafe_offset=Int(l)] = TreeLink(Int32(k), s.b, s.a, below, node, 0)
        spans[unsafe_offset=bank.tree_count] = TreeSpan(
            l, l + 1, node, Int32(count), False, s.impulse_scale != Float32(0.0),
            bank.drives()[unsafe_offset=k].acts(), False, False, False, False,
        )
        bank.tree_count += 1
        next += 1


@always_inline
def _solve_directly(mut s: JointState):
    """Each solution of a tree starts from nothing, so its joints carry no impulse from the last one."""
    s.direct = True
    s.force = Vec3f(0.0, 0.0, 0.0)
    s.torque = Vec3f(0.0, 0.0, 0.0)


@always_inline
def _add_node(bank: PhysicsJointBank, body: Int32, link: Int, mut count: Int) -> UInt32:
    bank.node_bodies()[unsafe_offset=count] = UInt32(body)
    bank.node_links()[unsafe_offset=count] = Int32(link)
    count += 1
    return UInt32(count - 1)


def find_free_trees(world: PhysicsWorld, bank: PhysicsJointBank) -> Int:
    """Marks the trees that have no contact and hang from nothing that moves by itself. Returns the number of
    their joints."""
    var joints = 0
    for t in range(bank.loose_trees):
        ref tree = bank.trees()[unsafe_offset=t]
        tree.free = not tree.touched
        for l in range(Int(tree.link), Int(tree.link_end)):
            var link = bank.links()[unsafe_offset=l]
            if link.node_below < 0 and is_driven(world, Int(link.below)):
                tree.free = False
        if tree.free:
            joints += Int(tree.link_end - tree.link)
    return joints


@always_inline
def is_in_free_tree(world: PhysicsWorld, bank: PhysicsJointBank, body: Int) -> Bool:
    if world.u32_col(scratch_column(world, NODE_COLUMN))[unsafe_offset=body] == NONE:
        return False
    return bank.trees()[unsafe_offset=Int(world.u32_col(scratch_column(world, TREE_COLUMN))[unsafe_offset=body])].free


@always_inline
def tree_runs(world: PhysicsWorld) -> Pointer[TreeRun, MutUntrackedOrigin]:
    """They lie in the array that sorted the pairs, which has room for one per body and more."""
    return world.u64_col(world.arrays.pairs_tmp).unsafe_bitcast[TreeRun]()


def fill_tile(world: PhysicsWorld, count: Int, body: UInt32) -> Int:
    """Fills the last tile of `arrays.active` with one body. Returns the new length."""
    var n = count
    while n % TILE_WIDTH != 0:
        world.u32_col(world.arrays.active)[unsafe_offset=n] = body
        n += 1
    return n


def list_tree_runs(world: PhysicsWorld, bank: PhysicsJointBank, count: Int, mut runs: Int) -> Int:
    """Appends the bodies of the free trees to the `count` entries of `arrays.active`, run by run. Returns the
    new length. The last body of a run fills its last tile, so that no two runs write the same row."""
    var n = count
    var begin = n
    var first = 0
    for t in range(bank.loose_trees):
        var tree = bank.trees()[unsafe_offset=t]
        if tree.free:
            for k in range(Int(tree.node), Int(tree.node_end)):
                world.u32_col(world.arrays.active)[unsafe_offset=n] = bank.node_bodies()[unsafe_offset=k]
                n += 1
        if n - begin >= RUN_BODIES or (t + 1 == bank.loose_trees and n > begin):
            n = fill_tile(world, n, world.u32_col(world.arrays.active)[unsafe_offset=n - 1])
            tree_runs(world)[unsafe_offset=runs] = TreeRun(
                Int32(first), Int32(t + 1), Int32(begin // TILE_WIDTH), Int32(n // TILE_WIDTH)
            )
            runs += 1
            begin = n
            first = t + 1
    return n
