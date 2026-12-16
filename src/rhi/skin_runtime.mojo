"""Core-side skeletal animation runtime over `MalphasHostRenderTable`.

Evaluates the baked clip of every GPU-skinned mesh slot with `malphas_animation`, lets gameplay code
edit the pose (IK, layers, procedural bones) between `skin_runtime_sample_pose` and
`skin_runtime_submit_pose`, and streams the resulting skin palettes to the PAL. Slots the core never
submits keep playing the baked clip inside the PAL, so the runtime is strictly opt-in per slot.
"""

from std.sys import size_of
from abi.host import AllocPagesFn, FreePagesFn, FrameState, HostIoTable, HostRenderTable, SkinDesc
from math import Mat3x4, Quat, Vec3f
from animation import (
    MAX_ANIM_BONES,
    BoneTransform,
    PoseBuffer,
    SkeletonAsset,
    anim_compute_skin_palette,
    skeleton_destroy,
    skeleton_init,
    skeleton_set_bone,
    skeleton_set_inv_bind,
)

comptime SKIN_RUNTIME_MAX_SLOTS: Int = 16
comptime SKIN_PATH_TRANSLATION: UInt32 = 0
comptime SKIN_PATH_ROTATION: UInt32 = 1
comptime SKIN_PATH_SCALE: UInt32 = 2


@fieldwise_init
struct SkinChannel(TrivialRegisterPassable):
    """16-byte baked clip channel (mirrors the PAL `ManimChannel16` layout)."""
    var joint_index: UInt32
    var target_path: UInt32
    var key_offset: UInt32
    var key_count: UInt32


@fieldwise_init
struct SkinSlot(TrivialRegisterPassable):
    """Per-slot runtime state. `desc` pointers stay valid until the render table generation changes."""
    var skel: SkeletonAsset
    var desc: SkinDesc
    var time_s: Float32
    var speed: Float32
    var playing: UInt32
    var driven: UInt32
    var valid: UInt32

    @staticmethod
    def empty() -> Self:
        return Self(SkeletonAsset.empty(), SkinDesc.zero(), 0.0, 1.0, 1, 0, 0)


@fieldwise_init
struct SkinRuntime(TrivialRegisterPassable):
    """64-byte handle; slots and palette scratch live in one host page block."""
    var block_ptr: UInt64
    var block_bytes: UInt64
    var generation: UInt64
    var slot_count: UInt32
    var attached: UInt32
    var pad0: UInt64
    var pad1: UInt64
    var pad2: UInt64
    var pad3: UInt64

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 0)


comptime _SLOTS_BYTES: Int = ((SKIN_RUNTIME_MAX_SLOTS * size_of[SkinSlot]()) + 63) & ~63
comptime _MATS_BYTES: Int = MAX_ANIM_BONES * 48
comptime _OFF_MODEL: Int = _SLOTS_BYTES
comptime _OFF_SKIN: Int = _OFF_MODEL + _MATS_BYTES
comptime _OFF_ROWS: Int = _OFF_SKIN + _MATS_BYTES
comptime _OFF_DESC: Int = _OFF_ROWS + _MATS_BYTES
comptime _BLOCK_BYTES: Int = ((_OFF_DESC + 128) + 4095) & ~4095


@always_inline
def _slots(rt: SkinRuntime) -> Pointer[SkinSlot, MutUntrackedOrigin]:
    return Pointer[SkinSlot, MutUntrackedOrigin](unsafe_from_address=Int(rt.block_ptr))


@always_inline
def _f32(addr: UInt64) -> Pointer[Float32, ImmutAnyOrigin]:
    return Pointer[Float32, ImmutAnyOrigin](unsafe_from_address=Int(addr))


