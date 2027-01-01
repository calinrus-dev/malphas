"""Camera, viewport/UI, Sirius GI, Phoenix audio, and animation command handlers."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from anim_runtime.skin_anim_graph import SKIN_BONE_AUTO, SKIN_IK_LOOK_AT, SKIN_IK_TWO_BONE
from anim_runtime.skin_cues import skin_cue_track
from anim_runtime.skin_instances import skin_runtime_owner, skin_runtime_pose
from anim_runtime.skin_runtime import (
    SKIN_RUNTIME_MAX_MORPHS,
    SKIN_RUNTIME_MAX_SLOTS,
    skin_runtime_clear_ik,
    skin_runtime_crossfade_clip,
    skin_runtime_fsm_trigger,
    skin_runtime_get_slot,
    skin_runtime_set_layer,
    skin_runtime_set_look_at_ik,
    skin_runtime_set_playback,
    skin_runtime_set_two_bone_ik,
)
from audio import audio_bake_room_fdtd, audio_trigger_modal_impact
from ecs import Entity
from ecs.archetype import INVALID_ENTITY
from ecs.planar_typed import ecs_get_typed, ecs_set_typed
from ecs.world import ecs_get_planar_leaf_ptr, ecs_get_telemetry
from math.vec import TileF32, Vec3f
from scene.scene_animation import SCENE_CUE_CAPACITY, AnimCues, MorphWeights
from scene.scene_components import ANIM_COMP_FLAG_FSM, ANIM_COMP_FLAG_LAYER_ADDITIVE, SceneAnimator, rhi_lookup_scene_comp_ids
from scene.scene_state import CAM_DIST_MAX, scene_state_get, scene_state_set
from sim_runtime import sim_sync_skins
from ui.ui import ui_set_theme
from animation.cues import AnimCue
from workbench.command_types import (
    CMD_ANIM_CUE,
    CMD_AUDIO_BAKE_FDTD,
    CMD_AUDIO_IMPACT,
    CMD_ERR_FAILED,
    CMD_ERR_HISTORY,
    CMD_ERR_INVALID_ENTITY,
    CMD_ERR_NON_FINITE,
    CMD_FLAG_HAS_ACCENT,
    CMD_FLAG_HAS_LIGHT,
    CMD_FLAG_HAS_SCALE,
    CMD_FLAG_HAS_SLOT,
    CMD_FLAG_HAS_X,
    CMD_FLAG_HAS_Y,
    CMD_FLAG_HAS_YAW,
    CMD_FLAG_HAS_Z,
    CMD_FOCUS_SELECTED,
    CMD_SET_ANIM,
    CMD_SET_CAMERA,
    CMD_SET_INSPECTOR_SECTION,
    CMD_SET_MATERIAL_PREVIEW,
    CMD_SET_SCENE_ICONS,
    CMD_SET_SIRIUS_GI,
    CMD_SET_THEME,
    CMD_SET_VIEW_MODE,
    CMD_SRC_HUMAN,
    CommandResult,
    EditorCommand,
)
from workbench.inspector_values import finite_value
from workbench.state import (
    EDITOR_MODE_EDIT,
    LOG_WARN,
    VIEW_MODE_2D,
    VIEW_MODE_3D,
    VIEW_MODE_UI,
    EditorWorldState,
    editor_set_custom_accent,
    editor_set_status,
)
from workbench.undo import record_edit


def _write_animator(
    mut state: EditorWorldState, owner: UInt64, cmd: EditorCommand, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    """Repeats the change of a pose on the entity that has it. The next sync would undo it otherwise."""
    var cid = rhi_lookup_scene_comp_ids(state.ecs).animator_cid
    var a = SceneAnimator.default(0)
    _ = ecs_get_typed[SceneAnimator](state.ecs.raw(), owner, cid, a)
    if cmd.arg1 == 0:
        a.playing = UInt32(1) if cmd.f0 > Float32(0.5) else UInt32(0)
    elif cmd.arg1 == 1:
        a.clip_index = UInt32(max(Int(cmd.f0), 0))
        a.blend_duration = cmd.f1 if cmd.f1 >= Float32(0.0) else Float32(0.25)
    elif cmd.arg1 == 2:
        a.speed = cmd.f0
    elif cmd.arg1 == 5:
        a.layer_clip = UInt32(max(Int(cmd.f0), 0))
        a.layer_root_bone = UInt32(max(Int(cmd.f2), 0))
        a.layer_weight = cmd.f1
        a.flags &= ~ANIM_COMP_FLAG_LAYER_ADDITIVE
        if cmd.f3 > Float32(0.5):
            a.flags |= ANIM_COMP_FLAG_LAYER_ADDITIVE
    elif cmd.arg1 == 6:
        a.ik_mode = UInt32(max(Int(cmd.f0), 0))
        a.ik_bone = UInt32(max(Int(cmd.f2), 0))
        a.ik_weight = cmd.f1 if cmd.f1 > Float32(0.0) else Float32(1.0)
        a.ik_target_x = cmd.f3; a.ik_target_y = cmd.f4; a.ik_target_z = cmd.f5
    elif cmd.arg1 == 4 and state.mode != EDITOR_MODE_EDIT:
        a.fsm_trigger = UInt32(max(Int(cmd.f0), 0))  # Tick 0 rewinds the pose before it takes this one
    else:
        return True  # In Edit a trigger only previews, and the saved one stays
    if not ecs_set_typed[SceneAnimator](state.ecs.raw_mut(), alloc_fn, free_fn, owner, cid, a):
        return False
    return state.mode != EDITOR_MODE_EDIT or record_edit(state, owner, alloc_fn, free_fn, cmd.merge_key, cmd.kind)


def _refuse(mut state: EditorWorldState, reason: StaticString, err: UInt32 = CMD_ERR_FAILED) -> CommandResult:
    editor_set_status(state, reason, LOG_WARN)
    return CommandResult.fail(err, reason)


def _cmd_set_anim(
    mut state: EditorWorldState, cmd: EditorCommand, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> CommandResult:
    guard finite_value(cmd.f0) and finite_value(cmd.f1) else:
        return CommandResult.fail(CMD_ERR_NON_FINITE)
    guard (cmd.arg1 != 5 and cmd.arg1 != 6) or finite_value(cmd.f2) else:
        return CommandResult.fail(CMD_ERR_NON_FINITE)
    guard cmd.arg1 != 6 or (finite_value(cmd.f3) and finite_value(cmd.f4) and finite_value(cmd.f5)) else:
        return CommandResult.fail(CMD_ERR_NON_FINITE)
    var slot = _edited_pose(state, cmd)
    guard slot >= 0 else:
        if cmd.entity_id == INVALID_ENTITY: return _refuse(state, "Animation: No such slot")
        return _refuse(state, "Animation: This object has no pose of its own")
    var sl = skin_runtime_get_slot(state.skin, slot)
    guard cmd.entity_id == INVALID_ENTITY or (cmd.flags & CMD_FLAG_HAS_SLOT) == 0 or cmd.arg0 == sl.slot else:
        return _refuse(state, "Animation: entity_id and slot name different skins")
    if cmd.arg1 == 0:
        skin_runtime_set_playback(state.skin, slot, sl.speed, cmd.f0 > Float32(0.5))
        editor_set_status(state, "Animation: Playing" if cmd.f0 > Float32(0.5) else "Animation: Paused")
    elif cmd.arg1 == 1:
        var tgt = UInt32(max(Int(cmd.f0), 0))
        var dur = cmd.f1 if cmd.f1 >= Float32(0.0) else Float32(0.25)
        if not skin_runtime_crossfade_clip(state.skin, slot, tgt, dur):
            return _refuse(state, "Animation: Clip rejected (unknown clip, or FSM in control)")
        editor_set_status(state, "Animation: Crossfade clip")
    elif cmd.arg1 == 2:
        skin_runtime_set_playback(state.skin, slot, cmd.f0, sl.playing != 0)
        editor_set_status(state, "Animation: Speed updated")
    elif cmd.arg1 == 3:
        return _cmd_set_morph(state, slot, cmd, alloc_fn, free_fn)
    elif cmd.arg1 == 4:
        var driver = _edited_object(state, cmd)
        var cid = rhi_lookup_scene_comp_ids(state.ecs).animator_cid
        var a = SceneAnimator.default(0)
        if driver != INVALID_ENTITY and ecs_get_typed[SceneAnimator](state.ecs.raw(), driver, cid, a):
            guard (a.flags & ANIM_COMP_FLAG_FSM) != 0 else:
                return _refuse(state, "Animation: FSM is disabled")
        skin_runtime_fsm_trigger(state.skin, slot, UInt32(max(Int(cmd.f0), 0)))
        editor_set_status(state, "Animation: FSM trigger fired")
    elif cmd.arg1 == 5:
        var layer_clip = UInt32(max(Int(cmd.f0), 0))
        guard layer_clip < sl.desc.clip_count else:
            return _refuse(state, "Animation: Layer rejected (unknown clip)")
        skin_runtime_set_layer(state.skin, slot, layer_clip, UInt32(max(Int(cmd.f2), 0)), cmd.f1, cmd.f3 > Float32(0.5))
        editor_set_status(state, "Animation: Layer updated")
    elif cmd.arg1 == 6:
        var ikm = UInt32(max(Int(cmd.f0), 0))
        var ikb = UInt32(max(Int(cmd.f2), 0))
        var ikw = cmd.f1 if cmd.f1 > Float32(0.0) else Float32(1.0)
        var tgt = Vec3f(cmd.f3, cmd.f4, cmd.f5)
        if ikm == SKIN_IK_LOOK_AT:
            skin_runtime_set_look_at_ik(state.skin, slot, ikb, tgt, ikw)
        elif ikm == SKIN_IK_TWO_BONE:
            skin_runtime_set_two_bone_ik(state.skin, slot, SKIN_BONE_AUTO, SKIN_BONE_AUTO, ikb, tgt, Vec3f(0.0, 0.0, 1.0), ikw)
        else:
            skin_runtime_clear_ik(state.skin, slot)
        editor_set_status(state, "Animation: IK updated")
    else:
        return _refuse(state, "Animation: Unknown action")
    state.layout_dirty = 1
    var owner = _edited_object(state, cmd)
    guard owner == INVALID_ENTITY or _write_animator(state, owner, cmd, alloc_fn, free_fn) else:
        return CommandResult.fail(CMD_ERR_HISTORY)
    return CommandResult.success(owner, cmd.arg0)


def _edited_pose(mut state: EditorWorldState, cmd: EditorCommand) -> Int:
    """The pose of the object of an animation command, or without one its slot `arg0`. -1 if there is none."""
    # The object can be new in this frame, or Play can start in it.
    sim_sync_skins(state.ecs, state.skin, state.clock.blend, take_triggers=False)
    if cmd.entity_id == INVALID_ENTITY:
        return Int(cmd.arg0) if cmd.arg0 < state.skin.slot_count else -1
    return skin_runtime_pose(state.skin, cmd.entity_id)


def _edited_object(state: EditorWorldState, cmd: EditorCommand) -> UInt64:
    """The object of an animation command, or without one the driver of its slot `arg0`."""
    return cmd.entity_id if cmd.entity_id != INVALID_ENTITY else skin_runtime_owner(state.ecs, state.skin, Int(cmd.arg0))


def _refuse_undriven(mut state: EditorWorldState) -> CommandResult:
    """Without an object, nothing can hold cues or weights."""
    return _refuse(state, "Animation: No object drives this skin. Add Animation to one first", CMD_ERR_INVALID_ENTITY)


def _cmd_set_morph(
    mut state: EditorWorldState, slot: Int, cmd: EditorCommand, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> CommandResult:
    var targets = min(Int(skin_runtime_get_slot(state.skin, slot).desc.morph_target_count), SKIN_RUNTIME_MAX_MORPHS)
    guard cmd.f0 >= Float32(0.0) and cmd.f0 < Float32(targets) else:
        return _refuse(state, "Animation: Unknown morph target")
    var owner = _edited_object(state, cmd)
    guard owner != INVALID_ENTITY else:
        return _refuse_undriven(state)
    var held = state.ecs.get[MorphWeights](Entity.from_raw(owner))
    var weights = held.value().lanes() if held else TileF32(0.0)
    weights[Int(cmd.f0)] = min(max(cmd.f1, Float32(-2.0)), Float32(2.0))
    guard state.ecs.insert(Entity.from_raw(owner), MorphWeights.of(weights)) else:
        return CommandResult.fail(CMD_ERR_FAILED)
    guard state.mode != EDITOR_MODE_EDIT or record_edit(state, owner, alloc_fn, free_fn, cmd.merge_key, cmd.kind) else:
        return CommandResult.fail(CMD_ERR_HISTORY)
    sim_sync_skins(state.ecs, state.skin, state.clock.blend, take_triggers=False)  # Paused Play has no tick to do it.
    state.layout_dirty = 1
    editor_set_status(state, "Animation: Morph weight updated")
    return CommandResult.success(owner, cmd.arg0)


def _cmd_anim_cue(
    mut state: EditorWorldState, cmd: EditorCommand, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> CommandResult:
    guard cmd.arg0 < UInt32(SKIN_RUNTIME_MAX_SLOTS) and cmd.arg1 <= 2 else:
        return CommandResult.fail(CMD_ERR_FAILED)
    var owner = _edited_object(state, cmd)
    guard owner != INVALID_ENTITY else:
        return _refuse_undriven(state)
    var object = Entity.from_raw(owner)
    var places = Array[AnimCue, SCENE_CUE_CAPACITY](fill=AnimCue(0, 0.0, 0, 0, 0.0))
    var track = skin_cue_track(state.ecs, owner, Span(places))
    var status = StaticString("Animation: Cue added")
    if cmd.arg1 == 0:
        guard finite_value(cmd.f0) and finite_value(cmd.f1) and finite_value(cmd.f2) and finite_value(cmd.f3) and finite_value(cmd.f4) else:
            return CommandResult.fail(CMD_ERR_NON_FINITE)
        guard cmd.entity_id == INVALID_ENTITY or state.ecs.has[SceneAnimator](object) else:
            return _refuse(state, "Animation: Add Animation to this object first", CMD_ERR_INVALID_ENTITY)
        # `f4` is the scope: 0 for every clip, or 1 plus the clip.
        if cmd.f4 != 0.0:
            var pose = _edited_pose(state, cmd)
            guard cmd.f4 >= Float32(1.0) and cmd.f4 <= Float32(skin_runtime_get_slot(state.skin, pose).desc.clip_count) else:
                return _refuse(state, "Animation: Unknown clip")
        guard cmd.f0 >= Float32(0.0) and cmd.f1 >= Float32(0.0) and cmd.f1 <= Float32(3.0) and cmd.f3 >= Float32(0.0) and cmd.f3 <= Float32(2147483520.0) else:
            return CommandResult.fail(CMD_ERR_FAILED)
        var cue = AnimCue(cmd.merge_key, cmd.f0, UInt32(Int(cmd.f1)), UInt32(Int(cmd.f3)), cmd.f2, UInt32(Int(cmd.f4)))
        guard track.insert(cue) else:
            return CommandResult.fail(CMD_ERR_FAILED)
    elif cmd.arg1 == 1:
        guard finite_value(cmd.f0) and cmd.f0 >= Float32(0.0) else:
            return CommandResult.fail(CMD_ERR_NON_FINITE)
        guard cmd.f0 < Float32(track.count) else:
            return CommandResult.fail(CMD_ERR_FAILED)
        status = "Animation: Cue removed"
        track.count -= 1
        for i in range(Int(cmd.f0), track.count):
            track.storage[i] = track.storage[i + 1]
    else:
        status = "Animation: Cues cleared"
        track.count = 0
        if not state.ecs.has[AnimCues](object):
            return CommandResult.success(owner, 0)
    var cues = AnimCues()
    cues.count = UInt32(track.count)
    for i in range(track.count):
        var cue = track.storage[i]
        cues.tag_hash[i] = cue.tag_hash; cues.time_s[i] = cue.time_s; cues.kind[i] = cue.kind
        cues.payload_u32[i] = cue.payload_u32; cues.payload_f32[i] = cue.payload_f32; cues.clip[i] = cue.clip
    var stored = state.ecs.insert(object, cues) if track.count > 0 else state.ecs.remove[AnimCues](object)
    guard stored else:
        return CommandResult.fail(CMD_ERR_FAILED)
    # `merge_key` holds the tag. As the key of the edit it would merge two cues with one tag.
    guard state.mode != EDITOR_MODE_EDIT or record_edit(state, owner, alloc_fn, free_fn, 0, cmd.kind) else:
        return CommandResult.fail(CMD_ERR_HISTORY)
    state.layout_dirty = 1
    editor_set_status(state, status)
    return CommandResult.success(owner, cues.count)


def dispatch_media_command(
    mut state: EditorWorldState,
    mut frame: FrameState,
    eid: UInt64,
    cmd: EditorCommand,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Optional[CommandResult]:
    """Handles camera, UI/theme, Sirius GI, audio, and skeletal animation commands."""
    if cmd.kind == CMD_SET_CAMERA:
        guard finite_value(cmd.f0) and finite_value(cmd.f1) and finite_value(cmd.f2) and finite_value(cmd.f3) and finite_value(cmd.f4) and finite_value(cmd.f5) else:
            return CommandResult.fail(CMD_ERR_NON_FINITE)
        var zoom = cmd.camera_zoom()
        guard (cmd.flags & CMD_FLAG_HAS_YAW) == 0 or finite_value(zoom) else:
            return CommandResult.fail(CMD_ERR_NON_FINITE)
        var st = scene_state_get(state.ecs)
        if (cmd.flags & CMD_FLAG_HAS_X) != 0: st.cam_yaw = cmd.f0
        if (cmd.flags & CMD_FLAG_HAS_Y) != 0: st.cam_pitch = min(max(cmd.f1, Float32(-1.45)), Float32(1.45))
        if (cmd.flags & CMD_FLAG_HAS_Z) != 0: st.cam_dist = min(max(cmd.f2, Float32(0.5)), CAM_DIST_MAX)
        if (cmd.flags & CMD_FLAG_HAS_SCALE) != 0:
            st.cam_target_x = cmd.f3; st.cam_target_y = cmd.f4; st.cam_target_z = cmd.f5
        st.orbit_leads = 1  # During Play too, where the view is otherwise that of the `SceneCamera`.
        scene_state_set(state.ecs, st)
        if (cmd.flags & CMD_FLAG_HAS_YAW) != 0:
            state.ortho_zoom = min(max(zoom, Float32(0.4)), Float32(30.0))
        state.layout_dirty = 1
        return CommandResult.success()
    if cmd.kind == CMD_FOCUS_SELECTED:
        var tel = ecs_get_telemetry(state.ecs.raw(), eid)
        guard tel.alive != 0 else:
            return CommandResult.fail(CMD_ERR_INVALID_ENTITY)
        var st = scene_state_get(state.ecs)
        var target_dist = min(max(st.cam_dist, Float32(2.6)), Float32(5.5))
        if cmd.source == CMD_SRC_HUMAN and cmd.arg0 == 0 and state.view_mode != VIEW_MODE_3D:
            state.ortho_pan_x = tel.world_x
            state.ortho_pan_y = tel.world_y
        elif cmd.source == CMD_SRC_HUMAN and cmd.arg0 == 0:
            state.cam_anim_goal_tx = tel.world_x
            state.cam_anim_goal_ty = tel.world_y
            state.cam_anim_goal_tz = tel.world_z
            state.cam_anim_goal_dist = target_dist
            state.cam_anim_active = 1
        else:
            st.cam_target_x = tel.world_x
            st.cam_target_y = tel.world_y
            st.cam_target_z = tel.world_z
            st.cam_dist = target_dist
            scene_state_set(state.ecs, st)
            state.cam_anim_active = 0
        state.layout_dirty = 1
        editor_set_status(state, "Camera focused on selection")
        return CommandResult.success(eid)
    if cmd.kind == CMD_SET_INSPECTOR_SECTION:
        guard cmd.arg0 <= 3 else:
            return CommandResult.fail()
        if cmd.arg0 != 0:
            var ids = rhi_lookup_scene_comp_ids(state.ecs)
            var cid = ids.material_cid if cmd.arg0 == 1 else (ids.light_cid if cmd.arg0 == 2 else ids.camera_cid)
            guard cid >= 0 and ecs_get_planar_leaf_ptr(state.ecs.raw(), state.selected_entity_id, cid, 0) != 0 else:
                return CommandResult.fail()
            state.inspector_input.collapsed[cid >> 6] &= ~(UInt64(1) << UInt64(cid & 63))
        state.inspector_section = cmd.arg0
        state.insp_scroll.scroll_y = 0
        state.mat_picker.open = False
        state.inspector_input.filtering = False
        state.inspector_input.changed_only = False
        state.inspector_input.length = 0
        state.layout_dirty = 1
        return CommandResult.success(INVALID_ENTITY, cmd.arg0)
    if cmd.kind == CMD_SET_MATERIAL_PREVIEW or cmd.kind == CMD_SET_SCENE_ICONS:
        guard cmd.arg0 <= UInt32(1 if cmd.kind == CMD_SET_SCENE_ICONS else 3) else:
            return CommandResult.fail()
        if cmd.kind == CMD_SET_SCENE_ICONS:
            state.scene_icons = cmd.arg0 == 1
        else:
            state.material_preview = cmd.arg0
        state.layout_dirty = 1
        return CommandResult.success(INVALID_ENTITY, cmd.arg0)
    if cmd.kind == CMD_SET_VIEW_MODE:
        state.view_mode = cmd.arg0 if cmd.arg0 <= VIEW_MODE_UI else VIEW_MODE_3D
        state.layout_dirty = 1
        editor_set_status(state, "View: 3D Perspective" if state.view_mode == VIEW_MODE_3D else ("View: 2D Orthographic" if state.view_mode == VIEW_MODE_2D else "View: UI Canvas"))
        return CommandResult.success(INVALID_ENTITY, state.view_mode)
    if cmd.kind == CMD_SET_THEME:
        if (cmd.flags & CMD_FLAG_HAS_LIGHT) != 0:
            ui_set_theme(state.ui_ctx, cmd.arg0 != 0, state.ui_ctx.theme.accent_id, state.custom_accent_rgba)
        if (cmd.flags & CMD_FLAG_HAS_ACCENT) != 0:
            editor_set_custom_accent(state, cmd.arg1)
        state.layout_dirty = 1
        return CommandResult.success()
    if cmd.kind == CMD_SET_SIRIUS_GI:
        frame.sirius_guiding_enabled = cmd.arg0 if cmd.arg0 <= 1 else (UInt32(0) if frame.sirius_guiding_enabled != 0 else UInt32(1))
        state.document.guiding = frame.sirius_guiding_enabled
        state.layout_dirty = 1
        editor_set_status(state, "Sirius GI ON" if frame.sirius_guiding_enabled != 0 else "Sirius GI OFF")
        return CommandResult.success(INVALID_ENTITY, frame.sirius_guiding_enabled)
    if cmd.kind == CMD_AUDIO_IMPACT:
        var vel = cmd.f3 if cmd.f3 > Float32(0.0) else Float32(0.85)
        var ps = cmd.f4 if cmd.f4 > Float32(0.0) else Float32(1.0)
        var m = audio_trigger_modal_impact(state.audio, Int32(cmd.arg0), Vec3f(cmd.f0, cmd.f1, cmd.f2), vel, ps)
        guard m >= 0 else:
            return CommandResult.fail(CMD_ERR_FAILED)
        editor_set_status(state, "Audio: Modal impact triggered")
        return CommandResult.success(INVALID_ENTITY, UInt32(m))
    if cmd.kind == CMD_AUDIO_BAKE_FDTD:
        var io = frame.io_table()
        var aud_tbl_ptr = io.value().audio_table_ptr if io else UInt64(0)
        var steps = Int(cmd.arg0) if cmd.arg0 >= 64 and cmd.arg0 <= 2048 else 512
        var brc = audio_bake_room_fdtd(state.audio, alloc_fn, free_fn, aud_tbl_ptr, 48, 48, 1, 24000, steps)
        guard brc == 0 else:
            return CommandResult.fail(CMD_ERR_FAILED)
        editor_set_status(state, "Audio: Baked GPU FDTD IR" if state.audio.fdtd_used_gpu != 0 else "Audio: Baked CPU FDTD IR")
        return CommandResult.success(INVALID_ENTITY, state.audio.fdtd_ir_len)
    if cmd.kind == CMD_SET_ANIM:
        return _cmd_set_anim(state, cmd, alloc_fn, free_fn)
    if cmd.kind == CMD_ANIM_CUE:
        return _cmd_anim_cue(state, cmd, alloc_fn, free_fn)
    return None
