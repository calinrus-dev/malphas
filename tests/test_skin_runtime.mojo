"""Core skin runtime against a mock `MalphasHostRenderTable` (no GPU required)."""
from std.memory import OpaquePointer

from std.ffi import external_call
from std.math import cos, isfinite, sin
from std.testing import assert_almost_equal, assert_equal, assert_true, TestSuite
from abi.host import AnimClipDesc, FrameState, HostRenderTable, SkinDesc
from animation import ANIM_TRIGGER_NONE, AnimClipAsset, PoseBuffer
from ecs import Entity, StateReader, StateWriter, World
from ecs.slab import COMP_RENDER, COMP_TRANSFORM, COMP_WORLD
from ecs.world import (
    EcsWorld, ecs_despawn, ecs_set_typed, ecs_spawn_archetype, ecs_world_init, ecs_get_planar_leaf_ptr,
)
from math import Vec3f
from scene.scene_animation import SCENE_CUE_CAPACITY, AnimBlend, AnimCues, MorphWeights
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
from anim_runtime.skin_cues import AnimCue, skin_cue_clock, skin_cues_step
from anim_runtime.skin_instances import skin_runtime_owner, skin_runtime_posed, skin_runtime_sync_ecs
from anim_runtime.skin_runtime import (
    SKIN_NO_SLOT,
    SKIN_RUNTIME_MAX_INSTANCES,
    SkinRuntime,
    _graph_at,
    skin_runtime_advance,
    skin_runtime_clear_ik,
    skin_runtime_crossfade_clip,
    skin_runtime_enable_fsm,
    skin_runtime_fsm_trigger,
    skin_runtime_get_slot,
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
    skin_runtime_tick,
    verify_skin_runtime_layouts,
)
from anim_runtime.skin_state import skin_state_count, skin_state_load, skin_state_save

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
comptime OFF_CHAN1 = 896
comptime OFF_VALUES1 = 928
comptime OFF_MORPH_W = 992
comptime OFF_MORPH_CALLS = 1028
comptime OFF_MORPH_COUNT = 1032
comptime OFF_TAKES = 1036  # Whether the renderer takes a list of instances. If not, it answers -2
comptime OFF_LISTS = 1040  # How many lists it got
comptime OFF_LIST = 1088  # The last one
comptime OFF_TILT = 1344  # What the last palette of each pose does to joint 1: the sine of its turn
comptime OFF_FIRST_W = 1664  # First weight of the last upload of each pose
comptime OFF_PACK_W = 1984
comptime OFF_JOINTS = 2016
comptime OFF_TARGETS = 2020
comptime OFF_CLIP_COUNT = 2024
comptime OFF_MORPH_CHAN = 2048
comptime OFF_MORPH_TIMES = 2080
comptime OFF_MORPH_VALUES = 2096
comptime OFF_CLIPS = 2176  # 16 of them
comptime STATE_BYTES = 2816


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


def mock_set_instances(
    ctx: OpaquePointer[MutUntrackedOrigin], slots: Optional[Pointer[UInt32, ImmAnyOrigin]], count: UInt32,
    first: Pointer[UInt32, MutUntrackedOrigin],
) abi("C") -> Int32:
    var b = Int(ctx)
    if count == 0:
        return 0
    _u32p(b, OFF_LISTS)[] += 1
    if _u32p(b, OFF_TAKES)[] == 0:
        return -2
    for i in range(Int(count)):
        _u32p(b, OFF_LIST)[unsafe_offset=i] = slots.value()[unsafe_offset=i]
    first[] = 1984
    return 0


def mock_describe(ctx: OpaquePointer[MutUntrackedOrigin], slot: UInt32, out_desc: OpaquePointer[MutUntrackedOrigin]) abi("C") -> Int32:
    if slot != 0:
        return -1
    var b = Int(ctx)
    var d = SkinDesc.zero()
    d.joint_count = _u32p(b, OFF_JOINTS)[]
    d.vertex_count = 4
    d.generation = _u32p(b, OFF_GEN)[]
    d.parents_ptr = UInt64(b + OFF_PARENTS)
    d.bind_trs_ptr = UInt64(b + OFF_TRS)
    d.inv_bind_ptr = UInt64(b + OFF_IBM)
    d.clip_count = _u32p(b, OFF_CLIP_COUNT)[]
    d.morph_target_count = _u32p(b, OFF_TARGETS)[]
    d.clips_ptr = UInt64(b + OFF_CLIPS)
    d.morph_weights_ptr = UInt64(b + OFF_PACK_W)
    Pointer[SkinDesc, MutUntrackedOrigin](unsafe_from_address=Int(out_desc))[] = d
    return 0


def mock_set_morph_weights(
    ctx: OpaquePointer[MutUntrackedOrigin], slot: UInt32, weights: Optional[Pointer[Float32, ImmAnyOrigin]], count: UInt32
) abi("C") -> Int32:
    var b = Int(ctx)
    if not weights:
        return 0
    var src = weights.value()
    _f32p(b, OFF_FIRST_W)[unsafe_offset=Int(slot)] = src[]
    var n = min(Int(count), 8)
    for i in range(n):
        _f32p(b, OFF_MORPH_W)[unsafe_offset=i] = src[unsafe_offset=i]
    _u32p(b, OFF_MORPH_CALLS)[] = _u32p(b, OFF_MORPH_CALLS)[] + 1
    _u32p(b, OFF_MORPH_COUNT)[] = count
    return 0


