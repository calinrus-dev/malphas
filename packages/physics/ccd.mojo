"""Continuous collision: bodies that crossed something thinner than their step are put back.

Contacts see gaps up to half the inner radius of a body. One that moved further is swept from its
start position with its final orientation, and stops where it first touches a fixed body or a
plane; BODY_FLAG_CCD adds the dynamic ones. It keeps its velocity, so the next step finds the
contact and solves the impact. Rotation is not swept: a body that turned into its obstacle before
it moved is swept as the ball inside it, which no rotation changes.
"""

from std.bit import count_trailing_zeros, pop_count
from std.memory import pack_bits
from math.vec import TILE_WIDTH, TileF32, Vec3f, Vec3Tile
from math.xform import Quat, TileBool, TileU32
from .bounds import MARGIN_SHARE, body_extents, load_col, load_col3, load_start, scratch_column, store_bounds
from .broadphase import _max_col, _min_col, _scan_from, _scratch_f32, _scratch_u32, find_fast_pairs
from .distance import NEVER, ConvexCore, TouchTime, Vec3d, _dot, _wide, core_touch_time
from .dynamics import load_displacement
from .joint_bank import PhysicsJointBank, drop_joined_pairs, joint_bodies
from .storage import COL_START
from .types import (
    BODY_FLAG_ALIVE, BODY_FLAG_CCD, BODY_FLAG_DYNAMIC, BODY_FLAG_JOINED, BODY_FLAG_SLEEPING, BODY_FLAG_TRIGGER,
    SHAPE_BOX, SHAPE_CAPSULE, SHAPE_HULL, SHAPE_MESH, SHAPE_SPHERE,
)
from .hull_bodies import body_core
from .mesh_bodies import mesh_touch_time
from .world import PhysicsWorld, _store_vec3, body_quat, layers_meet, load_vec3

# Overlap a sweep looks for before it calls a touch: a body that slides over flush tiles does not
# hit their edges.
comptime SWEEP_SLOP: Float32 = 0.005
comptime HULL_SLOP: Float32 = 0.01  # Share of the inner ball. A hull shrinks to its center, and a long one most at its ends
comptime SWEEP_SLOP_SHARE: Float32 = 0.1  # Of the inner radius

# Marks of the bodies being swept
comptime SWEPT_FREE: UInt32 = 1
comptime SWEPT_CONSTRAINED: UInt32 = 2

# Scratch columns with the earliest touch of each swept body, once the pairs are found
comptime COL_TIME: Int = 0
comptime COL_STOP: Int = 1  # x, y, z of the position it stops at
comptime COL_ROW: Int = 4   # The dynamic bodies in the order of a _Row
comptime COL_ROW_BOX: Int = 5  # Their bounds in that order: low and high along x, y and z

comptime ROW_CELLS: Int = 1024
comptime ROW_FROM: Int = 64  # Swept CCD bodies from which sorting the dynamic ones pays off


def keep_start_positions(world: PhysicsWorld):
    for i in range(0, world.high_water, TILE_WIDTH):
        var p = load_col3(world, world.off_px, world.off_py, world.off_pz, i)
        world.f32_col(scratch_column(world, COL_START)).unsafe_store[width=TILE_WIDTH](i, p.x)
        world.f32_col(scratch_column(world, COL_START + 1)).unsafe_store[width=TILE_WIDTH](i, p.y)
        world.f32_col(scratch_column(world, COL_START + 2)).unsafe_store[width=TILE_WIDTH](i, p.z)


@always_inline
def _start(world: PhysicsWorld, i: Int) -> Vec3f:
    return load_vec3(
        world, scratch_column(world, COL_START), scratch_column(world, COL_START + 1), scratch_column(world, COL_START + 2), i
    )


@always_inline
def _position(world: PhysicsWorld, i: Int) -> Vec3f:
    return load_vec3(world, world.off_px, world.off_py, world.off_pz, i)


