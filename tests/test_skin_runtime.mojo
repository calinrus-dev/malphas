"""Core skin runtime against a mock `MalphasHostRenderTable` (no GPU required)."""
from std.memory import OpaquePointer

from std.ffi import external_call
from std.math import cos, sin
from std.testing import assert_almost_equal, assert_equal, assert_true, TestSuite
from abi.host import AnimClipDesc, FrameState, HostRenderTable, SkinDesc
from animation import AnimClipAsset, PoseBuffer
from ecs import Entity, World
from ecs.world import (
    EcsWorld, ecs_despawn, ecs_set_typed, ecs_spawn_archetype, ecs_world_init, ecs_get_planar_leaf_ptr,
)
from math import Vec3f
from scene.scene_animation import MorphWeights
from scene.scene_components import (
    ANIM_COMP_FLAG_FSM,
    ANIM_COMP_TRIGGER_NONE,
    SceneAnimator,
    rhi_register_scene_components,
)
from anim_runtime.skin_anim_graph import (
    SKIN_BONE_AUTO, SKIN_IK_LOOK_AT, SKIN_IK_TWO_BONE, SkinChannel, SkinGraphSlot, skin_graph_step,
    skin_graph_init_default_fsm,
)
from anim_runtime.skin_runtime import (
    SkinRuntime,
    skin_runtime_clear_ik,
    skin_runtime_crossfade_clip,
    skin_runtime_enable_fsm,
    skin_runtime_fsm_trigger,
    skin_runtime_get_fsm_state,
    skin_runtime_get_slot,
    skin_runtime_owner,
    skin_runtime_release,
    skin_runtime_rewind,
    skin_runtime_sample_pose,
    skin_runtime_set_layer,
    skin_runtime_set_look_at_ik,
    skin_runtime_set_playback,
    skin_runtime_set_two_bone_ik,
    skin_runtime_show,
    skin_runtime_submit_pose,
    skin_runtime_sync,
    skin_runtime_sync_ecs,
    skin_runtime_tick,
    verify_skin_runtime_layouts,
)

comptime OFF_PARENTS = 0
comptime OFF_TRS = 64
comptime OFF_IBM = 192
comptime OFF_CHAN = 320
comptime OFF_TIMES = 384
comptime OFF_VALUES = 448
comptime OFF_ROWS = 512
comptime OFF_CALLS = 768
comptime OFF_BONES = 772
comptime OFF_RELEASED = 776
comptime OFF_GEN = 784
comptime OFF_CLIPS = 800
comptime OFF_CHAN1 = 896
comptime OFF_VALUES1 = 928
comptime OFF_MORPH_W = 992
comptime OFF_MORPH_CALLS = 1028
comptime OFF_MORPH_COUNT = 1032
comptime STATE_BYTES = 1280


def _test_alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    # Match the allocator signature used by test_core when both fixtures share a binary.
    var alignment = max(UInt64(align_bytes), UInt64(64))
    var size = (size_bytes + alignment - 1) & ~(alignment - 1)
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](alignment, size)
    if Int(p) == 0:
        return None
    var buffer = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(p))
    for i in range(Int(size)):
        buffer[unsafe_offset=i] = 0
    return p


def _test_free(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C") -> None:
    _ = size_bytes
    external_call["free", NoneType](ptr)


@always_inline
def _f32p(base: Int, off: Int) -> Pointer[Float32, MutUntrackedOrigin]:
    return Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + off)


@always_inline
def _u32p(base: Int, off: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
    return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=base + off)


def mock_slot_count(ctx: OpaquePointer[MutUntrackedOrigin]) abi("C") -> UInt32:
    _ = ctx
    return 1


def mock_describe(ctx: OpaquePointer[MutUntrackedOrigin], slot: UInt32, out_desc: OpaquePointer[MutUntrackedOrigin]) abi("C") -> Int32:
    if slot != 0:
        return -1
    var b = Int(ctx)
    var d = SkinDesc.zero()
    d.joint_count = 2
    d.vertex_count = 4
    d.generation = _u32p(b, OFF_GEN)[]
    d.parents_ptr = UInt64(b + OFF_PARENTS)
    d.bind_trs_ptr = UInt64(b + OFF_TRS)
    d.inv_bind_ptr = UInt64(b + OFF_IBM)
    d.clip_channels_ptr = UInt64(b + OFF_CHAN)
    d.clip_times_ptr = UInt64(b + OFF_TIMES)
    d.clip_values_ptr = UInt64(b + OFF_VALUES)
    d.clip_channel_count = 1
    d.clip_keyframe_count = 2
    d.clip_duration = 1.0
    d.clip_looping = 1
    d.clip_count = 2
    d.morph_target_count = 2
    d.clips_ptr = UInt64(b + OFF_CLIPS)
    Pointer[SkinDesc, MutUntrackedOrigin](unsafe_from_address=Int(out_desc))[] = d
    return 0


def mock_set_morph_weights(
    ctx: OpaquePointer[MutUntrackedOrigin], slot: UInt32, weights: Optional[Pointer[Float32, ImmAnyOrigin]], count: UInt32
) abi("C") -> Int32:
    _ = slot
    var b = Int(ctx)
    if not weights:
        return 0
    var src = weights.value()
    var n = min(Int(count), 8)
    for i in range(n):
        _f32p(b, OFF_MORPH_W)[unsafe_offset=i] = src[unsafe_offset=i]
    _u32p(b, OFF_MORPH_CALLS)[] = _u32p(b, OFF_MORPH_CALLS)[] + 1
    _u32p(b, OFF_MORPH_COUNT)[] = count
    return 0


