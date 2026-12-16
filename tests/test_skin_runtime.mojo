"""Core skin runtime against a mock `MalphasHostRenderTable` (no GPU required)."""

from std.ffi import external_call
from std.math import cos, sin
from std.testing import assert_almost_equal, assert_equal, assert_true, TestSuite
from abi.host import AnimClipDesc, FrameState, HostRenderTable, SkinDesc
from animation import PoseBuffer
from rhi.skin_runtime import (
    SkinRuntime,
    SkinChannel,
    skin_runtime_crossfade_clip,
    skin_runtime_get_slot,
    skin_runtime_release,
    skin_runtime_sample_pose,
    skin_runtime_set_morph_weight,
    skin_runtime_set_playback,
    skin_runtime_submit_pose,
    skin_runtime_sync,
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
comptime OFF_CALLS = 640
comptime OFF_BONES = 644
comptime OFF_RELEASED = 648
comptime OFF_GEN = 656
comptime OFF_CLIPS = 672
comptime OFF_CHAN1 = 768
comptime OFF_VALUES1 = 800
comptime OFF_MORPH_W = 864
comptime OFF_MORPH_CALLS = 900
comptime OFF_MORPH_COUNT = 904
comptime STATE_BYTES = 1024


def _test_alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var p = external_call["aligned_alloc", Int](Int(max(align_bytes, UInt32(64))), Int((size_bytes + 63) & ~63))
    if p == 0:
        return None
    external_call["memset", NoneType](p, Int32(0), Int((size_bytes + 63) & ~63))
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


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
    ctx: OpaquePointer[MutUntrackedOrigin], slot: UInt32, weights: Optional[Pointer[Float32, ImmutAnyOrigin]], count: UInt32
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
    ctx: OpaquePointer[MutUntrackedOrigin], slot: UInt32, rows: Optional[Pointer[Float32, ImmutAnyOrigin]], bone_count: UInt32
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
        0,
    )
    io_addr = Int(_test_alloc(32, 64).value())
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=io_addr + 24)[] = UInt64(tbl_addr)
    var fs_addr = Int(_test_alloc(192, 64).value())
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=fs_addr + 112)[] = UInt64(io_addr)
    var fs = Pointer[FrameState, ImmutAnyOrigin](unsafe_from_address=fs_addr)[]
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


def test_skin_runtime_crossfade_and_morph_weights() raises:
    var state = _make_mock_state()
    var tbl_addr = 0
    var io_addr = 0
    var frame = _make_frame(state, tbl_addr, io_addr)
    var rt = SkinRuntime.empty()
    assert_equal(skin_runtime_sync(rt, frame, _test_alloc, _test_free), 1)

    # Crossfade clip 0 (+90 deg at t=1) -> clip 1 (-90 deg at t=1) over 1.0s; at t=0.5 both are
    # +/-45 deg and 50/50 blend cancels rotation back to ~0 deg.
    skin_runtime_crossfade_clip(rt, 0, 1, Float32(1.0))
    skin_runtime_set_morph_weight(rt, 0, 0, Float32(0.75))
    skin_runtime_set_morph_weight(rt, 0, 1, Float32(0.25))
    assert_equal(skin_runtime_tick(rt, frame, Float32(0.5)), 1)

    var r = _f32p(state, OFF_ROWS)
    var px = r[unsafe_offset=12 + 1] * 2.0 + r[unsafe_offset=12 + 3]
    var py = r[unsafe_offset=12 + 5] * 2.0 + r[unsafe_offset=12 + 7]
    assert_almost_equal(px, Float32(0.0), atol=2e-3)
    assert_almost_equal(py, Float32(2.0), atol=2e-3)

    assert_equal(Int(_u32p(state, OFF_MORPH_CALLS)[]), 1)
    assert_equal(Int(_u32p(state, OFF_MORPH_COUNT)[]), 2)
    assert_almost_equal(_f32p(state, OFF_MORPH_W)[unsafe_offset=0], Float32(0.75), atol=1e-5)
    assert_almost_equal(_f32p(state, OFF_MORPH_W)[unsafe_offset=1], Float32(0.25), atol=1e-5)

    var sl = skin_runtime_get_slot(rt, 0)
    assert_equal(Int(sl.active_clip), 1)
    assert_equal(Int(sl.desc.clip_count), 2)
    assert_equal(Int(sl.desc.morph_target_count), 2)
    assert_almost_equal(sl.get_morph(0), Float32(0.75), atol=1e-5)

    skin_runtime_release(rt, frame, _test_free)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl_addr), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=io_addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=state), UInt64(STATE_BYTES))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
