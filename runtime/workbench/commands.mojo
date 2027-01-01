"""Single Authoritative Bilingual Human + Agent Command Bus router."""

from std.sys import size_of
from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs.archetype import INVALID_ENTITY
from ecs.registry import COMP_FLAG_FOREIGN, MAX_COMPONENTS
from ecs.world_storage import ecs_component_rows
from sim_runtime import TapeMode, sim_unbind_project_components
from vfs.vfs import VFS_ERR_DUPLICATE, VFS_OK
from workbench.command_types import (
    CMD_ALIGN,
    CMD_ANIM_CUE,
    CMD_ATTACH_SCENE_COMP,
    CMD_AUDIO_BAKE_FDTD,
    CMD_AUDIO_IMPACT,
    CMD_BIND_ROLE,
    CMD_CHECKPOINT_RESTORE,
    CMD_CHECKPOINT_SAVE,
    CMD_CYCLE_MATERIAL,
    CMD_DELETE,
    CMD_DISTRIBUTE,
    CMD_DUPLICATE,
    CMD_ERR_FAILED,
    CMD_ERR_FILE_EXISTS,
    CMD_ERR_HISTORY,
    CMD_ERR_INVALID_ENTITY,
    CMD_ERR_NON_FINITE,
    CMD_ERR_NONE,
    CMD_ERR_NOT_PLAYING,
    CMD_ERR_PIE_ACTIVE,
    CMD_ERR_SCENE_NAME,
    CMD_ERR_TAPE_ACTIVE,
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
    CMD_IMPORT_GLB,
    CMD_NEW_SCENE,
    CMD_NONE,
    CMD_OPEN_PROJECT,
    CMD_PLAY_RECORD, CMD_PLAY_REPLAY,
    CMD_PLAY_STEP,
    CMD_PLAY_STOP,
    CMD_PLAY_TOGGLE,
    CMD_REDO,
    CMD_REMOVE_COMPONENT,
    CMD_REPARENT,
    CMD_REPLACE_MESH,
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
    CMD_UNBIND_ROLE,
    CMD_UNDO,
    CMD_UNGROUP,
    CommandResult,
    EditorCommand,
    cmd_is_scene_mutation,
)
from workbench.commands_media import dispatch_media_command
from workbench.commands_scene import dispatch_scene_command
from workbench.glb_import import import_glb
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
    start_tape,
)
from workbench.recovery import recovery_tick
from workbench.state import (
    EDITOR_MODE_EDIT,
    EDITOR_MODE_PLAY,
    LOG_ERR,
    LOG_WARN,
    EditorWorldState,
    editor_set_status,
)
from workbench.state_fmt import LabelText, text_ptr, text_span
from workbench.undo import (
    checkpoint_restore_by_id,
    checkpoint_save_named,
    checkpoint_save_pre_agent,
    record_edit,
    undo_apply_redo,
    undo_apply_undo,
    undo_is_top_agent,
)


