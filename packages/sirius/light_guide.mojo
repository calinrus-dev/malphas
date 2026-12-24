"""Standalone Sirius RCPG (Radiance-Cached Path Guiding) core layouts and math.

Zero dependencies on engine runtime layers (imports only std.* and math.*).
Preserves the 32-byte fused LightGuideCell (4 cells = 128B LightGuideBucket128),
Clarberg equal-area 4x4 mapping, bin >= 1 floor, exact integer row sums,
lossless invertible 64-bit spatial-normal keys, and detached rr_throughput.
"""

from std.sys import size_of
from math.vec import (
    Vec2f,
    Vec3f,
    INV_FOUR_PI,
    clarberg_oct_encode,
    clarberg_oct_decode,
    pack_rgb9e5,
)

comptime BUCKET_SLOTS: Int = 4
comptime MIN_GUIDE_SAMPLES: UInt16 = 16
comptime INVALIDATION_SAMPLE_CAP: UInt16 = 4
comptime EMA_WARMUP_SAMPLES: UInt32 = 32
comptime EMA_MIN_ALPHA: Float32 = 0.04
comptime DEFENSIVE_BSDF_PROB: Float32 = 0.25
comptime DEFAULT_BASE_CELL_SIZE: Float32 = 0.5
comptime DEFAULT_CASCADE_COUNT: UInt32 = 4
comptime DEFAULT_LRU_EVICT_AGE: UInt32 = 240
comptime MAX_CASCADES: UInt32 = 8
comptime COORD_MIN_18B: Int32 = -131072
comptime COORD_MAX_18B: Int32 = 131071


@fieldwise_init
struct PathThroughput(TrivialRegisterPassable):
    """Separates radiometric path weight from reflectance throughput so Russian
    Roulette survival probabilities never cancel out the path-guiding PDF.
    """

    var radiance: Vec3f
    var rr_reflectance: Vec3f

    @always_inline
    def rr_survival_prob(self) -> Float32:
        var lum = (
            0.2126 * self.rr_reflectance.x
            + 0.7152 * self.rr_reflectance.y
            + 0.0722 * self.rr_reflectance.z
        )
        return min(max(lum, Float32(0.05)), Float32(0.95))


@always_inline
def unpack_rgb9e5(packed: UInt32) -> Vec3f:
    """Unpacks shared-exponent 32-bit RGB9E5 into linear non-negative HDR RGB."""
    if packed == 0:
        return Vec3f(0.0, 0.0, 0.0)
    var exp_bias = Int((packed >> 27) & 0x1F) - 15 - 9
    var scale: Float32 = 1.0
    if exp_bias >= 0:
        for _ in range(exp_bias):
            scale *= 2.0
    else:
        for _ in range(-exp_bias):
            scale *= 0.5
    var r = Float32(packed & 0x1FF) * scale
    var g = Float32((packed >> 9) & 0x1FF) * scale
    var b = Float32((packed >> 18) & 0x1FF) * scale
    return Vec3f(r, g, b)


@always_inline
def _floor_i32_18b(x: Float32) -> Int32:
    """True mathematical floor clamped to signed 18-bit range [-131072, 131071]."""
    if not (x == x):
        return 0
    var cx = min(max(x, Float32(COORD_MIN_18B)), Float32(COORD_MAX_18B))
    var t = Int32(cx)
    if cx < Float32(t):
        t -= 1
    return min(max(t, COORD_MIN_18B), COORD_MAX_18B)


@always_inline
def _sign_extend_18b(bits: UInt64) -> Int32:
    var raw = Int32(bits & 0x3FFFF)
    if (raw & 0x20000) != 0:
        return raw - 0x40000
    return raw


