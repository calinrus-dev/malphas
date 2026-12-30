"""Core-side skeletal & morph-target animation runtime over `MalphasHostRenderTable`.

A pose has the index of the PAL: below `SKIN_RUNTIME_MAX_SLOTS` it is that of a slot, and from there on that of an instance, which
shows the mesh of a slot for one more entity. The functions that take a `slot` take any pose.

Supports multi-clip playback with inertialized transitions, an `AnimBlend` space in place of a clip, per-slot `AnimStateMachine`,
partial-body `BoneMask` / additive layers, analytic Two-Bone & LookAt IK, ECS `SceneAnimator`
synchronization, live pose overrides (`skin_runtime_sample_pose` / `skin_runtime_submit_pose`),
and up to 8 GPU morph targets per slot.
"""
from std.memory import OpaquePointer

from std.sys import size_of
from abi.host import AllocPagesFn, AnimClipDesc, FreePagesFn, FrameState, HostIoTable, HostRenderTable, SkinDesc
from ecs import Entity, World
from ecs.slab import COL_PACKED_META, COMP_DISABLED, COMP_PREFAB, COMP_RENDER, slab_col_u32, unpack_mesh_asset_id
from ecs.archetype import DEFAULT_MAX_ENTITIES, INVALID_ENTITY, entity_index, make_entity_id
from ecs.planar_typed import ecs_get_typed
from ecs.world import ecs_get_planar_leaf_ptr
from ecs.world_core import ecs_is_alive
from math import Mat3x4, TileF32, Vec3f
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
from scene.scene_animation import AnimBlend, MorphWeights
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
    skin_graph_rate,
    skin_graph_sample_base,
    skin_graph_set_blend,
    skin_graph_step,
    verify_skin_graph_layouts,
)

comptime SKIN_RUNTIME_MAX_SLOTS: Int = 16
comptime SKIN_RUNTIME_MAX_INSTANCES: Int = 64
comptime SKIN_RUNTIME_POSES: Int = SKIN_RUNTIME_MAX_SLOTS + SKIN_RUNTIME_MAX_INSTANCES
comptime SKIN_NO_SLOT: UInt32 = 0xFFFFFFFF
comptime SKIN_RUNTIME_MAX_MORPHS: Int = 8


@fieldwise_init
struct SkinSlot(TrivialRegisterPassable):
    """Runtime state of a pose (playing clip + morph target weights)."""
    var skel: SkeletonAsset  # An instance shares that of its slot, which frees it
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
    var morph: TileF32
    var morph_held: Bool  # The owner has `MorphWeights`. Without them the pack decides
    var owner: UInt64  # The entity with this pose. An instance without one is free
    var slot: UInt32  # Whose mesh it poses
    var shown_slot: UInt32  # What the PAL has in this row, or SKIN_NO_SLOT. It outlives the owner

    @staticmethod
    def empty() -> Self:
        return Self(
            SkeletonAsset.empty(), SkinDesc.zero(),
            0.0, 1.0, 1, 0, 0,
            0, 0, 0, 0.0, 0.0,
            TileF32(0.0), False, INVALID_ENTITY, SKIN_NO_SLOT, SKIN_NO_SLOT,
        )


@fieldwise_init
struct SkinRuntime(TrivialRegisterPassable):
    """64-byte handle; slots, animation graphs, and palette scratch live in one host page block."""
    var block_ptr: UInt64
    var block_bytes: UInt64
    var generation: UInt64
    var slot_count: UInt32
    var attached: UInt32
    var render_table_ptr: UInt64  # Of the last sync
    var first_mesh: UInt32  # Mesh of instance 0
    var resend: UInt32  # The PAL has not seen the list of instances
    var pad2: UInt64
    var pad3: UInt64

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 0, 0)


comptime _SLOTS_BYTES: Int = ((SKIN_RUNTIME_POSES * size_of[SkinSlot]()) + 63) & ~63
comptime _MATS_BYTES: Int = MAX_ANIM_BONES * 48
comptime _OFF_MODEL: Int = _SLOTS_BYTES
comptime _OFF_SKIN: Int = _OFF_MODEL + _MATS_BYTES
comptime _OFF_ROWS: Int = _OFF_SKIN + _MATS_BYTES
comptime _OFF_DESC: Int = _OFF_ROWS + _MATS_BYTES
comptime _OFF_MORPH: Int = _OFF_DESC + 128
comptime _OFF_GRAPH: Int = ((_OFF_MORPH + 64) + 63) & ~63
comptime _GRAPH_BYTES: Int = ((SKIN_RUNTIME_POSES * size_of[SkinGraphSlot]()) + 63) & ~63
comptime _BLOCK_BYTES: Int = ((_OFF_GRAPH + _GRAPH_BYTES) + 4095) & ~4095


