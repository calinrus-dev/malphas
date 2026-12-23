"""Freestanding Zero-Heap 3D Spatial Audio & Physical Acoustics Bridge (deps/phoenix).

Integrates `phx_audio` (First-Order Ambisonics, Woodworth ITD + HRTF Binaural Decoder,
8x8 Householder FDN Reverb, W=8 SIMD Modal Impact Synthesis, 2D/3D FDTD Wave Acoustics,
and ITU-R BS.1770-4 4x True-Peak Limiting) directly over Malphas PAL page allocations
and the 64-byte `MalphasAudioTable` C11 ABI. Zero heap allocations after init.
"""
from std.memory import OpaquePointer

from std.math import ceil, cos, exp, log, sin, sqrt
from std.sys import size_of
from std.utils import StaticTuple
from abi.host import (
    AllocPagesFn,
    AudioTable,
    AudioTelemetry,
    FdtdBakeDesc,
    FrameState,
    FreePagesFn,
    HostIoTable,
)
from math.vec import Vec3f
from phx_audio.ambisonics import (
    AcousticEnvProbe,
    FoaBinauralDecoder,
    SpatialAcousticProcessor,
)
from phx_audio.arena import (
    AUDIO_ALIGN,
    AudioArena,
    PHX_AUD_OK,
    align_up,
    sanitize_f32_scalar,
    zero_bytes,
)
from phx_audio.fdtd import Fdtd2DSolver, fdtd_min_stable_dx
from phx_audio.limiter import TruePeakLimiter
from phx_audio.physics_synth import (
    MAT_GLASS,
    MAT_METAL,
    MAT_STONE,
    MAT_WOOD,
    ModalSynthSimd,
)

comptime AUDIO_SAMPLE_RATE: Int = 48000
comptime AUDIO_BLOCK_FRAMES: Int = 128
comptime _AUDIO_RING_FRAMES: Int = 8192  # MALPHAS_AUDIO_RING_FRAMES in pal_audio.c
comptime AUDIO_MAX_VOICES: Int = 64
comptime AUDIO_MODAL_MODES: Int = 32
comptime FDTD_IR_MAX_LEN: Int = 2048
comptime AUDIO_TWO_PI: Float32 = Float32(6.28318530717958647692)

comptime AUDIO_BACKEND_AUTO: UInt32 = 0
comptime AUDIO_BACKEND_NULL: UInt32 = 1

comptime AUDIO_MAT_METAL: Int32 = MAT_METAL
comptime AUDIO_MAT_STONE: Int32 = MAT_STONE
comptime AUDIO_MAT_WOOD: Int32 = MAT_WOOD
comptime AUDIO_MAT_GLASS: Int32 = MAT_GLASS

comptime VOICE_FLAG_LOOPING: UInt32 = 1 << 0


@fieldwise_init
struct AudioVoice3D(TrivialRegisterPassable):
    """64-byte POD spatial audio emitter stored inside the PAL-backed AudioArena."""

    var entity_id: UInt64
    var pos_x: Float32
    var pos_y: Float32
    var pos_z: Float32
    var freq_hz: Float32
    var phase: Float32
    var gain: Float32
    var env: Float32
    var decay_per_sec: Float32
    var occlusion: Float32
    var active: UInt32
    var flags: UInt32
    var material_id: Int32
    var reserved0: UInt32
    var reserved1: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0.0, 0.0, 0.0, 440.0, 0.0, 0.0, 0.0, 2.0, 0.0, 0, 0, 0, 0, 0)


