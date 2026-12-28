"""Core-side skeletal & morph-target animation runtime over `MalphasHostRenderTable`.

Supports multi-clip playback with inertialized transitions, per-slot `AnimStateMachine`,
partial-body `BoneMask` / additive layers, analytic Two-Bone & LookAt IK, ECS `SceneAnimator`
synchronization, live pose overrides (`skin_runtime_sample_pose` / `skin_runtime_submit_pose`),
and up to 8 GPU morph targets per slot.
"""
from std.memory import OpaquePointer

from std.sys import size_of
from abi.host import AllocPagesFn, AnimClipDesc, FreePagesFn, FrameState, HostIoTable, HostRenderTable, SkinDesc
from ecs import World
from ecs.slab import COMP_DISABLED, COMP_PREFAB
from ecs.archetype import INVALID_ENTITY
from ecs.planar_typed import ecs_get_typed
from ecs.world import ecs_get_planar_leaf_ptr
from math import Mat3x4, Vec3f
from animation import (
    MAX_ANIM_BONES,
    PoseBuffer,
    SkeletonAsset,
    anim_compute_skin_palette,
    skeleton_destroy,
    skeleton_init,
    skeleton_set_bone,
    skeleton_set_inv_bind,
)
from scene.scene_components import (
    ANIM_COMP_FLAG_FSM,
    ANIM_COMP_FLAG_LAYER_ADDITIVE,
    ANIM_COMP_TRIGGER_NONE,
    SceneAnimator,
    rhi_lookup_scene_comp_ids,
)
from anim_runtime.skin_anim_graph import (
    SKIN_BONE_AUTO,
    SkinChannel,
    SkinGraphSlot,
    SkinIkConfig,
    SkinIkMode,
    SkinLayerConfig,
    skin_advance_clip_time,
    skin_clock_before,
    skin_desc_span,
    skin_get_clip_desc,
    skin_graph_apply_post_base,
    skin_graph_inertialize,
    skin_graph_init_default_fsm,
    skin_graph_measure_pending,
    skin_graph_step,
    skin_sample_clip_pose,
    verify_skin_graph_layouts,
)

comptime SKIN_RUNTIME_MAX_SLOTS: Int = 16
comptime SKIN_RUNTIME_MAX_MORPHS: Int = 8


@fieldwise_init
struct SkinSlot(TrivialRegisterPassable):
    """Per-slot runtime state (playing clip + morph target weights)."""
    var skel: SkeletonAsset
    var desc: SkinDesc
    var time_s: Float32
    var speed: Float32
    var playing: UInt32
    var driven: UInt32
    var valid: UInt32
    var active_clip: UInt32
    var morph_dirty: UInt32
    var pose_dirty: UInt32  # The clocks moved since the last upload of the end of a tick
    var moved_s: Float32  # Clip time that the last tick added, before any wrap. 0 after a change of clip or state
    var tick_s: Float32  # Length of the last tick, or 0 if the slot did not play in it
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
            0, 0, 0, 0.0, 0.0,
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
    """64-byte handle; slots, animation graphs, and palette scratch live in one host page block."""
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
comptime _OFF_GRAPH: Int = ((_OFF_MORPH + 64) + 63) & ~63
comptime _GRAPH_BYTES: Int = ((SKIN_RUNTIME_MAX_SLOTS * size_of[SkinGraphSlot]()) + 63) & ~63
comptime _BLOCK_BYTES: Int = ((_OFF_GRAPH + _GRAPH_BYTES) + 4095) & ~4095


@always_inline
def _block_span[T: AnyType, o: Origin](ref [o] rt: SkinRuntime, off: Int, count: Int) -> Span[T, o]:
    """`count` values at one of the `_OFF_*` offsets of an allocated block."""
    return Span(unsafe_ptr=Pointer[T, o](unsafe_from_address=Int(rt.block_ptr) + off), length=count)


@always_inline
def _slots(ref rt: SkinRuntime) -> Span[SkinSlot, origin_of(rt)]:
    return _block_span[SkinSlot](rt, 0, SKIN_RUNTIME_MAX_SLOTS)


