"""Real-time FEM Modal Impact Synthesizer & FDTD Early-Reflection Bank Loader.

Reads the A100-solved 3D Hex8 linear-elasticity modal tables (`assets/acoustics/phoenix_fem_modal_72.bin`)
and synthesizes collision impact audio directly from physics parameters (impulse, object size,
and contact zone: center / edge / corner / mid-span) using a single SIMD[DType.float32, 16]
coupled complex-exponential resonator bank.
"""

from std.math import cos, exp, sin
from std.memory import bitcast
from .audio import MalphasAudioWorld
from phx_audio.physics_synth import ModalSynthSimd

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

# 18 3D FDTD room indices (matching assets/acoustics/phoenix_early_reflections.bin)
comptime ROOM_SMALL_BEDROOM: Int = 0
comptime ROOM_TIGHT_CLOSET: Int = 1
comptime ROOM_TILE_BATHROOM: Int = 2
comptime ROOM_STONE_CORRIDOR: Int = 3
comptime ROOM_CONCRETE_STAIRWELL: Int = 4
comptime ROOM_WOOD_CONCERT_HALL: Int = 5
comptime ROOM_LIMESTONE_CAVERN: Int = 6
comptime ROOM_METAL_WAREHOUSE: Int = 7
comptime ROOM_GOTHIC_CATHEDRAL: Int = 8
comptime ROOM_DUNGEON_CELL: Int = 9
comptime ROOM_SANCTUM_CHAMBER: Int = 10
comptime ROOM_CRYPT_CATACOMBS: Int = 11
comptime ROOM_FORGE_FOUNDRY: Int = 12
comptime ROOM_ROYAL_LIBRARY: Int = 13
comptime ROOM_GLASS_ATRIUM: Int = 14
comptime ROOM_SUBWAY_TUNNEL: Int = 15
comptime ROOM_STONE_COURTYARD: Int = 16
comptime ROOM_FOREST_CLEARING: Int = 17
comptime ROOM_EARLY_TAPS: Int = 16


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


struct RoomEarlyReflections(Copyable, Movable):
    """16 physical 3D FDTD early-reflection taps (delay_ms, gain_L, gain_R)."""
    var delay_ms: SIMD[DType.float32, ROOM_EARLY_TAPS]
    var gain_l: SIMD[DType.float32, ROOM_EARLY_TAPS]
    var gain_r: SIMD[DType.float32, ROOM_EARLY_TAPS]

    def __init__(out self):
        self.delay_ms = SIMD[DType.float32, ROOM_EARLY_TAPS](0.0)
        self.gain_l = SIMD[DType.float32, ROOM_EARLY_TAPS](0.0)
        self.gain_r = SIMD[DType.float32, ROOM_EARLY_TAPS](0.0)


struct EarlyReflectionBank(Movable):
    """In-memory bank of 3D FDTD room reflection profiles loaded from `phoenix_early_reflections.bin`."""
    var rooms: List[RoomEarlyReflections]
    var count: Int

    def __init__(out self):
        self.rooms = List[RoomEarlyReflections]()
        self.count = 0

    @staticmethod
    def load_bytes(data: List[UInt8]) raises -> EarlyReflectionBank:
        if len(data) < 12:
            raise Error("PHXR early-reflection bank truncated header")
        if _read_u32_le(data, 0) != ROOM_MAGIC:
            raise Error("PHXR early-reflection bank invalid magic")
        var room_count = Int(_read_u32_le(data, 4))
        var tap_count = Int(_read_u32_le(data, 8))
        if tap_count != ROOM_EARLY_TAPS:
            raise Error("PHXR early-reflection bank unexpected tap count")
        var expected = 12 + room_count * tap_count * 12
        if len(data) < expected:
            raise Error("PHXR early-reflection bank truncated payload")
        var bank = EarlyReflectionBank()
        bank.count = room_count
        var off = 12
        for _ in range(room_count):
            var rm = RoomEarlyReflections()
            for t in range(ROOM_EARLY_TAPS):
                rm.delay_ms[t] = _read_f32_le(data, off)
                rm.gain_l[t] = _read_f32_le(data, off + 4)
                rm.gain_r[t] = _read_f32_le(data, off + 8)
                off += 12
            bank.rooms.append(rm^)
        return bank^