@always_inline
def _block_span[T: AnyType, o: Origin](ref [o] rt: SkinRuntime, off: Int, count: Int) -> Span[T, o]:
    """`count` values at one of the `_OFF_*` offsets of an allocated block."""
    return Span(unsafe_ptr=Pointer[T, o](unsafe_from_address=Int(rt.block_ptr) + off), length=count)


@always_inline
def _slots(ref rt: SkinRuntime) -> Span[SkinSlot, origin_of(rt)]:
    return _block_span[SkinSlot](rt, 0, SKIN_RUNTIME_POSES)


@always_inline
def _graph_at(ref rt: SkinRuntime, slot: Int) -> Pointer[SkinGraphSlot, origin_of(rt)]:
    return Pointer(to=_block_span[SkinGraphSlot](rt, _OFF_GRAPH, SKIN_RUNTIME_POSES)[slot])


def _has_pose(rt: SkinRuntime, pose: Int) -> Bool:
    if rt.block_ptr == 0 or pose < 0 or pose >= SKIN_RUNTIME_POSES:
        return False
    return pose < Int(rt.slot_count) if pose < SKIN_RUNTIME_MAX_SLOTS else _slots(rt)[pose].owner != INVALID_ENTITY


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
    for i in range(SKIN_RUNTIME_POSES):
        var s = slots[i]
        if i < SKIN_RUNTIME_MAX_SLOTS and s.skel.base_ptr != 0:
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
        TileF32(0.0), False, INVALID_ENTITY, SKIN_NO_SLOT, SKIN_NO_SLOT,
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
    rt.render_table_ptr = frame.io_table().value().render_table_ptr
    if rt.attached != 0 and tbl.skin_generation == rt.generation:
        return Int(rt.slot_count)

    if rt.block_ptr == 0:
        var mem = alloc_fn(UInt64(_BLOCK_BYTES), 64)
        if not mem:
            return 0
        rt.block_ptr = UInt64(Int(mem.value()))
        rt.block_bytes = UInt64(_BLOCK_BYTES)
        var slots0 = _slots(rt)
        for i in range(SKIN_RUNTIME_POSES):
            slots0[i] = SkinSlot.empty()
            _graph_at(rt, i)[] = SkinGraphSlot.empty()

    _free_slots(rt, free_fn)
    var n = 0
    var desc = _block_span[SkinDesc](rt, _OFF_DESC, 1).unsafe_ptr()
    var slots = _slots(rt)
    for i in range(SKIN_RUNTIME_MAX_SLOTS):
        if tbl.skin_describe(tbl.ctx, UInt32(i), OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(desc))) != 0:
            break
        n += 1
        var d = desc[]
        var slot = SkinSlot.empty()
        _ = _build_slot(alloc_fn, d, slot)
        slot.slot = UInt32(i); slot.shown_slot = UInt32(i)
        slots[i] = slot
        skin_graph_init_default_fsm(_graph_at(rt, i)[], d.clip_count)
    rt.slot_count = UInt32(n)
    rt.generation = tbl.skin_generation
    rt.attached = 1
    return n


def skin_runtime_sample_pose(rt: SkinRuntime, slot: Int, mut pose: PoseBuffer, alpha: Float32 = 1.0) -> Bool:
    """Samples active clip/FSM plus its transition offset, applies BoneMask/additive layer & IK into `pose`.

    Below 1, `alpha` puts each clock that far into what the last tick added to it."""
    if not _has_pose(rt, slot):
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
    skin_graph_sample_base(s.skel, s.desc, gp[], clip, skin_clock_before(time_s, s.moved_s * lag, desc), pose, alpha)
    # An offset that began inside the tick is younger than the tick.
    gp[].fsm.inertia.apply(pose, min(s.tick_s, gp[].fsm.inertia.elapsed_s) * lag)

    skin_graph_apply_post_base(s.skel, s.desc, gp[], pose, alpha)
    return True


