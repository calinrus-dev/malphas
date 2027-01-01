"""The clocks of the poses in a saved game. The offset of a transition under way is not kept, so only the picture jumps."""

from std.math import isfinite
from std.sys import size_of
from anim_runtime.skin_instances import _draws_slot, _named_slot, skin_runtime_sync_ecs
from anim_runtime.skin_runtime import (
    SKIN_NO_SLOT, SKIN_RUNTIME_MAX_MORPHS, SKIN_RUNTIME_MAX_SLOTS, SKIN_RUNTIME_POSES, SkinRuntime, _graph_at, _has_pose,
    _reset_pose, _slots,
)
from ecs import StateReader, StateWriter, World
from ecs.archetype import INVALID_ENTITY
from scene.scene_components import rhi_lookup_scene_comp_ids

comptime _HOLDING: UInt32 = 1
comptime _FSM_ENABLED: UInt32 = 2


@fieldwise_init
struct SavedPose(TrivialRegisterPassable):
    """72 bytes of a file."""
    var owner: UInt64  # INVALID_ENTITY for a slot that no entity drives
    var pose: UInt32
    var slot: UInt32
    var active_clip: UInt32
    var time_s: Float32
    var fsm_state: Int32
    var fsm_time_s: Float32
    var loops: Int32
    var prev_state: Int32
    var blend_elapsed_s: Float32
    var blend_duration_s: Float32
    var inertia_elapsed_s: Float32
    var inertia_duration_s: Float32
    var layer_clip: UInt32
    var layer_time_s: Float32
    var pending_trigger: UInt32
    var flags: UInt32


comptime SAVED_POSE_BYTES: Int = size_of[SavedPose]()


def skin_state_count(rt: SkinRuntime) -> Int:
    var count = 0
    for pose in range(SKIN_RUNTIME_POSES): count += Int(_has_pose(rt, pose))
    return count


def skin_state_save(rt: SkinRuntime, mut data: StateWriter):
    """Writes the `skin_state_count` poses by index."""
    comptime assert SAVED_POSE_BYTES == 72
    for pose in range(SKIN_RUNTIME_POSES):
        if not _has_pose(rt, pose): continue
        var s = _slots(rt)[pose]
        ref graph = _graph_at(rt, pose)[]
        ref fsm = graph.fsm
        data.write(SavedPose(
            s.owner, UInt32(pose), s.slot, s.active_clip, s.time_s, Int32(fsm.current_state), fsm.current_time_s,
            Int32(fsm.loops), Int32(fsm.prev_state), fsm.blend_elapsed_s, fsm.blend_duration_s, fsm.inertia.elapsed_s,
            fsm.inertia.duration_s, graph.layer.clip_idx, graph.layer.time_s, fsm.pending_trigger,
            (_HOLDING if fsm.holding else 0) | (_FSM_ENABLED if graph.fsm_enabled != 0 else 0),
        ))


def _fits(world: World, rt: SkinRuntime, animator_cid: Int, p: SavedPose) -> Bool:
    """Whether the entity still has a right to the pose and the skin of this session has its clips."""
    var in_slot = p.pose < UInt32(SKIN_RUNTIME_MAX_SLOTS)
    if p.pose >= UInt32(SKIN_RUNTIME_POSES) or p.slot >= rt.slot_count or (in_slot and p.pose != p.slot): return False
    if p.owner == INVALID_ENTITY:
        if not in_slot: return False
    elif _named_slot(world, animator_cid, p.owner) != p.slot or not (in_slot or _draws_slot(world, rt, p.owner, p.slot)):
        return False
    var states = Int32(_graph_at(rt, Int(p.slot))[].fsm.state_count)
    var seconds = (
        p.time_s + p.fsm_time_s + p.blend_elapsed_s + p.blend_duration_s + p.inertia_elapsed_s + p.inertia_duration_s
        + p.layer_time_s
    )
    return (
        p.active_clip < max(_slots(rt)[Int(p.slot)].desc.clip_count, 1) and 0 <= p.fsm_state < states
        and -1 <= p.prev_state < states and p.flags <= (_HOLDING | _FSM_ENABLED) and isfinite(seconds)
    )


def skin_state_load(mut world: World, mut rt: SkinRuntime, mut data: StateReader, count: Int) -> Bool:
    """Gives `count` poses back to their entities after `skin_runtime_rewind`. False, without a change, if one does not fit."""
    if count > SKIN_RUNTIME_POSES or data.remaining != count * SAVED_POSE_BYTES: return False
    var animator_cid = rhi_lookup_scene_comp_ids(world).animator_cid
    var poses = Array[SavedPose, SKIN_RUNTIME_POSES](uninitialized=True)
    for i in range(count):
        poses[i] = data.read[SavedPose]()
        if not _fits(world, rt, animator_cid, poses[i]): return False
        for k in range(i):
            if poses[k].pose == poses[i].pose or (poses[k].owner == poses[i].owner and poses[i].owner != INVALID_ENTITY): return False

    for i in range(count):
        var pose = Int(poses[i].pose); var slot = poses[i].slot
        ref s = _slots(rt)[pose]
        if s.slot != slot or s.shown_slot != slot:  # An instance that the PAL does not have yet
            s = _slots(rt)[Int(slot)]
            s.shown_slot = SKIN_NO_SLOT
            rt.resend = 1
        _slots(rt)[pose].owner = poses[i].owner
        _reset_pose(rt, pose)
    # The blend space, the layer and the speed follow from the components, or from the reset in an empty slot. A change
    # of clip restarts its clock, so those come after.
    _ = skin_runtime_sync_ecs(world, rt, take_triggers=False)
    for i in range(count):
        var p = poses[i]
        ref s = _slots(rt)[Int(p.pose)]
        s.active_clip = p.active_clip; s.time_s = p.time_s; s.morph_stale = True
        ref graph = _graph_at(rt, Int(p.pose))[]
        graph.fsm_enabled = UInt32(Int(p.flags & _FSM_ENABLED != 0))
        graph.layer.clip_idx = p.layer_clip; graph.layer.time_s = p.layer_time_s
        ref fsm = graph.fsm
        fsm.current_state = Int(p.fsm_state); fsm.current_time_s = p.fsm_time_s; fsm.loops = Int(p.loops)
        fsm.prev_state = Int(p.prev_state); fsm.holding = p.flags & _HOLDING != 0
        fsm.blend_elapsed_s = p.blend_elapsed_s; fsm.blend_duration_s = p.blend_duration_s
        fsm.pending_trigger = p.pending_trigger
        fsm.inertia.bone_count = 0
        graph.morph_offset = Array[Float32, SKIN_RUNTIME_MAX_MORPHS](fill=0.0)
        fsm.inertia.elapsed_s = p.inertia_elapsed_s; fsm.inertia.duration_s = p.inertia_duration_s
    return True
