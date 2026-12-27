"""Real-time FEM Modal Impact Synthesizer & FDTD Early-Reflection Bank Loader.

Reads the A100-solved 3D Hex8 linear-elasticity modal tables (`assets/acoustics/phoenix_fem_modal_72.bin`)
and synthesizes collision impact audio directly from physics parameters (impulse, object size,
and contact zone: center / edge / corner / mid-span) using a single SIMD[DType.float32, 16]
coupled complex-exponential resonator bank.
"""

from std.benchmark import keep
from std.math import cos, exp, isfinite, sin
from std.memory import OpaquePointer, bitcast
from std.utils import StaticTuple
from abi.host import AllocPagesFn, FreePagesFn, HostIoTable
from .audio import MalphasAudioWorld, arena_span
from .modal_voices import AUDIO_IMPACT_MATERIALS, MODAL_VOICES_PER_MATERIAL
from phx_audio.physics_synth import ModalSynthSimd

comptime MODAL_MODES: Int = 16
comptime MODAL_MAGIC: UInt32 = 0x4D584850  # 'PHXM' little-endian
comptime ROOM_MAGIC: UInt32 = 0x52584850   # 'PHXR' little-endian
comptime TWO_PI: Float32 = 6.283185307179586

# PHXM: 12-byte header, then per object 16 interleaved (freq f32, decay f32, 4 x u8 zone gain) records.
comptime MODAL_HEADER_BYTES: Int = 12
comptime MODAL_OBJECT_BYTES: Int = MODAL_MODES * 12
# Every mode of a struck object starts in phase, so its first peak grows with the sum of the gains. The baked ones add up
# to 12.9 at the edge of a bar, and four such strikes at once took 10 dB from the whole mix in the limiter.
comptime FEM_GAIN_SUM: Float32 = 3.0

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
# The one that each impact material sounds like: metal, stone, wood and glass
comptime IMPACT_SOLIDS = StaticTuple[Int, AUDIO_IMPACT_MATERIALS](MAT_STEEL, MAT_GRANITE_STONE, MAT_OAK_WOOD, MAT_GLASS)

# Canonical 3D FEM geometry indices
comptime GEOM_BAR_BEAM: Int = 0
comptime GEOM_THIN_PLATE: Int = 1
comptime GEOM_HOLLOW_CYLINDER: Int = 2
comptime GEOM_SOLID_BLOCK: Int = 3
comptime GEOM_HOLLOW_BOX: Int = 4
comptime GEOM_DISK_GONG: Int = 5

# Contact impact zones (surface mode-shape amplitudes ||Phi_k(x_zone)||)
enum ContactZone(TrivialRegisterPassable, Equatable):
    """Part of a body that an impact hits."""

    case center
    case edge
    case corner
    case mid_span


comptime ZONE_CENTER = ContactZone.center
comptime ZONE_EDGE = ContactZone.edge
comptime ZONE_CORNER = ContactZone.corner
comptime ZONE_MID_SPAN = ContactZone.mid_span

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
# `rt60_s` per room in assets/acoustics/phoenix_acoustics_manifest.json
comptime ROOM_COUNT: Int = 18
comptime ROOM_RT60_S = StaticTuple[Float32, ROOM_COUNT](
    1.218, 0.909, 2.125, 2.547, 2.84, 3.615, 3.465, 3.541, 3.767, 2.187, 2.3, 2.631, 2.492, 2.104, 3.276, 3.181, 1.795,
    1.558,
)


@always_inline
def _read_u32_le(data: Span[UInt8, _], off: Int) -> UInt32:
    return (
        UInt32(data[off])
        | (UInt32(data[off + 1]) << 8)
        | (UInt32(data[off + 2]) << 16)
        | (UInt32(data[off + 3]) << 24)
    )


@always_inline
def _read_f32_le(data: Span[UInt8, _], off: Int) -> Float32:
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
    def zone_vector(self, contact_zone: ContactZone) -> SIMD[DType.float32, MODAL_MODES]:
        match contact_zone:
            case ContactZone.center: return self.gain_center
            case ContactZone.edge: return self.gain_edge
            case ContactZone.corner: return self.gain_corner
            case ContactZone.mid_span: return self.gain_mid