struct MalphasAudioWorld(Copyable, Movable):
    """PAL-backed 64-voice spatial FOA/HRTF audio engine + physical modal synth + FDTD acoustics."""

    var arena_base: UInt64
    var arena_bytes: UInt64
    var sample_rate: Int32
    var block_frames: Int32
    var stream_opened: UInt32
    var enabled: UInt32
    var active_voice_count: UInt32
    var blocks_rendered: UInt64
    var voices_addr: Int
    var ir_buf_addr: Int
    var scratch_mono_addr: Int
    var er_feed_addr: Int
    var mix_l_addr: Int
    var mix_r_addr: Int
    var interleaved_addr: Int
    var modal_pos_x: StaticTuple[Float32, 4]
    var modal_pos_y: StaticTuple[Float32, 4]
    var modal_pos_z: StaticTuple[Float32, 4]
    var modal_rem_frames: StaticTuple[Int32, 4]
    var listener: Vec3f  # Of the last rendered block
    var fdtd_ir_len: UInt32
    var fdtd_used_gpu: UInt32
    var fdtd_estimated_rt60: Float32
    var last_peak_lin: Float32
    var env_probe: AcousticEnvProbe
    var telemetry: AudioTelemetry
    var spatial: SpatialAcousticProcessor
    var modal_metal: ModalSynthSimd
    var modal_stone: ModalSynthSimd
    var modal_wood: ModalSynthSimd
    var modal_glass: ModalSynthSimd
    var limiter: TruePeakLimiter

    def __init__(out self):
        self.arena_base = 0
        self.arena_bytes = 0
        self.sample_rate = Int32(AUDIO_SAMPLE_RATE)
        self.block_frames = Int32(AUDIO_BLOCK_FRAMES)
        self.stream_opened = 0
        self.enabled = 0
        self.active_voice_count = 0
        self.blocks_rendered = 0
        self.voices_addr = 0
        self.ir_buf_addr = 0
        self.scratch_mono_addr = 0
        self.er_feed_addr = 0
        self.mix_l_addr = 0
        self.mix_r_addr = 0
        self.interleaved_addr = 0
        self.modal_pos_x = StaticTuple[Float32, 4](fill=Float32(0.0))
        self.modal_pos_y = StaticTuple[Float32, 4](fill=Float32(0.0))
        self.modal_pos_z = StaticTuple[Float32, 4](fill=Float32(0.0))
        self.modal_rem_frames = StaticTuple[Int32, 4](fill=Int32(0))
        self.listener = Vec3f(0.0, 0.0, 0.0)
        self.fdtd_ir_len = 0
        self.fdtd_used_gpu = 0
        self.fdtd_estimated_rt60 = Float32(1.1)
        self.last_peak_lin = Float32(0.0)
        self.env_probe = AcousticEnvProbe.default_room()
        self.telemetry = AudioTelemetry.empty()
        self.spatial = SpatialAcousticProcessor()
        self.modal_metal = ModalSynthSimd()
        self.modal_stone = ModalSynthSimd()
        self.modal_wood = ModalSynthSimd()
        self.modal_glass = ModalSynthSimd()
        self.limiter = TruePeakLimiter()

    @staticmethod
    def empty() -> Self:
        return Self()


def verify_audio_layouts():
    comptime assert size_of[AudioVoice3D]() == 64, "AudioVoice3D must be 64 bytes"
    comptime assert size_of[AcousticEnvProbe]() == 64, "AcousticEnvProbe must be 64 bytes"
    comptime assert size_of[AudioTelemetry]() == 64, "AudioTelemetry must be 64 bytes"
    comptime assert size_of[FdtdBakeDesc]() == 64, "FdtdBakeDesc must be 64 bytes"


def _required_arena_bytes(sample_rate: Int, block_frames: Int) -> UInt64:
    var total = SpatialAcousticProcessor.required_bytes(sample_rate, block_frames)
    total += 4 * ModalSynthSimd.required_bytes(AUDIO_MODAL_MODES)
    total += TruePeakLimiter.required_bytes(sample_rate, 2, 3.0)
    total += align_up(AUDIO_MAX_VOICES * size_of[AudioVoice3D](), AUDIO_ALIGN)
    total += align_up(FDTD_IR_MAX_LEN * 4, AUDIO_ALIGN)
    total += 4 * align_up(block_frames * 4, AUDIO_ALIGN)
    total += align_up(block_frames * 2 * 4, AUDIO_ALIGN)
    total += 4096
    return UInt64((total + 4095) & ~4095)