def _step_history(mut state: EditorWorldState, redo: Bool, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    """Undo or Redo. Into another project, only its own types take the components of the step, as in `open_project`."""
    var i = Int(state.undo.cursor) + Int(redo); var crosses = False
    if 0 <= i < Int(state.undo.count) and not state.undo.failed:
        var step = state.undo.entries[i]
        crosses = (step.action == CMD_LOAD_SCENE or step.action == CMD_NEW_SCENE) and (
            text_span(step.other_document.project.root) != text_span(state.document.project.root)
        )
    var flags = Array[UInt8, MAX_COMPONENTS](fill=0)
    for cid in range(MAX_COMPONENTS): flags[cid] = state.ecs.raw().comp_descs()[unsafe_offset=cid].flags
    if crosses: sim_unbind_project_components(state.ecs, closed=True)
    var ok: Bool
    if redo: ok = undo_apply_redo(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn)
    else: ok = undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn)
    for cid in range(8, MAX_COMPONENTS if crosses else 8):
        ref desc = state.ecs.raw_mut().comp_descs()[unsafe_offset=cid]
        if not ok: desc.flags = flags[cid]
        elif ecs_component_rows(state.ecs.raw(), cid) != 0: desc.flags &= ~COMP_FLAG_FOREIGN
    return ok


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
    # Animation tools edit the entity in Edit; add_cue is always a mutation so agents get PIE rejection.
    var is_mut = cmd_is_scene_mutation(cmd.kind) or cmd.kind == CMD_ANIM_CUE or (
        state.mode == EDITOR_MODE_EDIT and cmd.kind == CMD_SET_ANIM
    )

    # 1. Agent kill-switch & PIE guard
    if cmd.source == CMD_SRC_AGENT:
        if state.ai.writes_locked != 0 and (
            is_mut or cmd.kind == CMD_SET_THEME or cmd.kind == CMD_SET_SCENE_ICONS
            or cmd.kind == CMD_SET_MATERIAL_PREVIEW or cmd.kind == CMD_SET_INSPECTOR_SECTION
            or cmd.kind == CMD_SET_CAMERA or cmd.kind == CMD_SET_VIEW_MODE or cmd.kind == CMD_SET_ANIM or cmd.kind == CMD_ANIM_CUE
            or cmd.kind == CMD_PLAY_TOGGLE or cmd.kind == CMD_PLAY_STEP
            or cmd.kind == CMD_PLAY_RECORD or cmd.kind == CMD_PLAY_REPLAY
        ):
            return CommandResult.fail(CMD_ERR_WRITES_LOCKED)
        if state.mode != EDITOR_MODE_EDIT and is_mut and cmd.kind != CMD_PLAY_TOGGLE and cmd.kind != CMD_PLAY_STOP:
            return CommandResult.fail(CMD_ERR_PIE_ACTIVE)
    if state.mode != EDITOR_MODE_EDIT and (
        cmd.kind == CMD_SAVE_SCENE or cmd.kind == CMD_LOAD_SCENE
        or cmd.kind == CMD_NEW_SCENE or cmd.kind == CMD_OPEN_PROJECT or cmd.kind == CMD_IMPORT_GLB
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
    if cmd.kind == CMD_UNDO:
        if cmd.source == CMD_SRC_AGENT and not undo_is_top_agent(state.undo):
            editor_set_status(state, "Agent undo blocked: human edit protected", LOG_WARN)
            return CommandResult.fail(CMD_ERR_WRITES_LOCKED)
        var before = Int(state.undo.cursor)
        if state.mode == EDITOR_MODE_EDIT and _step_history(state, False, alloc_fn, free_fn):
            if before != Int(state.undo.cursor):
                _swap_open_document(state, frame, before)
            state.layout_dirty = 1
            state.tree_selection.clear()
            state.editor_ids.reconcile(state.ecs)
            editor_set_status(state, "Undo")
            return CommandResult.success(state.selected_entity_id)
        return CommandResult.fail(CMD_ERR_FAILED)

    if cmd.kind == CMD_REDO:
        if state.mode == EDITOR_MODE_EDIT and _step_history(state, True, alloc_fn, free_fn):
            _swap_open_document(state, frame, Int(state.undo.cursor))
            state.layout_dirty = 1
            state.tree_selection.clear()
            state.editor_ids.reconcile(state.ecs)
            editor_set_status(state, "Redo")
            return CommandResult.success(state.selected_entity_id)
        return CommandResult.fail(CMD_ERR_FAILED)

    if cmd.kind == CMD_CHECKPOINT_SAVE:
        var tlen = min(Int(cmd.tag_len), 8)
        var tbuf = cmd.tag
        var cid = checkpoint_save_named(
            state.checkpoints, state.ecs, state.selected_entity_id, state.view_mode, state.now_s,
            text_ptr(tbuf), tlen,
            alloc_fn, free_fn,
        )
        guard cid != 0 else:
            return CommandResult.fail(CMD_ERR_FAILED)
        state.layout_dirty = 1
        editor_set_status(state, "Saved RAM checkpoint")
        return CommandResult.success(state.selected_entity_id, cid)

    if cmd.kind == CMD_CHECKPOINT_RESTORE:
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

    if cmd.kind == CMD_PLAY_TOGGLE:
        if state.mode == EDITOR_MODE_EDIT:
            _ = recovery_tick(state, frame, alloc_fn, free_fn, force=True)  # A project system can crash the editor.
            guard pie_enter(state, alloc_fn, free_fn, frame.render_table()) else:
                return CommandResult.fail()
            if cmd.arg0 != 0:
                pie_toggle_pause(state)
        elif cmd.arg0 == 0 or state.mode == EDITOR_MODE_PLAY:
            pie_toggle_pause(state)
        return CommandResult.success()

    if cmd.kind == CMD_PLAY_RECORD or cmd.kind == CMD_PLAY_REPLAY:
        guard state.mode == EDITOR_MODE_EDIT else:
            return CommandResult.fail(CMD_ERR_PIE_ACTIVE)
        _ = recovery_tick(state, frame, alloc_fn, free_fn, force=True)
        var problem = start_tape(state, frame, cmd.kind == CMD_PLAY_REPLAY, cmd.arg1 != 0, alloc_fn, free_fn)
        if problem:
            editor_set_status(state, problem, LOG_ERR)
            return CommandResult.fail(reason=problem)
        if cmd.arg0 != 0: pie_toggle_pause(state)
        return CommandResult.success()

    if cmd.kind == CMD_PLAY_STOP:
        var recording = state.tape.mode == TapeMode.recording
        guard pie_stop(state, frame, alloc_fn, free_fn) else:
            return CommandResult.fail()
        state.editor_ids.reconcile(state.ecs)
        var stopped = CommandResult.success()
        if recording and state.tape.mode != TapeMode.recorded: stopped.reason = "The recording was not written"
        return stopped

    if cmd.kind == CMD_PLAY_STEP:
        guard state.mode != EDITOR_MODE_EDIT else:
            return CommandResult.fail(CMD_ERR_NOT_PLAYING)
        guard not state.tape.active() else:  # A step holds keys without an event that a tape could keep.
            editor_set_status(state, "No single steps during a recording or a replay", LOG_WARN)
            return CommandResult.fail(CMD_ERR_TAPE_ACTIVE)
        state.pie_steps = max(cmd.arg0, UInt32(1))
        state.pie_step_mods = UInt32(cmd.flags)
        state.pie_step_keys = Array[UInt64, 4](fill=0)
        for i in range(Int(cmd.tag_len)):
            state.pie_step_keys[Int(cmd.tag[i] >> 6)] |= UInt64(1) << UInt64(cmd.tag[i] & 63)
        state.layout_dirty = 1
        return CommandResult.success()

    if cmd.kind == CMD_NEW_SCENE:
        guard scene_create_empty(state, frame, cmd.kind, alloc_fn, free_fn) else:
            editor_set_status(state, "New scene failed. Current scene kept", LOG_WARN)
            return CommandResult.fail()
        state.editor_ids.reconcile(state.ecs)
        return CommandResult.success(state.selected_entity_id)

    if cmd.kind == CMD_SAVE_SCENE:
        var rc = scene_save_default(
            state, frame, alloc_fn, free_fn,
            (cmd.flags & CMD_FLAG_CREATE_ONLY) != 0, (cmd.flags & CMD_FLAG_REPLACE) != 0,
        )
        if rc == VFS_ERR_DUPLICATE:
            return CommandResult.fail(CMD_ERR_FILE_EXISTS)
        if rc == VFS_OK:
            state.layout_dirty = 1
        return CommandResult.success() if rc == VFS_OK else CommandResult.fail()

    if cmd.kind == CMD_IMPORT_GLB:
        return import_glb(state, frame, alloc_fn, free_fn)

    if cmd.kind == CMD_OPEN_PROJECT:
        if open_project(state, frame, Int(cmd.arg0), alloc_fn, free_fn):
            return CommandResult.success(state.selected_entity_id)
        return CommandResult.fail(CMD_ERR_FAILED)

    if cmd.kind == CMD_LOAD_SCENE:
        var loaded = scene_load_default(state, frame, alloc_fn, free_fn) == VFS_OK
        if loaded:
            state.editor_ids.reconcile(state.ecs)
            state.layout_dirty = 1
        return CommandResult.success() if loaded else CommandResult.fail(CMD_ERR_FAILED)

    return CommandResult.fail(CMD_ERR_FAILED)


def dispatch_tape_command(
    mut state: EditorWorldState, mut frame: FrameState, cmd: EditorCommand, name: Span[UInt8, _], alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> CommandResult:
    """CMD_PLAY_RECORD or CMD_PLAY_REPLAY with the file `name`.mlrp. If it is refused, `tape_file` stays that of the last
    tape."""
    var last = LabelText[40]()
    last.text(state.tape_file.span())
    state.tape_file = LabelText[40]()
    state.tape_file.text(name); state.tape_file.text(".mlrp")
    var res = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
    if not res.ok: state.tape_file = last^
    return res
