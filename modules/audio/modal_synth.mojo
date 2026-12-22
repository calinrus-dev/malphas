"""Real-time FEM Modal Impact Synthesizer & FDTD Early-Reflection Bank Loader.

Reads the A100-solved 3D Hex8 linear-elasticity modal tables (`assets/acoustics/phoenix_fem_modal_72.bin`)
and synthesizes collision impact audio directly from physics parameters (impulse, object size,
and contact zone: center / edge / corner / mid-span) using a single SIMD[DType.float32, 16]
coupled complex-exponential resonator bank.
"""

from std.math import cos, exp, sin
from std.memory import bitcast

comptime MODAL_MODES: Int = 16
comptime MODAL_MAGIC: UInt32 = 0x4D584850  # 'PHXM' little-endian
comptime ROOM_MAGIC: UInt32 = 0x52584850   # 'PHXR' little-endian
comptime TWO_PI: Float32 = 6.283185307179586

# Material indices (matching phoenix_fem_modal_72.bin order: 6 geoms x 12 materials = 72 entries)
comptime MAT_STEEL: Int = 0
comptime MAT_BRONZE_BELL: Int = 1
comptime MAT_ALUMINUM: Int = 2
comptime MAT_IRON_CAST: Int = 3
comptime MAT_OAK_WOOD: Int = 4
comptime MAT_PINE_WOOD: Int = 5
comptime MAT_GRANITE_STONE: Int = 6
comptime MAT_GLASS: Int = 7
comptime MAT_CERAMIC: Int = 8
comptime MAT_TERRACOTTA: Int = 9
comptime MAT_CRYSTAL: Int = 10
comptime MAT_BONE: Int = 11

# Canonical 3D FEM geometry indices
comptime GEOM_BAR_BEAM: Int = 0
comptime GEOM_THIN_PLATE: Int = 1
comptime GEOM_HOLLOW_CYLINDER: Int = 2
comptime GEOM_SOLID_BLOCK: Int = 3
comptime GEOM_HOLLOW_BOX: Int = 4
comptime GEOM_DISK_GONG: Int = 5

# Contact impact zones (surface mode-shape amplitudes ||Phi_k(x_zone)||)
comptime ZONE_CENTER: Int = 0
comptime ZONE_EDGE: Int = 1
comptime ZONE_CORNER: Int = 2
comptime ZONE_MID_SPAN: Int = 3


@always_inline
def _read_u32_le(data: List[UInt8], off: Int) -> UInt32:
    return (
        UInt32(data[off])
        | (UInt32(data[off + 1]) << 8)
        | (UInt32(data[off + 2]) << 16)
        | (UInt32(data[off + 3]) << 24)
    )


@always_inline
def _read_f32_le(data: List[UInt8], off: Int) -> Float32:
    return bitcast[DType.float32, 1](_read_u32_le(data, off))


struct ModalObjectPreset(Copyable, Movable):
    """16 real 3D FEM eigenmodes + 4 spatial contact-zone excitation vectors in SIMD-16."""
    var freqs_hz: SIMD[DType.float32, MODAL_MODES]
    var decays_s: SIMD[DType.float32, MODAL_MODES]
    var gain_center: SIMD[DType.float32, MODAL_MODES]
    var gain_edge: SIMD[DType.float32, MODAL_MODES]
    var gain_corner: SIMD[DType.float32, MODAL_MODES]
    var gain_mid: SIMD[DType.float32, MODAL_MODES]

    def __init__(out self):
        self.freqs_hz = SIMD[DType.float32, MODAL_MODES](0.0)
        self.decays_s = SIMD[DType.float32, MODAL_MODES](100.0)
        self.gain_center = SIMD[DType.float32, MODAL_MODES](0.0)
        self.gain_edge = SIMD[DType.float32, MODAL_MODES](0.0)
        self.gain_corner = SIMD[DType.float32, MODAL_MODES](0.0)
        self.gain_mid = SIMD[DType.float32, MODAL_MODES](0.0)

    @always_inline
    def zone_vector(self, contact_zone: Int) -> SIMD[DType.float32, MODAL_MODES]:
        if contact_zone == ZONE_EDGE:
            return self.gain_edge
        if contact_zone == ZONE_CORNER:
            return self.gain_corner
        if contact_zone == ZONE_MID_SPAN:
            return self.gain_mid
        return self.gain_center