def mock_set_palette(
    ctx: OpaquePointer[MutUntrackedOrigin], slot: UInt32, rows: Optional[Pointer[Float32, ImmAnyOrigin]], bone_count: UInt32
) abi("C") -> Int32:
    var b = Int(ctx)
    if not rows:
        _u32p(b, OFF_RELEASED)[] = 1
        return 0
    var src = rows.value()
    for i in range(Int(bone_count) * 12):
        _f32p(b, OFF_ROWS)[unsafe_offset=i] = src[unsafe_offset=i]
    _u32p(b, OFF_CALLS)[] = _u32p(b, OFF_CALLS)[] + 1
    _u32p(b, OFF_BONES)[] = bone_count
    _f32p(b, OFF_TILT)[unsafe_offset=Int(slot)] = src[unsafe_offset=16]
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
    for i in range(2, 16): clips[unsafe_offset=i] = clips[]
    _u32p(b, OFF_JOINTS)[] = 2; _u32p(b, OFF_TARGETS)[] = 2; _u32p(b, OFF_CLIP_COUNT)[] = 2
    return b


def _make_frame(state: Int, mut tbl_addr: Int, mut io_addr: Int) -> FrameState:
    tbl_addr = Int(_test_alloc(64, 64).value())
    Pointer[HostRenderTable, MutUntrackedOrigin](unsafe_from_address=tbl_addr)[] = HostRenderTable(
        OpaquePointer[MutUntrackedOrigin](unsafe_from_address=state),
        mock_set_instances,
        mock_describe,
        mock_set_palette,
        1,
        mock_set_morph_weights,
        0,
        mock_import_glb,
    )
    io_addr = Int(_test_alloc(48, 64).value())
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
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 48)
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
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 48)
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
        mock_set_instances,
        mock_describe_3bone,
        mock_set_palette,
        1,
        mock_set_morph_weights,
        0,
        mock_import_glb,
    )
    io_addr = Int(_test_alloc(48, 64).value())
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
comptime CHAIN_CLIP = CHAIN_KEYS + 64
comptime CHAIN_BYTES = CHAIN_CLIP + 64


def mock_describe_chain(
    ctx: OpaquePointer[MutUntrackedOrigin], slot: UInt32, out_desc: OpaquePointer[MutUntrackedOrigin]
) abi("C") -> Int32:
    if slot != 0:
        return -1
    var b = Int(ctx)
    var d = SkinDesc.zero()
    d.joint_count = CHAIN_JOINTS
    d.parents_ptr = UInt64(b)
    d.bind_trs_ptr = UInt64(b + CHAIN_TRS)
    d.inv_bind_ptr = UInt64(b + CHAIN_IBM)
    d.clip_count = 1
    d.clips_ptr = UInt64(b + CHAIN_CLIP)
    Pointer[AnimClipDesc, MutUntrackedOrigin](unsafe_from_address=b + CHAIN_CLIP)[] = AnimClipDesc(
        UInt64(b + CHAIN_KEYS), UInt64(b + CHAIN_KEYS + 16), UInt64(b + CHAIN_KEYS + 32), 1, 1, 1.0, 0
    )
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
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 48)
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
    assert_equal(_graph_at(rt, 0)[].fsm.current_state, 1)
    assert_true(skin_runtime_sample_pose(rt, 0, after))
    assert_almost_equal(after.get_bone(1).rot.z, before.get_bone(1).rot.z, atol=1e-6)
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.001)), 1)
    assert_equal(_graph_at(rt, 0)[].fsm.current_state, 0)
    assert_true(skin_runtime_sample_pose(rt, 0, after))
    assert_almost_equal(after.get_bone(1).rot.z, before.get_bone(1).rot.z, atol=2e-3)

    # While the FSM owns the slot, a clip request leaves its pose and offset alone.
    assert_true(not skin_runtime_crossfade_clip(rt, 0, 1, Float32(1.0)))
    assert_true(skin_runtime_sample_pose(rt, 0, before))
    assert_almost_equal(before.get_bone(1).rot.z, after.get_bone(1).rot.z, atol=1e-6)

    skin_runtime_release(rt, frame, _test_free)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl_addr), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 48)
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
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 48)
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
    assert_equal(_graph_at(rt, 0)[].fsm.current_state, 0)
    skin_runtime_fsm_trigger(rt, 0, 1)
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.05)), 1)
    assert_equal(_graph_at(rt, 0)[].fsm.current_state, 1)

    # Turning the FSM off drops a trigger that no step has taken
    skin_runtime_fsm_trigger(rt, 0, 0)
    skin_runtime_enable_fsm(rt, 0, False)
    assert_equal(_graph_at(rt, 0)[].fsm.pending_trigger, ANIM_TRIGGER_NONE)

    # 2. Partial-body BoneMask layer (root_bone=1) leaves root bone 0 identity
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
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 48)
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
    assert_equal(_graph_at(rt, 0)[].fsm.current_state, 0)
    skin_runtime_rewind(rt)
    assert_equal(skin_runtime_get_slot(rt, 0).time_s, Float32(0.0))

    assert_equal(skin_runtime_sync_ecs(ecs, rt), 1)
    # One-shot FSM trigger must be consumed back to ANIM_COMP_TRIGGER_NONE
    assert_equal(Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(p_trig))[], ANIM_COMP_TRIGGER_NONE)

    assert_equal(skin_runtime_tick(rt, frame, Float32(0.05)), 1)
    assert_equal(_graph_at(rt, 0)[].fsm.current_state, 1)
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
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 48)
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
        assert_equal(skin_runtime_owner(ecs, rt, 0), entities[clip])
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
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 48)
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
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 48)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=state), UInt64(STATE_BYTES))