def audio_world_init(
    mut world: MalphasAudioWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    sample_rate: Int = AUDIO_SAMPLE_RATE,
    block_frames: Int = AUDIO_BLOCK_FRAMES,
) -> Int32:
    """Allocates a single PAL AudioArena for 64 voices, FOA/HRTF, FDN, 4 modal banks & TruePeakLimiter."""
    audio_world_destroy(world, free_fn)
    if sample_rate < 8000 or sample_rate > 192000 or block_frames < 32 or block_frames > 1024:
        return -1

    var need = _required_arena_bytes(sample_rate, block_frames)
    var mem = alloc_fn(need, 64)
    if not mem:
        return -2
    var base = Int(mem.value())
    var arena = AudioArena(base, Int(need))

    world = MalphasAudioWorld()
    world.arena_base = UInt64(base)
    world.arena_bytes = need
    world.sample_rate = Int32(sample_rate)
    world.block_frames = Int32(block_frames)

    var rc = world.spatial.init_in_arena(arena, sample_rate, block_frames)
    if rc == PHX_AUD_OK:
        rc = world.modal_metal.init_in_arena(arena, sample_rate, AUDIO_MODAL_MODES, MAT_METAL)
    if rc == PHX_AUD_OK:
        rc = world.modal_stone.init_in_arena(arena, sample_rate, AUDIO_MODAL_MODES, MAT_STONE)
    if rc == PHX_AUD_OK:
        rc = world.modal_wood.init_in_arena(arena, sample_rate, AUDIO_MODAL_MODES, MAT_WOOD)
    if rc == PHX_AUD_OK:
        rc = world.modal_glass.init_in_arena(arena, sample_rate, AUDIO_MODAL_MODES, MAT_GLASS)
    if rc == PHX_AUD_OK:
        rc = world.limiter.init_in_arena(arena, sample_rate, 2, -1.0, 3.0, 50.0)

    world.voices_addr = arena.alloc_bytes(AUDIO_MAX_VOICES * size_of[AudioVoice3D](), AUDIO_ALIGN, True)
    world.ir_buf_addr = arena.alloc_f32(FDTD_IR_MAX_LEN, True)
    world.scratch_mono_addr = arena.alloc_f32(block_frames, True)
    world.er_feed_addr = arena.alloc_f32(block_frames, True)
    world.mix_l_addr = arena.alloc_f32(block_frames, True)
    world.mix_r_addr = arena.alloc_f32(block_frames, True)
    world.interleaved_addr = arena.alloc_f32(block_frames * 2, True)

    if rc != PHX_AUD_OK or world.interleaved_addr == 0 or world.voices_addr == 0:
        audio_world_destroy(world, free_fn)
        return -3

    world.enabled = 1
    return 0


def audio_world_destroy(mut world: MalphasAudioWorld, free_fn: FreePagesFn):
    if world.arena_base != 0 and world.arena_bytes > 0:
        free_fn(
            OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(world.arena_base)),
            world.arena_bytes,
        )
    world = MalphasAudioWorld()


def audio_reset_playback(mut world: MalphasAudioWorld):
    """Silences all voices, modal tails, and DSP delay lines in-place without reallocating."""
    guard world.enabled != 0 and world.arena_base != 0 and world.arena_bytes > 0 else:
        world.active_voice_count = 0
        world.modal_rem_frames = StaticTuple[Int32, 4](fill=Int32(0))
        world.last_peak_lin = Float32(0.0)
        return
    # The modal banks keep their loaded tables (FEM or procedural): only their state is cleared.
    # The spatial processor is the arena's first block, so it is rebuilt in place.
    var arena = AudioArena(Int(world.arena_base), Int(world.arena_bytes))
    var rc = world.spatial.init_in_arena(arena, Int(world.sample_rate), Int(world.block_frames))
    world.modal_metal.reset()
    world.modal_stone.reset()
    world.modal_wood.reset()
    world.modal_glass.reset()
    world.limiter.reset()
    zero_bytes(world.voices_addr, AUDIO_MAX_VOICES * size_of[AudioVoice3D]())
    world.modal_rem_frames = StaticTuple[Int32, 4](fill=Int32(0))
    world.active_voice_count = 0
    world.last_peak_lin = Float32(0.0)
    world.telemetry = AudioTelemetry.empty()
    world.enabled = 1 if rc == PHX_AUD_OK else 0


def _voice_attenuation(v: AudioVoice3D, listener: Vec3f) -> Float64:
    """Gain from distance and occlusion."""
    var dx = Float64(v.pos_x - listener.x)
    var dy = Float64(v.pos_y - listener.y)
    var dz = Float64(v.pos_z - listener.z)
    return min(1.0, 1.0 / (0.5 + sqrt(dx * dx + dy * dy + dz * dz))) * (1.0 - 0.65 * Float64(v.occlusion))


