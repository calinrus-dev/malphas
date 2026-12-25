"""Filterable Console / Log drawer and bottom tabbed panel (zero-alloc, freestanding)."""

from std.utils import StaticTuple
from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ui.ui import (
    ICON_ASSETS,
    ICON_CARET_DOWN,
    ICON_CONSOLE,
    ICON_TRASH,
    ICON_UNDO,
    UIPrimitive,
    UiRect,
    UiTheme,
    ui_icon_button,
    ui_id,
    ui_label,
    ui_next_rect,
    ui_panel,
    ui_push_prim,
    ui_scroll_begin,
    ui_scroll_end,
    ui_splitter,
    ui_text_input,
    ui_toggle_pill,
    ui_tooltip,
)
from workbench.asset_browser import draw_asset_browser_body
from workbench.history import draw_history
from workbench.state import (
    BOTTOM_TAB_ASSETS,
    BOTTOM_TAB_CONSOLE,
    BOTTOM_TAB_HISTORY,
    LOG_CAP,
    LOG_ERR,
    LOG_WARN,
    EditorWorldState,
    LogLine,
    ascii_contains_ci,
    editor_log_at,
    editor_log_count,
    ui_label_bytes,
)
from workbench.state_fmt import LabelText, ui_label_span
from workbench.ux_state import LogFilter


enum BottomTab(TrivialRegisterPassable, Equatable):
    """Decoded `BOTTOM_TAB_*`. `EditorWorldState` keeps the integer."""

    case console
    case assets
    case history

    @staticmethod
    def from_u32(raw: UInt32) -> Self:
        if raw == BOTTOM_TAB_ASSETS: return BottomTab.assets
        if raw == BOTTOM_TAB_HISTORY: return BottomTab.history
        return BottomTab.console


enum LogLevel(TrivialRegisterPassable, Equatable):
    """Decoded `LOG_*` severity of a log entry."""

    case info
    case warn
    case err

    @staticmethod
    def from_u8(raw: UInt8) -> Self:
        if raw == LOG_ERR: return LogLevel.err
        if raw == LOG_WARN: return LogLevel.warn
        return LogLevel.info

    def title(self) -> String:
        match self:
            case LogLevel.info: return String("INFO")
            case LogLevel.warn: return String("WARN")
            case LogLevel.err: return String("ERR")

    def color(self, th: UiTheme, info: UInt32) -> UInt32:
        match self:
            case LogLevel.info: return info
            case LogLevel.warn: return th.warning
            case LogLevel.err: return th.danger


@always_inline
def _console_hairline(mut state: EditorWorldState, x0: Float32, y0: Float32, x1: Float32, y1: Float32, color: UInt32):
    var cl = state.ui_ctx.clip.current()
    ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(x0, y0, x1, y1, cl.x, cl.y, cl.x1(), cl.y1(), color, 0, 0, 0))


@always_inline
def console_set_level_filter(mut state: EditorWorldState, level_filter: LogFilter):
    """Updates the active Console log-level filter (ALL / INFO / WARN / ERR)."""
    state.ux.log_filter = level_filter
    state.console_scroll.scroll_y = 0.0
    state.layout_dirty = 1


@always_inline
def console_clear_log(mut state: EditorWorldState):
    """Clears all retained entries from the Console ring buffer (zero-alloc)."""
    state.log_total = 0
    state.console_scroll.scroll_y = 0.0
    state.layout_dirty = 1


def console_line_matches(
    line: LogLine,
    level_filter: LogFilter,
    query_ptr: Pointer[UInt8, ImmAnyOrigin],
    query_len: Int,
) -> Bool:
    """Returns True when a log entry satisfies both the level filter and substring search."""
    if not level_filter.accepts(line.level):
        return False
    if query_len <= 0:
        return True
    return ascii_contains_ci(
        Pointer(to=line.text).unsafe_bitcast[UInt8]().as_unsafe_any_origin(),
        Int(line.length),
        query_ptr,
        query_len,
    )