def _live() -> Pointer[UInt8, MutUntrackedOrigin]:
    """Blocks that `_counted_alloc` gave and `_counted_free` did not get back. The value of an environment variable holds them."""
    var name = String("MALPHAS_TEST_LIVE\0"); var value = String("@\0")
    _ = external_call["setenv", Int32](name.unsafe_ptr(), value.unsafe_ptr(), Int32(0))
    var at = external_call["getenv", Int](name.unsafe_ptr())
    _ = name.unsafe_ptr(); _ = value.unsafe_ptr()
    return Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=at)


def _counted_alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    _live()[] += 1
    return _test_alloc(size, align)


def _counted_free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C") -> None:
    _live()[] -= 1
    _test_free(ptr, size)


struct Crowd(Movable):
    """A world whose entities name slot 0, and a renderer that takes instances."""

    var state: Int
    var tbl: Int
    var io: Int
    var frame: FrameState
    var rt: SkinRuntime
    var world: World
    var animator: Int
    var ids: List[UInt64]

    def __init__(out self, count: Int, takes: Bool = True) raises:
        self.state = _make_mock_state()
        _u32p(self.state, OFF_TAKES)[] = UInt32(Int(takes))
        self.tbl = 0; self.io = 0
        self.frame = _make_frame(self.state, self.tbl, self.io)
        self.rt = SkinRuntime.empty()
        assert_equal(skin_runtime_sync(self.rt, self.frame, _counted_alloc, _counted_free), 1)
        var raw = EcsWorld.empty()
        assert_equal(ecs_world_init(raw, _test_alloc, 128, _test_free), 0)
        self.world = World.from_raw(raw^)
        self.animator = rhi_register_scene_components(self.world, _test_alloc, _test_free).animator_cid
        self.ids = List[UInt64]()
        for _ in range(count): self.add()

    def add(mut self, clip: UInt32 = 0) raises:
        var eid = ecs_spawn_archetype(
            self.world.raw_mut(), _test_alloc, _test_free, COMP_TRANSFORM | COMP_WORLD | COMP_RENDER, 0, 0, 0.0, 0.0, 0.0)
        var anim = SceneAnimator.default(0)
        anim.clip_index = clip
        assert_true(ecs_set_typed(self.world.raw_mut(), _test_alloc, _test_free, eid, self.animator, anim))
        self.ids.append(eid)

    def remove(mut self, index: Int) raises:
        assert_true(ecs_despawn(self.world.raw_mut(), self.ids.pop(index)))

    def tick(mut self) -> Int:
        """How many entities have a pose, after 1/8 s."""
        var synced = skin_runtime_sync_ecs(self.world, self.rt)
        _ = skin_runtime_tick(self.rt, self.frame, 0.125)
        return synced

    def lists(self) -> Int:
        return Int(_u32p(self.state, OFF_LISTS)[])

    def tilt(self, pose: Int) -> Float32:
        return _f32p(self.state, OFF_TILT)[unsafe_offset=pose]

    def close(deinit self):
        skin_runtime_release(self.rt, self.frame, _counted_free)
        self.world^.destroy()
        _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=self.tbl), 64)
        _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=self.io), 48)
        _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=self.state), UInt64(STATE_BYTES))


def test_two_drawn_entities_play_their_own_clips() raises:
    var c = Crowd(0)
    c.add(clip=1)
    c.add(clip=0)
    for _ in range(3): assert_equal(c.tick(), 2)
    assert_equal((skin_runtime_owner(c.world, c.rt, 0), skin_runtime_posed(c.rt)[0]), (c.ids[1], c.ids[0]))
    assert_true(c.tilt(0) > 0.3 and c.tilt(16) < -0.3)
    assert_equal((c.lists(), c.rt.first_mesh), (1, UInt32(1984)))
    # The slot keeps its entity when one with a higher index comes.
    c.add()
    assert_equal(c.tick(), 3)
    assert_equal((skin_runtime_owner(c.world, c.rt, 0), skin_runtime_get_slot(c.rt, 0).time_s), (c.ids[1], Float32(0.5)))
    c^.close()


def test_the_66th_entity_of_a_slot_shares_its_pose() raises:
    for takes in [True, False]:
        var c = Crowd(SKIN_RUNTIME_MAX_INSTANCES + 2, takes)
        for _ in range(3): assert_equal(c.tick(), SKIN_RUNTIME_MAX_INSTANCES + 1)
        var posed = skin_runtime_posed(c.rt)
        for i in range(SKIN_RUNTIME_MAX_INSTANCES):
            assert_true(posed[i] != c.ids[0])
            assert_equal(posed[i] != 0, takes)
            assert_equal(skin_runtime_get_slot(c.rt, 16 + i).time_s, Float32(0.375))
        assert_equal(c.lists(), 1)  # A refused list is not sent again in each tick.
        c^.close()


