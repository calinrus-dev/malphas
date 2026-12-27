"""Standalone verification for FEM Modal Impact Synthesis (`modules/audio/modal_synth.mojo`)."""

from std.benchmark import keep
from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import assert_almost_equal, assert_equal, assert_raises, assert_true
from abi.host import HostIoTable
from audio import (
    AUDIO_BLOCK_FRAMES,
    AUDIO_MAT_GLASS,
    AUDIO_MAT_METAL,
    AUDIO_MAT_STONE,
    AUDIO_MAT_WOOD,
    AUDIO_SAMPLE_RATE,
    EarlyReflectionBank,
    GEOM_BAR_BEAM,
    GEOM_HOLLOW_CYLINDER,
    MAT_BRONZE_BELL,
    MAT_OAK_WOOD,
    MAT_STEEL,
    MalphasAudioWorld,
    ModalBank,
    ModalImpactVoice,
    ROOM_GOTHIC_CATHEDRAL,
    ROOM_SANCTUM_CHAMBER,
    ROOM_SMALL_BEDROOM,
    ZONE_CENTER,
    ZONE_CORNER,
    ZONE_EDGE,
    audio_apply_fdtd_room_reflections,
    audio_apply_fem_modal_bank,
    audio_apply_fem_modal_bytes,
    audio_mount_default_acoustics,
    audio_play_foley,
    audio_render_block,
    audio_reset_playback,
    audio_trigger_modal_impact,
    audio_world_destroy,
    audio_world_init,
)
from audio.audio import audio_spawn_voice_3d
from audio.modal_synth import FEM_GAIN_SUM, MODAL_MODES
from audio.modal_voices import MODAL_VOICES_PER_MATERIAL
from foley import FoleyKind
from math.vec import Vec3f


def _test_alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["malloc", Int](Int(size_bytes) + 64)
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def _test_free(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def _host_read_file_c(
    path_cstr: Pointer[UInt8, ImmAnyOrigin],
    dst: OpaquePointer[MutUntrackedOrigin],
    max_bytes: UInt64,
    out_size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    var mode = StaticString("rb\0")
    var fp = external_call["fopen", Int](path_cstr, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(mode.unsafe_ptr())))
    if fp == 0:
        return -1
    var n = external_call["fread", UInt64](dst, UInt64(1), max_bytes, fp)
    _ = external_call["fclose", Int32](fp)
    out_size[] = n
    return 0


def _host_write_file_noop(
    path_cstr: Pointer[UInt8, ImmAnyOrigin],
    src: OpaquePointer[ImmAnyOrigin],
    byte_len: UInt64,
    flags: UInt32,
) abi("C") -> Int32:
    return -1


def _read_file_bytes(path: String) raises -> List[UInt8]:
    with open(path, "r") as f:
        var s = f.read_bytes()
        return s^


def _mounted_world() raises -> MalphasAudioWorld:
    var world = MalphasAudioWorld.empty()
    assert_equal(audio_world_init(world, _test_alloc, _test_free, AUDIO_SAMPLE_RATE, AUDIO_BLOCK_FRAMES), Int32(0))
    var io = HostIoTable(_host_read_file_c, _host_write_file_noop, 0, 0, 0)
    var mask = audio_mount_default_acoustics(
        world, UInt64(Int(Pointer(to=io))), _test_alloc, _test_free, ROOM_SANCTUM_CHAMBER
    )
    keep(io)
    assert_equal(mask, Int32(3))
    return world^


def _render(mut world: MalphasAudioWorld, frames: Int, block: Int) raises -> List[Float32]:
    var out = List[Float32](length=frames * 2, fill=Float32(0.0))
    var done = 0
    while done < frames:
        var n = min(block, frames - done)
        var addr = Int(out.unsafe_ptr()) + done * 8
        assert_equal(audio_render_block(world, Vec3f(0.0, 0.0, 0.0), Float32(0.0), Float32(0.0), addr, n), Int32(n))
        done += n
    return out^


def _assert_same_audio(a: List[Float32], b: List[Float32]) raises:
    assert_equal(len(a), len(b))
    for i in range(len(a)):
        assert_equal(a[i], b[i])


def _check_voices(
    world: MalphasAudioWorld, material: Int32, freqs: List[Float32], decays: List[Float32], edge: List[Int]
) raises:
    for i in range(MODAL_VOICES_PER_MATERIAL):
        ref synth = world.modal.value()[].synths[Int(material) * MODAL_VOICES_PER_MATERIAL + i]
        var f = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=synth.base_freq_addr)
        var tau = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=synth.base_tau_addr)
        var amp = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=synth.base_amp_addr)
        var sum = Float32(0.0)
        for k in range(MODAL_MODES):
            sum += amp[unsafe_offset=k]
        assert_almost_equal(sum, FEM_GAIN_SUM, atol=1e-5)
        for k in range(len(freqs)):
            assert_almost_equal(f[unsafe_offset=k], freqs[k], atol=0.006)
            assert_almost_equal(tau[unsafe_offset=k], 1.0 / decays[k], rtol=0.001)
            assert_almost_equal(amp[unsafe_offset=k] / amp[], Float32(edge[k]) / Float32(edge[0]), atol=1e-6)


