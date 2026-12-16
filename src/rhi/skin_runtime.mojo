"""Core-side skeletal & morph-target animation runtime over `MalphasHostRenderTable`.

Supports multi-clip playback with smooth crossfade blending (`anim_pose_blend` from
`malphas_animation`), live pose overrides (IK, layers, procedural bones) between
`skin_runtime_sample_pose` and `skin_runtime_submit_pose`, and up to 8 GPU morph targets per slot.
"""

from std.sys import size_of
from abi.host import AllocPagesFn, AnimClipDesc, FreePagesFn, FrameState, HostIoTable, HostRenderTable, SkinDesc
from math import Mat3x4, Quat, Vec3f
from animation import (
    MAX_ANIM_BONES,
    BoneTransform,
    PoseBuffer,
    SkeletonAsset,
    anim_compute_skin_palette,
    anim_pose_blend,
    skeleton_destroy,
    skeleton_init,
    skeleton_set_bone,
    skeleton_set_inv_bind,
)

comptime SKIN_RUNTIME_MAX_SLOTS: Int = 16
comptime SKIN_RUNTIME_MAX_MORPHS: Int = 8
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
    """Per-slot runtime state (multi-clip crossfade + morph target weights)."""
    var skel: SkeletonAsset
    var desc: SkinDesc
    var time_s: Float32
    var speed: Float32
    var playing: UInt32
    var driven: UInt32
    var valid: UInt32
    var active_clip: UInt32
    var prev_clip: UInt32
    var prev_time_s: Float32
    var blend_elapsed: Float32
    var blend_duration: Float32
    var morph_dirty: UInt32
    var morph_w0: Float32
    var morph_w1: Float32
    var morph_w2: Float32
    var morph_w3: Float32
    var morph_w4: Float32
    var morph_w5: Float32
    var morph_w6: Float32
    var morph_w7: Float32

    @staticmethod
    def empty() -> Self:
        return Self(
            SkeletonAsset.empty(), SkinDesc.zero(),
            0.0, 1.0, 1, 0, 0,
            0, 0, 0.0, 0.0, 0.0, 0,
            0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
        )

    @always_inline
    def get_morph(self, idx: Int) -> Float32:
        if idx == 0: return self.morph_w0
        if idx == 1: return self.morph_w1
        if idx == 2: return self.morph_w2
        if idx == 3: return self.morph_w3
        if idx == 4: return self.morph_w4
        if idx == 5: return self.morph_w5
        if idx == 6: return self.morph_w6
        return self.morph_w7

    @always_inline
    def set_morph(mut self, idx: Int, w: Float32):
        var cw = min(max(w, Float32(-2.0)), Float32(2.0))
        if idx == 0: self.morph_w0 = cw
        elif idx == 1: self.morph_w1 = cw
        elif idx == 2: self.morph_w2 = cw
        elif idx == 3: self.morph_w3 = cw
        elif idx == 4: self.morph_w4 = cw
        elif idx == 5: self.morph_w5 = cw
        elif idx == 6: self.morph_w6 = cw
        elif idx == 7: self.morph_w7 = cw
        self.morph_dirty = 1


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
comptime _OFF_MORPH: Int = _OFF_DESC + 128
comptime _BLOCK_BYTES: Int = ((_OFF_MORPH + 64) + 4095) & ~4095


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


def _get_clip_desc(d: SkinDesc, clip_idx: UInt32) -> AnimClipDesc:
    if d.clips_ptr != 0 and clip_idx < d.clip_count:
        return Pointer[AnimClipDesc, ImmutAnyOrigin](unsafe_from_address=Int(d.clips_ptr))[unsafe_offset=Int(clip_idx)]
    if clip_idx == 0 and d.clip_channel_count > 0 and d.clip_channels_ptr != 0:
        return AnimClipDesc(
            d.clip_channels_ptr, d.clip_times_ptr, d.clip_values_ptr,
            d.clip_channel_count, d.clip_keyframe_count, d.clip_duration, d.clip_looping,
        )
    return AnimClipDesc.zero()


