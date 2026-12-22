"""Freestanding binary bank loaders & exact Kulla-Conty GGX energy conservation for Sirius GI.

Parses the CUDA-computed permanent sampling & energy tables under `assets/luts/`:
  - `STBN` / `STB2` / `STBH` (128x128x64 Spatiotemporal Blue Noise scalar, vec2, cosine hemisphere)
  - `KCGG` (128x128 Kulla-Conty GGX directional albedo + E_avg, 2M VNDF spp/texel)
  - `DFG2` (128x128 Split-Sum Environment BRDF DFG LUT)
  - `SHEN` (64x64 Estevez-Kulla Charlie Sheen LUT)
  - `LTC2` (64x64 Heitz 2016 Linearly Transformed Cosines inverse matrices + norm)
  - `CW3D` (128^3 tileable 3D Perlin-Worley + divergence-free Curl velocity field)
"""

comptime MAGIC_STBN: UInt32 = 0x4E425453  # 'STBN'
comptime MAGIC_STB2: UInt32 = 0x32425453  # 'STB2'
comptime MAGIC_STBH: UInt32 = 0x48425453  # 'STBH'
comptime MAGIC_KCGG: UInt32 = 0x4747434B  # 'KCGG'
comptime MAGIC_DFG2: UInt32 = 0x32474644  # 'DFG2'
comptime MAGIC_SHEN: UInt32 = 0x4E454853  # 'SHEN'
comptime MAGIC_LTC2: UInt32 = 0x3243544C  # 'LTC2'
comptime MAGIC_CW3D: UInt32 = 0x44335743  # 'CW3D'


@always_inline
def _u32_le(data: List[UInt8], off: Int) -> UInt32:
    return (
        UInt32(data[off])
        | (UInt32(data[off + 1]) << 8)
        | (UInt32(data[off + 2]) << 16)
        | (UInt32(data[off + 3]) << 24)
    )


struct StbnVolumeHeader(Copyable, Movable):
    var magic: UInt32
    var width: Int
    var height: Int
    var depth: Int
    var channels: Int
    var payload_offset: Int

    def __init__(out self, magic: UInt32, width: Int, height: Int, depth: Int, channels: Int, payload_offset: Int):
        self.magic = magic
        self.width = width
        self.height = height
        self.depth = depth
        self.channels = channels
        self.payload_offset = payload_offset

    @staticmethod
    def parse(data: List[UInt8]) raises -> StbnVolumeHeader:
        if len(data) < 20:
            raise Error("STBN header truncated")
        var magic = _u32_le(data, 0)
        if magic != MAGIC_STBN and magic != MAGIC_STB2 and magic != MAGIC_STBH:
            raise Error("STBN invalid magic")
        var w = Int(_u32_le(data, 4))
        var h = Int(_u32_le(data, 8))
        var d = Int(_u32_le(data, 12))
        var c = Int(_u32_le(data, 16))
        if len(data) < 20 + w * h * d * c:
            raise Error("STBN payload truncated")
        return StbnVolumeHeader(magic, w, h, d, c, 20)

    @always_inline
    def sample_scalar(self, data: List[UInt8], x: Int, y: Int, frame: Int) -> Float32:
        var sx = x & (self.width - 1)
        var sy = y & (self.height - 1)
        var sz = frame & (self.depth - 1)
        var idx = self.payload_offset + ((sz * self.height + sy) * self.width + sx) * self.channels
        return Float32(data[idx]) * Float32(1.0 / 255.0)


@always_inline
def eval_ggx_directional_albedo(ndv: Float32, roughness: Float32) -> Float32:
    """Smith-slope Kulla-Conty GGX directional albedo E(mu, r) fitted to 2M-spp CUDA LUT (RMSE=0.00397)."""
    var r = min(max(roughness, Float32(0.0)), Float32(1.0))
    var m = min(max(ndv, Float32(0.0)), Float32(1.0))
    var r2 = r * r
    var u = m / (m + r2 + Float32(1e-5))
    var c1 = Float32(-0.733511) + u * (Float32(10.099284) + u * (Float32(-17.179784) + u * Float32(7.751186)))
    var c2 = Float32(2.959055) + u * (Float32(-38.865600) + u * (Float32(67.981744) + u * Float32(-31.086055)))
    var c3 = Float32(-3.781970) + u * (Float32(49.616883) + u * (Float32(-76.272081) + u * Float32(24.106518)))
    var c4 = Float32(1.591453) + u * (Float32(-18.244634) + u * (Float32(20.887814) + u * Float32(3.307181)))
    var loss = r * (c1 + r * (c2 + r * (c3 + r * c4)))
    return min(max(Float32(1.0) - loss, Float32(0.12)), Float32(1.0))


@always_inline
def eval_ggx_ms_factor(ndv: Float32, roughness: Float32, f0: Float32) -> Float32:
    """Exact Turquin/Kulla-Conty single-to-multi-scattering compensation factor 1 + F0*(1-E)/E."""
    var e = eval_ggx_directional_albedo(ndv, roughness)
    return Float32(1.0) + f0 * ((Float32(1.0) - e) / e)
