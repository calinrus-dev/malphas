"""Standalone verification suite for malphas_sirius (compiles with ONLY math + sirius)."""

from std.math import sqrt
from std.memory import bitcast
from std.testing import assert_almost_equal, assert_equal, assert_true, TestSuite
from math.vec import (
    FOUR_PI,
    INV_FOUR_PI,
    Vec2f,
    Vec3f,
    clarberg_oct_decode,
    clarberg_oct_encode,
    pack_rgb9e5,
)
from sirius.light_guide import (
    COORD_MAX_18B,
    COORD_MIN_18B,
    EMA_MIN_ALPHA,
    EMA_WARMUP_SAMPLES,
    LightGuideBucket128,
    LightGuideCell,
    PathThroughput,
    fmix64,
    guide_normal_bins,
    make_spatial_guide_key,
    pack_spatial_guide_key,
    sirius_aabb_overlaps,
    sirius_cell_world_bounds,
    sirius_hash_bucket_pair,
    sirius_luminance_adaptive_ema_alpha,
    unpack_spatial_guide_key,
    verify_sirius_layouts,
)

comptime MIN_GUIDE_SAMPLES: UInt16 = 16
comptime INVALIDATION_SAMPLE_CAP: UInt16 = 4
comptime DEFENSIVE_BSDF_PROB: Float32 = 0.25


# Standalone CPU model of Sirius guide cell math (updates live in shaders/sirius_guide.slang,
# sampling in shaders/sirius_restir.slang; ema_alpha below uses floor 0.04 and warmup 32,
# while sirius_guide.slang clamps to min(warmup, 40)..40 with a 0.1 floor).


def unpack_rgb9e5(packed: UInt32) -> Vec3f:
    # 2^(e - 15 - 9), built from its exponent bits: 127 - 24 = 103.
    var scale = bitcast[DType.float32, 1](((packed >> 27) + 103) << 23)
    return Vec3f(
        Float32(packed & 0x1FF) * scale, Float32((packed >> 9) & 0x1FF) * scale, Float32((packed >> 18) & 0x1FF) * scale
    )


@always_inline
def cell_bins(cell: LightGuideCell) -> SIMD[DType.uint8, 16]:
    return bitcast[DType.uint8, 16](SIMD[DType.uint32, 4](cell.bins_r0, cell.bins_r1, cell.bins_r2, cell.bins_r3))


@always_inline
def bin_weight(cell: LightGuideCell, row: Int, col: Int) -> Int32:
    return Int32(cell_bins(cell)[row * 4 + col])


@always_inline
def row_sums(cell: LightGuideCell) -> SIMD[DType.int32, 4]:
    """Integer row sums in [4, 1020], so the CDF has no quantization bias."""
    var rows = SIMD[DType.uint32, 4](cell.bins_r0, cell.bins_r1, cell.bins_r2, cell.bins_r3)
    var sums = (rows & 0xFF) + ((rows >> 8) & 0xFF) + ((rows >> 16) & 0xFF) + (rows >> 24)
    return sums.cast[DType.int32]()


def is_valid_for_guiding(cell: LightGuideCell, key: UInt64) -> Bool:
    return cell.key == key and cell.sample_count >= MIN_GUIDE_SAMPLES


@always_inline
def eval_pdf(cell: LightGuideCell, dir: Vec3f) -> Float32:
    """Density of a direction: each of the 16 bins covers a solid angle of pi / 4."""
    var uv = clarberg_oct_encode(dir)
    var col = min(max(Int(uv.x * 4.0), 0), 3)
    var row = min(max(Int(uv.y * 4.0), 0), 3)
    return Float32(bin_weight(cell, row, col)) / Float32(row_sums(cell).reduce_add()) * (16.0 * INV_FOUR_PI)


