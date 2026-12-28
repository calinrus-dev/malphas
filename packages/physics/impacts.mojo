"""Restitution: the impacts of a substep, resolved before gravity and the soft constraints act.

At the start of a substep the velocities are those the bodies really have, so a point that is
about to cross the surface shows its impact speed `v`. All points that hit are given the speed
`e v` together, with their own share of the friction cone. The push may drive a body into its next
neighbor, which is the impact of the next round. That passes a blow along a row of balls, and
since a pair never leaves faster than it met, no round adds energy.

Few bodies of a crowd are struck at a time. `arrays.mark` holds the time of the last blow to each
body and `_solve_time` the time each tile was solved, so a tile waits until one of its bodies is
struck again. A substep starts with a blow to all bodies fast enough to hit, which leaves out those
at rest. The clock ticks for every group of tiles that share no body, through the whole step.

A few hundred solves can take a hundred rounds. The rounds go through a list of the tiles that hit, and the
threads only join while enough of them are solved per round to pay for one loop per color. The more tiles one
thread solves on its own, the fewer of the others wait for it.
"""

from std.math import sqrt
from math.vec import TILE_WIDTH, TileF32
from math.xform import TileBool, TileU32
from .coloring import GROUPS, SERIAL_GROUP, GroupStarts
from .contact_solver import (
    ARM_A, ARM_CENTERS, ARM_ROWS, ARM_SEP, ARM_TILE_ROWS, POINT_ROWS, PT_IMPACT_N, PT_IMPACT_T, PT_IMPACT_U, PT_MASS_N,
    PT_MASS_TT, PT_MASS_TU, PT_MASS_UU, PT_REBOUND, PT_SLIP, PT_SUM, RESTITUTION_THRESHOLD, ROW_COUNT, ROW_FRICTION,
    ROW_GRAVITY_N, ROW_POINTS, ROW_RESTITUTION, _arms, _cone, _EvenPush, _get, _get3, _get_u32, _only, _PairTile, _put,
    _tile, _tiles_at,
)
from .dynamics import active_tile, gather_row
from .jobs import BODY_GRAIN, TILE_GRAIN, CrewPtr, LoopArgs, dismiss, jobs_worth, run_loop
from .joint_bank import PhysicsJointBank
from .joints import joints_catch, joints_follow
from .point_contact import _PointPairs, bounce_point_tile, is_point_tile
from .storage import CONTACT_COLORS
from .world import PhysicsWorld

comptime IMPACT_SOLVES: Int = 8          # Per tile and substep. What is left over is lost to the contacts
comptime IMPACT_SOLVES_FEW: Int = 512    # The least in a substep: a short row costs little and may need many
comptime IMPACT_SETTLED: Float32 = 0.01  # Share of its speed by which a point may miss it
comptime CROWDED: Int = 160              # Tiles solved in a round, seven per color, from which on threads share it

# Instead of the time a tile was solved
comptime NOT_SOLVED: UInt32 = 0
comptime NO_HIT: UInt32 = 0xFFFFFFFF


