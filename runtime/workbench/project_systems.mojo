"""Run an explicitly selected project's module on the disposable Play world."""

from std.bit import count_trailing_zeros
from abi.host import (
    FRAME_FLAG_POINTER_CAPTURE, AllocPagesFn, DispatchJobsFn, FrameState, FreePagesFn,
)
from input import INPUT_EVENT_KEY, INPUT_EVENT_KEY_UP, RawInputEvent
from hud_overlay import hud_draw_viewport
from renderer.planner import SceneView
from scene.scene_camera import scene_active_camera
from scene.scene_state import scene_set_sim_running, scene_sim_running, scene_state_get
from sim_runtime import (
    FIXED_DT, HudFrame, ProjectIo, SimHost, SystemsTick, TapeMode, sim_clips_overflowed, sim_drop_closed_systems, sim_hud, sim_joints_refused,
    LogText, sim_crossed_cues_overflowed, sim_misread_note, sim_motions_overflowed, sim_save_requested, sim_scene_requested,
    WORLD_FULL, sim_settings_note, sim_state_refused, sim_step_frame, sim_take_quit_request, sim_world_full, sim_write_save,
)
from ui.ui import UI_BTN_LEFT, UiRect
from workbench.commands import CMD_OPEN_PROJECT, CMD_PLAY_STOP, CMD_SRC_HUMAN, EditorCommand, editor_dispatch_command
from workbench.state import (
    EDITOR_MODE_EDIT, EDITOR_MODE_PAUSED, EDITOR_MODE_PLAY, VIEW_MODE_3D, EditorWorldState, LOG_ERR, LOG_TEXT_CAP, LOG_WARN, LogLine,
    ViewportDrag, append_log_line, editor_set_status,
)
from workbench.play_session import drop_play_keys, end_tape, log_kept, pie_enter_scene
from workbench.project import _launched_root, _project_service, launched_project_io


def sync_project(mut state: EditorWorldState, mut frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn):
    var launched = _project_service(frame)
    if not launched:
        return
    var service = launched.value()
    if frame.frame_index == 0:
        var root = _launched_root(service)
        var cmd = EditorCommand.make(CMD_OPEN_PROJECT, CMD_SRC_HUMAN)
        while cmd.arg0 <= 240 and root[unsafe_offset=Int(cmd.arg0)] != 0:
            state.project_request[Int(cmd.arg0)] = root[unsafe_offset=Int(cmd.arg0)]
            cmd.arg0 += 1
        if not editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn).ok:
            return
    if state.systems_generation == service.generation:
        return
    state.systems_generation = service.generation
    state.clock.refused = False
    state.layout_dirty = 1
    if service.status == 0:
        editor_set_status(state, "Project systems loaded")
    else:
        if service.status == -1:
            editor_set_status(state, "Project compilation failed", LOG_ERR)
            var n = 0
            while n < LOG_TEXT_CAP and service.message[n] != 0: n += 1
            if n > 0:
                var line = LogLine.empty()
                line.text = service.message
                line.length = UInt8(n)
                append_log_line(state, LOG_ERR, line)
        else:
            editor_set_status(state, "Could not load project systems", LOG_ERR)
        if service.tick != 0:
            editor_set_status(state, "Keeping previous project systems", LOG_ERR)


def current_project_io(state: EditorWorldState, frame: FrameState) -> Optional[ProjectIo]:
    """The module belongs only to the project selected when launching Workbench."""
    return launched_project_io(state.document.project, frame)


def systems_status(state: EditorWorldState, frame: FrameState) -> Tuple[StaticString, Int]:
    """Status of the project systems, shared by the title bar and `play_state`, and its severity: 0 none loaded, 1 current
    build, 2 last good build, 3 failed."""
    var io = current_project_io(state, frame)
    if not io or (io.value().tick == 0 and io.value().status == 0):
        return (StaticString("Data only"), 0)
    if io.value().status == 1:
        return (StaticString("Compiling systems"), 0)
    if io.value().tick == 0 or state.clock.refused:
        return (StaticString("Systems failed"), 3)
    if io.value().status != 0:
        return (StaticString("Last good build"), 2)
    return (StaticString("Systems active") if state.mode == EDITOR_MODE_PLAY else StaticString("Systems ready"), 1)


def project_has_keys(state: EditorWorldState, frame: FrameState) -> Bool:
    """Whether project systems are playing. The editor then keeps only F1, F5, F11, Escape and its Ctrl shortcuts."""
    var matched = current_project_io(state, frame)
    return state.mode == EDITOR_MODE_PLAY and Bool(matched) and matched.value().tick != 0


