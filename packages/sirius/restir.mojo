"""Standalone ReSTIR DI + Guided ReSTIR PT and Spatiotemporal Denoiser math for malphas_sirius.

Binary-compatible 32-byte `SiriusReservoir` layout shared identically with
`shaders/sirius_restir.slang` and `shaders/sirius_denoise.slang`.
Zero external dependencies beyond `std.*` and `math.*`.
"""

from std.math import exp, sqrt
from std.sys import size_of
from math.vec import (
    FOUR_PI,
    INV_FOUR_PI,
    Vec2f,
    Vec3f,
    clarberg_oct_decode,
    clarberg_oct_encode,
    pack_rgb9e5,
)
from .light_guide import (
    DEFENSIVE_BSDF_PROB,
    LightGuideCell,
    PathThroughput,
    unpack_rgb9e5,
)

comptime RESTIR_MAX_TEMPORAL_M: UInt32 = 20
comptime RESTIR_MAX_SPATIAL_M: UInt32 = 64
comptime RESTIR_FLAG_GUIDED: UInt32 = 1 << 0
comptime RESTIR_FLAG_SECONDARY: UInt32 = 1 << 1


@always_inline
def pack_oct_unorm16x2(dir: Vec3f) -> UInt32:
    """Packs a unit 3D direction via Clarberg equal-area oct into 16:16 UNORM bits."""
    var uv = clarberg_oct_encode(dir)
    var ux = UInt32(min(max(Int(uv.x * 65535.0 + 0.5), 0), 65535))
    var uy = UInt32(min(max(Int(uv.y * 65535.0 + 0.5), 0), 65535))
    return ux | (uy << 16)


@always_inline
def unpack_oct_unorm16x2(packed: UInt32) -> Vec3f:
    """Unpacks 16:16 UNORM Clarberg equal-area octahedral bits into a unit 3D direction."""
    var u = Float32(packed & 0xFFFF) * Float32(1.0 / 65535.0)
    var v = Float32((packed >> 16) & 0xFFFF) * Float32(1.0 / 65535.0)
    return clarberg_oct_decode(Vec2f(u, v))


@always_inline
def pack_oct_unorm8x2(dir: Vec3f) -> UInt32:
    """Packs a unit 3D normal into 8:8 UNORM Clarberg octahedral bits (fits in m_and_flags high 16b)."""
    var uv = clarberg_oct_encode(dir)
    var ux = UInt32(min(max(Int(uv.x * 255.0 + 0.5), 0), 255))
    var uy = UInt32(min(max(Int(uv.y * 255.0 + 0.5), 0), 255))
    return ux | (uy << 8)


@always_inline
def unpack_oct_unorm8x2(packed16: UInt32) -> Vec3f:
    """Unpacks 8:8 UNORM Clarberg octahedral bits into a unit 3D normal."""
    var u = Float32(packed16 & 0xFF) * Float32(1.0 / 255.0)
    var v = Float32((packed16 >> 8) & 0xFF) * Float32(1.0 / 255.0)
    return clarberg_oct_decode(Vec2f(u, v))


@always_inline
def reconnection_jacobian(
    x_src: Vec3f,
    dir_src: Vec3f,
    dist_src: Float32,
    hit_n_src: Vec3f,
    x_dst: Vec3f,
    mut out_dir_dst: Vec3f,
    mut out_dist_dst: Float32,
) -> Float32:
    """Computes exact ReSTIR GI solid-angle reconnection Jacobian |J| = (cos_dst/cos_src)*(d_src^2/d_dst^2)."""
    if dist_src >= Float32(90.0):
        out_dir_dst = dir_src
        out_dist_dst = dist_src
        return Float32(1.0)
    var xs = Vec3f(
        x_src.x + dir_src.x * dist_src,
        x_src.y + dir_src.y * dist_src,
        x_src.z + dir_src.z * dist_src,
    )
    var v = Vec3f(xs.x - x_dst.x, xs.y - x_dst.y, xs.z - x_dst.z)
    var d2 = v.dot(v)
    if d2 < Float32(0.0025):
        out_dir_dst = dir_src
        out_dist_dst = dist_src
        return Float32(0.0)
    var d = sqrt(d2)
    var inv_d = Float32(1.0) / d
    var d_dst = Vec3f(v.x * inv_d, v.y * inv_d, v.z * inv_d)
    var cos_src = abs(hit_n_src.dot(Vec3f(-dir_src.x, -dir_src.y, -dir_src.z)))
    var cos_dst = abs(hit_n_src.dot(Vec3f(-d_dst.x, -d_dst.y, -d_dst.z)))
    if cos_src <= Float32(0.02) or cos_dst <= Float32(0.02):
        out_dir_dst = d_dst
        out_dist_dst = d
        return Float32(0.0)
    var jac = (cos_dst / cos_src) * ((dist_src * dist_src) / d2)
    out_dir_dst = d_dst
    out_dist_dst = d
    if jac < Float32(0.05) or jac > Float32(10.0) or not (jac == jac):
        return Float32(0.0)
    return jac