@always_inline
def sample_direction(cell: LightGuideCell, u1: Float32, u2: Float32, mut out_pdf: Float32) -> Vec3f:
    """Picks a row, then a bin in it, then a place in the bin."""
    var sums = row_sums(cell)
    var total = Float32(sums.reduce_add())
    var row = 0
    var col = 0
    var rest_r = total * min(max(u1, Float32(0.0)), Float32(0.99999994))
    while row < 3 and rest_r >= Float32(sums[row]):
        rest_r -= Float32(sums[row])
        row += 1
    var rest_c = Float32(sums[row]) * min(max(u2, Float32(0.0)), Float32(0.99999994))
    while col < 3 and rest_c >= Float32(bin_weight(cell, row, col)):
        rest_c -= Float32(bin_weight(cell, row, col))
        col += 1
    var weight = Float32(bin_weight(cell, row, col))
    out_pdf = weight / total * (16.0 * INV_FOUR_PI)
    # The density jumps at a cell edge: stay 2^-22 inside so decode then encode keeps the cell.
    comptime INSET: Float32 = 2.384185791015625e-7
    return clarberg_oct_decode(Vec2f(
        (Float32(col) + min(max(rest_c / weight, INSET), Float32(0.99999976))) * 0.25,
        (Float32(row) + min(max(rest_r / Float32(sums[row]), INSET), Float32(0.99999976))) * 0.25,
    ))


@always_inline
def mix_pdf(guide_pdf: Float32) -> Float32:
    """Density of the defensive mixture of the guide and the uniform sphere."""
    return (Float32(1.0) - DEFENSIVE_BSDF_PROB) * guide_pdf + DEFENSIVE_BSDF_PROB * INV_FOUR_PI


@always_inline
def sample_defensive_mis(cell: LightGuideCell, u_sel: Float32, u1: Float32, u2: Float32, mut out_pdf: Float32) -> Vec3f:
    var guide_pdf: Float32 = 0.0
    var dir: Vec3f
    if u_sel < Float32(1.0) - DEFENSIVE_BSDF_PROB:
        dir = sample_direction(cell, u1, u2, guide_pdf)
    else:
        dir = clarberg_oct_decode(Vec2f(u1, u2))
        guide_pdf = eval_pdf(cell, dir)
    out_pdf = mix_pdf(guide_pdf)
    return dir


def ema_alpha(next_samples: UInt32, added_samples: UInt32 = 4) -> Float32:
    """Step of a running mean: the share of the added samples, and no less than `EMA_MIN_ALPHA`."""
    return max(Float32(added_samples) / Float32(max(next_samples, EMA_WARMUP_SAMPLES)), EMA_MIN_ALPHA)


def accumulate_ema(
    mut cell: LightGuideCell, bins: SIMD[DType.uint8, 16], radiance: Vec3f, added_samples: UInt16, frame_age: UInt16
):
    """Blends new bins and radiance into a cell. No bin goes below 1."""
    var count = min(UInt32(cell.sample_count) + UInt32(added_samples), UInt32(65535))
    var alpha = ema_alpha(count, UInt32(added_samples)) if cell.sample_count != 0 else Float32(1.0)
    var mixed = cell_bins(cell).cast[DType.float32]() * (1.0 - alpha) + max(bins, 1).cast[DType.float32]() * alpha
    var blended = (mixed + Float32(0.5)).cast[DType.int32]().clamp(1, 255).cast[DType.uint8]()
    var mean = unpack_rgb9e5(cell.radiance_rgb9e5) * (1.0 - alpha) + radiance * alpha
    cell = LightGuideCell(cell.key, UInt16(count), frame_age, blended, pack_rgb9e5(mean.x, mean.y, mean.z))


def test_sirius_layouts_and_empty_invariants() raises:
    verify_sirius_layouts()
    var empty = LightGuideCell.empty()
    assert_equal(empty.key, UInt64(0))
    assert_equal(empty.sample_count, UInt16(0))
    var rsums = row_sums(empty)
    assert_equal(rsums[0], Int32(4))
    assert_equal(rsums[1], Int32(4))
    assert_equal(rsums[2], Int32(4))
    assert_equal(rsums[3], Int32(4))

    var bucket = LightGuideBucket128.empty()
    assert_equal(bucket.slot0.key, UInt64(0))
    assert_equal(bucket.slot3.bins_r3, UInt32(0x01010101))


