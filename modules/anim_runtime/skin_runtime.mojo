"""Core-side skeletal & morph-target animation runtime over `MalphasHostRenderTable`.

Supports multi-clip playback with inertialized transitions, per-slot `AnimStateMachine`,
partial-body `BoneMask` / additive layers, analytic Two-Bone & LookAt IK, ECS `SceneAnimator`
synchronization, live pose overrides (`skin_runtime_sample_pose` / `skin_runtime_submit_pose`),
and up to 8 GPU morph targets per slot.
"""
from std.memory import OpaquePointer

from std.sys import size_of
from abi.host import AllocPagesFn, AnimClipDesc, FreePagesFn, FrameState, HostIoTable, HostRenderTable, SkinDesc
from ecs.slab import COMP_DISABLED, COMP_PREFAB
from ecs.archetype import INVALID_ENTITY
from ecs.planar_typed import ecs_get_typed
from ecs.world import EcsWorld, ecs_get_planar_leaf_ptr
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
    SKIN_IK_LOOK_AT,
    SKIN_IK_NONE,
    SKIN_IK_TWO_BONE,
    SkinChannel,
    SkinGraphSlot,
    SkinIkConfig,
    SkinLayerConfig,
    skin_advance_clip_time,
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
            0, 0,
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
def _slots(rt: SkinRuntime) -> Pointer[SkinSlot, MutUntrackedOrigin]:
    return Pointer[SkinSlot, MutUntrackedOrigin](unsafe_from_address=Int(rt.block_ptr))


@always_inline
def _graph_at(rt: SkinRuntime, slot: Int) -> Pointer[SkinGraphSlot, MutUntrackedOrigin]:
    return Pointer[SkinGraphSlot, MutUntrackedOrigin](
        unsafe_from_address=Int(rt.block_ptr) + _OFF_GRAPH + slot * size_of[SkinGraphSlot]()
    )


@always_inline
def _f32(addr: UInt64) -> Pointer[Float32, ImmAnyOrigin]:
    return Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(addr))


def _render_table_addr(frame: FrameState) -> UInt64:
    if frame.io_table_ptr == 0:
        return 0
    return Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[].render_table_ptr


@always_inline
def _mat_from_rows(m: Pointer[Float32, ImmAnyOrigin], base: Int) -> Mat3x4:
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
    var parents = Pointer[Int32, ImmAnyOrigin](unsafe_from_address=Int(d.parents_ptr))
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
        0, 0,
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
    var tbl_addr = _render_table_addr(frame)
    if tbl_addr == 0:
        if rt.attached != 0:
            _free_slots(rt, free_fn)
            rt.attached = 0
        return 0
    var tbl = Pointer[HostRenderTable, ImmAnyOrigin](unsafe_from_address=Int(tbl_addr))[]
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
            _graph_at(rt, i)[] = SkinGraphSlot.empty()

    _free_slots(rt, free_fn)
    var n = min(Int(tbl.skin_slot_count(tbl.ctx)), SKIN_RUNTIME_MAX_SLOTS)
    var desc_addr = rt.block_ptr + UInt64(_OFF_DESC)
    var slots = _slots(rt)
    for i in range(n):
        if tbl.skin_describe(tbl.ctx, UInt32(i), OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(desc_addr))) != 0:
            continue
        var d = Pointer[SkinDesc, ImmAnyOrigin](unsafe_from_address=Int(desc_addr))[]
        var slot = SkinSlot.empty()
        _ = _build_slot(alloc_fn, d, slot)
        slots[unsafe_offset=i] = slot
        skin_graph_init_default_fsm(_graph_at(rt, i)[], d.clip_count)
    rt.slot_count = UInt32(n)
    rt.generation = tbl.skin_generation
    rt.attached = 1
    return n