def console_collect_filtered(
    state: EditorWorldState,
    mut out_indices: StaticTuple[Int, LOG_CAP],
) -> Int:
    """Collects ring-buffer indices matching state.ux.log_filter and state.log_query."""
    var total = editor_log_count(state)
    var q_ptr = Pointer(to=state.log_query).unsafe_bitcast[UInt8]().as_unsafe_any_origin()
    var q_len = Int(state.log_query_len)
    var hits = 0
    for i in range(total):
        var line = editor_log_at(state, i)
        if console_line_matches(line, state.ux.log_filter, q_ptr, q_len):
            out_indices[hits] = i
            hits += 1
    return hits


def console_level_counts(state: EditorWorldState) -> StaticTuple[UInt32, 3]:
    """Counts retained (INFO, WARN, ERR) entries in the Console ring buffer."""
    var counts = StaticTuple[UInt32, 3](fill=0)
    var total = editor_log_count(state)
    for i in range(total):
        match LogLevel.from_u8(editor_log_at(state, i).level):
            case LogLevel.info: counts[0] += 1
            case LogLevel.warn: counts[1] += 1
            case LogLevel.err: counts[2] += 1
    return counts


def _draw_console_filter_bar(
    mut state: EditorWorldState,
    rect: UiRect,
    mut indices: StaticTuple[Int, LOG_CAP],
) -> Int:
    """Draws the Console level filter strip (ALL / INFO / WARN / ERR), search box, and Clear button."""
    var th = state.ui_ctx.theme
    ui_panel(state.ui_ctx, rect, th.bg_header, 0, 0, 0)
    var pad = th.pad_sm
    var bh = th.scaled(20.0)
    var by = rect.y + (rect.h - bh) * 0.5
    var x = rect.x + th.pad_md
    var counts = console_level_counts(state)

    var w_all = th.scaled(38.0)
    if ui_toggle_pill(state.ui_ctx, ui_id("con_flt_all"), UiRect(x, by, w_all, bh), String("ALL"), state.ux.log_filter == LogFilter.all):
        console_set_level_filter(state, LogFilter.all)
    x += w_all + th.pad_xs

    var w_info = th.scaled(44.0)
    if ui_toggle_pill(state.ui_ctx, ui_id("con_flt_info"), UiRect(x, by, w_info, bh), String("INFO"), state.ux.log_filter == LogFilter.info):
        console_set_level_filter(state, LogFilter.info)
    x += w_info + th.pad_xs

    var w_warn = th.scaled(52.0)
    var warn_active = state.ux.log_filter == LogFilter.warn
    var warn_col = th.warning if (warn_active or counts[1] > 0) else UInt32(0)
    if ui_toggle_pill(state.ui_ctx, ui_id("con_flt_warn"), UiRect(x, by, w_warn, bh), String("WARN"), warn_active, 0, warn_col):
        console_set_level_filter(state, LogFilter.warn)
    x += w_warn + th.pad_xs

    var w_err = th.scaled(44.0)
    var err_active = state.ux.log_filter == LogFilter.err
    var err_col = th.danger if (err_active or counts[2] > 0) else UInt32(0)
    if ui_toggle_pill(state.ui_ctx, ui_id("con_flt_err"), UiRect(x, by, w_err, bh), String("ERR"), err_active, 0, err_col):
        console_set_level_filter(state, LogFilter.err)
    x += w_err + pad

    var clear_w = th.scaled(64.0)
    var clear_r = UiRect(rect.x1() - th.pad_md - clear_w, by, clear_w, bh)
    var right_limit = clear_r.x - pad
    var qp = Pointer(to=state.log_query).unsafe_bitcast[UInt8]().unsafe_origin_cast[MutUntrackedOrigin]()
    var qw = min(th.scaled(220.0), right_limit - x)
    if qw >= th.scaled(72.0):
        var search = ui_text_input(state.ui_ctx, ui_id("log_search"), UiRect(x, by, qw, bh), qp, state.log_query_len, 64, String("Find in console"))
        if search.changed:
            state.console_scroll.scroll_y = 0.0
        x += qw + pad

    if clear_r.x >= x - pad:
        var clear_id = ui_id("con_clear_btn")
        if ui_toggle_pill(state.ui_ctx, clear_id, clear_r, String("Clear"), False, ICON_TRASH):
            console_clear_log(state)
        if state.ui_ctx.input.hot_id == clear_id:
            ui_tooltip(state.ui_ctx, clear_r, String("Clear console log"))

    _console_hairline(state, rect.x, rect.y1() - 1.0, rect.x1(), rect.y1(), th.border_subtle)
    return console_collect_filtered(state, indices)