@always_inline
def _graph_at(ref rt: SkinRuntime, slot: Int) -> Pointer[SkinGraphSlot, origin_of(rt)]:
    return Pointer(to=_block_span[SkinGraphSlot](rt, _OFF_GRAPH, SKIN_RUNTIME_MAX_SLOTS)[slot])


def _render_table(frame: FrameState) -> Optional[HostRenderTable]:
    if frame.io_table_ptr == 0:
        return None
    var addr = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[].render_table_ptr
    if addr == 0:
        return None
    return Pointer[HostRenderTable, ImmAnyOrigin](unsafe_from_address=Int(addr))[]


@always_inline
def _mat_from_rows[o: ImmOrigin](m: Span[Float32, o], base: Int) -> Mat3x4:
    return Mat3x4(
        m[base + 0], m[base + 4], m[base + 8],
        m[base + 1], m[base + 5], m[base + 9],
        m[base + 2], m[base + 6], m[base + 10],
        m[base + 3], m[base + 7], m[base + 11],
    )


def _free_slots(mut rt: SkinRuntime, free_fn: FreePagesFn):
    if rt.block_ptr == 0:
        return
    var slots = _slots(rt)
    for i in range(SKIN_RUNTIME_MAX_SLOTS):
        var s = slots[i]
        if s.skel.base_ptr != 0:
            skeleton_destroy(s.skel, free_fn)
        slots[i] = SkinSlot.empty()
        _graph_at(rt, i)[] = SkinGraphSlot.empty()
    rt.slot_count = 0


def _build_slot(alloc_fn: AllocPagesFn, d: SkinDesc, mut out: SkinSlot) -> Bool:
    out = SkinSlot.empty()
    var jc = Int(d.joint_count)
    if jc == 0 and d.morph_target_count > 0:
        out.desc = d
        out.valid = 1
        return True
    if jc <= 0 or jc > MAX_ANIM_BONES or d.parents_ptr == 0 or d.inv_bind_ptr == 0 or d.bind_trs_ptr == 0:
        return False
    var skel = SkeletonAsset.empty()
    if not skeleton_init(skel, alloc_fn, jc):
        return False
    var parents = skin_desc_span[Int32](d, d.parents_ptr, jc)
    var trs = skin_desc_span[Float32](d, d.bind_trs_ptr, jc * 10)
    var ibm = skin_desc_span[Float32](d, d.inv_bind_ptr, jc * 12)
    var ok = True
    for b in range(jc):
        var t = b * 10
        var placed = skeleton_set_bone(
            skel, b, Int16(parents[b]),
            trs[t + 0], trs[t + 1], trs[t + 2],
            trs[t + 3], trs[t + 4], trs[t + 5], trs[t + 6],
            trs[t + 7], trs[t + 8], trs[t + 9],
        )
        ok = ok and placed and skeleton_set_inv_bind(skel, b, _mat_from_rows(ibm, b * 12))
    out = SkinSlot(
        skel, d, 0.0, 1.0, 1, 0, UInt32(1) if ok else UInt32(0),
        0, 0, 0, 0.0, 0.0,
        0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0,
    )
    return ok


def skin_runtime_sync(
    mut rt: SkinRuntime,
    frame: FrameState,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Int:
    """Attaches to the host render table and rebuilds slots & default FSMs whenever skins reload."""
    var host = _render_table(frame)
    if not host:
        if rt.attached != 0:
            _free_slots(rt, free_fn)
            rt.attached = 0
        return 0
    var tbl = host.value()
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
            slots0[i] = SkinSlot.empty()
            _graph_at(rt, i)[] = SkinGraphSlot.empty()

    _free_slots(rt, free_fn)
    var n = min(Int(tbl.skin_slot_count(tbl.ctx)), SKIN_RUNTIME_MAX_SLOTS)
    var desc = _block_span[SkinDesc](rt, _OFF_DESC, 1).unsafe_ptr()
    var slots = _slots(rt)
    for i in range(n):
        if tbl.skin_describe(tbl.ctx, UInt32(i), OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(desc))) != 0:
            continue
        var d = desc[]
        var slot = SkinSlot.empty()
        _ = _build_slot(alloc_fn, d, slot)
        slots[i] = slot
        skin_graph_init_default_fsm(_graph_at(rt, i)[], d.clip_count)
    rt.slot_count = UInt32(n)
    rt.generation = tbl.skin_generation
    rt.attached = 1
    return n