def _advance_clip_time(t: Float32, dt: Float32, speed: Float32, c: AnimClipDesc) -> Float32:
    var dur = c.duration
    if dur <= Float32(1e-4):
        return t
    var nt = t + dt * speed
    if c.looping != 0:
        nt = nt - dur * Float32(Int(nt / dur))
        if nt < 0.0:
            nt += dur
        return nt
    return min(max(nt, Float32(0.0)), dur)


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
    if jc == 0 and d.morph_target_count > 0:
        # Morph-only mesh slot (no skeleton)
        out.desc = d
        out.valid = 1
        return True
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
        ok = ok and placed and skeleton_set_inv_bind(skel, b, _mat_from_rows(ibm, b * 12))
    out = SkinSlot(
        skel, d, 0.0, 1.0, 1, 0, UInt32(1) if ok else UInt32(0),
        0, 0, 0.0, 0.0, 0.0, 0,
        0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
    )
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


def _sample_channel(c: AnimClipDesc, ch: SkinChannel, t: Float32, mut v: SIMD[DType.float32, 4]):
    var off = Int(ch.key_offset)
    var cnt = Int(ch.key_count)
    if cnt <= 0 or off + cnt > Int(c.keyframe_count):
        return
    var times = _f32(c.times_ptr)
    var vals = _f32(c.values_ptr)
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


def _sample_clip_into_pose(skel: SkeletonAsset, c: AnimClipDesc, time_s: Float32, mut pose: PoseBuffer):
    var jc = Int(skel.bone_count)
    pose.reset_identity(jc)
    for b in range(jc):
        pose.set_bone(b, skel.bind_transform(b))
    if c.channel_count == 0 or c.channels_ptr == 0:
        return
    var chans = Pointer[SkinChannel, ImmutAnyOrigin](unsafe_from_address=Int(c.channels_ptr))
    for i in range(Int(c.channel_count)):
        var ch = chans[unsafe_offset=i]
        var j = Int(ch.joint_index)
        if j >= jc:
            continue
        var v = SIMD[DType.float32, 4](0.0, 0.0, 0.0, 1.0)
        _sample_channel(c, ch, time_s, v)
        var bt = pose.get_bone(j)
        if ch.target_path == SKIN_PATH_TRANSLATION:
            bt.pos = Vec3f(v[0], v[1], v[2])
        elif ch.target_path == SKIN_PATH_ROTATION:
            bt.rot = Quat(v[0], v[1], v[2], v[3])
        elif ch.target_path == SKIN_PATH_SCALE:
            bt.scale = Vec3f(v[0], v[1], v[2])
        pose.set_bone(j, bt)


def skin_runtime_sample_pose(rt: SkinRuntime, slot: Int, mut pose: PoseBuffer) -> Bool:
    """Samples the active clip (with smooth crossfade from prev_clip if blending) into `pose`."""
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return False
    var s = _slots(rt)[unsafe_offset=slot]
    if s.valid == 0 or s.skel.bone_count == 0:
        return False
    var cur_c = _get_clip_desc(s.desc, s.active_clip)
    _sample_clip_into_pose(s.skel, cur_c, s.time_s, pose)
    if s.blend_duration > Float32(1e-4) and s.blend_elapsed < s.blend_duration:
        var prev_pose = PoseBuffer(0)
        var prev_c = _get_clip_desc(s.desc, s.prev_clip)
        _sample_clip_into_pose(s.skel, prev_c, s.prev_time_s, prev_pose)
        var alpha = min(max(s.blend_elapsed / s.blend_duration, Float32(0.0)), Float32(1.0))
        var blended = PoseBuffer(0)
        anim_pose_blend(prev_pose, pose, alpha, blended)
        pose = blended^
    return True