def audio_spawn_voice_3d(
    mut world: MalphasAudioWorld,
    entity_id: UInt64,
    pos: Vec3f,
    freq_hz: Float32,
    gain: Float32 = Float32(0.25),
    decay_per_sec: Float32 = Float32(1.8),
    looping: Bool = False,
) -> Int32:
    """Allocates a voice slot (0..63), recycling the quietest slot if all 64 voices are busy."""
    if world.voices_addr == 0:
        return -1
    var voices = Pointer[AudioVoice3D, MutUntrackedOrigin](unsafe_from_address=world.voices_addr)
    var slot = -1
    var quietest = 0
    var min_level = Float64(1e9)
    for i in range(AUDIO_MAX_VOICES):
        var v = voices[unsafe_offset=i]
        if v.active == 0:
            slot = i
            break
        var level = Float64(v.env * v.gain) * _voice_attenuation(v, world.listener)
        if level < min_level:
            min_level = level
            quietest = i
    if slot < 0:
        slot = quietest

    var f = freq_hz if (freq_hz >= Float32(40.0) and freq_hz <= Float32(14000.0)) else Float32(440.0)
    var g = gain if (gain >= Float32(0.0) and gain <= Float32(2.0)) else Float32(0.25)
    var d = decay_per_sec if decay_per_sec >= Float32(0.0) else Float32(1.8)
    var flg: UInt32 = VOICE_FLAG_LOOPING if looping else UInt32(0)
    voices[unsafe_offset=slot] = AudioVoice3D(
        entity_id, pos.x, pos.y, pos.z, f, Float32(0.0), g, Float32(1.0), d, Float32(0.0),
        UInt32(1), flg, AUDIO_MAT_STONE, UInt32(0), UInt32(0),
    )
    return Int32(slot)


def _modal_ring_frames(synth: ModalSynthSimd) -> Int32:
    """Frames until the slowest mode of a struck bank has decayed by 60 dB."""
    var a2 = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=synth.a2_addr)
    var min_a2 = Float32(0.0)  # a2 = -r^2 per sample
    for k in range(synth.num_modes):
        min_a2 = min(min_a2, a2[unsafe_offset=k])
    if min_a2 >= Float32(0.0):
        return 0
    return Int32(ceil(log(1000.0) / (-0.5 * log(-Float64(min_a2)))))


def audio_trigger_modal_impact(
    mut world: MalphasAudioWorld,
    material_id: Int32,
    pos: Vec3f,
    velocity: Float32 = Float32(0.85),
    pitch_scale: Float32 = Float32(1.0),
) -> Int32:
    """Strikes the physically modeled W=8 SIMD modal resonator bank for Metal/Stone/Wood/Glass."""
    if world.arena_base == 0:
        return -1
    var mat = Int(material_id)
    if mat < 0 or mat > 3:
        mat = Int(MAT_STONE)
    var vel = Float64(velocity)
    if vel < 0.05:
        vel = 0.05
    elif vel > 1.8:
        vel = 1.8
    var ps = Float64(pitch_scale)
    if ps < 0.35:
        ps = 0.35
    elif ps > 3.0:
        ps = 3.0

    world.modal_pos_x[mat] = pos.x
    world.modal_pos_y[mat] = pos.y
    world.modal_pos_z[mat] = pos.z
    if mat == Int(MAT_METAL):
        world.modal_metal.strike(vel, 0.31, ps)
        world.modal_rem_frames[mat] = _modal_ring_frames(world.modal_metal)
    elif mat == Int(MAT_STONE):
        world.modal_stone.strike(vel, 0.41, ps)
        world.modal_rem_frames[mat] = _modal_ring_frames(world.modal_stone)
    elif mat == Int(MAT_WOOD):
        world.modal_wood.strike(vel, 0.27, ps)
        world.modal_rem_frames[mat] = _modal_ring_frames(world.modal_wood)
    else:
        world.modal_glass.strike(vel, 0.37, ps)
        world.modal_rem_frames[mat] = _modal_ring_frames(world.modal_glass)
    return Int32(mat)


