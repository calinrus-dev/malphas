"""Negotiate native window close after processing the current frame's edits."""

from abi.host import (
    AllocPagesFn, FrameState, FreePagesFn, FRAME_FLAG_CLOSE_APPROVED, FRAME_FLAG_CLOSE_REQUEST, LogMsgFn,
)
from ui.input import UI_KEY_ESC
from ui.ui import UiRect, ui_id, ui_label, ui_overlay_begin, ui_overlay_end, ui_panel, ui_toggle_pill
from workbench.commands import CMD_PLAY_STOP, CMD_SRC_HUMAN, EditorCommand, editor_dispatch_command
from workbench.documents import FILE_SAVE_AS, begin_file_dialog, document_can_close, finish_file_dialog
from workbench.play_session import content_dirty
from workbench.recovery import RETIRE_FAILED, CloseChoice, recovery_retire, resolve_close
from workbench.state import EDITOR_MODE_EDIT, LOG_WARN, EditorWorldState, editor_set_status

comptime FILE_CLOSE: UInt8 = 6
comptime FILE_CLOSE_FAILED: UInt8 = 7
comptime CLOSE_AFTER_SAVE_AS: UInt32 = 256


def draw_close_dialog(mut state: EditorWorldState, w: Float32, h: Float32) -> CloseChoice:
    if state.ui_ctx.input.key_pressed(UI_KEY_ESC):
        return CloseChoice.cancel
    var th = state.ui_ctx.theme
    var width = min(th.scaled(468), w - 2 * th.pad_md)
    var height = min(th.scaled(142), h - 2 * th.pad_md)
    var panel = UiRect((w - width) * 0.5, (h - height) * 0.5, width, height)
    var x = panel.x + th.pad_md
    var y = panel.y + th.pad_sm
    var inner = width - 2 * th.pad_md
    var row = (height - 2 * th.pad_sm) / 3
    var bw = (inner - 2 * th.pad_sm) / 3
    var failed = state.file_mode == FILE_CLOSE_FAILED
    var choice = CloseChoice.wait
    ui_overlay_begin(state.ui_ctx)
    ui_panel(state.ui_ctx, panel, th.bg_overlay, th.border, th.radius_lg, th.border_px, th.shadow_px)
    ui_label(state.ui_ctx, UiRect(x, y, inner, row), String("Save changes before closing?"), th.text_primary, th.font_md)
    var hint = String("Save failed. Your changes are still open.") if failed else String("Discard closes the scene without saving your edits.")
    ui_label(state.ui_ctx, UiRect(x, y + row, inner, row), hint, th.warning if failed else th.text_secondary, th.font_sm)
    y += 2 * row
    if ui_toggle_pill(state.ui_ctx, ui_id("close_cancel"), UiRect(x, y, bw, row), String("Cancel"), False):
        choice = CloseChoice.cancel
    elif ui_toggle_pill(state.ui_ctx, ui_id("close_discard"), UiRect(x + bw + th.pad_sm, y, bw, row), String("Discard"), False):
        choice = CloseChoice.discard
    elif ui_toggle_pill(state.ui_ctx, ui_id("close_save"), UiRect(x + inner - bw, y, bw, row), String("Save"), True):
        choice = CloseChoice.save
    ui_overlay_end(state.ui_ctx)
    return choice


def _negotiate_close(
    mut state: EditorWorldState, mut frame: FrameState, choice: CloseChoice,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var requested = (frame.frame_flags & FRAME_FLAG_CLOSE_REQUEST) != 0
    frame.frame_flags &= ~FRAME_FLAG_CLOSE_REQUEST
    if (frame.frame_flags & CLOSE_AFTER_SAVE_AS) != 0:
        if state.file_mode == 0:
            frame.frame_flags &= ~CLOSE_AFTER_SAVE_AS
            if not state.document.untitled and document_can_close(state):
                frame.frame_flags |= FRAME_FLAG_CLOSE_APPROVED
        return
    if state.file_mode == FILE_CLOSE or state.file_mode == FILE_CLOSE_FAILED:
        if choice == CloseChoice.wait: return
        finish_file_dialog(state)
        if choice == CloseChoice.save and state.document.untitled:
            begin_file_dialog(state, FILE_SAVE_AS)
            frame.frame_flags |= CLOSE_AFTER_SAVE_AS
        elif resolve_close(state, frame, choice, alloc_fn, free_fn):
            frame.frame_flags |= FRAME_FLAG_CLOSE_APPROVED
        elif choice == CloseChoice.save:
            state.file_mode = FILE_CLOSE_FAILED
        return
    if not requested: return
    state.layout_dirty = 1
    if (
        state.file_mode != 0 or state.inspector_input.picker.open or state.ui_ctx.input.text_edit.active
        or state.ui_ctx.input.active_id != 0 or state.gizmo_drag_axis != 0 or state.asset_drag_active != 0
    ):
        editor_set_status(state, "Finish the active edit before closing", LOG_WARN)
        return
    if state.mode != EDITOR_MODE_EDIT:
        var stop = EditorCommand.make(CMD_PLAY_STOP, CMD_SRC_HUMAN)
        if not editor_dispatch_command(state, frame, stop, alloc_fn, free_fn).ok: return
    if document_can_close(state):
        frame.frame_flags |= FRAME_FLAG_CLOSE_APPROVED
        return
    state.cam_anim_active = 0
    state.app_menu_open = 0
    state.cmd_palette_open = 0
    state.shortcuts_open = 0
    state.file_mode = FILE_CLOSE


def handle_close(
    mut state: EditorWorldState, mut frame: FrameState, choice: CloseChoice,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn, log_fn: Optional[LogMsgFn] = None,
):
    _negotiate_close(state, frame, choice, alloc_fn, free_fn)
    # No further tick runs after approval. A copy of saved work must not be offered next time.
    if (frame.frame_flags & FRAME_FLAG_CLOSE_APPROVED) != 0 and state.recovery.owns and not content_dirty(state):
        if not recovery_retire(state.recovery, frame.io_table_ptr):
            editor_set_status(state, RETIRE_FAILED, LOG_WARN)
            if log_fn:  # The status bar closes with the window.
                log_fn.value()(UInt32(LOG_WARN), RETIRE_FAILED.unsafe_ptr(), UInt32(RETIRE_FAILED.byte_length()))
