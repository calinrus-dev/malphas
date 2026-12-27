"""Procedural terrain + spline road + Poisson boulder scatter + dynamic nav obstacles & crowd sample."""

from std.testing import assert_equal, assert_true
from math import Vec2f, Vec3f
from nav import (
    NavAgentShape,
    NavCover,
    NavCrowd,
    NavGrid,
    NavNode,
    NavObstacle,
    NavPathStatus,
    NavScratch,
    NavObstacles,
    nav_crowd_step,
    nav_crowd_storage,
    nav_find_path,
)
from procgen import (
    FractalParams,
    GradientNoise,
    Heightfield,
    Pcg32,
    SimplexNoise,
    Spline3D,
    TerrainParams,
    ValueNoise,
    domain_warp,
    fbm,
    hash_mix,
    poisson_disk_capacity,
    poisson_disk_scatter,
    ridged_fbm,
    terrain_height,
    worley_noise,
)

comptime SIDE: Int = 64
comptime AGENT = NavAgentShape(0.35, 1.8, 0.45)


def main() raises:
    # 1. Generate a deterministic procedural heightfield combining noise bases, fractal ridges, warp, and Worley.
    var rng = Pcg32(UInt64(hash_mix(UInt32(42))))
    var heights = List[Float32](length=SIDE * SIDE, fill=0.0)
    var field = Heightfield.over(Span(heights), SIDE, SIDE, Vec2f(-16.0, -16.0), 0.5).value()
    var tparams = TerrainParams.rolling_hills(seed=17)
    tparams.amplitude = 2.0
    field.generate(tparams)

    var fp = FractalParams(3, 2.0, 0.5)
    var accent_sum = Float32(0.0)
    for k in range(8):
        var wx = Float32(k) * 1.5 - 5.0
        var wz = Float32(k % 3) * 2.0 - 2.0
        var warped = domain_warp[ValueNoise](7, wx, wz, 0.25)
        var ridge = ridged_fbm[SimplexNoise](9, warped[0], warped[1], fp)
        var detail = fbm[GradientNoise](11, wx, wz, fp)
        var cell = worley_noise(13, wx, wz)
        accent_sum += ridge + detail + cell.f1 + terrain_height(tparams, wx, wz)
    assert_true(accent_sum != Float32(0.0))

    # 2. Sample an arc-length parameterized road spline across the terrain.
    var control: List[Vec3f] = [
        Vec3f(-12.0, field.sample(-12.0, -8.0).height, -8.0),
        Vec3f(-4.0, field.sample(-4.0, -3.0).height, -3.0),
        Vec3f(4.0, field.sample(4.0, 3.0).height, 3.0),
        Vec3f(12.0, field.sample(12.0, 8.0).height, 8.0),
    ]
    var arc_table = List[Float32](length=16 * 4 + 1, fill=0.0)
    var road = Spline3D.over(Span(control), Span(arc_table), False).value()
    assert_true(road.length() > 25.0)
    var mid_road = road.position_at(road.length() * 0.5)

    # 3. Scatter boulders with Poisson disk sampling outside the start and goal pads.
    var lo = Vec2f(-10.0, -10.0)
    var hi = Vec2f(10.0, 10.0)
    var cap = poisson_disk_capacity(hi - lo, 3.2)
    var scatter_pts = List[Vec2f](length=cap, fill=Vec2f(0.0, 0.0))
    var scatter_scr = List[Int32](length=2 * cap, fill=0)
    var boulder_count = poisson_disk_scatter(Span(scatter_pts), Span(scatter_scr), lo, hi, 3.2, UInt64(rng.next_u32()))
    assert_true(boulder_count >= 4)

    # 4. Bake the heightfield into a NavGrid and place scattered boulders via NavObstacles.
    var cells = List[UInt32](length=SIDE * SIDE, fill=0)
    var grid = NavGrid(Span(cells), SIDE, SIDE, Vec3f(-16.0, 0.0, -16.0), 0.5)
    grid.bake_heights(Span(heights), 45.0, 0.6)
    grid.build()

    var covers = List[NavCover](length=SIDE * SIDE, fill=NavCover.empty())
    var obs_slots = List[NavObstacle](length=32, fill=NavObstacle.empty())
    var obstacles = NavObstacles(grid, Span(covers), Span(obs_slots), AGENT.radius)
    var placed = 0
    for i in range(boulder_count):
        if placed >= 12:
            break
        var p = Vec3f(scatter_pts[i].x, 0.0, scatter_pts[i].y)
        if p.distance(Vec3f(-12.0, 0.0, -8.0)) < 2.5 or p.distance(Vec3f(12.0, 0.0, 8.0)) < 2.5:
            continue
        _ = obstacles.add_obstacle_circle(grid, p, 0.75)
        placed += 1
    assert_true(placed > 0)

    # 5. Plan an obstacle-free path and walk a 4-agent NavCrowd across the terrain.
    var nodes = List[NavNode](length=SIDE * SIDE, fill=NavNode.empty())
    var scratch = NavScratch(Span(nodes))
    var turns = List[Vec3f](length=32, fill=Vec3f(0.0, 0.0, 0.0))
    var start = Vec3f(-12.0, 0.0, -8.0)
    var goal = Vec3f(12.0, 0.0, 8.0)
    var path = nav_find_path(grid, scratch, start, goal, Span(turns))
    assert_true(path.status == NavPathStatus.found and path.count >= 1)

    comptime AGENTS: Int = 4
    var pairs = List[Vec2f](length=nav_crowd_storage(AGENTS)[0], fill=Vec2f(0.0, 0.0))
    var ints = List[Int32](length=nav_crowd_storage(AGENTS)[1], fill=0)
    var waypoints = List[Vec3f](length=AGENTS * 32, fill=goal)
    var crowd = NavCrowd(Span(pairs), Span(ints), Span(waypoints), AGENTS, neighbor_range=2.5)
    for i in range(AGENTS):
        var spawn = Vec3f(-12.0 + Float32(i % 2) * 1.1, 0.0, -8.0 + Float32(i // 2) * 1.1)
        assert_equal(crowd.add(spawn, AGENT.radius, 3.0), i)
        var p = nav_find_path(grid, scratch, spawn, goal, crowd.path_storage(i))
        assert_true(p.status == NavPathStatus.found)
        crowd.follow(i, p.count)

    for _ in range(900):
        nav_crowd_step(crowd, grid, 1.0 / 60.0)
    for i in range(AGENTS):
        var dist = crowd.pos[i].distance(Vec2f(goal.x, goal.z))
        assert_true(dist < 2.2)

    print(
        "PROCGEN_NAV_TERRAIN PASS | road_len=", road.length(),
        "mid_y=", mid_road.y, "boulders=", placed, "waypoints=", path.count,
    )