def _calibrate_probe_from_ir(mut world: MalphasAudioWorld, sample_rate: Int, num_steps: Int):
    """Extracts physical early reflections and RT60 decay from baked FDTD room impulse response."""
    if world.ir_buf_addr == 0 or num_steps < 32 or sample_rate <= 0:
        return
    var ir = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=world.ir_buf_addr)
    var total_e: Float64 = 0.0
    var early_e: Float64 = 0.0
    var early_lim = min(num_steps, max(16, (sample_rate * 25) // 1000))
    var peak_val: Float32 = 0.0
    var peak_idx = 0

    for t in range(num_steps):
        var s = ir[unsafe_offset=t]
        var a = -s if s < Float32(0.0) else s
        if a > peak_val:
            peak_val = a
            peak_idx = t
        var e = Float64(s) * Float64(s)
        total_e += e
        if t < early_lim:
            early_e += e

    if total_e <= 1e-12:
        return

    # Estimate RT60 from late-to-early energy decay slope across the baked FDTD window
    var late_e = max(total_e - early_e, 1e-12)
    var late_ratio = late_e / total_e
    var rt60_mid = 0.45 + 2.4 * late_ratio
    if rt60_mid < 0.35:
        rt60_mid = 0.35
    elif rt60_mid > 3.6:
        rt60_mid = 3.6

    var direct_ms = Float32(peak_idx) * Float32(1000.0) / Float32(sample_rate)
    var base_er = max(direct_ms + Float32(4.0), Float32(6.0))
    world.env_probe.rt60_low = Float32(rt60_mid * 1.18)
    world.env_probe.rt60_mid = Float32(rt60_mid)
    world.env_probe.rt60_high = Float32(rt60_mid * 0.72)
    world.env_probe.er_delay_ms_0 = base_er
    world.env_probe.er_delay_ms_1 = base_er + Float32(5.5)
    world.env_probe.er_delay_ms_2 = base_er + Float32(11.0)
    world.env_probe.er_delay_ms_3 = base_er + Float32(17.5)
    world.env_probe.early_gain = Float32(min(0.45, max(0.18, 0.20 + 0.30 * (early_e / total_e))))
    world.env_probe.late_gain = Float32(min(0.40, max(0.12, 0.14 + 0.32 * late_ratio)))
    world.fdtd_estimated_rt60 = Float32(rt60_mid)


def audio_bake_room_fdtd(
    mut world: MalphasAudioWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    audio_tbl_ptr: UInt64 = 0,
    nx: Int = 48,
    ny: Int = 48,
    nz: Int = 1,
    sample_rate: Int = 24000,
    num_steps: Int = 512,
) -> Int32:
    """Bakes a physical Sanctum room FDTD impulse response (Vulkan GPU preferred, W=8 SIMD CPU fallback)."""
    if world.ir_buf_addr == 0 or nx < 16 or ny < 16 or nz < 1:
        return -1
    var steps = min(num_steps, FDTD_IR_MAX_LEN)
    if steps < 32:
        steps = 32
    var is_3d = nz > 1
    var dx = fdtd_min_stable_dx(sample_rate, 3 if is_3d else 2) * 1.15
    var pml = 6
    var sx = nx // 3
    var sy = ny // 2
    var sz = nz // 2 if is_3d else 0
    var rx = (nx * 2) // 3
    var ry = ny // 2
    var rz = nz // 2 if is_3d else 0

    # 1. Try Vulkan GPU SPIR-V Compute 2D/3D FDTD via MalphasAudioTable when host provides GPU ICD
    if audio_tbl_ptr != 0:
        var vox_count = nx * ny * nz
        var vox_bytes = UInt64((vox_count + 4095) & ~4095)
        var vox_mem = alloc_fn(vox_bytes, 64)
        if vox_mem:
            var vox = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(vox_mem.value()))
            zero_bytes(Int(vox_mem.value()), vox_count)
            var m = pml + 2
            for z in range(nz):
                for y in range(ny):
                    for x in range(nx):
                        var on_wall = (
                            (x == m or x == nx - 1 - m) and y >= m and y <= ny - 1 - m
                        ) or (
                            (y == m or y == ny - 1 - m) and x >= m and x <= nx - 1 - m
                        )
                        if on_wall:
                            vox[unsafe_offset=(z * ny + y) * nx + x] = UInt8(1)
            var desc = FdtdBakeDesc(
                UInt32(nx), UInt32(ny), UInt32(nz),
                UInt32(sample_rate), UInt32(steps), UInt32(pml),
                UInt32(sx), UInt32(sy), UInt32(sz),
                UInt32(rx), UInt32(ry), UInt32(rz),
                Float32(dx), Float32(343.0), UInt32(1), UInt32(0),
            )
            var tbl = Pointer[AudioTable, ImmAnyOrigin](unsafe_from_address=Int(audio_tbl_ptr))[]
            var ir_ptr = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=world.ir_buf_addr)
            var vox_opt = Optional[Pointer[UInt8, ImmAnyOrigin]](
                Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(vox_mem.value()))
            )
            var d_ref = Pointer(to=desc)
            var g_rc = tbl.bake_fdtd_ir(
                tbl.ctx,
                OpaquePointer[ImmAnyOrigin](unsafe_from_address=Int(d_ref)),
                vox_opt,
                ir_ptr,
            )
            _ = d_ref[].nx
            free_fn(vox_mem.value(), vox_bytes)
            if g_rc == 0:
                world.fdtd_ir_len = UInt32(steps)
                world.fdtd_used_gpu = 1
                _calibrate_probe_from_ir(world, sample_rate, steps)
                return 0

    # 2. Deterministic W=8 SIMD CPU FDTD fallback (freestanding PAL arena, zero leaks)
    var need = UInt64((Fdtd2DSolver.required_bytes(nx, ny) + 4095) & ~4095)
    var mem = alloc_fn(need, 64)
    if not mem:
        return -2
    var arena = AudioArena(Int(mem.value()), Int(need))
    var solver = Fdtd2DSolver()
    var rc = solver.init_in_arena(arena, nx, ny, sample_rate, dx, pml, 0.12)
    if rc == PHX_AUD_OK:
        solver.add_room_walls(pml + 2, UInt8(1))
        rc = solver.bake_impulse_response(sx, sy, rx, ry, world.ir_buf_addr, steps, True)
    free_fn(mem.value(), need)
    if rc != PHX_AUD_OK:
        return rc

    world.fdtd_ir_len = UInt32(steps)
    world.fdtd_used_gpu = 0
    _calibrate_probe_from_ir(world, sample_rate, steps)
    return 0