def draw_console_panel(
    mut state: EditorWorldState,
    mut frame: FrameState,
    rect: UiRect,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Collapsible tabbed bottom drawer: filterable Console log | VFS Asset Browser | History."""
    if rect.h <= 1.0:
        return
    var th = state.ui_ctx.theme
    var s = th.dpi_scale
    var h_px = state.console_h * s
    if ui_splitter(state.ui_ctx, ui_id("split_console"), UiRect(rect.x, rect.y - 3.0, rect.w, 6.0), False, h_px, Float32(112.0) * s, Float32(480.0) * s, True):
        state.console_h = h_px / s
        state.layout_dirty = 1
    ui_panel(state.ui_ctx, rect, th.bg_panel, 0, 0, 0)
    _console_hairline(state, rect.x, rect.y, rect.x1(), rect.y + 1.0, th.border)

    var hdr_h = th.scaled(30.0)
    var pad = th.pad_sm
    var tx = rect.x + th.pad_md
    var ty = rect.y + (hdr_h - th.scaled(22.0)) * 0.5
    var th_btn = th.scaled(22.0)
    var tab_w = min(th.scaled(108.0), max(th.scaled(74.0), (rect.w - th.scaled(88)) / 3))
    if ui_toggle_pill(state.ui_ctx, ui_id("bot_tab_con"), UiRect(tx, ty, tab_w, th_btn), String("Console"), state.bottom_tab == BOTTOM_TAB_CONSOLE, ICON_CONSOLE):
        state.bottom_tab = BOTTOM_TAB_CONSOLE
        state.layout_dirty = 1
    tx += tab_w + th.pad_xs
    if ui_toggle_pill(state.ui_ctx, ui_id("bot_tab_ast"), UiRect(tx, ty, tab_w, th_btn), String("Assets"), state.bottom_tab == BOTTOM_TAB_ASSETS, ICON_ASSETS):
        state.bottom_tab = BOTTOM_TAB_ASSETS
        state.layout_dirty = 1
    tx += tab_w + pad
    if ui_toggle_pill(state.ui_ctx, ui_id("bot_history"), UiRect(tx, ty, tab_w, th_btn), String("History"), state.bottom_tab == BOTTOM_TAB_HISTORY, ICON_UNDO):
        state.bottom_tab = BOTTOM_TAB_HISTORY
        state.layout_dirty = 1
    tx += tab_w + pad
    var tab = BottomTab.from_u32(state.bottom_tab)

    var bsz = th.scaled(22.0)
    var bx = rect.x1() - th.pad_md - bsz * 2.0 - th.pad_xs
    var by = rect.y + (hdr_h - bsz) * 0.5
    if tab == BottomTab.console:
        if ui_icon_button(state.ui_ctx, ui_id("con_clear"), UiRect(bx, by, bsz, bsz), ICON_TRASH, False, 0, String("Clear console")):
            console_clear_log(state)
    if ui_icon_button(state.ui_ctx, ui_id("con_hide"), UiRect(bx + bsz + th.pad_xs, by, bsz, bsz), ICON_CARET_DOWN, False, 0, String("Hide drawer")):
        state.console_open = 0
        state.layout_dirty = 1
    _console_hairline(state, rect.x, rect.y + hdr_h, rect.x1(), rect.y + hdr_h + 1.0, th.border_subtle)

    var indices = StaticTuple[Int, LOG_CAP](fill=0)
    var n = 0
    var list_y = rect.y + hdr_h + 1.0
    if tab == BottomTab.console:
        var flt_h = th.scaled(26.0)
        n = _draw_console_filter_bar(state, UiRect(rect.x, list_y, rect.w, flt_h), indices)
        list_y += flt_h

    var summary = LabelText[40]()
    match tab:
        case BottomTab.assets: summary.text("Click to place or drag")
        case BottomTab.history:
            summary.u64(UInt64(max(0, Int(state.undo.cursor))))
            summary.text(" undo   ")
            summary.u64(UInt64(max(0, Int(state.undo.count - state.undo.cursor - 1))))
            summary.text(" redo")
        case BottomTab.console:
            var total = editor_log_count(state)
            summary.u64(UInt64(n))
            if n != total:
                summary.text("/")
                summary.u64(UInt64(total))
            summary.text(" events")
    if bx - tx > (th.scaled(160.0) if tab == BottomTab.assets else th.scaled(80.0)):
        ui_label_span(state.ui_ctx, UiRect(tx, rect.y, max(bx - tx - pad, Float32(0.0)), hdr_h), summary.span(), th.text_muted, th.font_sm)

    var list_vp = UiRect(rect.x, list_y, rect.w, max(rect.y1() - list_y, Float32(0.0)))
    match tab:
        case BottomTab.assets:
            draw_asset_browser_body(state, frame, list_vp, alloc_fn, free_fn)
            return
        case BottomTab.history:
            draw_history(state, list_vp)
            return
        case BottomTab.console: pass
    if n == 0:
        var empty_msg = String("No matching log entries") if editor_log_count(state) > 0 else String("Console empty")
        ui_label(state.ui_ctx, list_vp, empty_msg, th.text_muted, th.font_sm, False, True)
        return

    var line_h = th.scaled(18.0)
    # Clamp follow-tail against this frame's filtered log, including newly appended errors.
    state.console_scroll.content_height = Float32(n) * line_h + 2 * pad
    _ = ui_scroll_begin(state.ui_ctx, ui_id("console_scroll"), list_vp, state.console_scroll, Float32(0.0), pad)
    var first_vis = max(Int(state.console_scroll.scroll_y / line_h) - 1, 0)
    var last_vis = min(first_vis + Int(list_vp.h / line_h) + 3, n)
    if first_vis > 0:
        _ = ui_next_rect(state.ui_ctx, 0.0, Float32(first_vis) * line_h)
    for i in range(first_vis, last_vis):
        var ln = editor_log_at(state, indices[i])
        var r = ui_next_rect(state.ui_ctx, 0.0, line_h)
        var level = LogLevel.from_u8(ln.level)
        var ds = th.scaled(6.0)
        ui_panel(state.ui_ctx, UiRect(r.x + 2.0, r.y + (r.h - ds) * 0.5, ds, ds), level.color(th, th.border), 0, UInt8(Int(ds * 0.5)), 0)
        var time = LabelText[24]()
        time.f32(ln.time_s, 2); time.text("s")
        var t_x = r.x + ds + pad
        var t_w = th.scaled(64.0)
        ui_label_bytes(
            state.ui_ctx, UiRect(t_x, r.y, t_w, r.h), time.span().unsafe_ptr().as_unsafe_any_origin(), time.length,
            th.text_muted, th.font_sm, align_right=True,
        )
        var l_x = t_x + t_w + pad
        ui_label(state.ui_ctx, UiRect(l_x, r.y, th.scaled(40.0), r.h), level.title(), level.color(th, th.text_muted), th.font_sm)
        var m_x = l_x + th.scaled(40.0)
        var message = Span(unsafe_ptr=Pointer(to=ln.text).unsafe_bitcast[UInt8](), length=Int(ln.length))
        ui_label_span(state.ui_ctx, UiRect(m_x, r.y, max(r.x1() - m_x, Float32(0.0)), r.h), message, th.text_primary, th.font_sm)
    if last_vis < n:
        _ = ui_next_rect(state.ui_ctx, 0.0, Float32(n - last_vis) * line_h)
    ui_scroll_end(state.ui_ctx, state.console_scroll)
