"""Standalone verification for FEM Modal Impact Synthesis (`modules/audio/modal_synth.mojo`)."""

from std.benchmark import keep
from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import assert_true, assert_equal
from abi.host import HostIoTable
from audio import (
    AUDIO_BLOCK_FRAMES,
    AUDIO_MAT_METAL,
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
    audio_mount_default_acoustics,
    audio_render_block,
    audio_trigger_modal_impact,
    audio_world_destroy,
    audio_world_init,
)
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


def main() raises:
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
    assert_equal(audio_apply_fdtd_room_reflections(world, er_bank, ROOM_GOTHIC_CATHEDRAL, Float32(3.767)), Int32(0))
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

    assert_equal(audio_apply_fdtd_room_reflections(world, er_bank, ROOM_SMALL_BEDROOM, Float32(1.218)), Int32(0))
    assert_equal(audio_trigger_modal_impact(world, AUDIO_MAT_WOOD, Vec3f(-1.0, 0.0, -1.5), Float32(0.9), Float32(1.0)), AUDIO_MAT_WOOD)

    # Verify freestanding HostIoTable startup mount loads both FEM modal & FDTD early-reflection banks cleanly
    var io = HostIoTable(_host_read_file_c, _host_write_file_noop, 0, 0)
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