def test_an_entity_reuses_the_instance_of_one_that_died() raises:
    var c = Crowd(3)
    var weights = MorphWeights(0.75, 0.25, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
    assert_true(c.world.insert(Entity.from_raw(c.ids[1]), weights))
    for _ in range(2): _ = c.tick()
    # Each new row gets its weights, as the PAL copied those of the slot.
    var first = _f32p(c.state, OFF_FIRST_W)
    assert_equal((_u32p(c.state, OFF_MORPH_CALLS)[], first[unsafe_offset=16], first[unsafe_offset=17]), (UInt32(2), Float32(0.75), Float32(0.0)))
    c.remove(1)
    c.add()
    assert_equal(c.tick(), 3)
    assert_equal((skin_runtime_posed(c.rt)[0], skin_runtime_get_slot(c.rt, 16).time_s), (c.ids[2], Float32(0.125)))
    assert_equal((_u32p(c.state, OFF_MORPH_CALLS)[], first[unsafe_offset=16]), (UInt32(3), Float32(0.0)))
    assert_equal(c.lists(), 1)
    c^.close()


def test_an_instance_inherits_the_slot_with_its_clock() raises:
    var c = Crowd(2)
    for _ in range(2): _ = c.tick()
    c.add(clip=1)
    for _ in range(3): _ = c.tick()
    # The slot goes to the living entity with the highest index, which came last.
    c.remove(1)
    assert_equal(skin_runtime_owner(c.world, c.rt, 0), c.ids[1])
    assert_equal(c.tick(), 2)
    var s = skin_runtime_get_slot(c.rt, 0)
    assert_equal((s.owner, s.active_clip, s.time_s), (c.ids[1], UInt32(1), Float32(0.5)))
    assert_true(c.tilt(0) < -0.3)
    var posed = skin_runtime_posed(c.rt)
    assert_equal((posed[0], posed[1], c.lists()), (c.ids[0], UInt64(0), 2))
    c^.close()


def test_a_reload_sends_one_list_and_frees_each_skeleton_once() raises:
    var before = _live()[]
    var c = Crowd(5)
    _ = c.tick()
    var held = _live()[]
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=c.tbl + 32)[] = 2
    assert_equal(skin_runtime_sync(c.rt, c.frame, _counted_alloc, _counted_free), 1)
    for _ in range(2): assert_equal(c.tick(), 5)
    assert_equal((c.lists(), _live()[]), (2, held))
    for i in range(SKIN_RUNTIME_MAX_INSTANCES):
        assert_equal(_u32p(c.state, OFF_LIST)[unsafe_offset=i], UInt32(0) if i < 4 else SKIN_NO_SLOT)
    c^.close()
    assert_equal(_live()[], before)


def _shorten_clip_1(state: Int):
    Pointer[AnimClipDesc, MutUntrackedOrigin](unsafe_from_address=state + OFF_CLIPS)[unsafe_offset=1].duration = 0.5


def _pace(param: Float32) -> AnimBlend:
    """Clip 0, of 1 s, at 0 and clip 1, of 0.5 s, at 2."""
    return AnimBlend(param, 0.0, 2.0, 0.0, 0.0, 0, 1, 0, 0)


def _animate(mut c: Crowd, blend: Optional[AnimBlend], animator: SceneAnimator) raises:
    var object = Entity.from_raw(c.ids[0])
    if blend: assert_true(c.world.insert(object, blend.value()))
    assert_true(c.world.insert(object, animator))


def _blended(blend: Optional[AnimBlend], layer: Float32 = 0.0, layer_clip: UInt32 = 1) raises -> Tuple[Float32, Float32]:
    """The clock and the sine of the turn of joint 1 after 3/8 s."""
    var c = Crowd(1)
    _shorten_clip_1(c.state)
    var animator = SceneAnimator.default(0)
    animator.layer_clip = layer_clip; animator.layer_root_bone = 1; animator.layer_weight = layer
    _animate(c, blend, animator)
    for _ in range(3): _ = c.tick()
    var shown = (skin_runtime_get_slot(c.rt, 0).time_s, c.tilt(0))
    c^.close()
    return shown


def test_a_blend_space_plays_in_place_of_its_first_clip() raises:
    var plain = _blended(None)
    var zeros = _blended(AnimBlend(0.0, 0.0, 0.0, 0.0, 0.0, 0, 0, 0, 0))
    assert_equal(zeros[0], plain[0])
    assert_almost_equal(zeros[1], plain[1], atol=1e-6)
    # Half of each: halfway through a cycle of 0.75 s. Clip 0 is at 45 degrees and clip 1 at -21.6.
    var half = _blended(_pace(1.0))
    assert_almost_equal(half[0], Float32(0.5), atol=1e-6)
    assert_almost_equal(half[1], Float32(0.202803), atol=1e-5)
    # A layer of weight 1 hides the blend.
    assert_equal(_blended(_pace(0.0), 1.0)[1], _blended(_pace(2.0), 1.0)[1])
    for missing in [UInt32(2), UInt32(99)]:  # The skin has two clips.
        assert_equal(_blended(_pace(1.0), 1.0, missing), half)


def test_a_damaged_blend_space_shows_a_clip() raises:
    var nan = Float32(0.0) / Float32(0.0)
    var infinite = Float32(1.0) / Float32(0.0)
    var first = _blended(None)
    var last = _blended(_pace(2.0))
    var cases: List[Tuple[AnimBlend, Bool]] = [  # Whether the last sample plays instead of the first
        (_pace(nan), False), (_pace(-infinite), False), (_pace(infinite), True),
        (AnimBlend(1.0, 0.0, -1.0, nan, infinite, 0, 1, 1, 1), False),
        (AnimBlend(1.0, 0.0, 2.0, 0.0, 0.0, 0, 99, 0, 0), False),
        (AnimBlend(1.0, 0.0, 2.0, 0.0, 0.0, 99, 1, 0, 0), False),
        (AnimBlend(1.0, nan, 2.0, 0.0, 0.0, 0, 1, 0, 0), False),
    ]
    for i in range(len(cases)):
        var shown = _blended(cases[i][0])
        var expected = last if cases[i][1] else first
        assert_true(isfinite(shown[1]))
        assert_almost_equal(shown[0], expected[0], atol=1e-6, msg=String("case ", i))
        assert_almost_equal(shown[1], expected[1], atol=1e-6, msg=String("case ", i))