def test_lossless_invertible_spatial_key_and_floor() raises:
    # Exact bit-packing roundtrip across negative, zero, positive, and 18-bit boundaries
    var xs = [Int32(0), -1, 1, -42, 42, -1337, 65535, COORD_MIN_18B, COORD_MAX_18B]
    var ys = [Int32(0), -1, 1, 17, -999, 12345, -65536, COORD_MAX_18B, COORD_MIN_18B]
    var zs = [Int32(0), -1, -2, 300, -131072, 131071, 0, -1, 1]

    for i in range(len(xs)):
        var cas = UInt32(i % 8)
        var nx = UInt32((i * 3) % 8)
        var ny = UInt32((i * 5 + 1) % 8)
        var key = pack_spatial_guide_key(xs[i], ys[i], zs[i], cas, nx, ny)
        assert_equal(key & 1, UInt64(1))
        var u = unpack_spatial_guide_key(key)
        assert_equal(u[0], xs[i])
        assert_equal(u[1], ys[i])
        assert_equal(u[2], zs[i])
        assert_equal(u[3], cas)
        assert_equal(u[4], nx)
        assert_equal(u[5], ny)

    # Golden cross-language bit-layout check: ix=-1, iy=2, iz=-3, cascade=5, nx=3, ny=6
    var golden = pack_spatial_guide_key(-1, 2, -3, 5, 3, 6)
    var expected_golden = (
        (UInt64(0x3FFFF) << 46)
        | (UInt64(2) << 28)
        | (UInt64(0x3FFFD) << 10)
        | (UInt64(5) << 7)
        | (UInt64(3 | (6 << 3)) << 1)
        | 1
    )
    assert_equal(golden, expected_golden)
    var gu = unpack_spatial_guide_key(golden)
    assert_equal(gu[0], Int32(-1))
    assert_equal(gu[1], Int32(2))
    assert_equal(gu[2], Int32(-3))
    assert_equal(gu[3], UInt32(5))
    assert_equal(gu[4], UInt32(3))
    assert_equal(gu[5], UInt32(6))

    # True floor() quantization around origin: -0.01 must map to -1, NOT 0!
    var n_up = Vec3f(0.0, 1.0, 0.0)
    var k_neg = make_spatial_guide_key(Vec3f(-0.01, -0.01, -0.01), n_up, 0.5, 0)
    var k_pos = make_spatial_guide_key(Vec3f(0.01, 0.01, 0.01), n_up, 0.5, 0)
    assert_true(k_neg != k_pos)
    var un = unpack_spatial_guide_key(k_neg)
    var up = unpack_spatial_guide_key(k_pos)
    assert_equal(un[0], Int32(-1))
    assert_equal(un[1], Int32(-1))
    assert_equal(un[2], Int32(-1))
    assert_equal(up[0], Int32(0))
    assert_equal(up[1], Int32(0))
    assert_equal(up[2], Int32(0))

    # Exact negative boundary (-0.5 -> -1, -0.51 -> -2, 0.49 -> 0)
    var k_edge = make_spatial_guide_key(Vec3f(-0.5, -0.51, 0.49), Vec3f(0.0, 0.0, -1.0), 0.5, 3)
    var ue = unpack_spatial_guide_key(k_edge)
    assert_equal(ue[0], Int32(-1))
    assert_equal(ue[1], Int32(-2))
    assert_equal(ue[2], Int32(0))
    assert_equal(ue[3], UInt32(3))

    # Out-of-range coordinates clamp safely without 18-bit wraparound
    var k_clamp = make_spatial_guide_key(Vec3f(-500000.0, 500000.0, 0.0), n_up, 0.5, 7)
    var uc = unpack_spatial_guide_key(k_clamp)
    assert_equal(uc[0], COORD_MIN_18B)
    assert_equal(uc[1], COORD_MAX_18B)
    assert_equal(uc[2], Int32(0))
    assert_equal(uc[3], UInt32(7))