def _render_table_addr(frame: FrameState) -> UInt64:
    if frame.io_table_ptr == 0:
        return 0
    return Pointer[HostIoTable, ImmutAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[].render_table_ptr


@always_inline
def _mat_from_rows(m: Pointer[Float32, ImmutAnyOrigin], base: Int) -> Mat3x4:
    return Mat3x4(
        m[unsafe_offset=base + 0], m[unsafe_offset=base + 4], m[unsafe_offset=base + 8],
        m[unsafe_offset=base + 1], m[unsafe_offset=base + 5], m[unsafe_offset=base + 9],
        m[unsafe_offset=base + 2], m[unsafe_offset=base + 6], m[unsafe_offset=base + 10],
        m[unsafe_offset=base + 3], m[unsafe_offset=base + 7], m[unsafe_offset=base + 11],
    )


def _free_slots(mut rt: SkinRuntime, free_fn: FreePagesFn):
    if rt.block_ptr == 0:
        return
    var slots = _slots(rt)
    for i in range(SKIN_RUNTIME_MAX_SLOTS):
        var s = slots[unsafe_offset=i]
        if s.skel.base_ptr != 0:
            skeleton_destroy(s.skel, free_fn)
        slots[unsafe_offset=i] = SkinSlot.empty()
    rt.slot_count = 0


def _build_slot(alloc_fn: AllocPagesFn, d: SkinDesc, mut out: SkinSlot) -> Bool:
    out = SkinSlot.empty()
    var jc = Int(d.joint_count)
    if jc <= 0 or jc > MAX_ANIM_BONES or d.parents_ptr == 0 or d.inv_bind_ptr == 0 or d.bind_trs_ptr == 0:
        return False
    var skel = SkeletonAsset.empty()
    if not skeleton_init(skel, alloc_fn, jc):
        return False
    var parents = Pointer[Int32, ImmutAnyOrigin](unsafe_from_address=Int(d.parents_ptr))
    var trs = _f32(d.bind_trs_ptr)
    var ibm = _f32(d.inv_bind_ptr)
    var ok = True
    for b in range(jc):
        var t = b * 10
        var placed = skeleton_set_bone(
            skel, b, Int16(parents[unsafe_offset=b]),
            trs[unsafe_offset=t + 0], trs[unsafe_offset=t + 1], trs[unsafe_offset=t + 2],
            trs[unsafe_offset=t + 3], trs[unsafe_offset=t + 4], trs[unsafe_offset=t + 5], trs[unsafe_offset=t + 6],
            trs[unsafe_offset=t + 7], trs[unsafe_offset=t + 8], trs[unsafe_offset=t + 9],
        )
        # Non-topological joint order cannot be evaluated in one FK pass; leave the slot to the PAL.
        ok = ok and placed and skeleton_set_inv_bind(skel, b, _mat_from_rows(ibm, b * 12))
    out = SkinSlot(skel, d, 0.0, 1.0, 1, 0, UInt32(1) if ok else UInt32(0))
    return ok


def skin_runtime_sync(
    mut rt: SkinRuntime,
    frame: FrameState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Int:
    """Attaches to the host render table and rebuilds slots whenever the PAL reloads skins."""
    var tbl_addr = _render_table_addr(frame)
    if tbl_addr == 0:
        if rt.attached != 0:
            _free_slots(rt, free_fn)
            rt.attached = 0
        return 0
    var tbl = Pointer[HostRenderTable, ImmutAnyOrigin](unsafe_from_address=Int(tbl_addr))[]
    if rt.attached != 0 and tbl.skin_generation == rt.generation:
        return Int(rt.slot_count)

    if rt.block_ptr == 0:
        var mem = alloc_fn(UInt64(_BLOCK_BYTES), 64)
        if not mem:
            return 0
        rt.block_ptr = UInt64(Int(mem.value()))
        rt.block_bytes = UInt64(_BLOCK_BYTES)
        var slots0 = _slots(rt)
        for i in range(SKIN_RUNTIME_MAX_SLOTS):
            slots0[unsafe_offset=i] = SkinSlot.empty()

    _free_slots(rt, free_fn)
    var n = min(Int(tbl.skin_slot_count(tbl.ctx)), SKIN_RUNTIME_MAX_SLOTS)
    var desc_addr = rt.block_ptr + UInt64(_OFF_DESC)
    var slots = _slots(rt)
    for i in range(n):
        if tbl.skin_describe(tbl.ctx, UInt32(i), OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(desc_addr))) != 0:
            continue
        var d = Pointer[SkinDesc, ImmutAnyOrigin](unsafe_from_address=Int(desc_addr))[]
        var slot = SkinSlot.empty()
        _ = _build_slot(alloc_fn, d, slot)
        slots[unsafe_offset=i] = slot
    rt.slot_count = UInt32(n)
    rt.generation = tbl.skin_generation
    rt.attached = 1
    return n


def _sample_channel(d: SkinDesc, ch: SkinChannel, t: Float32, mut v: SIMD[DType.float32, 4]):
    var off = Int(ch.key_offset)
    var cnt = Int(ch.key_count)
    if cnt <= 0 or off + cnt > Int(d.clip_keyframe_count):
        return
    var times = _f32(d.clip_times_ptr)
    var vals = _f32(d.clip_values_ptr)
    var lo = 0
    var alpha = Float32(0.0)
    if cnt > 1 and t > times[unsafe_offset=off]:
        if t >= times[unsafe_offset=off + cnt - 1]:
            lo = cnt - 1
        else:
            var hi = cnt - 1
            while lo + 1 < hi:
                var mid = (lo + hi) >> 1
                if times[unsafe_offset=off + mid] <= t:
                    lo = mid
                else:
                    hi = mid
            var t0 = times[unsafe_offset=off + lo]
            var t1 = times[unsafe_offset=off + lo + 1]
            alpha = (t - t0) / (t1 - t0) if t1 > t0 + Float32(1e-6) else Float32(0.0)
    var k0 = (off + lo) * 4
    var k1 = (off + min(lo + 1, cnt - 1)) * 4
    var a = SIMD[DType.float32, 4](vals[unsafe_offset=k0], vals[unsafe_offset=k0 + 1], vals[unsafe_offset=k0 + 2], vals[unsafe_offset=k0 + 3])
    var b = SIMD[DType.float32, 4](vals[unsafe_offset=k1], vals[unsafe_offset=k1 + 1], vals[unsafe_offset=k1 + 2], vals[unsafe_offset=k1 + 3])
    if ch.target_path == SKIN_PATH_ROTATION:
        var q = Quat(a[0], a[1], a[2], a[3]).nlerp(Quat(b[0], b[1], b[2], b[3]), alpha)
        v = SIMD[DType.float32, 4](q.x, q.y, q.z, q.w)
    else:
        v = a + (b - a) * alpha


def skin_runtime_sample_pose(rt: SkinRuntime, slot: Int, mut pose: PoseBuffer) -> Bool:
    """Writes bind pose + baked clip at the slot's current time into `pose` (local bone space)."""
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return False
    var s = _slots(rt)[unsafe_offset=slot]
    if s.valid == 0:
        return False
    var jc = Int(s.skel.bone_count)
    pose.reset_identity(jc)
    for b in range(jc):
        pose.set_bone(b, s.skel.bind_transform(b))
    if s.desc.clip_channel_count == 0 or s.desc.clip_channels_ptr == 0:
        return True
    var chans = Pointer[SkinChannel, ImmutAnyOrigin](unsafe_from_address=Int(s.desc.clip_channels_ptr))
    for c in range(Int(s.desc.clip_channel_count)):
        var ch = chans[unsafe_offset=c]
        var j = Int(ch.joint_index)
        if j >= jc:
            continue
        var v = SIMD[DType.float32, 4](0.0, 0.0, 0.0, 1.0)
        _sample_channel(s.desc, ch, s.time_s, v)
        var bt = pose.get_bone(j)
        if ch.target_path == SKIN_PATH_TRANSLATION:
            bt.pos = Vec3f(v[0], v[1], v[2])
        elif ch.target_path == SKIN_PATH_ROTATION:
            bt.rot = Quat(v[0], v[1], v[2], v[3])
        elif ch.target_path == SKIN_PATH_SCALE:
            bt.scale = Vec3f(v[0], v[1], v[2])
        pose.set_bone(j, bt)
    return True


def skin_runtime_submit_pose(mut rt: SkinRuntime, frame: FrameState, slot: Int, pose: PoseBuffer) -> Bool:
    """Evaluates FK + inverse bind for `pose` and uploads the palette; the slot becomes core-driven."""
    var tbl_addr = _render_table_addr(frame)
    if tbl_addr == 0 or rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return False
    var slots = _slots(rt)
    var s = slots[unsafe_offset=slot]
    if s.valid == 0:
        return False
    var model = Pointer[Mat3x4, MutUntrackedOrigin](unsafe_from_address=Int(rt.block_ptr + UInt64(_OFF_MODEL)))
    var skin = Pointer[Mat3x4, MutUntrackedOrigin](unsafe_from_address=Int(rt.block_ptr + UInt64(_OFF_SKIN)))
    anim_compute_skin_palette(s.skel, pose, model, skin)
    var jc = Int(s.skel.bone_count)
    var rows_addr = rt.block_ptr + UInt64(_OFF_ROWS)
    var rows = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(rows_addr))
    for b in range(jc):
        var m = skin[unsafe_offset=b]
        var o = b * 12
        rows[unsafe_offset=o + 0] = m.c0x; rows[unsafe_offset=o + 1] = m.c1x; rows[unsafe_offset=o + 2] = m.c2x; rows[unsafe_offset=o + 3] = m.c3x
        rows[unsafe_offset=o + 4] = m.c0y; rows[unsafe_offset=o + 5] = m.c1y; rows[unsafe_offset=o + 6] = m.c2y; rows[unsafe_offset=o + 7] = m.c3y
        rows[unsafe_offset=o + 8] = m.c0z; rows[unsafe_offset=o + 9] = m.c1z; rows[unsafe_offset=o + 10] = m.c2z; rows[unsafe_offset=o + 11] = m.c3z
    var tbl = Pointer[HostRenderTable, ImmutAnyOrigin](unsafe_from_address=Int(tbl_addr))[]
    if tbl.skin_set_palette(tbl.ctx, UInt32(slot), _f32(rows_addr), UInt32(jc)) != 0:
        return False
    s.driven = 1
    slots[unsafe_offset=slot] = s
    return True


