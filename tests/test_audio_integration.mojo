"""Integration & Real-Time Gate for Malphas Spatial Audio (deps/phoenix phx_audio + FDTD)."""
from std.memory import OpaquePointer

from std.ffi import external_call
from std.testing import assert_almost_equal, assert_equal, assert_true, TestSuite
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
    audio_orbit_listener_pos,
    audio_play_foley,
    audio_render_block,
    audio_trigger_modal_impact,
    audio_world_destroy,
    audio_world_init,
    verify_audio_layouts,
)
from audio.audio import audio_spawn_voice_3d
from audio.modal_voices import MODAL_VOICES_PER_MATERIAL
from foley import FOLEY_MAX_VOICES, FoleyKind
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


def test_orbit_listener_pos_matches_camera_eye() raises:
    var target = Vec3f(1.0, 2.0, -3.0)
    var eye0 = audio_orbit_listener_pos(Float32(0.0), Float32(0.0), Float32(6.0), target)
    assert_almost_equal(eye0.x, Float32(1.0), atol=1e-5)
    assert_almost_equal(eye0.y, Float32(2.0), atol=1e-5)
    assert_almost_equal(eye0.z, Float32(3.0), atol=1e-5)

    var clamped = audio_orbit_listener_pos(Float32(0.0), Float32(0.0), Float32(0.05), target)
    assert_almost_equal(clamped.z, target.z + Float32(0.2), atol=1e-5)

    var quarter = Float32(1.5707963)
    var eye_q = audio_orbit_listener_pos(quarter, Float32(0.0), Float32(4.0), Vec3f(0.0, 0.0, 0.0))
    assert_almost_equal(eye_q.x, Float32(4.0), atol=1e-4)
    assert_almost_equal(eye_q.z, Float32(0.0), atol=1e-4)

    # A source near the camera eye must sound much louder than one at the orbit target.
    var w_eye = _dry_world()
    var w_tgt = _dry_world()
    var src = Vec3f(0.0, 0.0, 5.5)
    var cam_eye = audio_orbit_listener_pos(Float32(0.0), Float32(0.0), Float32(6.0), Vec3f(0.0, 0.0, 0.0))
    _ = audio_spawn_voice_3d(w_eye, 1, src, Float32(600.0), Float32(0.25), Float32(0.0), True)
    _ = audio_spawn_voice_3d(w_tgt, 1, src, Float32(600.0), Float32(0.25), Float32(0.0), True)
    var out = Array[Float32, AUDIO_BLOCK_FRAMES * 2](fill=0.0)
    var e_eye: Float64 = 0.0
    var e_tgt: Float64 = 0.0
    for _ in range(16):
        _ = audio_render_block(w_eye, cam_eye, Float32(0.0), Float32(0.0), Int(out.unsafe_ptr()), AUDIO_BLOCK_FRAMES)
        for i in range(AUDIO_BLOCK_FRAMES * 2):
            e_eye += Float64(out[i]) ** 2
        _ = audio_render_block(w_tgt, Vec3f(0.0, 0.0, 0.0), Float32(0.0), Float32(0.0), Int(out.unsafe_ptr()), AUDIO_BLOCK_FRAMES)
        for i in range(AUDIO_BLOCK_FRAMES * 2):
            e_tgt += Float64(out[i]) ** 2
    assert_true(e_eye > 8.0 * e_tgt, String(e_eye) + " vs " + String(e_tgt))
    audio_world_destroy(w_eye, _test_free)
    audio_world_destroy(w_tgt, _test_free)


def _dry_world() raises -> MalphasAudioWorld:
    """Without reflections or reverb, so only the direct sound comes out."""
    var world = MalphasAudioWorld.empty()
    assert_equal(audio_world_init(world, _test_alloc, _test_free), Int32(0))
    world.env_probe.early_gain = 0.0; world.env_probe.late_gain = 0.0
    return world^


def _next_block(mut world: MalphasAudioWorld) raises -> List[Float32]:
    var out = List[Float32](length=AUDIO_BLOCK_FRAMES * 2, fill=0.0)
    assert_equal(audio_render_block(world, Vec3f(0.0, 0.0, 0.0), 0.0, 0.0, Int(out.unsafe_ptr())), Int32(AUDIO_BLOCK_FRAMES))
    return out^


