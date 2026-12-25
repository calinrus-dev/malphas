"""Blue-noise placement by Bridson's Poisson-disk sampling."""

from math import Vec2f
from .random import Pcg32

# Grid sides past this overflow the Int32 cell links.
comptime MAX_GRID_SIDE: Float32 = 32768.0


def _grid_side(extent: Float32, radius: Float32) -> Int:
    """Cells of diagonal `radius` along `extent`, or 0 if the count is out of range or NaN."""
    var cells = extent / (radius * Float32(0.70710678))
    return Int(cells) + 1 if radius > 1e-37 and radius <= Float32.max_finite and cells >= 0.0 and cells < MAX_GRID_SIDE else 0


def poisson_disk_capacity(size: Vec2f, radius: Float32) -> Int:
    """Upper bound of points in a rectangle, or 0 if the radius is not positive or is too small for the size."""
    return _grid_side(size.x, radius) * _grid_side(size.y, radius) if radius > 0.0 else 0


def poisson_disk_scatter(
    points: MutSpan[Vec2f, _], scratch: MutSpan[Int32, _], min_corner: Vec2f, max_corner: Vec2f,
    radius: Float32, seed: UInt64, attempts: Int = 30,
) -> Int:
    """Fills `points` with positions at least `radius` apart inside the rectangle, and returns how many.

    `scratch` needs twice `poisson_disk_capacity`; with less, or with no capacity, the result is 0. Filling
    stops early when `points` is full. The points depend only on the arguments, not on the storage.
    """
    var columns = _grid_side(max_corner.x - min_corner.x, radius)
    var rows = _grid_side(max_corner.y - min_corner.y, radius)
    var cells = poisson_disk_capacity(max_corner - min_corner, radius)
    if cells == 0 or len(points) == 0 or len(scratch) < 2 * cells:
        return 0
    var grid = scratch[:cells]  # Index of the point in each cell, plus one.
    var active = scratch[cells : 2 * cells]
    for i in range(cells):
        grid[i] = 0

    var inv_cell = 1.0 / (radius * Float32(0.70710678))
    var radius_sq = Float64(radius) * Float64(radius)
    var rng = Pcg32(seed)
    points[0] = Vec2f(
        min(rng.next_f32().fma(max_corner.x - min_corner.x, min_corner.x), max_corner.x),
        min(rng.next_f32().fma(max_corner.y - min_corner.y, min_corner.y), max_corner.y),
    )
    var count = 1
    var active_count = 1
    active[0] = 0
    grid[_cell(points[0], min_corner, inv_cell, columns, rows)] = 1

    while active_count > 0 and count < len(points):
        var slot = Int(rng.next_below(UInt32(active_count)))
        var parent = points[Int(active[slot])]
        for _ in range(attempts):
            var p = _next_in_annulus(rng, parent, radius)
            if not (p.x >= min_corner.x and p.x <= max_corner.x and p.y >= min_corner.y and p.y <= max_corner.y):
                continue
            var cell = _cell(p, min_corner, inv_cell, columns, rows)
            if grid[cell] != 0 or _has_neighbor(points, grid, p, cell, columns, rows, radius_sq):
                continue
            points[count] = p
            active[active_count] = Int32(count)
            count += 1
            active_count += 1
            grid[cell] = Int32(count)
            break
        else:
            active_count -= 1
            active[slot] = active[active_count]
    return count


def _cell(p: Vec2f, min_corner: Vec2f, inv_cell: Float32, columns: Int, rows: Int) -> Int:
    # The product can round up past the last cell for a point on the far edge.
    var column = min(Int((p.x - min_corner.x) * inv_cell), columns - 1)
    return min(Int((p.y - min_corner.y) * inv_cell), rows - 1) * columns + column


def _next_in_annulus(mut rng: Pcg32, center: Vec2f, radius: Float32) -> Vec2f:
    """Uniform point between `radius` and twice that from `center`, by rejection from the square around it."""
    while True:
        var x = rng.next_f32().fma(4.0, -2.0)
        var y = rng.next_f32().fma(4.0, -2.0)
        var d = x.fma(x, y * y)
        if d >= 1.0 and d <= 4.0:
            return Vec2f(x.fma(radius, center.x), y.fma(radius, center.y))


def _has_neighbor(
    points: Span[Vec2f, _], grid: Span[Int32, _], p: Vec2f, cell: Int, columns: Int, rows: Int, radius_sq: Float64
) -> Bool:
    var column = cell % columns
    var row = cell // columns
    for j in range(max(row - 2, 0), min(row + 3, rows)):
        for i in range(max(column - 2, 0), min(column + 3, columns)):
            var index = Int(grid[j * columns + i])
            if index != 0:
                var dx = Float64(points[index - 1].x) - Float64(p.x)
                var dy = Float64(points[index - 1].y) - Float64(p.y)
                if dx * dx + dy * dy < radius_sq:
                    return True
    return False