@always_inline
def pairwise_mis_neighbor_weight(
    m_neighbor: Float32,
    tp_neighbor: Float32,
    m_canonical_share: Float32,
    tp_at_canonical_jac: Float32,
    inv_k: Float32,
) -> Float32:
    """Generalized Pairwise MIS weight m_i for neighbor sample shifted to canonical pixel."""
    var num = m_neighbor * tp_neighbor
    var den = max(num + m_canonical_share * tp_at_canonical_jac, Float32(1e-12))
    return inv_k * (num / den)


@always_inline
def pairwise_mis_canonical_term(
    m_canonical_share: Float32,
    tp_canonical: Float32,
    m_neighbor: Float32,
    tp_at_neighbor_jac: Float32,
    inv_k: Float32,
) -> Float32:
    """Canonical Pairwise MIS slice for one neighbor pair (sums with neighbor weights to 1.0)."""
    var num = m_canonical_share * tp_canonical
    var den = max(m_neighbor * tp_at_neighbor_jac + num, Float32(1e-12))
    return inv_k * (num / den)


@always_inline
def sirius_luminance(rgb: Vec3f) -> Float32:
    return max(Float32(0.0), Float32(0.2126) * rgb.x + Float32(0.7152) * rgb.y + Float32(0.0722) * rgb.z)


@fieldwise_init
struct SiriusReservoir(TrivialRegisterPassable):
    """32-byte spatiotemporal ReSTIR DI/PT reservoir (binary-identical to Slang SiriusReservoir32)."""

    var dir_oct_packed: UInt32
    var radiance_rgb9e5: UInt32
    var w_sum: Float32
    var weight_W: Float32
    var target_p: Float32
    var m_and_flags: UInt32  # low16 = M sample count, high16 = flags/age
    var hit_dist: Float32
    var normal_oct_packed: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, Float32(0.0), Float32(0.0), Float32(0.0), UInt32(0), Float32(0.0), 0)

    @always_inline
    def sample_count(self) -> UInt32:
        return self.m_and_flags & 0xFFFF

    @always_inline
    def flags(self) -> UInt32:
        return (self.m_and_flags >> 16) & 0xFFFF

    @always_inline
    def set_m_and_flags(mut self, m: UInt32, flg: UInt32):
        self.m_and_flags = (min(m, UInt32(65535)) & 0xFFFF) | ((flg & 0xFFFF) << 16)

    @always_inline
    def sample_dir(self) -> Vec3f:
        return unpack_oct_unorm16x2(self.dir_oct_packed)

    @always_inline
    def sample_radiance(self) -> Vec3f:
        return unpack_rgb9e5(self.radiance_rgb9e5)

    @always_inline
    def update(
        mut self,
        dir: Vec3f,
        radiance: Vec3f,
        target_p: Float32,
        inv_source_pdf: Float32,
        hit_dist: Float32,
        normal: Vec3f,
        u_rand: Float32,
        sample_flags: UInt32 = 0,
    ) -> Bool:
        """Streams one candidate sample via unbiased Weighted Reservoir Sampling (WRS)."""
        var m = self.sample_count() + 1
        var tp = max(target_p, Float32(0.0))
        var w = tp * max(inv_source_pdf, Float32(0.0))
        if not (w == w) or w > Float32(1e20):
            w = Float32(0.0)
        self.w_sum += w
        self.set_m_and_flags(m, self.flags() | sample_flags)
        if self.w_sum > Float32(0.0) and u_rand * self.w_sum <= w:
            self.dir_oct_packed = pack_oct_unorm16x2(dir)
            self.radiance_rgb9e5 = pack_rgb9e5(radiance.x, radiance.y, radiance.z)
            self.target_p = tp
            self.hit_dist = hit_dist
            self.normal_oct_packed = pack_oct_unorm16x2(normal)
            return True
        return False

    @always_inline
    def finalize(mut self):
        """Computes unbiased contribution weight W = w_sum / (M * target_p)."""
        var m = self.sample_count()
        var denom = Float32(m) * self.target_p
        if m == 0 or denom <= Float32(1e-12) or not (self.w_sum == self.w_sum):
            self.weight_W = Float32(0.0)
        else:
            self.weight_W = self.w_sum / denom

    @always_inline
    def estimate_radiance(self) -> Vec3f:
        """Returns unbiased sample estimate L(y) * W."""
        var l = self.sample_radiance()
        var w = self.weight_W
        return Vec3f(l.x * w, l.y * w, l.z * w)

    @always_inline
    def clamp_temporal_m(mut self, max_m: UInt32 = RESTIR_MAX_TEMPORAL_M):
        var m = self.sample_count()
        if m > max_m and m > 0:
            var scale = Float32(max_m) / Float32(m)
            self.w_sum *= scale
            self.set_m_and_flags(max_m, self.flags())