struct ModalBank(Movable):
    """In-memory bank of FEM modal presets loaded from `phoenix_fem_modal_72.bin`."""
    var presets: List[ModalObjectPreset]
    var count: Int

    def __init__(out self):
        self.presets = List[ModalObjectPreset]()
        self.count = 0

    @staticmethod
    def load_bytes(bytes: List[UInt8]) raises -> ModalBank:
        var data = Span(bytes)
        var obj_count = _modal_object_count(data)
        if obj_count < 0:
            raise Error("PHXM modal bank invalid header or truncated payload")
        var bank = ModalBank()
        bank.count = obj_count
        for i in range(obj_count):
            var p = ModalObjectPreset()
            if not _decode_modal_preset(data, i, p):
                raise Error("PHXM modal bank non-finite or negative mode")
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
        contact_zone: ContactZone,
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
    def load_bytes(bytes: List[UInt8]) raises -> EarlyReflectionBank:
        var data = Span(bytes)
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
    contact_zone: ContactZone = ZONE_EDGE,
) -> Int32:
    """Replaces synthetic modal partials in `ModalSynthSimd` with solved 3D Hex8 FEM eigenmodes.

    A zone whose gains add up to more than `FEM_GAIN_SUM` is scaled down to it.
    """
    if synth.base_freq_addr == 0 or synth.base_tau_addr == 0 or synth.base_amp_addr == 0:
        return -1
    var fp = arena_span(synth, synth.base_freq_addr, synth.num_modes)
    var tp = arena_span(synth, synth.base_tau_addr, synth.num_modes)
    var ap = arena_span(synth, synth.base_amp_addr, synth.num_modes)
    var zg = preset.zone_vector(contact_zone)
    var scale = FEM_GAIN_SUM / max(zg.reduce_add(), FEM_GAIN_SUM)
    var n = synth.num_modes
    var copy_n = MODAL_MODES if n >= MODAL_MODES else n
    for k in range(copy_n):
        fp[k] = preset.freqs_hz[k]
        # Binary stores Rayleigh decay rate gamma (s^-1); ModalSynthSimd expects time constant tau = 1 / gamma.
        var gamma = preset.decays_s[k]
        var tau = Float32(1.0) / (gamma if gamma > Float32(0.05) else Float32(0.05))
        tp[k] = tau
        ap[k] = zg[k] * scale
    for k in range(copy_n, n):
        fp[k] = Float32(0.0)
        tp[k] = Float32(0.002)
        ap[k] = Float32(0.0)
    synth._rebuild_coeffs(1.0, 0.31)
    return 0


def _load_voices(mut world: MalphasAudioWorld, material: Int, preset: ModalObjectPreset, contact_zone: ContactZone) -> Int32:
    """Loads `preset` into each voice of an impact material."""
    for voice in range(material * MODAL_VOICES_PER_MATERIAL, (material + 1) * MODAL_VOICES_PER_MATERIAL):
        var rc = apply_fem_preset_to_modal_synth(world.modal.value()[].synths[voice], preset, contact_zone)
        if rc != 0:
            return rc
    return 0


def audio_apply_fem_modal_bank(
    mut world: MalphasAudioWorld,
    bank: ModalBank,
    geom_id: Int = GEOM_BAR_BEAM,
    contact_zone: ContactZone = ZONE_EDGE,
) -> Int32:
    """Loads solved 3D Hex8 FEM eigenmodes into the modal voices of the four impact materials."""
    if world.arena_base == 0 or bank.count < 72:
        return -1
    for material in range(AUDIO_IMPACT_MATERIALS):
        var solid = bank.preset_index(geom_id, materialize[IMPACT_SOLIDS]()[material])
        var rc = _load_voices(world, material, bank.presets[solid], contact_zone)
        if rc != 0:
            return rc
    return 0


def _modal_object_count(data: Span[UInt8, _]) -> Int:
    """Object count of a PHXM bank, or -1 if its header or payload size is invalid."""
    if len(data) < MODAL_HEADER_BYTES or _read_u32_le(data, 0) != MODAL_MAGIC or Int(_read_u32_le(data, 8)) != MODAL_MODES:
        return -1
    var count = Int(_read_u32_le(data, 4))
    return count if count <= (len(data) - MODAL_HEADER_BYTES) // MODAL_OBJECT_BYTES else -1


