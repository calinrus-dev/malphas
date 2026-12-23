"""Integration & Real-Time Gate for Malphas Spatial Audio (deps/phoenix phx_audio + FDTD)."""
from std.memory import OpaquePointer

from std.ffi import external_call
from std.testing import assert_equal, assert_true, TestSuite
from audio import (
    AUDIO_BLOCK_FRAMES,
    AUDIO_MAT_GLASS,
    AUDIO_MAT_METAL,
    AUDIO_MAT_STONE,
    AUDIO_MAT_WOOD,
    AUDIO_MAX_VOICES,
    AUDIO_SAMPLE_RATE,
    MalphasAudioWorld,
    audio_bake_room_fdtd,
    audio_render_block,
    audio_spawn_voice_3d,
    audio_trigger_modal_impact,
    audio_world_destroy,
    audio_world_init,
    verify_audio_layouts,
)
from math.vec import Vec3f
from phx_audio.limiter import measure_true_peak_dbtp


def _test_alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["malloc", Int](Int(size_bytes) + 64)
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def _test_free(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def test_64_voice_spatial_hrtf_and_true_peak_gate() raises:
    verify_audio_layouts()
    var world = MalphasAudioWorld.empty()
    assert_equal(audio_world_init(world, _test_alloc, _test_free, AUDIO_SAMPLE_RATE, AUDIO_BLOCK_FRAMES), Int32(0))

    # Spawn 64 concurrent 3D voices arranged in a ring around the listener (high drive -> stress limiter!)
    for i in range(AUDIO_MAX_VOICES):
        var fx = Float32((i % 8) - 4) * Float32(1.2)
        var fz = Float32((i // 8) - 4) * Float32(1.2)
        var slot = audio_spawn_voice_3d(
            world, UInt64(i + 1), Vec3f(fx, Float32(0.5), fz),
            Float32(180.0 + Float64(i) * 18.5), Float32(0.35), Float32(0.5), True,
        )
        assert_equal(slot, Int32(i))

    # Render 16 consecutive 128-frame blocks (2048 stereo frames) into a contiguous buffer
    var total_frames = 16 * AUDIO_BLOCK_FRAMES
    var out_mem = _test_alloc(UInt64(total_frames * 2 * 4), 64)
    assert_true(Bool(out_mem))
    var out_base = Int(out_mem.value())

    var nan_count = 0
    var max_abs: Float32 = 0.0
    for b in range(16):
        var dst = out_base + b * AUDIO_BLOCK_FRAMES * 2 * 4
        var rc = audio_render_block(
            world, Vec3f(0.0, 0.0, 0.0), Float32(b) * Float32(0.05), Float32(0.0), dst, AUDIO_BLOCK_FRAMES
        )
        assert_equal(rc, Int32(AUDIO_BLOCK_FRAMES))
        assert_equal(world.active_voice_count, UInt32(AUDIO_MAX_VOICES))

    var samples = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=out_base)
    for i in range(total_frames * 2):
        var s = samples[unsafe_offset=i]
        if s != s or s > Float32(1e6) or s < Float32(-1e6):
            nan_count += 1
        var a = -s if s < Float32(0.0) else s
        if a > max_abs:
            max_abs = a

    var true_peak_dbtp = measure_true_peak_dbtp(out_base, total_frames, 2)
    assert_equal(nan_count, 0)
    assert_true(max_abs > Float32(0.05))
    assert_true(true_peak_dbtp <= -0.95)  # Strict ITU-R BS.1770-4 -1.0 dBTP limiter gate

    _test_free(out_mem.value(), UInt64(total_frames * 2 * 4))
    audio_world_destroy(world, _test_free)
    print(
        "PASS 64-VOICE SPATIAL AUDIO | voices=64 frames=2048 peak_dbtp=",
        true_peak_dbtp,
        "nan=0",
    )


def test_modal_impact_and_fdtd_room_bake() raises:
    var world = MalphasAudioWorld.empty()
    assert_equal(audio_world_init(world, _test_alloc, _test_free, AUDIO_SAMPLE_RATE, AUDIO_BLOCK_FRAMES), Int32(0))

    # 1. Bake physical Sanctum room FDTD IR (CPU SIMD W=8 fallback in standalone Mojo test)
    var brc = audio_bake_room_fdtd(world, _test_alloc, _test_free, 0, 32, 32, 1, 24000, 256)
    assert_equal(brc, Int32(0))
    assert_equal(world.fdtd_ir_len, UInt32(256))
    assert_true(world.fdtd_estimated_rt60 >= Float32(0.35) and world.fdtd_estimated_rt60 <= Float32(3.6))

    var ir = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=world.ir_buf_addr)
    var ir_peak: Float32 = 0.0
    for i in range(256):
        var a = ir[unsafe_offset=i]
        if a < Float32(0.0):
            a = -a
        if a > ir_peak:
            ir_peak = a
    assert_true(ir_peak > Float32(0.5) and ir_peak <= Float32(1.0))

    # 2. Strike all 4 physical modal materials (Metal, Stone, Wood, Glass) and verify stereo binaural energy
    assert_equal(audio_trigger_modal_impact(world, AUDIO_MAT_METAL, Vec3f(2.0, 0.5, -1.0), Float32(0.9), Float32(1.0)), AUDIO_MAT_METAL)
    assert_equal(audio_trigger_modal_impact(world, AUDIO_MAT_STONE, Vec3f(-2.0, 0.2, -1.5), Float32(0.8), Float32(1.1)), AUDIO_MAT_STONE)
    assert_equal(audio_trigger_modal_impact(world, AUDIO_MAT_WOOD, Vec3f(0.5, 1.0, 2.0), Float32(0.7), Float32(0.9)), AUDIO_MAT_WOOD)
    assert_equal(audio_trigger_modal_impact(world, AUDIO_MAT_GLASS, Vec3f(-0.5, 1.2, 1.5), Float32(0.75), Float32(1.2)), AUDIO_MAT_GLASS)

    var out_mem = _test_alloc(UInt64(AUDIO_BLOCK_FRAMES * 2 * 4), 64)
    assert_true(Bool(out_mem))
    var out_base = Int(out_mem.value())

    var energy_l: Float64 = 0.0
    var energy_r: Float64 = 0.0
    for _ in range(8):
        assert_equal(
            audio_render_block(world, Vec3f(0.0, 0.0, 0.0), Float32(0.0), Float32(0.0), out_base, AUDIO_BLOCK_FRAMES),
            Int32(AUDIO_BLOCK_FRAMES),
        )
        var out = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=out_base)
        for i in range(AUDIO_BLOCK_FRAMES):
            var l = Float64(out[unsafe_offset=i * 2 + 0])
            var r = Float64(out[unsafe_offset=i * 2 + 1])
            assert_true(l == l and r == r)
            energy_l += l * l
            energy_r += r * r

    assert_true(energy_l > 1e-4 and energy_r > 1e-4)
    _test_free(out_mem.value(), UInt64(AUDIO_BLOCK_FRAMES * 2 * 4))
    audio_world_destroy(world, _test_free)
    print("PASS MODAL + FDTD ACOUSTICS | rt60=", world.fdtd_estimated_rt60, "ir_peak=", ir_peak)