def skin_runtime_sample_pose(rt: SkinRuntime, slot: Int, mut pose: PoseBuffer, alpha: Float32 = 1.0) -> Bool:
    """Samples active clip/FSM plus its transition offset, applies BoneMask/additive layer & IK into `pose`.

    Below 1, `alpha` puts each clock that far into what the last tick added to it."""
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return False
    var s = _slots(rt)[slot]
    if s.valid == 0 or s.skel.bone_count == 0:
        return False
    var gp = _graph_at(rt, slot)
    var clip = s.active_clip
    var time_s = s.time_s
    if gp[].fsm_enabled != 0 and gp[].fsm.state_count > 0:
        var pending = gp[].fsm.inertia_pending
        var idx = gp[].fsm.prev_state if pending else gp[].fsm.current_state
        clip = UInt32(max(Int(gp[].fsm.states.unsafe_ptr()[unsafe_offset=idx].clip_idx), 0))
        time_s = gp[].fsm.prev_time_s if pending else gp[].fsm.current_time_s
    var lag = Float32(1.0) - alpha
    var desc = skin_get_clip_desc(s.desc, clip)
    skin_sample_clip_pose(s.skel, desc, skin_clock_before(time_s, s.moved_s * lag, desc), pose)
    # An offset that began inside the tick is younger than the tick.
    gp[].fsm.inertia.apply(pose, min(s.tick_s, gp[].fsm.inertia.elapsed_s) * lag)

    skin_graph_apply_post_base(s.skel, s.desc, gp[], pose, alpha)
    return True


def skin_runtime_submit_pose(mut rt: SkinRuntime, frame: FrameState, slot: Int, pose: PoseBuffer) -> Bool:
    """Evaluates FK + inverse bind for `pose` and uploads the palette; the slot becomes core-driven."""
    var host = _render_table(frame)
    if not host or rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return False
    var slots = _slots(rt)
    var s = slots[slot]
    if s.valid == 0 or s.skel.bone_count == 0:
        return False
    var jc = Int(s.skel.bone_count)
    # Two mutable spans of `rt` cannot share a call, so the scratch range drops its origin.
    var model = _block_span[Mat3x4](rt, _OFF_MODEL, jc).unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var skin = _block_span[Mat3x4](rt, _OFF_SKIN, jc)
    anim_compute_skin_palette(s.skel, pose, Span(unsafe_ptr=model, length=jc), skin)
    var rows = _block_span[Float32](rt, _OFF_ROWS, jc * 12)
    var columns = skin.unsafe_ptr().unsafe_bitcast[Float32]()
    for o in range(0, jc * 12, 12):
        var lo = columns.unsafe_load[width=8](o)
        var hi = columns.unsafe_load[width=4](o + 8)
        var hi2 = hi.join(hi)
        rows.unsafe_ptr().unsafe_store(o, lo.shuffle[0, 3, 6, 9, 1, 4, 7, 10](hi2))
        rows.unsafe_ptr().unsafe_store(o + 8, lo.shuffle[2, 5, 8, 11, 2, 5, 8, 11](hi2).slice[4]())
    var tbl = host.value()
    if tbl.skin_set_palette(tbl.ctx, UInt32(slot), rows.as_imm().unsafe_ptr().unsafe_origin_cast[ImmAnyOrigin](), UInt32(jc)) != 0:
        return False
    s.driven = 1
    slots[slot] = s
    return True


def skin_runtime_set_playback(mut rt: SkinRuntime, slot: Int, speed: Float32, playing: Bool, time_s: Float32 = -1.0):
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return
    var slots = _slots(rt)
    var s = slots[slot]
    s.speed = min(max(speed, Float32(0.0)), Float32(8.0))
    s.playing = UInt32(1) if playing else UInt32(0)
    if time_s >= 0.0:
        s.time_s = time_s
        s.moved_s = 0.0
    slots[slot] = s