def skin_runtime_sample_pose(rt: SkinRuntime, slot: Int, mut pose: PoseBuffer) -> Bool:
    """Samples active clip/FSM plus its transition offset, applies BoneMask/additive layer & IK into `pose`."""
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return False
    var s = _slots(rt)[unsafe_offset=slot]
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
    skin_sample_clip_pose(s.skel, skin_get_clip_desc(s.desc, clip), time_s, pose)
    gp[].fsm.inertia.apply(pose)

    skin_graph_apply_post_base(s.skel, s.desc, gp[], pose)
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
    var tbl = Pointer[HostRenderTable, ImmAnyOrigin](unsafe_from_address=Int(tbl_addr))[]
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


def skin_runtime_crossfade_clip(
    mut rt: SkinRuntime, slot: Int, target_clip: UInt32, blend_duration_s: Float32 = 0.25
) -> Bool:
    """Switches `slot` to `target_clip`, decaying the pose offset over `blend_duration_s` seconds. Returns False
    for a bad slot or clip, and while the state machine owns the slot."""
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count):
        return False
    var slots = _slots(rt)
    var s = slots[unsafe_offset=slot]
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
    gp[].fsm.holding = False
    slots[unsafe_offset=slot] = s
    return True


def skin_runtime_set_morph_weight(mut rt: SkinRuntime, slot: Int, target_idx: Int, weight: Float32):
    if rt.block_ptr == 0 or slot < 0 or slot >= Int(rt.slot_count) or target_idx < 0 or target_idx >= SKIN_RUNTIME_MAX_MORPHS:
        return
    var slots = _slots(rt)
    var s = slots[unsafe_offset=slot]
    s.set_morph(target_idx, weight)
    slots[unsafe_offset=slot] = s


def _start_fsm(mut rt: SkinRuntime, slot: Int):
    """Hand playback to the FSM at the clip and time on screen, when one of its states plays that clip."""
    var gp = _graph_at(rt, slot)
    if gp[].fsm_enabled != 0:
        return
    gp[].fsm_enabled = 1
    var s = _slots(rt)[unsafe_offset=slot]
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
    gp[].ik.mode = SKIN_IK_LOOK_AT if w > Float32(1e-4) else SKIN_IK_NONE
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
    gp[].ik.mode = SKIN_IK_TWO_BONE if w > Float32(1e-4) else SKIN_IK_NONE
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
    return _slots(rt)[unsafe_offset=slot]


def skin_runtime_owner(world: EcsWorld, slot: Int) -> UInt64:
    """Entity whose `SceneAnimator` drives `slot`, or INVALID_ENTITY. `skin_runtime_sync_ecs` copies it over the slot."""
    var owner = INVALID_ENTITY
    var cid = rhi_lookup_scene_comp_ids(world).animator_cid
    if cid < 0:
        return owner
    var animator = SceneAnimator.default(0)
    for idx in range(1, min(Int(world.next_entity_index), Int(world.max_entities))):
        var rec = world.entities()[unsafe_offset=idx]
        if not rec.is_alive():
            continue
        if (world.archetypes()[unsafe_offset=Int(rec.archetype_idx)].comp_mask & (COMP_DISABLED | COMP_PREFAB)) != 0:
            continue
        var eid = UInt64(idx) | (UInt64(world.generation_of(idx)) << 32)
        if ecs_get_typed[SceneAnimator](world, eid, cid, animator) and Int(animator.skin_slot) == slot:
            owner = eid
    return owner


