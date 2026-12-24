"""Standalone verification suite for malphas_sirius (compiles with ONLY math + sirius)."""

from std.math import sqrt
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
from sirius.light_guide import guide_normal_bins
from sirius.sirius import (
    COORD_MAX_18B,
    COORD_MIN_18B,
    DEFENSIVE_BSDF_PROB,
    INVALIDATION_SAMPLE_CAP,
    LightGuideBucket128,
    LightGuideCell,
    MIN_GUIDE_SAMPLES,
    PathThroughput,
    SiriusGlobalsLayout,
    fmix64,
    make_spatial_guide_key,
    pack_spatial_guide_key,
    sirius_aabb_overlaps,
    sirius_cell_world_bounds,
    sirius_ema_alpha,
    sirius_hash_bucket_pair,
    sirius_luminance_adaptive_ema_alpha,
    unpack_rgb9e5,
    unpack_spatial_guide_key,
    verify_sirius_layouts,
    DenoiseMomentState,
    SiriusReservoir,
    SdfClipmapHeader,
    eval_bilateral_denoise_weight,
    pack_oct_unorm8x2,
    pack_oct_unorm16x2,
    pairwise_mis_canonical_term,
    pairwise_mis_neighbor_weight,
    reconnection_jacobian,
    reservoir_combine,
    sample_sirius_bounce_direction,
    StbnVolumeHeader,
    eval_ggx_directional_albedo,
    eval_ggx_ms_factor,
    sdf_box_signed_distance,
    sdf_clipmap_sphere_trace,
    sdf_quantize_snorm8,
    sdf_select_cascade,
    sdf_voxel_slot,
    sirius_luminance,
    unpack_oct_unorm8x2,
    unpack_oct_unorm16x2,
    verify_restir_layouts,
    verify_sdf_clipmap_layouts,
)


