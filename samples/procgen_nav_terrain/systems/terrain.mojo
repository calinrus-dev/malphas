"""The ground, its road and its boulders. Each part has its own layer of one seed, so a change to one leaves the others."""

from math import Vec2f, Vec3f
from nav import (
    NavAgentShape, NavCover, NavError, NavGrid, NavNode, NavObstacle, NavObstacles, NavPathStatus, NavScratch, nav_find_path,
)
from procgen import (
    FractalParams, GradientNoise, Heightfield, SimplexNoise, Spline3D, TerrainParams, ValueNoise, domain_warp, fbm, layer_seed,
    poisson_disk_capacity, poisson_disk_scatter, ridged_fbm, worley_noise,
)

comptime SIDE: Int = 32
comptime CELLS: Int = SIDE * SIDE
comptime CELL: Float32 = 1.0
comptime CORNER = Vec3f(-16.0, 0.0, -16.0)
comptime AGENT = NavAgentShape(radius=0.35, height=1.8, step_height=0.6)
comptime MAX_TURNS: Int = 32

# Both ends of the road.
comptime START = Vec3f(-12.0, 0.0, -8.0)
comptime GOAL = Vec3f(12.0, 0.0, 8.0)
comptime ROAD_KNOTS: Int = 4
comptime LAMPS: Int = 8
comptime LAMP_OFFSET: Float32 = 1.5
# The gate before the goal: two pillars, this far from the line z = GATE.z.
comptime GATE = Vec3f(7.5, 0.0, 8.0)
comptime GATE_HALF_WIDTH: Float32 = 4.0

comptime MAX_BOULDERS: Int = 12
comptime BOULDER_RADIUS: Float32 = 0.75
comptime BOULDER_GAP: Float32 = 4.5
comptime SCATTER_HALF: Float32 = 12.0
comptime SPOTS: Int = poisson_disk_capacity(Vec2f(2.0 * SCATTER_HALF, 2.0 * SCATTER_HALF), BOULDER_GAP)
comptime CLEARING: Float32 = 5.0  # Around both ends of the road.

comptime GROUND_LAYER: UInt32 = 0
comptime COLOR_LAYER: UInt32 = 1
comptime PATCH_LAYER: UInt32 = 2
comptime BOULDER_LAYER: UInt32 = 3

comptime GRASS = Vec3f(0.30, 0.55, 0.20)
comptime ROCK = Vec3f(0.50, 0.48, 0.45)