def _mark_fast_bodies(world: PhysicsWorld) -> Bool:
    """Marks the bodies to sweep and stretches their bounds over the way they went."""
    var mark = world.u32_col(world.arrays.mark)
    var any = False
    for i in range(0, world.high_water, TILE_WIDTH):
        var f = world.u32_col(world.off_flags).unsafe_load[width=TILE_WIDTH](i)
        var kinds = BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC | BODY_FLAG_SLEEPING | BODY_FLAG_TRIGGER
        var p1 = load_col3(world, world.off_px, world.off_py, world.off_pz, i)
        var p0 = load_start(world, i)
        var way = p1 - p0
        var share = world.f32_col(world.off_inner).unsafe_load[width=TILE_WIDTH](i) * TileF32(MARGIN_SHARE)
        var fast = (f & kinds).eq(BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC) & way.dot(way).gt(share * share)
        var held = mark.unsafe_load[width=TILE_WIDTH](i).ne(0)
        mark.unsafe_store[width=TILE_WIDTH](
            i, fast.select(held.select(TileU32(SWEPT_CONSTRAINED), TileU32(SWEPT_FREE)), TileU32(0))
        )
        if not fast.reduce_or():
            continue
        any = True
        var ext = body_extents(world, i)
        var lo = Vec3Tile(min(p0.x, p1.x), min(p0.y, p1.y), min(p0.z, p1.z)) - ext
        var hi = Vec3Tile(max(p0.x, p1.x), max(p0.y, p1.y), max(p0.z, p1.z)) + ext
        store_bounds(world, i, fast, lo, hi)
    return any


@always_inline
def _slop(world: PhysicsWorld, i: Int) -> Float32:
    return min(SWEEP_SLOP, SWEEP_SLOP_SHARE * world.f32_col(world.off_inner)[unsafe_offset=i])


@always_inline
def _ball(world: PhysicsWorld, i: Int) -> Float32:
    """Radius of a ball around body `i` that holds it."""
    var half = load_vec3(world, world.off_hx, world.off_hy, world.off_hz, i)
    var kind = world.u32_col(world.off_shape)[unsafe_offset=i]
    return half.x if kind == SHAPE_SPHERE else (half.x + half.y if kind == SHAPE_CAPSULE else half.length())


@always_inline
def _passes(apart: Vec3d, way: Vec3d, reach: Float64) -> Bool:
    """Whether a point that moves along `way` stays further than `reach` from the one at `apart`."""
    var share = min(max(_dot(apart, way) / max(_dot(way, way), 1e-300), 0.0), 1.0)
    var nearest = apart - way * share
    var room = reach * 1.0001 + (abs(apart).reduce_max() + abs(way).reduce_max()) * 1e-8
    return _dot(nearest, nearest) > room * room


def sweep_body(world: PhysicsWorld, a: Int, b: Int, t_max: Float64) -> TouchTime:
    """First time in the step at which body `a` overlaps body `b` by the slop, both moving straight.

    A body whose inner ball already overlaps that much at the start belongs to the contact solver.
    """
    var slop = _slop(world, a)
    # A sharp body needs a round margin to measure an overlap with another one. It stays inside the body.
    var round_edge = Float32(0.0)
    if world.u32_col(world.off_shape)[unsafe_offset=a] == SHAPE_HULL:
        slop = min(slop, HULL_SLOP * world.f32_col(world.off_inner)[unsafe_offset=a])
        round_edge = slop * Float32(2.0)
    elif world.u32_col(world.off_shape)[unsafe_offset=a] == SHAPE_BOX:
        round_edge = slop * Float32(2.0)
    var from_a = _start(world, a)
    var from_b = _start(world, b)
    var along = (_position(world, a) - from_a) - (_position(world, b) - from_b)
    if world.u32_col(world.off_shape)[unsafe_offset=b] == SHAPE_MESH:
        var core = body_core(world, a, round_edge)
        return mesh_touch_time(
            world, b, from_b, core, from_a, along, core.radius + Float64(round_edge - slop), t_max,
            Float64(world.f32_col(world.off_inner)[unsafe_offset=a] - slop),
        )
    var way = _wide(along)
    var apart = _wide(from_b) - _wide(from_a)
    if _passes(apart, way, Float64(_ball(world, a) + _ball(world, b) + round_edge)):
        return TouchTime(NEVER, Vec3d(0.0), Vec3d(0.0))
    var core = body_core(world, a, round_edge)
    var other = body_core(world, b)
    var room = other.radius - Float64(slop)
    var touch = core_touch_time(core, other, apart, way, core.radius + Float64(round_edge) + room, t_max)
    if touch.t <= 0.0:
        var ball = ConvexCore.of(SHAPE_SPHERE, Vec3f(world.f32_col(world.off_inner)[unsafe_offset=a], 0.0, 0.0), Quat.identity())
        touch = core_touch_time(ball, other, apart, way, ball.radius + room, t_max)
    if touch.t <= 0.0:
        touch.t = NEVER
    return touch