def skin_runtime_set_playback(mut rt: SkinRuntime, slot: Int, speed: Float32, playing: Bool, time_s: Float32 = -1.0):
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return
    var slots = _slots(rt)
    var s = slots[unsafe_offset=slot]
    s.speed = speed
    s.playing = UInt32(1) if playing else UInt32(0)
    if time_s >= 0.0:
        s.time_s = time_s
    slots[unsafe_offset=slot] = s


def skin_runtime_tick(mut rt: SkinRuntime, frame: FrameState, dt: Float32) -> Int:
    """Advances every playing slot and uploads its palette. Returns the number of animated slots."""
    if rt.attached == 0 or rt.block_ptr == 0:
        return 0
    var animated = 0
    var pose = PoseBuffer(0)
    var slots = _slots(rt)
    for i in range(Int(rt.slot_count)):
        var s = slots[unsafe_offset=i]
        if s.valid == 0 or s.playing == 0:
            continue
        var dur = s.desc.clip_duration
        if dur > Float32(1e-4):
            s.time_s += dt * s.speed
            if s.desc.clip_looping != 0:
                s.time_s = s.time_s - dur * Float32(Int(s.time_s / dur))
                if s.time_s < 0.0:
                    s.time_s += dur
            else:
                s.time_s = min(max(s.time_s, Float32(0.0)), dur)
        slots[unsafe_offset=i] = s
        if skin_runtime_sample_pose(rt, i, pose) and skin_runtime_submit_pose(rt, frame, i, pose):
            animated += 1
    return animated


def skin_runtime_release(mut rt: SkinRuntime, frame: FrameState, free_fn: FreePagesFn):
    """Hands every core-driven slot back to the PAL clip and frees all runtime memory."""
    var tbl_addr = _render_table_addr(frame)
    if rt.block_ptr != 0 and tbl_addr != 0 and rt.attached != 0:
        var tbl = Pointer[HostRenderTable, ImmutAnyOrigin](unsafe_from_address=Int(tbl_addr))[]
        if tbl.skin_generation == rt.generation:
            var slots = _slots(rt)
            for i in range(Int(rt.slot_count)):
                if slots[unsafe_offset=i].driven != 0:
                    _ = tbl.skin_set_palette(tbl.ctx, UInt32(i), None, 0)
    _free_slots(rt, free_fn)
    if rt.block_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(rt.block_ptr)), rt.block_bytes)
    rt = SkinRuntime.empty()


def verify_skin_runtime_layouts():
    comptime assert size_of[SkinChannel]() == 16
    comptime assert size_of[SkinRuntime]() == 64