def apply_fem_preset_to_modal_synth(
    mut synth: ModalSynthSimd,
    preset: ModalObjectPreset,
    contact_zone: Int = ZONE_EDGE,
) -> Int32:
    """Replaces synthetic modal partials in `ModalSynthSimd` with solved 3D Hex8 FEM eigenmodes."""
    if synth.base_freq_addr == 0 or synth.base_tau_addr == 0 or synth.base_amp_addr == 0:
        return -1
    var fp = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=synth.base_freq_addr)
    var tp = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=synth.base_tau_addr)
    var ap = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=synth.base_amp_addr)
    var zg = preset.zone_vector(contact_zone)
    var n = synth.num_modes
    var copy_n = MODAL_MODES if n >= MODAL_MODES else n
    for k in range(copy_n):
        fp[unsafe_offset=k] = preset.freqs_hz[k]
        # Binary stores Rayleigh decay rate gamma (s^-1); ModalSynthSimd expects time constant tau = 1 / gamma.
        var gamma = preset.decays_s[k]
        var tau = Float32(1.0) / (gamma if gamma > Float32(0.05) else Float32(0.05))
        tp[unsafe_offset=k] = tau
        ap[unsafe_offset=k] = zg[k]
    for k in range(copy_n, n):
        fp[unsafe_offset=k] = Float32(0.0)
        tp[unsafe_offset=k] = Float32(0.002)
        ap[unsafe_offset=k] = Float32(0.0)
    synth._rebuild_coeffs(1.0, 0.31)
    return 0


def audio_apply_fem_modal_bank(
    mut world: MalphasAudioWorld,
    bank: ModalBank,
    geom_id: Int = GEOM_BAR_BEAM,
    contact_zone: Int = ZONE_EDGE,
) -> Int32:
    """Loads solved 3D Hex8 FEM eigenmodes into all four `MalphasAudioWorld` modal material banks."""
    if world.arena_base == 0 or bank.count < 72:
        return -1
    var rc = apply_fem_preset_to_modal_synth(world.modal_metal, bank.presets[bank.preset_index(geom_id, MAT_STEEL)], contact_zone)
    if rc != 0:
        return rc
    rc = apply_fem_preset_to_modal_synth(world.modal_stone, bank.presets[bank.preset_index(geom_id, MAT_GRANITE_STONE)], contact_zone)
    if rc != 0:
        return rc
    rc = apply_fem_preset_to_modal_synth(world.modal_wood, bank.presets[bank.preset_index(geom_id, MAT_OAK_WOOD)], contact_zone)
    if rc != 0:
        return rc
    return apply_fem_preset_to_modal_synth(world.modal_glass, bank.presets[bank.preset_index(geom_id, MAT_GLASS)], contact_zone)


def audio_apply_fdtd_room_reflections(
    mut world: MalphasAudioWorld,
    bank: EarlyReflectionBank,
    room_id: Int,
    rt60_mid_s: Float32 = Float32(1.8),
) -> Int32:
    """Applies baked 3D FDTD early-reflection delays and RT60 profile to `world.env_probe`."""
    if world.arena_base == 0 or room_id < 0 or room_id >= bank.count:
        return -1
    ref rm = bank.rooms[room_id]
    # Tap 0 is the direct wave (0 ms); taps 1..4 are the first four physical wall reflections.
    world.env_probe.er_delay_ms_0 = max(rm.delay_ms[1], Float32(1.0))
    world.env_probe.er_delay_ms_1 = max(rm.delay_ms[2], world.env_probe.er_delay_ms_0 + Float32(0.5))
    world.env_probe.er_delay_ms_2 = max(rm.delay_ms[3], world.env_probe.er_delay_ms_1 + Float32(0.5))
    world.env_probe.er_delay_ms_3 = max(rm.delay_ms[4], world.env_probe.er_delay_ms_2 + Float32(0.5))
    var rt = min(max(rt60_mid_s, Float32(0.35)), Float32(4.0))
    world.env_probe.rt60_low = rt * Float32(1.15)
    world.env_probe.rt60_mid = rt
    world.env_probe.rt60_high = rt * Float32(0.74)
    world.env_probe.early_gain = Float32(0.45)
    world.env_probe.late_gain = Float32(0.35)
    return 0