def mock_set_palette(
    ctx: OpaquePointer[MutUntrackedOrigin], slot: UInt32, rows: Optional[Pointer[Float32, ImmAnyOrigin]], bone_count: UInt32
) abi("C") -> Int32:
    _ = slot
    var b = Int(ctx)
    if not rows:
        _u32p(b, OFF_RELEASED)[] = 1
        return 0
    var src = rows.value()
    for i in range(Int(bone_count) * 12):
        _f32p(b, OFF_ROWS)[unsafe_offset=i] = src[unsafe_offset=i]
    _u32p(b, OFF_CALLS)[] = _u32p(b, OFF_CALLS)[] + 1
    _u32p(b, OFF_BONES)[] = bone_count
    return 0


def mock_import_glb(
    ctx: OpaquePointer[MutUntrackedOrigin], path: Optional[Pointer[UInt8, ImmAnyOrigin]], mesh: UInt32,
    result: OpaquePointer[MutUntrackedOrigin],
) abi("C") -> Int32:
    return -1


def _make_mock_state() -> Int:
    var b = Int(_test_alloc(UInt64(STATE_BYTES), 64).value())
    var parents = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=b + OFF_PARENTS)
    parents[unsafe_offset=0] = -1
    parents[unsafe_offset=1] = 0
    # Bind TRS: root at origin, tip joint 1 m above it (t.xyz, q.xyzw, s.xyz)
    var trs = _f32p(b, OFF_TRS)
    for j in range(2):
        var o = j * 10
        trs[unsafe_offset=o + 1] = Float32(j)
        trs[unsafe_offset=o + 6] = 1.0
        trs[unsafe_offset=o + 7] = 1.0; trs[unsafe_offset=o + 8] = 1.0; trs[unsafe_offset=o + 9] = 1.0
    # Inverse bind rows: identity, translate(0, -1, 0)
    var ibm = _f32p(b, OFF_IBM)
    for j in range(2):
        var o = j * 12
        ibm[unsafe_offset=o + 0] = 1.0; ibm[unsafe_offset=o + 5] = 1.0; ibm[unsafe_offset=o + 10] = 1.0
    ibm[unsafe_offset=12 + 7] = -1.0
    # Clip: joint 1 rotation, identity at t=0 -> 90 deg about +Z at t=1
    Pointer[SkinChannel, MutUntrackedOrigin](unsafe_from_address=b + OFF_CHAN)[] = SkinChannel(1, 1, 0, 2)
    _f32p(b, OFF_TIMES)[unsafe_offset=0] = 0.0
    _f32p(b, OFF_TIMES)[unsafe_offset=1] = 1.0
    var v = _f32p(b, OFF_VALUES)
    v[unsafe_offset=3] = 1.0
    v[unsafe_offset=6] = Float32(0.70710678)
    v[unsafe_offset=7] = Float32(0.70710678)
    # Clip 1: joint 1 rotation, identity at t=0 -> -90 deg about +Z at t=1
    Pointer[SkinChannel, MutUntrackedOrigin](unsafe_from_address=b + OFF_CHAN1)[] = SkinChannel(1, 1, 0, 2)
    var v1 = _f32p(b, OFF_VALUES1)
    v1[unsafe_offset=3] = 1.0
    v1[unsafe_offset=6] = Float32(-0.70710678)
    v1[unsafe_offset=7] = Float32(0.70710678)
    var clips = Pointer[AnimClipDesc, MutUntrackedOrigin](unsafe_from_address=b + OFF_CLIPS)
    clips[unsafe_offset=0] = AnimClipDesc(
        UInt64(b + OFF_CHAN), UInt64(b + OFF_TIMES), UInt64(b + OFF_VALUES), 1, 2, 1.0, 1
    )
    clips[unsafe_offset=1] = AnimClipDesc(
        UInt64(b + OFF_CHAN1), UInt64(b + OFF_TIMES), UInt64(b + OFF_VALUES1), 1, 2, 1.0, 1
    )
    return b


def _make_frame(state: Int, mut tbl_addr: Int, mut io_addr: Int) -> FrameState:
    tbl_addr = Int(_test_alloc(64, 64).value())
    Pointer[HostRenderTable, MutUntrackedOrigin](unsafe_from_address=tbl_addr)[] = HostRenderTable(
        OpaquePointer[MutUntrackedOrigin](unsafe_from_address=state),
        mock_slot_count,
        mock_describe,
        mock_set_palette,
        1,
        mock_set_morph_weights,
        0,
        mock_import_glb,
    )
    io_addr = Int(_test_alloc(32, 64).value())
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=io_addr + 24)[] = UInt64(tbl_addr)
    var fs_addr = Int(_test_alloc(192, 64).value())
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=fs_addr + 112)[] = UInt64(io_addr)
    var fs = Pointer[FrameState, ImmAnyOrigin](unsafe_from_address=fs_addr)[]
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=fs_addr), 192)
    return fs