def _test_startup_banks() raises:
    # Fundamentals are the baker's own `fem_modal_summary` in phoenix_acoustics_manifest.json.
    # Upper modes and edge gains are pinned from the 192-byte records.
    var world = _mounted_world()
    _check_voices(world, AUDIO_MAT_METAL, [303.42, 467.0, 824.91, 1038.02], [1.236, 2.107, 5.301, 8.044], [255, 252, 254, 80])
    _check_voices(world, AUDIO_MAT_STONE, [275.18, 420.51], [6.289, 10.679], [255, 252])
    _check_voices(world, AUDIO_MAT_WOOD, [236.98, 368.17], [14.205, 24.392], [255, 252])
    _check_voices(world, AUDIO_MAT_GLASS, [324.2, 492.82], [1.072, 1.888], [255, 252])
    audio_world_destroy(world, _test_free)


def _test_reset_keeps_banks() raises:
    var used = _mounted_world()
    var fresh = _mounted_world()
    for mat in range(4):
        _ = audio_trigger_modal_impact(used, Int32(mat), Vec3f(1.0, 0.0, 0.0), 1.8, 1.0)
    _ = audio_spawn_voice_3d(used, 1, Vec3f(0.0, 1.0, 0.0), 440.0, 0.5, 0.0, True)
    _ = audio_play_foley(used, FoleyKind.pickup_chime, Vec3f(0.0, 1.0, 0.0))
    _ = _render(used, 4096, AUDIO_BLOCK_FRAMES)
    audio_reset_playback(used)
    _ = audio_trigger_modal_impact(used, AUDIO_MAT_METAL, Vec3f(1.0, 0.0, 0.0), 0.9, 1.0)
    _ = audio_trigger_modal_impact(fresh, AUDIO_MAT_METAL, Vec3f(1.0, 0.0, 0.0), 0.9, 1.0)
    _assert_same_audio(_render(used, 9600, AUDIO_BLOCK_FRAMES), _render(fresh, 9600, AUDIO_BLOCK_FRAMES))
    audio_world_destroy(used, _test_free)
    audio_world_destroy(fresh, _test_free)