def test_noise_keeps_the_key_of_an_axis() raises:
    # The shader encoder has the same table in test_albedo_bench.py.
    var noise = [
        (Float32(0.0), Float32(0.0)), (Float32(1e-4), Float32(1e-4)), (Float32(-1e-4), Float32(1e-4)),
        (Float32(1e-4), Float32(-1e-4)), (Float32(-1e-4), Float32(-1e-4)), (Float32(-0.19), Float32(0.0)),
    ]
    for i in range(len(noise)):
        var a = noise[i][0]
        var b = noise[i][1]
        var normals = [
            Vec3f(1, a, b), Vec3f(-1, a, b), Vec3f(a, 1, b), Vec3f(a, -1, b), Vec3f(a, b, 1), Vec3f(a, b, -1),
            Vec3f(0.3, 1, 0), Vec3f(-0.3, 1, 0), Vec3f(-0.3, -0.3, -1),
        ]
        var expected = [74, 4, 47, 40, 44, 77, 47, 37, 0]
        for k in range(len(normals)):
            var bins = guide_normal_bins(normals[k])
            assert_equal(Int(bins[0] * 10 + bins[1]), expected[k])


def test_two_choice_hash_and_distribution() raises:
    comptime MASK: UInt32 = 16383  # 16384 buckets = 65536 cells
    var golden_key = pack_spatial_guide_key(-1, 2, -3, 5, 3, 6)
    var h = fmix64(golden_key)
    var bp = sirius_hash_bucket_pair(golden_key, MASK)
    assert_equal(bp[0], UInt32(h & 0xFFFFFFFF) & MASK)
    assert_true(bp[0] <= MASK and bp[1] <= MASK)
    assert_true(bp[0] != bp[1])

    # Degenerate single-bucket mask
    var bp0 = sirius_hash_bucket_pair(golden_key, 0)
    assert_equal(bp0[0], UInt32(0))
    assert_equal(bp0[1], UInt32(0))

    # Verify avalanche dispersion across 2048 sequential negative..positive spatial keys
    var seen = List[UInt8](capacity=16384)
    for _ in range(16384):
        seen.append(0)
    var unique_b0: Int = 0
    for ix in range(-1024, 1024):
        var k = pack_spatial_guide_key(Int32(ix), Int32(0), Int32(0), 0, 4, 4)
        var pair = sirius_hash_bucket_pair(k, MASK)
        assert_true(pair[0] != pair[1])
        if seen[Int(pair[0])] == 0:
            seen[Int(pair[0])] = 1
            unique_b0 += 1
    # Expected unique buckets out of 16384 for 2048 draws ~ 1925; require > 1750
    assert_true(unique_b0 > 1750)


@always_inline
def _bitrev32(x_in: UInt32) -> UInt32:
    var x = ((x_in & 0x55555555) << 1) | ((x_in & 0xAAAAAAAA) >> 1)
    x = ((x & 0x33333333) << 2) | ((x & 0xCCCCCCCC) >> 2)
    x = ((x & 0x0F0F0F0F) << 4) | ((x & 0xF0F0F0F0) >> 4)
    x = ((x & 0x00FF00FF) << 8) | ((x & 0xFF00FF00) >> 8)
    return (x << 16) | (x >> 16)