def skin_runtime_crossfade_clip(
    mut rt: SkinRuntime, slot: Int, target_clip: UInt32, blend_duration_s: Float32 = 0.25
) -> Bool:
    """Switches `slot` to `target_clip`, decaying the pose offset over `blend_duration_s` seconds. Returns False
    for a bad slot or clip, and while the state machine owns the slot."""
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return False
    var slots = _slots(rt)
    var s = slots[slot]
    var max_c = s.desc.clip_count if s.desc.clip_count > 0 else UInt32(1)
    var gp = _graph_at(rt, slot)
    if target_clip >= max_c or gp[].fsm_enabled != 0:
        return False
    if target_clip == s.active_clip:
        return True
    if blend_duration_s > Float32(1e-4) and s.skel.bone_count > 0:
        var speed = s.speed if s.playing != 0 else Float32(0.0)
        skin_graph_inertialize(
            s.skel, s.desc, gp[], s.active_clip, s.time_s, speed, target_clip, 0.0, speed, blend_duration_s,
            gp[].fsm.holding,
        )
    else:
        gp[].fsm.inertia.reset()
    s.active_clip = target_clip
    s.time_s = 0.0
    s.moved_s = 0.0
    gp[].fsm.holding = False
    slots[slot] = s
    return True


def skin_runtime_set_morph_weight(mut rt: SkinRuntime, slot: Int, target_idx: Int, weight: Float32):
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count) or target_idx < 0 or target_idx >= SKIN_RUNTIME_MAX_MORPHS:
        return
    var slots = _slots(rt)
    var s = slots[slot]
    s.set_morph(target_idx, weight)
    slots[slot] = s


def _start_fsm(mut rt: SkinRuntime, slot: Int):
    """Hand playback to the FSM at the clip and time on screen, when one of its states plays that clip."""
    var gp = _graph_at(rt, slot)
    if gp[].fsm_enabled != 0:
        return
    gp[].fsm_enabled = 1
    _slots(rt)[slot].moved_s = 0.0
    var s = _slots(rt)[slot]
    for i in range(gp[].fsm.state_count):
        if UInt32(gp[].fsm.states.unsafe_ptr()[unsafe_offset=i].clip_idx) == s.active_clip:
            gp[].fsm.current_state = i
            gp[].fsm.current_time_s = s.time_s
            gp[].fsm.loops = 0
            return
    gp[].fsm.inertia.reset()  # No state plays that clip: the hand-over is a cut.


def skin_runtime_enable_fsm(mut rt: SkinRuntime, slot: Int, enabled: Bool):
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return
    if enabled:
        _start_fsm(rt, slot)
        return
    var gp = _graph_at(rt, slot)
    _slots(rt)[slot].moved_s = 0.0
    gp[].fsm_enabled = 0
    gp[].fsm.inertia_pending = False


def skin_runtime_fsm_add_transition(
    mut rt: SkinRuntime,
    slot: Int,
    from_state: Int,
    to_state: Int,
    trigger_id: UInt32,
    fade_duration_s: Float32 = 0.25,
    exit_time_norm: Float32 = -1.0,
) -> Int:
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return -1
    _start_fsm(rt, slot)
    return _graph_at(rt, slot)[].fsm.add_transition(from_state, to_state, trigger_id, fade_duration_s, exit_time_norm)


def skin_runtime_fsm_trigger(mut rt: SkinRuntime, slot: Int, trigger_id: UInt32):
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return
    _start_fsm(rt, slot)
    _graph_at(rt, slot)[].fsm.trigger(trigger_id)


def skin_runtime_get_fsm_state(rt: SkinRuntime, slot: Int) -> Int:
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return -1
    return _graph_at(rt, slot)[].fsm.current_state


def skin_runtime_set_layer(
    mut rt: SkinRuntime,
    slot: Int,
    clip_idx: UInt32,
    root_bone: UInt32,
    weight: Float32,
    additive: Bool = False,
):
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return
    var gp = _graph_at(rt, slot)
    var w = min(max(weight, Float32(0.0)), Float32(1.0))
    if gp[].layer.clip_idx != clip_idx:
        gp[].layer.time_s = 0.0
        gp[].layer.moved_s = 0.0
    gp[].layer.clip_idx = clip_idx
    gp[].layer.root_bone = root_bone
    gp[].layer.weight = w
    gp[].layer.additive = UInt32(1) if additive else UInt32(0)
    gp[].layer.enabled = UInt32(1) if w > Float32(1e-4) else UInt32(0)