@always_inline
def _solve_time(world: PhysicsWorld, tile: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
    """From the end of the table, whose front holds the patches of the lanes."""
    return world.u32_col(world.arrays.table).unsafe_offset(world.arrays.table_mask - tile)


@always_inline
def _hit_list(world: PhysicsWorld, tiles: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
    """Tiles with a point that hits, times two. Plus one if the next tile is solved along with it. Lies in front of
    the times of all `tiles`."""
    return world.u32_col(world.arrays.table).unsafe_offset(world.arrays.table_mask + 1 - 2 * tiles)


@always_inline
def _struck(world: PhysicsWorld, tile: Int, since: UInt32) -> Bool:
    """Whether a body of the tile received a blow after `since`."""
    var bodies = _tile(world, tile).unsafe_bitcast[UInt32]()
    var blow = world.u32_col(world.arrays.mark)
    var last = UInt32(0)
    for i in range(2 * TILE_WIDTH):  # ROW_A and ROW_B
        last = max(last, blow[unsafe_offset=Int(bodies[unsafe_offset=i])])
    return last > since


def _strike_fast_bodies(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """One of two bodies that hit has half their speed or more: |v| + r |w|, with v^2 + (r w)^2 of half
    its square at least. Returns how many tiles of bodies have one."""
    var blow = world.u32_col(world.arrays.mark)
    var least = TileF32(RESTITUTION_THRESHOLD * RESTITUTION_THRESHOLD / 8)
    var struck = 0
    for t in range(begin, end):
        var idx = active_tile(world, t * TILE_WIDTH)
        var m = gather_row(world, idx, 0)
        var r2 = gather_row(world, idx, 3).h
        var fast = (m.a * m.a + m.b * m.b + m.c * m.c + (m.e * m.e + m.f * m.f + m.g * m.g) * r2).gt(least)
        if fast.reduce_or():
            struck += 1
            for k in range(TILE_WIDTH):
                if fast[k]:
                    blow[unsafe_offset=Int(idx[k])] = UInt32(args.at)
    return struck


def _mark_tile(world: PhysicsWorld, tile: Int, h: Float32) -> Bool:
    """Sets the speed at which every point has to leave, or -1 if it does not hit in this substep."""
    var t = _tile(world, tile)
    if is_point_tile(world, tile):
        return _mark_point(world, tile, 0, _PointPairs.load(world, tile).slip().z, h)
    var at = _arms(world, tile)
    var centers = _get3[rows=ARM_TILE_ROWS](at, ARM_CENTERS)
    var pair = _PairTile[TILE_WIDTH].load(world, t)
    var any = False
    for k in range(Int(_get_u32(t, ROW_COUNT).reduce_max())):
        var ra = _get3[rows=ARM_TILE_ROWS](at, k * ARM_ROWS + ARM_A)
        any = _mark_point(world, tile, k, pair.slip(ra, ra - centers).z, h) or any
    return any


@always_inline
def _mark_point(world: PhysicsWorld, tile: Int, k: Int, vn: TileF32, h: Float32) -> Bool:
    var t = _tile(world, tile)
    var row = ROW_POINTS + k * POINT_ROWS
    var e = _get(t, ROW_RESTITUTION)
    var zero = TileF32(0.0)
    var gap = max(_get[TILE_WIDTH, ARM_TILE_ROWS](_arms(world, tile), k * ARM_ROWS + ARM_SEP), zero)
    var hits = vn.lt(TileF32(-RESTITUTION_THRESHOLD)) & (gap + vn * h).lt(zero) & e.gt(zero)
    hits = hits & _get_u32(t, ROW_COUNT).gt(TileU32(UInt32(k)))
    # The body turns back at this height, short of the surface: with the speed it has here on
    # its way up from a rebound at the surface.
    var climb = TileF32(2.0) * _get(t, ROW_GRAVITY_N) * gap
    var leave = sqrt(max(e * e * max(vn * vn - climb, zero) + climb, zero))
    _put(t, row + PT_REBOUND, hits.select(leave, TileF32(-1.0)))
    _put(t, row + PT_IMPACT_N, zero)
    _put(t, row + PT_IMPACT_T, zero)
    _put(t, row + PT_IMPACT_U, zero)
    return hits.reduce_or()


@always_inline
def _bounce_lanes[W: SIMDLength, serial: Bool](
    world: PhysicsWorld, tile: Int, lane: Int, now: UInt32
) -> SIMD[DType.bool, W]:
    """Drives the marked points of a tile, or of two, to their speed. Returns the lanes with one that was still
    off, which strikes its bodies."""
    comptime F32W = SIMD[DType.float32, W]
    var t = _tile(world, tile)
    var zero = F32W(0.0)
    var points = Int(_get_u32[W](t, ROW_COUNT).reduce_max())
    var at = _arms(world, tile)
    var pair = _PairTile[W].load(world, t)
    var centers = _get3[W, ARM_TILE_ROWS](at, ARM_CENTERS)
    var mu = _get[W](t, ROW_FRICTION)
    var on = _only[W](lane)
    var even = _EvenPush[W].empty()
    for k in range(points):
        var row = ROW_POINTS + k * POINT_ROWS
        var leave = _get[W](t, row + PT_REBOUND)
        var ra = _get3[W, ARM_TILE_ROWS](at, k * ARM_ROWS + ARM_A)
        var rb = ra - centers
        even.add(leave.ge(zero), ra, rb, _get[W](t, row + PT_IMPACT_N), -leave, zero)
    var shared = even.apply(pair, on if serial else SIMD[DType.bool, W](fill=True)) if points > 1 else zero
    var off = zero
    for k in range(points):
        var row = ROW_POINTS + k * POINT_ROWS
        var ra = _get3[W, ARM_TILE_ROWS](at, k * ARM_ROWS + ARM_A)
        var rb = ra - centers
        var leave = _get[W](t, row + PT_REBOUND)
        var active = leave.ge(zero)
        comptime if serial:
            active = active & on
        var mass = _get[W](t, row + PT_MASS_N)
        var before = _get[W](t, row + PT_IMPACT_N)
        var jn = active.select(before + shared, before)
        var vn = pair.slip(ra, rb).z
        var new = active.select(max(jn - mass * (vn - leave), zero), jn)
        off = max(off, abs(new - before) - mass * max(leave, F32W(RESTITUTION_THRESHOLD)) * F32W(IMPACT_SETTLED))
        _put(t, row + PT_IMPACT_N, new)
        _put(t, row + PT_SUM, _get[W](t, row + PT_SUM) + (new - before))
        pair.push_normal(ra, rb, new - jn)
        var jt = _get[W](t, row + PT_IMPACT_T)
        var ju = _get[W](t, row + PT_IMPACT_U)
        var dv = pair.slip(ra, rb)
        var j = _cone(
            jt, ju, dv.x, dv.y,
            _get[W](t, row + PT_MASS_TT), _get[W](t, row + PT_MASS_TU), _get[W](t, row + PT_MASS_UU),
            _get[W](t, row + PT_SLIP), mu * new,
        )
        var nt = active.select(j[0], jt)
        var nu = active.select(j[1], ju)
        _put(t, row + PT_IMPACT_T, nt)
        _put(t, row + PT_IMPACT_U, nu)
        pair.push_friction(ra, rb, nt - jt, nu - ju)
    pair.store[serial](world, lane)
    return _strike_late(world, off, pair.ia_idx, pair.ib_idx, now)


@always_inline
def _strike_late[W: SIMDLength, //](
    world: PhysicsWorld, miss: SIMD[DType.float32, W], a_idx: SIMD[DType.uint32, W], b_idx: SIMD[DType.uint32, W], now: UInt32
) -> SIMD[DType.bool, W]:
    var late = miss.gt(SIMD[DType.float32, W](0.0))
    if not late.reduce_or():
        return late
    var blow = world.u32_col(world.arrays.mark)
    var inv_m = world.f32_col(world.off_inv_mass)
    for k in range(0, W):
        if late[k]:
            blow[unsafe_offset=Int(a_idx[k])] = now
            if inv_m[unsafe_offset=Int(b_idx[k])] > Float32(0.0):
                blow[unsafe_offset=Int(b_idx[k])] = now
    return late


@always_inline
def _waits(world: PhysicsWorld, tile: Int) -> Bool:
    """Whether a tile that hits has not settled, or was struck since."""
    var last = _solve_time(world, tile)[]
    return last == NOT_SOLVED or _struck(world, tile, last)


def _bounce_tile[serial: Bool](world: PhysicsWorld, tile: Int, now: UInt32) -> Int:
    """Solves the tile if it waits for it. Returns the tiles solved."""
    if not _waits(world, tile):
        return 0
    var off = TileBool(fill=False)
    for lane in range(TILE_WIDTH if serial else 1):
        if is_point_tile(world, tile):
            var miss, a_idx, b_idx = bounce_point_tile[serial](world, tile, IMPACT_SETTLED, lane)
            off = off | _strike_late(world, miss, a_idx, b_idx, now)
        else:
            off = off | _bounce_lanes[TILE_WIDTH, serial](world, tile, lane, now)
    _solve_time(world, tile)[] = NOT_SOLVED if off.reduce_or() else now
    return 1


def _mark_block(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    var hits = 0
    for t in range(begin, end):
        var hit = _struck(world, t, UInt32(args.at)) and _mark_tile(world, t, args.h)
        _solve_time(world, t)[] = NOT_SOLVED if hit else NO_HIT
        hits += Int(hit)
    return hits


def _list_hits(world: PhysicsWorld, starts: GroupStarts, mut spans: Array[Int, CONTACT_COLORS + 2]):
    """Lists the tiles that hit. Those of color c are entries `spans[c]` to `spans[c + 1]`, and the tiles solved lane
    by lane come after the colors."""
    var hits = _hit_list(world, starts[GROUPS])
    var n = 0
    for c in range(CONTACT_COLORS + 1):
        spans[c] = n
        var t = starts[c]
        var end = starts[c + 1] if c < CONTACT_COLORS else starts[GROUPS]
        while t < end:
            if _solve_time(world, t)[] == NO_HIT:
                t += 1
                continue
            var both = (
                c < CONTACT_COLORS and _tiles_at(world, LoopArgs.of(first=starts[c]), t, end) == 2
                and _solve_time(world, t + 1)[] != NO_HIT
            )
            hits[unsafe_offset=n] = UInt32(2 * t + Int(both))
            n += 1
            t += 2 if both else 1
    spans[CONTACT_COLORS + 1] = n


def _bounce_block(world: PhysicsWorld, args: LoopArgs, begin: Int, end: Int) -> Int:
    """Solves the tiles of a block of list entries that wait for it. Returns their number.

    `args.mask` is the number of all tiles.
    """
    var hits = _hit_list(world, args.mask)
    var now = UInt32(args.at)
    var count = 0
    for i in range(args.first + begin, args.first + end):
        var t = Int(hits[unsafe_offset=i] >> 1)
        var both = hits[unsafe_offset=i] & 1 != 0
        if both and _waits(world, t) and _waits(world, t + 1):
            var off = _bounce_lanes[2 * TILE_WIDTH, False](world, t, 0, now)
            _solve_time(world, t)[] = NOT_SOLVED if off.slice[TILE_WIDTH, offset=0]().reduce_or() else now
            _solve_time(world, t + 1)[] = NOT_SOLVED if off.slice[TILE_WIDTH, offset=TILE_WIDTH]().reduce_or() else now
            count += 2
        else:
            count += _bounce_tile[False](world, t, now)
            if both:
                count += _bounce_tile[False](world, t + 1, now)
    return count


def _any_unsolved(world: PhysicsWorld, tiles: Int, count: Int) -> Bool:
    var hits = _hit_list(world, tiles)
    for i in range(count):
        var t = Int(hits[unsafe_offset=i] >> 1)
        if _solve_time(world, t)[] == NOT_SOLVED:
            return True
        if hits[unsafe_offset=i] & 1 != 0 and _solve_time(world, t + 1)[] == NOT_SOLVED:
            return True
    return False


def resolve_impacts(
    crew: CrewPtr, world: PhysicsWorld, mut bank: PhysicsJointBank, starts: GroupStarts, bodies: Int, h: Float32,
    joined: Bool, mut clock: UInt32, min_jobs: Int = 1,
):
    """Bounces the bodies that hit within the substep. Needs the arms at the current pose."""
    var tiles = starts[GROUPS]
    var left = max(IMPACT_SOLVES * tiles, IMPACT_SOLVES_FEW)
    var since = clock
    clock += 1
    var struck = run_loop[_strike_fast_bodies](crew, world, bodies, BODY_GRAIN, LoopArgs.of(at=Int(clock)))
    if joined:
        joints_catch(world, bank, h, clock)
    elif struck == 0:
        return
    var alone = 0  # Tiles solved by one thread
    var spans = Array[Int, CONTACT_COLORS + 2](fill=0)
    while left > 0:
        var solved = run_loop[_mark_block](crew, world, tiles, 4 * TILE_GRAIN, LoopArgs.of(h, at=Int(since)))
        if solved == 0:
            return
        # The contacts of a tile take about twice as long in the rest of the substep.
        dismiss(crew, max(jobs_worth(2 * starts[SERIAL_GROUP], alone), min_jobs))
        _list_hits(world, starts, spans)
        since = clock
        var moved = True
        while moved and left > 0:
            var before = left
            for c in range(CONTACT_COLORS):
                var count = spans[c + 1] - spans[c]
                if count == 0:
                    continue
                clock += 1
                var args = LoopArgs(0.0, spans[c], Int(clock), tiles)
                if solved < CROWDED:
                    left -= _bounce_block(world, args, 0, count)
                else:
                    left -= run_loop[_bounce_block](crew, world, count, TILE_GRAIN, args)
            for i in range(spans[CONTACT_COLORS], spans[CONTACT_COLORS + 1]):
                clock += 1
                left -= _bounce_tile[True](world, Int(_hit_list(world, tiles)[unsafe_offset=i] >> 1), clock)
            if solved < CROWDED:
                alone += before - left
            solved = before - left
            moved = _any_unsolved(world, tiles, spans[CONTACT_COLORS + 1])
            if moved and joined:
                clock += 1
                joints_follow(world, bank, h, clock)
        if joined:
            clock += 1
            joints_catch(world, bank, h, clock)