def test_skin_runtime_clip_palette_reload_and_release() raises:
    verify_skin_runtime_layouts()
    var state = _make_mock_state()
    var tbl_addr = 0
    var io_addr = 0
    var frame = _make_frame(state, tbl_addr, io_addr)
    assert_equal(Int(frame.io_table_ptr), io_addr)

    var rt = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(rt, frame, _test_alloc, _test_free), 1)
    assert_equal(skin_runtime_sync(rt, frame, _test_alloc, _test_free), 1)  # cached: same generation

    # Advance half the clip: joint 1 is rotated 45 deg about Z around its pivot at y = 1
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.5)), 1)
    assert_equal(Int(_u32p(state, OFF_CALLS)[]), 1)
    assert_equal(Int(_u32p(state, OFF_BONES)[]), 2)
    var r = _f32p(state, OFF_ROWS)
    # Root palette stays identity
    assert_almost_equal(r[unsafe_offset=0], Float32(1.0), atol=1e-5)
    assert_almost_equal(r[unsafe_offset=3], Float32(0.0), atol=1e-5)
    # Skin a bind-pose vertex at (0, 2, 0) with bone 1: expect (-sin45, 1 + cos45, 0)
    var px = r[unsafe_offset=12 + 1] * 2.0 + r[unsafe_offset=12 + 3]
    var py = r[unsafe_offset=12 + 5] * 2.0 + r[unsafe_offset=12 + 7]
    var pz = r[unsafe_offset=12 + 9] * 2.0 + r[unsafe_offset=12 + 11]
    assert_almost_equal(px, Float32(-0.70710678), atol=2e-3)
    assert_almost_equal(py, Float32(1.70710678), atol=2e-3)
    assert_almost_equal(pz, Float32(0.0), atol=1e-4)

    # Gameplay override: sample, bend joint 1 to 90 deg manually, submit
    var pose = PoseBuffer(0)
    assert_true(skin_runtime_sample_pose(rt, 0, pose))
    var bt = pose.get_bone(1)
    bt.rot.z = Float32(sin(Float64(0.78539816)))
    bt.rot.w = Float32(cos(Float64(0.78539816)))
    pose.set_bone(1, bt)
    assert_true(skin_runtime_submit_pose(rt, frame, 0, pose))
    px = r[unsafe_offset=12 + 1] * 2.0 + r[unsafe_offset=12 + 3]
    py = r[unsafe_offset=12 + 5] * 2.0 + r[unsafe_offset=12 + 7]
    assert_almost_equal(px, Float32(-1.0), atol=2e-3)
    assert_almost_equal(py, Float32(1.0), atol=2e-3)

    # Paused slots are not re-uploaded
    skin_runtime_set_playback(rt, 0, 1.0, False)
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.1)), 0)

    # PAL reload bumps the generation -> runtime rebuilds against fresh pointers
    _u32p(state, OFF_GEN)[] = 2
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tbl_addr + 32)[] = 2
    assert_equal(skin_runtime_sync(rt, frame, _test_alloc, _test_free), 1)
    assert_equal(Int(rt.generation), 2)
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.25)), 1)

    # Release hands the slot back to the PAL clip
    skin_runtime_release(rt, frame, _test_free)
    assert_equal(Int(_u32p(state, OFF_RELEASED)[]), 1)
    assert_equal(Int(rt.block_ptr), 0)

    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl_addr), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=state), UInt64(STATE_BYTES))


def test_skin_runtime_crossfade() raises:
    var state = _make_mock_state()
    var tbl_addr = 0
    var io_addr = 0
    var frame = _make_frame(state, tbl_addr, io_addr)
    var rt = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(rt, frame, _test_alloc, _test_free), 1)

    # Clip 0 (+90 deg at t=1) -> clip 1 (-90 deg at t=1) over 1.0 s. Both start at 0 deg, spinning at
    # +/-sqrt(2) rad/s, so the offset at s = 0.5 is v0 T s (1-s)^4 = 2 sqrt(2) / 32 rad. Clip 1 is at -45 deg
    # there: the bone reads -0.697010 rad.
    _ = skin_runtime_crossfade_clip(rt, 0, 1, Float32(1.0))
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.5)), 1)

    var r = _f32p(state, OFF_ROWS)
    var px = r[unsafe_offset=12 + 1] * 2.0 + r[unsafe_offset=12 + 3]
    var py = r[unsafe_offset=12 + 5] * 2.0 + r[unsafe_offset=12 + 7]
    assert_almost_equal(px, Float32(0.641924), atol=2e-3)
    assert_almost_equal(py, Float32(1.766767), atol=2e-3)

    var sl = skin_runtime_get_slot(rt, 0)
    assert_equal(Int(sl.active_clip), 1)
    assert_equal(Int(sl.desc.clip_count), 2)
    assert_equal(Int(sl.desc.morph_target_count), 2)

    skin_runtime_release(rt, frame, _test_free)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl_addr), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=state), UInt64(STATE_BYTES))


def _make_3bone_mock_state() -> Int:
    """3-bone vertical chain: joint 0 at (0,0,0), joint 1 at (0,1,0), joint 2 at (0,2,0)."""
    var b = _make_mock_state()
    var parents = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=b + OFF_PARENTS)
    parents[unsafe_offset=0] = -1
    parents[unsafe_offset=1] = 0
    parents[unsafe_offset=2] = 1
    var trs = _f32p(b, OFF_TRS)
    for j in range(3):
        var o = j * 10
        trs[unsafe_offset=o + 0] = 0.0
        trs[unsafe_offset=o + 1] = Float32(1.0) if j > 0 else Float32(0.0)
        trs[unsafe_offset=o + 2] = 0.0
        trs[unsafe_offset=o + 3] = 0.0; trs[unsafe_offset=o + 4] = 0.0; trs[unsafe_offset=o + 5] = 0.0; trs[unsafe_offset=o + 6] = 1.0
        trs[unsafe_offset=o + 7] = 1.0; trs[unsafe_offset=o + 8] = 1.0; trs[unsafe_offset=o + 9] = 1.0
    var ibm = _f32p(b, OFF_IBM)
    for j in range(3):
        var o = j * 12
        for k in range(12):
            ibm[unsafe_offset=o + k] = 0.0
        ibm[unsafe_offset=o + 0] = 1.0; ibm[unsafe_offset=o + 5] = 1.0; ibm[unsafe_offset=o + 10] = 1.0
        ibm[unsafe_offset=o + 7] = -Float32(j)
    return b


def mock_describe_3bone(ctx: OpaquePointer[MutUntrackedOrigin], slot: UInt32, out_desc: OpaquePointer[MutUntrackedOrigin]) abi("C") -> Int32:
    var rc = mock_describe(ctx, slot, out_desc)
    if rc == 0:
        Pointer[SkinDesc, MutUntrackedOrigin](unsafe_from_address=Int(out_desc))[].joint_count = 3
    return rc