def _stop_at(world: PhysicsWorld, a: Int, b: Int, t: Float32, back: Vec3f):
    """Records that body `a` touches body `b` at time `t`. It then goes along with what `b` moves."""
    var from_a = _start(world, a)
    var ride = (_position(world, b) - _start(world, b)) * (Float32(1.0) - t)
    var at = from_a + (_position(world, a) - from_a) * t + ride + back
    world.f32_col(scratch_column(world, COL_TIME))[unsafe_offset=a] = t
    _store_vec3(
        world, a, scratch_column(world, COL_STOP), scratch_column(world, COL_STOP + 1), scratch_column(world, COL_STOP + 2), at
    )


def _sweep_pair(world: PhysicsWorld, a: Int, b: Int):
    var best = Float64(world.f32_col(scratch_column(world, COL_TIME))[unsafe_offset=a])
    var touch = sweep_body(world, a, b, best)
    if touch.t < best:
        var n = Vec3f(Float32(touch.normal[0]), Float32(touch.normal[1]), Float32(touch.normal[2]))
        _stop_at(world, a, b, Float32(touch.t), n * -_slop(world, a))


def _joined(world: PhysicsWorld, bank: PhysicsJointBank, a: Int, b: Int) -> Bool:
    var flags = world.u32_col(world.off_flags)
    if (flags[unsafe_offset=a] & flags[unsafe_offset=b] & BODY_FLAG_JOINED) == 0:
        return False
    for k in range(bank.joint_count):
        var i, j, moves = joint_bodies(world, bank, k)
        if moves and ((i == a and j == b) or (i == b and j == a)):
            return True
    return False


@always_inline
def _solid_dynamic(world: PhysicsWorld, i: Int) -> TileBool:
    var f = world.u32_col(world.off_flags).unsafe_load[width=TILE_WIDTH](i)
    return (f & (BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC | BODY_FLAG_TRIGGER)).eq(BODY_FLAG_ALIVE | BODY_FLAG_DYNAMIC)


def _sweep_dynamic(world: PhysicsWorld, bank: PhysicsJointBank, a: Int):
    """Sweeps body `a` against the dynamic ones near its way."""
    var lo = load_vec3(world, world.off_min_x, world.off_min_y, world.off_min_z, a)
    var hi = load_vec3(world, world.off_max_x, world.off_max_y, world.off_max_z, a)
    for i in range(0, world.high_water, TILE_WIDTH):
        # Few tiles have a body near in x and z, so the rest waits for those
        var near = (
            load_col(world, world.off_min_x, i).le(TileF32(hi.x)) & load_col(world, world.off_max_x, i).ge(TileF32(lo.x))
            & load_col(world, world.off_min_z, i).le(TileF32(hi.z)) & load_col(world, world.off_max_z, i).ge(TileF32(lo.z))
        )
        if not near.reduce_or():
            continue
        near = near & _solid_dynamic(world, i)
        near = near & load_col(world, world.off_min_y, i).le(TileF32(hi.y)) & load_col(world, world.off_max_y, i).ge(TileF32(lo.y))
        if near.reduce_or():
            for k in range(TILE_WIDTH):
                if near[k]:
                    _sweep_other(world, bank, a, i + k)


@always_inline
def _sweep_other(world: PhysicsWorld, bank: PhysicsJointBank, a: Int, b: Int):
    if a != b and layers_meet(world, a, b) and not _joined(world, bank, a, b):
        _sweep_pair(world, a, b)