def _ears(mut world: MalphasAudioWorld, blocks: Int) raises -> Tuple[Float64, Float64]:
    """Energy of the next blocks at the left and the right ear."""
    var energy = [Float64(0.0), Float64(0.0)]
    for _ in range(blocks):
        var out = _next_block(world)
        for i in range(AUDIO_BLOCK_FRAMES * 2):
            energy[i % 2] += Float64(out[i]) ** 2
    return (energy[0], energy[1])


def test_foley_sounds_where_it_happens_and_then_frees_its_voice() raises:
    var world = _dry_world()
    for side in [Float32(-3.0), Float32(3.0)]:
        assert_equal(audio_play_foley(world, FoleyKind.jump, Vec3f(side, 0.0, 0.0), 0.8, 5), Int32(0))
        # Before any block, or a host with nothing else to play would never open its stream.
        assert_equal(world.active_voice_count, UInt32(1))
        var ears = _ears(world, 263)  # 0.7 s
        var lean = (ears[1] - ears[0]) / (ears[1] + ears[0])
        assert_true(lean * Float64(side) > 1.5, String(lean))
        assert_equal(world.active_voice_count, UInt32(1))
        # The limiter holds back the last 3 ms.
        var after = _ears(world, 8)
        assert_true(after[0] + after[1] < 1e-6 * (ears[0] + ears[1]), String(after[0] + after[1]))
        assert_equal(world.active_voice_count, UInt32(0))
    audio_world_destroy(world, _test_free)


def test_a_second_strike_leaves_the_first_tail_on_its_side() raises:
    # Left and then right, on one material and with another pitch. The mix without what one of them sounds like alone
    # is the other.
    var left = Vec3f(-3.0, 0.0, 0.0)
    var right = Vec3f(3.0, 0.0, 0.0)
    for material in [AUDIO_MAT_METAL, AUDIO_MAT_STONE, AUDIO_MAT_WOOD, AUDIO_MAT_GLASS]:
        var both = _dry_world()
        var first = _dry_world()
        var second = _dry_world()
        assert_equal(audio_trigger_modal_impact(both, material, left, 0.5), material)
        # Before any block, or a host with nothing else to play would never open its stream.
        assert_equal(both.active_voice_count, UInt32(1))
        _ = audio_trigger_modal_impact(first, material, left, 0.5)
        for _ in range(8):
            _ = _next_block(both); _ = _next_block(first); _ = _next_block(second)
        _ = audio_trigger_modal_impact(both, material, right, 0.5, 1.5)
        _ = audio_trigger_modal_impact(second, material, right, 0.5, 1.5)
        var tail = [Float64(0.0), Float64(0.0)]
        var strike = [Float64(0.0), Float64(0.0)]
        for _ in range(16):
            var mix = _next_block(both)
            var alone = [_next_block(first), _next_block(second)]
            for i in range(AUDIO_BLOCK_FRAMES * 2):
                assert_almost_equal(mix[i], alone[0][i] + alone[1][i], atol=1e-6)
                tail[i % 2] += Float64(mix[i] - alone[1][i]) ** 2
                strike[i % 2] += Float64(mix[i] - alone[0][i]) ** 2
        assert_equal(both.active_voice_count, UInt32(2))
        assert_true(tail[0] > 1.5 * tail[1] and strike[1] > 1.5 * strike[0], String(material))
        audio_world_destroy(both, _test_free)
        audio_world_destroy(first, _test_free)
        audio_world_destroy(second, _test_free)


def test_a_fifth_strike_stops_the_least_audible_one() raises:
    var world = _dry_world()
    var near = Vec3f(0.0, 0.0, -1.0)
    _ = audio_trigger_modal_impact(world, AUDIO_MAT_WOOD, near, 0.05)
    _ = audio_trigger_modal_impact(world, AUDIO_MAT_STONE, near, 1.0)
    _ = audio_trigger_modal_impact(world, AUDIO_MAT_STONE, near, 0.05)
    _ = audio_trigger_modal_impact(world, AUDIO_MAT_STONE, Vec3f(0.0, 0.0, -400.0), 1.0)
    _ = _ears(world, 40)
    _ = audio_trigger_modal_impact(world, AUDIO_MAT_STONE, near, 1.0)
    # Far away, then soft, then old. The voices of the other materials stay out of it.
    for stopped in [2, 1, 0]:
        var at = Vec3f(0.1 * Float32(stopped + 1), 0.0, -1.0)
        _ = audio_trigger_modal_impact(world, AUDIO_MAT_STONE, at, 1.0)
        assert_equal(world.modal.value()[].positions[Int(AUDIO_MAT_STONE) * MODAL_VOICES_PER_MATERIAL + stopped].x, at.x)
    _ = _ears(world, 1)
    assert_equal(world.active_voice_count, UInt32(MODAL_VOICES_PER_MATERIAL + 1))
    audio_world_destroy(world, _test_free)
    assert_equal(audio_trigger_modal_impact(world, AUDIO_MAT_STONE, near), Int32(-1))