def _make_frame_3bone(state: Int, mut tbl_addr: Int, mut io_addr: Int) -> FrameState:
    tbl_addr = Int(_test_alloc(64, 64).value())
    Pointer[HostRenderTable, MutUntrackedOrigin](unsafe_from_address=tbl_addr)[] = HostRenderTable(
        OpaquePointer[MutUntrackedOrigin](unsafe_from_address=state),
        mock_slot_count,
        mock_describe_3bone,
        mock_set_palette,
        1,
        mock_set_morph_weights,
        0,
        mock_import_glb,
    )
    io_addr = Int(_test_alloc(32, 64).value())
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=io_addr + 24)[] = UInt64(tbl_addr)
    var fs_addr = Int(_test_alloc(192, 64).value())
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=fs_addr + 112)[] = UInt64(io_addr)
    var fs = Pointer[FrameState, ImmAnyOrigin](unsafe_from_address=fs_addr)[]
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=fs_addr), 192)
    return fs


def _check_loop_exit(
    start: Float32, dt: Float32, threshold: Float32, fire: Int, steps: Int, source_phase: Float32
) raises:
    var clips = Array[AnimClipAsset, 2](fill=AnimClipAsset.empty())
    var descs = Array[AnimClipDesc, 2](fill=AnimClipDesc(0, 0, 0, 0, 0, 1.0, 1))
    var skin = SkinDesc.zero()
    skin.clip_count = 2
    skin.clips_ptr = UInt64(Int(descs.unsafe_ptr()))
    for use_skin in [False, True]:
        var g = SkinGraphSlot()
        g.fsm_enabled = 1
        _ = g.fsm.add_state(0)
        _ = g.fsm.add_state(1)
        _ = g.fsm.add_transition(0, 1, fade_duration_s=0.25, exit_time_norm=threshold)
        if steps == 1:
            # Even a multi-loop update must not traverse a second edge.
            _ = g.fsm.add_transition(1, 0, exit_time_norm=0.01)
        g.fsm.current_time_s = start
        for step in range(1, steps + 1):
            if use_skin:
                skin_graph_step(g, skin, dt, 1.0)
            else:
                g.fsm.update(dt, Pointer[AnimClipAsset, ImmAnyOrigin](unsafe_from_address=Int(clips.unsafe_ptr())), 2)
            assert_equal(g.fsm.current_state, 1 if step >= fire else 0)
            if step == fire:
                assert_equal(g.fsm.prev_state, 0)
                assert_equal(g.fsm.blend_duration_s, Float32(0.25))
                assert_equal(g.fsm.blend_elapsed_s, Float32(0.0))
                assert_equal(g.fsm.current_time_s, Float32(0.0))
                if use_skin:
                    assert_almost_equal(g.fsm.prev_time_s, source_phase, atol=1e-6)
    _ = descs.unsafe_ptr()


def test_loop_exit_boundaries() raises:
    _check_loop_exit(0, 1.0 / 32, 1.0, 32, 64, 0.0)
    _check_loop_exit(0, 1.0 / 32, 0.75, 24, 64, 0.75)
    _check_loop_exit(0, 1.0 / 32, 2.5, 80, 96, 0.5)


def test_loop_exit_waits_for_next_crossing() raises:
    _check_loop_exit(0.875, 0.125, 0.75, 7, 8, 0.75)


def test_loop_exit_overshoot() raises:
    _check_loop_exit(0.98, 0.04, 1.0, 1, 1, 0.02)
    _check_loop_exit(0.98, 2.04, 1.0, 1, 1, 0.02)
    _check_loop_exit(0.625, 0.5, 0.75, 1, 1, 0.125)


def test_default_clip_triggers() raises:
    var clips = Array[AnimClipDesc, 16](fill=AnimClipDesc(0, 0, 0, 0, 0, 1.0, 1))
    var skin = SkinDesc.zero()
    skin.clips_ptr = UInt64(Int(clips.unsafe_ptr()))
    var g = SkinGraphSlot()
    g.fsm_enabled = 1
    for count in [7, 16]:
        skin.clip_count = UInt32(count)
        skin_graph_init_default_fsm(g, skin.clip_count)
        # Jump to the last clip first, then return to zero and visit every clip.
        for i in range(-1, count):
            var target = count - 1 if i < 0 else i
            g.fsm.trigger(UInt32(target))
            skin_graph_step(g, skin, 0.016, 1.0)
            assert_equal(g.fsm.current_state, target)
            assert_equal(g.fsm.blend_duration_s, Float32(0.25))
        assert_equal(g.fsm.add_transition(count - 1, 2, 1, 0.5), 0)
        for trigger in [1, count]:
            g.fsm.trigger(UInt32(trigger))
            skin_graph_step(g, skin, 0.016, 1.0)
            assert_equal(g.fsm.current_state, 2)
            assert_equal(g.fsm.blend_duration_s, Float32(0.5))
    _ = clips.unsafe_ptr()


def test_any_state_transition() raises:
    var skin = SkinDesc.zero()
    var g = SkinGraphSlot()
    g.fsm_enabled = 1
    _ = g.fsm.add_state(0)
    _ = g.fsm.add_state(0)
    _ = g.fsm.add_transition(-1, 1, trigger_id=7)
    g.fsm.trigger(7)
    skin_graph_step(g, skin, 0.016, 1.0)
    assert_equal(g.fsm.current_state, 1)


