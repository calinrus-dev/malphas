"""Walkable grid on the XZ plane: obstacle rasterization, neighbor links, regions and line tests."""

from std.math import ceil, floor, isfinite
from math.vec import Vec3f

comptime NAV_MAX_SIDE: Int = 4095
comptime NAV_LINK_DX = SIMD[DType.int64, 8](1, -1, 0, 0, 1, -1, 1, -1)
comptime NAV_LINK_DZ = SIMD[DType.int64, 8](0, 0, 1, -1, 1, 1, -1, -1)
comptime _BLOCKED: UInt32 = 0xFFFFFF00
comptime _SUBCELL_BITS: Int = 10  # Line tests run in integers, 1024 units per cell.


enum NavError(Copyable, Movable, Equatable, Writable):
    case bad_grid
    case bad_agent
    case storage_too_small

    def write_to(self, mut writer: Some[Writer]):
        match self:
            case .bad_grid: writer.write("grid side, cell size or corner out of range")
            case .bad_agent: writer.write("agent or neighbor range out of range")
            case .storage_too_small: writer.write("caller storage too small")


@fieldwise_init
struct NavAgentShape(TrivialRegisterPassable):
    """Upright agent that the grid is baked for. Lower obstacles than `step_height` do not block it."""
    var radius: Float32
    var height: Float32
    var step_height: Float32


def _clip(border: Float32, side: Int) -> Int:
    return Int(min(max(border, Float32(0.0)), Float32(side)))


struct NavGrid[origin: MutOrigin](Copyable, Movable):
    """Grid over caller-owned cells, one word each: links to open neighbors in the low 8 bits, region in the high 24."""
    var cells: Span[UInt32, Self.origin]
    var columns: Int
    var rows: Int
    var min_corner: Vec3f
    var cell_size: Float32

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
        self.cells.fill(0)

    @no_inline
    def block_aabb(mut self, lo: Vec3f, hi: Vec3f, agent: NavAgentShape):
        """Blocks each cell that overlaps the box grown by the agent radius. Call `build` after the last obstacle."""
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

    def build(mut self):
        """Links open neighbors and labels each connected region with its lowest cell index."""
        for z in range(self.rows):
            for x in range(self.columns):
                var c = z * self.columns + x
                if not self.is_open(c):
                    continue
                var links = UInt32(0)
                for d in range(8):
                    var nx = x + Int(NAV_LINK_DX[d])
                    var nz = z + Int(NAV_LINK_DZ[d])
                    # A diagonal also needs both cells beside it, so a path never cuts a corner.
                    if self._open_at(nx, nz) and (d < 4 or (self._open_at(nx, z) and self._open_at(x, nz))):
                        links |= UInt32(1) << UInt32(d)
                self.cells[c] = UInt32(c) << 8 | links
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