@always_inline
def reservoir_combine(
    mut dst: SiriusReservoir,
    src: SiriusReservoir,
    target_p_at_dst: Float32,
    jacobian: Float32,
    u_rand: Float32,
) -> Bool:
    """Combines `src` reservoir into `dst` preserving exact WRS unbiasedness."""
    var m_src = src.sample_count()
    if m_src == 0:
        return False
    var m_new = dst.sample_count() + m_src
    var tp = max(target_p_at_dst, Float32(0.0))
    var jac = max(jacobian, Float32(0.0))
    var w = tp * src.weight_W * Float32(m_src) * jac
    if not (w == w) or w > Float32(1e20):
        w = Float32(0.0)
    dst.w_sum += w
    dst.set_m_and_flags(m_new, dst.flags() | src.flags())
    if dst.w_sum > Float32(0.0) and u_rand * dst.w_sum <= w:
        dst.dir_oct_packed = src.dir_oct_packed
        dst.radiance_rgb9e5 = src.radiance_rgb9e5
        dst.target_p = tp
        dst.hit_dist = src.hit_dist
        dst.normal_oct_packed = src.normal_oct_packed
        return True
    return False


@always_inline
def sample_sirius_bounce_direction(
    cell: LightGuideCell,
    guiding_enabled: Bool,
    u_mix: Float32,
    u1: Float32,
    u2: Float32,
    mut out_pdf: Float32,
) -> Vec3f:
    """Samples secondary path direction via Clarberg 4x4 + Defensive MIS or exact uniform sphere when OFF."""
    if not guiding_enabled or cell.sample_count < UInt16(16):
        out_pdf = INV_FOUR_PI
        # Clarberg decode on uniform [0,1)^2 has exact Jacobian 4*PI -> exact uniform sphere PDF.
        return clarberg_oct_decode(Vec2f(u1, u2))
    return cell.sample_defensive_mis(u_mix, u1, u2, out_pdf, DEFENSIVE_BSDF_PROB)


@always_inline
def eval_bilateral_denoise_weight(
    center_n: Vec3f,
    tap_n: Vec3f,
    center_z: Float32,
    tap_z: Float32,
    center_lum: Float32,
    tap_lum: Float32,
    variance: Float32,
    phi_z: Float32 = Float32(0.08),
    phi_l: Float32 = Float32(4.0),
) -> Float32:
    """Variance-guided SVGF/À-Trous edge-stopping weight across normal, depth, and luminance."""
    var nd = max(center_n.dot(tap_n), Float32(0.0))
    var wn = nd * nd * nd * nd
    var wn2 = wn * wn * wn * wn  # pow(nd, 16) sharp normal edge stop
    var dz = abs(center_z - tap_z) / max(abs(center_z) * phi_z, Float32(1e-4))
    var wz = exp(-min(dz, Float32(20.0)))
    var sigma = max(sqrt(max(variance, Float32(0.0))), Float32(0.02))
    var dl = abs(center_lum - tap_lum) / (phi_l * sigma + Float32(0.01))
    var wl = exp(-min(dl, Float32(20.0)))
    var w = wn2 * wz * wl
    return w if (w == w) else Float32(0.0)


@fieldwise_init
struct DenoiseMomentState(TrivialRegisterPassable):
    """16-byte temporal variance moment accumulator (mean, mean^2, history len, variance)."""

    var mean_lum: Float32
    var mean_lum2: Float32
    var history_len: Float32
    var variance: Float32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0.0, 0.0, 0.0, 0.0)

    @always_inline
    def accumulate(mut self, sample_lum: Float32, max_history: Float32 = Float32(32.0)):
        var s = max(sample_lum, Float32(0.0))
        if not (s == s):
            return
        self.history_len = min(self.history_len + Float32(1.0), max_history)
        var alpha = max(Float32(1.0) / self.history_len, Float32(0.05))
        self.mean_lum = self.mean_lum + alpha * (s - self.mean_lum)
        self.mean_lum2 = self.mean_lum2 + alpha * (s * s - self.mean_lum2)
        self.variance = max(self.mean_lum2 - self.mean_lum * self.mean_lum, Float32(0.0))


def verify_restir_layouts():
    comptime assert size_of[SiriusReservoir]() == 32, "SiriusReservoir must be 32 bytes"
    comptime assert size_of[DenoiseMomentState]() == 16, "DenoiseMomentState must be 16 bytes"
    comptime assert size_of[PathThroughput]() == 24, "PathThroughput must be 24 bytes"