def _decode_modal_preset(data: Span[UInt8, _], index: Int, mut out_preset: ModalObjectPreset) -> Bool:
    """Decodes object `index`, which must be below `_modal_object_count`."""
    var off = MODAL_HEADER_BYTES + index * MODAL_OBJECT_BYTES
    var inv_255 = Float32(1.0 / 255.0)
    for m in range(MODAL_MODES):
        var freq = _read_f32_le(data, off)
        var decay = _read_f32_le(data, off + 4)
        if not (freq >= 0 and decay >= 0 and isfinite(freq) and isfinite(decay)):
            return False
        out_preset.freqs_hz[m] = freq
        out_preset.decays_s[m] = decay
        out_preset.gain_center[m] = Float32(data[off + 8]) * inv_255
        out_preset.gain_edge[m] = Float32(data[off + 9]) * inv_255
        out_preset.gain_corner[m] = Float32(data[off + 10]) * inv_255
        out_preset.gain_mid[m] = Float32(data[off + 11]) * inv_255
        off += 12
    return True


def _load_fem_preset(data: Span[UInt8, _], geom_id: Int, mat_id: Int, mut out_preset: ModalObjectPreset) -> Bool:
    var count = _modal_object_count(data)
    var idx = geom_id * 12 + mat_id
    if count < 72 or idx < 0 or idx >= count:
        return False
    return _decode_modal_preset(data, idx, out_preset)


def audio_apply_fem_modal_bytes(
    mut world: MalphasAudioWorld,
    ptr: Pointer[UInt8, ImmAnyOrigin],
    byte_len: Int,
    geom_id: Int = GEOM_BAR_BEAM,
    contact_zone: ContactZone = ZONE_EDGE,
) -> Int32:
    """Freestanding zero-alloc loader applying `phoenix_fem_modal_72.bin` directly to `MalphasAudioWorld`."""
    if world.arena_base == 0 or Int(ptr) == 0 or byte_len < 12:
        return -1
    var data = Span(unsafe_ptr=ptr, length=byte_len)
    var preset = ModalObjectPreset()
    for material in range(AUDIO_IMPACT_MATERIALS):
        if not _load_fem_preset(data, geom_id, materialize[IMPACT_SOLIDS]()[material], preset):
            return -2
        if _load_voices(world, material, preset, contact_zone) != 0:
            return -3
    return 0


def audio_apply_fdtd_room_bytes(
    mut world: MalphasAudioWorld,
    ptr: Pointer[UInt8, ImmAnyOrigin],
    byte_len: Int,
    room_id: Int = ROOM_SANCTUM_CHAMBER,
) -> Int32:
    """Freestanding zero-alloc loader applying `phoenix_early_reflections.bin` directly to `MalphasAudioWorld`."""
    if world.arena_base == 0 or Int(ptr) == 0 or byte_len < 12:
        return -1
    var data = Span(unsafe_ptr=ptr, length=byte_len)
    if _read_u32_le(data, 0) != ROOM_MAGIC:
        return -1
    var room_count = Int(_read_u32_le(data, 4))
    var tap_count = Int(_read_u32_le(data, 8))
    if tap_count != ROOM_EARLY_TAPS or room_id < 0 or room_id >= min(room_count, ROOM_COUNT):
        return -2
    var stride = tap_count * 12
    if 12 + (room_id + 1) * stride > byte_len:
        return -2
    var off = 12 + room_id * stride
    var rm = RoomEarlyReflections()
    for t in range(ROOM_EARLY_TAPS):
        rm.delay_ms[t] = _read_f32_le(data, off)
        rm.gain_l[t] = _read_f32_le(data, off + 4)
        rm.gain_r[t] = _read_f32_le(data, off + 8)
        off += 12
    var d0 = max(rm.delay_ms[1], Float32(1.0))
    var d1 = max(rm.delay_ms[2], d0 + Float32(0.5))
    var d2 = max(rm.delay_ms[3], d1 + Float32(0.5))
    var d3 = max(rm.delay_ms[4], d2 + Float32(0.5))
    world.env_probe.er_delay_ms_0 = d0
    world.env_probe.er_delay_ms_1 = d1
    world.env_probe.er_delay_ms_2 = d2
    world.env_probe.er_delay_ms_3 = d3
    var rt = materialize[ROOM_RT60_S]()[room_id]
    world.env_probe.rt60_low = rt * Float32(1.15)
    world.env_probe.rt60_mid = rt
    world.env_probe.rt60_high = rt * Float32(0.74)
    world.env_probe.early_gain = Float32(0.45)
    world.env_probe.late_gain = Float32(0.35)
    return 0


