"""Camera, viewport/UI, Sirius GI, Phoenix audio, and animation command handlers."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn, HostIoTable
from anim_runtime.skin_anim_graph import SKIN_BONE_AUTO, SkinIkMode
from anim_runtime.skin_runtime import (
    skin_runtime_clear_ik,
    skin_runtime_crossfade_clip,
    skin_runtime_fsm_trigger,
    skin_runtime_get_slot,
    skin_runtime_owner,
    skin_runtime_set_layer,
    skin_runtime_set_look_at_ik,
    skin_runtime_set_morph_weight,
    skin_runtime_set_playback,
    skin_runtime_set_two_bone_ik,
)
from audio import audio_bake_room_fdtd, audio_trigger_modal_impact
from ecs.archetype import INVALID_ENTITY
from ecs.planar_typed import ecs_get_typed, ecs_set_typed
from ecs.world import ecs_get_planar_leaf_ptr, ecs_get_telemetry
from math.vec import Vec3f
from scene.scene_components import ANIM_COMP_FLAG_LAYER_ADDITIVE, SceneAnimator, rhi_lookup_scene_comp_ids
from scene.scene_state import CAM_DIST_MAX, scene_state_get, scene_state_set
from ui.ui import ui_set_theme
from workbench.command_types import (
    CMD_AUDIO_BAKE_FDTD,
    CMD_AUDIO_IMPACT,
    CMD_ERR_FAILED,
    CMD_ERR_HISTORY,
    CMD_ERR_INVALID_ENTITY,
    CMD_ERR_NON_FINITE,
    CMD_FLAG_HAS_ACCENT,
    CMD_FLAG_HAS_LIGHT,
    CMD_FLAG_HAS_SCALE,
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
    VIEW_MODE_2D,
    VIEW_MODE_3D,
    VIEW_MODE_UI,
    EditorWorldState,
    editor_set_custom_accent,
    editor_set_status,
)
from workbench.undo import record_edit


enum MediaCommand(TrivialRegisterPassable, Equatable):
    """Command kinds handled by `dispatch_media_command`."""

    case set_camera
    case focus_selected
    case set_inspector_section
    case set_material_preview
    case set_scene_icons
    case set_view_mode
    case set_theme
    case set_sirius_gi
    case audio_impact
    case audio_bake_fdtd
    case set_anim

    @staticmethod
    def from_kind(kind: UInt16) -> Optional[Self]:
        if kind == CMD_SET_CAMERA: return MediaCommand.set_camera
        if kind == CMD_FOCUS_SELECTED: return MediaCommand.focus_selected
        if kind == CMD_SET_INSPECTOR_SECTION: return MediaCommand.set_inspector_section
        if kind == CMD_SET_MATERIAL_PREVIEW: return MediaCommand.set_material_preview
        if kind == CMD_SET_SCENE_ICONS: return MediaCommand.set_scene_icons
        if kind == CMD_SET_VIEW_MODE: return MediaCommand.set_view_mode
        if kind == CMD_SET_THEME: return MediaCommand.set_theme
        if kind == CMD_SET_SIRIUS_GI: return MediaCommand.set_sirius_gi
        if kind == CMD_AUDIO_IMPACT: return MediaCommand.audio_impact
        if kind == CMD_AUDIO_BAKE_FDTD: return MediaCommand.audio_bake_fdtd
        if kind == CMD_SET_ANIM: return MediaCommand.set_anim
        return None


enum AnimAction(TrivialRegisterPassable, Equatable):
    """`arg1` of `CMD_SET_ANIM`."""

    case playback
    case clip
    case speed
    case morph
    case trigger
    case layer
    case ik

    @staticmethod
    def from_u32(raw: UInt32) -> Optional[Self]:
        match raw:
            case 0: return AnimAction.playback
            case 1: return AnimAction.clip
            case 2: return AnimAction.speed
            case 3: return AnimAction.morph
            case 4: return AnimAction.trigger
            case 5: return AnimAction.layer
            case 6: return AnimAction.ik
            case _: return None


def _write_animator(
    mut state: EditorWorldState, owner: UInt64, action: AnimAction, cmd: EditorCommand,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    """Repeats a slot change on the entity that drives the slot. The next sync would undo it otherwise."""
    var cid = rhi_lookup_scene_comp_ids(state.ecs).animator_cid
    var a = SceneAnimator.default(0)
    _ = ecs_get_typed[SceneAnimator](state.ecs, owner, cid, a)
    match action:
        case AnimAction.playback:
            a.playing = UInt32(1) if cmd.f0 > Float32(0.5) else UInt32(0)
        case AnimAction.clip:
            a.clip_index = UInt32(max(Int(cmd.f0), 0))
            a.blend_duration = cmd.f1 if cmd.f1 >= Float32(0.0) else Float32(0.25)
        case AnimAction.speed:
            a.speed = cmd.f0
        case AnimAction.layer:
            a.layer_clip = UInt32(max(Int(cmd.f0), 0))
            a.layer_root_bone = UInt32(max(Int(cmd.f2), 0))
            a.layer_weight = cmd.f1
            a.flags &= ~ANIM_COMP_FLAG_LAYER_ADDITIVE
            if cmd.f3 > Float32(0.5):
                a.flags |= ANIM_COMP_FLAG_LAYER_ADDITIVE
        case AnimAction.ik:
            a.ik_mode = UInt32(max(Int(cmd.f0), 0))
            a.ik_bone = UInt32(max(Int(cmd.f2), 0))
            a.ik_weight = cmd.f1 if cmd.f1 > Float32(0.0) else Float32(1.0)
            a.ik_target_x = cmd.f3; a.ik_target_y = cmd.f4; a.ik_target_z = cmd.f5
        case AnimAction.morph | AnimAction.trigger: return True  # They live only in the slot
    if not ecs_set_typed[SceneAnimator](state.ecs, alloc_fn, free_fn, owner, cid, a):
        return False
    return state.mode != EDITOR_MODE_EDIT or record_edit(state, owner, alloc_fn, free_fn, cmd.merge_key, cmd.kind)


def _cmd_set_anim(
    mut state: EditorWorldState, cmd: EditorCommand, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> CommandResult:
    guard finite_value(cmd.f0) and finite_value(cmd.f1) else:
        return CommandResult.fail(CMD_ERR_NON_FINITE)
    var slot = Int(cmd.arg0)
    guard slot >= 0 and slot < Int(state.skin.slot_count) else:
        return CommandResult.fail(CMD_ERR_FAILED)
    var action = AnimAction.from_u32(cmd.arg1)
    guard action else:
        return CommandResult.fail(CMD_ERR_FAILED)
    var sl = skin_runtime_get_slot(state.skin, slot)
    match action.value():
        case AnimAction.playback:
            skin_runtime_set_playback(state.skin, slot, sl.speed, cmd.f0 > Float32(0.5))
            editor_set_status(state, "Animation: Playing" if cmd.f0 > Float32(0.5) else "Animation: Paused")
        case AnimAction.clip:
            var tgt = UInt32(max(Int(cmd.f0), 0))
            var dur = cmd.f1 if cmd.f1 >= Float32(0.0) else Float32(0.25)
            if not skin_runtime_crossfade_clip(state.skin, slot, tgt, dur):
                editor_set_status(state, "Animation: Clip rejected (unknown clip, or FSM in control)")
                return CommandResult.fail(CMD_ERR_FAILED)
            editor_set_status(state, "Animation: Crossfade clip")
        case AnimAction.speed:
            skin_runtime_set_playback(state.skin, slot, cmd.f0, sl.playing != 0)
            editor_set_status(state, "Animation: Speed updated")
        case AnimAction.morph:
            skin_runtime_set_morph_weight(state.skin, slot, Int(cmd.f0), cmd.f1)
            editor_set_status(state, "Animation: Morph weight updated")
        case AnimAction.trigger:
            skin_runtime_fsm_trigger(state.skin, slot, UInt32(max(Int(cmd.f0), 0)))
            editor_set_status(state, "Animation: FSM trigger fired")
        case AnimAction.layer:
            skin_runtime_set_layer(state.skin, slot, UInt32(max(Int(cmd.f0), 0)), UInt32(max(Int(cmd.f2), 0)), cmd.f1, cmd.f3 > Float32(0.5))
            editor_set_status(state, "Animation: Layer updated")
        case AnimAction.ik:
            var ikb = UInt32(max(Int(cmd.f2), 0))
            var ikw = cmd.f1 if cmd.f1 > Float32(0.0) else Float32(1.0)
            var tgt = Vec3f(cmd.f3, cmd.f4, cmd.f5)
            match SkinIkMode.from_u32(UInt32(max(Int(cmd.f0), 0))):
                case SkinIkMode.none: skin_runtime_clear_ik(state.skin, slot)
                case SkinIkMode.look_at: skin_runtime_set_look_at_ik(state.skin, slot, ikb, tgt, ikw)
                case SkinIkMode.two_bone:
                    skin_runtime_set_two_bone_ik(state.skin, slot, SKIN_BONE_AUTO, SKIN_BONE_AUTO, ikb, tgt, Vec3f(0.0, 0.0, 1.0), ikw)
            editor_set_status(state, "Animation: IK updated")
    state.layout_dirty = 1
    var owner = skin_runtime_owner(state.ecs, slot)
    guard owner == INVALID_ENTITY or _write_animator(state, owner, action.value(), cmd, alloc_fn, free_fn) else:
        return CommandResult.fail(CMD_ERR_HISTORY)
    return CommandResult.success(owner, cmd.arg0)


def dispatch_media_command(
    mut state: EditorWorldState,
    mut frame: FrameState,
    eid: UInt64,
    cmd: EditorCommand,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Optional[CommandResult]:
    """Handles camera, UI/theme, Sirius GI, audio, and skeletal animation commands."""
    var command = MediaCommand.from_kind(cmd.kind)
    guard command else:
        return None
    match command.value():
        case MediaCommand.set_camera:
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
            scene_state_set(state.ecs, st)
            if (cmd.flags & CMD_FLAG_HAS_YAW) != 0:
                state.ortho_zoom = min(max(zoom, Float32(0.4)), Float32(30.0))
            state.layout_dirty = 1
            return CommandResult.success()
        case MediaCommand.focus_selected:
            var tel = ecs_get_telemetry(state.ecs, eid)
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
        case MediaCommand.set_inspector_section:
            guard cmd.arg0 <= 3 else:
                return CommandResult.fail()
            if cmd.arg0 != 0:
                var ids = rhi_lookup_scene_comp_ids(state.ecs)
                var cid = ids.material_cid if cmd.arg0 == 1 else (ids.light_cid if cmd.arg0 == 2 else ids.camera_cid)
                guard cid >= 0 and ecs_get_planar_leaf_ptr(state.ecs, state.selected_entity_id, cid, 0) != 0 else:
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
        case MediaCommand.set_material_preview | MediaCommand.set_scene_icons:
            guard cmd.arg0 <= UInt32(1 if cmd.kind == CMD_SET_SCENE_ICONS else 3) else:
                return CommandResult.fail()
            if cmd.kind == CMD_SET_SCENE_ICONS:
                state.scene_icons = cmd.arg0 == 1
            else:
                state.material_preview = cmd.arg0
            state.layout_dirty = 1
            return CommandResult.success(INVALID_ENTITY, cmd.arg0)
        case MediaCommand.set_view_mode:
            state.view_mode = cmd.arg0 if cmd.arg0 <= VIEW_MODE_UI else VIEW_MODE_3D
            state.layout_dirty = 1
            editor_set_status(state, "View: 3D Perspective" if state.view_mode == VIEW_MODE_3D else ("View: 2D Orthographic" if state.view_mode == VIEW_MODE_2D else "View: UI Canvas"))
            return CommandResult.success(INVALID_ENTITY, state.view_mode)
        case MediaCommand.set_theme:
            if (cmd.flags & CMD_FLAG_HAS_LIGHT) != 0:
                ui_set_theme(state.ui_ctx, cmd.arg0 != 0, state.ui_ctx.theme.accent_id, state.custom_accent_rgba)
            if (cmd.flags & CMD_FLAG_HAS_ACCENT) != 0:
                editor_set_custom_accent(state, cmd.arg1)
            state.layout_dirty = 1
            return CommandResult.success()
        case MediaCommand.set_sirius_gi:
            frame.sirius_guiding_enabled = cmd.arg0 if cmd.arg0 <= 1 else (UInt32(0) if frame.sirius_guiding_enabled != 0 else UInt32(1))
            state.document.guiding = frame.sirius_guiding_enabled
            state.layout_dirty = 1
            editor_set_status(state, "Sirius GI ON" if frame.sirius_guiding_enabled != 0 else "Sirius GI OFF")
            return CommandResult.success(INVALID_ENTITY, frame.sirius_guiding_enabled)
        case MediaCommand.audio_impact:
            var vel = cmd.f3 if cmd.f3 > Float32(0.0) else Float32(0.85)
            var ps = cmd.f4 if cmd.f4 > Float32(0.0) else Float32(1.0)
            var m = audio_trigger_modal_impact(state.audio, Int32(cmd.arg0), Vec3f(cmd.f0, cmd.f1, cmd.f2), vel, ps)
            guard m >= 0 else:
                return CommandResult.fail(CMD_ERR_FAILED)
            editor_set_status(state, "Audio: Modal impact triggered")
            return CommandResult.success(INVALID_ENTITY, UInt32(m))
        case MediaCommand.audio_bake_fdtd:
            var aud_tbl_ptr: UInt64 = 0
            if frame.io_table_ptr != 0:
                aud_tbl_ptr = Pointer[HostIoTable, ImmAnyOrigin](unsafe_from_address=Int(frame.io_table_ptr))[].audio_table_ptr
            var steps = Int(cmd.arg0) if cmd.arg0 >= 64 and cmd.arg0 <= 2048 else 512
            var brc = audio_bake_room_fdtd(state.audio, alloc_fn, free_fn, aud_tbl_ptr, 48, 48, 1, 24000, steps)
            guard brc == 0 else:
                return CommandResult.fail(CMD_ERR_FAILED)
            editor_set_status(state, "Audio: Baked GPU FDTD IR" if state.audio.fdtd_used_gpu != 0 else "Audio: Baked CPU FDTD IR")
            return CommandResult.success(INVALID_ENTITY, state.audio.fdtd_ir_len)
        case MediaCommand.set_anim:
            return _cmd_set_anim(state, cmd, alloc_fn, free_fn)