def _test_ring_out() raises:
    # A voice rings until its slowest mode is 60 dB down: ln(1000) * 48000 / decay frames.
    var a = _mounted_world()
    var b = _mounted_world()
    _ = audio_trigger_modal_impact(a, AUDIO_MAT_STONE, Vec3f(1.0, 0.0, 0.0), 1.0, 1.0)
    _ = audio_trigger_modal_impact(b, AUDIO_MAT_STONE, Vec3f(1.0, 0.0, 0.0), 1.0, 1.0)
    var stone = Int(AUDIO_MAT_STONE) * MODAL_VOICES_PER_MATERIAL
    assert_almost_equal(Float64(a.modal.value()[].frames_left[stone]), 52723.0, atol=100.0)
    # The cut falls on the same frame for blocks of any number of control steps.
    _assert_same_audio(_render(a, 57600, AUDIO_BLOCK_FRAMES), _render(b, 57600, 96))
    assert_equal(a.active_voice_count, UInt32(0))
    audio_world_destroy(a, _test_free)
    audio_world_destroy(b, _test_free)


def _peak(samples: List[Float32]) -> Float32:
    var peak = Float32(0.0)
    for s in samples:
        peak = max(peak, abs(s))
    return peak


def _test_four_strikes_at_once_leave_headroom() raises:
    # Issue #275: one strike per material at full speed, 1 m ahead, took the limiter down to 0.31. To one side they are
    # louder in the near ear.
    for spot in [(Vec3f(0.0, 0.0, -1.0), Float64(0.95)), (Vec3f(1.0, 0.0, 0.0), Float64(0.65))]:
        var world = _mounted_world()
        for material in range(4):
            _ = audio_trigger_modal_impact(world, Int32(material), spot[0], 1.8)
        var gain = Float64(1.0)
        var peak = Float32(0.0)
        for _ in range(300):  # 0.2 s, one control step at a time, so that the gain is read before it recovers
            peak = max(peak, _peak(_render(world, 32, 32)))
            gain = min(gain, world.limiter.gain_cur)
        assert_true(gain > spot[1], String(gain))
        assert_true(peak > 0.3 and peak < 0.8913, String(peak))  # The ceiling is -1 dBTP.
        audio_world_destroy(world, _test_free)

    # One of them alone still peaks above -20 dBFS.
    var world = _mounted_world()
    _ = audio_trigger_modal_impact(world, AUDIO_MAT_METAL, Vec3f(0.0, 0.0, -1.0), 1.8)
    var alone = _peak(_render(world, 9600, AUDIO_BLOCK_FRAMES))
    assert_true(alone > 0.1, String(alone))
    audio_world_destroy(world, _test_free)


def _test_hostile_modal_bytes(valid: List[UInt8]) raises:
    # (offset, bytes): object count 0xFFFFFFFF, NaN frequency, negative decay; last case drops one byte.
    var offsets: List[Int] = [4, 12, 19, 0]
    var patches: List[List[UInt8]] = [[255, 255, 255, 255], [0, 0, 192, 127], [191], []]
    var world = MalphasAudioWorld.empty()
    assert_equal(audio_world_init(world, _test_alloc, _test_free, AUDIO_SAMPLE_RATE, AUDIO_BLOCK_FRAMES), Int32(0))
    for i in range(len(patches)):
        var data = valid.copy()
        for j in range(len(patches[i])):
            data[offsets[i] + j] = patches[i][j]
        if len(patches[i]) == 0:
            _ = data.pop()
        with assert_raises():
            _ = ModalBank.load_bytes(data)
        var ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(data.unsafe_ptr()))
        # Only the mounted objects are decoded in place, so a bad value must sit in one of them.
        assert_equal(audio_apply_fem_modal_bytes(world, ptr, len(data), GEOM_BAR_BEAM, ZONE_EDGE), Int32(-2))
        _ = len(data)
    audio_world_destroy(world, _test_free)


