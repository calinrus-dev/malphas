"""Standalone isolated verification test for `malphas_nav` (depends ONLY on `math`)."""

from std.math import inf, isfinite, nan
from std.memory import bitcast
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from std.time import perf_counter_ns
from math import Vec2f, Vec3f
from nav import (
    NavAgentShape, NavCrowd, NavError, NavGrid, NavNode, NavPathStatus, NavScratch,
    nav_crowd_step, nav_crowd_storage, nav_find_path,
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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