@always_inline
def pack_spatial_guide_key(
    ix: Int32,
    iy: Int32,
    iz: Int32,
    cascade: UInt32,
    nx: UInt32,
    ny: UInt32,
) -> UInt64:
    """Packs a lossless, invertible 64-bit Sirius spatial-normal hash key.

      bit  0     : 1 (occupied sentinel; 0 == empty slot)
      bits 1..6  : 3-bit nx | (3-bit ny << 3)
      bits 7..9  : 3-bit cascade (0..7)
      bits 10..27: 18-bit signed two's-complement iz
      bits 28..45: 18-bit signed two's-complement iy
      bits 46..63: 18-bit signed two's-complement ix
    """
    var c_ix = min(max(ix, COORD_MIN_18B), COORD_MAX_18B)
    var c_iy = min(max(iy, COORD_MIN_18B), COORD_MAX_18B)
    var c_iz = min(max(iz, COORD_MIN_18B), COORD_MAX_18B)
    var ux = UInt64(Int64(c_ix)) & 0x3FFFF
    var uy = UInt64(Int64(c_iy)) & 0x3FFFF
    var uz = UInt64(Int64(c_iz)) & 0x3FFFF
    var c_bits = UInt64(cascade & 0x7)
    var n_bits = UInt64((nx & 0x7) | ((ny & 0x7) << 3))
    return (
        (ux << 46)
        | (uy << 28)
        | (uz << 10)
        | (c_bits << 7)
        | (n_bits << 1)
        | 1
    )


@always_inline
def guide_normal_bins(normal: Vec3f) -> Tuple[UInt32, UInt32]:
    """Normal bins of a key. The 8 x 8 grid has its borders on the axes, so within
    11 degrees of an axis a normal counts as the axis."""
    var x = abs(normal.x)
    var y = abs(normal.y)
    var z = abs(normal.z)
    var m = max(x, max(y, z))
    var n = normal
    if m * m > Float32(0.96) * (x * x + y * y + z * z):
        n = Vec3f(
            normal.x if x == m else Float32(0.0),
            normal.y if y == m else Float32(0.0),
            normal.z if z == m else Float32(0.0),
        )
    var uv = clarberg_oct_encode(n)
    return (
        UInt32(min(max(Int(uv.x * 8.0), 0), 7)),
        UInt32(min(max(Int(uv.y * 8.0), 0), 7)),
    )


@always_inline
def make_spatial_guide_key(
    pos: Vec3f, normal: Vec3f, cell_size: Float32, cascade: UInt32
) -> UInt64:
    """Builds the exact invertible 64-bit Sirius key using true floor() quantization."""
    var inv = Float32(1.0) / max(cell_size, Float32(1e-4))
    var ix = _floor_i32_18b(pos.x * inv)
    var iy = _floor_i32_18b(pos.y * inv)
    var iz = _floor_i32_18b(pos.z * inv)
    var bins = guide_normal_bins(normal)
    return pack_spatial_guide_key(ix, iy, iz, cascade, bins[0], bins[1])


@always_inline
def unpack_spatial_guide_key(
    key: UInt64,
) -> Tuple[Int32, Int32, Int32, UInt32, UInt32, UInt32]:
    """Losslessly unpacks a 64-bit Sirius key into (ix, iy, iz, cascade, nx, ny)."""
    var nx = UInt32((key >> 1) & 0x7)
    var ny = UInt32((key >> 4) & 0x7)
    var cascade = UInt32((key >> 7) & 0x7)
    var iz = _sign_extend_18b(key >> 10)
    var iy = _sign_extend_18b(key >> 28)
    var ix = _sign_extend_18b(key >> 46)
    return (ix, iy, iz, cascade, nx, ny)


@always_inline
def fmix64(x: UInt64) -> UInt64:
    """MurmurHash3 64-bit finalizer for avalanche spatial bucket hashing."""
    var h = x
    h ^= h >> 33
    h *= 0xFF51AFD7ED558CCD
    h ^= h >> 33
    h *= 0xC4CEB9FE1A85EC53
    h ^= h >> 33
    return h