def _encode_modal_bank(
    mut world: MalphasAudioWorld,
    mat: Int,
    n: Int,
    listener_pos: Vec3f,
    er_feed: Pointer[Float32, MutUntrackedOrigin],
):
    var ring = Int(world.modal_rem_frames[mat])
    if ring <= 0:
        return
    # Stop on the exact frame, then clear the state so a later strike does not replay it.
    var live = min(n, ring)
    zero_bytes(world.scratch_mono_addr, n * 4)
    if mat == Int(MAT_METAL):
        world.modal_metal.process_mono(world.scratch_mono_addr, live)
        if live == ring:
            world.modal_metal.reset()
    elif mat == Int(MAT_STONE):
        world.modal_stone.process_mono(world.scratch_mono_addr, live)
        if live == ring:
            world.modal_stone.reset()
    elif mat == Int(MAT_WOOD):
        world.modal_wood.process_mono(world.scratch_mono_addr, live)
        if live == ring:
            world.modal_wood.reset()
    else:
        world.modal_glass.process_mono(world.scratch_mono_addr, live)
        if live == ring:
            world.modal_glass.reset()

    var dx = Float64(world.modal_pos_x[mat] - listener_pos.x)
    var dy = Float64(world.modal_pos_y[mat] - listener_pos.y)
    var dz = Float64(world.modal_pos_z[mat] - listener_pos.z)
    var dist = sqrt(dx * dx + dy * dy + dz * dz)
    var inv_d = 1.0 / max(dist, 0.25)
    var att = min(1.0, 1.0 / (0.6 + dist))
    world.spatial.foa.encode_source_add(
        world.scratch_mono_addr, n, -dz * inv_d, -dx * inv_d, dy * inv_d, att
    )
    var sm = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=world.scratch_mono_addr)
    var a32 = Float32(att)
    for i in range(n):
        er_feed[unsafe_offset=i] = sanitize_f32_scalar(er_feed[unsafe_offset=i] + sm[unsafe_offset=i] * a32)
    world.modal_rem_frames[mat] = Int32(ring - live)


def _render_spatial_voices(
    mut world: MalphasAudioWorld,
    n: Int,
    inv_sr: Float32,
    listener_pos: Vec3f,
    er_feed: Pointer[Float32, MutUntrackedOrigin],
) -> UInt32:
    var voices = Pointer[AudioVoice3D, MutUntrackedOrigin](unsafe_from_address=world.voices_addr)
    var sm = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=world.scratch_mono_addr)
    var active_cnt: UInt32 = 0
    for vi in range(AUDIO_MAX_VOICES):
        var v = voices[unsafe_offset=vi]
        if v.active == 0:
            continue
        active_cnt += 1
        var dx = Float64(v.pos_x - listener_pos.x)
        var dy = Float64(v.pos_y - listener_pos.y)
        var dz = Float64(v.pos_z - listener_pos.z)
        var dist = sqrt(dx * dx + dy * dy + dz * dz)
        var inv_d = 1.0 / max(dist, 0.25)
        var att = _voice_attenuation(v, listener_pos)
        var dphi = AUDIO_TWO_PI * v.freq_hz * inv_sr
        var decay_step = Float32(exp(-Float64(v.decay_per_sec) * Float64(inv_sr))) if (v.flags & VOICE_FLAG_LOOPING) == 0 else Float32(1.0)
        var ph = v.phase
        var env = v.env
        var g = v.gain
        for i in range(n):
            var s = (sin(ph) + Float32(0.25) * sin(ph * Float32(2.0))) * g * env
            sm[unsafe_offset=i] = sanitize_f32_scalar(s)
            ph += dphi
            if ph >= AUDIO_TWO_PI:
                ph -= AUDIO_TWO_PI
            env *= decay_step
        v.phase = ph
        v.env = env
        if (v.flags & VOICE_FLAG_LOOPING) == 0 and env < Float32(1e-4):
            v.active = 0
        voices[unsafe_offset=vi] = v
        world.spatial.foa.encode_source_add(
            world.scratch_mono_addr, n, -dz * inv_d, -dx * inv_d, dy * inv_d, att
        )
        var a32 = Float32(att)
        for i in range(n):
            er_feed[unsafe_offset=i] = sanitize_f32_scalar(er_feed[unsafe_offset=i] + sm[unsafe_offset=i] * a32)
    return active_cnt