def skin_runtime_submit_pose(mut rt: SkinRuntime, frame: FrameState, slot: Int, pose: PoseBuffer) -> Bool:
    """Evaluates FK + inverse bind for `pose` and uploads the palette; the slot becomes core-driven."""
    var host = _render_table(frame)
    if not host or not _has_pose(rt, slot):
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
    if not _has_pose(rt, slot):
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
    if not _has_pose(rt, slot):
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
    if not _has_pose(rt, slot):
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
    if not _has_pose(rt, slot):
        return -1
    _start_fsm(rt, slot)
    return _graph_at(rt, slot)[].fsm.add_transition(from_state, to_state, trigger_id, fade_duration_s, exit_time_norm)


def skin_runtime_fsm_trigger(mut rt: SkinRuntime, slot: Int, trigger_id: UInt32):
    if not _has_pose(rt, slot):
        return
    _start_fsm(rt, slot)
    _graph_at(rt, slot)[].fsm.trigger(trigger_id)


def skin_runtime_get_fsm_state(rt: SkinRuntime, slot: Int) -> Int:
    if not _has_pose(rt, slot):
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
    if not _has_pose(rt, slot):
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
    if not _has_pose(rt, slot):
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
    if not _has_pose(rt, slot):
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
    if not _has_pose(rt, slot):
        return
    _graph_at(rt, slot)[].ik = SkinIkConfig.empty()


def skin_runtime_get_slot(rt: SkinRuntime, slot: Int) -> SkinSlot:
    if not _has_pose(rt, slot):
        return SkinSlot.empty()
    return _slots(rt)[slot]


def _named_slot(world: World, animator_cid: Int, eid: UInt64) -> UInt32:
    """The slot that the `SceneAnimator` of a live, enabled entity names, or SKIN_NO_SLOT."""
    ref raw = world.raw()
    if not ecs_is_alive(raw, eid):
        return SKIN_NO_SLOT
    ref arch = raw.archetypes()[unsafe_offset=Int(raw.entities()[unsafe_offset=Int(entity_index(eid))].archetype_idx)]
    if (arch.comp_mask & (COMP_DISABLED | COMP_PREFAB)) != 0 or not arch.mask256().has(animator_cid):
        return SKIN_NO_SLOT
    var animator = SceneAnimator.default(0)
    return animator.skin_slot if ecs_get_typed[SceneAnimator](raw, eid, animator_cid, animator) else SKIN_NO_SLOT


def _draws_slot(world: World, rt: SkinRuntime, eid: UInt64, slot: UInt32) -> Bool:
    """Whether a live entity is drawn with the mesh of `slot`."""
    ref raw = world.raw()
    var rec = raw.entities()[unsafe_offset=Int(entity_index(eid))]
    if (raw.archetypes()[unsafe_offset=Int(rec.archetype_idx)].comp_mask & COMP_RENDER) == 0:
        return False
    var meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]
    return unpack_mesh_asset_id(meta) == _slots(rt)[Int(slot)].desc.mesh_index


def _keeps_pose(world: World, rt: SkinRuntime, animator_cid: Int, pose: Int) -> Bool:
    var s = _slots(rt)[pose]
    return s.owner != INVALID_ENTITY and _named_slot(world, animator_cid, s.owner) == s.slot and (
        pose < SKIN_RUNTIME_MAX_SLOTS or _draws_slot(world, rt, s.owner, s.slot)
    )


def _heir(world: World, rt: SkinRuntime, animator_cid: Int, slot: Int) -> Int:
    """The instance of `slot` whose owner has the highest index, or -1."""
    var best = -1
    var slots = _slots(rt)
    for pose in range(SKIN_RUNTIME_MAX_SLOTS, SKIN_RUNTIME_POSES):
        if slots[pose].slot != UInt32(slot) or not _keeps_pose(world, rt, animator_cid, pose):
            continue
        if best < 0 or entity_index(slots[pose].owner) > entity_index(slots[best].owner):
            best = pose
    return best