def skin_runtime_set_look_at_ik(
    mut rt: SkinRuntime,
    slot: Int,
    bone_idx: UInt32,
    target: Vec3f,
    weight: Float32 = 1.0,
    max_angle_rad: Float32 = 1.2,
):
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return
    var gp = _graph_at(rt, slot)
    var w = min(max(weight, Float32(0.0)), Float32(1.0))
    gp[].ik.mode = SkinIkMode.look_at if w > Float32(1e-4) else SkinIkMode.none
    gp[].ik.end_bone = bone_idx
    gp[].ik.weight = w
    gp[].ik.max_angle_rad = max(max_angle_rad, Float32(0.01))
    gp[].ik.target_x = target.x; gp[].ik.target_y = target.y; gp[].ik.target_z = target.z


def skin_runtime_set_two_bone_ik(
    mut rt: SkinRuntime,
    slot: Int,
    root_bone: UInt32,
    mid_bone: UInt32,
    end_bone: UInt32,
    target: Vec3f,
    pole: Vec3f = Vec3f(0.0, 0.0, 1.0),
    weight: Float32 = 1.0,
):
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return
    var gp = _graph_at(rt, slot)
    var w = min(max(weight, Float32(0.0)), Float32(1.0))
    gp[].ik.mode = SkinIkMode.two_bone if w > Float32(1e-4) else SkinIkMode.none
    gp[].ik.root_bone = root_bone
    gp[].ik.mid_bone = mid_bone
    gp[].ik.end_bone = end_bone
    gp[].ik.weight = w
    gp[].ik.target_x = target.x; gp[].ik.target_y = target.y; gp[].ik.target_z = target.z
    gp[].ik.pole_x = pole.x; gp[].ik.pole_y = pole.y; gp[].ik.pole_z = pole.z


def skin_runtime_clear_ik(mut rt: SkinRuntime, slot: Int):
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return
    _graph_at(rt, slot)[].ik = SkinIkConfig.empty()


def skin_runtime_get_slot(rt: SkinRuntime, slot: Int) -> SkinSlot:
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return SkinSlot.empty()
    return _slots(rt)[slot]


def _slot_owners(world: World, animator_cid: Int) -> Array[UInt64, SKIN_RUNTIME_MAX_SLOTS]:
    """The last live entity whose `SceneAnimator` names each slot, or INVALID_ENTITY."""
    var owners = Array[UInt64, SKIN_RUNTIME_MAX_SLOTS](fill=INVALID_ENTITY)
    var animator = SceneAnimator.default(0)
    ref raw = world.raw()
    for idx in range(1, min(Int(raw.next_entity_index), Int(raw.max_entities))):
        var rec = raw.entities()[unsafe_offset=idx]
        if not rec.is_alive():
            continue
        ref arch = raw.archetypes()[unsafe_offset=Int(rec.archetype_idx)]
        if (arch.comp_mask & (COMP_DISABLED | COMP_PREFAB)) != 0 or not arch.mask256().has(animator_cid):
            continue
        var eid = UInt64(idx) | (UInt64(raw.generation_of(idx)) << 32)
        if ecs_get_typed[SceneAnimator](raw, eid, animator_cid, animator) and Int(animator.skin_slot) < len(owners):
            owners[Int(animator.skin_slot)] = eid
    return owners^


def skin_runtime_owner(world: World, slot: Int) -> UInt64:
    """Entity whose `SceneAnimator` drives `slot`, or INVALID_ENTITY. `skin_runtime_sync_ecs` copies it over the slot."""
    var cid = rhi_lookup_scene_comp_ids(world).animator_cid
    return _slot_owners(world, cid)[slot] if cid >= 0 else INVALID_ENTITY