def test_clarberg_roundtrip_and_stratified_furnace() raises:
    var dirs = [
        Vec3f(0.3, -0.7, 0.648074).normalized(),
        Vec3f(-0.8, 0.2, -0.565685).normalized(),
        Vec3f(0.0, 0.0, 1.0),
        Vec3f(0.0, 0.0, -1.0),
        Vec3f(1.0, 0.0, 0.0),
        Vec3f(-1.0, 0.0, 0.0),
        Vec3f(0.0, 1.0, 0.0),
        Vec3f(0.0, -1.0, 0.0),
        Vec3f(-0.57735, -0.57735, -0.57735).normalized(),
    ]
    for i in range(len(dirs)):
        var d = dirs[i]
        var rt = clarberg_oct_decode(clarberg_oct_encode(d))
        assert_true(d.dot(rt) > 0.9999)

    var bins = SIMD[DType.uint8, 16](
        1, 3, 2, 1,
        4, 255, 42, 2,
        1, 18, 9, 1,
        2, 1, 190, 5,
    )
    var key = make_spatial_guide_key(Vec3f(1.2, 0.5, -3.4), Vec3f(0.0, 1.0, 0.0), 0.5, 0)
    var cell = LightGuideCell(key, 64, 1, bins, pack_rgb9e5(1.5, 0.8, 0.3))
    assert_true(is_valid_for_guiding(cell, key))

    # Gate 1A: 256x256 equal-area spherical PDF integral == 1.000000
    var pdf_int: Float64 = 0.0
    comptime N_GRID = 256
    comptime D_OMEGA = Float64(FOUR_PI) / Float64(N_GRID * N_GRID)
    for iy in range(N_GRID):
        for ix in range(N_GRID):
            var u = (Float32(ix) + 0.5) / Float32(N_GRID)
            var v = (Float32(iy) + 0.5) / Float32(N_GRID)
            var d = clarberg_oct_decode(Vec2f(u, v))
            var p = eval_pdf(cell, d)
            assert_true(p > 0.0)
            pdf_int += Float64(p) * D_OMEGA
    assert_true(abs(pdf_int - 1.0) < 1e-6)

    # Gate 1B: Stratified Hammersley Defensive-MIS White Furnace (< 0.001% relative bias!)
    # One-sample MIS mixture: p_mix(w) = 0.75 * p_guide(w) + 0.25 * (1 / 4*pi)
    comptime N_STRAT = 262144  # 2^18 exact 2D (0,2)-net strata
    var guide_acc: Float64 = 0.0
    var unif_acc: Float64 = 0.0
    for i in range(N_STRAT):
        var u1 = Float32((Float64(i) + 0.5) / Float64(N_STRAT))
        var u2 = Float32(Float64(_bitrev32(UInt32(i))) * 2.3283064365386963e-10)

        var mix_g: Float32 = 0.0
        var dg = sample_defensive_mis(cell, 0.1, u1, u2, mix_g)
        if i < 4096:
            assert_almost_equal(mix_g, mix_pdf(eval_pdf(cell, dg)), atol=1e-5)
        assert_true(mix_g > 0.0)
        guide_acc += Float64(INV_FOUR_PI) / Float64(mix_g)

        var mix_u: Float32 = 0.0
        _ = sample_defensive_mis(cell, 0.9, u1, u2, mix_u)
        assert_true(mix_u > 0.0)
        unif_acc += Float64(INV_FOUR_PI) / Float64(mix_u)
    var strat_mean = (0.75 * guide_acc + 0.25 * unif_acc) / Float64(N_STRAT)
    var strat_bias = abs(strat_mean - 1.0)
    assert_true(strat_bias < 1e-5)  # Strictly < 0.001%

    # Gate 1C: Unaligned R2 low-discrepancy Defensive-MIS White Furnace (< 0.01%)
    var r2_acc: Float64 = 0.0
    comptime N_R2 = 262144
    for i in range(N_R2):
        var fi = Float64(i)
        var u_sel = Float32((fi * 0.6180339887498949 + 0.5 / Float64(N_R2)) % 1.0)
        var u1 = Float32((fi * 0.7548776662466927 + 0.25) % 1.0)
        var u2 = Float32((fi * 0.5698402909980532 + 0.75) % 1.0)
        var mixed: Float32 = 0.0
        _ = sample_defensive_mis(cell, u_sel, u1, u2, mixed)
        r2_acc += Float64(INV_FOUR_PI) / Float64(mixed)
    var r2_bias = abs(r2_acc / Float64(N_R2) - 1.0)
    assert_true(r2_bias < 1e-4)  # Strictly < 0.01%