def _test_room_reverb_time() raises:
    var manifest = open("assets/acoustics/phoenix_acoustics_manifest.json", "r").read()
    var world = _mounted_world()
    assert_almost_equal(world.env_probe.rt60_mid, Float32(2.3), atol=1e-4)
    var bank = EarlyReflectionBank.load_bytes(_read_file_bytes("assets/acoustics/phoenix_early_reflections.bin"))
    var rooms = manifest[byte=manifest.find("\"fdtd_rooms\""):].split("\"rt60_s\": ")
    for room in range(bank.count):
        assert_equal(audio_apply_fdtd_room_reflections(world, bank, room), Int32(0))
        var baked = rooms[room + 1]
        assert_almost_equal(Float64(world.env_probe.rt60_mid), atof(baked[byte=: baked.find(",")]), atol=1e-4)
    audio_world_destroy(world, _test_free)


def _test_a_full_mixer_drops_the_least_audible_voice() raises:
    var world = _mounted_world()
    _ = _render(world, AUDIO_BLOCK_FRAMES, AUDIO_BLOCK_FRAMES)
    # Slot 0 is loud and near, slot 1 quiet and near, slot 2 loud and 400 m away.
    for i in range(64):
        var gain = Float32(0.05) if i == 1 else Float32(1.0)
        var z = Float32(-400.0) if i == 2 else Float32(-1.0)
        assert_equal(audio_spawn_voice_3d(world, UInt64(i + 1), Vec3f(0, 0, z), 440.0, gain, 0.0, True), Int32(i))
    assert_equal(audio_spawn_voice_3d(world, 65, Vec3f(0, 0, -1), 440.0, 1.0, 0.0, True), Int32(2))
    assert_equal(audio_spawn_voice_3d(world, 66, Vec3f(0, 0, -1), 440.0, 1.0, 0.0, True), Int32(1))
    audio_world_destroy(world, _test_free)


