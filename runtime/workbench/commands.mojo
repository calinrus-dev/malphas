"""Single Authoritative Bilingual Human + Agent Command Bus router."""

from std.sys import size_of
from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs.archetype import INVALID_ENTITY
from vfs.vfs import VFS_ERR_DUPLICATE, VFS_OK
from workbench.arrange import CMD_ALIGN, CMD_DISTRIBUTE
from workbench.command_types import (
    CMD_ATTACH_SCENE_COMP,
    CMD_AUDIO_BAKE_FDTD,
    CMD_AUDIO_IMPACT,
    CMD_BIND_ROLE,
    CMD_CHECKPOINT_RESTORE,
    CMD_CHECKPOINT_SAVE,
    CMD_CYCLE_MATERIAL,
    CMD_DELETE,
    CMD_DUPLICATE,
    CMD_ERR_FAILED,
    CMD_ERR_FILE_EXISTS,
    CMD_ERR_HISTORY,
    CMD_ERR_INVALID_ENTITY,
    CMD_ERR_NON_FINITE,
    CMD_ERR_NONE,
    CMD_ERR_PIE_ACTIVE,
    CMD_ERR_SCENE_NAME,
    CMD_ERR_UNSAVED,
    CMD_ERR_WRITES_LOCKED,
    CMD_FLAG_CREATE_ONLY,
    CMD_FLAG_REPLACE,
    CMD_FLAG_HAS_ACCENT,
    CMD_FLAG_HAS_LIGHT,
    CMD_FLAG_HAS_SCALE,
    CMD_FLAG_HAS_X,
    CMD_FLAG_HAS_Y,
    CMD_FLAG_HAS_YAW,
    CMD_FLAG_HAS_Z,
    CMD_FLAG_NON_UNIFORM_SCALE,
    CMD_FOCUS_SELECTED,
    CMD_GROUP,
    CMD_LOAD_SCENE,
    CMD_NEW_SCENE,
    CMD_NONE,
    CMD_OPEN_PROJECT,
    CMD_PLAY_STEP,
    CMD_PLAY_STOP,
    CMD_PLAY_TOGGLE,
    CMD_REDO,
    CMD_REPARENT,
    CMD_RESET_PROPERTIES,
    CMD_SAVE_SCENE,
    CMD_SET_ANIM,
    CMD_SET_CAMERA,
    CMD_SET_COLOR,
    CMD_SET_FIELD_F32,
    CMD_SET_INSPECTOR_SECTION,
    CMD_SET_LIGHT_FLAG,
    CMD_SET_MATERIAL_PREVIEW,
    CMD_SET_SCENE_CHOICE,
    CMD_SET_SCENE_ICONS,
    CMD_SET_SELECTION,
    CMD_SET_SIRIUS_GI,
    CMD_SET_THEME,
    CMD_SET_ROTATION,
    CMD_SET_TRANSFORM,
    CMD_SET_VIEW_MODE,
    CMD_SET_VISIBILITY,
    CMD_SPAWN,
    CMD_SPAWN_CHILD,
    CMD_SPAWN_PRIMITIVE,
    CMD_SRC_AGENT,
    CMD_SRC_HUMAN,
    CMD_SRC_TEST,
    CMD_TOGGLE_DATA,
    CMD_TOGGLE_VELOCITY,
    CMD_UNDO,
    CMD_UNGROUP,
    CommandResult,
    EditorCommand,
    cmd_is_scene_mutation,
)
from workbench.commands_media import dispatch_media_command
from workbench.commands_scene import dispatch_scene_command
from workbench.mesh_edits import CMD_REPLACE_MESH
from workbench.play_session import (
    build_mscene_camera,
    document_dirty,
    open_project,
    pie_enter,
    pie_stop,
    pie_toggle_pause,
    restore_scene_camera,
    scene_create_empty,
    scene_load_default,
    scene_save_default,
)
from workbench.state import (
    EDITOR_MODE_EDIT,
    EDITOR_MODE_PAUSED,
    LOG_WARN,
    EditorWorldState,
    editor_set_status,
)
from workbench.undo import (
    checkpoint_restore_by_id,
    checkpoint_save_named,
    checkpoint_save_pre_agent,
    record_edit,
    undo_apply_redo,
    undo_apply_undo,
    undo_is_top_agent,
)


