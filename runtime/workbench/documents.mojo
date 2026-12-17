"""Scene names, file actions and the editor side of close negotiation."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ui.input import UI_KEY_ENTER, UI_KEY_ESC
from ui.ui import (
    UiRect, ui_id, ui_label, ui_measure_bytes_ctx, ui_panel,
    ui_overlay_begin, ui_overlay_end, ui_text_input, ui_toggle_pill,
)
from workbench.commands import (
    CMD_LOAD_SCENE, CMD_SAVE_SCENE, CMD_SRC_HUMAN, EditorCommand, editor_dispatch_command,
)
from workbench.play_session import document_dirty, scene_path
from workbench.state import ui_label_bytes, EDITOR_MODE_EDIT, LOG_WARN, EditorWorldState, editor_set_status
from workbench.state_fmt import fmt_str, fmt_u64

comptime FILE_SAVE_AS: UInt8 = 1
comptime FILE_OPEN: UInt8 = 2
comptime FILE_CONFIRM: UInt8 = 3


def document_can_close(state: EditorWorldState) -> Bool:
    """The host must keep the window alive until the user saves or explicitly discards."""
    return state.file_mode == 0 and state.mode == EDITOR_MODE_EDIT and not document_dirty(state)


def valid_scene_name(ptr: Pointer[UInt8, ImmutAnyOrigin], n: Int) -> Bool:
    if n < 1 or n > 31:
        return False
    for i in range(n):
        var c = Int(ptr[unsafe_offset=i])
        if not ((c >= 65 and c <= 90) or (c >= 97 and c <= 122) or (c >= 48 and c <= 57) or c == 95 or c == 45):
            return False
    # Windows resolves these basenames to devices even with an extension.
    if n == 3 or n == 4:
        var a = ptr[] | 32
        var b = ptr[unsafe_offset=1] | 32
        var c = ptr[unsafe_offset=2] | 32
        if n == 3:
            return not ((a == 99 and b == 111 and c == 110) or (a == 110 and b == 117 and c == 108)
                        or (a == 97 and b == 117 and c == 120) or (a == 112 and b == 114 and c == 110))
        if ptr[unsafe_offset=3] >= 48 and ptr[unsafe_offset=3] <= 57:
            return not ((a == 99 and b == 111 and c == 109) or (a == 108 and b == 112 and c == 116))
    return True


def begin_file_dialog(mut state: EditorWorldState, mode: UInt8):
    state.app_menu_open = 0
    state.cmd_palette_open = 0
    state.layout_dirty = 1
    if state.mode != EDITOR_MODE_EDIT:
        editor_set_status(state, "Stop playback first", LOG_WARN)
        return
    state.cmd_palette_len = 0
    state.file_mode = mode
    var field = ui_id("project_file")
    state.ui_ctx.input.focused_id = field
    state.ui_ctx.input.text_edit.begin(field, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=state.cmd_palette_buf))), 0)


def run_file_action(
    mut state: EditorWorldState, mut frame: FrameState, action: UInt16,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    if state.document.untitled:
        begin_file_dialog(state, FILE_SAVE_AS if action == CMD_SAVE_SCENE else FILE_OPEN)
        return
    _ = editor_dispatch_command(state, frame, EditorCommand.make(action, CMD_SRC_HUMAN), alloc_fn, free_fn)


def finish_file_dialog(mut state: EditorWorldState):
    state.file_mode = 0
    state.cmd_palette_len = 0
    state.ui_ctx.input.focused_id = 0
    state.ui_ctx.input.text_edit.active = False
    state.layout_dirty = 1


def submit_filename(
    mut state: EditorWorldState, mut frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    var n = Int(state.cmd_palette_len)
    var ptr = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=state.cmd_palette_buf)))
    if state.file_mode == 0 or not valid_scene_name(ptr, n):
        return False
    if state.file_mode == FILE_SAVE_AS:
        state.file_mode = FILE_CONFIRM
        state.layout_dirty = 1
        return False
    var old = state.document
    state.document.untitled = False
    for i in range(n):
        state.document.name[i] = ptr[unsafe_offset=i]
    state.document.name_len = Int32(n)
    var cmd = EditorCommand.make(CMD_LOAD_SCENE if state.file_mode == FILE_OPEN else CMD_SAVE_SCENE, CMD_SRC_HUMAN)
    var ok = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn).ok
    if not ok:
        state.document = old
    elif state.file_mode == FILE_OPEN:
        # The command reads the new name. Undo must return to the previous destination.
        var i = Int(state.undo.cursor)
        state.undo.entries[i].other_document = old
    finish_file_dialog(state)
    return ok


def draw_file_dialog(
    mut state: EditorWorldState, mut frame: FrameState, w: Float32, h: Float32,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    if state.file_mode == 0:
        return
    var th = state.ui_ctx.theme
    state.ui_ctx.input.keyboard_consumed = True
    state.ui_ctx.input.hover_consumed = True
    if state.ui_ctx.input.key_pressed(UI_KEY_ESC):
        finish_file_dialog(state)
        return
    var width = min(th.scaled(380), w - 2 * th.pad_md)
    var height = th.scaled(168)
    var panel = UiRect((w - width) * 0.5, max((h - height) * 0.45, Float32(0)), width, height)
    var x = panel.x + th.pad_md
    var y = panel.y + th.pad_sm
    var inner = width - 2 * th.pad_md
    var row = th.scaled(30)
    var opening = state.file_mode == FILE_OPEN
    ui_overlay_begin(state.ui_ctx)
    ui_panel(state.ui_ctx, panel, th.bg_overlay, th.border, th.radius_lg, th.border_px, th.shadow_px)
    ui_label(state.ui_ctx, UiRect(x, y, inner, row), String("Open scene") if opening else String("Save scene as"), th.text_primary, th.font_sm)
    y += row + th.pad_xs
    var buf = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=state.cmd_palette_buf)))
    var input = ui_text_input(state.ui_ctx, ui_id("project_file"), UiRect(x, y, inner - th.scaled(62), row), buf, state.cmd_palette_len, 64, String("Scene name"))
    ui_label(state.ui_ctx, UiRect(x + inner - th.scaled(56), y, th.scaled(56), row), String(".mscene"), th.text_secondary, th.font_sm)
    if input.changed and not opening:
        state.file_mode = FILE_SAVE_AS
    y += row + th.pad_xs
    var valid = valid_scene_name(Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(buf)), Int(state.cmd_palette_len))
    var confirm = state.file_mode == FILE_CONFIRM
    var hint = String("Use 1–31 letters, digits, _ or -")
    if confirm:
        hint = String("Saving will replace any file with this name.")
    elif opening and valid:
        hint = String("Undo returns to the previous document.")
    ui_label(state.ui_ctx, UiRect(x, y, inner, row), hint, th.warning if confirm or (not valid and state.cmd_palette_len > 0) else th.text_muted, th.font_sm)
    y += row + th.pad_sm
    var bw = min(inner * Float32(0.45), th.scaled(108))
    if ui_toggle_pill(state.ui_ctx, ui_id("file_cancel"), UiRect(x, y, bw, row), String("Cancel"), False, 0):
        finish_file_dialog(state)
    elif valid:
        var label = String("Open") if opening else (String("Save") if confirm else String("Continue"))
        if ui_toggle_pill(state.ui_ctx, ui_id("file_accept"), UiRect(x + inner - bw, y, bw, row), label, True, 0) or state.ui_ctx.input.key_pressed(UI_KEY_ENTER):
            _ = submit_filename(state, frame, alloc_fn, free_fn)
    ui_overlay_end(state.ui_ctx)


def draw_document_name(mut state: EditorWorldState, rect: UiRect) -> Float32:
    var th = state.ui_ctx.theme
    var buf = scene_path(state)
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var n = 12 if state.document.name_len == 0 else Int(state.document.name_len) + 7
    if state.document.untitled:
        n = 0
        fmt_str(p, n, 40, "Untitled")
    var changed = document_dirty(state)
    if changed:
        fmt_str(p, n, 40, " *")
    var label = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(p))
    var width = ui_measure_bytes_ctx(state.ui_ctx, label, n, th.font_sm)
    if width > rect.w:
        return 0
    ui_label_bytes(state.ui_ctx, rect, label, n, th.warning if changed else th.text_primary, th.font_sm)
    _ = buf.unsafe_ptr()
    return width + th.pad_md