def audio_mount_default_acoustics(
    mut world: MalphasAudioWorld,
    io_table_ptr: UInt64,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    room_id: Int = ROOM_SANCTUM_CHAMBER,
    geom_id: Int = GEOM_BAR_BEAM,
    contact_zone: ContactZone = ZONE_EDGE,
) -> Int32:
    """Mounts `assets/acoustics/phoenix_fem_modal_72.bin` and `phoenix_early_reflections.bin` via HostIoTable.

    Returns bitmask: bit 0 = FEM modal bank mounted, bit 1 = FDTD room reflections mounted (0 if absent).
    """
    if world.arena_base == 0 or io_table_ptr == 0:
        return 0
    var io = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(io_table_ptr))[]
    var read_fn = io.read_file_fn
    if Int(Pointer(to=read_fn).unsafe_bitcast[UInt64]()[]) == 0:
        return 0

    comptime SCRATCH_BYTES: UInt64 = 24576
    var mem = alloc_fn(SCRATCH_BYTES, 64)
    if not mem:
        return 0
    var buf_ptr = mem.value()
    var u8_ptr = buf_ptr.unsafe_bitcast[UInt8]().as_imm()
    var mounted: Int32 = 0

    var fem_path = StaticString("assets/acoustics/phoenix_fem_modal_72.bin\0")
    var out_sz: UInt64 = 0
    # The any-origin path tells the compiler that `read_fn` may write `out_sz`. With a static origin the call
    # becomes an LLVM `tail call`, which may not touch this stack frame, and -O3 drops the size.
    var sz_ptr = Pointer(to=out_sz).unsafe_origin_cast[MutUntrackedOrigin]()
    if read_fn(fem_path.unsafe_ptr().as_unsafe_any_origin(), buf_ptr, SCRATCH_BYTES, sz_ptr) == 0:
        if out_sz >= 12 and out_sz <= SCRATCH_BYTES:
            if audio_apply_fem_modal_bytes(world, u8_ptr, Int(out_sz), geom_id, contact_zone) == 0:
                mounted |= 1

    var er_path = StaticString("assets/acoustics/phoenix_early_reflections.bin\0")
    out_sz = 0
    if read_fn(er_path.unsafe_ptr().as_unsafe_any_origin(), buf_ptr, SCRATCH_BYTES, sz_ptr) == 0:
        if out_sz >= 12 and out_sz <= SCRATCH_BYTES:
            if audio_apply_fdtd_room_bytes(world, u8_ptr, Int(out_sz), room_id) == 0:
                mounted |= 2
    keep(out_sz)

    free_fn(buf_ptr, SCRATCH_BYTES)
    return mounted


def audio_apply_fdtd_room_reflections(
    mut world: MalphasAudioWorld,
    bank: EarlyReflectionBank,
    room_id: Int,
) -> Int32:
    """Applies baked 3D FDTD early-reflection delays and RT60 profile to `world.env_probe`."""
    if world.arena_base == 0 or room_id < 0 or room_id >= min(bank.count, ROOM_COUNT):
        return -1
    ref rm = bank.rooms[room_id]
    # Tap 0 is the direct wave (0 ms); taps 1..4 are the first four physical wall reflections.
    world.env_probe.er_delay_ms_0 = max(rm.delay_ms[1], Float32(1.0))
    world.env_probe.er_delay_ms_1 = max(rm.delay_ms[2], world.env_probe.er_delay_ms_0 + Float32(0.5))
    world.env_probe.er_delay_ms_2 = max(rm.delay_ms[3], world.env_probe.er_delay_ms_1 + Float32(0.5))
    world.env_probe.er_delay_ms_3 = max(rm.delay_ms[4], world.env_probe.er_delay_ms_2 + Float32(0.5))
    var rt = materialize[ROOM_RT60_S]()[room_id]
    world.env_probe.rt60_low = rt * Float32(1.15)
    world.env_probe.rt60_mid = rt
    world.env_probe.rt60_high = rt * Float32(0.74)
    world.env_probe.early_gain = Float32(0.45)
    world.env_probe.late_gain = Float32(0.35)
    return 0
