"""Recovery copies beside each scene file, and the editor side of close negotiation."""

from abi.host import AllocPagesFn, FRAME_FLAG_CLOSE_APPROVED, FrameState, FreePagesFn, HostIoTable
from ui.ui import UiRect, ui_id, ui_label, ui_panel, ui_toggle_pill
from vfs.vfs import VFS_OK
from workbench.play_session import (
    build_mscene_camera, camera_changed, content_dirty, document_dirty, pie_stop, read_file_hash, scene_file,
    scene_load_mscene_path, scene_save_default, scene_save_mscene_path,
)
from workbench.state import EDITOR_MODE_EDIT, LOG_WARN, EditorWorldState, RecoverySession, editor_set_status
from workbench.state_fmt import LabelText, text_ptr
from workbench.undo import current_revision


comptime RETIRE_FAILED: StaticString = "Cannot delete the recovery copy"


enum CloseChoice(TrivialRegisterPassable, Equatable):
    """Answer to the native close prompt. `wait` means the prompt has no answer yet."""

    case wait
    case cancel
    case save
    case discard


def recovery_due(
    session: RecoverySession, state: EditorWorldState, now_s: Float64, idle: Bool = False, force: Bool = False,
) -> Bool:
    """`idle` skips the interval: the host may now sleep until the next input.
    `force` also skips the retry delay and the wait for an open dialog, drag or field: there may be no later chance."""
    return (
        not session.pending and state.mode == EDITOR_MODE_EDIT and content_dirty(state)
        and (current_revision(state.undo) != session.captured or state.document.flags() != session.captured_flags
             or camera_changed(state, session.captured_camera))
        and (force or (
            (idle or now_s >= session.next_attempt_s) and now_s >= session.retry_s
            and state.file_mode == 0 and state.gizmo_drag_axis == 0 and state.asset_drag_active == 0
            and state.ui_ctx.input.active_id == 0 and not state.ui_ctx.input.text_edit.active
        ))
    )


def recovery_save_if_due(
    mut session: RecoverySession, mut state: EditorWorldState, frame: FrameState, now_s: Float64,
    recovery_io: HostIoTable, path: Pointer[UInt8, ImmAnyOrigin],
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn, idle: Bool = False, force: Bool = False,
) -> Bool:
    if not recovery_due(session, state, now_s, idle, force):
        return False
    var io = recovery_io
    var local = frame
    local.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var success = scene_save_mscene_path(state, local, alloc_fn, free_fn, path, recovery=True) == VFS_OK
    _ = io.audio_table_ptr
    if not success:
        session.retry_s = now_s + 5
        editor_set_status(state, "Recovery copy failed. Retrying", LOG_WARN)
        return False
    _capture(session, state)
    session.next_attempt_s = now_s + 60
    editor_set_status(state, "Recovery copy saved. Scene still modified")
    return True