def skin_runtime_sync_ecs(mut world: World, mut rt: SkinRuntime, take_triggers: Bool = True) -> Int:
    """Copies the `SceneAnimator` of the owner of each slot into it. Returns how many slots have an owner. Without
    `take_triggers`, as in the preview of Edit, a saved `fsm_trigger` neither fires nor leaves its component."""
    if rt.block_ptr == 0 or rt.slot_count == 0:
        return 0
    var cids = rhi_lookup_scene_comp_ids(world)
    if cids.animator_cid < 0:
        return 0
    var owners = _slot_owners(world, cids.animator_cid)
    var synced = 0
    var a = SceneAnimator.default(0)
    for slot in range(Int(rt.slot_count)):
        var eid = owners[slot]
        if not ecs_get_typed[SceneAnimator](world.raw(), eid, cids.animator_cid, a):
            continue

        skin_runtime_set_playback(rt, slot, a.speed, a.playing != 0)
        if (a.flags & ANIM_COMP_FLAG_FSM) != 0:
            skin_runtime_enable_fsm(rt, slot, True)
            if take_triggers and a.fsm_trigger != ANIM_COMP_TRIGGER_NONE:
                skin_runtime_fsm_trigger(rt, slot, a.fsm_trigger)
                var trigger_addr = ecs_get_planar_leaf_ptr(world.raw(), eid, cids.animator_cid, 5)
                Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(trigger_addr))[] = ANIM_COMP_TRIGGER_NONE
        else:
            skin_runtime_enable_fsm(rt, slot, False)
            _ = skin_runtime_crossfade_clip(rt, slot, a.clip_index, a.blend_duration)

        var additive = (a.flags & ANIM_COMP_FLAG_LAYER_ADDITIVE) != 0
        skin_runtime_set_layer(rt, slot, a.layer_clip, a.layer_root_bone, a.layer_weight, additive)
        var target = Vec3f(a.ik_target_x, a.ik_target_y, a.ik_target_z)
        match SkinIkMode.from_u32(a.ik_mode) if a.ik_weight > Float32(1e-4) else SkinIkMode.none:
            case SkinIkMode.none: skin_runtime_clear_ik(rt, slot)
            case SkinIkMode.look_at: skin_runtime_set_look_at_ik(rt, slot, a.ik_bone, target, a.ik_weight)
            case SkinIkMode.two_bone:
                skin_runtime_set_two_bone_ik(
                    rt, slot, SKIN_BONE_AUTO, SKIN_BONE_AUTO, a.ik_bone, target, weight=a.ik_weight
                )
        synced += 1
    return synced


def skin_runtime_advance(mut rt: SkinRuntime, slot: Int, dt: Float32):
    """Moves the clocks of a playing slot by `dt` and uploads nothing."""
    var slots = _slots(rt)
    var s = slots[slot]
    var gp = _graph_at(rt, slot)
    s.moved_s = 0.0; s.tick_s = 0.0; gp[].layer.moved_s = 0.0
    if s.valid == 0 or s.playing == 0 or s.skel.bone_count == 0:
        slots[slot] = s
        return
    s.tick_s = dt
    var fsm_on = gp[].fsm_enabled != 0 and gp[].fsm.state_count > 0
    if fsm_on:
        skin_graph_measure_pending(s.skel, s.desc, gp[], s.speed)
    var state = gp[].fsm.current_state; var speed = s.speed
    var start = gp[].fsm.current_time_s if fsm_on else s.time_s
    skin_graph_step(gp[], s.desc, dt, s.speed)
    if fsm_on:
        skin_graph_measure_pending(s.skel, s.desc, gp[], s.speed)
        var st = gp[].fsm.states.unsafe_ptr()[unsafe_offset=gp[].fsm.current_state]
        s.active_clip = UInt32(max(Int(st.clip_idx), 0))
        s.time_s = gp[].fsm.current_time_s
        speed *= st.speed
    else:
        var cur_c = skin_get_clip_desc(s.desc, s.active_clip)
        gp[].fsm.track_hold(s.time_s, s.speed, cur_c.duration, cur_c.looping != 0, dt)
        s.time_s = skin_advance_clip_time(s.time_s, dt, s.speed, cur_c)
        gp[].fsm.inertia.advance(dt)
    if not fsm_on or gp[].fsm.current_state == state:
        s.moved_s = dt * speed if skin_get_clip_desc(s.desc, s.active_clip).looping != 0 else s.time_s - start
    s.pose_dirty = 1
    slots[slot] = s


