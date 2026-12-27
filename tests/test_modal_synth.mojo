"""Standalone verification for FEM Modal Impact Synthesis (`modules/audio/modal_synth.mojo`)."""

from std.benchmark import keep
from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import assert_almost_equal, assert_equal, assert_true
from abi.host import HostIoTable
from audio import (
    AUDIO_BLOCK_FRAMES,
    AUDIO_MAT_GLASS,
    AUDIO_MAT_METAL,
    AUDIO_MAT_STONE,
    AUDIO_MAT_WOOD,
    AUDIO_SAMPLE_RATE,
    GEOM_BAR_BEAM,
    MalphasAudioWorld,
    ROOM_SANCTUM_CHAMBER,
    ZONE_CENTER,
    ZONE_EDGE,
    audio_apply_fdtd_room_bytes,
    audio_apply_fem_modal_bytes,
    audio_mount_default_acoustics,
    audio_play_foley,
    audio_render_block,
    audio_reset_playback,
    audio_trigger_modal_impact,
    audio_world_destroy,
    audio_world_init,
)
from audio.modal_synth import FEM_GAIN_SUM, MODAL_MODES, ROOM_COUNT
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


comptime FEM_BANK = StaticString("assets/acoustics/phoenix_fem_modal_72.bin")


def _bytes_ptr(data: List[UInt8]) -> Pointer[UInt8, ImmAnyOrigin]:
    return Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(data.unsafe_ptr()))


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
    world: MalphasAudioWorld, material: Int32, freqs: List[Float32], decays: List[Float32], gains: List[Int]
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
            assert_almost_equal(amp[unsafe_offset=k] / amp[], Float32(gains[k]) / Float32(gains[0]), atol=1e-6)


def _test_startup_banks() raises:
    # Fundamentals are the baker's own `fem_modal_summary` in phoenix_acoustics_manifest.json.
    # Upper modes and edge gains are pinned from the 192-byte records.
    var world = _mounted_world()
    _check_voices(world, AUDIO_MAT_METAL, [303.42, 467.0, 824.91, 1038.02], [1.236, 2.107, 5.301, 8.044], [255, 252, 254, 80])
    _check_voices(world, AUDIO_MAT_STONE, [275.18, 420.51], [6.289, 10.679], [255, 252])
    _check_voices(world, AUDIO_MAT_WOOD, [236.98, 368.17], [14.205, 24.392], [255, 252])
    _check_voices(world, AUDIO_MAT_GLASS, [324.2, 492.82], [1.072, 1.888], [255, 252])
    # The third and the fourth mode of a bar do not move at its center.
    var bank = _read_file_bytes(FEM_BANK)
    assert_equal(audio_apply_fem_modal_bytes(world, _bytes_ptr(bank), len(bank), GEOM_BAR_BEAM, ZONE_CENTER), Int32(0))
    _check_voices(world, AUDIO_MAT_METAL, [303.42, 467.0, 824.91, 1038.02], [1.236, 2.107, 5.301, 8.044], [156, 155, 0, 0])
    keep(bank)
    audio_world_destroy(world, _test_free)


def _test_reset_keeps_banks() raises:
    var used = _mounted_world()
    var fresh = _mounted_world()
    for mat in range(4):
        _ = audio_trigger_modal_impact(used, Int32(mat), Vec3f(1.0, 0.0, 0.0), 1.8, 1.0)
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
        # Only the mounted objects are decoded, so a bad value must sit in one of them.
        assert_equal(audio_apply_fem_modal_bytes(world, _bytes_ptr(data), len(data), GEOM_BAR_BEAM, ZONE_EDGE), Int32(-2))
        keep(data)
    audio_world_destroy(world, _test_free)


def _test_every_room_of_the_bank() raises:
    """Each room takes its reverb time from the manifest, and its first four reflections in the order in which they arrive."""
    var manifest = open("assets/acoustics/phoenix_acoustics_manifest.json", "r").read()
    var world = _mounted_world()
    assert_almost_equal(world.env_probe.rt60_mid, Float32(2.3), atol=1e-4)
    var bank = _read_file_bytes("assets/acoustics/phoenix_early_reflections.bin")
    var rooms = manifest[byte=manifest.find("\"fdtd_rooms\""):].split("\"rt60_s\": ")
    for room in range(ROOM_COUNT):
        assert_equal(audio_apply_fdtd_room_bytes(world, _bytes_ptr(bank), len(bank), room), Int32(0))
        var baked = rooms[room + 1]
        assert_almost_equal(Float64(world.env_probe.rt60_mid), atof(baked[byte=: baked.find(",")]), atol=1e-4)
        ref probe = world.env_probe
        assert_true(probe.er_delay_ms_0 >= 1.0 and probe.er_delay_ms_1 > probe.er_delay_ms_0)
        assert_true(probe.er_delay_ms_2 > probe.er_delay_ms_1 and probe.er_delay_ms_3 > probe.er_delay_ms_2)
    assert_equal(audio_apply_fdtd_room_bytes(world, _bytes_ptr(bank), len(bank), ROOM_COUNT), Int32(-2))
    keep(bank)
    audio_world_destroy(world, _test_free)


def main() raises:
    _test_startup_banks()
    _test_every_room_of_the_bank()
    _test_reset_keeps_banks()
    _test_ring_out()
    _test_four_strikes_at_once_leave_headroom()
    _test_hostile_modal_bytes(_read_file_bytes(FEM_BANK))
    print("PASS FEM MODAL SYNTH | objects=72 rooms=", ROOM_COUNT)
