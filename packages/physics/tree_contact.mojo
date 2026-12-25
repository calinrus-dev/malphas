"""Contacts of bodies in a tree of joints.

A contact that knows only the mass of a foot stops the foot, and the joints push it down again: it takes
as many sweeps to stop the body as that is heavier. Here an impulse on a body moves it as if the whole
tree hung from it, which `fold_tree` works out, so one sweep settles a contact on its own.

A sweep goes through the bodies from the root down, branch by branch. Before it leaves a branch it tells
the body above what the contacts did there, so each contact sees the velocities that all before it left.
The impulses then join those of the joints in another solution of the tree.
"""

from std.math import sqrt
from math.vec import TILE_WIDTH, Vec3f
from .bounds import scratch_column
from .coloring import GROUPS, TREE_GROUP, GroupStarts
from .contact import MAX_PATCH_POINTS
from .contact_solver import (
    ARM_A, ARM_CENTERS, ARM_ROWS, ARM_SEP, MAX_PUSH_SPEED, POINT_ROWS, PT_IMPACT_N, PT_IMPACT_T, PT_IMPACT_U, PT_JN,
    PT_JT, PT_JU, PT_SUM, RESTITUTION_THRESHOLD, ROW_A, ROW_B, ROW_COUNT, ROW_FRICTION, ROW_N, ROW_POINTS,
    ROW_RESTITUTION, ROW_T, ROW_U, Softness, _arms, _cone, _get, _pose_tile, _put, _tile,
)
from .dynamics import Motion, RowPtr, load_motion, store_motion
from .joint_bank import PhysicsJointBank, Row, RowsPtr, TreeSpan
from .joint_tree import (
    AIM, CHANGE, HOLD, KEEP, NODE_CHANGE, NODE_MOTION, NODE_SENT, NODE_STRUCK, STOP, _dot, _give, _give_alone, _row,
    ease, follow_above, move_tree, send_above, settle_drives, solve_tree,
)
from .point_contact import ARM_B, is_point_tile
from .tree_order import NODE_COLUMN, NONE, TREE_COLUMN
from .world import PhysicsWorld

# A body that its joints hold still gives no less than this share of what it would on its own. The rest
# of the impulse would go against the joints.
comptime HELD_SHARE: Float64 = 1e-4


@fieldwise_init
struct _Side(TrivialRegisterPassable):
    """One body of a contact: its velocity, and what an impulse on it does."""
    var body: Int
    var node: Int     # In a tree, or -1
    var rows: RowsPtr  # Of that node
    var free: Bool    # In no tree, and with a mass
    var motion: Row
    var push: Row     # Of this contact so far
    var ease: Row

    @staticmethod
    def load(world: PhysicsWorld, bank: PhysicsJointBank, body: Int) -> Self:
        var node = world.u32_col(scratch_column(world, NODE_COLUMN))[unsafe_offset=body]
        if node != NONE:
            var rows = bank.node(Int(node))
            var motion = rows[unsafe_offset=NODE_MOTION] + rows[unsafe_offset=NODE_CHANGE]
            return Self(body, Int(node), rows, False, motion, Row(0.0), ease(world, body) * HELD_SHARE)
        var m = load_motion(world, body)
        return Self(body, -1, bank.node(0), m.inv_m > Float32(0.0), _row(m.v, m.w), Row(0.0), Row(0.0))

    @always_inline
    def yield_to(self, e: Vec3f) -> Row:
        """The part of `give` that a force along `e` has at any point. A body in no tree leaves all of it to `give`."""
        if self.node < 0:
            return Row(0.0)
        var out = Row(0.0) + self.rows[unsafe_offset=0] * Float64(e.x)
        out = out + self.rows[unsafe_offset=1] * Float64(e.y)
        return out + self.rows[unsafe_offset=2] * Float64(e.z)

    @always_inline
    def give(self, world: PhysicsWorld, yields: Row, push: Row) -> Row:
        """The same sum as `_give`, from what `yield_to` returned for the force on."""
        if self.node >= 0:
            var out = yields + self.rows[unsafe_offset=3] * push[4]
            out = out + self.rows[unsafe_offset=4] * push[5]
            return out + self.rows[unsafe_offset=5] * push[6]
        return _give_alone(world, self.body, push) if self.free else Row(0.0)

    @always_inline
    def slack(self, push: Row) -> Float64:
        return _dot(push * push, self.ease)

    @always_inline
    def move(mut self, push: Row, change: Row):
        self.push = self.push + push
        self.motion = self.motion + change

    def store(self, world: PhysicsWorld, bank: PhysicsJointBank):
        if self.node >= 0:
            var rows = self.rows
            rows[unsafe_offset=NODE_CHANGE] = self.motion - rows[unsafe_offset=NODE_MOTION]
            rows[unsafe_offset=NODE_SENT] = rows[unsafe_offset=NODE_SENT] + self.push
            rows[unsafe_offset=NODE_STRUCK] = rows[unsafe_offset=NODE_STRUCK] + self.push
            var tree = world.u32_col(scratch_column(world, TREE_COLUMN))[unsafe_offset=self.body]
            bank.trees()[unsafe_offset=Int(tree)].stirred = True
        elif self.free:
            var m = self.motion
            store_motion(world, self.body, Motion(
                Vec3f(Float32(m[0]), Float32(m[1]), Float32(m[2])), Vec3f(Float32(m[4]), Float32(m[5]), Float32(m[6])),
                load_motion(world, self.body).inv_m,
            ))