def main() raises:
    _test_startup_banks()
    _test_room_reverb_time()
    _test_a_full_mixer_drops_the_least_audible_voice()
    _test_reset_keeps_banks()
    _test_ring_out()
    _test_four_strikes_at_once_leave_headroom()
    _test_hostile_modal_bytes(_read_file_bytes("assets/acoustics/phoenix_fem_modal_72.bin"))

    var raw = _read_file_bytes("assets/acoustics/phoenix_fem_modal_72.bin")
    var bank = ModalBank.load_bytes(raw)
    assert_equal(bank.count, 72)

    var idx_steel = bank.preset_index(GEOM_BAR_BEAM, MAT_STEEL)
    var idx_wood = bank.preset_index(GEOM_BAR_BEAM, MAT_OAK_WOOD)
    var idx_bell = bank.preset_index(GEOM_HOLLOW_CYLINDER, MAT_BRONZE_BELL)

    # Verify real physical eigenvalue separation: steel rings longer than oak wood (decay ratio > 5x)
    var d_steel = bank.presets[idx_steel].decays_s[0]
    var d_wood = bank.presets[idx_wood].decays_s[0]
    assert_true(d_wood > d_steel * Float32(5.0))

    # Synthesize 4800 samples (100 ms @ 48 kHz) for center vs edge strikes and verify distinct waveforms
    var v_center = ModalImpactVoice()
    var v_edge = ModalImpactVoice()
    v_center.strike(bank.presets[idx_bell], Float32(6.0), Float32(1.0), ZONE_CENTER)
    v_edge.strike(bank.presets[idx_bell], Float32(6.0), Float32(1.0), ZONE_EDGE)

    var e_center = Float32(0.0)
    var e_edge = Float32(0.0)
    var diff_e = Float32(0.0)
    for _ in range(4800):
        var sc = v_center.step_sample()
        var se = v_edge.step_sample()
        e_center += sc * sc
        e_edge += se * se
        var d = sc - se
        diff_e += d * d
    assert_true(e_center > Float32(0.01) and e_edge > Float32(0.01))
    assert_true(diff_e > Float32(0.001))

    # Verify steel tail retains much more energy after 200 ms than damped oak wood
    var v_st = ModalImpactVoice()
    var v_wd = ModalImpactVoice()
    v_st.strike(bank.presets[idx_steel], Float32(8.0), Float32(1.0), ZONE_CORNER)
    v_wd.strike(bank.presets[idx_wood], Float32(8.0), Float32(1.0), ZONE_CORNER)
    var tail_st = Float32(0.0)
    var tail_wd = Float32(0.0)
    for n in range(9600):
        var a = v_st.step_sample()
        var b = v_wd.step_sample()
        if n >= 7200:
            tail_st += a * a
            tail_wd += b * b
    assert_true(tail_st > tail_wd * Float32(10.0))

    # Live MalphasAudioWorld integration: load 72-object FEM bank + 18-room FDTD reflection bank and render stereo blocks
    var er_raw = _read_file_bytes("assets/acoustics/phoenix_early_reflections.bin")
    var er_bank = EarlyReflectionBank.load_bytes(er_raw)
    assert_equal(er_bank.count, 18)

    var world = MalphasAudioWorld.empty()
    assert_equal(audio_world_init(world, _test_alloc, _test_free, AUDIO_SAMPLE_RATE, AUDIO_BLOCK_FRAMES), Int32(0))
    assert_equal(audio_apply_fem_modal_bank(world, bank, GEOM_BAR_BEAM, ZONE_EDGE), Int32(0))
    assert_equal(audio_apply_fdtd_room_reflections(world, er_bank, ROOM_GOTHIC_CATHEDRAL), Int32(0))
    assert_true(world.env_probe.er_delay_ms_0 > Float32(1.0) and world.env_probe.er_delay_ms_3 > world.env_probe.er_delay_ms_0)

    # Verify live stereo render of FEM-loaded steel vs wood impact through FOA/HRTF + FDN pipeline
    assert_equal(audio_trigger_modal_impact(world, AUDIO_MAT_METAL, Vec3f(1.5, 0.0, -2.0), Float32(1.0), Float32(1.0)), AUDIO_MAT_METAL)
    var out_lr = List[Float32](length=AUDIO_BLOCK_FRAMES * 2, fill=Float32(0.0))
    var world_rms = Float32(0.0)
    for _ in range(16):
        var rendered = audio_render_block(
            world,
            Vec3f(0.0, 0.0, 0.0),
            Float32(0.0),
            Float32(0.0),
            Int(out_lr.unsafe_ptr()),
            AUDIO_BLOCK_FRAMES,
        )
        assert_equal(rendered, Int32(AUDIO_BLOCK_FRAMES))
        for i in range(AUDIO_BLOCK_FRAMES * 2):
            world_rms += out_lr[i] * out_lr[i]
    assert_true(world_rms > Float32(1e-4))

    assert_equal(audio_apply_fdtd_room_reflections(world, er_bank, ROOM_SMALL_BEDROOM), Int32(0))
    assert_equal(audio_trigger_modal_impact(world, AUDIO_MAT_WOOD, Vec3f(-1.0, 0.0, -1.5), Float32(0.9), Float32(1.0)), AUDIO_MAT_WOOD)

    # Verify freestanding HostIoTable startup mount loads both FEM modal & FDTD early-reflection banks cleanly
    var io = HostIoTable(_host_read_file_c, _host_write_file_noop, 0, 0, 0)
    var mounted_mask = audio_mount_default_acoustics(
        world, UInt64(Int(Pointer(to=io))), _test_alloc, _test_free, ROOM_SANCTUM_CHAMBER
    )
    keep(io)
    assert_equal(mounted_mask, Int32(3))
    assert_true(world.env_probe.er_delay_ms_0 > Float32(1.0))

    audio_world_destroy(world, _test_free)
    print(
        "PASS FEM MODAL SYNTH | objects=72 rooms=18 | steel_d0=",
        d_steel,
        "wood_d0=",
        d_wood,
        "tail_ratio=",
        tail_st / max(tail_wd, Float32(1e-9)),
        "live_rms=",
        world_rms,
    )