def skin_runtime_show(mut rt: SkinRuntime, frame: FrameState, alpha: Float32 = 1.0) -> Int:
    """Uploads the palettes at `alpha` of the last tick and the morph weights, if they changed since the last call.
    Returns how many slots did. A slot stays marked until its palette is that of the end of the tick."""
    var host = _render_table(frame)
    if rt.attached == 0 or rt.block_ptr == 0 or not host:
        return 0
    var tbl = host.value()
    var animated = 0
    var pose = PoseBuffer(0)
    var slots = _slots(rt)
    var morph_buf = _block_span[Float32](rt, _OFF_MORPH, SKIN_RUNTIME_MAX_MORPHS)

    for i in range(Int(rt.slot_count)):
        var s = slots[i]
        if s.valid == 0:
            continue
        var updated = False
        if s.morph_dirty != 0 and s.desc.morph_target_count > 0:
            var mc = min(Int(s.desc.morph_target_count), SKIN_RUNTIME_MAX_MORPHS)
            for t in range(mc):
                morph_buf[t] = s.get_morph(t)
            _ = tbl.skin_set_morph_weights(tbl.ctx, UInt32(i), morph_buf.as_imm().unsafe_ptr().unsafe_origin_cast[ImmAnyOrigin](), UInt32(mc))
            s.morph_dirty = 0
            updated = True
        var moved = s.pose_dirty != 0
        if alpha >= 1.0: s.pose_dirty = 0
        slots[i] = s
        if moved and skin_runtime_sample_pose(rt, i, pose, alpha) and skin_runtime_submit_pose(rt, frame, i, pose):
            updated = True
        if updated:
            animated += 1
    return animated


def skin_runtime_tick(mut rt: SkinRuntime, frame: FrameState, dt: Float32) -> Int:
    """Moves the clocks of every slot by `dt` and shows them, as the preview of Edit does."""
    for slot in range(Int(rt.slot_count)):
        skin_runtime_advance(rt, slot, dt)
    return skin_runtime_show(rt, frame)


def skin_runtime_rewind(mut rt: SkinRuntime):
    """Puts the clocks, layers and state machine of every slot as after loading. Morph weights stay: no component has them."""
    for i in range(Int(rt.slot_count)):
        var slots = _slots(rt)
        var s = slots[i]
        s.time_s = 0.0; s.speed = 1.0; s.playing = 1; s.active_clip = 0; s.pose_dirty = 1; s.moved_s = 0.0
        slots[i] = s
        _graph_at(rt, i)[] = SkinGraphSlot.empty()
        skin_graph_init_default_fsm(_graph_at(rt, i)[], s.desc.clip_count)


def skin_runtime_state(rt: SkinRuntime, slot: Int) -> Array[Float32, 14]:
    """What decides the next poses of a slot, for the hash of a game."""
    var s = _slots(rt)[slot]
    var gp = _graph_at(rt, slot)
    ref fsm = gp[].fsm
    return [
        Float32(s.active_clip), s.time_s, s.speed, Float32(s.playing), Float32(fsm.current_state), fsm.current_time_s,
        Float32(fsm.loops), Float32(Int(fsm.holding)), fsm.blend_elapsed_s, fsm.blend_duration_s, fsm.inertia.elapsed_s,
        fsm.inertia.duration_s, gp[].layer.time_s, gp[].layer.weight,
    ]


def skin_runtime_release(mut rt: SkinRuntime, frame: FrameState, free_fn: FreePagesFn):
    """Hands every core-driven slot back to the PAL clip and frees all runtime memory."""
    var host = _render_table(frame)
    if rt.block_ptr != 0 and host and rt.attached != 0:
        var tbl = host.value()
        if tbl.skin_generation == rt.generation:
            var slots = _slots(rt)
            for i in range(Int(rt.slot_count)):
                if slots[i].driven != 0:
                    _ = tbl.skin_set_palette(tbl.ctx, UInt32(i), None, 0)
    _free_slots(rt, free_fn)
    if rt.block_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(rt.block_ptr)), rt.block_bytes)
    rt = SkinRuntime.empty()


def verify_skin_runtime_layouts():
    verify_skin_graph_layouts()
    comptime assert size_of[SkinRuntime]() == 64