def test_sirius_layouts_and_empty_invariants() raises:
    verify_sirius_layouts()
    var empty = LightGuideCell.empty()
    assert_equal(empty.key, UInt64(0))
    assert_equal(empty.sample_count, UInt16(0))
    var rsums = empty.row_sums_and_total()
    assert_equal(rsums[0], Int32(4))
    assert_equal(rsums[1], Int32(4))
    assert_equal(rsums[2], Int32(4))
    assert_equal(rsums[3], Int32(4))

    var bucket = LightGuideBucket128.empty()
    assert_equal(bucket.slot0.key, UInt64(0))
    assert_equal(bucket.slot3.bins_r3, UInt32(0x01010101))

    var cfg = SiriusGlobalsLayout.default_config(65536)
    assert_equal(cfg.total_cell_count, UInt32(65536))
    assert_equal(cfg.bucket_mask, UInt32(16383))
    assert_almost_equal(cfg.base_cell_size, Float32(0.5), atol=1e-6)
    assert_almost_equal(cfg.inv_base_cell_size, Float32(2.0), atol=1e-6)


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
    assert_true(cell.is_valid_for_guiding(key))

    # Gate 1A: 256x256 equal-area spherical PDF integral == 1.000000
    var pdf_int: Float64 = 0.0
    comptime N_GRID = 256
    comptime D_OMEGA = Float64(FOUR_PI) / Float64(N_GRID * N_GRID)
    for iy in range(N_GRID):
        for ix in range(N_GRID):
            var u = (Float32(ix) + 0.5) / Float32(N_GRID)
            var v = (Float32(iy) + 0.5) / Float32(N_GRID)
            var d = clarberg_oct_decode(Vec2f(u, v))
            var p = cell.eval_pdf(d)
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
        var dg = cell.sample_defensive_mis(0.1, u1, u2, mix_g, DEFENSIVE_BSDF_PROB)
        if i < 4096:
            assert_almost_equal(mix_g, cell.eval_defensive_mis_pdf(dg, DEFENSIVE_BSDF_PROB), atol=1e-5)
        assert_true(mix_g > 0.0)
        guide_acc += Float64(INV_FOUR_PI) / Float64(mix_g)

        var mix_u: Float32 = 0.0
        _ = cell.sample_defensive_mis(0.9, u1, u2, mix_u, DEFENSIVE_BSDF_PROB)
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
        var mix_pdf: Float32 = 0.0
        _ = cell.sample_defensive_mis(u_sel, u1, u2, mix_pdf, DEFENSIVE_BSDF_PROB)
        r2_acc += Float64(INV_FOUR_PI) / Float64(mix_pdf)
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
    cell.apply_soft_invalidation(INVALIDATION_SAMPLE_CAP)
    assert_equal(cell.sample_count, INVALIDATION_SAMPLE_CAP)
    assert_true(not cell.is_valid_for_guiding(key))
    assert_equal(cell.bin_weight(0, 0), Int32(200))

    # Fast re-convergence: the step of an update of 4 samples goes from 1/8 at N <= 32 down to 0.04 at N >= 100
    assert_almost_equal(sirius_ema_alpha(8), Float32(0.125), atol=1e-6)
    assert_almost_equal(sirius_ema_alpha(64), Float32(0.0625), atol=1e-6)
    assert_almost_equal(sirius_ema_alpha(128), Float32(0.04), atol=1e-6)

    # A first update that was far off weighs less than a fifth after 24 more
    var fresh = LightGuideCell.empty()
    fresh.accumulate_ema(init_bins, Vec3f(4.0, 4.0, 4.0), 16, 1)
    assert_almost_equal(unpack_rgb9e5(fresh.radiance_rgb9e5).x, Float32(4.0), atol=0.02)
    for step in range(24):
        fresh.accumulate_ema(init_bins, Vec3f(1.0, 1.0, 1.0), 4, UInt16(2 + step))
    assert_true(unpack_rgb9e5(fresh.radiance_rgb9e5).x < Float32(1.6))

    # Luminance-adaptive EMA stays smooth in steady state and accelerates on dynamic lighting changes
    var steady_a = sirius_luminance_adaptive_ema_alpha(64, Float32(1.0), Float32(1.05))
    var toggle_a = sirius_luminance_adaptive_ema_alpha(64, Float32(0.1), Float32(2.5))
    assert_almost_equal(steady_a, Float32(0.0625), atol=1e-4)
    assert_true(toggle_a >= Float32(0.12) and toggle_a <= Float32(0.35))

    # Accumulate 3 updates of +4 samples (4 -> 16) with zero input bins: strict >= 1 floor holds!
    var zero_bins = SIMD[DType.uint8, 16](0)
    for step in range(3):
        cell.accumulate_ema(zero_bins, Vec3f(0.2, 0.4, 0.8), 4, UInt16(11 + step))
    assert_equal(cell.sample_count, MIN_GUIDE_SAMPLES)
    assert_true(cell.is_valid_for_guiding(key))
    for r in range(4):
        for c in range(4):
            assert_true(cell.bin_weight(r, c) >= 1)


@always_inline
def _lcg_u01(mut state: UInt32) -> Float32:
    state = state * 1664525 + 1013904223
    return Float32((state >> 8) & 0x00FFFFFF) * Float32(1.0 / 16777216.0)


