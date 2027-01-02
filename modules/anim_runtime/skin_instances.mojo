"""Gives the poses of `SkinRuntime` to the entities with a `SceneAnimator`, and copies their components into them."""
from abi.host import HostRenderTable
from anim_runtime.skin_anim_graph import SKIN_BONE_AUTO, SkinIkMode, skin_graph_set_blend
from anim_runtime.skin_runtime import (
    SKIN_NO_SLOT, SKIN_RUNTIME_MAX_INSTANCES, SKIN_RUNTIME_MAX_SLOTS, SKIN_RUNTIME_POSES, SkinRuntime, _OFF_ROWS,
    _block_span, _clip_morphs, _graph_at, _has_pose, _reset_pose, _set_instances, _slots, skin_runtime_clear_ik,
    skin_runtime_crossfade_clip, skin_runtime_enable_fsm, skin_runtime_fsm_trigger, skin_runtime_set_layer,
    skin_runtime_set_look_at_ik, skin_runtime_set_playback, skin_runtime_set_two_bone_ik,
)
from ecs import Entity, World
from ecs.archetype import DEFAULT_MAX_ENTITIES, INVALID_ENTITY, entity_index, make_entity_id
from ecs.planar_typed import ecs_get_typed
from ecs.slab import COL_PACKED_META, COMP_DISABLED, COMP_PREFAB, COMP_RENDER, slab_col_u32, unpack_mesh_asset_id
from ecs.world import ecs_get_planar_leaf_ptr
from ecs.world_core import ecs_is_alive
from math import Vec3f
from scene.scene_animation import AnimBlend, MorphWeights
from scene.scene_components import (
    ANIM_COMP_FLAG_FSM, ANIM_COMP_FLAG_LAYER_ADDITIVE, ANIM_COMP_TRIGGER_NONE, SceneAnimator, rhi_lookup_scene_comp_ids,
)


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
    s.morph = old.morph; s.morph_held = old.morph_held; s.morph_dirty = old.morph_dirty; s.morph_stale = True
    slots[slot] = s
    slots[heir].owner = INVALID_ENTITY
    _graph_at(rt, slot)[] = _graph_at(rt, heir)[].copy()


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
        if s.shown_slot != list[i]: s.morph_dirty = 1
        s.shown_slot = list[i]


def skin_runtime_posed(rt: SkinRuntime) -> Array[UInt64, SKIN_RUNTIME_MAX_INSTANCES]:
    """The entity that each instance shows, as mesh `first_mesh` + i, or INVALID_ENTITY."""
    var posed = Array[UInt64, SKIN_RUNTIME_MAX_INSTANCES](fill=INVALID_ENTITY)
    for i in range(SKIN_RUNTIME_MAX_INSTANCES if rt.block_ptr != 0 else 0):
        var s = _slots(rt)[SKIN_RUNTIME_MAX_SLOTS + i]
        if s.shown_slot == s.slot: posed[i] = s.owner
    return posed^


def skin_runtime_pose(rt: SkinRuntime, eid: UInt64) -> Int:
    """The pose that the last sync gave to an entity, of a slot or of an instance, or -1."""
    for pose in range(SKIN_RUNTIME_POSES if rt.block_ptr != 0 else 0):
        if _has_pose(rt, pose) and _slots(rt)[pose].owner == eid: return pose
    return -1


def skin_runtime_hand_over(mut rt: SkinRuntime, dead: UInt64, heir: UInt64):
    """Gives the pose of `dead` to an entity without one. Call it before `skin_runtime_sync_ecs`, which frees the poses of
    dead owners, and keeps this one only if `heir` names the same slot."""
    var pose = skin_runtime_pose(rt, dead)
    if pose >= 0 and skin_runtime_pose(rt, heir) < 0: _slots(rt)[pose].owner = heir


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
        if Bool(held) or s.morph_held:
            var weights = held.value().lanes() if held else _clip_morphs(rt, slot)
            if weights.ne(s.morph).reduce_or() or Bool(held) != s.morph_held: s.morph_dirty = 1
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
        # After the change to the clip of a new owner, as an edit before the next show starts from these weights.
        if s.morph_stale and not s.morph_held:
            var weights = _clip_morphs(rt, slot)
            if weights.ne(s.morph).reduce_or(): s.morph_dirty = 1
            s.morph = weights
        s.morph_stale = False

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