struct _Row:
    """The dynamic bodies in cells by their low bound, along the axis on which those spread most."""

    var axis: Int
    var low: Float32
    var scale: Float32
    var widest: Float32
    var starts: Array[UInt32, ROW_CELLS + 1]

    def __init__(out self, world: PhysicsWorld):
        self.axis = 0
        self.low = 0.0
        self.widest = 0.0
        self.starts = Array[UInt32, ROW_CELLS + 1](fill=UInt32(0))
        var spread = Float32(-1.0)
        for axis in range(3):
            var least = TileF32(3e38)
            var most = TileF32(-3e38)
            for i in range(0, world.high_water, TILE_WIDTH):
                var lanes = _solid_dynamic(world, i)
                var v = _min_col(world, axis).unsafe_load[width=TILE_WIDTH](i)
                least = min(least, lanes.select(v, least))
                most = max(most, lanes.select(v, most))
            if most.reduce_max() - least.reduce_min() > spread:
                spread = most.reduce_max() - least.reduce_min()
                self.axis = axis
                self.low = least.reduce_min()
        self.scale = Float32(ROW_CELLS) / max(spread, Float32(1e-6))
        var lower = _min_col(world, self.axis)
        var upper = _max_col(world, self.axis)
        for i in range(0, world.high_water, TILE_WIDTH):
            var left = pack_bits(_solid_dynamic(world, i))
            while left != 0:
                var j = i + Int(count_trailing_zeros(left))
                left &= left - 1
                self.starts[self.cell(lower[unsafe_offset=j])] += 1
                self.widest = max(self.widest, upper[unsafe_offset=j] - lower[unsafe_offset=j])
        for c in range(ROW_CELLS):
            self.starts[c + 1] += self.starts[c]
        # Each cell is filled from its end, which leaves its start
        for i in range(0, world.high_water, TILE_WIDTH):
            var left = pack_bits(_solid_dynamic(world, i))
            while left != 0:
                var j = i + Int(count_trailing_zeros(left))
                left &= left - 1
                var c = self.cell(lower[unsafe_offset=j])
                self.starts[c] -= 1
                var at = Int(self.starts[c])
                _scratch_u32(world, COL_ROW)[unsafe_offset=at] = UInt32(j)
                for k in range(3):
                    _scratch_f32(world, COL_ROW_BOX + 2 * k)[unsafe_offset=at] = _min_col(world, k)[unsafe_offset=j]
                    _scratch_f32(world, COL_ROW_BOX + 2 * k + 1)[unsafe_offset=at] = _max_col(world, k)[unsafe_offset=j]

    @always_inline
    def cell(self, x: Float32) -> Int:
        return Int(min(max((x - self.low) * self.scale, Float32(0.0)), Float32(ROW_CELLS - 1)))

    def sweep(self, world: PhysicsWorld, bank: PhysicsJointBank, a: Int):
        """`_sweep_dynamic` over the cells near the way of body `a`."""
        var lower = _min_col(world, self.axis)[unsafe_offset=a]
        var upper = _max_col(world, self.axis)[unsafe_offset=a]
        var end = Int(self.starts[self.cell(upper) + 1])
        var found = world.u32_col(world.arrays.pairs_tmp)
        var n = 0
        for at in range(Int(self.starts[self.cell(_scan_from(lower, self.widest))]), end, TILE_WIDTH):
            var near = TileBool(fill=True)
            comptime for k in range(3):
                near = (
                    near
                    & _scratch_f32(world, COL_ROW_BOX + 2 * k).unsafe_load[width=TILE_WIDTH](at).le(TileF32(_max_col(world, k)[unsafe_offset=a]))
                    & _scratch_f32(world, COL_ROW_BOX + 2 * k + 1).unsafe_load[width=TILE_WIDTH](at).ge(TileF32(_min_col(world, k)[unsafe_offset=a]))
                )
            var left = UInt32(pack_bits(near))
            if end - at < TILE_WIDTH:
                left &= (UInt32(1) << UInt32(end - at)) - 1
            while left != 0:
                # In body order, which decides between touches at the same time
                var body = _scratch_u32(world, COL_ROW)[unsafe_offset=at + Int(count_trailing_zeros(left))]
                left &= left - 1
                var j = n
                while j > 0 and found[unsafe_offset=j - 1] > body:
                    found[unsafe_offset=j] = found[unsafe_offset=j - 1]
                    j -= 1
                found[unsafe_offset=j] = body
                n += 1
        for j in range(n):
            _sweep_other(world, bank, a, Int(found[unsafe_offset=j]))


def _sweep_plane(world: PhysicsWorld, a: Int, b: Int):
    """A body whose center started above a plane does not end the step under it. One that touched it already
    belongs to the contact solver while its center stays above: going back would repeat the same step."""
    var n = load_vec3(world, world.off_hx, world.off_hy, world.off_hz, b)
    var core = body_core(world, a)
    var reach = Float32(core.reach(-_wide(n)) + core.radius)
    var before = (_start(world, a) - _start(world, b)).dot(n)
    var after = (_position(world, a) - _position(world, b)).dot(n)
    var slop = _slop(world, a)
    if after - reach >= -slop or (before - reach <= slop and after >= Float32(0.0)):
        return
    var t = min(max((before - reach) / (before - after), Float32(0.0)), Float32(1.0))
    if t < world.f32_col(scratch_column(world, COL_TIME))[unsafe_offset=a]:
        _stop_at(world, a, b, t, Vec3f(0.0, 0.0, 0.0))


def _hold_together(world: PhysicsWorld, bank: PhysicsJointBank):
    """Gives joined bodies the earliest touch of any of them."""
    var time = world.f32_col(scratch_column(world, COL_TIME))
    var changed = True
    while changed:
        changed = False
        for k in range(bank.joint_count):
            var a, b, moves = joint_bodies(world, bank, k)
            if not moves or time[unsafe_offset=a] == time[unsafe_offset=b]:
                continue
            var both = world.u32_col(world.off_flags)[unsafe_offset=a] & world.u32_col(world.off_flags)[unsafe_offset=b]
            if (both & BODY_FLAG_DYNAMIC) != 0:
                time[unsafe_offset=a] = min(time[unsafe_offset=a], time[unsafe_offset=b])
                time[unsafe_offset=b] = time[unsafe_offset=a]
                changed = True


