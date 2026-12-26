"""Obstacles that come and go on a built grid: one count per cell, behind generational handles."""

from std.math import ceil, floor, isfinite, sqrt
from math.vec import Vec2f, Vec3f
from .grid import _BLOCKED, _clip, NavError, NavGrid


@fieldwise_init
struct NavObstacleHandle(TrivialRegisterPassable, Equatable):
    """Names an obstacle of a `NavObstacles` table until its removal. A zero handle names none."""
    var _slot: UInt32
    var _generation: UInt32


@fieldwise_init
struct NavCover(TrivialRegisterPassable):
    """How many obstacles cover a cell, and the word of the static grid that returns after the last of them."""
    var count: UInt32
    var under: UInt32

    @staticmethod
    def empty() -> Self:
        return Self(0, 0)


@fieldwise_init
struct NavObstacle(TrivialRegisterPassable):
    """One slot of the table. The outline is a box grown by `radius`, in cells from the corner of the grid."""
    var center: Vec2f
    var half: Vec2f
    var radius: Float32
    var generation: UInt32  # Odd while the slot is in use.
    var next_free: UInt32

    @staticmethod
    def empty() -> Self:
        return Self(Vec2f(0.0, 0.0), Vec2f(0.0, 0.0), 0.0, 0, 0)


def _in_cells(grid: NavGrid, p: Vec3f) raises NavError -> Vec2f:
    var at = Vec2f((p.x - grid.min_corner.x) / grid.cell_size, (p.z - grid.min_corner.z) / grid.cell_size)
    if not isfinite(at.x + at.y):
        raise NavError.bad_obstacle
    return at


