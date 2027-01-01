"""Standalone Sirius RCPG (Radiance-Cached Path Guiding) core layouts and math.

Zero dependencies on engine runtime layers (imports only std.* and math.*).
Preserves the 32-byte fused LightGuideCell (4 cells = 128B LightGuideBucket128),
lossless invertible 64-bit spatial-normal keys, and detached rr_throughput.
shaders/sirius_guide.slang updates the cells and shaders/sirius_restir.slang samples them;
tests/test_sirius_standalone.mojo holds a standalone CPU model of that math (its EMA floor differs).
"""

from std.memory import bitcast
from std.sys import size_of
from math.vec import Vec3f, clarberg_oct_encode

comptime BUCKET_SLOTS: Int = 4
comptime EMA_WARMUP_SAMPLES: UInt32 = 32
comptime EMA_MIN_ALPHA: Float32 = 0.04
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
    if m * m > Float32(0.96) * (x * x + y * y + z * z):
        # Bins of clarberg_oct_encode for the six axes.
        if x == m:
            return (UInt32(7) if normal.x > 0.0 else UInt32(0), UInt32(4))
        if y == m:
            return (UInt32(4), UInt32(7) if normal.y > 0.0 else UInt32(0))
        var pole = UInt32(4) if normal.z > 0.0 else UInt32(7)
        return (pole, pole)
    var uv = clarberg_oct_encode(normal)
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
def sirius_luminance_adaptive_ema_alpha(
    next_samples: UInt32,
    prev_lum: Float32,
    new_lum: Float32,
    warmup_samples: UInt32 = EMA_WARMUP_SAMPLES,
    min_alpha: Float32 = EMA_MIN_ALPHA,
) -> Float32:
    """Luminance-reactive EMA step (same shape as shaders/sirius_guide.slang, with its own floor/warmup): smooth in steady state, fast on light toggles."""
    var base_a = max(Float32(4.0) / Float32(max(next_samples, warmup_samples)), min_alpha)  # An update adds 4 samples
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
        var rows = bitcast[DType.uint32, 4](bins)
        self.bins_r0 = rows[0]
        self.bins_r1 = rows[1]
        self.bins_r2 = rows[2]
        self.bins_r3 = rows[3]
        self.radiance_rgb9e5 = radiance_rgb9e5

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0x01010101, 0x01010101, 0x01010101, 0x01010101, 0)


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


def verify_sirius_layouts():
    comptime assert size_of[LightGuideCell]() == 32, "LightGuideCell must be 32 bytes"
    comptime assert size_of[LightGuideBucket128]() == 128, "LightGuideBucket128 must be 128 bytes"
    comptime assert size_of[SiriusGlobalsLayout]() == 128, "SiriusGlobalsLayout must be 128 bytes"
