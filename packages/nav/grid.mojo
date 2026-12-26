"""Walkable grid on the XZ plane: obstacle and terrain rasterization, neighbor links, regions and line tests."""

from std.math import ceil, floor, isfinite
from math.vec import TileF32, Vec2f, Vec3f
from math.xform import sincos_tile_fast

comptime NAV_MAX_SIDE: Int = 4095
comptime NAV_LINK_DX = SIMD[DType.int64, 8](1, -1, 0, 0, 1, -1, 1, -1)
comptime NAV_LINK_DZ = SIMD[DType.int64, 8](0, 0, 1, -1, 1, 1, -1, -1)
comptime _BLOCKED: UInt32 = 0xFFFFFF00
comptime _SUBCELL_BITS: Int = 10  # Line tests run in integers, 1024 units per cell.
comptime _RISE_SLACK: Float32 = 1e-3  # 1 mm, so that rounded heights do not break up a ramp or a stair at the limit.


enum NavError(Copyable, Movable, Equatable, Writable):
    case bad_grid
    case bad_agent
    case storage_too_small
    case bad_terrain
    case bad_obstacle
    case stale_obstacle
    case grid_rebuilt

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .bad_grid: writer.write("grid side, cell size or corner out of range")
            case .bad_agent: writer.write("agent or neighbor range out of range")
            case .storage_too_small: writer.write("caller storage too small")
            case .bad_terrain: writer.write("heights do not match the grid, or slope or step limit out of range")
            case .bad_obstacle: writer.write("obstacle bounds out of range")
            case .stale_obstacle: writer.write("obstacle already removed")
            case .grid_rebuilt: writer.write("grid built again after its obstacle table")


@fieldwise_init
struct NavAgentShape(TrivialRegisterPassable):
    """Upright agent that the grid is baked for. Lower obstacles than `step_height` do not block it."""
    var radius: Float32
    var height: Float32
    var step_height: Float32


def _clip(border: Float32, side: Int) -> Int:
    return Int(min(max(border, Float32(0.0)), Float32(side)))


def _rises(heights: Span[Float32, _], cell: Int, stride: Int, at: Int, side: Int) -> Vec2f:
    """Rise into `cell` and out of it along one axis. A side without ground repeats the other one."""
    var has_back = at > 0 and isfinite(heights[cell - stride])
    var has_front = at + 1 < side and isfinite(heights[cell + stride])
    var back = heights[cell] - heights[cell - stride] if has_back else Float32(0.0)
    var front = heights[cell + stride] - heights[cell] if has_front else Float32(0.0)
    return Vec2f(back if has_back else front, front if has_front else back)


def _slope(rises: Vec2f) -> Float32:
    """The gentler rise, or 0 if they differ in sign. A rise on one side only is a curb, which the step limit judges."""
    return min(abs(rises.x), abs(rises.y)) if (rises.x > 0.0) == (rises.y > 0.0) else Float32(0.0)


def _blend(a: Float32, b: Float32, t: Float32) -> Float32:
    return (b - a).fma(t, a)