def test_the_parameter_of_a_blend_space_moves_inside_the_tick() raises:
    var c = Crowd(1)
    _shorten_clip_1(c.state)
    var animator = SceneAnimator.default(0)
    _animate(c, _pace(1.0), animator)
    for _ in range(3): _ = c.tick()
    animator.playing = 0
    _animate(c, None, animator)
    _ = c.tick()
    var middle = c.tilt(0)
    var tilts = List[Float32]()
    for step in range(3):  # From 0 to 2 in the last sync
        if step < 2: _animate(c, _pace(Float32(step) * 2.0), animator)
        if step < 2: assert_equal(skin_runtime_sync_ecs(c.world, c.rt), 1)
        assert_equal(skin_runtime_show(c.rt, c.frame, Float32(0.5) if step == 1 else Float32(1.0)), 1)
        tilts.append(c.tilt(0))
    assert_almost_equal(tilts[1], middle, atol=1e-6)
    assert_true(tilts[0] > middle + 0.1 and tilts[2] < middle - 0.1)
    assert_equal(skin_runtime_sync_ecs(c.world, c.rt), 1)
    assert_equal(skin_runtime_show(c.rt, c.frame), 0)
    c^.close()


def test_a_transition_starts_from_the_blend_on_screen() raises:
    # In the same tick the parameter or the clips change, or the component goes away.
    var changes: List[Optional[AnimBlend]] = [_pace(2.0), AnimBlend(0.0, 0.0, 0.0, 0.0, 0.0, 1, 0, 0, 0), None]
    for flags in [UInt32(0), ANIM_COMP_FLAG_FSM]:
        for i in range(len(changes)):
            var c = Crowd(1)
            _shorten_clip_1(c.state)
            var animator = SceneAnimator.default(0)
            animator.flags = flags
            _animate(c, _pace(1.0), animator)
            for _ in range(3): _ = c.tick()
            var before = c.tilt(0)
            assert_almost_equal(before, Float32(0.202803), atol=1e-5)
            if flags == 0: animator.clip_index = 1
            else: animator.fsm_trigger = 1
            if not changes[i]: assert_true(c.world.remove[AnimBlend](Entity.from_raw(c.ids[0])))
            _animate(c, changes[i], animator)
            _ = skin_runtime_sync_ecs(c.world, c.rt)
            assert_equal(skin_runtime_tick(c.rt, c.frame, 0.0), 1)
            assert_equal(skin_runtime_get_slot(c.rt, 0).active_clip, UInt32(1))
            assert_almost_equal(c.tilt(0), before, atol=1e-5, msg=String("flags ", flags, " change ", i))
            c^.close()


def test_a_crossfade_outside_the_sync_starts_from_the_blend_on_screen() raises:
    var changes: List[Optional[AnimBlend]] = [_pace(2.0), AnimBlend(0.0, 0.0, 0.0, 0.0, 0.0, 1, 0, 0, 0), None]
    for playing in [UInt32(0), UInt32(1)]:
        for i in range(len(changes)):
            var c = Crowd(1)
            _shorten_clip_1(c.state)
            var animator = SceneAnimator.default(0)
            _animate(c, _pace(1.0), animator)
            for _ in range(3): _ = c.tick()
            animator.playing = playing
            if not changes[i]: assert_true(c.world.remove[AnimBlend](Entity.from_raw(c.ids[0])))
            _animate(c, changes[i], animator)
            _ = c.tick()
            var before = PoseBuffer(0)
            var after = PoseBuffer(0)
            assert_true(skin_runtime_sample_pose(c.rt, 0, before))
            assert_true(skin_runtime_crossfade_clip(c.rt, 0, 1, 1.0))
            assert_true(skin_runtime_sample_pose(c.rt, 0, after))
            assert_almost_equal(
                after.get_bone(1).rot.z, before.get_bone(1).rot.z, atol=1e-5, msg=String("playing ", playing, " change ", i))
            c^.close()


def test_a_crossfade_keeps_the_speed_of_the_blend_on_screen() raises:
    var tilts = List[Float32]()
    for fades in [False, True]:
        var c = Crowd(1)
        _shorten_clip_1(c.state)
        var animator = SceneAnimator.default(0)
        animator.blend_duration = 1.0
        _animate(c, _pace(1.0), animator)
        for _ in range(3): _ = c.tick()
        if fades:
            animator.clip_index = 1
            _animate(c, _pace(2.0), animator)
        _ = skin_runtime_sync_ecs(c.world, c.rt)
        _ = skin_runtime_tick(c.rt, c.frame, 1.0 / 512.0)
        tilts.append(c.tilt(0))
        c^.close()
    # The rate of the new parameter would add 5e-4.
    assert_almost_equal(tilts[1], tilts[0], atol=1e-4)


