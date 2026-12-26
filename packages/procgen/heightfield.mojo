"""Heightfield terrain: SIMD fill from fractal noise, and height and normal queries for grounding."""

from std.math import isfinite, sqrt
from math import TILE_WIDTH, TileF32, Vec2f, Vec3f
from .fractal import OCTAVE_SHIFT_X, OCTAVE_SHIFT_Y, FractalParams, domain_warp, fbm, ridged_fbm
from .noise import SimplexNoise
from .random import F32Lanes


@fieldwise_init
struct TerrainParams(TrivialRegisterPassable):
    """Shape of generated terrain. Heights stay within `base_height` +- `amplitude`."""

    var seed: UInt32
    var frequency: Float32
    """Noise cells per world unit."""
    var amplitude: Float32
    var base_height: Float32
    var ridge: Float32
    """Blend from rolling hills at 0 to ridged mountains at 1."""
    var warp: Float32
    """Domain warp strength in noise cells."""
    var fractal: FractalParams

    @staticmethod
    def rolling_hills(seed: UInt32) -> Self:
        return Self(seed, 0.01, 12.0, 0.0, 0.25, 0.35, FractalParams.default())


@fieldwise_init
struct HeightSample(TrivialRegisterPassable):
    var height: Float32
    var normal: Vec3f