def test_every_source_fades_with_one_distance_law() raises:
    # From 1 m to 5 m the amplitude falls by (0.6 + 5) / (0.6 + 1) = 3.5.
    for source in range(3):
        var energy = [Float64(0.0), Float64(0.0)]
        for i in range(2):
            var world = _dry_world()
            var pos = Vec3f(0.0, 0.0, Float32(-1.0) if i == 0 else Float32(-5.0))
            if source == 0:
                _ = audio_spawn_voice_3d(world, 1, pos, 600.0, 0.1, 0.0, True)
            elif source == 1:
                _ = audio_play_foley(world, FoleyKind.wall_thud, pos, 0.5)
            else:
                _ = audio_trigger_modal_impact(world, AUDIO_MAT_WOOD, pos, 0.5)
            var ears = _ears(world, 32)
            energy[i] = ears[0] + ears[1]
            audio_world_destroy(world, _test_free)
        assert_almost_equal(energy[0] / energy[1], 3.5 * 3.5, rtol=1e-3)


def test_a_full_foley_bank_drops_the_least_audible_voice() raises:
    var world = _dry_world()
    for i in range(FOLEY_MAX_VOICES):
        var pos = Vec3f(0.0, 0.0, Float32(-400.0) if i == 40 else Float32(-1.0))
        var intensity = Float32(0.05) if i == 20 else Float32(1.0)
        assert_equal(audio_play_foley(world, FoleyKind.land, pos, intensity, 0, Float32(1.0) if i == 10 else Float32(0.0)), Int32(i))
    var nan = Float32(0.0) / Float32(0.0)
    var ahead = Vec3f(0.0, 0.0, -1.0)
    assert_equal(audio_play_foley(world, FoleyKind.jump, Vec3f(0.0, nan, 0.0)), Int32(-1))
    for bad in [nan, Float32(-0.1), Float32(1.1)]:
        assert_equal(audio_play_foley(world, FoleyKind.jump, ahead, bad), Int32(-1))
        assert_equal(audio_play_foley(world, FoleyKind.jump, ahead, 1.0, 0, bad), Int32(-1))
    # Far away, then soft, then behind a wall. The rejected calls above stopped none of them.
    for slot in [40, 20, 10]:
        assert_equal(audio_play_foley(world, FoleyKind.land, ahead), Int32(slot))
    _ = _ears(world, 1)
    assert_equal(world.active_voice_count, UInt32(FOLEY_MAX_VOICES))
    audio_world_destroy(world, _test_free)
    assert_equal(audio_play_foley(world, FoleyKind.land, ahead), Int32(-1))


def test_blocks_hold_whole_foley_control_steps() raises:
    var world = MalphasAudioWorld.empty()
    for frames in [48, 100, 1000]:
        assert_equal(audio_world_init(world, _test_alloc, _test_free, AUDIO_SAMPLE_RATE, frames), Int32(-1))
    assert_equal(audio_world_init(world, _test_alloc, _test_free, AUDIO_SAMPLE_RATE, 96), Int32(0))
    var out = List[Float32](length=192, fill=1.0)
    var at = Vec3f(0.0, 0.0, 0.0)
    for frames in [(40, 0), (64, 64)]:  # Asked for, and then written
        var rendered = audio_render_block(world, at, 0.0, 0.0, Int(out.unsafe_ptr()), frames[0])
        assert_equal(rendered, Int32(frames[1]) if frames[1] > 0 else Int32(-1))
        for i in range(192):
            assert_equal(out[i], Float32(0.0) if i < 2 * frames[1] else Float32(1.0))
    audio_world_destroy(world, _test_free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