def _write_morph_clip(b: Int, path: UInt32):
    """Gives the next reload 8 targets at 0.25. In 1 s clip 0 moves the first weight of `path` from 0 to 1 and holds the
    next three at 0. Its other channel is for the mesh of another skin."""
    var channels = Pointer[SkinChannel, MutUntrackedOrigin](unsafe_from_address=b + OFF_MORPH_CHAN)
    channels[] = SkinChannel(0, path, 0, 2)
    channels[unsafe_offset=1] = SkinChannel(7, path, 2, 2)
    for key in range(4):
        _f32p(b, OFF_MORPH_TIMES)[unsafe_offset=key] = Float32(key % 2)
        _f32p(b, OFF_MORPH_VALUES)[unsafe_offset=key * 4] = Float32([0, 1, -1, -1][key])
    for t in range(8): _f32p(b, OFF_PACK_W)[unsafe_offset=t] = 0.25
    Pointer[AnimClipDesc, MutUntrackedOrigin](unsafe_from_address=b + OFF_CLIPS)[] = AnimClipDesc(
        UInt64(b + OFF_MORPH_CHAN), UInt64(b + OFF_MORPH_TIMES), UInt64(b + OFF_MORPH_VALUES), 2, 4, 1.0, 1
    )
    _u32p(b, OFF_TARGETS)[] = 8


def _morph_clip(mut c: Crowd, joints: UInt32, path: UInt32) raises:
    _write_morph_clip(c.state, path)
    _u32p(c.state, OFF_JOINTS)[] = joints
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=c.tbl + 32)[] += 1
    assert_equal(skin_runtime_sync(c.rt, c.frame, _counted_alloc, _counted_free), 1)


def _step_morphs(mut c: Crowd, alpha: Float32) -> Int:
    """One tick of 1/8 s, drawn at `alpha`."""
    _ = skin_runtime_sync_ecs(c.world, c.rt)
    skin_runtime_advance(c.rt, 0, 0.125)
    return skin_runtime_show(c.rt, c.frame, alpha)


def test_a_clip_moves_the_morph_weights_over_those_of_the_pack() raises:
    for joints in [UInt32(2), UInt32(0)]:
        for path in [UInt32(3), UInt32(4)]:
            var c = Crowd(1)
            _morph_clip(c, joints, path)
            var shown = _f32p(c.state, OFF_MORPH_W)
            var moving = Int(path - 3) * 4
            assert_equal(skin_runtime_get_slot(c.rt, 0).morph[moving], Float32(0.25))
            for tick in range(1, 11):  # Also across the seam of the loop
                assert_equal(_step_morphs(c, 0.5), 1)
                var half = (Float32(tick) - 0.5) / 8.0
                assert_almost_equal(shown[unsafe_offset=moving], half - Float32(Int(half)), atol=1e-6)
                assert_equal((shown[unsafe_offset=moving + 1], shown[unsafe_offset=4 - moving]), (Float32(0.0), Float32(0.25)))
                assert_equal(skin_runtime_show(c.rt, c.frame), 1)
                var end = Float32(tick % 8) / 8.0
                assert_almost_equal(shown[unsafe_offset=moving], end, atol=1e-6)
                assert_equal(skin_runtime_show(c.rt, c.frame), 0)
            assert_equal(_u32p(c.state, OFF_MORPH_COUNT)[], UInt32(8))

            # The component comes before the clip, which goes on with its clock.
            var object = Entity.from_raw(c.ids[0])
            assert_true(c.world.insert(object, MorphWeights(0.75, 0.75, 0.75, 0.75, 0.75, 0.75, 0.75, 0.75)))
            for alpha in [Float32(0.5), Float32(1.0)]:
                _ = _step_morphs(c, alpha)
                assert_equal((shown[unsafe_offset=moving], shown[unsafe_offset=4 - moving]), (Float32(0.75), Float32(0.75)))
            assert_true(c.world.remove[MorphWeights](object))
            _ = _step_morphs(c, 1.0)
            assert_almost_equal(shown[unsafe_offset=moving], Float32(5.0 / 8.0), atol=1e-6)
            assert_equal(shown[unsafe_offset=4 - moving], Float32(0.25))

            # Clip 1 has no weights, so those of the pack come back in the 0.25 s of the transition.
            var animator = SceneAnimator.default(0)
            animator.clip_index = 1
            _animate(c, None, animator)
            for expected in [Float32(0.4375), Float32(0.25)]:
                _ = _step_morphs(c, 1.0)
                assert_almost_equal(shown[unsafe_offset=moving], expected, atol=1e-6)
                assert_equal(shown[unsafe_offset=4 - moving], Float32(0.25))
            c^.close()


def test_morph_weights_fade_when_the_clip_changes() raises:
    """From clip 0, whose weight is its clock, to clip 1, which leaves it at 0.25. Halfway through, half of the offset is left."""
    for joints in [UInt32(2), UInt32(0)]:
        for flags in [UInt32(0), ANIM_COMP_FLAG_FSM]:
            var c = Crowd(1)
            _morph_clip(c, joints, 3)
            var shown = _f32p(c.state, OFF_MORPH_W)
            var animator = SceneAnimator.default(0)
            animator.flags = flags
            _animate(c, None, animator)
            for _ in range(4): _ = _step_morphs(c, 1.0)
            assert_almost_equal(shown[], Float32(0.5), atol=1e-6)
            if flags == 0: animator.clip_index = 1
            else: animator.fsm_trigger = 1
            _animate(c, None, animator)
            # The state machine changes at the end of a tick, and the clip at the start of one.
            var expected: List[Float32] = [0.625, 0.4375, 0.25]
            if flags == 0: expected = [0.375, 0.25]
            for weight in expected:
                assert_equal(_step_morphs(c, 1.0), 1)
                assert_almost_equal(shown[], weight, atol=1e-6, msg=String("joints ", joints, " flags ", flags))
            if joints == 0: assert_equal(_step_morphs(c, 1.0), 0)
            c^.close()