@fieldwise_init
struct _Way(TrivialRegisterPassable):
    """A direction of a contact, and what a force along it does to its bodies wherever it acts."""
    var e: Vec3f
    var yields_a: Row
    var yields_b: Row

    @staticmethod
    @always_inline
    def of(a: _Side, b: _Side, e: Vec3f) -> Self:
        return Self(e, a.yield_to(-e), b.yield_to(e))


@fieldwise_init
struct _Push(TrivialRegisterPassable):
    """A unit impulse on B at a point of a contact, its opposite on A, and what they do."""
    var on_a: Row
    var on_b: Row
    var gives_a: Row
    var gives_b: Row

    @staticmethod
    @always_inline
    def along(world: PhysicsWorld, a: _Side, b: _Side, way: _Way, ra: Vec3f, rb: Vec3f) -> Self:
        var on_a = _row(-way.e, way.e.cross(ra))
        var on_b = _row(way.e, rb.cross(way.e))
        return Self(on_a, on_b, a.give(world, way.yields_a, on_a), b.give(world, way.yields_b, on_b))

    @always_inline
    def speed(self, a: _Side, b: _Side) -> Float64:
        return _dot(self.on_a, a.motion) + _dot(self.on_b, b.motion)

    @always_inline
    def compliance(self, a: _Side, b: _Side) -> Float64:
        return _dot(self.on_a, self.gives_a) + _dot(self.on_b, self.gives_b) + a.slack(self.on_a) + b.slack(self.on_b)

    @always_inline
    def apply(self, mut a: _Side, mut b: _Side, j: Float64):
        a.move(self.on_a * j, self.gives_a * j)
        b.move(self.on_b * j, self.gives_b * j)


@always_inline
def _vec(t: RowPtr, row: Int) -> Vec3f:
    """Of the lane that `t` points at."""
    return Vec3f(
        t[unsafe_offset=row * TILE_WIDTH], t[unsafe_offset=(row + 1) * TILE_WIDTH], t[unsafe_offset=(row + 2) * TILE_WIDTH]
    )