def play_view(state: EditorWorldState) -> SceneView:
    if state.mode == EDITOR_MODE_EDIT:
        return SceneView.editor
    return SceneView.game if state.mode == EDITOR_MODE_PLAY else SceneView.paused


def game_takes_pointer(mut state: EditorWorldState, mut frame: FrameState, vp: UiRect, modal: Bool) -> Bool:
    """Whether the pointer is for the game and not for the navigation of the editor.

    It is while a `SceneCamera` draws the view, and while the game holds the pointer. A click on the viewport captures it
    for a project that asked, and a menu, Pause and Stop release it.
    """
    var asked = scene_state_get(state.ecs).capture_pointer != 0
    # A new scene asks in its first tick.
    if modal or state.mode != EDITOR_MODE_PLAY or (not asked and not state.clock.awaiting_first_tick):
        state.pointer_held = False
    elif (
        asked and not state.pointer_held and state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT) and not state.ui_ctx.input.hover_consumed
        and vp.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y)
    ):
        state.pointer_held = True
        editor_set_status(state, "The game has the pointer. Escape releases it")
    if state.pointer_held:
        frame.frame_flags |= FRAME_FLAG_POINTER_CAPTURE
        state.ui_ctx.input.hover_consumed = True
    else:
        frame.frame_flags &= ~FRAME_FLAG_POINTER_CAPTURE
    var camera_draws = state.view_mode == VIEW_MODE_3D and state.mode == EDITOR_MODE_PLAY and scene_active_camera(state.ecs)
    if not state.pointer_held and not camera_draws:
        return False
    state.vp_drag_mode = ViewportDrag.none
    state.cam_anim_active = 0
    return True


def drop_closed_systems(mut state: EditorWorldState, frame: FrameState):
    """Before `sync_project`, which takes note of the new generation. The world of Edit never ran a project."""
    var launched = _project_service(frame)
    if launched:
        sim_drop_closed_systems(state.ecs, launched.value(), state.systems_generation)


def _hold_step_keys(mut state: EditorWorldState):
    """Presses and releases the keys that a step changes, as events that a recording keeps. Presses go first, so that an
    action with two keys stays down from one to the other."""
    state.clock.open_input(state.play_keys, state.pie_step_mods)
    # A step holds up to 8 keys, and the one before it as many.
    var events = Array[RawInputEvent, 16](fill=RawInputEvent(INPUT_EVENT_KEY, 0, 0.0, 0.0))
    var count = 0
    for kind in [INPUT_EVENT_KEY, INPUT_EVENT_KEY_UP]:
        for word in range(4):
            var was = state.play_keys.keys_down[word]; var now = state.pie_step_keys[word]
            var changed = now & ~was if kind == INPUT_EVENT_KEY else was & ~now
            while changed != 0:
                events[count] = RawInputEvent(kind, UInt32(word * 64) + UInt32(count_trailing_zeros(changed)), 0.0, 0.0)
                count += 1
                changed &= changed - 1
    state.tape.ingest(state.play_keys, state.pie_step_mods, events.unsafe_ptr(), count)