struct ModalBank(Movable):
    """In-memory bank of FEM modal presets loaded from `phoenix_fem_modal_72.bin`."""
    var presets: List[ModalObjectPreset]
    var count: Int

    def __init__(out self):
        self.presets = List[ModalObjectPreset]()
        self.count = 0

    @staticmethod
    def load_bytes(data: List[UInt8]) raises -> ModalBank:
        if len(data) < 12:
            raise Error("PHXM modal bank truncated header")
        var magic = _read_u32_le(data, 0)
        if magic != MODAL_MAGIC:
            raise Error("PHXM modal bank invalid magic")
        var obj_count = Int(_read_u32_le(data, 4))
        var mode_count = Int(_read_u32_le(data, 8))
        if mode_count != MODAL_MODES:
            raise Error("PHXM modal bank unexpected mode count")
        var expected = 12 + obj_count * mode_count * 12
        if len(data) < expected:
            raise Error("PHXM modal bank truncated payload")
        var bank = ModalBank()
        bank.count = obj_count
        var off = 12
        var inv_255 = Float32(1.0 / 255.0)
        for _ in range(obj_count):
            var p = ModalObjectPreset()
            for m in range(MODAL_MODES):
                p.freqs_hz[m] = _read_f32_le(data, off)
                p.decays_s[m] = _read_f32_le(data, off + 4)
                p.gain_center[m] = Float32(data[off + 8]) * inv_255
                p.gain_edge[m] = Float32(data[off + 9]) * inv_255
                p.gain_corner[m] = Float32(data[off + 10]) * inv_255
                p.gain_mid[m] = Float32(data[off + 11]) * inv_255
                off += 12
            bank.presets.append(p^)
        return bank^

    def preset_index(self, geom_id: Int, material_id: Int) -> Int:
        var idx = geom_id * 12 + material_id
        if idx < 0 or idx >= self.count:
            return 0
        return idx


struct ModalImpactVoice(Copyable, Movable):
    """Single-SIMD-16 damped complex-exponential resonator bank (16 FEM modes in lockstep)."""
    var state_re: SIMD[DType.float32, MODAL_MODES]
    var state_im: SIMD[DType.float32, MODAL_MODES]
    var rot_re: SIMD[DType.float32, MODAL_MODES]
    var rot_im: SIMD[DType.float32, MODAL_MODES]
    var active: Bool

    def __init__(out self):
        self.state_re = SIMD[DType.float32, MODAL_MODES](0.0)
        self.state_im = SIMD[DType.float32, MODAL_MODES](0.0)
        self.rot_re = SIMD[DType.float32, MODAL_MODES](1.0)
        self.rot_im = SIMD[DType.float32, MODAL_MODES](0.0)
        self.active = False

    def strike(
        mut self,
        preset: ModalObjectPreset,
        impulse: Float32,
        size_scale: Float32,
        contact_zone: Int,
        sample_rate: Float32 = 48000.0,
    ):
        """Excite all 16 FEM modes from collision impulse, size scale, and contact zone."""
        var inv_scale = Float32(1.0) / max(size_scale, Float32(0.1))
        var dt = Float32(1.0) / max(sample_rate, Float32(8000.0))
        var nyquist = sample_rate * Float32(0.45)
        var cutoff = Float32(1400.0) + min(impulse, Float32(25.0)) * Float32(360.0)
        var amp_norm = min(impulse, Float32(30.0)) * Float32(0.06)
        var zg = preset.zone_vector(contact_zone)

        var f = preset.freqs_hz * inv_scale
        var d = preset.decays_s * inv_scale
        var valid = f.gt(Float32(20.0)) & f.lt(nyquist)
        var radius = exp(-d * dt)
        var omega_dt = TWO_PI * f * dt
        var ratio = f / cutoff
        var hertz = Float32(1.0) / (Float32(1.0) + ratio * ratio)

        self.rot_re = valid.select(radius * cos(omega_dt), SIMD[DType.float32, MODAL_MODES](1.0))
        self.rot_im = valid.select(radius * sin(omega_dt), SIMD[DType.float32, MODAL_MODES](0.0))
        self.state_re = SIMD[DType.float32, MODAL_MODES](0.0)
        self.state_im = valid.select(zg * amp_norm * hertz, SIMD[DType.float32, MODAL_MODES](0.0))
        self.active = True

    @always_inline
    def step_sample(mut self) -> Float32:
        """Advance all 16 damped modal oscillators by 1 sample in a single SIMD-16 step."""
        if not self.active:
            return Float32(0.0)
        var next_re = self.state_re * self.rot_re - self.state_im * self.rot_im
        var next_im = self.state_re * self.rot_im + self.state_im * self.rot_re
        self.state_re = next_re
        self.state_im = next_im
        var energy = (next_re * next_re + next_im * next_im).reduce_add()
        if energy < Float32(1e-12):
            self.active = False
        return next_im.reduce_add()