def test_an_interrupted_morph_fade_starts_from_the_weights_on_screen() raises:
    var c = Crowd(1)
    _morph_clip(c, 0, 3)
    for _ in range(4): _ = _step_morphs(c, 1.0)
    var animator = SceneAnimator.default(0)
    animator.clip_index = 1
    _animate(c, None, animator)
    _ = _step_morphs(c, 1.0)
    animator.clip_index = 0
    _animate(c, None, animator)
    _ = skin_runtime_sync_ecs(c.world, c.rt)
    _ = skin_runtime_tick(c.rt, c.frame, 0.0)
    assert_almost_equal(_f32p(c.state, OFF_MORPH_W)[], Float32(0.375), atol=1e-6)
    c^.close()


def test_a_loaded_pose_has_the_weights_of_its_saved_clock() raises:
    """An edit can read them after the sync, before any show. A transition under way is not kept."""
    for clip in [UInt32(0), UInt32(1)]:
        var c = Crowd(1)
        _morph_clip(c, 0, 3)
        for _ in range(3): _ = c.tick()
        var animator = SceneAnimator.default(0)
        animator.clip_index = clip
        _animate(c, None, animator)
        _ = c.tick()
        var page = _test_alloc(4096, 64).value()
        var writer = StateWriter(page.unsafe_bitcast[UInt8](), 4096, 0)
        skin_state_save(c.rt, writer)
        for _ in range(3): _ = c.tick()
        skin_runtime_rewind(c.rt)
        var reader = StateReader(page.unsafe_bitcast[UInt8](), writer.size, True)
        assert_true(skin_state_load(c.world, c.rt, reader, skin_state_count(c.rt)))
        assert_equal(skin_runtime_sync_ecs(c.world, c.rt), 1)
        var expected = Float32(0.5) if clip == 0 else Float32(0.25)
        assert_almost_equal(skin_runtime_get_slot(c.rt, 0).morph[0], expected, atol=1e-6)
        _ = skin_runtime_show(c.rt, c.frame)
        assert_almost_equal(_f32p(c.state, OFF_MORPH_W)[], expected, atol=1e-6)
        _test_free(page, 4096)
        c^.close()


def test_an_empty_clip_shows_the_rest_pose() raises:
    """The renderer keeps one in the place of a clip that it rejects."""
    var c = Crowd(0)
    var clips = Pointer[AnimClipDesc, MutUntrackedOrigin](unsafe_from_address=c.state + OFF_CLIPS)
    clips[unsafe_offset=1] = AnimClipDesc.zero()
    c.add(clip=1)
    for _ in range(3): assert_equal(c.tick(), 1)
    assert_equal(skin_runtime_get_slot(c.rt, 0).time_s, Float32(0.0))
    assert_almost_equal(c.tilt(0), Float32(0.0), atol=1e-6)
    # It cannot be a sample of a blend space, so clip 0 plays alone.
    _animate(c, _pace(2.0), SceneAnimator.default(0))
    for _ in range(3): _ = c.tick()
    assert_equal(skin_runtime_get_slot(c.rt, 0).time_s, Float32(0.375))
    assert_true(c.tilt(0) > 0.3)
    # As a layer it leaves the pose of clip 0.
    var layered = SceneAnimator.default(0)
    layered.layer_clip = 1; layered.layer_root_bone = 0; layered.layer_weight = 1.0
    _animate(c, None, layered)
    _ = c.tick()
    assert_true(c.tilt(0) > 0.3)
    c^.close()


def test_a_blend_space_mixes_the_morph_weights_of_its_clips() raises:
    var c = Crowd(1)
    _morph_clip(c, 0, 3)
    _animate(c, AnimBlend(1.0, 0.0, 2.0, 0.0, 0.0, 0, 1, 0, 0), SceneAnimator.default(0))
    for _ in range(4): assert_equal(_step_morphs(c, 1.0), 1)
    # Half of clip 0 at 0.5 s and half of the pack
    assert_almost_equal(_f32p(c.state, OFF_MORPH_W)[], Float32(0.375), atol=1e-6)
    c^.close()


def test_morph_targets_without_a_clip_let_the_editor_sleep() raises:
    var c = Crowd(1)
    _u32p(c.state, OFF_CLIP_COUNT)[] = 0
    _morph_clip(c, 0, 3)
    _ = c.tick()
    assert_equal(skin_runtime_sync_ecs(c.world, c.rt), 1)
    assert_equal(skin_runtime_tick(c.rt, c.frame, 0.125), 0)
    assert_equal((skin_runtime_get_slot(c.rt, 0).time_s, _u32p(c.state, OFF_MORPH_CALLS)[]), (Float32(0.0), UInt32(0)))
    c^.close()


def test_a_face_that_no_clip_moves_lets_the_editor_sleep() raises:
    """Its clock goes on, as the pack has clips."""
    for held in [False, True]:
        var c = Crowd(1)
        _morph_clip(c, 0, 3)
        var animator = SceneAnimator.default(0)
        if held: assert_true(c.world.insert(Entity.from_raw(c.ids[0]), MorphWeights(0.5, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)))
        else: animator.clip_index = 1  # Without weights
        _animate(c, None, animator)
        for _ in range(2): _ = c.tick()
        assert_equal(_step_morphs(c, 1.0), 0)
        assert_equal(skin_runtime_get_slot(c.rt, 0).time_s, Float32(0.375))
        c^.close()