def test_restir_unbiased_furnace_and_mse_convergence() raises:
    verify_restir_layouts()
    verify_sdf_clipmap_layouts()

    # 1. Octahedral 16:16 direction pack/unpack roundtrip
    var d_in = Vec3f(0.35, 0.72, -0.599).normalized()
    var d_rt = unpack_oct_unorm16x2(pack_oct_unorm16x2(d_in))
    assert_true(d_in.dot(d_rt) > Float32(0.9999))

    # 2. Online-Learned Sirius LightGuideCell -> Unbiased ReSTIR WRS Convergence (Bench #26)
    var key = make_spatial_guide_key(Vec3f(0.2, 0.5, -0.3), Vec3f(0.0, 1.0, 0.0), 0.5, 0)
    var cell = LightGuideCell.empty()
    cell.key = key

    # Indirect-dominant test radiance field: bright directional window/portal centered on bin (1,1)
    # Solid angle of cone cos(theta) >= 0.90 is 2*pi*(1 - 0.90) = 0.2*pi -> avg over 4*pi = 0.05
    var lobe_dir = clarberg_oct_decode(Vec2f(Float32(1.5 / 4.0), Float32(1.5 / 4.0)))
    var rng: UInt32 = 0x51A7F00D
    var gt_irrad: Float64 = 0.05 * 20.0 + 0.95 * 0.1

    # Train 32B LightGuideCell online via closed-loop bin radiance accumulation + EMA
    var hist = SIMD[DType.float32, 16](0.0)
    var counts = SIMD[DType.float32, 16](0.0)
    for _ in range(1024):
        var d_tr = clarberg_oct_decode(Vec2f(_lcg_u01(rng), _lcg_u01(rng)))
        var lv_tr = Float32(20.0) if d_tr.dot(lobe_dir) >= Float32(0.90) else Float32(0.1)
        var uv_tr = clarberg_oct_encode(d_tr)
        var col_tr = min(max(Int(uv_tr.x * Float32(4.0)), 0), 3)
        var row_tr = min(max(Int(uv_tr.y * Float32(4.0)), 0), 3)
        var bi = row_tr * 4 + col_tr
        hist[bi] += lv_tr
        counts[bi] += Float32(1.0)
    var max_avg = Float32(1e-4)
    for b in range(16):
        if counts[b] > Float32(0.0):
            hist[b] /= counts[b]
        if hist[b] > max_avg:
            max_avg = hist[b]
    var learned_bins = SIMD[DType.uint8, 16](1)
    for b in range(16):
        var q = min(max(Int(hist[b] / max_avg * Float32(255.0) + Float32(0.5)), 1), 255)
        learned_bins[b] = UInt8(q)
    cell.accumulate_ema(learned_bins, Vec3f(Float32(gt_irrad), Float32(gt_irrad), Float32(gt_irrad)), UInt16(64), UInt16(1))

    comptime N_TRIALS = 8192
    var guided_mse: Float64 = 0.0
    var unguided_mse: Float64 = 0.0
    var guided_mean: Float64 = 0.0
    var unguided_mean: Float64 = 0.0

    for _ in range(N_TRIALS):
        # Unguided 4-sample ReSTIR PT (SPEC_SIRIUS_GUIDING = 0)
        var r_off = SiriusReservoir.empty()
        for _ in range(4):
            var u1 = _lcg_u01(rng)
            var u2 = _lcg_u01(rng)
            var pdf: Float32 = 0.0
            var d = sample_sirius_bounce_direction(cell, False, 0.5, u1, u2, pdf)
            var lv = Float32(20.0) if d.dot(lobe_dir) >= Float32(0.90) else Float32(0.1)
            var rad = Vec3f(lv, lv, lv)
            _ = r_off.update(d, rad, lv, Float32(INV_FOUR_PI) / pdf, Float32(2.0), Vec3f(0.0, 1.0, 0.0), _lcg_u01(rng))
        r_off.finalize()
        var est_off = Float64(r_off.estimate_radiance().x)
        unguided_mean += est_off
        var e_off = est_off - gt_irrad
        unguided_mse += e_off * e_off

        # Guided 4-sample ReSTIR PT (SPEC_SIRIUS_GUIDING = 1, 32B LightGuideCell + Defensive MIS)
        var r_on = SiriusReservoir.empty()
        for _ in range(4):
            var um = _lcg_u01(rng)
            var u1 = _lcg_u01(rng)
            var u2 = _lcg_u01(rng)
            var pdf: Float32 = 0.0
            var d = sample_sirius_bounce_direction(cell, True, um, u1, u2, pdf)
            var lv = Float32(20.0) if d.dot(lobe_dir) >= Float32(0.90) else Float32(0.1)
            var rad = Vec3f(lv, lv, lv)
            _ = r_on.update(d, rad, lv, Float32(INV_FOUR_PI) / pdf, Float32(2.0), Vec3f(0.0, 1.0, 0.0), _lcg_u01(rng))
        r_on.finalize()
        var est_on = Float64(r_on.estimate_radiance().x)
        guided_mean += est_on
        var e_on = est_on - gt_irrad
        guided_mse += e_on * e_on

    guided_mean /= Float64(N_TRIALS)
    unguided_mean /= Float64(N_TRIALS)
    guided_mse /= Float64(N_TRIALS)
    unguided_mse /= Float64(N_TRIALS)
    var mse_ratio = unguided_mse / max(guided_mse, 1e-9)
    # Benchmark #26 Gate: >= 1.5x equal-time MSE reduction AND unbiased convergence to gt_irrad!
    assert_true(abs(guided_mean - gt_irrad) < 0.08)
    assert_true(mse_ratio >= 1.5)

    # 3. Pairwise reservoir_combine & Variance-Guided Bilateral Denoiser check
    var r_a = SiriusReservoir.empty()
    _ = r_a.update(Vec3f(0.0, 1.0, 0.0), Vec3f(2.0, 1.5, 1.0), Float32(1.5), Float32(1.0), Float32(1.5), Vec3f(0.0, 1.0, 0.0), Float32(0.1))
    r_a.finalize()
    var r_b = SiriusReservoir.empty()
    _ = r_b.update(Vec3f(0.0, 1.0, 0.0), Vec3f(2.0, 1.5, 1.0), Float32(1.5), Float32(1.0), Float32(1.5), Vec3f(0.0, 1.0, 0.0), Float32(0.1))
    r_b.finalize()
    _ = reservoir_combine(r_a, r_b, Float32(1.5), Float32(1.0), Float32(0.4))
    r_a.finalize()
    assert_equal(r_a.sample_count(), UInt32(2))
    assert_almost_equal(r_a.weight_W, Float32(1.0), atol=1e-4)

    var mom = DenoiseMomentState.empty()
    for _ in range(16):
        mom.accumulate(sirius_luminance(Vec3f(1.2, 1.0, 0.8)))
    var w_same = eval_bilateral_denoise_weight(
        Vec3f(0.0, 1.0, 0.0), Vec3f(0.0, 1.0, 0.0), Float32(4.0), Float32(4.01), Float32(1.0), Float32(1.02), mom.variance
    )
    var w_edge = eval_bilateral_denoise_weight(
        Vec3f(0.0, 1.0, 0.0), Vec3f(1.0, 0.0, 0.0), Float32(4.0), Float32(4.0), Float32(1.0), Float32(1.0), mom.variance
    )
    assert_true(w_same > Float32(0.5) and w_edge < Float32(1e-4))
    print("PASS BENCH #26 RESTIR CONVERGENCE | mse_ratio=", mse_ratio, "x guided_mean=", guided_mean, "gt=", gt_irrad)