@always_inline
def _arms_at(world: PhysicsWorld, lane: Int, k: Int) -> Tuple[Vec3f, Vec3f]:
    """From the centers of both bodies to point `k` of a contact."""
    var at = _arms(world, lane // TILE_WIDTH).unsafe_offset(lane % TILE_WIDTH)
    if is_point_tile(world, lane // TILE_WIDTH):  # In the axes of the world, see point_contact.mojo
        return _vec(at, ARM_A), _vec(at, ARM_B)
    var t = _tile(world, lane // TILE_WIDTH).unsafe_offset(lane % TILE_WIDTH)
    var ra = _vec(at, k * ARM_ROWS + ARM_A)
    var rb = ra - _vec(at, ARM_CENTERS)
    var tt = _vec(t, ROW_T); var uu = _vec(t, ROW_U); var n = _vec(t, ROW_N)
    return tt * ra.x + uu * ra.y + n * ra.z, tt * rb.x + uu * rb.y + n * rb.z


def _solve_contact[use_bias: Bool](world: PhysicsWorld, bank: PhysicsJointBank, lane: Int, h: Float32):
    """The same as `_solve_tile` for one contact, with the response of the trees."""
    var t = _tile(world, lane // TILE_WIDTH).unsafe_offset(lane % TILE_WIDTH)
    var at = _arms(world, lane // TILE_WIDTH).unsafe_offset(lane % TILE_WIDTH)
    var ints = t.unsafe_bitcast[UInt32]()
    var points = Int(ints[unsafe_offset=ROW_COUNT * TILE_WIDTH])
    var a = _Side.load(world, bank, Int(ints[unsafe_offset=ROW_A * TILE_WIDTH]))
    var b = _Side.load(world, bank, Int(ints[unsafe_offset=ROW_B * TILE_WIDTH]))
    var along_t = _Way.of(a, b, _vec(t, ROW_T))
    var along_u = _Way.of(a, b, _vec(t, ROW_U))
    var along_n = _Way.of(a, b, _vec(t, ROW_N))
    var mu = t[unsafe_offset=ROW_FRICTION * TILE_WIDTH]
    var arm_a = Array[Vec3f, MAX_PATCH_POINTS](fill=Vec3f(0.0, 0.0, 0.0))
    var arm_b = Array[Vec3f, MAX_PATCH_POINTS](fill=Vec3f(0.0, 0.0, 0.0))
    for k in range(points):
        var row = (ROW_POINTS + k * POINT_ROWS) * TILE_WIDTH
        arm_a[k], arm_b[k] = _arms_at(world, lane, k)
        var pt = _Push.along(world, a, b, along_t, arm_a[k], arm_b[k])
        var pu = _Push.along(world, a, b, along_u, arm_a[k], arm_b[k])
        var ktt = pt.compliance(a, b)
        var kuu = pu.compliance(a, b)
        var ktu = _dot(pt.on_a, pu.gives_a) + _dot(pt.on_b, pu.gives_b)
        var inv_det = 1.0 / (ktt * kuu - ktu * ktu)
        var mean = (ktt + kuu) * 0.5
        var half = (ktt - kuu) * 0.5
        var jt = t[unsafe_offset=row + PT_JT * TILE_WIDTH]
        var ju = t[unsafe_offset=row + PT_JU * TILE_WIDTH]
        var j = _cone(
            jt, ju, Float32(pt.speed(a, b)), Float32(pu.speed(a, b)),
            Float32(kuu * inv_det), Float32(-ktu * inv_det), Float32(ktt * inv_det),
            Float32(1.0 / (mean + sqrt(half * half + ktu * ktu))), mu * t[unsafe_offset=row + PT_JN * TILE_WIDTH],
        )
        t[unsafe_offset=row + PT_JT * TILE_WIDTH] = j[0]
        t[unsafe_offset=row + PT_JU * TILE_WIDTH] = j[1]
        pt.apply(a, b, Float64(j[0] - jt))
        pu.apply(a, b, Float64(j[1] - ju))

    var between, on_ground = Softness.of_contacts(h)
    var soft = between if load_motion(world, b.body).inv_m > Float32(0.0) else on_ground
    var bouncy = t[unsafe_offset=ROW_RESTITUTION * TILE_WIDTH] > Float32(0.0)
    var none = Row(0.0)
    var push = Array[_Push, MAX_PATCH_POINTS](fill=_Push(none, none, none, none))
    var stiff = Array[Float64, MAX_PATCH_POINTS](fill=0.0)  # Share of the soft mass, and what is kept of the impulse
    var keep = Array[Float64, MAX_PATCH_POINTS](fill=0.0)
    var bias = Array[Float64, MAX_PATCH_POINTS](fill=0.0)
    var used = Array[Bool, MAX_PATCH_POINTS](fill=False)
    # One impulse shared by all points comes first, as in `_EvenPush`
    var all = _Push(none, none, none, none)
    var count = 0.0
    var error = 0.0
    var give = 0.0
    var least = Float64(3.0e38)
    for k in range(points):
        var jn = Float64(t[unsafe_offset=(ROW_POINTS + k * POINT_ROWS + PT_JN) * TILE_WIDTH])
        var sep = at[unsafe_offset=(k * ARM_ROWS + ARM_SEP) * TILE_WIDTH]
        push[k] = _Push.along(world, a, b, along_n, arm_a[k], arm_b[k])
        stiff[k] = 1.0
        used[k] = True
        bias[k] = Float64(sep / h) if sep > Float32(0.0) else 0.0
        var yields = 0.0
        comptime if use_bias:
            if sep <= Float32(0.0):
                bias[k] = Float64(max(soft.bias_rate * sep, -MAX_PUSH_SPEED))
                stiff[k] = Float64(soft.mass_scale)
                keep[k] = Float64(soft.impulse_scale)
                yields = keep[k] / stiff[k] * push[k].compliance(a, b)
        else:
            # A point on its way to an impact keeps its speed for the start of the next substep.
            used[k] = not (bouncy and push[k].speed(a, b) < Float64(-RESTITUTION_THRESHOLD))
        if used[k]:
            all = _Push(
                all.on_a + push[k].on_a, all.on_b + push[k].on_b, all.gives_a + push[k].gives_a, all.gives_b + push[k].gives_b
            )
            count += 1.0
            error += bias[k] + yields * jn
            give += yields
            least = min(least, jn)
    var shared = 0.0
    if count > 1.0:
        shared = max(-(all.speed(a, b) + error) / (all.compliance(a, b) + give), -least)
        all.apply(a, b, shared)
    for k in range(points):
        var row = (ROW_POINTS + k * POINT_ROWS) * TILE_WIDTH
        var new = t[unsafe_offset=row + PT_JN * TILE_WIDTH]
        if used[k]:
            var jn = Float64(new) + shared
            var off = push[k].speed(a, b) + bias[k]
            new = Float32(max(jn - stiff[k] * off / push[k].compliance(a, b) - keep[k] * jn, 0.0))
            push[k].apply(a, b, Float64(new) - jn)
        t[unsafe_offset=row + PT_JN * TILE_WIDTH] = new
        comptime if not use_bias:
            t[unsafe_offset=row + PT_SUM * TILE_WIDTH] += new
    a.store(world, bank)
    b.store(world, bank)


def _solve_contacts_of[use_bias: Bool](world: PhysicsWorld, bank: PhysicsJointBank, node: Int, h: Float32):
    for lane in range(Int(bank.node_lanes()[unsafe_offset=node]), Int(bank.node_lanes()[unsafe_offset=node + 1])):
        _solve_contact[use_bias](world, bank, lane, h)


def _tour[use_bias: Bool](world: PhysicsWorld, bank: PhysicsJointBank, tree: TreeSpan, h: Float32):
    """One Gauss-Seidel sweep over the contacts of a tree that was just solved."""
    for n in range(Int(tree.node), Int(tree.node_end)):
        bank.node(n)[unsafe_offset=NODE_SENT] = Row(0.0)
    var here = Int(tree.node)
    _solve_contacts_of[use_bias](world, bank, here, h)
    for l in range(Int(tree.link_end) - 1, Int(tree.link) - 1, -1):
        var link = bank.links()[unsafe_offset=l]
        if link.node_below < 0:
            continue
        while here != Int(link.node_above):
            var up = Int(bank.node_links()[unsafe_offset=here])
            var push = send_above(bank, up, bank.node(here)[unsafe_offset=NODE_SENT])
            here = Int(bank.links()[unsafe_offset=up].node_above)
            var node = bank.node(here)
            node[unsafe_offset=NODE_SENT] = node[unsafe_offset=NODE_SENT] + push
            node[unsafe_offset=NODE_CHANGE] = node[unsafe_offset=NODE_CHANGE] + _give(node, push)
        var change = follow_above(bank, l, bank.node(here)[unsafe_offset=NODE_CHANGE])
        here = Int(link.node_below)
        bank.node(here)[unsafe_offset=NODE_CHANGE] = change
        _solve_contacts_of[use_bias](world, bank, here, h)


def _settle[use_bias: Bool](world: PhysicsWorld, bank: PhysicsJointBank, mut tree: TreeSpan, h: Float32, may: Int):
    """Solves the joints again with the impulses of the contacts, and moves the bodies."""
    comptime if use_bias:
        settle_drives[AIM](world, bank, tree, h, True, may)
    else:
        solve_tree[STOP](world, bank, tree, h, again=True)
        move_tree(world, bank, tree)
    tree.stirred = False


def _tour_trees[use_bias: Bool](world: PhysicsWorld, bank: PhysicsJointBank, h: Float32, may: Int):
    var lanes = bank.node_lanes()
    for t in range(bank.loose_trees):
        ref tree = bank.trees()[unsafe_offset=t]
        if lanes[unsafe_offset=Int(tree.node)] == lanes[unsafe_offset=Int(tree.node_end)]:
            continue
        if may == KEEP and not tree.redo:
            continue
        if tree.stirred:  # By a contact with another tree
            _settle[use_bias](world, bank, tree, h, may)
        _tour[use_bias](world, bank, tree, h)


def _keep_impulses(world: PhysicsWorld, starts: GroupStarts):
    """For `_take_back`, in the rows of the impacts, which are over."""
    for tile in range(starts[TREE_GROUP], starts[GROUPS]):
        var t = _tile(world, tile)
        for k in range(MAX_PATCH_POINTS):
            var row = ROW_POINTS + k * POINT_ROWS
            _put(t, row + PT_IMPACT_N, _get(t, row + PT_JN))
            _put(t, row + PT_IMPACT_T, _get(t, row + PT_JT))
            _put(t, row + PT_IMPACT_U, _get(t, row + PT_JU))


def _take_back(world: PhysicsWorld, bank: PhysicsJointBank, lane: Int):
    """Undoes what the sweep did in a contact of a tree that let go. The impulses met a body that a limit or a motor held,
    and give the loose one far too much. Going on from there would also pile up what jammed bodies pass around."""
    var t = _tile(world, lane // TILE_WIDTH).unsafe_offset(lane % TILE_WIDTH)
    var ints = t.unsafe_bitcast[UInt32]()
    var a = _Side.load(world, bank, Int(ints[unsafe_offset=ROW_A * TILE_WIDTH]))
    var b = _Side.load(world, bank, Int(ints[unsafe_offset=ROW_B * TILE_WIDTH]))
    if not (_starts_again(world, bank, a) or _starts_again(world, bank, b)):
        return
    for k in range(Int(ints[unsafe_offset=ROW_COUNT * TILE_WIDTH])):
        var ra, rb = _arms_at(world, lane, k)
        comptime for way in range(3):
            var e = _vec(t, ROW_N if way == 0 else (ROW_T if way == 1 else ROW_U))
            var row = ROW_POINTS + k * POINT_ROWS
            var now = (row + (PT_JN if way == 0 else (PT_JT if way == 1 else PT_JU))) * TILE_WIDTH
            var kept = (row + (PT_IMPACT_N if way == 0 else (PT_IMPACT_T if way == 1 else PT_IMPACT_U))) * TILE_WIDTH
            var old = t[unsafe_offset=kept]
            _Push.along(world, a, b, _Way.of(a, b, e), ra, rb).apply(a, b, Float64(old) - Float64(t[unsafe_offset=now]))
            t[unsafe_offset=now] = old
    a.store(world, bank)
    b.store(world, bank)


@always_inline
def _starts_again(world: PhysicsWorld, bank: PhysicsJointBank, side: _Side) -> Bool:
    return side.node >= 0 and bank.trees()[
        unsafe_offset=Int(world.u32_col(scratch_column(world, TREE_COLUMN))[unsafe_offset=side.body])
    ].redo


def solve_tree_contacts[use_bias: Bool](world: PhysicsWorld, bank: PhysicsJointBank, starts: GroupStarts, h: Float32):
    """One sweep over the contacts of all trees, after `joints_solve` with the same `use_bias`. If a limit or a motor lets
    go under it, another one takes its place, with that joint loose."""
    if starts[TREE_GROUP] == starts[GROUPS]:
        return
    comptime if use_bias:
        var driven = False
        for t in range(bank.loose_trees):
            ref tree = bank.trees()[unsafe_offset=t]
            tree.redo = False
            driven = driven or tree.driven
        if driven:
            _keep_impulses(world, starts)
    else:
        for t in range(starts[TREE_GROUP], starts[GROUPS]):
            _pose_tile(world, t)
    _tour_trees[use_bias](world, bank, h, CHANGE)
    var again = False
    for t in range(bank.loose_trees):
        ref tree = bank.trees()[unsafe_offset=t]
        if tree.stirred:
            _settle[use_bias](world, bank, tree, h, CHANGE)
        again = again or (use_bias and tree.redo)
    if not again:
        return
    var nodes = Int(bank.trees()[unsafe_offset=bank.loose_trees - 1].node_end)
    for lane in range(Int(bank.node_lanes()[unsafe_offset=0]), Int(bank.node_lanes()[unsafe_offset=nodes])):
        _take_back(world, bank, lane)
    for t in range(bank.loose_trees):
        ref tree = bank.trees()[unsafe_offset=t]
        tree.redo = tree.redo or tree.stirred
        if tree.stirred:
            _settle[use_bias](world, bank, tree, h, KEEP)
    _tour_trees[use_bias](world, bank, h, KEEP)
    for t in range(bank.loose_trees):
        ref tree = bank.trees()[unsafe_offset=t]
        if tree.stirred:
            _settle[use_bias](world, bank, tree, h, HOLD)