def play_frame(mut state: EditorWorldState, frame: FrameState, dispatch_jobs: Optional[DispatchJobsFn] = None):
    """Runs the ticks of a frame of Play, or exactly one while steps are left, also when paused."""
    # A key held by consecutive steps stays down in the paused frames between them.
    if state.mode == EDITOR_MODE_EDIT or (state.mode == EDITOR_MODE_PAUSED and state.pie_steps == 0 and state.pie_step_has_keys):
        return
    var full = state.tape.mode == TapeMode.recording and not state.tape.make_room(state.ecs._alloc, state.ecs._free)
    if state.tape.over(): state.pie_steps = 0  # Without the tape they would play on.
    if full or state.tape.over(): end_tape(state, frame)
    var stepping = state.pie_steps != 0
    var replaying = state.tape.mode == TapeMode.replaying
    if state.tape.active() and state.mode == EDITOR_MODE_PAUSED and not stepping:  # The tape only has the input of ticks.
        drop_play_keys(state)
        state.clock.debt = 0.0
        return
    if replaying: scene_set_sim_running(state.ecs, 1)  # A game that stopped itself goes on where the recording did.
    if not replaying and stepping != state.pie_step_has_keys:  # Input switches between the user and a step.
        state.pie_step_has_keys = stepping
        drop_play_keys(state)
    var single = state.mode == EDITOR_MODE_PAUSED and stepping
    if stepping:
        state.pie_steps -= 1
        state.clock.debt = 0.0
    if replaying:
        pass  # The tape gives each tick its input.
    elif stepping:
        _hold_step_keys(state)
    elif state.ui_ctx.input.keyboard_consumed or state.vp_drag_mode != ViewportDrag.none:
        drop_play_keys(state)
    else:
        state.clock.open_input(state.play_keys, frame.key_modifiers)
        var events = frame.input_events()
        state.tape.ingest(
            state.play_keys, frame.key_modifiers, events.unsafe_ptr().unsafe_bitcast[RawInputEvent](), min(len(events), 64),
        )
    if single: scene_set_sim_running(state.ecs, 1)
    var game = SimHost(
        None, None, state.pie_snapshot_ptr, state.pie_snapshot_cap, state.hud_buffer, frame.vp_w, frame.vp_h,
        frame.vp_x, frame.vp_y, state.pointer_held or not state.ui_ctx.input.hover_consumed,
        state.materials.published, state.meshes.builtin_pool, state.document.animate_demo, dispatch_jobs,
    )
    var service = current_project_io(state, frame)
    if service and service.value().tick != 0:
        game.service = service.value()
        game.root = _launched_root(service.value()).unsafe_origin_cast[ImmUntrackedOrigin]()
    var refused = state.clock.refused
    var ticks = sim_step_frame(
        state.ecs, state.physics, state.audio, state.skin, state.play_keys, state.clock, state.tape, frame, game,
        FIXED_DT if stepping else frame.dt_seconds,
    )
    if single: scene_set_sim_running(state.ecs, 0)
    if ticks == 0: return
    if sim_joints_refused(state.ecs):
        editor_set_status(state, "A Joint was not applied: a value is out of range or memory ran out", LOG_ERR)
    if sim_state_refused(state.ecs):
        editor_set_status(state, "No room for a resource: out of memory, or over 64 types", LOG_ERR)
    if sim_world_full(state.ecs, state.clock): editor_set_status(state, WORLD_FULL, LOG_ERR)
    if not game.service: return
    var misread = sim_misread_note(state.ecs)
    if misread: editor_set_status(state, misread, LOG_WARN)
    var settings_note = sim_settings_note(state.ecs)
    if settings_note: editor_set_status(state, settings_note, LOG_WARN)
    # It refuses every tick. One line per tick would push all others out of the console.
    if state.clock.refused and not refused:
        editor_set_status(state, "Incompatible project module", LOG_ERR)
    if not state.clock.refused: log_kept(state, False)
    for i in range(state.clock.failed_clip_count):
        var path = state.clock.failed_clips[i].copy()
        editor_set_status(state, path.view(), LOG_ERR)
        editor_set_status(state, "Cannot load this clip: missing, too large or not a PCM16 or Float32 WAV", LOG_ERR)
    state.clock.failed_clip_count = 0
    if sim_clips_overflowed(state.ecs):
        editor_set_status(state, "Too many clips. Limits: 32 requests per tick, 32 voices, 64 files", LOG_ERR)
    if sim_motions_overflowed(state.ecs):
        editor_set_status(state, "Too many body motions in one tick. The rest were dropped", LOG_ERR)
    if sim_crossed_cues_overflowed(state.ecs):
        editor_set_status(state, "Over 256 custom cues in one tick. The rest were dropped", LOG_ERR)


def answer_project_requests(mut state: EditorWorldState, mut frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn):
    """After the ticks of a frame. A game that quits ends Play and leaves the editor open, once it is saved."""
    if sim_save_requested(state.ecs)[0] != 0:  # Only a tick of the open project asks for this or for another scene.
        var root = _launched_root(current_project_io(state, frame).value()); var note = LogText()
        if not sim_write_save(state.ecs, state.physics, state.skin, state.clock, frame, root, alloc_fn, free_fn, note):
            editor_set_status(state, note.view(), LOG_ERR)
    if sim_take_quit_request(state.ecs):
        _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_PLAY_STOP, CMD_SRC_HUMAN), alloc_fn, free_fn)
        state.pointer_held = False
        frame.frame_flags &= ~FRAME_FLAG_POINTER_CAPTURE
        state.pending_pick_click = 0  # A click on a button of the game selects nothing in the open scene.
    elif sim_scene_requested(state.ecs):
        pie_enter_scene(state, frame, _launched_root(current_project_io(state, frame).value()), alloc_fn, free_fn)


def draw_project_hud(mut state: EditorWorldState, vp: UiRect):
    """Shows the HUD of the last project tick in the viewport. Edit mode has none: Stop drops the world that held it."""
    var hud = sim_hud(state.ecs)
    if hud:
        var shown = HudFrame(state.ecs, hud.value()[], play_view(state), state.clock.blend, state.clock.alpha())
        hud_draw_viewport(shown.view(), vp, state.ui_ctx)