def _leaves_at(
    use_skin: Bool, looping: Bool, duration: Float32, speed: Float32, exit: Float32, set_at: Int
) raises -> Int:
    """Step of 1/8 s that takes a transition with a trigger and an exit time when the trigger is set before step
    `set_at` (0: never). Zero if none of 24 steps does."""
    var clip = AnimClipAsset.empty()
    clip.duration = duration
    var clips = Array[AnimClipAsset, 1](fill=clip)
    var descs = Array[AnimClipDesc, 1](fill=AnimClipDesc(0, 0, 0, 0, 0, duration, UInt32(looping)))
    var skin = SkinDesc.zero()
    skin.clip_count = 1
    skin.clips_ptr = UInt64(Int(descs.unsafe_ptr()))
    var g = SkinGraphSlot()
    g.fsm_enabled = 1
    _ = g.fsm.add_state(0, speed, looping)
    _ = g.fsm.add_state(0, speed, looping)
    _ = g.fsm.add_transition(0, 1, trigger_id=7, exit_time_norm=exit)
    var left = 0
    for step in range(1, 25):
        if step == set_at:
            g.fsm.trigger(7)
        if use_skin:
            skin_graph_step(g, skin, 0.125, 1.0)
        else:
            g.fsm.update(0.125, Pointer[AnimClipAsset, ImmAnyOrigin](unsafe_from_address=Int(clips.unsafe_ptr())), 1)
        if g.fsm.current_state == 1:
            left = step
            break
    _ = descs.unsafe_ptr()
    return left


def test_a_triggered_exit_needs_both() raises:
    for use_skin in [False, True]:
        # A loop reaches the exit in every cycle, or once if it lies beyond the first.
        assert_equal(_leaves_at(use_skin, True, 1.0, 1.0, 0.75, 0), 0)
        assert_equal(_leaves_at(use_skin, True, 1.0, 1.0, 0.75, 2), 6)
        assert_equal(_leaves_at(use_skin, True, 1.0, 1.0, 0.75, 7), 14)
        assert_equal(_leaves_at(use_skin, True, 1.0, 1.0, 1.75, 2), 14)
        assert_equal(_leaves_at(use_skin, True, 1.0, 1.0, 1.75, 17), 17)
        # A one-shot stays past its exit, also while it holds the last pose.
        assert_equal(_leaves_at(use_skin, False, 1.0, 1.0, 0.75, 0), 0)
        assert_equal(_leaves_at(use_skin, False, 1.0, 1.0, 0.75, 2), 6)
        assert_equal(_leaves_at(use_skin, False, 1.0, 1.0, 0.75, 7), 7)
        assert_equal(_leaves_at(use_skin, False, 1.0, 1.0, 1.0, 20), 20)
        # A still pose and a clip that plays backwards have no exit to wait for.
        assert_equal(_leaves_at(use_skin, True, 0.0, 1.0, 0.75, 3), 3)
        assert_equal(_leaves_at(use_skin, True, 1.0, -1.0, 0.75, 3), 3)


def test_a_waiting_trigger_ends_with_its_state() raises:
    var descs = Array[AnimClipDesc, 3](fill=AnimClipDesc(0, 0, 0, 0, 0, 1.0, 1))
    var skin = SkinDesc.zero()
    skin.clip_count = 3
    skin.clips_ptr = UInt64(Int(descs.unsafe_ptr()))

    # While trigger 1 waits, the default route to clip 1 does not take it, and it is spent at the exit.
    var routed = SkinGraphSlot()
    skin_graph_init_default_fsm(routed, 3)
    routed.fsm_enabled = 1
    _ = routed.fsm.add_transition(0, 2, trigger_id=1, exit_time_norm=0.75)
    routed.fsm.trigger(1)
    for step in range(1, 9):
        skin_graph_step(routed, skin, 0.125, 1.0)
        assert_equal(routed.fsm.current_state, 0 if step < 6 else 2)

    # Another transition leaves first, so the trigger does not move the next state.
    var left = SkinGraphSlot()
    left.fsm_enabled = 1
    for clip in range(3):
        _ = left.fsm.add_state(clip)
    _ = left.fsm.add_transition(0, 1, exit_time_norm=0.5)
    _ = left.fsm.add_transition(0, 2, trigger_id=7, exit_time_norm=0.75)
    _ = left.fsm.add_transition(1, 2, trigger_id=7)
    left.fsm.trigger(7)
    for step in range(1, 9):
        skin_graph_step(left, skin, 0.125, 1.0)
        assert_equal(left.fsm.current_state, 0 if step < 4 else 1)
    _ = descs.unsafe_ptr()


comptime CHAIN_JOINTS = 256
comptime CHAIN_TRS = CHAIN_JOINTS * 4
comptime CHAIN_IBM = CHAIN_TRS + CHAIN_JOINTS * 40
comptime CHAIN_ROWS = CHAIN_IBM + CHAIN_JOINTS * 48
comptime CHAIN_KEYS = CHAIN_ROWS + CHAIN_JOINTS * 48
comptime CHAIN_BYTES = CHAIN_KEYS + 64


def mock_describe_chain(
    ctx: OpaquePointer[MutUntrackedOrigin], slot: UInt32, out_desc: OpaquePointer[MutUntrackedOrigin]
) abi("C") -> Int32:
    _ = slot
    var b = Int(ctx)
    var d = SkinDesc.zero()
    d.joint_count = CHAIN_JOINTS
    d.parents_ptr = UInt64(b)
    d.bind_trs_ptr = UInt64(b + CHAIN_TRS)
    d.inv_bind_ptr = UInt64(b + CHAIN_IBM)
    d.clip_channels_ptr = UInt64(b + CHAIN_KEYS)
    d.clip_times_ptr = UInt64(b + CHAIN_KEYS + 16)
    d.clip_values_ptr = UInt64(b + CHAIN_KEYS + 32)
    d.clip_channel_count = 1
    d.clip_keyframe_count = 1
    d.clip_duration = 1.0
    Pointer[SkinDesc, MutUntrackedOrigin](unsafe_from_address=Int(out_desc))[] = d
    return 0