def _render_room_reflections_and_reverb(
    mut world: MalphasAudioWorld,
    n: Int,
    listener_yaw: Float32,
    listener_pitch: Float32,
    er_feed: Pointer[Float32, MutUntrackedOrigin],
):
    var sm = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=world.scratch_mono_addr)
    var er_buf = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=world.spatial.er_buf_addr)
    var er_mask = world.spatial.er_mask
    var er_w = world.spatial.er_write
    for i in range(n):
        er_buf[unsafe_offset=(er_w + i) & er_mask] = er_feed[unsafe_offset=i]

    var probe = world.env_probe
    var sr_ms = Float64(world.sample_rate) * 0.001
    var er_g = Float64(probe.early_gain) * 0.25
    if er_g > 1e-5:
        var delays: Array[Float32, 4] = [
            probe.er_delay_ms_0, probe.er_delay_ms_1, probe.er_delay_ms_2, probe.er_delay_ms_3
        ]
        var azims: Array[Float32, 4] = [
            probe.er_azim_rad_0, probe.er_azim_rad_1, probe.er_azim_rad_2, probe.er_azim_rad_3
        ]
        for t in range(4):
            var ds = Int(Float64(delays[t]) * sr_ms)
            if ds < 1:
                ds = 1
            elif ds >= world.spatial.er_cap - n:
                ds = world.spatial.er_cap - n - 1
            for i in range(n):
                sm[unsafe_offset=i] = er_buf[unsafe_offset=(er_w + i - ds) & er_mask]
            var az = Float64(azims[t])
            world.spatial.foa.encode_source_add(world.scratch_mono_addr, n, cos(az), sin(az), 0.0, er_g)
    world.spatial.er_write = (er_w + n) & er_mask

    world.spatial.foa.rotate_listener(Float64(listener_yaw), Float64(listener_pitch), 0.0, n)
    if world.spatial.use_binaural:
        world.spatial.binaural.decode_binaural(world.spatial.foa, world.mix_l_addr, world.mix_r_addr, n)
    else:
        FoaBinauralDecoder.decode_stereo_fallback(world.spatial.foa, world.mix_l_addr, world.mix_r_addr, n)

    var late_g = probe.late_gain
    if late_g > Float32(1e-5):
        var ml = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=world.mix_l_addr)
        var mr = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=world.mix_r_addr)
        world.spatial.fdn.set_rt60(Float64(probe.rt60_low), Float64(probe.rt60_mid), Float64(probe.rt60_high))
        var sl = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=world.spatial.scratch_l_addr)
        var sr_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=world.spatial.scratch_r_addr)
        for i in range(n):
            var s = er_feed[unsafe_offset=i]
            sl[unsafe_offset=i] = s
            sr_p[unsafe_offset=i] = s
        world.spatial.fdn.process_planar_stereo(world.spatial.scratch_l_addr, world.spatial.scratch_r_addr, n)
        for i in range(n):
            ml[unsafe_offset=i] = sanitize_f32_scalar(ml[unsafe_offset=i] + sl[unsafe_offset=i] * late_g)
            mr[unsafe_offset=i] = sanitize_f32_scalar(mr[unsafe_offset=i] + sr_p[unsafe_offset=i] * late_g)