@always_inline
def sirius_hash_bucket_pair(
    key: UInt64, bucket_mask: UInt32
) -> Tuple[UInt32, UInt32]:
    """Computes a pair of distinct 2-choice hash bucket indices from a 64-bit key."""
    var h = fmix64(key)
    var b0 = UInt32(h & 0xFFFFFFFF) & bucket_mask
    var b1 = UInt32(h >> 32) & bucket_mask
    if b1 == b0 and bucket_mask != 0:
        b1 = (b0 + 1) & bucket_mask
    return (b0, b1)


@always_inline
def sirius_ema_alpha(
    next_samples: UInt32,
    added_samples: UInt32 = 4,
    warmup_samples: UInt32 = EMA_WARMUP_SAMPLES,
    min_alpha: Float32 = EMA_MIN_ALPHA,
) -> Float32:
    """Step of a running mean, the share of the k added samples: max(k / max(N, warmup), min_alpha)."""
    return max(Float32(added_samples) / Float32(max(next_samples, warmup_samples)), min_alpha)


@always_inline
def sirius_luminance_adaptive_ema_alpha(
    next_samples: UInt32,
    prev_lum: Float32,
    new_lum: Float32,
    warmup_samples: UInt32 = EMA_WARMUP_SAMPLES,
    min_alpha: Float32 = EMA_MIN_ALPHA,
) -> Float32:
    """Luminance-reactive EMA step (matches shaders/sirius_guide.slang): smooth in steady state, fast on light toggles."""
    var base_a = sirius_ema_alpha(next_samples, 4, warmup_samples, min_alpha)
    var rel_diff = abs(new_lum - prev_lum) / max(max(prev_lum, new_lum), Float32(0.1))
    var t = min(max((rel_diff - Float32(0.35)) * Float32(0.6), Float32(0.0)), Float32(1.0))
    return min(max(base_a + t * Float32(0.25), min_alpha), Float32(0.35))


@always_inline
def sirius_cell_world_bounds(
    ix: Int32,
    iy: Int32,
    iz: Int32,
    cascade: UInt32,
    base_cell_size: Float32,
) -> Tuple[Vec3f, Vec3f]:
    """Reconstructs world-space cell AABB [min_p, max_p] from unpacked key coordinates."""
    var scale = Float32(UInt32(1) << (cascade & 0x7))
    var csize = max(base_cell_size, Float32(1e-4)) * scale
    var mn = Vec3f(Float32(ix) * csize, Float32(iy) * csize, Float32(iz) * csize)
    var mx = Vec3f(mn.x + csize, mn.y + csize, mn.z + csize)
    return (mn, mx)


@always_inline
def sirius_aabb_overlaps(
    a_min: Vec3f, a_max: Vec3f, b_min: Vec3f, b_max: Vec3f
) -> Bool:
    return (
        a_min.x <= b_max.x
        and a_max.x >= b_min.x
        and a_min.y <= b_max.y
        and a_max.y >= b_min.y
        and a_min.z <= b_max.z
        and a_max.z >= b_min.z
    )