def _inherit(mut rt: SkinRuntime, slot: Int, heir: Int):
    """Moves an instance to its slot. The morph fields stay, as they tell what the PAL has there."""
    var slots = _slots(rt)
    var old = slots[slot]
    var s = slots[heir]
    s.shown_slot = old.shown_slot; s.driven = old.driven; s.pose_dirty = 1
    s.morph = old.morph; s.morph_held = old.morph_held; s.morph_dirty = old.morph_dirty
    slots[slot] = s
    slots[heir].owner = INVALID_ENTITY
    _graph_at(rt, slot)[] = _graph_at(rt, heir)[].copy()


def _reset_pose(mut rt: SkinRuntime, pose: Int):
    """Puts the clocks, the layer and the state machine as after loading."""
    ref s = _slots(rt)[pose]
    s.time_s = 0.0; s.speed = 1.0; s.playing = 1; s.active_clip = 0; s.pose_dirty = 1; s.moved_s = 0.0
    _graph_at(rt, pose)[] = SkinGraphSlot.empty()
    skin_graph_init_default_fsm(_graph_at(rt, pose)[], s.desc.clip_count)


def _take_instance(mut rt: SkinRuntime, slot: UInt32, eid: UInt64):
    """Gives `eid` a free instance of `slot`, if any is left. One that the PAL still has needs no call."""
    var slots = _slots(rt)
    var pose = -1
    for i in range(SKIN_RUNTIME_MAX_SLOTS, SKIN_RUNTIME_POSES):
        if slots[i].owner != INVALID_ENTITY:
            continue
        if slots[i].slot == slot and slots[i].shown_slot == slot:
            pose = i
            break
        if pose < 0:
            pose = i
    if pose < 0:
        return
    if slots[pose].slot != slot or slots[pose].shown_slot != slot:
        slots[pose] = slots[Int(slot)]
        slots[pose].shown_slot = SKIN_NO_SLOT
        rt.resend = 1
    slots[pose].owner = eid
    _reset_pose(rt, pose)