enum SessionCommand(TrivialRegisterPassable, Equatable):
    """History, checkpoint, Play and document commands, handled by the router itself."""

    case undo
    case redo
    case checkpoint_save
    case checkpoint_restore
    case play_toggle
    case play_stop
    case play_step
    case new_scene
    case save_scene
    case open_project
    case load_scene

    @staticmethod
    def from_kind(kind: UInt16) -> Optional[Self]:
        if kind == CMD_UNDO: return SessionCommand.undo
        if kind == CMD_REDO: return SessionCommand.redo
        if kind == CMD_CHECKPOINT_SAVE: return SessionCommand.checkpoint_save
        if kind == CMD_CHECKPOINT_RESTORE: return SessionCommand.checkpoint_restore
        if kind == CMD_PLAY_TOGGLE: return SessionCommand.play_toggle
        if kind == CMD_PLAY_STOP: return SessionCommand.play_stop
        if kind == CMD_PLAY_STEP: return SessionCommand.play_step
        if kind == CMD_NEW_SCENE: return SessionCommand.new_scene
        if kind == CMD_SAVE_SCENE: return SessionCommand.save_scene
        if kind == CMD_OPEN_PROJECT: return SessionCommand.open_project
        if kind == CMD_LOAD_SCENE: return SessionCommand.load_scene
        return None


def _swap_open_document(mut state: EditorWorldState, mut frame: FrameState, i: Int):
    # Cross the boundary only after the world restore succeeds. Ordinary edits
    # keep the current destination, including a later Save As.
    var action = state.undo.entries[i].action
    if action == CMD_LOAD_SCENE or action == CMD_NEW_SCENE:
        var previous = state.undo.entries[i].other_document
        state.undo.entries[i].other_document = state.document
        var camera = state.undo.entries[i].other_camera
        state.undo.entries[i].other_camera = build_mscene_camera(state)
        restore_scene_camera(state, camera)
        state.document = previous
        frame.sirius_guiding_enabled = previous.guiding