@fieldwise_init
struct LightGuideCell(TrivialRegisterPassable):
    """32-byte fused World Cache + 4x4 Clarberg Equal-Area Light Guide cell.
    4 cells form one 128-byte spatial hash bucket (1 GPU L2 sector).
    Packed as 4 x UInt32 rows (little-endian uint8x16 at exact offset 12) to
    avoid 16-byte SIMD alignment padding and match the 32-byte C ABI cell layout.
    """

    var key: UInt64
    var sample_count: UInt16
    var frame_age: UInt16
    var bins_r0: UInt32
    var bins_r1: UInt32
    var bins_r2: UInt32
    var bins_r3: UInt32
    var radiance_rgb9e5: UInt32

    @always_inline
    def __init__(
        out self,
        key: UInt64,
        sample_count: UInt16,
        frame_age: UInt16,
        bins: SIMD[DType.uint8, 16],
        radiance_rgb9e5: UInt32,
    ):
        self.key = key
        self.sample_count = sample_count
        self.frame_age = frame_age
        self.bins_r0 = (
            UInt32(bins[0])
            | (UInt32(bins[1]) << 8)
            | (UInt32(bins[2]) << 16)
            | (UInt32(bins[3]) << 24)
        )
        self.bins_r1 = (
            UInt32(bins[4])
            | (UInt32(bins[5]) << 8)
            | (UInt32(bins[6]) << 16)
            | (UInt32(bins[7]) << 24)
        )
        self.bins_r2 = (
            UInt32(bins[8])
            | (UInt32(bins[9]) << 8)
            | (UInt32(bins[10]) << 16)
            | (UInt32(bins[11]) << 24)
        )
        self.bins_r3 = (
            UInt32(bins[12])
            | (UInt32(bins[13]) << 8)
            | (UInt32(bins[14]) << 16)
            | (UInt32(bins[15]) << 24)
        )
        self.radiance_rgb9e5 = radiance_rgb9e5

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0x01010101, 0x01010101, 0x01010101, 0x01010101, 0)

    @always_inline
    def is_valid_for_guiding(self, expected_key: UInt64) -> Bool:
        return self.key == expected_key and self.sample_count >= MIN_GUIDE_SAMPLES

    @always_inline
    def row_word(self, row: Int) -> UInt32:
        if row == 0:
            return self.bins_r0
        if row == 1:
            return self.bins_r1
        if row == 2:
            return self.bins_r2
        return self.bins_r3

    @always_inline
    def bin_weight(self, row: Int, col: Int) -> Int32:
        var w = self.row_word(row)
        return Int32((w >> UInt32(col * 8)) & 0xFF)

    @staticmethod
    @always_inline
    def _sum_u8x4(word: UInt32) -> Int32:
        return (
            Int32(word & 0xFF)
            + Int32((word >> 8) & 0xFF)
            + Int32((word >> 16) & 0xFF)
            + Int32((word >> 24) & 0xFF)
        )

    @always_inline
    def row_sums_and_total(self) -> SIMD[DType.int32, 4]:
        """Exact integer row sums in [4, 1020]; zero 8-bit CDF quantization bias."""
        return SIMD[DType.int32, 4](
            Self._sum_u8x4(self.bins_r0),
            Self._sum_u8x4(self.bins_r1),
            Self._sum_u8x4(self.bins_r2),
            Self._sum_u8x4(self.bins_r3),
        )

    @always_inline
    def eval_pdf(self, world_dir: Vec3f) -> Float32:
        """Exact piecewise-constant spherical PDF over Clarberg equal-area bins.
        Each of the 16 bins subtends solid angle 4*pi / 16 = pi / 4:
          pdf(w) = (bin_weight / total_sum) * (16 / (4 * pi))
        Guarantees integral_{S^2} pdf(w) dw == 1.000000 identically.
        """
        var uv = clarberg_oct_encode(world_dir)
        var col = min(max(Int(uv.x * 4.0), 0), 3)
        var row = min(max(Int(uv.y * 4.0), 0), 3)
        var rsums = self.row_sums_and_total()
        var total = rsums[0] + rsums[1] + rsums[2] + rsums[3]
        var w = self.bin_weight(row, col)
        return (Float32(w) / Float32(total)) * (16.0 * INV_FOUR_PI)

    @always_inline
    def sample_direction(
        self, u1: Float32, u2: Float32, mut out_pdf: Float32
    ) -> Vec3f:
        """Importance-samples a world-space direction with 0.0000% discrete CDF bias."""
        var rsums = self.row_sums_and_total()
        var total = rsums[0] + rsums[1] + rsums[2] + rsums[3]

        var target_r = Float32(total) * min(
            max(u1, Float32(0.0)), Float32(0.99999994)
        )
        var acc_r: Int32 = 0
        var row: Int = 3
        var rem_r: Float32 = 0.0
        for r in range(4):
            var next_acc = acc_r + rsums[r]
            if target_r < Float32(next_acc) or r == 3:
                row = r
                rem_r = (target_r - Float32(acc_r)) / Float32(rsums[r])
                break
            acc_r = next_acc

        var row_total = rsums[row]
        var target_c = Float32(row_total) * min(
            max(u2, Float32(0.0)), Float32(0.99999994)
        )
        var acc_c: Int32 = 0
        var col: Int = 3
        var rem_c: Float32 = 0.0
        for c in range(4):
            var w_c = self.bin_weight(row, c)
            var next_c = acc_c + w_c
            if target_c < Float32(next_c) or c == 3:
                col = c
                rem_c = (target_c - Float32(acc_c)) / Float32(w_c)
                break
            acc_c = next_c

        var chosen_w = self.bin_weight(row, col)
        out_pdf = (Float32(chosen_w) / Float32(total)) * (16.0 * INV_FOUR_PI)

        # The PDF jumps at a cell edge: stay 2^-22 inside so decode then encode keeps the cell.
        var uv = Vec2f(
            (Float32(col) + min(max(rem_c, Float32(2.384185791015625e-7)), Float32(0.99999976))) * 0.25,
            (Float32(row) + min(max(rem_r, Float32(2.384185791015625e-7)), Float32(0.99999976))) * 0.25,
        )
        return clarberg_oct_decode(uv)

    @always_inline
    def eval_defensive_mis_pdf(
        self, world_dir: Vec3f, alpha_bsdf: Float32 = DEFENSIVE_BSDF_PROB
    ) -> Float32:
        var guide_p = self.eval_pdf(world_dir)
        return (Float32(1.0) - alpha_bsdf) * guide_p + alpha_bsdf * INV_FOUR_PI

    @always_inline
    def sample_defensive_mis(
        self,
        u_sel: Float32,
        u1: Float32,
        u2: Float32,
        mut out_mix_pdf: Float32,
        alpha_bsdf: Float32 = DEFENSIVE_BSDF_PROB,
    ) -> Vec3f:
        """One-sample defensive MIS mixture: (1 - alpha) * p_guide + alpha / (4*pi)."""
        var p_guide: Float32 = 0.0
        var dir: Vec3f
        if u_sel < (Float32(1.0) - alpha_bsdf):
            dir = self.sample_direction(u1, u2, p_guide)
        else:
            dir = clarberg_oct_decode(Vec2f(u1, u2))
            p_guide = self.eval_pdf(dir)
        out_mix_pdf = (
            (Float32(1.0) - alpha_bsdf) * p_guide + alpha_bsdf * INV_FOUR_PI
        )
        return dir

    @always_inline
    def apply_soft_invalidation(
        mut self, sample_cap: UInt16 = INVALIDATION_SAMPLE_CAP
    ):
        """Soft-decays sample_count on dirty AABB overlap for rapid popping-free re-convergence."""
        if self.sample_count > sample_cap:
            self.sample_count = sample_cap

    @always_inline
    def accumulate_ema(
        mut self,
        target_bins: SIMD[DType.uint8, 16],
        target_radiance: Vec3f,
        added_samples: UInt16,
        frame_age: UInt16,
        warmup_samples: UInt32 = EMA_WARMUP_SAMPLES,
        min_alpha: Float32 = EMA_MIN_ALPHA,
    ):
        """Updates cell weights and fused radiance via temporal EMA preserving bin >= 1 floor."""
        var next_n = min(
            UInt32(self.sample_count) + UInt32(added_samples), UInt32(65535)
        )
        var alpha = Float32(1.0)
        if self.sample_count != 0:
            alpha = sirius_ema_alpha(next_n, UInt32(added_samples), warmup_samples, min_alpha)
        var inv_a = Float32(1.0) - alpha

        var blended = SIMD[DType.uint8, 16](1)
        for r in range(4):
            for c in range(4):
                var idx = r * 4 + c
                var prev_w = Float32(self.bin_weight(r, c))
                var new_w = Float32(max(target_bins[idx], UInt8(1)))
                var mix_w = prev_w * inv_a + new_w * alpha
                var q = min(max(Int(mix_w + Float32(0.5)), 1), 255)
                blended[idx] = UInt8(q)

        var prev_rad = unpack_rgb9e5(self.radiance_rgb9e5)
        var mix_rad = Vec3f(
            prev_rad.x * inv_a + target_radiance.x * alpha,
            prev_rad.y * inv_a + target_radiance.y * alpha,
            prev_rad.z * inv_a + target_radiance.z * alpha,
        )
        self = LightGuideCell(
            self.key,
            UInt16(next_n),
            frame_age,
            blended,
            pack_rgb9e5(mix_rad.x, mix_rad.y, mix_rad.z),
        )