def _assign_poses(world: World, mut rt: SkinRuntime, animator_cid: Int):
    """Each entity keeps its pose while it names the slot. A free slot goes to its heir, or else to the entity with the highest
    index. The others get instances in that order, and those without one show the pose of the slot. A pose starts anew when its
    entity leaves it and when another one takes it, so that nothing of the last owner stays in an empty slot."""
    var slots = _slots(rt)
    var posed = Array[UInt64, DEFAULT_MAX_ENTITIES // 64](fill=0)
    for pose in range(SKIN_RUNTIME_POSES):
        if slots[pose].owner != INVALID_ENTITY and not _keeps_pose(world, rt, animator_cid, pose):
            slots[pose].owner = INVALID_ENTITY
            _reset_pose(rt, pose)
        var idx = Int(entity_index(slots[pose].owner))
        posed[idx >> 6] |= UInt64(1) << UInt64(idx & 63)
    for slot in range(Int(rt.slot_count)):
        var heir = _heir(world, rt, animator_cid, slot) if slots[slot].owner == INVALID_ENTITY else -1
        if heir >= 0:
            _inherit(rt, slot, heir)
    ref raw = world.raw()
    for idx in reversed(range(1, min(Int(raw.next_entity_index), Int(raw.max_entities)))):
        if (posed[idx >> 6] >> UInt64(idx & 63)) & 1 != 0:
            continue
        var eid = make_entity_id(UInt32(idx), raw.generation_of(idx))
        var slot = _named_slot(world, animator_cid, eid)
        if slot >= rt.slot_count:
            continue
        if slots[Int(slot)].owner == INVALID_ENTITY:
            slots[Int(slot)].owner = eid
            _reset_pose(rt, Int(slot))
        elif _draws_slot(world, rt, eid, slot):
            _take_instance(rt, slot, eid)


def _send_instances(mut rt: SkinRuntime):
    if rt.resend == 0:
        return
    rt.resend = 0  # A refused list waits for the next new instance.
    var slots = _slots(rt)
    var list = _block_span[UInt32](rt, _OFF_ROWS, SKIN_RUNTIME_MAX_INSTANCES + 1)
    for i in range(SKIN_RUNTIME_MAX_INSTANCES):
        ref s = slots[SKIN_RUNTIME_MAX_SLOTS + i]
        list[i] = s.slot if s.owner != INVALID_ENTITY else SKIN_NO_SLOT
    if _set_instances(rt, HostRenderTable.at(rt.render_table_ptr).value(), SKIN_RUNTIME_MAX_INSTANCES) != 0:
        return
    rt.first_mesh = list[SKIN_RUNTIME_MAX_INSTANCES]
    for i in range(SKIN_RUNTIME_MAX_INSTANCES):
        ref s = slots[SKIN_RUNTIME_MAX_SLOTS + i]
        # The PAL gave a new row the weights that its slot has now, which can be later than those of the copy.
        if s.shown_slot != list[i] and list[i] != SKIN_NO_SLOT and (s.morph_held or slots[Int(list[i])].morph_held):
            s.morph_dirty = 1
        s.shown_slot = list[i]


def _set_instances(mut rt: SkinRuntime, tbl: HostRenderTable, count: Int) -> Int32:
    """Sends the first `count` slots of the list at `_OFF_ROWS`. The mesh of entry 0 comes back behind the longest list."""
    var list = _block_span[UInt32](rt, _OFF_ROWS, SKIN_RUNTIME_MAX_INSTANCES + 1)
    return tbl.skin_set_instances(
        tbl.ctx, list.as_imm().unsafe_ptr().unsafe_origin_cast[ImmAnyOrigin](), UInt32(count),
        list.unsafe_ptr().unsafe_offset(SKIN_RUNTIME_MAX_INSTANCES).unsafe_origin_cast[MutUntrackedOrigin](),
    )


def skin_runtime_posed(rt: SkinRuntime) -> Array[UInt64, SKIN_RUNTIME_MAX_INSTANCES]:
    """The entity that each instance shows, as mesh `first_mesh` + i, or INVALID_ENTITY."""
    var posed = Array[UInt64, SKIN_RUNTIME_MAX_INSTANCES](fill=INVALID_ENTITY)
    for i in range(SKIN_RUNTIME_MAX_INSTANCES if rt.block_ptr != 0 else 0):
        var s = _slots(rt)[SKIN_RUNTIME_MAX_SLOTS + i]
        if s.shown_slot == s.slot: posed[i] = s.owner
    return posed^


def skin_runtime_owner(world: World, rt: SkinRuntime, slot: Int) -> UInt64:
    """The entity that drives `slot`, or the one that the next `skin_runtime_sync_ecs` gives it, or INVALID_ENTITY."""
    var cid = rhi_lookup_scene_comp_ids(world).animator_cid
    if cid < 0:
        return INVALID_ENTITY
    if rt.block_ptr != 0:
        var pose = slot if _keeps_pose(world, rt, cid, slot) else _heir(world, rt, cid, slot)
        if pose >= 0:
            return _slots(rt)[pose].owner
    ref raw = world.raw()
    for idx in reversed(range(1, min(Int(raw.next_entity_index), Int(raw.max_entities)))):
        var eid = make_entity_id(UInt32(idx), raw.generation_of(idx))
        if _named_slot(world, cid, eid) == UInt32(slot):
            return eid
    return INVALID_ENTITY


def skin_runtime_sync_ecs(mut world: World, mut rt: SkinRuntime, take_triggers: Bool = True) -> Int:
    """Gives poses to the entities with a `SceneAnimator`, and copies that and their `MorphWeights` into them. Returns how
    many have one. Without `take_triggers`, as in the preview of Edit, a saved `fsm_trigger` neither fires nor leaves its
    component."""
    if rt.block_ptr == 0 or rt.slot_count == 0:
        return 0
    var cids = rhi_lookup_scene_comp_ids(world)
    if cids.animator_cid < 0:
        return 0
    _assign_poses(world, rt, cids.animator_cid)
    var synced = 0
    var a = SceneAnimator.default(0)
    for slot in range(SKIN_RUNTIME_POSES):
        if not _has_pose(rt, slot): continue
        ref s = _slots(rt)[slot]
        var eid = s.owner
        var held = world.get[MorphWeights](Entity.from_raw(eid))
        var weights = held.value().lanes() if held else TileF32(0.0)
        if weights.ne(s.morph).reduce_or() or (Bool(held) and not s.morph_held): s.morph_dirty = 1
        s.morph = weights; s.morph_held = Bool(held)
        if not ecs_get_typed[SceneAnimator](world.raw(), eid, cids.animator_cid, a):
            continue

        # Before a crossfade, which measures its offset against the pose of the blend.
        if skin_graph_set_blend(_graph_at(rt, slot)[], s.desc, world.get[AnimBlend](Entity.from_raw(eid))): s.pose_dirty = 1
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
    _send_instances(rt)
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
    if not fsm_on: speed *= skin_graph_rate(gp[], s.desc, s.active_clip)
    skin_graph_step(gp[], s.desc, dt, s.speed)
    if fsm_on:
        skin_graph_measure_pending(s.skel, s.desc, gp[], s.speed)
        var st = gp[].fsm.states.unsafe_ptr()[unsafe_offset=gp[].fsm.current_state]
        s.active_clip = UInt32(max(Int(st.clip_idx), 0))
        s.time_s = gp[].fsm.current_time_s
        speed *= st.speed * skin_graph_rate(gp[], s.desc, s.active_clip)
    else:
        var cur_c = skin_get_clip_desc(s.desc, s.active_clip)
        gp[].fsm.track_hold(s.time_s, speed, cur_c.duration, cur_c.looping != 0, dt)
        s.time_s = skin_advance_clip_time(s.time_s, dt, speed, cur_c)
        gp[].fsm.inertia.advance(dt)
    if not fsm_on or gp[].fsm.current_state == state:
        s.moved_s = dt * speed if skin_get_clip_desc(s.desc, s.active_clip).looping != 0 else s.time_s - start
    s.pose_dirty = 1
    slots[slot] = s


def skin_runtime_show(mut rt: SkinRuntime, frame: FrameState, alpha: Float32 = 1.0) -> Int:
    """Uploads the palettes at `alpha` of the last tick and the morph weights, if they changed since the last call.
    Returns how many poses did. A pose stays marked until its palette is that of the end of the tick."""
    var host = _render_table(frame)
    if rt.attached == 0 or rt.block_ptr == 0 or not host:
        return 0
    var tbl = host.value()
    var animated = 0
    var pose = PoseBuffer(0)
    var slots = _slots(rt)
    var morph_buf = _block_span[Float32](rt, _OFF_MORPH, SKIN_RUNTIME_MAX_MORPHS)

    for i in range(SKIN_RUNTIME_POSES):
        var s = slots[i]
        if not _has_pose(rt, i) or s.valid == 0 or s.shown_slot != s.slot:
            continue
        var updated = False
        if s.morph_dirty != 0 and s.desc.morph_target_count > 0:
            var mc = min(Int(s.desc.morph_target_count), SKIN_RUNTIME_MAX_MORPHS)
            for t in range(mc):
                morph_buf[t] = s.morph[t]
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
    """Moves the clocks of every pose by `dt` and shows them, as the preview of Edit does."""
    for pose in range(SKIN_RUNTIME_POSES):
        if _has_pose(rt, pose): skin_runtime_advance(rt, pose, dt)
    return skin_runtime_show(rt, frame)


def skin_runtime_rewind(mut rt: SkinRuntime):
    """Puts every slot as after loading and takes the poses from their entities. The next sync copies the morph weights."""
    for pose in range(SKIN_RUNTIME_POSES if rt.block_ptr != 0 else 0):
        _slots(rt)[pose].owner = INVALID_ENTITY
        if _has_pose(rt, pose): _reset_pose(rt, pose)


def skin_runtime_state(rt: SkinRuntime, slot: Int) -> Array[Float32, 14]:
    """What decides the next frames of a pose, for the hash of a game."""
    var s = _slots(rt)[slot]
    var gp = _graph_at(rt, slot)
    ref fsm = gp[].fsm
    return [
        Float32(s.active_clip), s.time_s, s.speed, Float32(s.playing), Float32(fsm.current_state), fsm.current_time_s,
        Float32(fsm.loops), Float32(Int(fsm.holding)), fsm.blend_elapsed_s, fsm.blend_duration_s, fsm.inertia.elapsed_s,
        fsm.inertia.duration_s, gp[].layer.time_s, gp[].layer.weight,
    ]


def skin_runtime_release(mut rt: SkinRuntime, frame: FrameState, free_fn: FreePagesFn):
    """Drops the instances, hands every core-driven slot back to the PAL clip and frees all runtime memory."""
    var host = _render_table(frame)
    if rt.block_ptr != 0 and host and rt.attached != 0:
        var tbl = host.value()
        if tbl.skin_generation == rt.generation:
            _ = _set_instances(rt, tbl, 0)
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
