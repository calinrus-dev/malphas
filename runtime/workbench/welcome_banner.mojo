"""Non-intrusive Quick-Start Welcome & Recent Projects banner (toggleable, dismissible)."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ui.ui import (
    ICON_CLOSE,
    ICON_GRID,
    ICON_OPEN,
    UiRect,
    ui_hit_test,
    ui_icon_button,
    ui_id,
    ui_id_u64,
    ui_label,
    ui_measure_bytes_ctx,
    ui_measure_text_ctx,
    ui_panel,
    ui_toggle_pill,
    ui_tooltip,
)
from workbench.commands import (
    CMD_NEW_SCENE,
    CMD_OPEN_PROJECT,
    CMD_SRC_HUMAN,
    EditorCommand,
    editor_dispatch_command,
)
from workbench.documents import FILE_PROJECT, begin_file_dialog
from workbench.state import EDITOR_MODE_EDIT, EditorWorldState, ui_label_bytes


@always_inline
def welcome_should_show(state: EditorWorldState) -> Bool:
    """Returns True when the Quick-Start banner should render over the viewport."""
    if state.mode != EDITOR_MODE_EDIT or state.viewport_maximized != 0:
        return False
    if state.ux.welcome_forced != 0:
        return True
    if state.ux.welcome_dismissed != 0:
        return False
    return state.document.untitled and state.document.project.length == 0


@always_inline
def welcome_dismiss(mut state: EditorWorldState):
    """Dismisses the Quick-Start banner without blocking viewport or IPC flows."""
    state.ux.welcome_dismissed = 1
    state.ux.welcome_forced = 0
    state.layout_dirty = 1


@always_inline
def welcome_toggle(mut state: EditorWorldState):
    """Toggles the Quick-Start banner on or off."""
    if welcome_should_show(state):
        welcome_dismiss(state)
    else:
        state.ux.welcome_forced = 1
        state.ux.welcome_dismissed = 0
        state.layout_dirty = 1


def welcome_banner_rect(vp: UiRect, state: EditorWorldState) -> UiRect:
    """Computes the compact non-modal banner bounds inside the viewport."""
    var th = state.ui_ctx.theme
    if vp.w < th.scaled(320.0) or vp.h < th.scaled(160.0):
        return UiRect.empty()
    var has_recents = state.recent_projects.count > 0
    var bw = min(th.scaled(560.0), vp.w - th.scaled(24.0))
    var bh = th.scaled(Float32(98.0) if has_recents else Float32(68.0))
    var bx = vp.x + (vp.w - bw) * Float32(0.5)
    var by = vp.y + th.scaled(38.0)
    if by + bh > vp.y1() - th.scaled(36.0):
        by = vp.y + th.pad_sm
    return UiRect(bx, by, bw, bh)


def _draw_keybind_badge(
    mut state: EditorWorldState,
    mut x: Float32,
    y: Float32,
    h: Float32,
    max_x: Float32,
    key_txt: String,
    desc_txt: String,
):
    var th = state.ui_ctx.theme
    var kw = ui_measure_text_ctx(state.ui_ctx, key_txt, th.font_sm) + th.scaled(10.0)
    var dw = ui_measure_text_ctx(state.ui_ctx, desc_txt, th.font_sm) + th.scaled(6.0)
    if x + kw + dw > max_x:
        return
    var kr = UiRect(x, y, kw, h)
    ui_panel(state.ui_ctx, kr, th.bg_card, th.border_subtle, th.radius_sm, th.border_px)
    ui_label(state.ui_ctx, kr, key_txt, th.accent, th.font_sm, False, True)
    ui_label(state.ui_ctx, UiRect(x + kw + th.scaled(4.0), y, dw, h), desc_txt, th.text_secondary, th.font_sm)
    x += kw + dw + th.pad_sm


def _recent_basename_slice(
    path_ptr: Pointer[UInt8, ImmAnyOrigin],
    length: Int,
    mut out_start: Int,
    mut out_len: Int,
):
    var end = length
    while end > 1 and (path_ptr[unsafe_offset=end - 1] == 47 or path_ptr[unsafe_offset=end - 1] == 92):
        end -= 1
    var start = end - 1
    while start > 0 and path_ptr[unsafe_offset=start - 1] != 47 and path_ptr[unsafe_offset=start - 1] != 92:
        start -= 1
    out_start = max(start, 0)
    out_len = max(end - out_start, 0)


def draw_welcome_banner(
    mut state: EditorWorldState,
    mut frame: FrameState,
    vp: UiRect,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Renders a compact, non-modal Quick-Start & Recent Projects strip inside the viewport."""
    if not welcome_should_show(state):
        return
    _ = state.recent_projects.sync(frame.io_table_ptr)
    var card = welcome_banner_rect(vp, state)
    if card.is_empty():
        return

    var th = state.ui_ctx.theme
    var pad = th.pad_sm
    state.ui_ctx.clip.push(vp)
    ui_panel(state.ui_ctx, card, th.bg_overlay, th.border, th.radius_md, th.border_px, th.shadow_px)

    # Row 1: Title + 1-click New Scene + Open Project + Dismiss (Esc)
    var row_h = th.scaled(24.0)
    var y = card.y + pad
    var x = card.x + th.pad_md
    var close_sz = th.scaled(22.0)
    var close_r = UiRect(card.x1() - pad - close_sz, y + (row_h - close_sz) * 0.5, close_sz, close_sz)

    var title_w = th.scaled(86.0)
    ui_label(state.ui_ctx, UiRect(x, y, title_w, row_h), String("Quick Start"), th.text_primary, th.font_md)
    x += title_w + th.pad_xs

    var new_w = th.scaled(98.0)
    var new_r = UiRect(x, y, new_w, row_h)
    if new_r.x1() <= close_r.x - pad:
        var new_id = ui_id("wb_new_scene")
        if ui_toggle_pill(state.ui_ctx, new_id, new_r, String("New Scene"), False, ICON_GRID):
            _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_NEW_SCENE, CMD_SRC_HUMAN), alloc_fn, free_fn)
            welcome_dismiss(state)
        if state.ui_ctx.input.hot_id == new_id:
            ui_tooltip(state.ui_ctx, new_r, String("Create an untitled scene (Ctrl+N)"))
        x += new_w + th.pad_xs

    var open_w = th.scaled(112.0)
    var open_r = UiRect(x, y, open_w, row_h)
    if open_r.x1() <= close_r.x - pad:
        var open_id = ui_id("wb_open_proj")
        if ui_toggle_pill(state.ui_ctx, open_id, open_r, String("Open Project"), False, ICON_OPEN):
            welcome_dismiss(state)
            begin_file_dialog(state, FILE_PROJECT)
        if state.ui_ctx.input.hot_id == open_id:
            ui_tooltip(state.ui_ctx, open_r, String("Open a project folder"))

    if ui_icon_button(state.ui_ctx, ui_id("wb_dismiss"), close_r, ICON_CLOSE, False, 0, String("Dismiss  Esc")):
        welcome_dismiss(state)

    # Row 2: Discoverable keybind badges
    y += row_h + th.scaled(6.0)
    var bx = card.x + th.pad_md
    var badge_h = th.scaled(20.0)
    var max_x = card.x1() - th.pad_md
    _draw_keybind_badge(state, bx, y, badge_h, max_x, String("F5"), String("Play/Stop"))
    _draw_keybind_badge(state, bx, y, badge_h, max_x, String("F"), String("Focus"))
    _draw_keybind_badge(state, bx, y, badge_h, max_x, String("Ctrl+S"), String("Save"))
    _draw_keybind_badge(state, bx, y, badge_h, max_x, String("Ctrl+K"), String("Commands"))

    # Row 3 (optional): Recent project shortcuts
    var rec_count = min(state.recent_projects.count, 3)
    if rec_count > 0:
        y += badge_h + th.scaled(6.0)
        var rx = card.x + th.pad_md
        var r_lbl_w = th.scaled(52.0)
        ui_label(state.ui_ctx, UiRect(rx, y, r_lbl_w, badge_h), String("Recent"), th.text_muted, th.font_sm)
        rx += r_lbl_w + th.pad_xs
        for i in range(rec_count):
            var folder = state.recent_projects.folders[i]
            if folder.length <= 0:
                continue
            var p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=folder.path)))
            var b_start = 0
            var b_len = 0
            _recent_basename_slice(p, folder.length, b_start, b_len)
            if b_len <= 0:
                continue
            var tw = ui_measure_bytes_ctx(state.ui_ctx, p.unsafe_offset(b_start), b_len, th.font_sm)
            var pw = min(max(tw + th.scaled(28.0), th.scaled(64.0)), th.scaled(150.0))
            if rx + pw > max_x:
                break
            var pr = UiRect(rx, y, pw, badge_h)
            var rid = ui_id_u64(ui_id("wb_recent"), UInt64(i))
            var clicked = ui_toggle_pill(state.ui_ctx, rid, pr, String(""), False, ICON_OPEN)
            var tx_x = pr.x + th.pad_sm + th.font_md + th.pad_xs
            ui_label_bytes(
                state.ui_ctx, UiRect(tx_x, pr.y, max(pr.x1() - tx_x - th.pad_xs, Float32(0.0)), pr.h),
                p.unsafe_offset(b_start), b_len, th.text_primary, th.font_sm,
            )
            if clicked:
                for j in range(folder.length):
                    state.project_request[j] = folder.path[j]
                var open_cmd = EditorCommand.make(CMD_OPEN_PROJECT, CMD_SRC_HUMAN)
                open_cmd.arg0 = UInt32(folder.length)
                _ = editor_dispatch_command(state, frame, open_cmd, alloc_fn, free_fn)
                welcome_dismiss(state)
                break
            rx += pw + th.pad_xs

    if ui_hit_test(state.ui_ctx, card):
        state.ui_ctx.input.hover_consumed = True
    state.ui_ctx.clip.pop()