struct Terrain(Movable):
    """What does not change after the start. `cells` are those of a `NavGrid` with the gate and the boulders in it."""

    var heights: Array[Float32, CELLS]  # At the center of each cell
    var colors: Array[UInt32, CELLS]
    var cells: Array[UInt32, CELLS]
    var lamps: Array[Vec3f, LAMPS]
    var pillars: Array[Vec3f, 2]
    var boulders: Array[Vec3f, MAX_BOULDERS]
    var boulder_count: Int
    var across: Vec3f  # Unit vector to the right of the road where it starts

    def __init__(out self, seed: UInt64):
        self.heights = Array[Float32, CELLS](fill=0.0)
        self.colors = Array[UInt32, CELLS](fill=0)
        self.cells = Array[UInt32, CELLS](fill=0)
        self.lamps = Array[Vec3f, LAMPS](fill=START)
        self.pillars = Array[Vec3f, 2](fill=GATE)
        self.boulders = Array[Vec3f, MAX_BOULDERS](fill=START)
        self.boulder_count = 0
        self.across = Vec3f(0.0, 0.0, 1.0)
        self._raise_ground(seed)
        self._paint(seed)
        try:
            self._place_obstacles(seed)
        except error:
            print("TERRAIN error", error)

    def _raise_ground(mut self, seed: UInt64):
        """Fills the heights, and lays the road on them."""
        var first = Vec2f(CORNER.x + 0.5 * CELL, CORNER.z + 0.5 * CELL)
        var field = Heightfield.over(Span(self.heights), SIDE, SIDE, first, CELL).value()
        var shape = TerrainParams.rolling_hills(layer_seed(seed, GROUND_LAYER))
        shape.frequency = 0.03
        shape.amplitude = 1.5
        shape.base_height = 3.0
        shape.fractal = FractalParams(3, 2.0, 0.5)
        field.generate(shape)

        var knots: Array[Vec3f, ROAD_KNOTS] = [START, Vec3f(-4.0, 0.0, -3.0), Vec3f(4.0, 0.0, 3.0), GOAL]
        for i in range(ROAD_KNOTS):
            knots[i].y = field.sample(knots[i].x, knots[i].z).height
        var arc = Array[Float32, 16 * (ROAD_KNOTS - 1) + 1](fill=0.0)
        var road = Spline3D.over(Span(knots), Span(arc), False).value()
        self.across = _right_of(road.tangent(0.0))
        for i in range(LAMPS):
            var along = road.length() * (Float32(i) + 0.5) / Float32(LAMPS)
            var side = LAMP_OFFSET if i % 2 == 0 else -LAMP_OFFSET
            self.lamps[i] = road.position_at(along) + _right_of(road.tangent_at(along)) * side
        for i in range(2):
            self.pillars[i].z += GATE_HALF_WIDTH if i == 0 else -GATE_HALF_WIDTH
            self.pillars[i].y = field.sample(self.pillars[i].x, self.pillars[i].z).height

    def _paint(mut self, seed: UInt64):
        """Grass in lighter and darker patches, and bare rock along the ridges of the noise."""
        var tone = layer_seed(seed, COLOR_LAYER)
        var patches = layer_seed(seed, PATCH_LAYER)
        for i in range(CELLS):
            var x = Float32(i % SIDE) * 0.1
            var z = Float32(i // SIDE) * 0.1
            var bent = domain_warp[ValueNoise](tone, x, z, 0.5)
            var stain = fbm[GradientNoise](tone, bent[0], bent[1], FractalParams.default())
            var ridge = ridged_fbm[SimplexNoise](tone, bent[0], bent[1], FractalParams.default())
            var patch = worley_noise(patches, 2.0 * x, 2.0 * z)
            self.colors[i] = argb(ROCK if ridge > 0.7 else GRASS, 0.7 + 0.3 * stain + 0.2 * (patch.f2 - patch.f1))

    def _place_obstacles(mut self, seed: UInt64) raises NavError:
        """Puts the gate and the boulders on the grid. No boulder may shut the way from `START` to `GOAL`."""
        var grid = NavGrid(Span(self.cells), SIDE, SIDE, CORNER, CELL)
        grid.bake_heights(Span(self.heights), 45.0, AGENT.step_height)
        grid.build()
        var covers = Array[NavCover, CELLS](fill=NavCover.empty())
        var slots = Array[NavObstacle, MAX_BOULDERS + 2](fill=NavObstacle.empty())
        var obstacles = NavObstacles(grid, Span(covers), Span(slots), AGENT.radius)
        var half = Vec3f(0.5, 0.0, 0.5)
        for i in range(2):
            _ = obstacles.add_obstacle_aabb(grid, self.pillars[i] - half, self.pillars[i] + half)

        var spots = Array[Vec2f, SPOTS](fill=Vec2f(0.0, 0.0))
        var links = Array[Int32, 2 * SPOTS](fill=0)
        var found = poisson_disk_scatter(
            Span(spots), Span(links), Vec2f(-SCATTER_HALF, -SCATTER_HALF), Vec2f(SCATTER_HALF, SCATTER_HALF), BOULDER_GAP,
            UInt64(layer_seed(seed, BOULDER_LAYER)),
        )
        for i in range(found):
            if self.boulder_count == MAX_BOULDERS:
                break
            var at = Vec3f(spots[i].x, 0.0, spots[i].y)
            if at.distance(START) < CLEARING or at.distance(GOAL) < CLEARING:
                continue
            var boulder = obstacles.add_obstacle_circle(grid, at, BOULDER_RADIUS)
            if not _road_open(grid):  # A little farther out it may leave a gap.
                at = at * 1.2
                obstacles.move_obstacle(grid, boulder, at)
                if not _road_open(grid):
                    obstacles.remove_obstacle(grid, boulder)
                    continue
            at.y = grid.height_at(Span(self.heights), at)
            self.boulders[self.boulder_count] = at
            self.boulder_count += 1


def _right_of(heading: Vec3f) -> Vec3f:
    return Vec3f(-heading.z, 0.0, heading.x).normalized()


def _road_open(grid: NavGrid) raises NavError -> Bool:
    var nodes = Array[NavNode, CELLS](fill=NavNode.empty())
    var turns = Array[Vec3f, MAX_TURNS](fill=GOAL)
    var scratch = NavScratch(Span(nodes))
    return nav_find_path(grid, scratch, START, GOAL, Span(turns)).status == NavPathStatus.found


def argb(color: Vec3f, shade: Float32) -> UInt32:
    """The color of a voxel, `shade` times as bright. The top byte 255 is a matte surface."""
    var lit = color * (255.0 * min(max(shade, 0.0), 1.0))
    return UInt32(0xFF000000) | UInt32(Int(lit.x)) << 16 | UInt32(Int(lit.y)) << 8 | UInt32(Int(lit.z))
