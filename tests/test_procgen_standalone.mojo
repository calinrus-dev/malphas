"""Standalone isolated verification test for `malphas_procgen` (depends ONLY on `math`).

The checksums are the same at every optimization level: run with -O0 and -O3.
"""

from std.collections import List
from std.math import cos, isfinite, sin, sqrt
from std.memory import bitcast
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true
from math import TILE_WIDTH, Vec2f, Vec3Tile, Vec3f
from procgen import (
    FractalParams, GradientNoise, Heightfield, NoiseBasis, Pcg32, SimplexNoise, Spline3D, TerrainParams, ValueNoise,
    domain_warp, fbm, layer_seed, poisson_disk_capacity, poisson_disk_scatter, ridged_fbm, worley_noise,
)


struct Checksum:
    """FNV-1a over the bit patterns of each lane."""

    var state: UInt64

    def __init__(out self):
        self.state = 0xCBF29CE484222325

    def add[W: SIMDLength, //](mut self, values: SIMD[DType.float32, W]):
        for lane in range(Int(W)):
            self.state = (self.state ^ UInt64(bitcast[DType.uint32](values[lane]))) * 0x100000001B3


def _random_points(mut rng: Pcg32, extent: Float32) -> Vec3Tile:
    var p = Vec3Tile(0.0, 0.0, 0.0)
    for lane in range(TILE_WIDTH):
        p.x[lane] = rng.next_f32().fma(2.0 * extent, -extent)
        p.y[lane] = rng.next_f32().fma(2.0 * extent, -extent)
        p.z[lane] = rng.next_f32().fma(2.0 * extent, -extent)
    return p


def test_pcg32_reference_sequence() raises:
    # First outputs of the reference pcg32 demo, seed 42 and stream 54.
    var rng = Pcg32(42, 54)
    var expected: List[UInt32] = [0xA15C02B7, 0x7B47F409, 0xBA1D3330, 0x83D2F293, 0xBFA4784B, 0xCBED606E]
    for i in range(len(expected)):
        assert_equal(rng.next_u32(), expected[i])
    for _ in range(1000):
        var f = rng.next_f32()
        assert_true(f >= 0.0 and f < 1.0)
        assert_true(rng.next_below(7) < 7)


def test_layer_seed() raises:
    comptime AT_COMPILE_TIME = layer_seed(0x0123456789ABCDEF, 3)
    assert_equal(layer_seed(0x0123456789ABCDEF, 3), AT_COMPILE_TIME)
    for seed in [UInt64(0), UInt64(42), UInt64(0xFFFFFFFF00000000)]:
        var seen = List[UInt32]()
        for layer in range(64):
            var here = layer_seed(seed, UInt32(layer))
            assert_false(here in seen)
            seen.append(here)
            # Each of the 64 bits of the seed counts, in every layer.
            assert_true(here != layer_seed(seed ^ (UInt64(1) << UInt64(layer)), UInt32(layer)))
            assert_true(seen[0] != layer_seed(seed ^ (UInt64(1) << UInt64(layer)), 0))


def _check_basis[N: NoiseBasis](max_slope: Float32, checksum: UInt64) raises:
    """Bounds, spread, mean, lane independence, slope limit and exact bits in 2D and 3D."""
    comptime STEP: Float32 = 1.0 / 256.0
    var rng = Pcg32(11)
    var sums = Checksum()
    var lowest = [Float32(1.0), Float32(1.0)]
    var highest = [Float32(-1.0), Float32(-1.0)]
    var mean = [Float64(0.0), Float64(0.0)]
    for _ in range(4000):
        var p = _random_points(rng, 300.0)
        var noise = [N.eval(5, p.x, p.y), N.eval(5, p.x, p.y, p.z)]
        var moved = [N.eval(5, p.x + STEP, p.y), N.eval(5, p.x, p.y, p.z + STEP)]
        assert_equal(N.eval(5, p.x[3], p.y[3]), noise[0][3])
        assert_equal(N.eval(5, p.x[3], p.y[3], p.z[3]), noise[1][3])
        for d in range(2):
            assert_true(abs(moved[d] - noise[d]).reduce_max() <= max_slope * STEP)
            lowest[d] = min(lowest[d], noise[d].reduce_min())
            highest[d] = max(highest[d], noise[d].reduce_max())
            mean[d] += Float64(noise[d].reduce_add()) / 32000.0
            sums.add(noise[d])
    for d in range(2):
        assert_true(lowest[d] >= -1.0 and lowest[d] < -0.75 and highest[d] <= 1.0 and highest[d] > 0.75)
        assert_true(abs(mean[d]) < 0.02)
    assert_equal(sums.state, checksum)


def test_noise_bases() raises:
    _check_basis[ValueNoise](4.0, 0x05CB2889DD510B49)
    _check_basis[GradientNoise](4.0, 0x7FA8F9ED29528651)
    _check_basis[SimplexNoise](8.0, 0x4A59DD9A3DC5F06B)
    assert_equal(GradientNoise.eval(9, Float32(-4.0), Float32(7.0)), Float32(0.0))
    assert_true(ValueNoise.eval(1, Float32(0.3), Float32(0.3)) != ValueNoise.eval(2, Float32(0.3), Float32(0.3)))


def test_worley_is_an_exact_distance_field() raises:
    # A true distance to a point set changes by at most the distance moved. A missed feature point breaks that.
    var rng = Pcg32(3)
    var sums = Checksum()
    for _ in range(20000):
        var p = _random_points(rng, 50.0)
        var delta = _random_points(rng, 0.05)
        var moved = sqrt(delta.x * delta.x + delta.y * delta.y) + 1e-5
        var a = worley_noise(8, p.x, p.y)
        var b = worley_noise(8, p.x + delta.x, p.y + delta.y)
        var c = worley_noise(8, p.x, p.y, p.z)
        var d = worley_noise(8, p.x + delta.x, p.y, p.z + delta.y)
        assert_true(abs(a.f1 - b.f1).le(moved).reduce_and() and abs(a.f2 - b.f2).le(moved).reduce_and())
        assert_true(abs(c.f1 - d.f1).le(moved).reduce_and() and abs(c.f2 - d.f2).le(moved).reduce_and())
        assert_true(a.f1.le(a.f2).reduce_and() and c.f1.le(c.f2).reduce_and() and a.f1.ge(0.0).reduce_and())
        sums.add(a.f1 + a.f2)
        sums.add(c.f1 + c.f2)
    assert_equal(sums.state, 0x25D36C38E517C94D)


def test_fractal_sums_and_warp() raises:
    var rng = Pcg32(21)
    var sums = Checksum()
    var params = FractalParams(6, 2.0, 0.55)
    for _ in range(2000):
        var p = _random_points(rng, 100.0)
        var smooth = fbm[SimplexNoise](4, p.x, p.y, params)
        var volume = fbm[GradientNoise](4, p.x, p.y, p.z, params)
        var ridges = ridged_fbm[SimplexNoise](4, p.x, p.y, params)
        var warped = domain_warp[ValueNoise](4, p.x, p.y, 0.5)
        assert_true(abs(smooth).reduce_max() <= 1.0 and abs(volume).reduce_max() <= 1.0)
        assert_true(ridges.reduce_min() >= 0.0 and ridges.reduce_max() <= 1.0)
        assert_true(abs(warped[0] - p.x).reduce_max() <= 0.5001 and abs(warped[1] - p.y).reduce_max() <= 0.5001)
        for values in [smooth, volume, ridges, warped[0], warped[1]]:
            sums.add(values)
    # Two octaves of opposite sign: the total amplitude is 2, not 0.
    var flipped = FractalParams(2, 2.0, -1.0)
    for _ in range(500):
        var p = _random_points(rng, 100.0)
        for values in [
            fbm[SimplexNoise](4, p.x, p.y, flipped), fbm[SimplexNoise](4, p.x, p.y, p.z, flipped),
            ridged_fbm[SimplexNoise](4, p.x, p.y, flipped),
        ]:
            assert_true(abs(values).le(1.0).reduce_and())
    # Gradient noise alone is zero on the lattice; the octave shift keeps the sum alive there.
    assert_true(fbm[GradientNoise](4, Float32(8.0), Float32(-3.0), params) != 0.0)
    assert_equal(sums.state, 0xCD28945DC3A0C234)


def test_heightfield_chunks_meet() raises:
    var params = TerrainParams.rolling_hills(77)
    # 21 columns leave a partial tile; the same positions fall on different lanes of the second chunk.
    var left = List[Float32](length=21 * 9, fill=0.0)
    var right = List[Float32](length=16 * 9, fill=0.0)
    var a = Heightfield.over(Span(left), 21, 9, Vec2f(-10.0, 4.0), 0.5).value()
    var b = Heightfield.over(Span(right), 16, 9, Vec2f(-2.5, 4.0), 0.5).value()
    a.generate(params)
    b.generate(params)
    var sums = Checksum()
    for row in range(9):
        for column in range(15, 21):
            assert_equal(a.heights[row * 21 + column], b.heights[row * 16 + column - 15])
        for column in range(21):
            var height = a.heights[row * 21 + column]
            assert_true(abs(height) <= 12.0)
            var ground = a.sample(-10.0 + 0.5 * Float32(column), 4.0 + 0.5 * Float32(row))
            assert_equal(ground.height, height)
            sums.add(ground.normal.x + ground.normal.z)
            sums.add(height)
    assert_equal(sums.state, 0xF72FD78F8439AC54)
    # Too many rows for the storage, no cell along X, and no size.
    for bad in [Vec3f(21, 10, 1), Vec3f(1, 9, 1), Vec3f(21, 9, 0)]:
        assert_false(Heightfield.over(Span(left), Int(bad.x), Int(bad.y), Vec2f(0.0, 0.0), bad.z))


def test_heightfield_grounding() raises:
    # h = 3 sin(x / 4) + z^2 / 20 has a known height and normal everywhere.
    var heights = List[Float32](length=65 * 65, fill=0.0)
    for row in range(65):
        for column in range(65):
            var x = Float32(column) * 0.25 - 8.0
            var z = Float32(row) * 0.25 - 8.0
            heights[row * 65 + column] = 3.0 * sin(x / 4.0) + z * z / 20.0
    var field = Heightfield.over(Span(heights), 65, 65, Vec2f(-8.0, -8.0), 0.25).value()
    var rng = Pcg32(2)
    for _ in range(2000):
        var x = rng.next_f32() * 15.0 - 7.5
        var z = rng.next_f32() * 15.0 - 7.5
        var expected = Vec3f(-0.75 * cos(x / 4.0), 1.0, -z / 10.0).normalized()
        var ground = field.sample(x, z)
        assert_almost_equal(ground.height, 3.0 * sin(x / 4.0) + z * z / 20.0, atol=2.5e-3)
        assert_true(ground.normal.dot(expected) > 0.99999)
        assert_almost_equal(ground.normal.length(), 1.0, atol=1e-6)
        # Crossing a cell border must not turn the normal.
        var border = Float32(Int(x * 4.0)) / 4.0
        var before = field.sample(border - 1e-4, z).normal
        assert_true((field.sample(border + 1e-4, z).normal - before).length() < 1e-3)
    var nan = Float32(0.0) / Float32(0.0)
    assert_equal(field.sample(nan, -99.0).height, heights[0])
    assert_equal(field.sample(1e30, 99.0).height, heights[65 * 65 - 1])


def test_spline_arc_length() raises:
    # Uneven spacing, where equal steps of `t` move at very different speeds.
    var path: List[Vec3f] = [
        Vec3f(0.0, 0.0, 0.0), Vec3f(1.0, 0.5, 0.0), Vec3f(9.0, 2.0, 3.0), Vec3f(10.0, 2.0, 9.0), Vec3f(2.0, 6.0, 9.5),
    ]
    var sums = Checksum()
    for looped in [False, True]:
        var table = List[Float32](length=16 * 5 + 1, fill=0.0)
        var spline = Spline3D.over(Span(path), Span(table), looped).value()
        for i in range(1, len(table)):
            assert_true(table[i] > table[i - 1])
        var segments = 5 if looped else 4
        for i in range(5):
            var at = spline.position(Float32(i) / Float32(segments))
            assert_true(at.distance(path[i]) < 1e-5)
        # Equal distances must cover equal arcs: the walked chords add up to the distance asked for.
        var step = spline.length() / 4000.0
        var walked = Float32(0.0)
        var last = spline.position_at(0.0)
        for i in range(1, 4001):
            var here = spline.position_at(Float32(i) * step)
            walked += here.distance(last)
            assert_true(abs(walked - Float32(i) * step) < 1e-3)
            assert_true(spline.tangent_at((Float32(i) - 0.5) * step).dot((here - last).normalized()) > 0.999)
            sums.add(here.x + here.y + here.z)
            last = here
        # Past the ends, open curves clamp and closed ones wrap, with no turn where the loop closes.
        var after = spline.position_at(1.0) if looped else path[4]
        var before = spline.position_at(spline.length() - 1.0) if looped else path[0]
        assert_true(spline.position_at(spline.length() + 1.0).distance(after) < 1e-4)
        assert_true(spline.position_at(-1.0).distance(before) < 1e-4)
        assert_true(not looped or spline.tangent(0.0).dot(spline.tangent(0.99999)) > 0.99999)
    assert_equal(sums.state, 0x2C156094EF1958B5)


def test_spline_degenerate_input() raises:
    var still: List[Vec3f] = [Vec3f(1.0, 2.0, 3.0), Vec3f(1.0, 2.0, 3.0)]
    var table = List[Float32](length=4, fill=0.0)
    for looped in [False, True]:
        var spline = Spline3D.over(Span(still), Span(table), looped).value()
        assert_equal(spline.length(), 0.0)
        assert_equal(spline.position_at(5.0).y, 2.0)
        assert_equal(spline.position(Float32(0.0) / Float32(0.0)).z, 3.0)
        assert_equal(spline.tangent_at(0.0).z, -1.0)
        assert_equal(spline.tangent(0.5).z, -1.0)
    assert_false(Spline3D.over(Span(still)[:1], Span(table), False))
    still[1].x = Float32(0.0) / Float32(0.0)
    assert_false(Spline3D.over(Span(still), Span(table), False))
    assert_false(Spline3D.over(Span(still), Span(table)[:1], False))


def test_poisson_disk_scatter() raises:
    var lo = Vec2f(-20.0, 5.0)
    var hi = Vec2f(12.0, 25.0)
    comptime RADIUS: Float32 = 0.9
    var cells = poisson_disk_capacity(hi - lo, RADIUS)
    var points = List[Vec2f](length=cells, fill=Vec2f(0.0, 0.0))
    var scratch = List[Int32](length=2 * cells, fill=7)
    var count = poisson_disk_scatter(Span(points), Span(scratch), lo, hi, RADIUS, 1234)
    var sums = Checksum()
    for i in range(count):
        var p = points[i]
        assert_true(p.x >= lo.x and p.x <= hi.x and p.y >= lo.y and p.y <= hi.y)
        for j in range(i):
            assert_true(p.distance(points[j]) >= RADIUS * 0.999999)
        sums.add(p.x)
        sums.add(p.y)
    # Dense enough that no gap could hold two more points side by side.
    var rng = Pcg32(6)
    for _ in range(2000):
        var q = Vec2f(rng.next_f32() * 32.0 - 20.0, rng.next_f32() * 20.0 + 5.0)
        var nearest = Float32(1e9)
        for i in range(count):
            nearest = min(nearest, q.distance(points[i]))
        assert_true(nearest < 1.5 * RADIUS)
    var few = List[Vec2f](length=10, fill=Vec2f(0.0, 0.0))
    assert_equal(poisson_disk_scatter(Span(few), Span(scratch), lo, hi, RADIUS, 1234), 10)
    assert_true(few[9].x == points[9].x and few[9].y == points[9].y)
    assert_equal(poisson_disk_scatter(Span(points), Span(scratch)[1:], lo, hi, RADIUS, 1), 0)
    var nan = Float32(0.0) / Float32(0.0)
    for radius in [Float32(0.0), Float32(-1.0), Float32(1e-30), nan]:
        assert_equal(poisson_disk_scatter(Span(points), Span(scratch), lo, hi, radius, 1), 0)
    assert_equal(poisson_disk_scatter(Span(points), Span(scratch), hi, lo, RADIUS, 1), 0)
    var inf = Float32(1.0) / Float32(0.0)
    assert_equal(poisson_disk_capacity(Vec2f(1e-38, 1e-38), Float32(1e-39)), 0)
    assert_equal(poisson_disk_scatter(Span(points), Span(scratch), Vec2f(0.0, 0.0), Vec2f(1e-38, 1e-38), Float32(1e-39), 1), 0)
    assert_equal(poisson_disk_capacity(Vec2f(1.0, 1.0), inf), 0)
    var heights = List[Float32](length=4, fill=0.0)
    assert_false(Heightfield.over(Span(heights), 2, 2, Vec2f(0.0, 0.0), inf))
    for octaves in [0, -2]:
        var zero_p = FractalParams(octaves, 2.0, 0.5)
        assert_equal(fbm[SimplexNoise](1, Float32(0.5), Float32(0.5), zero_p), Float32(0.0))
        assert_equal(fbm[SimplexNoise](1, Float32(0.5), Float32(0.5), Float32(0.5), zero_p), Float32(0.0))
        assert_equal(ridged_fbm[SimplexNoise](1, Float32(0.5), Float32(0.5), zero_p), Float32(0.0))
    assert_equal(sums.state, 0xB45F07FFD7242F7D)



def test_extreme_scatter_heightfield_and_zero_octaves() raises:
    var nan = Float32(0.0) / Float32(0.0)
    var inf = Float32(1.0) / Float32(0.0)
    var dummy_pts = List[Vec2f](length=64, fill=Vec2f(0.0, 0.0))
    var dummy_scr = List[Int32](length=128, fill=0)
    for bad_r in [Float32(1.0e-38), Float32(1.0e-37), nan, inf]:
        var sz = Vec2f(Float32(1.0e-36), Float32(1.0e-36))
        assert_equal(poisson_disk_capacity(sz, bad_r), 0)
        assert_equal(poisson_disk_scatter(Span(dummy_pts), Span(dummy_scr), Vec2f(0.0, 0.0), sz, bad_r, 1), 0)
    assert_equal(poisson_disk_scatter(Span(dummy_pts), Span(dummy_scr), Vec2f(1.0, 1.0), Vec2f(0.0, 0.0), Float32(0.5), 1), 0)

    # Tiny radii (1e-20, 1e-24) whose Float32 radius^2 is subnormal or 0.0 still enforce separation.
    for r in [Float32(1.0e-20), Float32(1.0e-24)]:
        var hi = Vec2f(r * Float32(4.0), r * Float32(4.0))
        var cap = poisson_disk_capacity(hi, r)
        assert_true(cap > 0)
        var pts = List[Vec2f](length=cap, fill=Vec2f(0.0, 0.0))
        var scr = List[Int32](length=2 * cap, fill=0)
        var n = poisson_disk_scatter(Span(pts), Span(scr), Vec2f(0.0, 0.0), hi, r, 7)
        assert_true(n > 1)
        for i in range(n):
            for j in range(i):
                var dx = Float64(pts[i].x) - Float64(pts[j].x)
                var dy = Float64(pts[i].y) - Float64(pts[j].y)
                assert_true(sqrt(dx * dx + dy * dy) >= Float64(r) * 0.99999)

    var heights = List[Float32](length=4, fill=0.0)
    heights[1] = 2.0
    for bad_cs in [nan, inf, Float32(0.0), Float32(-1.0)]:
        assert_false(Bool(Heightfield.over(Span(heights), 2, 2, Vec2f(0.0, 0.0), bad_cs)))
    var hf = Heightfield.over(Span(heights), 2, 2, Vec2f(0.0, 0.0), Float32(1.0e-38)).value()
    for query in [(Float32(0.5e-38), Float32(0.5e-38)), (nan, nan), (inf, -inf)]:
        var s = hf.sample(query[0], query[1])
        assert_true(isfinite(s.height))
        assert_true(isfinite(s.normal.x) and isfinite(s.normal.y) and isfinite(s.normal.z))
        assert_almost_equal(s.normal.dot(s.normal), Float32(1.0), atol=1e-4)

    for oct in [0, -3]:
        var fp = FractalParams(oct, 2.0, 0.5)
        assert_equal(fbm[SimplexNoise](5, Float32(0.3), Float32(0.7), fp), Float32(0.0))
        assert_equal(fbm[SimplexNoise](5, Float32(0.3), Float32(0.7), Float32(0.1), fp), Float32(0.0))
        assert_equal(ridged_fbm[SimplexNoise](5, Float32(0.3), Float32(0.7), fp), Float32(0.0))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