struct NavGrid[origin: MutOrigin](Copyable, Movable):
    """Grid over caller-owned cells, one word each: links to open neighbors in the low 8 bits, region in the high 24.

    `revision` grows with each `build` and with each obstacle that opens or closes a cell, so an agent plans again
    when it differs from the one its path was planned on.
    """
    var cells: Span[UInt32, Self.origin]
    var columns: Int
    var rows: Int
    var min_corner: Vec3f
    var cell_size: Float32
    var revision: UInt64

    def __init__(
        out self, cells: Span[UInt32, Self.origin], columns: Int, rows: Int, min_corner: Vec3f, cell_size: Float32
    ) raises NavError:
        """Starts with every cell open. The ground lies at `min_corner.y`."""
        if (
            columns < 1 or rows < 1 or columns > NAV_MAX_SIDE or rows > NAV_MAX_SIDE
            or not (cell_size > 0.0 and isfinite(cell_size + min_corner.x + min_corner.y + min_corner.z))
        ):
            raise NavError.bad_grid
        if len(cells) < columns * rows:
            raise NavError.storage_too_small
        self.cells = cells[0 : columns * rows]
        self.columns = columns
        self.rows = rows
        self.min_corner = min_corner
        self.cell_size = cell_size
        self.revision = 0
        self.cells.fill(0)

    @no_inline
    def block_aabb(mut self, lo: Vec3f, hi: Vec3f, agent: NavAgentShape):
        """Blocks each cell that overlaps the box grown by the agent radius. Call `build` after the last obstacle.

        The height of the box counts from `min_corner.y`, on terrain too.
        """
        var ground = self.min_corner.y
        # Written so that NaN bounds return before the integer conversion.
        if not (lo.x <= hi.x and lo.z <= hi.z and lo.y < ground + agent.height and hi.y > ground + agent.step_height):
            return
        var x0 = _clip(floor((lo.x - agent.radius - self.min_corner.x) / self.cell_size), self.columns)
        var x1 = _clip(ceil((hi.x + agent.radius - self.min_corner.x) / self.cell_size), self.columns)
        var z0 = _clip(floor((lo.z - agent.radius - self.min_corner.z) / self.cell_size), self.rows)
        var z1 = _clip(ceil((hi.z + agent.radius - self.min_corner.z) / self.cell_size), self.rows)
        for z in range(z0, z1):
            self.cells[z * self.columns + x0 : z * self.columns + x1].fill(_BLOCKED)

    @no_inline
    def bake_heights(
        mut self, heights: Span[Float32, _], max_slope_deg: Float32, max_step_height: Float32
    ) raises NavError:
        """Blocks the terrain that no agent can walk on: steep cells, both sides of a cliff and holes.

        `heights` holds one sample per cell, taken at its center, in the order of the cells. NaN and infinity are holes.
        A cliff is a rise of more than `max_step_height` between two cells that share a side. That applies on a ramp
        too: one of 45 degrees rises by `cell_size` per cell. Blocking both sides keeps agents a cell away from the
        edge, at the cost of ledges narrower than three cells. Call `build` after the last obstacle, as always.
        """
        if len(heights) != len(self.cells) or not (
            0.0 <= max_slope_deg <= 90.0 and 0.0 <= max_step_height <= Float32.max_finite
        ):
            raise NavError.bad_terrain
        var sin, cos = sincos_tile_fast(TileF32(max_slope_deg * Float32(0.0174532925)))
        var max_rise = (sin[0] / cos[0]).fma(self.cell_size, _RISE_SLACK)
        for z in range(self.rows):
            for x in range(self.columns):
                var c = z * self.columns + x
                var along_x = _rises(heights, c, 1, x, self.columns)
                var along_z = _rises(heights, c, self.columns, z, self.rows)
                var step = max(max(abs(along_x.x), abs(along_x.y)), max(abs(along_z.x), abs(along_z.y)))
                var slope_x = _slope(along_x)
                var slope_z = _slope(along_z)
                var steep = slope_x.fma(slope_x, slope_z * slope_z) > max_rise * max_rise
                if steep or step > max_step_height + _RISE_SLACK or not isfinite(heights[c]):
                    self.cells[c] = _BLOCKED

    @no_inline
    def height_at(self, heights: Span[Float32, _], p: Vec3f) -> Float32:
        """Height under `p` of the terrain that `bake_heights` took, blended between cell centers.

        Positions outside the grid use its border. Beside a hole, the cell of `p` stands in for the missing samples.
        """
        var u = (p.x - self.min_corner.x) / self.cell_size - Float32(0.5)
        var v = (p.z - self.min_corner.z) / self.cell_size - Float32(0.5)
        # NaN fails the comparison and lands on the first cell.
        u = min(u, Float32(self.columns - 1)) if u > 0.0 else Float32(0.0)
        v = min(v, Float32(self.rows - 1)) if v > 0.0 else Float32(0.0)
        var x = Int(u)
        var z = Int(v)
        var right = min(x + 1, self.columns - 1)
        var below = min(z + 1, self.rows - 1)
        var h = SIMD[DType.float32, 4](
            heights[z * self.columns + x], heights[z * self.columns + right],
            heights[below * self.columns + x], heights[below * self.columns + right],
        )
        var tx = u - Float32(x)
        var tz = v - Float32(z)
        var own = h[Int(tx >= 0.5) + 2 * Int(tz >= 0.5)]
        for i in range(4):
            h[i] = h[i] if isfinite(h[i]) else own
        return _blend(_blend(h[0], h[1], tx), _blend(h[2], h[3], tx), tz)

    def build(mut self):
        """Links open neighbors and labels each connected region with its lowest cell index."""
        for z in range(self.rows):
            for x in range(self.columns):
                var c = z * self.columns + x
                if not self.is_open(c):
                    continue
                self.cells[c] = UInt32(c) << 8 | self._links(x, z)
                # Every diagonal has a two-step detour, so the cells at x - 1 and z - 1 cover all connections.
                if self._open_at(x - 1, z):
                    self._set_region(c, self._root(c - 1))
                if self._open_at(x, z - 1):
                    var a = self._root(c)
                    var b = self._root(c - self.columns)
                    self._set_region(max(a, b), min(a, b))
        for c in range(len(self.cells)):
            if self.is_open(c):
                self._set_region(c, self.region(self.region(c)))
        self.revision += 1

    def _links(self, x: Int, z: Int) -> UInt32:
        """One bit for each neighbor that an agent in the open cell can step to."""
        var links = UInt32(0)
        for d in range(8):
            var nx = x + Int(NAV_LINK_DX[d])
            var nz = z + Int(NAV_LINK_DZ[d])
            # A diagonal also needs both cells beside it, so a path never cuts a corner.
            if self._open_at(nx, nz) and (d < 4 or (self._open_at(nx, z) and self._open_at(x, nz))):
                links |= UInt32(1) << UInt32(d)
        return links

    def _relink(mut self, x0: Int, z0: Int, x1: Int, z1: Int):
        """Links the open cells in and around a rectangle again, after some cells in it opened or closed."""
        for z in range(max(z0 - 1, 0), min(z1 + 1, self.rows)):
            for x in range(max(x0 - 1, 0), min(x1 + 1, self.columns)):
                var c = z * self.columns + x
                if self.is_open(c):
                    self.cells[c] = UInt32(self.region(c)) << 8 | self._links(x, z)

    def is_open(self, cell: Int) -> Bool:
        return self.cells[cell] < _BLOCKED

    def region(self, cell: Int) -> Int:
        return Int(self.cells[cell] >> 8)

    def _open_at(self, x: Int, z: Int) -> Bool:
        return x >= 0 and z >= 0 and x < self.columns and z < self.rows and self.is_open(z * self.columns + x)

    def _set_region(mut self, cell: Int, region: Int):
        self.cells[cell] = UInt32(region) << 8 | (self.cells[cell] & 0xFF)

    def _root(mut self, cell: Int) -> Int:
        var c = cell
        while self.region(c) != c:
            self._set_region(c, self.region(self.region(c)))
            c = self.region(c)
        return c

    @no_inline
    def _locate(self, p: Vec3f) -> Tuple[Int, Int]:
        """(x, z) in subcell units, or (-1, -1) outside the grid. Inlined, a product of the caller could fuse here."""
        var scale = Float32(1 << _SUBCELL_BITS) / self.cell_size
        var x = (p.x - self.min_corner.x) * scale
        var z = (p.z - self.min_corner.z) * scale
        if not (x >= 0.0 and z >= 0.0 and x < Float32(self.columns << _SUBCELL_BITS) and z < Float32(self.rows << _SUBCELL_BITS)):
            return (-1, -1)
        return (Int(x), Int(z))

    def cell_at(self, p: Vec3f) -> Int:
        """Cell that contains `p`, or -1 outside the grid."""
        var at = self._locate(p)
        return -1 if at[0] < 0 else (at[1] >> _SUBCELL_BITS) * self.columns + (at[0] >> _SUBCELL_BITS)

    def center(self, cell: Int) -> Vec3f:
        var x = Float32(cell % self.columns) + Float32(0.5)
        var z = Float32(cell // self.columns) + Float32(0.5)
        return Vec3f(x.fma(self.cell_size, self.min_corner.x), self.min_corner.y, z.fma(self.cell_size, self.min_corner.z))

    def line_open(self, a: Vec3f, b: Vec3f) -> Bool:
        """True when the segment, with ends rounded down to 1/1024 cell, stays in open cells and cuts no corner."""
        var ax, az = self._locate(a)
        var bx, bz = self._locate(b)
        if ax < 0 or bx < 0:
            return False
        var x = ax >> _SUBCELL_BITS
        var z = az >> _SUBCELL_BITS
        var left_x = abs((bx >> _SUBCELL_BITS) - x)
        var left_z = abs((bz >> _SUBCELL_BITS) - z)
        var step_x = 1 if bx >= ax else -1
        var step_z = self.columns if bz >= az else -self.columns
        var dx = abs(bx - ax)
        var dz = abs(bz - az)
        # Distance to the next border on each axis times the length of the other axis: exact, without a division.
        var at_x = (((x + 1) << _SUBCELL_BITS) - ax if step_x > 0 else ax - (x << _SUBCELL_BITS)) * dz
        var at_z = (((z + 1) << _SUBCELL_BITS) - az if step_z > 0 else az - (z << _SUBCELL_BITS)) * dx
        var c = z * self.columns + x
        while self.is_open(c):
            if left_x == 0 and left_z == 0:
                return True
            var go_x = left_z == 0 or (left_x > 0 and at_x <= at_z)
            var go_z = left_x == 0 or (left_z > 0 and at_z <= at_x)
            if go_x and go_z and not (self.is_open(c + step_x) and self.is_open(c + step_z)):
                return False
            if go_x:
                c += step_x
                left_x -= 1
                at_x += dz << _SUBCELL_BITS
            if go_z:
                c += step_z
                left_z -= 1
                at_z += dx << _SUBCELL_BITS
        return False