def editor_dispatch_command(
    mut state: EditorWorldState,
    mut frame: FrameState,
    cmd: EditorCommand,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> CommandResult:
    """
    Single Authoritative Bilingual Command Chokepoint:
    1. Enforces real writes_locked kill-switch & PIE guard for Agent commands.
    2. Sanitizes all numeric inputs against NaN/Inf/degenerate scales.
    3. Captures un-evictable Slot 0 ('auto:pre-agent') RAM checkpoint before agent mutation bursts.
    4. Executes mutation once, records atomic Undo (with merge-key coalescing), marks layout dirty.
    """
    comptime assert size_of[EditorCommand]() == 64, "EditorCommand must be 64 bytes (1 cache line)"
    # Animation tools edit the entity in Edit and only preview during playback.
    var is_mut = cmd_is_scene_mutation(cmd.kind) or (cmd.kind == CMD_SET_ANIM and state.mode == EDITOR_MODE_EDIT)

    # 1. Agent kill-switch & PIE guard
    if cmd.source == CMD_SRC_AGENT:
        if state.ai.writes_locked != 0 and (
            is_mut or cmd.kind == CMD_SET_THEME or cmd.kind == CMD_SET_SCENE_ICONS
            or cmd.kind == CMD_SET_MATERIAL_PREVIEW or cmd.kind == CMD_SET_INSPECTOR_SECTION
            or cmd.kind == CMD_SET_CAMERA or cmd.kind == CMD_SET_VIEW_MODE or cmd.kind == CMD_SET_ANIM
            or cmd.kind == CMD_PLAY_TOGGLE or cmd.kind == CMD_PLAY_STEP
        ):
            return CommandResult.fail(CMD_ERR_WRITES_LOCKED)
        if state.mode != EDITOR_MODE_EDIT and is_mut and cmd.kind != CMD_PLAY_TOGGLE and cmd.kind != CMD_PLAY_STOP:
            return CommandResult.fail(CMD_ERR_PIE_ACTIVE)
    if state.mode != EDITOR_MODE_EDIT and (
        cmd.kind == CMD_SAVE_SCENE or cmd.kind == CMD_LOAD_SCENE
        or cmd.kind == CMD_NEW_SCENE or cmd.kind == CMD_OPEN_PROJECT
    ):
        editor_set_status(state, "Stop playback first", LOG_WARN)
        return CommandResult.fail(CMD_ERR_PIE_ACTIVE)

    if cmd.kind == CMD_NEW_SCENE or cmd.kind == CMD_OPEN_PROJECT:
        guard state.file_mode == 0 and state.gizmo_drag_axis == 0 and state.asset_drag_active == 0 else:
            return CommandResult.fail()
    # Load is not held back by file_mode: the Open dialog dispatches it while still open.
    if cmd.kind == CMD_NEW_SCENE or cmd.kind == CMD_OPEN_PROJECT or cmd.kind == CMD_LOAD_SCENE:
        if document_dirty(state):
            editor_set_status(state, "Save changes before changing documents", LOG_WARN)
            return CommandResult.fail(CMD_ERR_UNSAVED)

    state.undo.active_source = cmd.source
    state.checkpoints.active_document = state.document.identity
    if cmd.source == CMD_SRC_AGENT:
        # A pre-agent checkpoint of another document cannot protect this one.
        var stale = state.checkpoints.slots[0].document != state.document.identity
        if is_mut and cmd.kind != CMD_CHECKPOINT_RESTORE and cmd.kind != CMD_UNDO and (state.ai.agent_burst_armed != 0 or stale):
            guard checkpoint_save_pre_agent(
                state.checkpoints, state.ecs, state.selected_entity_id, state.view_mode, state.now_s, alloc_fn, free_fn
            ) != 0 else:
                editor_set_status(state, "Edit blocked. Could not capture a recovery checkpoint", LOG_WARN)
                return CommandResult.fail()
            state.ai.agent_burst_armed = 0
    elif cmd.source == CMD_SRC_HUMAN and is_mut:
        state.ai.agent_burst_armed = 1

    var eid = cmd.entity_id if cmd.entity_id != INVALID_ENTITY else state.selected_entity_id

    # 2. Scene mutations & media/UI/camera/audio/animation routers
    var scene_res = dispatch_scene_command(state, eid, cmd, alloc_fn, free_fn)
    if scene_res:
        var out_scene = scene_res.value()
        if out_scene.ok:
            state.editor_ids.reconcile(state.ecs)
        return out_scene
    var media_res = dispatch_media_command(state, frame, eid, cmd, alloc_fn, free_fn)
    if media_res:
        var out_media = media_res.value()
        if out_media.ok:
            state.editor_ids.reconcile(state.ecs)
        return out_media

    # 3. History, checkpoints, Play session, and document lifecycle
    var command = SessionCommand.from_kind(cmd.kind)
    guard command else:
        return CommandResult.fail(CMD_ERR_FAILED)
    match command.value():
        case SessionCommand.undo:
            if cmd.source == CMD_SRC_AGENT and not undo_is_top_agent(state.undo):
                editor_set_status(state, "Agent undo blocked: human edit protected", LOG_WARN)
                return CommandResult.fail(CMD_ERR_WRITES_LOCKED)
            var before = Int(state.undo.cursor)
            if state.mode == EDITOR_MODE_EDIT and undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn):
                if before != Int(state.undo.cursor):
                    _swap_open_document(state, frame, before)
                state.layout_dirty = 1
                state.tree_selection.clear()
                state.editor_ids.reconcile(state.ecs)
                editor_set_status(state, "Undo")
                return CommandResult.success(state.selected_entity_id)
            return CommandResult.fail(CMD_ERR_FAILED)
        case SessionCommand.redo:
            if state.mode == EDITOR_MODE_EDIT and undo_apply_redo(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn):
                _swap_open_document(state, frame, Int(state.undo.cursor))
                state.layout_dirty = 1
                state.tree_selection.clear()
                state.editor_ids.reconcile(state.ecs)
                editor_set_status(state, "Redo")
                return CommandResult.success(state.selected_entity_id)
            return CommandResult.fail(CMD_ERR_FAILED)
        case SessionCommand.checkpoint_save:
            var tlen = min(Int(cmd.tag_len), 8)
            var tbuf = cmd.tag
            var cid = checkpoint_save_named(
                state.checkpoints, state.ecs, state.selected_entity_id, state.view_mode, state.now_s,
                Pointer(to=tbuf).unsafe_bitcast[UInt8]().as_unsafe_any_origin(), tlen,
                alloc_fn, free_fn,
            )
            guard cid != 0 else:
                return CommandResult.fail(CMD_ERR_FAILED)
            state.layout_dirty = 1
            editor_set_status(state, "Saved RAM checkpoint")
            return CommandResult.success(state.selected_entity_id, cid)
        case SessionCommand.checkpoint_restore:
            guard state.mode == EDITOR_MODE_EDIT else:
                return CommandResult.fail(CMD_ERR_PIE_ACTIVE)
            if cmd.source == CMD_SRC_AGENT and cmd.arg0 == 0 and state.undo.human_edit_after_agent:
                editor_set_status(state, "Agent checkpoint restore blocked: later human edit protected", LOG_WARN)
                return CommandResult.fail(CMD_ERR_WRITES_LOCKED)
            guard checkpoint_restore_by_id(state.checkpoints, cmd.arg0, state.ecs, state.selected_entity_id, state.view_mode, alloc_fn, free_fn) else:
                editor_set_status(state, "Checkpoint is unavailable for this scene", LOG_WARN)
                return CommandResult.fail(CMD_ERR_FAILED)
            guard record_edit(state, state.selected_entity_id, alloc_fn, free_fn, 0, cmd.kind) else:
                return CommandResult.fail(CMD_ERR_HISTORY)
            state.ai.agent_burst_armed = 1
            state.layout_dirty = 1
            state.editor_ids.reconcile(state.ecs)
            editor_set_status(state, "Restored pre-agent checkpoint" if cmd.arg0 == 0 else "Restored RAM checkpoint")
            return CommandResult.success(state.selected_entity_id, cmd.arg0)
        case SessionCommand.play_toggle:
            if state.mode == EDITOR_MODE_EDIT:
                guard pie_enter(state, alloc_fn, free_fn) else:
                    return CommandResult.fail()
            else:
                pie_toggle_pause(state)
            return CommandResult.success()
        case SessionCommand.play_stop:
            guard pie_stop(state, alloc_fn, free_fn) else:
                return CommandResult.fail()
            state.editor_ids.reconcile(state.ecs)
            return CommandResult.success()
        case SessionCommand.play_step:
            guard state.mode == EDITOR_MODE_PAUSED else:
                return CommandResult.fail(CMD_ERR_FAILED)
            state.pie_step_once = True
            state.layout_dirty = 1
            return CommandResult.success()
        case SessionCommand.new_scene:
            guard scene_create_empty(state, frame, cmd.kind, alloc_fn, free_fn) else:
                editor_set_status(state, "New scene failed. Current scene kept", LOG_WARN)
                return CommandResult.fail()
            state.editor_ids.reconcile(state.ecs)
            return CommandResult.success(state.selected_entity_id)
        case SessionCommand.save_scene:
            var rc = scene_save_default(
                state, frame, alloc_fn, free_fn,
                (cmd.flags & CMD_FLAG_CREATE_ONLY) != 0, (cmd.flags & CMD_FLAG_REPLACE) != 0,
            )
            if rc == VFS_ERR_DUPLICATE:
                return CommandResult.fail(CMD_ERR_FILE_EXISTS)
            if rc == VFS_OK:
                state.layout_dirty = 1
            return CommandResult.success() if rc == VFS_OK else CommandResult.fail()
        case SessionCommand.open_project:
            if open_project(state, frame, Int(cmd.arg0), alloc_fn, free_fn):
                return CommandResult.success(state.selected_entity_id)
            return CommandResult.fail(CMD_ERR_FAILED)
        case SessionCommand.load_scene:
            var loaded = scene_load_default(state, frame, alloc_fn, free_fn) == VFS_OK
            if loaded:
                state.editor_ids.reconcile(state.ecs)
                state.layout_dirty = 1
            return CommandResult.success() if loaded else CommandResult.fail(CMD_ERR_FAILED)