def recovery_open(
    mut session: RecoverySession, mut state: EditorWorldState, mut frame: FrameState,
    recovery_io: HostIoTable, path: Pointer[UInt8, ImmAnyOrigin],
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    if state.mode != EDITOR_MODE_EDIT or state.file_mode != 0:
        return False
    var io = recovery_io
    var local = frame
    local.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var success = scene_load_mscene_path(state, local, alloc_fn, free_fn, path, recovery=True) == VFS_OK
    _ = io.audio_table_ptr
    if not success:
        return False
    frame.sirius_guiding_enabled = local.sirius_guiding_enabled
    _capture(session, state)
    session.pending = False
    editor_set_status(state, "Recovery opened. Save to keep these edits")
    return True


def _capture(mut session: RecoverySession, state: EditorWorldState):
    session.captured = current_revision(state.undo)
    session.captured_flags = state.document.flags()
    session.captured_camera = build_mscene_camera(state)
    session.owns = True


def recovery_retire(mut session: RecoverySession, io_addr: UInt64) -> Bool:
    """Delete the copy, or empty it if the host cannot. False means that the next session will offer it."""
    var io = HostIoTable.at(io_addr)
    var gone = False
    var files = io.value().file_table() if io else None
    if files:
        # `_recovery_path` joins the folder of the project and the file with the last slash.
        var folder = session.path.copy()
        var leaf = 0
        for i in range(304):
            if folder[i] == 47:
                leaf = i + 1
        if leaf > 0:
            folder[leaf - 1] = 0
        else:
            folder[0], folder[1] = 46, 0
        var rc = files.value().remove_file_fn(text_ptr(folder), text_ptr(session.path).unsafe_offset(leaf))
        comptime MISSING: Int32 = -7  # MALPHAS_FILE_ERR_MISSING
        gone = rc == 0 or rc == MISSING
    if io and not gone:
        gone = io.value().write_file(text_ptr(session.path), StaticString("\0").as_bytes()[:0]) == 0
    session.owns = False
    session.pending = False
    session.captured = 0
    session.captured_flags = 0xFFFFFFFF
    session.next_attempt_s = 0
    return gone


def _track(
    mut session: RecoverySession, mut state: EditorWorldState, io_addr: UInt64,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    """Follow the open document. Retire this session's copy once it holds nothing unsaved."""
    var path = _recovery_path(state)
    var same = True
    for i in range(304):
        same &= path[i] == session.path[i]
    if not same:
        # Documents only change from a clean state, so an owned copy of the previous one is spent.
        if session.owns and not recovery_retire(session, io_addr):
            editor_set_status(state, RETIRE_FAILED, LOG_WARN)
        session = RecoverySession()
        for i in range(304):
            session.path[i] = path[i]
        session.pending = read_file_hash(io_addr, text_ptr(session.path), alloc_fn, free_fn) != 0
        if session.pending:
            editor_set_status(state, "Unsaved edits from an earlier session found for this scene", LOG_WARN)
            state.layout_dirty = 1
    elif session.owns and not content_dirty(state) and not recovery_retire(session, io_addr):
        editor_set_status(state, RETIRE_FAILED, LOG_WARN)


def _recovery_path(state: EditorWorldState) -> Array[UInt8, 304]:
    """`<scene file>.recovery` beside the scene, so the path names the project and scene."""
    var leaf = LabelText[48]()
    if state.document.untitled:
        # `+` is not a valid scene name, so no scene can own this file.
        leaf.text("+untitled.mscene")
    else:
        var file = scene_file(state)
        leaf.text(file.span())
    leaf.text(".recovery")
    return state.document.project.path(leaf.ptr(), leaf.length)


def recovery_tick(
    mut state: EditorWorldState, frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    idle: Bool = False, force: Bool = False,
) -> Bool:
    """Write the recovery copy when due. Return whether one was written."""
    var io = frame.io_table()
    if not io or state.mode != EDITOR_MODE_EDIT:
        return False
    var session = state.recovery.copy()
    _track(session, state, frame.io_table_ptr, alloc_fn, free_fn)
    var saved = recovery_save_if_due(
        session, state, frame, Float64(frame.time_seconds), io.value(), text_ptr(session.path), alloc_fn, free_fn, idle,
        force,
    )
    state.recovery = session^
    return saved


def recovery_save_on_shutdown(
    mut state: EditorWorldState, mut frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    """Without an approved close, the host stops for SIGTERM, a failed tick or a failed frame. Keep the unsaved edits."""
    if (frame.frame_flags & FRAME_FLAG_CLOSE_APPROVED) != 0:
        return
    # `state.ecs` is the disposable world of Play until Stop brings the authored one back.
    if state.mode != EDITOR_MODE_EDIT and not pie_stop(state, frame, alloc_fn, free_fn):
        return
    _ = recovery_tick(state, frame, alloc_fn, free_fn, force=True)


def draw_recovery_banner(
    mut state: EditorWorldState, mut frame: FrameState, vp: UiRect, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    """Non-modal offer. Ignoring it keeps the copy and pauses new ones for this scene."""
    var io = frame.io_table()
    if not state.recovery.pending or state.mode != EDITOR_MODE_EDIT or not io:
        return
    var th = state.ui_ctx.theme
    var width = min(th.scaled(468), vp.w - 2 * th.pad_md)
    var row = th.scaled(24)
    var card = UiRect(vp.x + (vp.w - width) * 0.5, vp.y1() - 3 * row - th.scaled(48), width, 3 * row + 2 * th.pad_sm)
    # The orientation axes fill the lower left corner of the viewport, above the banner, and take its clicks.
    if card.x < vp.x + th.scaled(84):
        card.y = vp.y1() - th.scaled(84) - card.h
    var x = card.x + th.pad_md
    var y = card.y + th.pad_sm
    var inner = width - 2 * th.pad_md
    var bw = min(th.scaled(128), (inner - th.pad_sm) * 0.5)
    ui_panel(state.ui_ctx, card, th.bg_overlay, th.border, th.radius_md, th.border_px, th.shadow_px)
    ui_label(state.ui_ctx, UiRect(x, y, inner, row), String("Unsaved edits from an earlier session were found."), th.text_primary, th.font_sm)
    ui_label(state.ui_ctx, UiRect(x, y + row, inner, row), String("New recovery copies wait until you choose."), th.text_secondary, th.font_sm)
    y += 2 * row
    var session = state.recovery.copy()
    if ui_toggle_pill(state.ui_ctx, ui_id("recovery_open"), UiRect(x, y, bw, row), String("Recover"), True):
        if recovery_open(session, state, frame, io.value(), text_ptr(session.path), alloc_fn, free_fn):
            state.tree_selection.clear()
            state.editor_ids.reconcile(state.ecs)
        state.recovery = session^
        state.layout_dirty = 1
    elif ui_toggle_pill(state.ui_ctx, ui_id("recovery_discard"), UiRect(x + bw + th.pad_sm, y, bw, row), String("Discard copy"), False):
        if recovery_retire(session, frame.io_table_ptr):
            state.recovery = session^
            editor_set_status(state, "Recovery copy discarded")
        else:  # The offer stays, to try again.
            editor_set_status(state, RETIRE_FAILED, LOG_WARN)
        state.layout_dirty = 1
    if card.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y):
        state.ui_ctx.input.hover_consumed = True


def resolve_close(
    mut state: EditorWorldState, frame: FrameState, choice: CloseChoice,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    """Return permission to close. The host keeps ownership of the window and the prompt."""
    if state.mode != EDITOR_MODE_EDIT or state.file_mode != 0:
        return False
    match choice:
        case CloseChoice.wait | CloseChoice.cancel: return False
        case CloseChoice.discard: return True
        case CloseChoice.save:
            return not document_dirty(state) or scene_save_default(state, frame, alloc_fn, free_fn) == VFS_OK