@fieldwise_init
struct LightGuideBucket128(TrivialRegisterPassable):
    """128-byte spatial hash bucket (4 x 32B LightGuideCell = 1 GPU L2 cache sector)."""

    var slot0: LightGuideCell
    var slot1: LightGuideCell
    var slot2: LightGuideCell
    var slot3: LightGuideCell

    @staticmethod
    @always_inline
    def empty() -> Self:
        var e = LightGuideCell.empty()
        return Self(e, e, e, e)


@fieldwise_init
struct SiriusGlobalsLayout(TrivialRegisterPassable):
    """128-byte POD global state block matching GPU SiriusGlobalsGPU (bda_sirius_globals)."""

    var bda_dirty_aabbs: UInt64
    var bda_guide_readback: UInt64
    var bda_radiance_staging: UInt64
    var bda_reserved0: UInt64
    var base_cell_size: Float32
    var inv_base_cell_size: Float32
    var ema_min_alpha: Float32
    var defensive_bsdf_prob: Float32
    var dirty_aabb_count: UInt32
    var active_instance_count: UInt32
    var total_cell_count: UInt32
    var bucket_mask: UInt32
    var invalidation_sample_cap: UInt32
    var ema_warmup_samples: UInt32
    var min_guide_samples: UInt32
    var lru_evict_age: UInt32
    var origin_x: Float32
    var origin_y: Float32
    var origin_z: Float32
    var cascade_count: UInt32
    var selected_entity_id: UInt32
    var frame_index: UInt32
    var flags: UInt32
    var staging_count: UInt32
    var pad0: UInt32
    var pad1: UInt32
    var pad2: UInt32
    var pad3: UInt32

    @staticmethod
    @always_inline
    def default_config(total_cells: UInt32 = 65536) -> Self:
        var buckets = max(total_cells // 4, UInt32(1))
        return Self(
            0, 0, 0, 0,
            DEFAULT_BASE_CELL_SIZE,
            Float32(1.0) / DEFAULT_BASE_CELL_SIZE,
            EMA_MIN_ALPHA,
            DEFENSIVE_BSDF_PROB,
            0, 0, total_cells, buckets - 1,
            UInt32(INVALIDATION_SAMPLE_CAP),
            EMA_WARMUP_SAMPLES,
            UInt32(MIN_GUIDE_SAMPLES),
            DEFAULT_LRU_EVICT_AGE,
            0.0, 0.0, 0.0,
            DEFAULT_CASCADE_COUNT,
            0, 0, 1, 0,
            0, 0, 0, 0,
        )


def verify_sirius_layouts():
    comptime assert size_of[LightGuideCell]() == 32, "LightGuideCell must be 32 bytes"
    comptime assert size_of[LightGuideBucket128]() == 128, "LightGuideBucket128 must be 128 bytes"
    comptime assert size_of[SiriusGlobalsLayout]() == 128, "SiriusGlobalsLayout must be 128 bytes"