def mock_set_chain_palette(
    ctx: OpaquePointer[MutUntrackedOrigin], slot: UInt32, rows: Optional[Pointer[Float32, ImmAnyOrigin]], bone_count: UInt32
) abi("C") -> Int32:
    _ = slot
    for i in range(Int(bone_count) * 12):
        _f32p(Int(ctx), CHAIN_ROWS)[unsafe_offset=i] = rows.value()[unsafe_offset=i]
    return 0


def test_a_rig_of_256_joints_is_driven() raises:
    # A chain of joints 1 cm apart. The clip moves the last one 3 m along X.
    var state = Int(_test_alloc(UInt64(CHAIN_BYTES), 64).value())
    for j in range(CHAIN_JOINTS):
        Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=state)[unsafe_offset=j] = Int32(j - 1)
        var trs = _f32p(state, CHAIN_TRS + j * 40)
        trs[unsafe_offset=1] = 0.01 if j > 0 else 0.0
        for k in range(6, 10):
            trs[unsafe_offset=k] = 1.0
        var ibm = _f32p(state, CHAIN_IBM + j * 48)
        for k in range(3):
            ibm[unsafe_offset=k * 5] = 1.0
        ibm[unsafe_offset=7] = Float32(-0.01) * Float32(j)
    Pointer[SkinChannel, MutUntrackedOrigin](unsafe_from_address=state + CHAIN_KEYS)[] = SkinChannel(
        CHAIN_JOINTS - 1, 0, 0, 1
    )
    _f32p(state, CHAIN_KEYS + 32)[unsafe_offset=0] = 3.0
    _f32p(state, CHAIN_KEYS + 32)[unsafe_offset=1] = 0.01

    var tbl_addr = 0
    var io_addr = 0
    var frame = _make_frame(state, tbl_addr, io_addr)
    var table = Pointer[HostRenderTable, MutUntrackedOrigin](unsafe_from_address=tbl_addr)
    table[].skin_describe = mock_describe_chain
    table[].skin_set_palette = mock_set_chain_palette
    var rt = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(rt, frame, _test_alloc, _test_free), 1)
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.25)), 1)
    var last = _f32p(state, CHAIN_ROWS + (CHAIN_JOINTS - 1) * 48)
    assert_almost_equal(last[unsafe_offset=0], Float32(1.0), atol=1e-5)
    assert_almost_equal(last[unsafe_offset=3], Float32(3.0), atol=1e-5)
    assert_almost_equal(last[unsafe_offset=7], Float32(0.0), atol=1e-3)

    skin_runtime_release(rt, frame, _test_free)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl_addr), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=state), UInt64(CHAIN_BYTES))


def test_interrupted_crossfade_and_fsm_takeover_keep_the_pose() raises:
    var state = _make_mock_state()
    var tbl_addr = 0
    var io_addr = 0
    var frame = _make_frame(state, tbl_addr, io_addr)
    var rt = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(rt, frame, _test_alloc, _test_free), 1)
    var before = PoseBuffer(0)
    var after = PoseBuffer(0)

    _ = skin_runtime_crossfade_clip(rt, 0, 1, Float32(1.0))
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.125)), 1)
    assert_true(skin_runtime_sample_pose(rt, 0, before))
    _ = skin_runtime_crossfade_clip(rt, 0, 0, Float32(1.0))
    assert_true(skin_runtime_sample_pose(rt, 0, after))
    assert_almost_equal(after.get_bone(1).rot.z, before.get_bone(1).rot.z, atol=1e-6)

    # A trigger hands playback to the FSM from the clip on screen, not from state 0.
    _ = skin_runtime_crossfade_clip(rt, 0, 1, Float32(0.0))
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.5)), 1)
    assert_true(skin_runtime_sample_pose(rt, 0, before))
    skin_runtime_fsm_trigger(rt, 0, 0)
    assert_equal(skin_runtime_get_fsm_state(rt, 0), 1)
    assert_true(skin_runtime_sample_pose(rt, 0, after))
    assert_almost_equal(after.get_bone(1).rot.z, before.get_bone(1).rot.z, atol=1e-6)
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.001)), 1)
    assert_equal(skin_runtime_get_fsm_state(rt, 0), 0)
    assert_true(skin_runtime_sample_pose(rt, 0, after))
    assert_almost_equal(after.get_bone(1).rot.z, before.get_bone(1).rot.z, atol=2e-3)

    # While the FSM owns the slot, a clip request leaves its pose and offset alone.
    assert_true(not skin_runtime_crossfade_clip(rt, 0, 1, Float32(1.0)))
    assert_true(skin_runtime_sample_pose(rt, 0, before))
    assert_almost_equal(before.get_bone(1).rot.z, after.get_bone(1).rot.z, atol=1e-6)

    skin_runtime_release(rt, frame, _test_free)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl_addr), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=state), UInt64(STATE_BYTES))


def test_leaving_a_held_clip_does_not_overshoot() raises:
    var state = _make_mock_state()
    var clips = Pointer[AnimClipDesc, MutUntrackedOrigin](unsafe_from_address=state + OFF_CLIPS)
    clips[unsafe_offset=0].looping = 0
    var tbl_addr = 0
    var io_addr = 0
    var frame = _make_frame(state, tbl_addr, io_addr)
    var rt = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(rt, frame, _test_alloc, _test_free), 1)
    for _ in range(3):
        assert_equal(skin_runtime_tick(rt, frame, Float32(0.5)), 1)

    # Clip 0 holds +90 deg. Its offset to clip 1 starts at rest, so the joint only comes back from there.
    assert_true(skin_runtime_crossfade_clip(rt, 0, 1, Float32(1.0)))
    var pose = PoseBuffer(0)
    for _ in range(32):
        assert_equal(skin_runtime_tick(rt, frame, Float32(1.0 / 64)), 1)
        assert_true(skin_runtime_sample_pose(rt, 0, pose))
        assert_true(pose.get_bone(1).rot.z < 0.70710678 + 1e-5)

    skin_runtime_release(rt, frame, _test_free)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl_addr), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=state), UInt64(STATE_BYTES))