struct NavObstacles[covers_origin: MutOrigin, slots_origin: MutOrigin](Movable):
    """Obstacles seen from above, over caller-owned storage: one cover per grid cell and one slot per obstacle.

    Adding, moving or removing one takes time in proportion to the cells that it covers. A cell closes under the first
    obstacle and returns to the static grid after the last. Regions ignore obstacles, so a search for a goal that they
    cut off visits all it can reach before it reports `unreachable`.
    """
    var covers: Span[NavCover, Self.covers_origin]
    var slots: Span[NavObstacle, Self.slots_origin]
    var agent_radius: Float32
    var free: Int
    var revision: UInt64

    def __init__(
        out self, grid: NavGrid, covers: Span[NavCover, Self.covers_origin],
        slots: Span[NavObstacle, Self.slots_origin], agent_radius: Float32,
    ) raises NavError:
        """An empty table for `grid` after its `build`. One grid takes one table, and a new one if it is built again."""
        if len(covers) < len(grid.cells):
            raise NavError.storage_too_small
        if not 0.0 <= agent_radius <= Float32.max_finite:
            raise NavError.bad_agent
        self.covers = covers
        self.slots = slots
        self.agent_radius = agent_radius
        self.free = 0
        self.revision = grid.revision
        self.covers.fill(NavCover.empty())
        for i in range(len(slots)):
            # Generations go on, so the handles of an earlier table in the same slots stay stale.
            self.slots[i].generation += self.slots[i].generation % 2
            self.slots[i].next_free = UInt32(i + 1)

    # Not inlined: a product of the caller could fuse with the sums below and cover other cells.
    @no_inline
    def add_obstacle_aabb(mut self, mut grid: NavGrid, lo: Vec3f, hi: Vec3f) raises NavError -> NavObstacleHandle:
        """Closes each cell that overlaps the box grown by the agent radius. Only x and z count."""
        if not (lo.x <= hi.x and lo.z <= hi.z):
            raise NavError.bad_obstacle
        var half = Vec2f((hi.x - lo.x).fma(0.5, self.agent_radius), (hi.z - lo.z).fma(0.5, self.agent_radius))
        return self._add(grid, (lo + hi) * 0.5, half, 0.0)

    @no_inline
    def add_obstacle_circle(
        mut self, mut grid: NavGrid, center: Vec3f, radius: Float32
    ) raises NavError -> NavObstacleHandle:
        """Closes each cell that overlaps the circle grown by the agent radius. Only x and z count."""
        if not radius >= 0.0:
            raise NavError.bad_obstacle
        return self._add(grid, center, Vec2f(0.0, 0.0), radius + self.agent_radius)

    @no_inline
    def move_obstacle(mut self, mut grid: NavGrid, handle: NavObstacleHandle, center: Vec3f) raises NavError:
        """Puts the center of an obstacle at `center`. While it covers the same cells, `grid.revision` stays."""
        var slot = self._slot_of(grid, handle)
        var old = self.slots[slot]
        self.slots[slot].center = _in_cells(grid, center)
        # In this order, a cell under both places never opens in between.
        self._stamp(grid, self.slots[slot], closing=True)
        self._stamp(grid, old, closing=False)

    def remove_obstacle(mut self, mut grid: NavGrid, handle: NavObstacleHandle) raises NavError:
        """Opens the cells that no other obstacle covers, except those that the static grid blocks."""
        var slot = self._slot_of(grid, handle)
        self._stamp(grid, self.slots[slot], closing=False)
        self.slots[slot].generation += 1
        self.slots[slot].next_free = UInt32(self.free)
        self.free = slot

    def _add(
        mut self, mut grid: NavGrid, center: Vec3f, half: Vec2f, radius: Float32
    ) raises NavError -> NavObstacleHandle:
        if grid.revision != self.revision:
            raise NavError.grid_rebuilt
        if self.free == len(self.slots):
            raise NavError.storage_too_small
        var slot = self.free
        var generation = self.slots[slot].generation + 1
        var in_cells = Vec2f(half.x / grid.cell_size, half.y / grid.cell_size)
        var added = NavObstacle(_in_cells(grid, center), in_cells, radius / grid.cell_size, generation, 0)
        if not isfinite(added.half.x + added.half.y + added.radius):
            raise NavError.bad_obstacle
        self.free = Int(self.slots[slot].next_free)
        self.slots[slot] = added
        self._stamp(grid, added, closing=True)
        return NavObstacleHandle(UInt32(slot), generation)

    def _slot_of(self, grid: NavGrid, handle: NavObstacleHandle) raises NavError -> Int:
        if grid.revision != self.revision:
            raise NavError.grid_rebuilt
        var slot = Int(handle._slot)
        if slot >= len(self.slots) or handle._generation % 2 == 0 or self.slots[slot].generation != handle._generation:
            raise NavError.stale_obstacle
        return slot

    def _stamp(mut self, mut grid: NavGrid, obstacle: NavObstacle, *, closing: Bool):
        """Puts an obstacle on its cells or takes it off, and links the open cells in and around its bounds again."""
        var center = obstacle.center
        var half = obstacle.half
        var radius = obstacle.radius
        var z0 = _clip(floor(center.y - half.y - radius), grid.rows)
        var z1 = _clip(ceil(center.y + half.y + radius), grid.rows)
        var changed = False
        for z in range(z0, z1):
            # How far the row stays from the box sets how far the round part of the outline reaches past it.
            var gap = max(max(Float32(z) - center.y, center.y - Float32(z + 1)) - half.y, Float32(0.0))
            var reach = sqrt(max(gap.fma(-gap, radius * radius), Float32(0.0))) + half.x
            for x in range(_clip(floor(center.x - reach), grid.columns), _clip(ceil(center.x + reach), grid.columns)):
                var c = z * grid.columns + x
                ref cover = self.covers[c]
                if closing:
                    cover.count += 1
                    if cover.count > 1:
                        continue
                    cover.under = grid.cells[c]
                    grid.cells[c] = _BLOCKED
                else:
                    cover.count -= 1
                    if cover.count > 0:
                        continue
                    grid.cells[c] = cover.under
                changed |= cover.under < _BLOCKED
        if changed:
            var x0 = _clip(floor(center.x - half.x - radius), grid.columns)
            var x1 = _clip(ceil(center.x + half.x + radius), grid.columns)
            grid._relink(x0, z0, x1, z1)
            grid.revision += 1
            self.revision = grid.revision
