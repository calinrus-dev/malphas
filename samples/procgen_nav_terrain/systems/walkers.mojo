"""Four walkers that go from one end of the road to the other and back, around the boulders and each other."""

from math import Vec2f, Vec3f
from nav import (
    NavCrowd, NavError, NavGrid, NavNode, NavPathStatus, NavScratch, nav_crowd_step, nav_crowd_storage, nav_find_path,
)

from .terrain import AGENT, CELL, CELLS, CORNER, GOAL, MAX_TURNS, SIDE, START, Terrain

comptime WALKERS: Int = 4
comptime SPACING: Float32 = 1.2
comptime SPEED: Float32 = 3.0
comptime NEIGHBOR_RANGE: Float32 = 2.5
comptime PAIRS: Int = nav_crowd_storage(WALKERS)[0]
comptime INTS: Int = nav_crowd_storage(WALKERS)[1]


@fieldwise_init
struct Walker(TrivialRegisterPassable):
    """The component of a walker: where it stands on the ground, and its number in the crowd and among the voxels."""

    var x: Float32
    var y: Float32
    var z: Float32
    var slot: UInt32


struct Walkers(Movable):
    """The columns of a `NavCrowd`, which only borrows them, and how many times each walker has set out."""

    var pairs: Array[Vec2f, PAIRS]
    var ints: Array[Int32, INTS]
    var waypoints: Array[Vec3f, WALKERS * MAX_TURNS]
    var trips: Array[Int, WALKERS]
    var places: Array[Vec3f, WALKERS]  # On the ground
    var placed: Bool  # `step` has put everyone at the start

    def __init__(out self):
        self.pairs = Array[Vec2f, PAIRS](fill=Vec2f(0.0, 0.0))
        self.ints = Array[Int32, INTS](fill=0)
        self.waypoints = Array[Vec3f, WALKERS * MAX_TURNS](fill=START)
        self.trips = Array[Int, WALKERS](fill=0)
        self.places = Array[Vec3f, WALKERS](fill=START)
        self.placed = False

    def step(mut self, terrain: Terrain, dt: Float32) raises NavError -> UInt32:
        """Moves everyone, and returns one bit for each walker that has just come to the end of the road."""
        var cells = Array[UInt32, CELLS](fill=0)
        var grid = NavGrid(Span(cells), SIDE, SIDE, CORNER, CELL)  # It clears its cells.
        for i in range(CELLS):
            grid.cells[i] = terrain.cells[i]
        var crowd = NavCrowd(Span(self.pairs), Span(self.ints), Span(self.waypoints), WALKERS, NEIGHBOR_RANGE)
        for i in range(0 if self.placed else WALKERS):
            _ = crowd.add(_post(terrain, i, 0), AGENT.radius, SPEED)
        self.placed = True
        crowd.count = WALKERS  # The columns have those of the last tick.

        var arrived = UInt32(0)
        for i in range(WALKERS):
            var idle = not crowd.is_moving(i)
            if not idle and not crowd.needs_path(i, grid):
                continue
            if _plan(grid, crowd, i, _post(terrain, i, self.trips[i] + Int(idle))) and idle:
                arrived |= UInt32(Int(self.trips[i] > 0)) << UInt32(i)
                self.trips[i] += 1
        nav_crowd_step(crowd, grid, dt)
        for i in range(WALKERS):
            var at = Vec3f(crowd.pos[i].x, 0.0, crowd.pos[i].y)
            at.y = grid.height_at(Span(terrain.heights), at)
            self.places[i] = at
        return arrived


def _post(terrain: Terrain, walker: Int, trip: Int) -> Vec3f:
    """Where a trip ends. They stand side by side, so that no one waits for the place of another."""
    var side = (Float32(walker) - 0.5 * Float32(WALKERS - 1)) * SPACING
    return (GOAL if trip % 2 == 1 else START) + terrain.across * side


def _plan(grid: NavGrid, mut crowd: NavCrowd, walker: Int, goal: Vec3f) raises NavError -> Bool:
    """Sends a walker to `goal`. Without a way there it goes on as before."""
    var nodes = Array[NavNode, CELLS](fill=NavNode.empty())
    var scratch = NavScratch(Span(nodes))
    var here = Vec3f(crowd.pos[walker].x, 0.0, crowd.pos[walker].y)
    var path = nav_find_path(grid, scratch, here, goal, crowd.path_storage(walker))
    if path.status != NavPathStatus.found:
        return False
    crowd.follow(walker, path.count)
    return True