def test_skin_runtime_fsm_layer_and_ik() raises:
    var state = _make_3bone_mock_state()
    var tbl_addr = 0
    var io_addr = 0
    var frame = _make_frame_3bone(state, tbl_addr, io_addr)
    var rt = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(rt, frame, _test_alloc, _test_free), 1)

    # 1. AnimStateMachine trigger transitions state 0 -> 1 with 0.25s fade
    skin_runtime_enable_fsm(rt, 0, True)
    assert_equal(skin_runtime_get_fsm_state(rt, 0), 0)
    skin_runtime_fsm_trigger(rt, 0, 1)
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.05)), 1)
    assert_equal(skin_runtime_get_fsm_state(rt, 0), 1)

    # 2. Partial-body BoneMask layer (root_bone=1) leaves root bone 0 identity
    skin_runtime_enable_fsm(rt, 0, False)
    skin_runtime_set_layer(rt, 0, 1, 1, Float32(1.0), False)
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.25)), 1)
    var r = _f32p(state, OFF_ROWS)
    assert_almost_equal(r[unsafe_offset=0], Float32(1.0), atol=1e-4)
    assert_almost_equal(r[unsafe_offset=5], Float32(1.0), atol=1e-4)
    skin_runtime_set_layer(rt, 0, 0, 0, Float32(0.0), False)

    # 3. Analytic Two-Bone IK places end joint (bind pos (0, 2, 0)) onto target (1.2, 0.8, 0.0)
    skin_runtime_set_two_bone_ik(rt, 0, 0, 1, 2, Vec3f(1.2, 0.8, 0.0), Vec3f(0.0, 0.0, 1.0), Float32(1.0))
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.01)), 1)
    var ex = r[unsafe_offset=24 + 1] * 2.0 + r[unsafe_offset=24 + 3]
    var ey = r[unsafe_offset=24 + 5] * 2.0 + r[unsafe_offset=24 + 7]
    var ez = r[unsafe_offset=24 + 9] * 2.0 + r[unsafe_offset=24 + 11]
    assert_almost_equal(ex, Float32(1.2), atol=2e-2)
    assert_almost_equal(ey, Float32(0.8), atol=2e-2)
    assert_almost_equal(ez, Float32(0.0), atol=2e-2)

    # 4. LookAt IK turns joint 1 (+Z forward) toward +X target (2, 1, 0)
    skin_runtime_clear_ik(rt, 0)
    skin_runtime_set_look_at_ik(rt, 0, 1, Vec3f(2.0, 1.0, 0.0), Float32(1.0), Float32(1.57))
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.01)), 1)
    # Column 2 of bone 1's skin rotation maps local +Z to world direction; expect ~+X (c2x > 0.8)
    assert_true(r[unsafe_offset=12 + 2] > Float32(0.8))

    skin_runtime_release(rt, frame, _test_free)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl_addr), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=state), UInt64(STATE_BYTES))


def test_scene_animator_ecs_sync() raises:
    var state = _make_3bone_mock_state()
    var tbl_addr = 0
    var io_addr = 0
    var frame = _make_frame_3bone(state, tbl_addr, io_addr)
    var rt = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(rt, frame, _test_alloc, _test_free), 1)

    var raw = EcsWorld.empty()
    assert_equal(ecs_world_init(raw, _test_alloc, 64, _test_free), 0)
    var ecs = World.from_raw(raw^)
    var cids = rhi_register_scene_components(ecs, _test_alloc, _test_free)
    assert_true(cids.animator_cid >= 0)
    var eid = ecs_spawn_archetype(ecs.raw_mut(), _test_alloc, _test_free, 1, 0, 0, 0.0, 0.0, 0.0)
    var anim = SceneAnimator.default(0)
    anim.flags = ANIM_COMP_FLAG_FSM
    anim.fsm_trigger = 1
    anim.ik_mode = SKIN_IK_TWO_BONE
    anim.ik_bone = 2
    anim.ik_weight = 1.0
    anim.ik_target_x = 1.2; anim.ik_target_y = 0.8; anim.ik_target_z = 0.0
    assert_true(ecs_set_typed[SceneAnimator](ecs.raw_mut(), _test_alloc, _test_free, eid, cids.animator_cid, anim))

    # The preview of Edit leaves a saved trigger alone, and Play starts from the state after loading.
    var p_trig = ecs_get_planar_leaf_ptr(ecs.raw(), eid, cids.animator_cid, 5)
    assert_equal(skin_runtime_sync_ecs(ecs, rt, take_triggers=False), 1)
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.3)), 1)
    assert_equal(Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(p_trig))[], UInt32(1))
    assert_equal(skin_runtime_get_fsm_state(rt, 0), 0)
    skin_runtime_rewind(rt)
    assert_equal(skin_runtime_get_slot(rt, 0).time_s, Float32(0.0))

    assert_equal(skin_runtime_sync_ecs(ecs, rt), 1)
    # One-shot FSM trigger must be consumed back to ANIM_COMP_TRIGGER_NONE
    assert_equal(Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(p_trig))[], ANIM_COMP_TRIGGER_NONE)

    assert_equal(skin_runtime_tick(rt, frame, Float32(0.05)), 1)
    assert_equal(skin_runtime_get_fsm_state(rt, 0), 1)
    var r = _f32p(state, OFF_ROWS)
    var ex = r[unsafe_offset=24 + 1] * 2.0 + r[unsafe_offset=24 + 3]
    var ey = r[unsafe_offset=24 + 5] * 2.0 + r[unsafe_offset=24 + 7]
    var ez = r[unsafe_offset=24 + 9] * 2.0 + r[unsafe_offset=24 + 11]
    assert_almost_equal(ex, Float32(1.2), atol=2e-2)
    assert_almost_equal(ey, Float32(0.8), atol=2e-2)
    assert_almost_equal(ez, Float32(0.0), atol=2e-2)

    skin_runtime_release(rt, frame, _test_free)
    ecs^.destroy()
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl_addr), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=state), UInt64(STATE_BYTES))