def test_ema_soft_invalidation_rgb9e5_and_rr_detachment() raises:
    # RGB9E5 pack/unpack roundtrip
    var hdr = Vec3f(12.5, 0.75, 0.0625)
    var unpacked = unpack_rgb9e5(pack_rgb9e5(hdr.x, hdr.y, hdr.z))
    assert_almost_equal(unpacked.x, hdr.x, atol=0.1)
    assert_almost_equal(unpacked.y, hdr.y, atol=0.05)
    assert_almost_equal(unpacked.z, hdr.z, atol=0.05)

    # Detached Russian Roulette survival probability ignores radiance magnitude
    var tp_lo = PathThroughput(Vec3f(0.1, 0.1, 0.1), Vec3f(0.6, 0.6, 0.6))
    var tp_hi = PathThroughput(Vec3f(500.0, 200.0, 50.0), Vec3f(0.6, 0.6, 0.6))
    assert_almost_equal(tp_lo.rr_survival_prob(), Float32(0.6), atol=1e-5)
    assert_almost_equal(tp_hi.rr_survival_prob(), Float32(0.6), atol=1e-5)

    # Closed-loop soft invalidation + temporal EMA re-convergence
    var key = make_spatial_guide_key(Vec3f(-1.25, 0.75, -0.1), Vec3f(0.0, 1.0, 0.0), 0.5, 0)
    var u = unpack_spatial_guide_key(key)
    var bounds = sirius_cell_world_bounds(u[0], u[1], u[2], u[3], 0.5)
    assert_true(sirius_aabb_overlaps(bounds[0], bounds[1], Vec3f(-1.6, 0.4, -0.6), Vec3f(-0.9, 1.1, 0.1)))
    assert_true(not sirius_aabb_overlaps(bounds[0], bounds[1], Vec3f(10.0, 10.0, 10.0), Vec3f(11.0, 11.0, 11.0)))

    var init_bins = SIMD[DType.uint8, 16](200)
    var cell = LightGuideCell(key, 128, 10, init_bins, pack_rgb9e5(2.0, 1.0, 0.5))
    cell.sample_count = min(cell.sample_count, INVALIDATION_SAMPLE_CAP)

    # Fast re-convergence: the step of an update of 4 samples goes from 1/8 at N <= 32 down to 0.04 at N >= 100
    assert_almost_equal(ema_alpha(8), Float32(0.125), atol=1e-6)
    assert_almost_equal(ema_alpha(64), Float32(0.0625), atol=1e-6)
    assert_almost_equal(ema_alpha(128), Float32(0.04), atol=1e-6)

    # A first update that was far off weighs less than a fifth after 24 more
    var fresh = LightGuideCell.empty()
    accumulate_ema(fresh, init_bins, Vec3f(4.0, 4.0, 4.0), 16, 1)
    assert_almost_equal(unpack_rgb9e5(fresh.radiance_rgb9e5).x, Float32(4.0), atol=0.02)
    for step in range(24):
        accumulate_ema(fresh, init_bins, Vec3f(1.0, 1.0, 1.0), 4, UInt16(2 + step))
    assert_true(unpack_rgb9e5(fresh.radiance_rgb9e5).x < Float32(1.6))

    # Luminance-adaptive EMA stays smooth in steady state and accelerates on dynamic lighting changes
    var steady_a = sirius_luminance_adaptive_ema_alpha(64, Float32(1.0), Float32(1.05))
    var toggle_a = sirius_luminance_adaptive_ema_alpha(64, Float32(0.1), Float32(2.5))
    assert_almost_equal(steady_a, Float32(0.0625), atol=1e-4)
    assert_true(toggle_a >= Float32(0.12) and toggle_a <= Float32(0.35))

    # Accumulate 3 updates of +4 samples (4 -> 16) with zero input bins: strict >= 1 floor holds!
    var zero_bins = SIMD[DType.uint8, 16](0)
    for step in range(3):
        accumulate_ema(cell, zero_bins, Vec3f(0.2, 0.4, 0.8), 4, UInt16(11 + step))
    assert_equal(cell.sample_count, MIN_GUIDE_SAMPLES)
    assert_true(is_valid_for_guiding(cell, key))
    for r in range(4):
        for c in range(4):
            assert_true(bin_weight(cell, r, c) >= 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