@fieldwise_init
struct Heightfield[origin: MutOrigin](ImplicitlyCopyable, Movable):
    """Heights on a regular XZ grid, in rows along +X, over storage that the caller owns."""

    var heights: Span[Float32, Self.origin]
    var columns: Int
    var rows: Int
    var min_corner: Vec2f
    var cell_size: Float32

    @staticmethod
    def over(
        heights: Span[Float32, Self.origin], columns: Int, rows: Int, min_corner: Vec2f, cell_size: Float32
    ) -> Optional[Self]:
        """A view of `columns * rows` samples. None if there are fewer, an axis has no cell or `cell_size` <= 0."""
        if columns < 2 or rows < 2 or len(heights) // columns < rows or not (cell_size > 0.0 and cell_size <= Float32.max_finite):
            return None
        return Self(heights, columns, rows, min_corner, cell_size)

    def generate(self, params: TerrainParams):
        """Fills the grid. The height depends only on the world position.

        Chunks meet without cracks when `cell_size` is a power of two and their corners are multiples of it. Any other
        size rounds the shared positions in a different way in each chunk.
        """
        for row in range(self.rows):
            var z = TileF32(Float32(row).fma(self.cell_size, self.min_corner.y))
            for column in range(0, self.columns, TILE_WIDTH):
                var index = TileF32(Float32(column)) + TileF32(0, 1, 2, 3, 4, 5, 6, 7)
                var tile = terrain_height(params, index.fma(self.cell_size, self.min_corner.x), z)
                var at = row * self.columns + column
                for lane in range(min(TILE_WIDTH, self.columns - column)):
                    self.heights[at + lane] = tile[lane]

    def _slope(self, column: Int, row: Int) -> Vec2f:
        """Central difference at a grid sample, one-sided on the border."""
        var x0 = max(column - 1, 0)
        var x1 = min(column + 1, self.columns - 1)
        var z0 = max(row - 1, 0)
        var z1 = min(row + 1, self.rows - 1)
        var line = row * self.columns
        var rise_x = self.heights[line + x1] - self.heights[line + x0]
        var rise_z = self.heights[z1 * self.columns + column] - self.heights[z0 * self.columns + column]
        return Vec2f(rise_x / (Float32(x1 - x0) * self.cell_size), rise_z / (Float32(z1 - z0) * self.cell_size))

    def _slope_f64(self, column: Int, row: Int) -> SIMD[DType.float64, 2]:
        var x0 = max(column - 1, 0)
        var x1 = min(column + 1, self.columns - 1)
        var z0 = max(row - 1, 0)
        var z1 = min(row + 1, self.rows - 1)
        var line = row * self.columns
        var rise_x = Float64(self.heights[line + x1]) - Float64(self.heights[line + x0])
        var rise_z = Float64(self.heights[z1 * self.columns + column]) - Float64(self.heights[z0 * self.columns + column])
        var cell = Float64(self.cell_size)
        return SIMD[DType.float64, 2](rise_x / (Float64(x1 - x0) * cell), rise_z / (Float64(z1 - z0) * cell))

    def sample(self, x: Float32, z: Float32) -> HeightSample:
        """Bilinear height and unit normal at a world position. Positions outside the grid use its border.

        The normal blends central differences, so it turns continuously where the bilinear surface has creases.
        """
        var cx = _clamp_to_cells((x - self.min_corner.x) / self.cell_size, self.columns)
        var cz = _clamp_to_cells((z - self.min_corner.y) / self.cell_size, self.rows)
        var column = min(Int(cx), self.columns - 2)
        var row = min(Int(cz), self.rows - 2)
        var weights_x = SIMD[DType.float32, 2](1.0 - (cx - Float32(column)), cx - Float32(column))
        var weights_z = SIMD[DType.float32, 2](1.0 - (cz - Float32(row)), cz - Float32(row))
        var height = Float32(0.0)
        var slope_x = Float32(0.0)
        var slope_z = Float32(0.0)
        comptime for j in range(2):
            comptime for i in range(2):
                var weight = weights_x[i] * weights_z[j]
                var slope = self._slope(column + i, row + j)
                height = weight.fma(self.heights[(row + j) * self.columns + column + i], height)
                slope_x = weight.fma(slope.x, slope_x)
                slope_z = weight.fma(slope.y, slope_z)
        var len_sq = slope_x.fma(slope_x, slope_z.fma(slope_z, 1.0))
        if isfinite(slope_x) and isfinite(slope_z) and isfinite(len_sq):
            var inv = 1.0 / sqrt(len_sq)
            return HeightSample(height, Vec3f(-slope_x * inv, inv, -slope_z * inv))
        # Fall back to Float64 when tiny cell_size overflows Float32 slopes or length^2.
        var sx64 = Float64(0.0)
        var sz64 = Float64(0.0)
        comptime for j in range(2):
            comptime for i in range(2):
                var weight = Float64(weights_x[i] * weights_z[j])
                var slope = self._slope_f64(column + i, row + j)
                sx64 += weight * slope[0]
                sz64 += weight * slope[1]
        var inv64 = 1.0 / sqrt(sx64 * sx64 + sz64 * sz64 + 1.0)
        if not isfinite(inv64):
            return HeightSample(height, Vec3f(0.0, 1.0, 0.0))
        return HeightSample(height, Vec3f(Float32(-sx64 * inv64), Float32(inv64), Float32(-sz64 * inv64)))


def _clamp_to_cells(coordinate: Float32, samples: Int) -> Float32:
    # NaN fails the comparison and lands on 0, so a broken position never indexes out of the grid.
    return min(coordinate, Float32(samples - 1)) if coordinate > 0.0 else Float32(0.0)


@always_inline
def terrain_height[W: SIMDLength, //](params: TerrainParams, x: F32Lanes[W], z: F32Lanes[W]) -> F32Lanes[W]:
    """Terrain height at world positions, without a grid."""
    # The world origin is a lattice point, where simplex noise is zero for every seed.
    var u = x.fma(params.frequency, OCTAVE_SHIFT_X)
    var v = z.fma(params.frequency, OCTAVE_SHIFT_Y)
    var warped = domain_warp[SimplexNoise](params.seed, u, v, params.warp)
    var hills = fbm[SimplexNoise](params.seed, warped[0], warped[1], params.fractal)
    var ridges = ridged_fbm[SimplexNoise](params.seed, warped[0], warped[1], params.fractal).fma(2.0, -1.0)
    return (ridges - hills).fma(params.ridge, hills).fma(params.amplitude, params.base_height)