def test_sources_pan_to_the_side_the_camera_shows() raises:
    var out = Array[Float32, AUDIO_BLOCK_FRAMES * 2](fill=0.0)
    var quarter = Float32(1.5707963)
    # A camera with yaw 0 looks along -Z with +X on its right. A quarter turn looks along -X with -Z on its right.
    var spots: Array[Vec3f, 5] = [
        Vec3f(3.0, 0.0, 0.0), Vec3f(-3.0, 0.0, 0.0), Vec3f(0.0, 0.0, -3.0), Vec3f(0.0, 3.0, 0.0), Vec3f(0.0, 0.0, -3.0)
    ]
    var yaws: Array[Float32, 5] = [0.0, 0.0, 0.0, 0.0, quarter]
    var sides: Array[Int, 5] = [1, -1, 0, 0, 1]
    for c in range(5):
        var world = MalphasAudioWorld.empty()
        assert_equal(audio_world_init(world, _test_alloc, _test_free, AUDIO_SAMPLE_RATE, AUDIO_BLOCK_FRAMES), Int32(0))
        world.env_probe.early_gain = 0.0; world.env_probe.late_gain = 0.0
        _ = audio_spawn_voice_3d(world, 1, spots[c], Float32(600.0), Float32(0.25), Float32(0.0), True)
        var left: Float64 = 0.0
        var right: Float64 = 0.0
        for _ in range(32):
            _ = audio_render_block(world, Vec3f(0.0, 0.0, 0.0), yaws[c], Float32(0.0), Int(out.unsafe_ptr()), AUDIO_BLOCK_FRAMES)
            for i in range(AUDIO_BLOCK_FRAMES):
                left += Float64(out[i * 2]) ** 2
                right += Float64(out[i * 2 + 1]) ** 2
        var lean = (right - left) / (right + left)
        assert_true(lean > 0.1 if sides[c] > 0 else (lean < -0.1 if sides[c] < 0 else abs(lean) < 0.01), String(c) + ": " + String(lean))
        audio_world_destroy(world, _test_free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