def _go_back(world: PhysicsWorld, i: Int, t: Float32):
    """Puts a body where it was at share `t` of the step."""
    var from_ = _start(world, i)
    _store_vec3(world, i, world.off_px, world.off_py, world.off_pz, from_ + (_position(world, i) - from_) * t)
    var turn = load_displacement(world, i)[1]
    var back = turn.conjugate()
    var part = Quat(turn.x * t, turn.y * t, turn.z * t, (Float32(1.0) - t) + abs(turn.w) * t)
    if turn.w < Float32(0.0):
        part = Quat(-part.x, -part.y, -part.z, part.w)
    var q = part.normalized().mul(back.mul(body_quat(world, i))).normalized()
    world.f32_col(world.off_qx)[unsafe_offset=i] = q.x
    world.f32_col(world.off_qy)[unsafe_offset=i] = q.y
    world.f32_col(world.off_qz)[unsafe_offset=i] = q.z
    world.f32_col(world.off_qw)[unsafe_offset=i] = q.w


def stop_fast_bodies(mut world: PhysicsWorld, bank: PhysicsJointBank, dt: Float32):
    """Moves every body that crossed something in this step back to the first touch, with all that are
    joined to it."""
    if not _mark_fast_bodies(world):
        return
    var dropped = UInt32(0)
    var pairs = drop_joined_pairs(world, bank, find_fast_pairs(world, dropped))
    world.stats.dropped_pairs += dropped
    var mark = world.u32_col(world.arrays.mark)
    var flags = world.u32_col(world.off_flags)
    var time = world.f32_col(scratch_column(world, COL_TIME))
    for i in range(world.high_water):
        time[unsafe_offset=i] = 1.0
    var keys = world.u64_col(world.arrays.pairs)
    for i in range(pairs):
        _sweep_pair(world, Int(keys[unsafe_offset=i] & 0xFFFFFFFF), Int(keys[unsafe_offset=i] >> 32))
    var many = 0
    for i in range(0, world.high_water, TILE_WIDTH):
        var ccd = (flags.unsafe_load[width=TILE_WIDTH](i) & BODY_FLAG_CCD).ne(0)
        many += Int(pop_count(pack_bits(ccd & mark.unsafe_load[width=TILE_WIDTH](i).ne(0))))
    var row = Optional[_Row](None)
    if many >= ROW_FROM:
        row = _Row(world)
    for i in range(world.high_water):
        if mark[unsafe_offset=i] == 0:
            continue
        for p in range(world.plane_count):
            var b = Int(world.u32_col(world.off_planes)[unsafe_offset=p])
            if (flags[unsafe_offset=b] & BODY_FLAG_TRIGGER) == 0 and layers_meet(world, i, b):
                _sweep_plane(world, i, b)
        if (flags[unsafe_offset=i] & BODY_FLAG_CCD) != 0:
            if row:
                row.value().sweep(world, bank, i)
            else:
                _sweep_dynamic(world, bank, i)
    for i in range(world.high_water):
        world.stats.ccd_hits += UInt32(1) if time[unsafe_offset=i] < Float32(1.0) else UInt32(0)
    if world.stats.ccd_hits == 0:
        return
    _hold_together(world, bank)
    var g = Vec3f(world.gravity_x, world.gravity_y, world.gravity_z)
    for i in range(world.high_water):
        if time[unsafe_offset=i] >= Float32(1.0):
            continue
        if (flags[unsafe_offset=i] & BODY_FLAG_JOINED) != 0:
            _go_back(world, i, time[unsafe_offset=i])
            continue
        _store_vec3(world, i, world.off_px, world.off_py, world.off_pz, load_vec3(
            world, scratch_column(world, COL_STOP), scratch_column(world, COL_STOP + 1), scratch_column(world, COL_STOP + 2), i
        ))
        if mark[unsafe_offset=i] == SWEPT_FREE:
            # It did not fall for the rest of the step.
            var v = load_vec3(world, world.off_vx, world.off_vy, world.off_vz, i)
            v = v - g * (dt * (Float32(1.0) - time[unsafe_offset=i]))
            _store_vec3(world, i, world.off_vx, world.off_vy, world.off_vz, v)
