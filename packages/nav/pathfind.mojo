"""A* over `NavGrid` links in integer costs, then string pulling with exact line tests."""

from std.bit import count_trailing_zeros
from math.vec import Vec3f
from .grid import NAV_LINK_DX, NAV_LINK_DZ, NavError, NavGrid

# 99 / 70 is sqrt(2) to 5e-5. Integer costs keep the octile heuristic consistent and ties exact.
comptime _COST_STRAIGHT: Int = 70
comptime _COST_DIAGONAL: Int = 99


enum NavPathStatus(Copyable, Movable, Equatable):
    case found
    case truncated
    case unreachable
    case start_blocked
    case goal_blocked


@fieldwise_init
struct NavPath(Copyable, Movable):
    """`count` waypoints after the start, a prefix of the path when `truncated`, and the number of cells expanded."""
    var status: NavPathStatus
    var count: Int
    var expanded: Int


@fieldwise_init
struct NavNode(TrivialRegisterPassable):
    """32 bytes: search state of cell `i` in the first four fields, entry `i` of the open heap in the others."""
    var cost: Int32
    var parent: Int32
    var heap_slot: Int32
    var query: UInt32
    var heap_key: UInt64
    var heap_cell: Int64

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0)


struct NavScratch[origin: MutOrigin](Movable):
    """Search memory over caller-owned nodes, reused by every query. It needs one node per grid cell."""
    var nodes: Span[NavNode, Self.origin]
    var query: UInt32
    var open_count: Int

    def __init__(out self, nodes: Span[NavNode, Self.origin]):
        self.nodes = nodes
        self.query = UInt32.max
        self.open_count = 0

    def _place(mut self, slot: Int, key: UInt64, cell: Int64):
        self.nodes[slot].heap_key = key
        self.nodes[slot].heap_cell = cell
        self.nodes[Int(cell)].heap_slot = Int32(slot)

    def _before(self, key: UInt64, cell: Int64, slot: Int) -> Bool:
        """Total order, so the expansion order does not depend on the heap layout."""
        var other = self.nodes[slot].heap_key
        return key < other or (key == other and cell < self.nodes[slot].heap_cell)

    def _relax(mut self, cell: Int, parent: Int, cost: Int, remaining: Int):
        """Records a cheaper way to `cell` and moves it up the heap, adding it when it is new."""
        var slot = Int(self.nodes[cell].heap_slot)
        if self.nodes[cell].query != self.query:
            slot = self.open_count
            self.open_count += 1
            self.nodes[cell].query = self.query
        self.nodes[cell].cost = Int32(cost)
        self.nodes[cell].parent = Int32(parent)
        # Among equal totals, the cell closest to the target goes first.
        var key = UInt64(cost + remaining) << 32 | UInt64(remaining)
        while slot > 0:
            var up = (slot - 1) >> 1
            if not self._before(key, Int64(cell), up):
                break
            self._place(slot, self.nodes[up].heap_key, self.nodes[up].heap_cell)
            slot = up
        self._place(slot, key, Int64(cell))

    def _pop(mut self) -> Int:
        var top = Int(self.nodes[0].heap_cell)
        self.open_count -= 1
        var key = self.nodes[self.open_count].heap_key
        var cell = self.nodes[self.open_count].heap_cell
        var slot = 0
        while 2 * slot + 1 < self.open_count:
            var child = 2 * slot + 1
            var right = self.nodes[child + 1] if child + 1 < self.open_count else self.nodes[child]
            if self._before(right.heap_key, right.heap_cell, child):
                child += 1
            if self._before(key, cell, child):
                break
            self._place(slot, self.nodes[child].heap_key, self.nodes[child].heap_cell)
            slot = child
        self._place(slot, key, cell)
        return top


def nav_find_path(
    grid: NavGrid, mut scratch: NavScratch, start: Vec3f, goal: Vec3f, waypoints: MutSpan[Vec3f, _]
) raises NavError -> NavPath:
    """Writes the turns from `start` to `goal`, ending at `goal` on the ground plane. Allocates nothing."""
    if len(scratch.nodes) < len(grid.cells):
        raise NavError.storage_too_small
    var from_cell = grid.cell_at(start)
    var to_cell = grid.cell_at(goal)
    if from_cell < 0 or not grid.is_open(from_cell):
        return NavPath(NavPathStatus.start_blocked, 0, 0)
    if to_cell < 0 or not grid.is_open(to_cell):
        return NavPath(NavPathStatus.goal_blocked, 0, 0)
    if grid.region(from_cell) != grid.region(to_cell):
        return NavPath(NavPathStatus.unreachable, 0, 0)
    var expanded = 0
    if grid.line_open(start, goal):
        scratch.nodes[from_cell].parent = Int32(to_cell)
    else:
        expanded = _search(grid, scratch, to_cell, from_cell)
        # The search ends early where obstacles cut a region, or a grid changed after its last `build`.
        if scratch.nodes[from_cell].query != scratch.query:
            return NavPath(NavPathStatus.unreachable, 0, expanded)

    # The search ran from the goal, so parents lead from the start to it and a full span keeps a usable prefix.
    var anchor = start
    var corner = start
    var cell = from_cell
    for count in range(len(waypoints)):
        while True:
            var ahead = Int(scratch.nodes[cell].parent)
            var next = grid.center(ahead) if ahead != to_cell else Vec3f(goal.x, grid.min_corner.y, goal.z)
            if not grid.line_open(anchor, next):
                break
            cell = ahead
            corner = next
            if cell == to_cell:
                waypoints[count] = corner
                return NavPath(NavPathStatus.found, count + 1, expanded)
        waypoints[count] = corner
        anchor = corner
    return NavPath(NavPathStatus.truncated, len(waypoints), expanded)


def _search(grid: NavGrid, mut scratch: NavScratch, source: Int, target: Int) -> Int:
    """Links every cell of a cheapest path from `target` back to `source`. Both lie in one region."""
    var target_x = target % grid.columns
    var target_z = target // grid.columns
    var expanded = 0
    # A new number invalidates every node of the previous query. The first query and a wrap clear them.
    scratch.open_count = 0
    scratch.query += 1
    if scratch.query == 0:
        scratch.nodes.fill(NavNode.empty())
        scratch.query = 1
    scratch._relax(source, source, 0, 0)
    while scratch.open_count > 0:
        var cell = scratch._pop()
        expanded += 1
        if cell == target:
            break
        var x = cell % grid.columns
        var z = cell // grid.columns
        var links = grid.cells[cell] & 0xFF
        while links != 0:
            var d = Int(count_trailing_zeros(links))
            links &= links - 1
            var nx = x + Int(NAV_LINK_DX[d])
            var nz = z + Int(NAV_LINK_DZ[d])
            var neighbor = nz * grid.columns + nx
            var next_cost = Int(scratch.nodes[cell].cost) + (_COST_STRAIGHT if d < 4 else _COST_DIAGONAL)
            # The heuristic is consistent, so a cell already expanded never gets cheaper.
            if scratch.nodes[neighbor].query == scratch.query and Int(scratch.nodes[neighbor].cost) <= next_cost:
                continue
            var dx = abs(nx - target_x)
            var dz = abs(nz - target_z)
            var remaining = _COST_STRAIGHT * max(dx, dz) + (_COST_DIAGONAL - _COST_STRAIGHT) * min(dx, dz)
            scratch._relax(neighbor, cell, next_cost, remaining)
    return expanded
