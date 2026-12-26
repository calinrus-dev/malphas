"""Standalone isolated verification test for `malphas_nav` (depends ONLY on `math`)."""

from std.math import inf, isfinite, nan
from std.memory import bitcast
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from std.time import perf_counter_ns
from math import Vec2f, Vec3f
from nav import (
    NavAgentShape, NavCover, NavCrowd, NavError, NavGrid, NavNode, NavObstacle, NavObstacleHandle, NavObstacles,
    NavPathStatus, NavScratch, nav_crowd_step, nav_crowd_storage, nav_find_path,
)

comptime SIDE: Int = 64
comptime AGENT = NavAgentShape(0.3, 1.8, 0.3)
comptime START = Vec3f(-8.0, 0.0, 0.0)
comptime GOAL = Vec3f(8.0, 0.0, 0.0)


def _grid[origin: MutOrigin](cells: Span[UInt32, origin]) raises -> NavGrid[origin]:
    """32 m square around the origin, still without `build`."""
    return NavGrid(cells, SIDE, SIDE, Vec3f(-16.0, 0.0, -16.0), 0.5)


def test_paths_around_a_wall() raises:
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var turns = List[Vec3f](length=16, fill=START)
    var scratch = NavScratch(Span(nodes))
    var grid = _grid(Span(cells))
    # A lintel overhead, a curb and a NaN box do not block.
    grid.block_aabb(Vec3f(-1.0, 1.9, -16.0), Vec3f(1.0, 3.0, 16.0), AGENT)
    grid.block_aabb(Vec3f(-1.0, 0.0, -16.0), Vec3f(1.0, 0.2, 16.0), AGENT)
    grid.block_aabb(Vec3f(nan[DType.float32](), 0.0, 0.0), Vec3f(1.0, 2.0, 1.0), AGENT)
    grid.build()
    var path = nav_find_path(grid, scratch, START, GOAL, Span(turns))
    assert_true(path.status == NavPathStatus.found and path.count == 1)

    grid.block_aabb(Vec3f(-1.0, 0.0, -16.0), Vec3f(1.0, 2.0, 8.0), AGENT)
    grid.build()
    path = nav_find_path(grid, scratch, START, GOAL, Span(turns))
    assert_true(path.status == NavPathStatus.found and turns[path.count - 1].x == GOAL.x)
    var at = START
    var length = Float32(0.0)
    for i in range(path.count):
        for s in range(257):
            var p = at.lerp(turns[i], Float32(s) / 256.0)
            # The wall grown by the agent radius, less 1 mm of line-test rounding.
            assert_true(abs(p.x) >= 1.299 or p.z >= 8.299)
        length += at.distance(turns[i])
        at = turns[i]
    # The route around the grown corners takes 23.93 m, and turning at cell centers 25.006 m.
    assert_true(length > 23.93 and length < 25.01)
    assert_true(nav_find_path(grid, scratch, START, GOAL, Span(turns)[0:2]).status == NavPathStatus.truncated)
    var t0 = perf_counter_ns()
    for _ in range(1000):
        path = nav_find_path(grid, scratch, START, GOAL, Span(turns))
    print("BENCH NAV |", Int(perf_counter_ns() - t0) // 1000, "ns per query,", path.expanded, "cells expanded")

    grid.block_aabb(Vec3f(-1.0, 0.0, 8.0), Vec3f(1.0, 2.0, 16.0), AGENT)
    grid.build()
    var cases = [
        (START, GOAL, NavPathStatus.unreachable),
        (Vec3f(0.0, 0.0, 0.0), GOAL, NavPathStatus.start_blocked),
        (START, Vec3f(0.0, 0.0, 0.0), NavPathStatus.goal_blocked),
        (START, Vec3f(16.0, 0.0, 0.0), NavPathStatus.goal_blocked),
    ]
    for i in range(len(cases)):
        path = nav_find_path(grid, scratch, cases[i][0], cases[i][1], Span(turns))
        assert_true(path.status == cases[i][2] and path.count == 0)


def _run_crowd(walls: Bool) raises -> Tuple[Float32, UInt64, Int]:
    """48 agents swap sides of a circle in 25 s. Returns the smallest distance, a state hash and ns per agent step."""
    comptime AGENTS: Int = 48
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var pairs = List[Vec2f](length=nav_crowd_storage(AGENTS)[0], fill=Vec2f(0.0, 0.0))
    var ints = List[Int32](length=nav_crowd_storage(AGENTS)[1], fill=0)
    var waypoints = List[Vec3f](length=AGENTS * 16, fill=START)
    var scratch = NavScratch(Span(nodes))
    var grid = _grid(Span(cells))
    if walls:
        grid.block_aabb(Vec3f(-6.0, 0.0, -3.0), Vec3f(-2.0, 2.0, 3.0), AGENT)
        grid.block_aabb(Vec3f(2.0, 0.0, -3.0), Vec3f(6.0, 2.0, 3.0), AGENT)
    grid.build()
    var crowd = NavCrowd(Span(pairs), Span(ints), Span(waypoints), AGENTS, neighbor_range=2.5)
    for i in range(AGENTS):
        # Rational points of the circle keep libm out of the hash.
        var t = Float32(2 * (i % 24) + 1) / 24.0 - 1.0
        var side = Float32(12.0 if i < 24 else -12.0) / t.fma(t, 1.0)
        var start = Vec3f(side * (Float32(1.0) - t) * (Float32(1.0) + t), 0.0, side * t * 2.0)
        assert_equal(crowd.add(start, AGENT.radius, 2.0), i)
        crowd.follow(i, nav_find_path(grid, scratch, start, -start, crowd.path_storage(i)).count)
    var closest = Float32(1e9)
    var spent = 0
    for step in range(1500):
        var t0 = perf_counter_ns()
        nav_crowd_step(crowd, grid, 1.0 / 60.0)
        spent += Int(perf_counter_ns() - t0)
        for i in range(AGENTS):
            var p = Vec3f(crowd.pos[i].x, 0.0, crowd.pos[i].y)
            assert_true(grid.is_open(grid.cell_at(p)) and crowd.vel[i].length() < 2.001)
            if step % 8 == i % 8 and crowd.needs_path(i, grid):
                var path = crowd.path_storage(i)
                crowd.follow(i, nav_find_path(grid, scratch, p, path[Int(crowd.path_count[i]) - 1], path).count)
            for j in range(i):
                closest = min(closest, crowd.pos[i].distance(crowd.pos[j]))
    var hash = UInt64(0xCBF29CE484222325)
    for i in range(AGENTS):
        assert_true(not crowd.is_moving(i))
        for v in [crowd.pos[i].x, crowd.pos[i].y, crowd.vel[i].x, crowd.vel[i].y]:
            hash = (hash ^ UInt64(bitcast[DType.uint32](v))) * 0x100000001B3
    return (closest, hash, spent // (AGENTS * 1500))


def test_crowd_arrives_without_overlap() raises:
    # The hashes hold at -O0 and -O3, so they also catch a product and a sum that the compiler fuses.
    var hashes: List[UInt64] = [14455442497361336463, 714710293684347846]
    for walls in range(2):
        var run = _run_crowd(walls == 1)
        assert_true(run[0] > 2.0 * AGENT.radius - 1e-5)
        assert_equal(run[1], hashes[walls])
        print("BENCH NAV |", run[2], "ns per agent step, walls =", walls)



def test_crowd_validation_extreme_coords_checkerboard_and_stacked() raises:
    comptime N = 16
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var pairs = List[Vec2f](length=nav_crowd_storage(N)[0], fill=Vec2f(0.0, 0.0))
    var ints = List[Int32](length=nav_crowd_storage(N)[1], fill=0)
    var waypoints = List[Vec3f](length=N * 4, fill=Vec3f(0.0, 0.0, 0.0))
    var scratch = NavScratch(Span(nodes))
    var grid = _grid(Span(cells))
    grid.build()

    var bad_init = 0
    for params in [
        (inf[DType.float32](), Float32(2.0)),
        (nan[DType.float32](), Float32(2.0)),
        (Float32(2.5), inf[DType.float32]()),
        (Float32(2.5), nan[DType.float32]()),
    ]:
        try:
            _ = NavCrowd(Span(pairs), Span(ints), Span(waypoints), N, params[0], params[1])
        except e:
            if e == NavError.bad_agent:
                bad_init += 1
    assert_equal(bad_init, 4)

    var crowd = NavCrowd(Span(pairs), Span(ints), Span(waypoints), N, neighbor_range=2.5)
    var bad_add = 0
    for item in [
        (Vec3f(inf[DType.float32](), 0.0, Float32(-1.0)), Float32(2.0)),
        (Vec3f(nan[DType.float32](), 0.0, Float32(0.0)), Float32(2.0)),
        (Vec3f(Float32(0.0), 0.0, Float32(0.0)), inf[DType.float32]()),
    ]:
        try:
            _ = crowd.add(item[0], 0.3, item[1])
        except e:
            if e == NavError.bad_agent:
                bad_add += 1
    assert_equal(bad_add, 3)

    # Extreme finite coords (including +1e38/-1e38 and +1e38/+1e38) accept consistently and bin without overflow.
    var far_pairs = List[Vec2f](length=nav_crowd_storage(3)[0], fill=Vec2f(0.0, 0.0))
    var far_ints = List[Int32](length=nav_crowd_storage(3)[1], fill=0)
    var far_wp = List[Vec3f](length=12, fill=Vec3f(0.0, 0.0, 0.0))
    var far = NavCrowd(Span(far_pairs), Span(far_ints), Span(far_wp), 3, neighbor_range=2.5)
    assert_equal(far.add(Vec3f(Float32(1.0e20), 0.0, Float32(-1.0e20)), 0.3, 2.0), 0)
    assert_equal(far.add(Vec3f(Float32(1.0e38), 0.0, Float32(-1.0e38)), 0.3, 2.0), 1)
    assert_equal(far.add(Vec3f(Float32(1.0e38), 0.0, Float32(1.0e38)), 0.3, 2.0), 2)
    nav_crowd_step(far, grid, 1.0 / 60.0)
    for k in range(3):
        assert_true(isfinite(far.pos[k].x) and isfinite(far.pos[k].y))

    # 16 agents stacked at exact (0, 0) spread deterministically with zero NaN and -O0 == -O3 parity. This hash changed
    # when separation took the speed limit of the agents: they part at 2 m/s, and parted at up to 40 m/s without it.
    for i in range(N):
        assert_equal(crowd.add(Vec3f(0.0, 0.0, 0.0), 0.3, 2.0), i)
    for _ in range(60):
        nav_crowd_step(crowd, grid, 1.0 / 60.0)
        for i in range(N):
            assert_true(crowd.vel[i].length() < 2.001)
    for i in range(N):
        for j in range(i):
            assert_true(crowd.pos[i].distance(crowd.pos[j]) > 0.599)
    var stack_hash = UInt64(0xCBF29CE484222325)
    var moved = 0
    for i in range(N):
        assert_true(isfinite(crowd.pos[i].x) and isfinite(crowd.pos[i].y))
        assert_true(isfinite(crowd.vel[i].x) and isfinite(crowd.vel[i].y))
        if crowd.pos[i].x != 0.0 or crowd.pos[i].y != 0.0:
            moved += 1
        for v in [crowd.pos[i].x, crowd.pos[i].y, crowd.vel[i].x, crowd.vel[i].y]:
            stack_hash = (stack_hash ^ UInt64(bitcast[DType.uint32](v))) * 0x100000001B3
    assert_true(moved == N)
    assert_equal(stack_hash, UInt64(7279232799056390388))

    # Diagonal checkerboard blocks corner-cutting; empty waypoints span truncates cleanly.
    var cb_cells = List[UInt32](length=4 * 4, fill=0)
    var cb_nodes = List[NavNode](length=4 * 4, fill=NavNode.empty())
    var cb_scratch = NavScratch(Span(cb_nodes))
    var cb = NavGrid(Span(cb_cells), 4, 4, Vec3f(0.0, 0.0, 0.0), 1.0)
    var unit_agent = NavAgentShape(0.0, 1.8, 0.3)
    cb.block_aabb(Vec3f(1.1, 0.0, 0.1), Vec3f(1.9, 2.0, 0.9), unit_agent)
    cb.block_aabb(Vec3f(0.1, 0.0, 1.1), Vec3f(0.9, 2.0, 1.9), unit_agent)
    cb.build()
    var turns = List[Vec3f](length=8, fill=Vec3f(0.0, 0.0, 0.0))
    var diag_p = nav_find_path(cb, cb_scratch, Vec3f(0.5, 0.0, 0.5), Vec3f(1.5, 0.0, 1.5), Span(turns))
    assert_true(diag_p.status == NavPathStatus.unreachable and diag_p.count == 0)
    assert_false(cb.line_open(Vec3f(0.5, 0.0, 0.5), Vec3f(1.5, 0.0, 1.5)))
    var empty_p = nav_find_path(grid, scratch, Vec3f(-4.0, 0.0, 0.0), Vec3f(4.0, 0.0, 0.0), Span(turns)[0:0])
    assert_true(empty_p.status == NavPathStatus.truncated and empty_p.count == 0)


def test_crowd_bounds_paths_and_time_steps() raises:
    comptime POINTS: Int = 4
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var pairs = List[Vec2f](length=nav_crowd_storage(2)[0], fill=Vec2f(0.0, 0.0))
    var ints = List[Int32](length=nav_crowd_storage(2)[1], fill=0)
    var waypoints = List[Vec3f](length=2 * POINTS, fill=Vec3f(9.0, 0.0, 9.0))
    var grid = _grid(Span(cells))
    grid.build()
    var crowd = NavCrowd(Span(pairs), Span(ints), Span(waypoints), 2, neighbor_range=2.5)
    assert_equal(crowd.add(Vec3f(-8.0, 0.0, 0.0), 0.3, 2.0), 0)
    assert_equal(crowd.add(Vec3f(99.0, 0.0, 99.0), 0.3, 2.0), 1)  # Outside the grid, where no wall stops a bad step
    for k in range(POINTS):
        crowd.path_storage(0)[k] = Vec3f(Float32(k) - 7.0, 0.0, Float32(k % 2))
    # More points than an agent stores: it stops at its last one, not at the first of the next agent.
    crowd.follow(0, 2 * POINTS)
    for _ in range(600):
        nav_crowd_step(crowd, grid, 1.0 / 60.0)
    assert_true(not crowd.is_moving(0) and crowd.pos[0].distance(Vec2f(-4.0, 1.0)) < 0.05)

    crowd.follow(0, 1)
    var before = [crowd.pos[0], crowd.pos[1]]
    for bad in [inf[DType.float32](), nan[DType.float32](), Float32(0.0), Float32(-1.0)]:
        nav_crowd_step(crowd, grid, bad)
        for i in range(2):
            assert_true(crowd.pos[i].x == before[i].x and crowd.pos[i].y == before[i].y)


def _terrain(rise: Float32) -> List[Float32]:
    """A 3 m plateau east of x = 2 behind a cliff. South of z = 8 a ramp climbs to it, `rise` meters per cell."""
    var heights = List[Float32](length=SIDE * SIDE, fill=0.0)
    for z in range(SIDE):
        for x in range(36, SIDE):
            heights[z * SIDE + x] = min(Float32(x - 35) * rise, 3.0) if z >= 48 else Float32(3.0)
    return heights^


def test_terrain_ramps_and_cliffs() raises:
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var turns = List[Vec3f](length=16, fill=START)
    var scratch = NavScratch(Span(nodes))
    # Rise per 0.5 m cell, slope and step limits, and whether the ramp then leads to the plateau.
    for ramp in [
        (Float32(0.25), Float32(45.0), Float32(0.4), True),
        (Float32(0.3), Float32(30.9638), Float32(0.3), True),  # At both limits, which some rounded rises exceed.
        (Float32(0.6), Float32(45.0), Float32(1.0), False),  # 50 degrees
        (Float32(0.6), Float32(60.0), Float32(1.0), True),
        (Float32(0.25), Float32(45.0), Float32(0.2), False),  # Every cell of the ramp is a cliff.
    ]:
        var heights = _terrain(ramp[0])
        var grid = _grid(Span(cells))
        grid.bake_heights(Span(heights), ramp[1], ramp[2])
        grid.build()
        var path = nav_find_path(grid, scratch, START, GOAL, Span(turns))
        assert_true(path.status == (NavPathStatus.found if ramp[3] else NavPathStatus.unreachable))
        var at = START
        var ground = Float32(0.0)
        for i in range(path.count):
            for s in range(257):
                var cell = grid.cell_at(at.lerp(turns[i], Float32(s) / 256.0))
                assert_true(grid.is_open(cell) and abs(heights[cell] - ground) <= ramp[2] + 1e-3)
                ground = heights[cell]
            at = turns[i]
        assert_equal(ground, Float32(3.0) if ramp[3] else Float32(0.0))

    var ramp = _terrain(0.25)
    var grid = _grid(Span(cells))
    # The center of a cell on the ramp, half a cell further, and a point past the border of the grid.
    for spot in [(Float32(4.25), Float32(1.25)), (Float32(4.5), Float32(1.375)), (Float32(99.0), Float32(3.0))]:
        assert_equal(grid.height_at(Span(ramp), Vec3f(spot[0], 0.0, 12.0)), spot[1])

    # Level ground blocks nothing at any height, and neither do stairs that rise 0.3 m every second cell.
    grid.block_aabb(Vec3f(-1.0, 0.0, -16.0), Vec3f(1.0, 2.0, 8.0), AGENT)
    grid.build()
    var flat = cells.copy()
    var level = List[Float32](length=SIDE * SIDE, fill=812.7)
    var stairs = List[Float32](length=SIDE * SIDE, fill=0.0)
    for c in range(SIDE * SIDE):
        stairs[c] = Float32(c % SIDE // 2) * 0.3
    for heights in [level^, stairs^]:
        var baked = _grid(Span(cells))
        baked.block_aabb(Vec3f(-1.0, 0.0, -16.0), Vec3f(1.0, 2.0, 8.0), AGENT)
        baked.bake_heights(Span(heights), 5.0, 0.3)
        baked.build()
        assert_true(cells == flat)


def test_terrain_holes_and_limits() raises:
    comptime NAN = nan[DType.float32]()
    comptime INF = inf[DType.float32]()
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var turns = List[Vec3f](length=16, fill=START)
    var scratch = NavScratch(Span(nodes))
    var heights = List[Float32](length=SIDE * SIDE, fill=1.0)
    var grid = _grid(Span(cells))
    var rejected = 0
    for bad in [
        (1, Float32(45.0), Float32(0.4)), (0, NAN, Float32(0.4)), (0, Float32(-1.0), Float32(0.4)),
        (0, Float32(90.5), Float32(0.4)), (0, Float32(45.0), NAN), (0, Float32(45.0), Float32(-0.1)),
        (0, Float32(45.0), INF),
    ]:
        try:
            grid.bake_heights(Span(heights)[bad[0] :], bad[1], bad[2])
        except e:
            rejected += Int(e == NavError.bad_terrain)
    assert_equal(rejected, 7)

    # Three holes in the straight line from START to GOAL close their own cells only.
    for hole in [(32, NAN), (33, INF), (34, -INF)]:
        heights[32 * SIDE + hole[0]] = hole[1]
    grid.bake_heights(Span(heights), 45.0, 0.4)
    grid.build()
    for c in range(SIDE * SIDE):
        assert_equal(grid.is_open(c), isfinite(heights[c]))
    var path = nav_find_path(grid, scratch, START, GOAL, Span(turns))
    assert_true(path.status == NavPathStatus.found and path.count > 1)
    assert_equal(grid.height_at(Span(heights), Vec3f(-0.05, 0.0, 0.1)), 1.0)  # Right beside the first hole
    assert_false(isfinite(grid.height_at(Span(heights), Vec3f(0.25, 0.0, 0.25))))
    for z in range(SIDE):
        heights[z * SIDE + 40] = NAN
    grid.bake_heights(Span(heights), 45.0, 0.4)
    grid.build()
    assert_true(nav_find_path(grid, scratch, START, GOAL, Span(turns)).status == NavPathStatus.unreachable)


def test_obstacles_overlap_and_go_stale() raises:
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var covers = List[NavCover](length=SIDE * SIDE, fill=NavCover.empty())
    var slots = List[NavObstacle](length=2, fill=NavObstacle.empty())
    var grid = _grid(Span(cells))
    grid.block_aabb(Vec3f(-1.0, 0.0, -16.0), Vec3f(1.0, 2.0, -4.0), AGENT)
    grid.build()
    var built = cells.copy()
    var refused = 0
    for bad in [(1, AGENT.radius, NavError.storage_too_small), (0, nan[DType.float32](), NavError.bad_agent)]:
        try:
            _ = NavObstacles(grid, Span(covers)[bad[0] :], Span(slots), bad[1])
        except e:
            refused += Int(e == bad[2])
    assert_equal(refused, 2)
    var table = NavObstacles(grid, Span(covers), Span(slots), AGENT.radius)
    var in_wall = grid.cell_at(Vec3f(0.0, 0.0, -5.0))
    var in_chest = grid.cell_at(Vec3f(0.0, 0.0, -2.0))
    var in_both = grid.cell_at(Vec3f(0.0, 0.0, 0.0))

    var chest = table.add_obstacle_aabb(grid, Vec3f(-1.0, 0.0, -6.0), Vec3f(1.0, 0.0, 0.5))
    var barrel = table.add_obstacle_circle(grid, Vec3f(0.0, 0.0, 1.0), 1.0)
    var revision = grid.revision
    var full = 0
    try:
        _ = table.add_obstacle_circle(grid, Vec3f(9.0, 0.0, 9.0), 1.0)
    except e:
        full = Int(e == NavError.storage_too_small)
    assert_equal(full, 1)
    table.move_obstacle(grid, barrel, Vec3f(0.01, 0.0, 1.01))  # Within the same cells
    assert_equal(grid.revision, revision)
    table.remove_obstacle(grid, chest)
    assert_true(grid.is_open(in_chest) and not grid.is_open(in_both) and not grid.is_open(in_wall))
    table.remove_obstacle(grid, barrel)
    assert_equal(grid.revision, revision + 2)
    assert_true(cells == built)

    # The slot of the barrel is taken again. Its old handle, a removed one and a zero one leave the new box alone.
    var box = table.add_obstacle_aabb(grid, Vec3f(-1.0, 0.0, -1.0), Vec3f(1.0, 0.0, 1.0))
    var closed = cells.copy()
    var stale = 0
    for handle in [barrel, chest, NavObstacleHandle(0, 0), NavObstacleHandle(9, 1)]:
        try:
            table.remove_obstacle(grid, handle)
        except e:
            stale += Int(e == NavError.stale_obstacle)
        try:
            table.move_obstacle(grid, handle, Vec3f(5.0, 0.0, 5.0))
        except e:
            stale += Int(e == NavError.stale_obstacle)
    assert_equal(stale, 8)
    comptime NAN = nan[DType.float32]()
    var bad = 0
    for x in [NAN, inf[DType.float32]()]:
        try:
            _ = table.add_obstacle_aabb(grid, Vec3f(-x, 0.0, 0.0), Vec3f(x, 0.0, 1.0))
        except e:
            bad += Int(e == NavError.bad_obstacle)
        try:
            _ = table.add_obstacle_circle(grid, Vec3f(0.0, 0.0, 0.0), x)
        except e:
            bad += Int(e == NavError.bad_obstacle)
        try:
            table.move_obstacle(grid, box, Vec3f(0.0, 0.0, x))
        except e:
            bad += Int(e == NavError.bad_obstacle)
    assert_equal(bad, 6)
    assert_true(cells == closed and grid.revision == revision + 3)
    table.remove_obstacle(grid, box)
    assert_true(cells == built)

    # A grid built again needs a new table, where the handles of the old one stay stale.
    grid.build()
    var rebuilt = 0
    try:
        _ = table.add_obstacle_circle(grid, Vec3f(0.0, 0.0, 0.0), 1.0)
    except e:
        rebuilt = Int(e == NavError.grid_rebuilt)
    table = NavObstacles(grid, Span(covers), Span(slots), AGENT.radius)
    for x in range(2):
        _ = table.add_obstacle_circle(grid, Vec3f(Float32(8 * x), 0.0, 0.0), 1.0)
    for handle in [chest, barrel, box]:
        try:
            table.remove_obstacle(grid, handle)
        except e:
            rebuilt += Int(e == NavError.stale_obstacle)
    assert_equal(rebuilt, 4)


def test_paths_follow_obstacles() raises:
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var covers = List[NavCover](length=SIDE * SIDE, fill=NavCover.empty())
    var slots = List[NavObstacle](length=4, fill=NavObstacle.empty())
    var turns = List[Vec3f](length=16, fill=START)
    var scratch = NavScratch(Span(nodes))
    var grid = _grid(Span(cells))
    # A wall with a gap 2 m wide.
    grid.block_aabb(Vec3f(-0.5, 0.0, -16.0), Vec3f(0.5, 2.0, -1.0), AGENT)
    grid.block_aabb(Vec3f(-0.5, 0.0, 1.0), Vec3f(0.5, 2.0, 16.0), AGENT)
    grid.build()
    var table = NavObstacles(grid, Span(covers), Span(slots), AGENT.radius)
    assert_equal(nav_find_path(grid, scratch, START, GOAL, Span(turns)).count, 1)
    var planned = grid.revision

    var door = table.add_obstacle_aabb(grid, Vec3f(-0.2, 0.0, -1.0), Vec3f(0.2, 0.0, 1.0))
    assert_true(grid.revision > planned)
    assert_true(nav_find_path(grid, scratch, START, GOAL, Span(turns)).status == NavPathStatus.unreachable)
    table.remove_obstacle(grid, door)
    assert_equal(nav_find_path(grid, scratch, START, GOAL, Span(turns)).count, 1)

    var barrel = table.add_obstacle_circle(grid, Vec3f(-4.0, 0.0, 0.0), 1.0)
    var path = nav_find_path(grid, scratch, START, GOAL, Span(turns))
    assert_true(path.status == NavPathStatus.found and path.count > 1)
    var at = START
    var length = Float32(0.0)
    for i in range(path.count):
        for s in range(257):
            assert_true(at.lerp(turns[i], Float32(s) / 256.0).distance(Vec3f(-4.0, 0.0, 0.0)) > 1.299)
        length += at.distance(turns[i])
        at = turns[i]
    assert_true(length > 16.2 and length < 17.0)
    table.move_obstacle(grid, barrel, Vec3f(-4.0, 0.0, 6.0))
    path = nav_find_path(grid, scratch, START, GOAL, Span(turns))
    assert_true(path.count == 1 and turns[0].x == GOAL.x)


def test_obstacles_match_a_whole_build() raises:
    """Random obstacles over terrain and a wall, against `build` on the same cells and the distance to each cell."""
    comptime LIVE: Int = 12
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var other_cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var covers = List[NavCover](length=SIDE * SIDE, fill=NavCover.empty())
    var slots = List[NavObstacle](length=LIVE, fill=NavObstacle.empty())
    var turns = List[Vec3f](length=16, fill=START)
    var scratch = NavScratch(Span(nodes))
    var hash = UInt64(0xCBF29CE484222325)
    var seed = UInt64(1)
    var heights = _terrain(0.25)
    for c in range(SIDE * SIDE):
        seed = seed * 6364136223846793005 + 1442695040888963407
        heights[c] = Float32(Int(seed >> 48)).fma(0.18 / 65536.0, heights[c])  # Rough enough to break up the ramp
    var grid = _grid(Span(cells))
    grid.bake_heights(Span(heights), 40.0, 0.4)
    grid.block_aabb(Vec3f(-6.0, 0.0, -9.0), Vec3f(-5.0, 2.0, 9.0), AGENT)
    grid.build()
    var built = cells.copy()
    var table = NavObstacles(grid, Span(covers), Span(slots), AGENT.radius)
    var handles = List[NavObstacleHandle](length=LIVE, fill=NavObstacleHandle(0, 0))
    var centers = List[Vec3f](length=LIVE, fill=START)
    var sizes = List[Vec3f](length=LIVE, fill=START)  # Half width, radius and half depth
    for step in range(600):
        var r = Array[Float32, 6](fill=0.0)
        for k in range(6):
            seed = seed * 6364136223846793005 + 1442695040888963407
            r[k] = Float32(Int(seed >> 48)) / 65536.0
        var i = Int(r[0] * Float32(LIVE))
        # A few centers lie outside the grid.
        var center = Vec3f(r[1] * 36.0 - 18.0, 0.0, r[2] * 36.0 - 18.0)
        if handles[i] == NavObstacleHandle(0, 0):
            sizes[i] = Vec3f(r[3] * 3.0, 0.0, r[4] * 3.0) if r[5] < 0.5 else Vec3f(0.0, r[3] * 3.0, 0.0)
            if r[5] < 0.5:
                handles[i] = table.add_obstacle_aabb(grid, center - sizes[i], center + sizes[i])
            else:
                handles[i] = table.add_obstacle_circle(grid, center, r[3] * 3.0)
            centers[i] = center
        elif r[5] < 0.7:
            table.move_obstacle(grid, handles[i], center)
            centers[i] = center
        else:
            table.remove_obstacle(grid, handles[i])
            handles[i] = NavObstacleHandle(0, 0)
        if step % 20 != 19:
            continue

        var other = _grid(Span(other_cells))
        for c in range(SIDE * SIDE):
            other.cells[c] = cells[c]
            var middle = grid.center(c)
            var covered = False
            var close = False
            for k in range(LIVE):
                if handles[k] == NavObstacleHandle(0, 0):
                    continue
                # Room between the obstacle and the cell. The corners of a box grow square and those of a circle round.
                var dx = abs(middle.x - centers[k].x) - 0.25 - sizes[k].x
                var dz = abs(middle.z - centers[k].z) - 0.25 - sizes[k].z
                var round = Vec2f(max(dx, 0.0), max(dz, 0.0)).length()
                var room = (max(dx, dz) if sizes[k].y == 0.0 else round) - sizes[k].y - AGENT.radius
                covered |= room < 0.0
                close |= abs(room) < 1e-4
            assert_true(close or grid.is_open(c) == (built[c] < 0xFFFFFF00 and not covered))
            assert_true(not grid.is_open(c) or grid.region(c) == Int(built[c] >> 8))
        other.build()
        for c in range(SIDE * SIDE):
            assert_equal(cells[c] & 0xFF, other_cells[c] & 0xFF)
            hash = (hash ^ UInt64(cells[c])) * 0x100000001B3
        var path = nav_find_path(grid, scratch, Vec3f(-15.0, 0.0, 0.0), Vec3f(15.0, 0.0, 0.0), Span(turns))
        assert_true(path.status != NavPathStatus.truncated)
        for k in range(path.count):
            for v in [turns[k].x, turns[k].z, grid.height_at(Span(heights), turns[k])]:
                hash = (hash ^ UInt64(bitcast[DType.uint32](v))) * 0x100000001B3
    for i in range(LIVE):
        if handles[i] != NavObstacleHandle(0, 0):
            table.remove_obstacle(grid, handles[i])
    assert_true(cells == built)
    # The same at -O0 and -O3.
    assert_equal(hash, UInt64(1100319016114183158))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