def test_tier0_sdf_clipmap_sphere_trace() raises:
    # Small 16^3 x 3 test clipmap validating cascade selection, SNORM8 quantization, and sphere-trace hit!
    var org = Vec3f(3.0, -2.0, 5.0)
    var hdr = SdfClipmapHeader.default_at(org, Float32(0.25))
    hdr.dim = UInt32(16)
    assert_equal(sdf_select_cascade(org + Vec3f(0.5, 0.2, -0.5), hdr), 0)
    assert_equal(sdf_select_cascade(org + Vec3f(2.5, 0.0, 0.0), hdr), 1)
    assert_equal(sdf_select_cascade(org + Vec3f(5.0, 0.0, 0.0), hdr), 2)

    var n_vox = 16 * 16 * 16 * 3
    var buf = List[Int8](capacity=n_vox)
    for _ in range(n_vox):
        buf.append(Int8(127))

    var box_c = Vec3f(0.0, 0.0, -0.9)
    var box_h = Vec3f(0.45, 0.45, 0.25)
    for cas in range(3):
        var vsize = hdr.base_voxel_size * Float32(1 << cas)
        var max_d = vsize * hdr.range_voxels
        for z in range(16):
            for y in range(16):
                for x in range(16):
                    var wp = Vec3f(
                        (Float32(x) + Float32(0.5) - Float32(8.0)) * vsize,
                        (Float32(y) + Float32(0.5) - Float32(8.0)) * vsize,
                        (Float32(z) + Float32(0.5) - Float32(8.0)) * vsize,
                    )
                    var d = sdf_box_signed_distance(wp, box_c, box_h)
                    buf[sdf_voxel_slot(hdr, cas, x, y, z)] = sdf_quantize_snorm8(d, max_d)

    var vptr = Pointer[Int8, ImmAnyOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var hit_t: Float32 = 0.0
    var hit = sdf_clipmap_sphere_trace(vptr, hdr, org + Vec3f(0.0, 0.0, 0.5), Vec3f(0.0, 0.0, -1.0), Float32(0.05), Float32(6.0), hit_t)
    assert_true(hit)
    # Front face of box at z = -0.9 + 0.25 = -0.65 -> expected distance from z=0.5 is 1.15m
    assert_almost_equal(hit_t, Float32(1.15), atol=0.18)

    var miss_t: Float32 = 0.0
    var miss = sdf_clipmap_sphere_trace(vptr, hdr, org + Vec3f(0.0, 0.0, 0.5), Vec3f(0.0, 1.0, 0.0), Float32(0.05), Float32(6.0), miss_t)
    assert_true(not miss)
    _ = buf[0]


def test_reconnection_jacobian_and_pairwise_mis_invariants() raises:
    # 1. 8:8 octahedral secondary hit normal roundtrip (< 1.5 deg error)
    var n_in = Vec3f(-0.42, 0.81, 0.41).normalized()
    var n_rt = unpack_oct_unorm8x2(pack_oct_unorm8x2(n_in))
    assert_true(n_in.dot(n_rt) > Float32(0.998))

    # 2. Solid-angle reconnection Jacobian reciprocity: |J(a->b)| * |J(b->a)| == 1.0
    var xa = Vec3f(0.0, 0.0, 0.0)
    var xb = Vec3f(0.35, 0.0, -0.20)
    var xs = Vec3f(1.2, 2.4, 0.8)
    var hit_n = Vec3f(-0.3, -0.9, -0.2).normalized()
    var va = Vec3f(xs.x - xa.x, xs.y - xa.y, xs.z - xa.z)
    var da = sqrt(va.dot(va))
    var dir_a = Vec3f(va.x / da, va.y / da, va.z / da)

    var dir_b = Vec3f(0.0, 1.0, 0.0)
    var db: Float32 = 0.0
    var jac_ab = reconnection_jacobian(xa, dir_a, da, hit_n, xb, dir_b, db)
    assert_true(jac_ab > Float32(0.1) and jac_ab < Float32(5.0))

    var dir_a2 = Vec3f(0.0, 1.0, 0.0)
    var da2: Float32 = 0.0
    var jac_ba = reconnection_jacobian(xb, dir_b, db, hit_n, xa, dir_a2, da2)
    assert_almost_equal(jac_ab * jac_ba, Float32(1.0), atol=1e-4)

    # Sky miss (dist >= 90m) preserves directional Jacobian == 1.0
    var sky_dir = Vec3f(0.0, 0.0, 0.0)
    var sky_d: Float32 = 0.0
    var jac_sky = reconnection_jacobian(xa, dir_a, Float32(1e4), hit_n, xb, sky_dir, sky_d)
    assert_almost_equal(jac_sky, Float32(1.0), atol=1e-6)

    # 3. Generalized Pairwise MIS partition of unity: m_0(x) + sum_i m_i(x) == 1.0 identically
    var inv_k = Float32(0.25)
    var mc_share = Float32(20.0) * inv_k
    var tp_c = Float32(1.8)
    var m0: Float32 = 0.0
    var mi_sum: Float32 = 0.0
    var nb_ms = SIMD[DType.float32, 4](12.0, 8.0, 0.0, 16.0)
    var nb_tps = SIMD[DType.float32, 4](1.4, 2.3, 0.0, 0.9)
    var nb_jacs = SIMD[DType.float32, 4](0.85, 1.25, 0.0, 0.95)
    for i in range(4):
        if nb_ms[i] <= Float32(0.0):
            m0 += inv_k
        else:
            var tp_shift_c_to_i = nb_tps[i] / nb_jacs[i]
            m0 += pairwise_mis_canonical_term(mc_share, tp_c, nb_ms[i], tp_shift_c_to_i, inv_k)
            mi_sum += pairwise_mis_neighbor_weight(nb_ms[i], nb_tps[i], mc_share, tp_c * nb_jacs[i], inv_k)
    assert_almost_equal(m0 + mi_sum, Float32(1.0), atol=1e-5)


def test_sampling_bank_and_kulla_conty() raises:
    # Smooth surface (roughness ~ 0) conserves 100% energy; rough surface compensates energy loss monotonically.
    var e_smooth = eval_ggx_directional_albedo(Float32(1.0), Float32(0.01))
    var e_mid = eval_ggx_directional_albedo(Float32(0.5), Float32(0.5))
    var e_rough = eval_ggx_directional_albedo(Float32(0.5), Float32(1.0))
    assert_true(e_smooth > Float32(0.99))
    assert_true(e_mid > Float32(0.80) and e_mid < Float32(0.92))
    assert_true(e_rough < e_mid)
    var ms_smooth = eval_ggx_ms_factor(Float32(1.0), Float32(0.01), Float32(1.0))
    var ms_rough = eval_ggx_ms_factor(Float32(0.5), Float32(1.0), Float32(1.0))
    assert_true(ms_smooth >= Float32(1.0) and ms_smooth < Float32(1.02))
    assert_true(ms_rough > Float32(1.5) and ms_rough < Float32(3.5))

    # Validate freestanding STBN binary header parser and toroidal lookup in-memory (no host filesystem dependency)
    var buf = List[UInt8]()
    # Magic 'STBN' (LE), width=2, height=2, depth=2, channels=1
    var hdr_words = List[UInt32]()
    hdr_words.append(UInt32(0x4E425453))
    hdr_words.append(UInt32(2))
    hdr_words.append(UInt32(2))
    hdr_words.append(UInt32(2))
    hdr_words.append(UInt32(1))
    for i in range(5):
        var w = hdr_words[i]
        buf.append(UInt8(w & 0xFF))
        buf.append(UInt8((w >> 8) & 0xFF))
        buf.append(UInt8((w >> 16) & 0xFF))
        buf.append(UInt8((w >> 24) & 0xFF))
    for k in range(8):
        buf.append(UInt8(k * 32))
    var hdr = StbnVolumeHeader.parse(buf)
    assert_equal(hdr.width, 2)
    assert_equal(hdr.height, 2)
    assert_equal(hdr.depth, 2)
    assert_equal(hdr.channels, 1)
    assert_almost_equal(hdr.sample_scalar(buf, 0, 0, 0), Float32(0.0), atol=1e-6)
    assert_almost_equal(hdr.sample_scalar(buf, 1, 1, 1), Float32(7.0 * 32.0 / 255.0), atol=1e-5)
    # Toroidal wrap-around: (3, 3, 3) == (1, 1, 1) for 2x2x2
    assert_almost_equal(hdr.sample_scalar(buf, 3, 3, 3), hdr.sample_scalar(buf, 1, 1, 1), atol=1e-6)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