def skin_runtime_sync_ecs(mut world: EcsWorld, mut rt: SkinRuntime) -> Int:
    """Syncs every alive ECS entity carrying `SceneAnimator` into its `SkinRuntime` slot."""
    if rt.block_ptr == 0 or rt.slot_count == 0:
        return 0
    var cids = rhi_lookup_scene_comp_ids(world)
    if cids.animator_cid < 0:
        return 0
    var synced = 0
    var ents = world.entities()
    var archs = world.archetypes()
    var lim = min(Int(world.next_entity_index), Int(world.max_entities))
    for idx in range(1, lim):
        var rec = ents[unsafe_offset=idx]
        if not rec.is_alive():
            continue
        var arch = archs[unsafe_offset=Int(rec.archetype_idx)]
        if (arch.comp_mask & (COMP_DISABLED | COMP_PREFAB)) != 0 or not arch.mask256().has(cids.animator_cid):
            continue
        var eid = UInt64(idx) | (UInt64(world.generation_of(idx)) << 32)
        var p0 = ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 0)
        if p0 == 0:
            continue
        var slot = Int(Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(p0))[])
        if slot < 0 or slot >= Int(rt.slot_count):
            continue
        var clip_idx = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 1)))[]
        var spd = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 2)))[]
        var bdur = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 3)))[]
        var play = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 4)))[]
        var p_trig = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 5)))
        var l_clip = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 6)))[]
        var l_root = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 7)))[]
        var l_w = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 8)))[]
        var ik_m = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 9)))[]
        var ik_b = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 10)))[]
        var ik_w = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 11)))[]
        var tx = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 12)))[]
        var ty = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 13)))[]
        var tz = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 14)))[]
        var flg = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(ecs_get_planar_leaf_ptr(world, eid, cids.animator_cid, 15)))[]

        skin_runtime_set_playback(rt, slot, spd, play != 0)
        if (flg & ANIM_COMP_FLAG_FSM) != 0:
            skin_runtime_enable_fsm(rt, slot, True)
            if p_trig[] != ANIM_COMP_TRIGGER_NONE:
                skin_runtime_fsm_trigger(rt, slot, p_trig[])
                p_trig[] = ANIM_COMP_TRIGGER_NONE
        else:
            skin_runtime_enable_fsm(rt, slot, False)
            _ = skin_runtime_crossfade_clip(rt, slot, clip_idx, bdur)

        skin_runtime_set_layer(rt, slot, l_clip, l_root, l_w, (flg & ANIM_COMP_FLAG_LAYER_ADDITIVE) != 0)
        if ik_m == SKIN_IK_LOOK_AT and ik_w > Float32(1e-4):
            skin_runtime_set_look_at_ik(rt, slot, ik_b, Vec3f(tx, ty, tz), ik_w)
        elif ik_m == SKIN_IK_TWO_BONE and ik_w > Float32(1e-4):
            skin_runtime_set_two_bone_ik(rt, slot, SKIN_BONE_AUTO, SKIN_BONE_AUTO, ik_b, Vec3f(tx, ty, tz), Vec3f(0.0, 0.0, 1.0), ik_w)
        else:
            skin_runtime_clear_ik(rt, slot)
        synced += 1
    return synced


def skin_runtime_tick(mut rt: SkinRuntime, frame: FrameState, dt: Float32) -> Int:
    """Advances playing slots, steps FSM/layers, applies IK, uploads palettes & dirty morphs."""
    var tbl_addr = _render_table_addr(frame)
    if rt.attached == 0 or rt.block_ptr == 0 or tbl_addr == 0:
        return 0
    var tbl = Pointer[HostRenderTable, ImmAnyOrigin](unsafe_from_address=Int(tbl_addr))[]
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
            var gp = _graph_at(rt, i)
            var fsm_on = gp[].fsm_enabled != 0 and gp[].fsm.state_count > 0
            if fsm_on:
                skin_graph_measure_pending(s.skel, s.desc, gp[], s.speed)
            skin_graph_step(gp[], s.desc, dt, s.speed)
            if fsm_on:
                skin_graph_measure_pending(s.skel, s.desc, gp[], s.speed)
                var st = gp[].fsm.states.unsafe_ptr()[unsafe_offset=gp[].fsm.current_state]
                s.active_clip = UInt32(max(Int(st.clip_idx), 0))
                s.time_s = gp[].fsm.current_time_s
            else:
                var cur_c = skin_get_clip_desc(s.desc, s.active_clip)
                gp[].fsm.track_hold(s.time_s, s.speed, cur_c.duration, cur_c.looping != 0, dt)
                s.time_s = skin_advance_clip_time(s.time_s, dt, s.speed, cur_c)
                gp[].fsm.inertia.advance(dt)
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
        var tbl = Pointer[HostRenderTable, ImmAnyOrigin](unsafe_from_address=Int(tbl_addr))[]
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
    verify_skin_graph_layouts()
    comptime assert size_of[SkinRuntime]() == 64
