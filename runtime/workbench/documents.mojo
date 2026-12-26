"""Scene names, file actions and the editor side of close negotiation."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ui.input import UI_KEY_ENTER, UI_KEY_ESC
from ui.ui import (
    ICON_CARET_RIGHT, ICON_OPEN, UiRect, ui_emit_icon_ctx, ui_id, ui_id_u64, ui_label, ui_measure_bytes_ctx, ui_panel,
    ui_measure_text_ctx, ui_overlay_begin, ui_overlay_end, ui_text_input, ui_toggle_pill,
)
from workbench.project import valid_scene_name
from workbench.project_systems import current_project_io
from workbench.project_updates import FILE_UPDATES, draw_updates
from workbench.tool_args import find_argument
from workbench.commands import (
    CMD_ERR_SCENE_NAME, CMD_ERR_UNSAVED, CMD_FLAG_CREATE_ONLY, CMD_FLAG_REPLACE, CommandResult,
    CMD_LOAD_SCENE, CMD_SAVE_SCENE, CMD_OPEN_PROJECT, CMD_SRC_HUMAN, EditorCommand, editor_dispatch_command,
)
from workbench.play_session import document_dirty, scene_path
from workbench.state import ui_label_bytes, EDITOR_MODE_EDIT, EDITOR_MODE_PLAY, LOG_WARN, EditorWorldState, editor_set_status
from workbench.state_fmt import fmt_str, fmt_u64

comptime FILE_SAVE_AS: UInt8 = 1
comptime FILE_OPEN: UInt8 = 2
comptime FILE_CONFIRM: UInt8 = 3
comptime FILE_PROJECT: UInt8 = 4


def document_can_close(state: EditorWorldState) -> Bool:
    """The host must keep the window alive until the user saves or explicitly discards."""
    return state.file_mode == 0 and state.mode == EDITOR_MODE_EDIT and not document_dirty(state)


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
    state.ui_ctx.input.text_edit.begin(field, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.cmd_palette_buf))), 0)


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
    if state.file_mode == FILE_PROJECT:
        var open = EditorCommand.make(CMD_OPEN_PROJECT)
        open.arg0 = UInt32(n)
        finish_file_dialog(state)
        return editor_dispatch_command(state, frame, open, alloc_fn, free_fn).ok
    var ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.cmd_palette_buf)))
    if state.file_mode == 0 or not valid_scene_name(ptr, n):
        return False
    if state.file_mode == FILE_SAVE_AS:
        state.file_mode = FILE_CONFIRM
        state.layout_dirty = 1
        return False
    var cmd = EditorCommand.make(CMD_LOAD_SCENE if state.file_mode == FILE_OPEN else CMD_SAVE_SCENE, CMD_SRC_HUMAN)
    if state.file_mode == FILE_CONFIRM:
        cmd.flags |= CMD_FLAG_REPLACE
    var result = _dispatch_named_scene(state, frame, cmd, ptr, n, alloc_fn, free_fn)
    finish_file_dialog(state)
    return result.ok


def _dispatch_named_scene(
    mut state: EditorWorldState, mut frame: FrameState, cmd: EditorCommand,
    ptr: Pointer[UInt8, ImmAnyOrigin], n: Int, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> CommandResult:
    var old = state.document
    state.document.untitled = False
    for i in range(n):
        state.document.name[i] = ptr[unsafe_offset=i]
    state.document.name_len = Int32(n)
    var result = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
    if not result.ok:
        state.document = old
    elif cmd.kind == CMD_LOAD_SCENE:
        # The command reads the new name. Undo must return to the previous destination.
        var i = Int(state.undo.cursor)
        state.undo.entries[i].other_document = old
    return result


def _value_end(req: Pointer[UInt8, ImmAnyOrigin], length: Int, index: Int) -> Bool:
    for i in range(index, length):
        var c = req[unsafe_offset=i]
        if c != 32 and c != 9 and c != 13 and c != 10:
            return c == 44 or c == 125
    return False


def _confirmed(req: Pointer[UInt8, ImmAnyOrigin], length: Int) -> Bool:
    var at = find_argument(req, length, "confirm", True)
    if at < 0 or not _value_end(req, length, at + 4):
        return False
    var token = StaticString("true").as_bytes()
    for i in range(4):
        if req[unsafe_offset=at + i] != token[i]:
            return False
    return True


def agent_file_action(
    mut state: EditorWorldState, mut frame: FrameState, cmd: EditorCommand,
    req: Pointer[UInt8, ImmAnyOrigin], length: Int, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> CommandResult:
    if state.file_mode != 0:
        return CommandResult.fail()
    var file = cmd
    if cmd.kind == CMD_SAVE_SCENE:
        # Only `confirm` may set these bits, never another argument of the request.
        file.flags = CMD_FLAG_REPLACE if _confirmed(req, length) else 0
    var start = find_argument(req, length, "name", True)
    if start == -1:
        return editor_dispatch_command(state, frame, file, alloc_fn, free_fn)
    if start < 0 or start >= length or req[unsafe_offset=start] != 34:
        return CommandResult.fail(CMD_ERR_SCENE_NAME)
    # Accept only literal UI basenames. Do not truncate or unescape into a different filename.
    start += 1
    var end = start
    while end < length and req[unsafe_offset=end] != 34:
        end += 1
    var n = end - start
    var ptr = req.unsafe_offset(start)
    if not _value_end(req, length, end + 1) or not valid_scene_name(ptr, n):
        return CommandResult.fail(CMD_ERR_SCENE_NAME)
    if cmd.kind == CMD_SAVE_SCENE:
        var path = scene_path(state)
        # valid_scene_name bounds n to 31. scene_path has 40 bytes including the suffix.
        var current = path.unsafe_ptr()
        var same = not state.document.untitled and current[unsafe_offset=n] == 46
        for i in range(n):
            same &= current[unsafe_offset=i] == ptr[unsafe_offset=i]
        if not same and file.flags == 0:
            file.flags = CMD_FLAG_CREATE_ONLY
    elif document_dirty(state):
        return CommandResult.fail(CMD_ERR_UNSAVED)
    return _dispatch_named_scene(state, frame, file, ptr, n, alloc_fn, free_fn)


def _recent_row(mut state: EditorWorldState, index: Int, r: UiRect) -> Bool:
    var th = state.ui_ctx.theme
    var id = ui_id_u64(ui_id("recent_project"), UInt64(index))
    var clicked = ui_toggle_pill(state.ui_ctx, id, r, String(""), False, ICON_OPEN)
    var color = th.accent if state.ui_ctx.input.hot_id == id else th.text_muted
    _ = ui_emit_icon_ctx(state.ui_ctx, r.x1() - th.pad_sm - th.font_sm, r.y + (r.h - th.font_sm) * 0.5,
                         th.font_sm, ICON_CARET_RIGHT, color, state.ui_ctx.clip.current().intersect(r))
    var start = r.x + th.pad_sm + th.font_md + th.pad_sm
    var label = UiRect(start, r.y, r.x1() - th.pad_sm * 2 - th.font_sm - start, r.h)
    var path = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.recent_projects.folders[index].path)))
    var n = state.recent_projects.folders[index].length
    _ = _draw_path_suffix(state, label, path, n, th.text_primary)
    return clicked


def _draw_path_suffix(
    mut state: EditorWorldState, rect: UiRect, path: Pointer[UInt8, ImmAnyOrigin], n: Int, color: UInt32,
) -> Float32:
    var th = state.ui_ctx.theme
    var label = rect
    var offset = 0
    var width = ui_measure_bytes_ctx(state.ui_ctx, path, n, th.font_sm)
    if width > label.w:
        var dots = min(label.w, th.scaled(18))
        ui_label(state.ui_ctx, UiRect(rect.x, rect.y, dots, rect.h), String("..."), th.text_muted, th.font_sm)
        label.x += dots
        label.w -= dots
        # Keep the longest fitting suffix and never start inside a UTF-8 code point.
        var high = n
        while offset < high:
            var mid = (offset + high) // 2
            if ui_measure_bytes_ctx(state.ui_ctx, path.unsafe_offset(mid), n - mid, th.font_sm) > label.w:
                offset = mid + 1
            else:
                high = mid
        while offset < n and (path[unsafe_offset=offset] & 192) == 128:
            offset += 1
    ui_label_bytes(state.ui_ctx, label, path.unsafe_offset(offset), n - offset, color, th.font_sm)
    return min(width, rect.w)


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
    if state.file_mode == FILE_UPDATES:
        if draw_updates(state, frame, w, h): finish_file_dialog(state)
        return
    var project = state.file_mode == FILE_PROJECT
    var width = min((th.scaled(564) if project else th.scaled(380)), w - 2 * th.pad_md)
    var recents = 0
    if project:
        _ = state.recent_projects.sync(frame.io_table_ptr)
        recents = state.recent_projects.count
    var extra = recents + 1 if recents else 0
    var height = min(th.scaled(168) + Float32(extra) * th.scaled(34), h)
    var panel = UiRect((w - width) * 0.5, max((h - height) * 0.45, Float32(0)), width, height)
    var x = panel.x + th.pad_md
    var y = panel.y + th.pad_sm
    var inner = width - 2 * th.pad_md
    var row = min(th.scaled(30), (height - th.scaled(48) - Float32(extra) * th.pad_xs) / Float32(4 + extra))
    var opening = project or state.file_mode == FILE_OPEN
    ui_overlay_begin(state.ui_ctx)
    ui_panel(state.ui_ctx, panel, th.bg_overlay, th.border, th.radius_lg, th.border_px, th.shadow_px)
    ui_label(state.ui_ctx, UiRect(x, y, inner, row), String("Open project") if project else (String("Open scene") if opening else String("Save scene as")), th.text_primary, th.font_sm)
    y += row + th.pad_xs
    var buf = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=state.cmd_palette_buf)))
    if project:
        buf = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=state.project_request)))
    var input = ui_text_input(
        state.ui_ctx, ui_id("project_file"), UiRect(x, y, inner if project else inner - th.scaled(62), row),
        buf, state.cmd_palette_len, 256 if project else 64, String("Folder containing malphas.project") if project else String("Scene name"),
    )
    if not project:
        ui_label(state.ui_ctx, UiRect(x + inner - th.scaled(56), y, th.scaled(56), row), String(".mscene"), th.text_secondary, th.font_sm)
    if input.changed and not opening:
        state.file_mode = FILE_SAVE_AS
    y += row + th.pad_xs
    var valid = valid_scene_name(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(buf)), Int(state.cmd_palette_len))
    if project: valid = state.cmd_palette_len > 0 and state.cmd_palette_len <= 240
    var confirm = state.file_mode == FILE_CONFIRM
    var hint = String("Use 1–31 letters, digits, _ or -")
    if project:
        hint = String("Enter the project folder (up to 240 bytes)")
    elif confirm:
        hint = String("Saving will replace any file with this name.")
    elif opening and valid:
        hint = String("Undo returns to the previous document.")
    ui_label(state.ui_ctx, UiRect(x, y, inner, row), hint, th.warning if confirm or (not valid and state.cmd_palette_len > 0) else th.text_muted, th.font_sm)
    y += row + th.pad_sm
    if recents:
        ui_label(state.ui_ctx, UiRect(x, y, inner, row), String("Recent projects"), th.text_secondary, th.font_sm)
        y += row + th.pad_xs
        for i in range(recents):
            if _recent_row(state, i, UiRect(x, y, inner, row)):
                var folder = state.recent_projects.folders[i]
                for j in range(folder.length): state.project_request[j] = folder.path[j]
                state.cmd_palette_len = Int32(folder.length)
                _ = submit_filename(state, frame, alloc_fn, free_fn)
                ui_overlay_end(state.ui_ctx)
                return
            y += row + th.pad_xs
    var bw = min(inner * Float32(0.45), th.scaled(108))
    if ui_toggle_pill(state.ui_ctx, ui_id("file_cancel"), UiRect(x, y, bw, row), String("Cancel"), False, 0):
        finish_file_dialog(state)
    elif valid:
        var label = String("Open") if opening else (String("Save") if confirm else String("Continue"))
        if ui_toggle_pill(state.ui_ctx, ui_id("file_accept"), UiRect(x + inner - bw, y, bw, row), label, True, 0) or state.ui_ctx.input.key_pressed(UI_KEY_ENTER):
            _ = submit_filename(state, frame, alloc_fn, free_fn)
    ui_overlay_end(state.ui_ctx)


def draw_document_name(mut state: EditorWorldState, frame: FrameState, rect: UiRect) -> Float32:
    var th = state.ui_ctx.theme
    var buf = scene_path(state)
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var n = 12 if state.document.name_len == 0 else Int(state.document.name_len) + 7
    if state.document.untitled:
        n = 0
        fmt_str(p, n, 40, "Untitled")
    var label = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(p))
    var changed = document_dirty(state)
    var marker = th.scaled(14) if changed else Float32(0)
    var x = rect.x
    var available = max(Float32(0), rect.w - marker)
    var systems = String("")
    var color = th.text_secondary
    var end = Int(state.document.project.length)
    if end > 0:
        var io = current_project_io(state, frame)
        if not io:
            systems = String("Data only")
        elif io.value().tick == 0 or state.systems_refused:
            systems = String("Systems failed")
            color = th.danger
        elif io.value().status != 0:
            systems = String("Last good build")
            color = th.warning
        else:
            systems = String("Systems active") if state.mode == EDITOR_MODE_PLAY else String("Systems ready")
            color = th.accent
        var root = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.document.project.root)))
        while end > 1 and (root[unsafe_offset=end - 1] == 47 or root[unsafe_offset=end - 1] == 92): end -= 1
        var start = end - 1
        while start > 0 and root[unsafe_offset=start - 1] != 47 and root[unsafe_offset=start - 1] != 92: start -= 1
        var slash = th.scaled(14)
        available = max(Float32(0), available - ui_measure_text_ctx(state.ui_ctx, systems, th.font_sm) - th.pad_md - slash)
        var scene_w = ui_measure_bytes_ctx(state.ui_ctx, label, n, th.font_sm)
        var limit = max(available - scene_w, available * Float32(0.38))
        var folder = _draw_path_suffix(state, UiRect(x, rect.y, limit, rect.h), root.unsafe_offset(start), end - start, th.text_secondary)
        x += folder
        available -= folder
        ui_label(state.ui_ctx, UiRect(x, rect.y, slash, rect.h), String("/"), th.text_muted, th.font_sm, False, True)
        x += slash

    if not state.document.untitled and ui_measure_bytes_ctx(state.ui_ctx, label, n, th.font_sm) > available:
        n -= 7  # Drop the common extension before shortening the basename.
    x += _draw_path_suffix(state, UiRect(x, rect.y, available, rect.h), label, n, th.warning if changed else th.text_primary)
    if changed:
        ui_label(state.ui_ctx, UiRect(x, rect.y, marker, rect.h), String(" *"), th.warning, th.font_sm)
        x += marker
    if end > 0:
        x += th.pad_md
        var width = min(ui_measure_text_ctx(state.ui_ctx, systems, th.font_sm), max(Float32(0), rect.x1() - x))
        ui_label(state.ui_ctx, UiRect(x, rect.y, width, rect.h), systems, color, th.font_sm)
        x += width
    _ = buf.unsafe_ptr()
    return x - rect.x + th.pad_md