def skin_runtime_submit_pose(mut rt: SkinRuntime, frame: FrameState, slot: Int, pose: PoseBuffer) -> Bool:
    """Evaluates FK + inverse bind for `pose` and uploads the palette; the slot becomes core-driven."""
    var tbl_addr = _render_table_addr(frame)
    if tbl_addr == 0 or rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return False
    var slots = _slots(rt)
    var s = slots[unsafe_offset=slot]
    if s.valid == 0 or s.skel.bone_count == 0:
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
    s.speed = min(max(speed, Float32(0.0)), Float32(8.0))
    s.playing = UInt32(1) if playing else UInt32(0)
    if time_s >= 0.0:
        s.time_s = time_s
    slots[unsafe_offset=slot] = s


def skin_runtime_crossfade_clip(mut rt: SkinRuntime, slot: Int, target_clip: UInt32, blend_duration_s: Float32 = 0.25):
    """Switches `slot` to `target_clip` with a linear crossfade over `blend_duration_s` seconds."""
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return
    var slots = _slots(rt)
    var s = slots[unsafe_offset=slot]
    var max_c = s.desc.clip_count if s.desc.clip_count > 0 else UInt32(1)
    if target_clip >= max_c or target_clip == s.active_clip:
        return
    s.prev_clip = s.active_clip
    s.prev_time_s = s.time_s
    s.active_clip = target_clip
    s.time_s = 0.0
    s.blend_elapsed = 0.0
    s.blend_duration = max(blend_duration_s, Float32(0.0))
    slots[unsafe_offset=slot] = s


def skin_runtime_set_morph_weight(mut rt: SkinRuntime, slot: Int, target_idx: Int, weight: Float32):
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count) or target_idx < 0 or target_idx >= SKIN_RUNTIME_MAX_MORPHS:
        return
    var slots = _slots(rt)
    var s = slots[unsafe_offset=slot]
    s.set_morph(target_idx, weight)
    slots[unsafe_offset=slot] = s


def skin_runtime_get_slot(rt: SkinRuntime, slot: Int) -> SkinSlot:
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return SkinSlot.empty()
    return _slots(rt)[unsafe_offset=slot]


def skin_runtime_tick(mut rt: SkinRuntime, frame: FrameState, dt: Float32) -> Int:
    """Advances playing slots, blends crossfades, uploads palettes & dirty morph weights."""
    var tbl_addr = _render_table_addr(frame)
    if rt.attached == 0 or rt.block_ptr == 0 or tbl_addr == 0:
        return 0
    var tbl = Pointer[HostRenderTable, ImmutAnyOrigin](unsafe_from_address=Int(tbl_addr))[]
    var animated = 0
    var pose = PoseBuffer(0)
    var slots = _slots(rt)
    var morph_addr = rt.block_ptr + UInt64(_OFF_MORPH)
    var morph_buf = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(morph_addr))

    for i in range(Int(rt.slot_count)):
        var s = slots[unsafe_offset=i]
        if s.valid == 0:
            continue
        var updated = False
        if s.morph_dirty != 0 and s.desc.morph_target_count > 0:
            var mc = min(Int(s.desc.morph_target_count), SKIN_RUNTIME_MAX_MORPHS)
            for t in range(mc):
                morph_buf[unsafe_offset=t] = s.get_morph(t)
            _ = tbl.skin_set_morph_weights(tbl.ctx, UInt32(i), _f32(morph_addr), UInt32(mc))
            s.morph_dirty = 0
            updated = True
        if s.playing != 0 and s.skel.bone_count > 0:
            var cur_c = _get_clip_desc(s.desc, s.active_clip)
            s.time_s = _advance_clip_time(s.time_s, dt, s.speed, cur_c)
            if s.blend_duration > Float32(1e-4) and s.blend_elapsed < s.blend_duration:
                var prev_c = _get_clip_desc(s.desc, s.prev_clip)
                s.prev_time_s = _advance_clip_time(s.prev_time_s, dt, s.speed, prev_c)
                s.blend_elapsed += dt
                if s.blend_elapsed >= s.blend_duration:
                    s.blend_duration = 0.0
            slots[unsafe_offset=i] = s
            if skin_runtime_sample_pose(rt, i, pose) and skin_runtime_submit_pose(rt, frame, i, pose):
                updated = True
        else:
            slots[unsafe_offset=i] = s
        if updated:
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