def test_a_new_owner_starts_from_the_weights_of_its_own_clip() raises:
    """An edit can read them after the sync, before any show."""
    var c = Crowd(1)
    _morph_clip(c, 0, 3)
    for _ in range(4): _ = c.tick()
    assert_equal(skin_runtime_get_slot(c.rt, 0).morph[0], Float32(0.5))
    c.add()
    assert_equal(skin_runtime_sync_ecs(c.world, c.rt), 2)
    assert_equal(skin_runtime_get_slot(c.rt, 16).morph[0], Float32(0.0))
    c.add(clip=1)
    assert_equal(skin_runtime_sync_ecs(c.world, c.rt), 3)
    assert_equal(skin_runtime_get_slot(c.rt, 17).morph[0], Float32(0.25))
    # A row that the renderer still has goes to another entity.
    for _ in range(2): _ = c.tick()
    assert_equal(skin_runtime_get_slot(c.rt, 16).morph[0], Float32(0.25))
    c.remove(1)
    c.add()
    assert_equal(skin_runtime_sync_ecs(c.world, c.rt), 3)
    var s = skin_runtime_get_slot(c.rt, 16)
    assert_equal((s.owner, s.morph[0], s.morph_dirty), (c.ids[2], Float32(0.0), UInt32(1)))
    c^.close()


def _crossed(
    animator: SceneAnimator, blend: Optional[AnimBlend] = None, later: Optional[SceneAnimator] = None, bones: Bool = True,
) raises -> String:
    """What 8 ticks of 1/8 s cross, as `tick:tag`. Cue 1 is for every clip, 2 for clip 0 and 3 for clip 1, all at 0.3 s, and 4 is
    for the end of clip 1. Clip 0 lasts 1 s and clip 1 lasts 0.5 s. `later` is the animator from tick 3 on."""
    var c = Crowd(1)
    _shorten_clip_1(c.state)
    if not bones: _morph_clip(c, 0, 3)
    var cues = AnimCues()
    cues.count = 4
    for i in range(4):
        cues.tag_hash[i] = UInt64(i + 1)
        cues.time_s[i] = 0.5 if i == 3 else 0.3
        cues.clip[i] = UInt32(min(i, 2))
    assert_true(c.world.insert(Entity.from_raw(c.ids[0]), cues))
    _animate(c, blend, animator)
    var text = String()
    var crossed = Array[AnimCue, 2 * SCENE_CUE_CAPACITY](fill=AnimCue(0, 0.0, 0, 0, 0.0))
    for tick in range(1, 9):
        if later and tick == 3: _animate(c, None, later.value())
        _ = skin_runtime_sync_ecs(c.world, c.rt)
        for i in range(skin_cues_step(c.world, c.rt, 0, 0.125, Span(crossed))):
            text += String(tick, ":", crossed[i].tag_hash, " ")
    c^.close()
    return text


def test_a_cue_fires_only_in_its_clip() raises:
    var first = SceneAnimator.default(0)
    var second = first
    second.clip_index = 1
    assert_equal(_crossed(first), "3:1 3:2 ")
    assert_equal(_crossed(first, bones=False), "3:1 3:2 ")
    assert_equal(_crossed(second), "3:1 3:3 4:4 7:1 7:3 8:4 ")
    # The new clip counts from 0 s in the tick that changes it.
    assert_equal(_crossed(first, later=second), "5:1 5:3 6:4 ")
    for step in range(2):
        var still = first
        if step == 0: still.playing = 0
        else: still.speed = 0.0
        assert_equal(_crossed(still), "")


def test_the_state_that_a_tick_starts_in_owns_its_cues() raises:
    var machine = SceneAnimator.default(0)
    machine.flags = ANIM_COMP_FLAG_FSM
    var fired = machine
    fired.fsm_trigger = 1
    assert_equal(_crossed(machine, later=fired), "3:1 3:2 6:1 6:3 7:4 ")


def test_the_heaviest_clip_of_a_blend_space_owns_the_cues() raises:
    var first = SceneAnimator.default(0)
    assert_equal(_crossed(first, _pace(0.0)), "3:1 3:2 ")
    # The first of two alike. A cycle lasts 6 ticks.
    assert_equal(_crossed(first, _pace(1.0)), "2:1 2:2 8:1 8:2 ")
    # Alone, clip 1 takes 4 ticks. Its cues move to the clock of clip 0, and that of every clip stays.
    assert_equal(_crossed(first, _pace(2.0)), "2:1 3:3 4:4 6:1 7:3 8:4 ")

    var c = Crowd(1)
    _shorten_clip_1(c.state)
    _animate(c, _pace(2.0), first)
    _ = c.tick()
    assert_equal(skin_cue_clock(c.rt, 0), (UInt32(1), Float32(0.125)))
    c^.close()


def test_a_layer_fires_the_cues_of_its_clip_on_its_own_clock() raises:
    var animator = SceneAnimator.default(0)
    animator.layer_clip = 1; animator.layer_root_bone = 1; animator.layer_weight = 0.5
    assert_equal(_crossed(animator), "3:1 3:2 3:3 4:4 7:3 8:4 ")
    animator.layer_clip = 0
    assert_equal(_crossed(animator), "3:1 3:2 3:2 ")
    animator.layer_weight = 0.0
    assert_equal(_crossed(animator), "3:1 3:2 ")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