def audio_render_block(
    mut world: MalphasAudioWorld,
    listener_pos: Vec3f,
    listener_yaw: Float32,
    listener_pitch: Float32,
    out_interleaved_addr: Int,
    num_frames: Int = AUDIO_BLOCK_FRAMES,
) -> Int32:
    """Renders up to 64 spatial voices + 4 modal banks -> FOA -> HRTF + FDN -> -1.0 dBTP True-Peak Limiter."""
    if world.arena_base == 0 or out_interleaved_addr == 0 or num_frames <= 0:
        return -1
    var n = min(num_frames, Int(world.block_frames))
    var inv_sr = Float32(1.0) / Float32(world.sample_rate)
    world.listener = listener_pos

    world.spatial.foa.clear(n)
    zero_bytes(world.er_feed_addr, n * 4)
    zero_bytes(world.mix_l_addr, n * 4)
    zero_bytes(world.mix_r_addr, n * 4)

    var er_feed = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=world.er_feed_addr)
    var active_cnt = _render_spatial_voices(world, n, inv_sr, listener_pos, er_feed)
    for mat in range(4):
        _encode_modal_bank(world, mat, n, listener_pos, er_feed)
        if world.modal_rem_frames[mat] > 0:
            active_cnt += 1
    _render_room_reflections_and_reverb(world, n, listener_yaw, listener_pitch, er_feed)

    var ml = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=world.mix_l_addr)
    var mr = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=world.mix_r_addr)
    var out = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=out_interleaved_addr)
    for i in range(n):
        out[unsafe_offset=i * 2 + 0] = ml[unsafe_offset=i]
        out[unsafe_offset=i * 2 + 1] = mr[unsafe_offset=i]
    _ = world.limiter.process_interleaved(out_interleaved_addr, out_interleaved_addr, n)

    var pk: Float32 = 0.0
    for i in range(n * 2):
        var a = out[unsafe_offset=i]
        if a < Float32(0.0):
            a = -a
        if a > pk:
            pk = a
    world.last_peak_lin = pk
    world.active_voice_count = active_cnt
    world.blocks_rendered += 1
    return Int32(n)


def audio_tick_host(
    mut world: MalphasAudioWorld,
    frame: FrameState,
    listener_pos: Vec3f,
    listener_yaw: Float32,
    listener_pitch: Float32,
    max_blocks: Int = -1,
    paused: Bool = False,
) -> UInt32:
    """Opens PAL hardware stream on demand, tops up the wait-free SPSC ring, and refreshes telemetry."""
    if world.enabled == 0 or world.arena_base == 0 or frame.io_table_ptr == 0:
        return 0
    var io_tbl = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[]
    if io_tbl.audio_table_ptr == 0:
        return 0
    var tbl = Pointer[AudioTable, ImmAnyOrigin](unsafe_from_address=Int(io_tbl.audio_table_ptr))[]

    # Freeze voices for any pause length. Reopening discards queued PCM and primes a fresh ring.
    if paused:
        if world.stream_opened != 0:
            tbl.close_stream(tbl.ctx)
            world.stream_opened = 0
        return 0

    if world.stream_opened == 0:
        if tbl.open_stream(tbl.ctx, UInt32(world.sample_rate), UInt32(2), AUDIO_BACKEND_AUTO) == 0:
            world.stream_opened = 1
        else:
            return 0

    # Read the C result from arena scratch before rendering overwrites it.
    var tel_ref = OpaquePointer[MutUntrackedOrigin](unsafe_from_address=world.interleaved_addr)
    if tbl.get_telemetry(tbl.ctx, tel_ref) != 0:
        return 0
    world.telemetry = tel_ref.unsafe_bitcast[AudioTelemetry]()[]

    # Cover the next graphics interval plus one PAL callback. Only enqueue complete blocks.
    var dt = frame.dt_seconds if frame.dt_seconds > 0 else Float32(1.0 / 30.0)
    var target = min(Float32(_AUDIO_RING_FRAMES), dt * Float32(world.sample_rate) + Float32(AUDIO_BLOCK_FRAMES))
    var fill = Int(world.telemetry.ring_fill_frames)
    var blk_n = Int(world.block_frames)
    var budget = min((Int(ceil(target)) - fill + blk_n - 1) // blk_n, (_AUDIO_RING_FRAMES - fill) // blk_n)
    if max_blocks >= 0:
        budget = min(budget, max_blocks)
    var pushed_total: UInt32 = 0
    for _ in range(budget):
        if audio_render_block(world, listener_pos, listener_yaw, listener_pitch, world.interleaved_addr, blk_n) <= 0:
            break
        var p = tbl.push_pcm(
            tbl.ctx,
            Pointer[Float32, ImmAnyOrigin](unsafe_from_address=world.interleaved_addr),
            UInt32(blk_n),
        )
        pushed_total += p
        if p < UInt32(blk_n):
            break
    return pushed_total