def test_only_the_owner_of_a_shared_slot_drives_it() raises:
    var state = _make_mock_state()
    var tbl_addr = 0
    var io_addr = 0
    var frame = _make_frame(state, tbl_addr, io_addr)
    var rt = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(rt, frame, _test_alloc, _test_free), 1)
    var raw = EcsWorld.empty()
    assert_equal(ecs_world_init(raw, _test_alloc, 64, _test_free), 0)
    var ecs = World.from_raw(raw^)
    var cid = rhi_register_scene_components(ecs, _test_alloc, _test_free).animator_cid
    var entities = List[UInt64]()
    for clip in range(2):
        entities.append(ecs_spawn_archetype(ecs.raw_mut(), _test_alloc, _test_free, 1, 0, 0, 0.0, 0.0, 0.0))
        var anim = SceneAnimator.default(0)
        anim.clip_index = UInt32(clip)
        assert_true(ecs_set_typed[SceneAnimator](ecs.raw_mut(), _test_alloc, _test_free, entities[clip], cid, anim))

    # Without the last entity, the slot goes to the one that is left.
    for clip in [1, 0]:
        assert_equal(skin_runtime_owner(ecs, 0), entities[clip])
        for step in range(1, 5):
            _ = skin_runtime_sync_ecs(ecs, rt)
            assert_equal(skin_runtime_tick(rt, frame, Float32(0.125)), 1)
            assert_equal(skin_runtime_get_slot(rt, 0).active_clip, UInt32(clip))
            assert_equal(skin_runtime_get_slot(rt, 0).time_s, Float32(0.125) * Float32(step))
        assert_true(ecs_despawn(ecs.raw_mut(), entities[clip]))
    assert_equal(skin_runtime_sync_ecs(ecs, rt), 0)

    skin_runtime_release(rt, frame, _test_free)
    ecs^.destroy()
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl_addr), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=state), UInt64(STATE_BYTES))


def _assert_uploads(
    mut ecs: World, mut rt: SkinRuntime, frame: FrameState, state: Int, count: Int, w0: Float32, w1: Float32
) raises:
    """Two frames later, the renderer has had `count` uploads in all, and the last one gave these weights."""
    for _ in range(2):
        _ = skin_runtime_sync_ecs(ecs, rt)
        _ = skin_runtime_show(rt, frame)
    assert_equal(Int(_u32p(state, OFF_MORPH_CALLS)[]), count)
    assert_equal((_f32p(state, OFF_MORPH_W)[], _f32p(state, OFF_MORPH_W)[unsafe_offset=1]), (w0, w1))


def test_morph_weights_follow_the_owner_of_the_slot() raises:
    var state = _make_mock_state()
    var tbl_addr = 0
    var io_addr = 0
    var frame = _make_frame(state, tbl_addr, io_addr)
    var rt = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(rt, frame, _test_alloc, _test_free), 1)
    var raw = EcsWorld.empty()
    assert_equal(ecs_world_init(raw, _test_alloc, 64, _test_free), 0)
    var ecs = World.from_raw(raw^)
    var cid = rhi_register_scene_components(ecs, _test_alloc, _test_free).animator_cid
    var objects = List[UInt64]()
    for _ in range(2):
        var eid = ecs_spawn_archetype(ecs.raw_mut(), _test_alloc, _test_free, 1, 0, 0, 0.0, 0.0, 0.0)
        assert_true(ecs_set_typed[SceneAnimator](ecs.raw_mut(), _test_alloc, _test_free, eid, cid, SceneAnimator.default(0)))
        objects.append(eid)
    var first = Entity.from_raw(objects[0])
    var owner = Entity.from_raw(objects[1])

    # An upload without the component would replace the weights of the pack. The first object does not drive the slot.
    _assert_uploads(ecs, rt, frame, state, 0, 0.0, 0.0)
    assert_true(ecs.insert(first, MorphWeights(0.5, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)))
    _assert_uploads(ecs, rt, frame, state, 0, 0.0, 0.0)

    assert_true(ecs.insert(owner, MorphWeights(0.75, 0.25, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)))
    _assert_uploads(ecs, rt, frame, state, 1, 0.75, 0.25)
    assert_equal(Int(_u32p(state, OFF_MORPH_COUNT)[]), 2)
    var nan = Float32(0.0) / Float32(0.0)
    assert_true(ecs.insert(owner, MorphWeights(nan, 5.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)))
    _assert_uploads(ecs, rt, frame, state, 2, 0.0, 2.0)

    assert_true(ecs_despawn(ecs.raw_mut(), objects[1]))
    _assert_uploads(ecs, rt, frame, state, 3, 0.5, 0.0)
    assert_true(ecs.remove[MorphWeights](first))
    _assert_uploads(ecs, rt, frame, state, 4, 0.0, 0.0)
    # Weights of 0 also replace those of the pack.
    assert_true(ecs.insert(first, MorphWeights(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)))
    _assert_uploads(ecs, rt, frame, state, 5, 0.0, 0.0)

    skin_runtime_release(rt, frame, _test_free)
    ecs^.destroy()
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl_addr), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=state), UInt64(STATE_BYTES))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
