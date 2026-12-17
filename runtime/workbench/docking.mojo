from std.utils import StaticTuple
from abi.host import (
    AI_STATE_ERROR,
    AI_STATE_IDLE,
    AI_STATE_STREAMING,
    AI_STATE_THINKING,
    AI_STATE_TOOL_WAIT,
    AllocPagesFn,
    FrameState,
    FreePagesFn,
    GpuTelemetry,
    VK_CAP_ASYNC_TRANSFER,
    VK_CAP_REBAR,
    VK_CAP_UMA_COHERENT,
    VkCaps,
)
from ui.ui import (
    ICON_AI_SPARK,
    ICON_ASSETS,
    ICON_CARET_DOWN,
    ICON_CLOSE,
    ICON_CONSOLE,
    ICON_GIZMO_MOVE,
    ICON_GIZMO_ROTATE,
    ICON_GIZMO_SCALE,
    ICON_GRID,
    ICON_KEYS,
    ICON_BRAND,
    ICON_MAXIMIZE,
    ICON_OPEN,
    ICON_PANEL_LEFT,
    ICON_PANEL_RIGHT,
    ICON_PAUSE,
    ICON_PLAY,
    ICON_PLUS,
    ICON_PROFILER,
    ICON_REDO,
    ICON_RESTORE,
    ICON_SAVE,
    ICON_SEARCH,
    ICON_SIRIUS,
    ICON_STOP,
    ICON_THEME_MOON,
    ICON_THEME_SUN,
    ICON_TRASH,
    ICON_UNDO,
    UI_BTN_LEFT,
    UIPrimitive,
    UiRect,
    UiTheme,
    ui_color_picker,
    ui_emit_icon_ctx,
    ui_icon_button,
    ui_id,
    ui_label,
    ui_measure_bytes_ctx,
    ui_next_rect,
    ui_overlay_begin,
    ui_overlay_end,
    ui_panel,
    ui_push_prim,
    ui_scroll_begin,
    ui_scroll_end,
    ui_segmented_3,
    ui_split_h,
    ui_splitter,
    ui_toggle_pill,
    ui_tooltip,
)
from workbench.asset_browser import draw_asset_browser_body
from workbench.history import draw_history
from workbench.documents import run_file_action, draw_document_name
from workbench.project_updates import draw_update_button
from workbench.state import LOG_CAP, ascii_contains_ci
from ui.ui import ui_text_input
from workbench.commands import (
    CMD_FLAG_HAS_ACCENT,
    CMD_FLAG_HAS_LIGHT,
    CMD_LOAD_SCENE,
    CMD_PLAY_STOP,
    CMD_PLAY_TOGGLE,
    CMD_REDO,
    CMD_SAVE_SCENE,
    CMD_SET_SIRIUS_GI,
    CMD_SET_THEME,
    CMD_SET_VIEW_MODE,
    CMD_SRC_HUMAN,
    CMD_UNDO,
    EditorCommand,
    editor_dispatch_command,
)
from workbench.state import (
    BOTTOM_TAB_ASSETS,
    BOTTOM_TAB_CONSOLE, BOTTOM_TAB_HISTORY,
    EDITOR_MODE_EDIT,
    EDITOR_MODE_PAUSED,
    EDITOR_MODE_PLAY,
    GIZMO_MODE_MOVE,
    GIZMO_MODE_ROTATE,
    GIZMO_MODE_SCALE,
    LOG_ERR,
    LOG_WARN,
    VIEW_MODE_2D,
    VIEW_MODE_3D,
    EditorWorldState,
    editor_log_at,
    editor_log_count,
    editor_set_status,
    fmt_f32,
    fmt_str,
    fmt_u64,
    ui_label_bytes,
)
from workbench.undo import undo_can_redo, undo_can_undo


@fieldwise_init
struct DockLayout(TrivialRegisterPassable):
    """Dockable workbench geometry: topbar, collapsible/resizable side panels, viewport, AI panel, console, status bar."""
    var topbar: UiRect
    var left_panel: UiRect
    var left_splitter: UiRect
    var viewport: UiRect
    var right_splitter: UiRect
    var right_panel: UiRect
    var ai_splitter: UiRect
    var ai_panel: UiRect
    var console: UiRect
    var bottom_bar: UiRect


def compute_dock_layout(
    fb_w: Float32,
    fb_h: Float32,
    theme: UiTheme,
    left_w: Float32,
    right_w: Float32,
    ai_w: Float32,
    bottom_h: Float32,
    console_h: Float32 = 0.0,
    left_open: Bool = True,
    right_open: Bool = True,
    ai_open: Bool = False,
    viewport_maximized: Bool = False,
) -> DockLayout:
    var s = theme.dpi_scale
    var top_h = theme.topbar_height
    var bot_h = min(max(bottom_h * s, Float32(24.0)), Float32(96.0))
    var sp_w = theme.splitter_w

    var topbar = UiRect(0.0, 0.0, fb_w, top_h)
    var bottom = UiRect(0.0, max(fb_h - bot_h, top_h), fb_w, bot_h)
    var empty = UiRect.empty()

    if viewport_maximized:
        var full_vp = UiRect(0.0, top_h, fb_w, max(bottom.y - top_h, Float32(80.0)))
        return DockLayout(topbar, empty, empty, full_vp, empty, empty, empty, empty, empty, bottom)

    var con_px = min(max(console_h * s, Float32(0.0)), max(bottom.y - top_h - Float32(160.0) * s, Float32(0.0)))
    var console = UiRect(0.0, bottom.y - con_px, fb_w, con_px)
    var mid = UiRect(0.0, top_h, fb_w, max(console.y - top_h, Float32(80.0)))

    var min_l = Float32(210.0) * s
    var max_l = max(fb_w * Float32(0.30), min_l)
    var min_r = Float32(260.0) * s
    var max_r = max(fb_w * Float32(0.32), min_r)
    var min_a = Float32(280.0) * s
    var max_a = max(fb_w * Float32(0.38), min_a)

    var lw_px = min(max(left_w * s, min_l), max_l) if left_open else Float32(0.0)
    var rw_px = min(max(right_w * s, min_r), max_r) if right_open else Float32(0.0)
    var aw_px = min(max(ai_w * s, min_a), max_a) if ai_open else Float32(0.0)

    var n_splits = (1 if left_open else 0) + (1 if right_open else 0) + (1 if ai_open else 0)
    var min_vp = Float32(220.0) * s
    var total_side = lw_px + rw_px + aw_px
    var max_side = max(fb_w - Float32(n_splits) * sp_w - min_vp, Float32(0.0))
    if total_side > max_side and total_side > 1.0:
        var ratio = max_side / total_side
        lw_px *= ratio
        rw_px *= ratio
        aw_px *= ratio

    # Constrain the current frame without overwriting preferred dock widths.
    var rem = mid
    var left_panel = empty
    var left_splitter = empty
    if left_open:
        var sl = ui_split_h(rem, lw_px, sp_w)
        left_panel = sl.first
        left_splitter = sl.splitter
        rem = sl.second

    var ai_splitter = empty
    var ai_panel = empty
    if ai_open:
        var before_ai = max(rem.w - aw_px - sp_w, Float32(80.0))
        var sa = ui_split_h(rem, before_ai, sp_w)
        ai_splitter = sa.splitter
        ai_panel = sa.second
        rem = sa.first

    var right_splitter = empty
    var right_panel = empty
    if right_open:
        var vp_w = max(rem.w - rw_px - sp_w, Float32(80.0))
        var sr = ui_split_h(rem, vp_w, sp_w)
        right_splitter = sr.splitter
        right_panel = sr.second
        rem = sr.first

    return DockLayout(
        topbar,
        left_panel,
        left_splitter,
        rem,
        right_splitter,
        right_panel,
        ai_splitter,
        ai_panel,
        console,
        bottom,
    )


@always_inline
def _hairline(mut state: EditorWorldState, x0: Float32, y0: Float32, x1: Float32, y1: Float32, color: UInt32):
    var cl = state.ui_ctx.clip.current()
    ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(x0, y0, x1, y1, cl.x, cl.y, cl.x1(), cl.y1(), color, 0, 0, 0))


@always_inline
def _vsep(mut state: EditorWorldState, mut x: Float32, cy: Float32, tight: Bool = False):
    var h = state.ui_ctx.theme.scaled(16.0)
    var g = state.ui_ctx.theme.pad_xs if tight else state.ui_ctx.theme.pad_sm
    _hairline(state, x + g, cy - h * 0.5, x + g + 1.0, cy + h * 0.5, state.ui_ctx.theme.border)
    x += g * 2.0 + 1.0


def _tb_button(
    mut state: EditorWorldState, mut x: Float32, y: Float32, sz: Float32,
    id: UInt64, icon: UInt32, active: Bool, tip: String, color: UInt32 = 0,
) -> Bool:
    var hit = ui_icon_button(state.ui_ctx, id, UiRect(x, y, sz, sz), icon, active, color, tip)
    x += sz + state.ui_ctx.theme.pad_xs
    return hit


def _bar_action(
    mut state: EditorWorldState, mut x: Float32, y: Float32, sz: Float32,
    id: UInt64, icon: UInt32, label: String, units: Float32, tip: String,
    active: Bool = False, color: UInt32 = 0,
) -> Bool:
    """Keep button locations fixed across selection and tool changes."""
    var th = state.ui_ctx.theme
    var w = th.scaled(units) if units > 0 else min(sz, th.scaled(26))
    var r = UiRect(x, y, w, sz)
    x += w
    if units <= 0:
        return ui_icon_button(state.ui_ctx, id, r, icon, active, color, tip)
    x += th.scaled(2)
    var hit = ui_toggle_pill(state.ui_ctx, id, r, label, active, icon, color)
    if state.ui_ctx.input.hot_id == id:
        ui_tooltip(state.ui_ctx, r, tip)
    return hit


def draw_topbar(
    mut state: EditorWorldState,
    mut frame: FrameState,
    rect: UiRect,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Command bar: brand, file, history, transform modes, Sirius GI | transport | add, theme, accent."""
    var th = state.ui_ctx.theme
    ui_panel(state.ui_ctx, rect, th.bg_chrome, 0, 0, 0)
    _hairline(state, rect.x, rect.y1() - 1.0, rect.x1(), rect.y1(), th.border_subtle)
    var sz = th.scaled(24.0) if rect.w < th.scaled(1000.0) else th.scaled(28.0)
    var y = rect.y + (rect.h - sz) * 0.5
    var cy = rect.y + rect.h * 0.5
    var x = rect.x + th.pad_md

    var named_tools = rect.w >= th.scaled(1024)
    var file_width = Float32(66) if rect.w >= th.scaled(1440) else Float32(0)
    if _bar_action(state, x, y, sz, ui_id("tb_app_menu"), ICON_BRAND, String("File"),
                   Float32(56 if named_tools else 0), String("File menu"), state.app_menu_open != 0, th.text_primary):
        state.app_menu_open = 0 if state.app_menu_open != 0 else 1
        state.create_menu_open = 0
        state.add_comp_open = 0
        state.cmd_palette_open = 0
        state.layout_dirty = 1
    if _bar_action(state, x, y, sz, ui_id("tb_save"), ICON_SAVE, String("Save"), file_width, String("Save scene (Ctrl+S)")):
        run_file_action(state, frame, CMD_SAVE_SCENE, alloc_fn, free_fn)
    if _bar_action(state, x, y, sz, ui_id("tb_load"), ICON_OPEN, String("Open"), file_width, String("Open scene (Ctrl+O)")):
        run_file_action(state, frame, CMD_LOAD_SCENE, alloc_fn, free_fn)
    x += th.pad_xs

    var can_u = state.mode == EDITOR_MODE_EDIT and undo_can_undo(state.undo)
    var can_r = state.mode == EDITOR_MODE_EDIT and undo_can_redo(state.undo)
    if _bar_action(state, x, y, sz, ui_id("tb_undo"), ICON_UNDO, String(""), 0, String("Undo (Ctrl+Z)"), False, UInt32(0) if can_u else th.text_muted):
        if can_u:
            _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO, CMD_SRC_HUMAN), alloc_fn, free_fn)
    if _bar_action(state, x, y, sz, ui_id("tb_redo"), ICON_REDO, String(""), 0, String("Redo (Ctrl+Y)"), False, UInt32(0) if can_r else th.text_muted):
        if can_r:
            _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_REDO, CMD_SRC_HUMAN), alloc_fn, free_fn)
    _vsep(state, x, cy, True)

    if _bar_action(state, x, y, sz, ui_id("tb_move"), ICON_GIZMO_MOVE, String("Move"),
                   Float32(66 if named_tools else 0), String("Move (W)"), state.gizmo_mode == GIZMO_MODE_MOVE):
        state.gizmo_mode = GIZMO_MODE_MOVE
        state.layout_dirty = 1
    if _bar_action(state, x, y, sz, ui_id("tb_rot"), ICON_GIZMO_ROTATE, String("Rotate"),
                   Float32(74 if named_tools else 0), String("Rotate (E)"), state.gizmo_mode == GIZMO_MODE_ROTATE):
        state.gizmo_mode = GIZMO_MODE_ROTATE
        state.layout_dirty = 1
    if _bar_action(state, x, y, sz, ui_id("tb_scale"), ICON_GIZMO_SCALE, String("Scale"),
                   Float32(66 if named_tools else 0), String("Scale (R)"), state.gizmo_mode == GIZMO_MODE_SCALE):
        state.gizmo_mode = GIZMO_MODE_SCALE
        state.layout_dirty = 1
    _vsep(state, x, cy, True)

    if rect.w >= th.scaled(800.0):
        # 3D | 2D | UI scene viewport mode switcher (dispatches CMD_SET_VIEW_MODE)
        var seg_w = th.scaled(84.0)
        var vm = state.view_mode
        if ui_segmented_3(state.ui_ctx, ui_id("tb_vmode"), UiRect(x, y, seg_w, sz), String("3D"), String("2D"), String("UI"), vm):
            var vcmd = EditorCommand.make(CMD_SET_VIEW_MODE, CMD_SRC_HUMAN); vcmd.arg0 = vm
            _ = editor_dispatch_command(state, frame, vcmd, alloc_fn, free_fn)
        x += seg_w + th.pad_xs

        if _bar_action(state, x, y, sz, ui_id("tb_sirius"), ICON_SIRIUS, String(""), 0, String("Sirius GI (G)"), frame.sirius_guiding_enabled != 0):
            var gcmd = EditorCommand.make(CMD_SET_SIRIUS_GI, CMD_SRC_HUMAN); gcmd.arg0 = 2
            _ = editor_dispatch_command(state, frame, gcmd, alloc_fn, free_fn)
        if _bar_action(state, x, y, sz, ui_id("tb_lobes"), ICON_GRID, String(""), 0, String("Guide lobes (L)"), state.document.lobes != 0):
            state.document.lobes = 0 if state.document.lobes != 0 else 1
            state.layout_dirty = 1
        if _bar_action(state, x, y, sz, ui_id("tb_prof"), ICON_PROFILER, String(""), 0, String("GPU & ECS Profiler (P)"), state.profiler_open != 0):
            state.viewport_maximized = 0
            state.profiler_open = 0 if state.profiler_open != 0 else 1
            state.layout_dirty = 1
            editor_set_status(state, "GPU & ECS Profiler ON" if state.profiler_open != 0 else "GPU & ECS Profiler OFF")

    # Reserve both targets across mode changes, including the longer Resume label.
    var step = sz + th.pad_xs
    var sep_w = th.pad_sm * 2.0 + 1.0
    var create_width = Float32(76) if rect.w >= th.scaled(1280) else Float32(0)
    var panels_w = step * 6.0 + sep_w + (th.scaled(create_width + 2) if create_width > 0 else sz)
    var show_labels = x + th.pad_md + th.scaled(160.0) + th.pad_sm + panels_w + th.pad_md <= rect.x1()
    var play_w = th.scaled(88.0) if show_labels else sz
    var stop_w = th.scaled(68.0) if show_labels else sz
    var transport_w = play_w + th.pad_xs + stop_w
    var tx = max(rect.x + (rect.w - transport_w) * 0.5, x + th.pad_md)
    var play_r = UiRect(tx, y, play_w, sz)
    var stop_r = UiRect(play_r.x1() + th.pad_xs, y, stop_w, sz)
    var editing = state.mode == EDITOR_MODE_EDIT
    var playing = state.mode == EDITOR_MODE_PLAY
    var play_id = ui_id("tb_play") if editing else ui_id("tb_pause")
    var icon = ICON_PAUSE if playing else ICON_PLAY
    var toggle: Bool
    var tip = String("Play (Space)") if editing else (String("Pause (Space)") if playing else String("Resume (Space)"))
    if show_labels:
        var label = String("Play") if editing else (String("Pause") if playing else String("Resume"))
        toggle = ui_toggle_pill(state.ui_ctx, play_id, play_r, label, True, icon, th.warning if playing else th.accent)
        if state.ui_ctx.input.hot_id == play_id:
            ui_tooltip(state.ui_ctx, play_r, tip)
    else:
        toggle = ui_icon_button(state.ui_ctx, play_id, play_r, icon, playing, th.accent, tip)
    if toggle:
        _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_PLAY_TOGGLE, CMD_SRC_HUMAN), alloc_fn, free_fn)

    if editing:
        # Draw disabled Stop without registering a mouse target.
        var side = th.font_md
        var ix = stop_r.x + (th.pad_sm if show_labels else (sz - side) * 0.5)
        if show_labels:
            ui_panel(state.ui_ctx, stop_r, th.bg_chrome, th.border_subtle, th.radius_sm, th.border_px)
            var lx = ix + side + th.pad_xs
            ui_label(state.ui_ctx, UiRect(lx, y, stop_r.x1() - lx, sz), String("Stop"), th.text_muted, th.font_sm)
        _ = ui_emit_icon_ctx(state.ui_ctx, ix, cy - side * 0.5, side, ICON_STOP, th.text_muted, stop_r)
    else:
        var stop: Bool
        if show_labels:
            stop = ui_toggle_pill(state.ui_ctx, ui_id("tb_stop"), stop_r, String("Stop"), False, ICON_STOP)
            if state.ui_ctx.input.hot_id == ui_id("tb_stop"):
                ui_tooltip(state.ui_ctx, stop_r, String("Stop (Esc)"))
        else:
            stop = ui_icon_button(state.ui_ctx, ui_id("tb_stop"), stop_r, ICON_STOP, False, th.danger, String("Stop (Esc)"))
        if stop:
            _ = editor_dispatch_command(state, frame, EditorCommand.make(CMD_PLAY_STOP, CMD_SRC_HUMAN), alloc_fn, free_fn)

    # Right group: panels | palette + create | theme + accent + shortcuts.
    var pick_w = th.scaled(104.0)
    var total_rw = panels_w + step * 2.0 + pick_w + th.pad_xs + sep_w
    var compact = stop_r.x1() + th.pad_sm + total_rw + th.pad_md > rect.x1()
    if compact:
        total_rw = panels_w
    var rx = max(rect.x1() - th.pad_md - total_rw, stop_r.x1() + th.pad_sm)
    if rx + total_rw > rect.x1():
        return

    var assets_vis = state.console_open != 0 and state.bottom_tab == BOTTOM_TAB_ASSETS
    if _tb_button(state, rx, y, sz, ui_id("tb_assets"), ICON_ASSETS, assets_vis, String("Asset Browser  B")):
        if assets_vis:
            state.console_open = 0
        else:
            state.console_open = 1
            state.bottom_tab = BOTTOM_TAB_ASSETS
        state.layout_dirty = 1
    if _tb_button(state, rx, y, sz, ui_id("tb_left_pan"), ICON_PANEL_LEFT, state.left_collapsed == 0 and state.viewport_maximized == 0, String("Scene Tree  Ctrl+1")):
        state.viewport_maximized = 0
        state.left_collapsed = 0 if state.left_collapsed != 0 else 1
        state.layout_dirty = 1
    if _tb_button(state, rx, y, sz, ui_id("tb_right_pan"), ICON_PANEL_RIGHT, state.right_collapsed == 0 and state.viewport_maximized == 0, String("Inspector  Ctrl+2")):
        state.viewport_maximized = 0
        state.right_collapsed = 0 if state.right_collapsed != 0 else 1
        state.layout_dirty = 1
    var is_max = state.viewport_maximized != 0
    if _tb_button(state, rx, y, sz, ui_id("tb_max_vp"), ICON_RESTORE if is_max else ICON_MAXIMIZE, is_max, String("Restore Layout  F11") if is_max else String("Maximize Scene  F11")):
        state.viewport_maximized = 0 if is_max else 1
        state.layout_dirty = 1
        editor_set_status(state, "Viewport maximized" if state.viewport_maximized != 0 else "Layout restored")
    if _tb_button(state, rx, y, sz, ui_id("tb_ai"), ICON_AI_SPARK, state.ai.open != 0 and state.viewport_maximized == 0, String("AI Assistant  Ctrl+I"), th.accent if state.ai.open != 0 else UInt32(0)):
        state.viewport_maximized = 0
        state.ai.open = 0 if state.ai.open != 0 else 1
        state.layout_dirty = 1
        editor_set_status(state, "AI Assistant opened" if state.ai.open != 0 else "AI Assistant hidden")
    _vsep(state, rx, cy)

    if _tb_button(state, rx, y, sz, ui_id("tb_cmd_pal"), ICON_SEARCH, state.cmd_palette_open != 0, String("Command Palette  Ctrl+K")):
        state.cmd_palette_open = 0 if state.cmd_palette_open != 0 else 1
        state.cmd_palette_len = 0
        state.app_menu_open = 0
        state.create_menu_open = 0
        state.layout_dirty = 1
    if _bar_action(state, rx, y, sz, ui_id("tb_add"), ICON_PLUS, String("Create"), create_width,
                   String("Create a mesh, light, camera or group"), state.create_menu_open != 0):
        state.create_menu_open = 0 if state.create_menu_open != 0 else 1
        state.app_menu_open = 0
        state.layout_dirty = 1
    if compact:
        return
    _vsep(state, rx, cy)

    var light = th.is_light
    if _tb_button(state, rx, y, sz, ui_id("tb_theme"), ICON_THEME_MOON if light else ICON_THEME_SUN, False, String("Dark theme  T") if light else String("Light theme  T")):
        var tcmd = EditorCommand.make(CMD_SET_THEME, CMD_SRC_HUMAN); tcmd.flags = CMD_FLAG_HAS_LIGHT; tcmd.arg0 = 0 if light else 1
        _ = editor_dispatch_command(state, frame, tcmd, alloc_fn, free_fn)
    var acc_col = th.accent
    if ui_color_picker(state.ui_ctx, ui_id("tb_accent_pick"), UiRect(rx, y, pick_w, sz), acc_col, state.accent_picker):
        var acmd = EditorCommand.make(CMD_SET_THEME, CMD_SRC_HUMAN); acmd.flags = CMD_FLAG_HAS_ACCENT; acmd.arg1 = acc_col
        _ = editor_dispatch_command(state, frame, acmd, alloc_fn, free_fn)
    rx += pick_w + th.pad_xs
    if _tb_button(state, rx, y, sz, ui_id("tb_keys"), ICON_KEYS, state.shortcuts_open != 0, String("Shortcuts  F1")):
        state.shortcuts_open = 0 if state.shortcuts_open != 0 else 1
        state.layout_dirty = 1


def draw_splitters_and_viewport_hole(mut state: EditorWorldState, layout: DockLayout, fb_w: Float32):
    """Draws resizable dock splitters (Scene Tree, Inspector, AI Panel) and punches the central Vulkan viewport hole."""
    var s = state.ui_ctx.theme.dpi_scale
    if not layout.left_splitter.is_empty():
        var lw_px = layout.left_panel.w
        if ui_splitter(state.ui_ctx, ui_id("split_left"), layout.left_splitter, True, lw_px, Float32(210.0) * s, max(fb_w * Float32(0.30), Float32(210.0) * s), False):
            state.left_w = lw_px / s
            state.layout_dirty = 1
    if not layout.right_splitter.is_empty():
        var rw_px = layout.right_panel.w
        if ui_splitter(state.ui_ctx, ui_id("split_right"), layout.right_splitter, True, rw_px, Float32(260.0) * s, max(fb_w * Float32(0.32), Float32(260.0) * s), True):
            state.right_w = rw_px / s
            state.layout_dirty = 1
    if not layout.ai_splitter.is_empty():
        var aw_px = layout.ai_panel.w
        if ui_splitter(state.ui_ctx, ui_id("split_ai"), layout.ai_splitter, True, aw_px, Float32(280.0) * s, max(fb_w * Float32(0.38), Float32(280.0) * s), True):
            state.ai.panel_w = aw_px / s
            state.layout_dirty = 1

    var vp = layout.viewport
    var th = state.ui_ctx.theme
    var vp_border = th.accent if state.mode == EDITOR_MODE_PLAY else (th.warning if state.mode == EDITOR_MODE_PAUSED else th.border_subtle)
    var vp_bpx = UInt8(1) if state.mode == EDITOR_MODE_EDIT else UInt8(min(max(Int(Float32(2.0) * s + 0.5), 2), 6))
    ui_push_prim(state.ui_ctx, UIPrimitive.viewport_hole(vp.x, vp.y, vp.x1(), vp.y1(), vp_border, vp_bpx))


def _draw_shortcut_row(mut state: EditorWorldState, x: Float32, y: Float32, w: Float32, h: Float32, key_lbl: String, desc: String):
    var th = state.ui_ctx.theme
    var kw = th.scaled(104.0)
    var kr = UiRect(x, y + th.scaled(2.0), kw, max(h - th.scaled(4.0), Float32(14.0)))
    ui_panel(state.ui_ctx, kr, th.bg_card, th.border_subtle, th.radius_sm, th.border_px)
    ui_label(state.ui_ctx, kr, key_lbl, th.accent, th.font_sm, False, True)
    ui_label(state.ui_ctx, UiRect(x + kw + th.pad_sm, y, max(w - kw - th.pad_sm, Float32(40.0)), h), desc, th.text_primary, th.font_sm)


def draw_shortcuts_overlay(mut state: EditorWorldState, fb_w: Float32, fb_h: Float32):
    """Floating Fluent Keyboard Shortcuts reference overlay toggled with F1."""
    if state.shortcuts_open == 0:
        return
    var th = state.ui_ctx.theme
    ui_overlay_begin(state.ui_ctx)
    var mw = min(th.scaled(620.0), fb_w - th.scaled(32.0))
    var mh = min(th.scaled(368.0), fb_h - th.scaled(48.0))
    var modal = UiRect((fb_w - mw) * 0.5, (fb_h - mh) * 0.5, mw, mh)
    ui_panel(state.ui_ctx, modal, th.bg_overlay, th.border, th.radius_lg, th.border_px, th.shadow_px)

    var pad = th.pad_md
    var hdr_h = th.scaled(34.0)
    ui_label(state.ui_ctx, UiRect(modal.x + pad, modal.y, mw - pad * 2.0, hdr_h), String("KEYBOARD SHORTCUTS"), th.text_primary, th.font_md)
    var bsz = th.scaled(24.0)
    if ui_icon_button(state.ui_ctx, ui_id("sc_close"), UiRect(modal.x1() - pad - bsz, modal.y + (hdr_h - bsz) * 0.5, bsz, bsz), ICON_CLOSE, False, 0, String("Close  Esc")):
        state.shortcuts_open = 0
        state.layout_dirty = 1
    _hairline(state, modal.x, modal.y + hdr_h, modal.x1(), modal.y + hdr_h + 1.0, th.border_subtle)

    var col_w = (mw - pad * 3.0) * 0.5
    var rh = th.scaled(26.0)
    var y0 = modal.y + hdr_h + th.pad_sm
    var x0 = modal.x + pad
    var x1 = x0 + col_w + pad

    _draw_shortcut_row(state, x0, y0 + rh * 0.0, col_w, rh, String("W / E / R"), String("Move / Rotate / Scale gizmo"))
    _draw_shortcut_row(state, x0, y0 + rh * 1.0, col_w, rh, String("RMB + WASD/QE"), String("Orbit & fly 3D camera"))
    _draw_shortcut_row(state, x0, y0 + rh * 2.0, col_w, rh, String("MMB / Wheel"), String("Pan & zoom (3D / 2D)"))
    _draw_shortcut_row(state, x0, y0 + rh * 3.0, col_w, rh, String("F"), String("Focus selected entity"))
    _draw_shortcut_row(state, x0, y0 + rh * 4.0, col_w, rh, String("N / Ctrl+D / Del"), String("Spawn / Duplicate / Delete"))
    _draw_shortcut_row(state, x0, y0 + rh * 5.0, col_w, rh, String("Ctrl+Z / Ctrl+Y"), String("Undo / Redo snapshot"))
    _draw_shortcut_row(state, x0, y0 + rh * 6.0, col_w, rh, String("Ctrl+S / Ctrl+O"), String("Save / Load .mscene"))
    _draw_shortcut_row(state, x0, y0 + rh * 7.0, col_w, rh, String("Space / Esc"), String("Play / Pause / Stop PIE"))
    _draw_shortcut_row(state, x0, y0 + rh * 8.0, col_w, rh, String("G / L"), String("Sirius GI / 4x4 Guide lobes"))
    _draw_shortcut_row(state, x0, y0 + rh * 9.0, col_w, rh, String("T"), String("Toggle Dark / Light theme"))

    _draw_shortcut_row(state, x1, y0 + rh * 0.0, col_w, rh, String("Ctrl+K"), String("Bilingual Command Palette"))
    _draw_shortcut_row(state, x1, y0 + rh * 1.0, col_w, rh, String("Ctrl+I"), String("Toggle AI Assistant panel"))
    _draw_shortcut_row(state, x1, y0 + rh * 2.0, col_w, rh, String("Enter / Ctrl+Ent"), String("Send / Steer AI prompt"))
    _draw_shortcut_row(state, x1, y0 + rh * 3.0, col_w, rh, String("F11 / Shift+Spc"), String("Maximize / Restore viewport"))
    _draw_shortcut_row(state, x1, y0 + rh * 4.0, col_w, rh, String("Ctrl+1 / 2 / 3"), String("Scene / Inspector / Assets"))
    _draw_shortcut_row(state, x1, y0 + rh * 5.0, col_w, rh, String("2 / 3"), String("Switch 2D Ortho / 3D Persp"))
    _draw_shortcut_row(state, x1, y0 + rh * 6.0, col_w, rh, String("` / B"), String("Console / Asset Browser"))
    _draw_shortcut_row(state, x1, y0 + rh * 7.0, col_w, rh, String("P"), String("Toggle GPU & ECS Profiler"))
    _draw_shortcut_row(state, x1, y0 + rh * 8.0, col_w, rh, String("F1"), String("Toggle this shortcuts panel"))
    _draw_shortcut_row(state, x1, y0 + rh * 9.0, col_w, rh, String("Drag Splitters"), String("Resize all docked panels"))

    if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT) and not modal.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y):
        state.shortcuts_open = 0
        state.layout_dirty = 1
    ui_overlay_end(state.ui_ctx)


def draw_console_panel(
    mut state: EditorWorldState,
    mut frame: FrameState,
    rect: UiRect,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Collapsible tabbed bottom drawer: Console log ring buffer | VFS Asset Browser."""
    if rect.h <= 1.0:
        return
    var th = state.ui_ctx.theme
    var s = th.dpi_scale
    var h_px = state.console_h * s
    if ui_splitter(state.ui_ctx, ui_id("split_console"), UiRect(rect.x, rect.y - 3.0, rect.w, 6.0), False, h_px, Float32(112.0) * s, Float32(480.0) * s, True):
        state.console_h = h_px / s
        state.layout_dirty = 1
    ui_panel(state.ui_ctx, rect, th.bg_panel, 0, 0, 0)
    _hairline(state, rect.x, rect.y, rect.x1(), rect.y + 1.0, th.border)

    var hdr_h = th.scaled(30.0)
    var pad = th.pad_sm
    var n = editor_log_count(state)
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
    var indices = StaticTuple[Int, LOG_CAP](fill=0)
    if state.bottom_tab == BOTTOM_TAB_CONSOLE:
        var qp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=state.log_query)))
        var qw = min(th.scaled(216), rect.x1() - tx - th.scaled(156))
        if qw >= th.scaled(72):
            var search = ui_text_input(state.ui_ctx, ui_id("log_search"), UiRect(tx, ty, qw, th_btn), qp, state.log_query_len, 64, String("Find in console"))
            if search.changed:
                state.console_scroll.scroll_y = 0
            tx += qw + pad
        var hits = 0
        for i in range(n):
            var line = editor_log_at(state, i)
            if ascii_contains_ci(
                Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=line.text))), Int(line.length),
                Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(qp)), Int(state.log_query_len),
            ):
                indices[hits] = i
                hits += 1
        n = hits
    var cbuf = Array[UInt8, 32](fill=0)
    var cp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(cbuf.unsafe_ptr()))
    var cn = 0
    if state.bottom_tab == BOTTOM_TAB_ASSETS:
        fmt_str(cp, cn, 32, "Click to place or drag")
    elif state.bottom_tab == BOTTOM_TAB_HISTORY:
        fmt_u64(cp, cn, 32, UInt64(max(0, Int(state.undo.cursor))))
        fmt_str(cp, cn, 32, " undo   ")
        fmt_u64(cp, cn, 32, UInt64(max(0, Int(state.undo.count - state.undo.cursor - 1))))
        fmt_str(cp, cn, 32, " redo")
    else:
        fmt_u64(cp, cn, 32, UInt64(n)); fmt_str(cp, cn, 32, " events")
    if rect.x1() - tx > (th.scaled(238.0) if state.bottom_tab == BOTTOM_TAB_ASSETS else th.scaled(116.0)):
        ui_label_bytes(state.ui_ctx, UiRect(tx, rect.y, th.scaled(220.0), hdr_h), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(cp)), cn, th.text_muted, th.font_sm)
    _ = cbuf.unsafe_ptr()

    var bsz = th.scaled(22.0)
    var bx = rect.x1() - th.pad_md - bsz * 2.0 - th.pad_xs
    var by = rect.y + (hdr_h - bsz) * 0.5
    if state.bottom_tab == BOTTOM_TAB_CONSOLE:
        if ui_icon_button(state.ui_ctx, ui_id("con_clear"), UiRect(bx, by, bsz, bsz), ICON_TRASH, False, 0, String("Clear console")):
            state.log_total = 0
            n = 0
            state.layout_dirty = 1
    if ui_icon_button(state.ui_ctx, ui_id("con_hide"), UiRect(bx + bsz + th.pad_xs, by, bsz, bsz), ICON_CARET_DOWN, False, 0, String("Hide drawer")):
        state.console_open = 0
        state.layout_dirty = 1
    _hairline(state, rect.x, rect.y + hdr_h, rect.x1(), rect.y + hdr_h + 1.0, th.border_subtle)

    var list_vp = UiRect(rect.x, rect.y + hdr_h + 1.0, rect.w, max(rect.h - hdr_h - 1.0, Float32(0.0)))
    if state.bottom_tab == BOTTOM_TAB_ASSETS:
        draw_asset_browser_body(state, frame, list_vp, alloc_fn, free_fn)
        return
    if state.bottom_tab == BOTTOM_TAB_HISTORY:
        draw_history(state, list_vp)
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
        var dot = th.danger if ln.level == LOG_ERR else (th.warning if ln.level == LOG_WARN else th.border)
        var ds = th.scaled(6.0)
        ui_panel(state.ui_ctx, UiRect(r.x + 2.0, r.y + (r.h - ds) * 0.5, ds, ds), dot, 0, UInt8(Int(ds * 0.5)), 0)
        var tbuf = Array[UInt8, 24](fill=0)
        var tp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(tbuf.unsafe_ptr()))
        var tn = 0
        fmt_f32(tp, tn, 24, ln.time_s, 2); fmt_str(tp, tn, 24, "s")
        var t_x = r.x + ds + pad
        var t_w = th.scaled(64.0)
        ui_label_bytes(state.ui_ctx, UiRect(t_x, r.y, t_w, r.h), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(tp)), tn, th.text_muted, th.font_sm, True, False)
        _ = tbuf.unsafe_ptr()
        var lvl = String("ERR") if ln.level == LOG_ERR else (String("WARN") if ln.level == LOG_WARN else String("INFO"))
        var l_x = t_x + t_w + pad
        ui_label(state.ui_ctx, UiRect(l_x, r.y, th.scaled(40.0), r.h), lvl, th.text_muted, th.font_sm)
        var m_x = l_x + th.scaled(40.0)
        ui_label_bytes(
            state.ui_ctx, UiRect(m_x, r.y, max(r.x1() - m_x, Float32(0.0)), r.h),
            Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=ln.text))), Int(ln.length),
            th.text_primary, th.font_sm,
        )
    if last_vis < n:
        _ = ui_next_rect(state.ui_ctx, 0.0, Float32(n - last_vis) * line_h)
    ui_scroll_end(state.ui_ctx, state.console_scroll)


def draw_status_bar(
    mut state: EditorWorldState,
    frame: FrameState,
    caps: VkCaps,
    rect: UiRect,
):
    """Status bar: Console toggle, mode indicator, ECS/UploadRing stats, transfer tier, UI budget, last message."""
    var th = state.ui_ctx.theme
    ui_panel(state.ui_ctx, rect, th.bg_chrome, 0, 0, 0)
    _hairline(state, rect.x, rect.y, rect.x1(), rect.y + 1.0, th.border_subtle)
    var pad = th.pad_sm
    var bsz = max(rect.h - th.scaled(6.0), Float32(16.0))
    var x = rect.x + th.pad_xs
    var con_on = state.console_open != 0 and state.bottom_tab == BOTTOM_TAB_CONSOLE
    if ui_icon_button(state.ui_ctx, ui_id("sb_console"), UiRect(x, rect.y + (rect.h - bsz) * 0.5, bsz, bsz), ICON_CONSOLE, con_on, 0, String("Console  `")):
        if con_on:
            state.console_open = 0
        else:
            state.console_open = 1
            state.bottom_tab = BOTTOM_TAB_CONSOLE
            state.console_scroll.scroll_y = 1e9
        state.layout_dirty = 1
    x += bsz + th.pad_xs
    var ast_on = state.console_open != 0 and state.bottom_tab == BOTTOM_TAB_ASSETS
    if ui_icon_button(state.ui_ctx, ui_id("sb_assets"), UiRect(x, rect.y + (rect.h - bsz) * 0.5, bsz, bsz), ICON_ASSETS, ast_on, 0, String("Asset Browser  B")):
        if ast_on:
            state.console_open = 0
        else:
            state.console_open = 1
            state.bottom_tab = BOTTOM_TAB_ASSETS
        state.layout_dirty = 1
    x += bsz + th.pad_xs
    if ui_icon_button(state.ui_ctx, ui_id("sb_prof"), UiRect(x, rect.y + (rect.h - bsz) * 0.5, bsz, bsz), ICON_PROFILER, state.profiler_open != 0, 0, String("GPU & ECS Profiler  P")):
        state.viewport_maximized = 0
        state.profiler_open = 0 if state.profiler_open != 0 else 1
        state.layout_dirty = 1
    x += bsz + pad

    var mode_col = th.accent if state.mode == EDITOR_MODE_PLAY else (th.warning if state.mode == EDITOR_MODE_PAUSED else th.text_muted)
    var mode_lbl = String("Playing") if state.mode == EDITOR_MODE_PLAY else (String("Paused") if state.mode == EDITOR_MODE_PAUSED else String("Edit"))
    var ds = th.scaled(7.0)
    ui_panel(state.ui_ctx, UiRect(x, rect.y + (rect.h - ds) * 0.5, ds, ds), mode_col, 0, UInt8(Int(ds * 0.5)), 0)
    x += ds + th.pad_xs
    var mode_w = th.scaled(56.0)
    ui_label(state.ui_ctx, UiRect(x, rect.y, mode_w, rect.h), mode_lbl, th.text_secondary, th.font_sm)
    x += mode_w
    x += draw_update_button(state, frame, UiRect(x, rect.y, rect.x1() - x, rect.h))
    var right_msg_w = min(th.scaled(260.0), rect.w * Float32(0.4))
    if state.document.project.length > 0 and not state.undo.failed:
        right_msg_w = min(right_msg_w, max(Float32(0), rect.x1() - x - th.scaled(360)))
    var title_w = max(Float32(0), rect.x1() - x - right_msg_w - th.pad_md - pad)
    x += draw_document_name(state, frame, UiRect(x, rect.y, title_w, rect.h))

    var sbuf = Array[UInt8, 128](fill=0)
    var sp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(sbuf.unsafe_ptr()))
    var sn = 0
    fmt_str(sp, sn, 128, "ENT "); fmt_u64(sp, sn, 128, UInt64(state.ecs.alive_entity_count))
    fmt_str(sp, sn, 128, "   ARCH "); fmt_u64(sp, sn, 128, UInt64(state.ecs.archetype_count))
    fmt_str(sp, sn, 128, "   GPU "); fmt_u64(sp, sn, 128, UInt64(state.ecs.active_gpu_count))
    fmt_str(sp, sn, 128, "   PKTS "); fmt_u64(sp, sn, 128, UInt64(frame.dirty_packet_count))
    fmt_str(sp, sn, 128, "   ")
    if (caps.transfer_caps & VK_CAP_UMA_COHERENT) != 0:
        fmt_str(sp, sn, 128, "UMA")
    elif (caps.transfer_caps & VK_CAP_REBAR) != 0:
        fmt_str(sp, sn, 128, "ReBAR")
    elif (caps.transfer_caps & VK_CAP_ASYNC_TRANSFER) != 0:
        fmt_str(sp, sn, 128, "ASYNC")
    else:
        fmt_str(sp, sn, 128, "STAGED")
    fmt_str(sp, sn, 128, "   UI "); fmt_u64(sp, sn, 128, UInt64(state.ui_ctx.prim_count))
    fmt_str(sp, sn, 128, "/"); fmt_u64(sp, sn, 128, UInt64(state.ui_ctx.out_cap))
    fmt_str(sp, sn, 128, "   ")
    fmt_str(sp, sn, 128, "3D" if state.view_mode == VIEW_MODE_3D else ("2D" if state.view_mode == VIEW_MODE_2D else "UI"))
    if frame.gpu_telemetry_ptr != 0:
        var gt = Pointer[GpuTelemetry, ImmutAnyOrigin](unsafe_from_address=Int(frame.gpu_telemetry_ptr))[]
        if gt.telemetry_valid != 0:
            fmt_str(sp, sn, 128, "   "); fmt_f32(sp, sn, 128, gt.total_gpu_us * Float32(0.001), 2); fmt_str(sp, sn, 128, "ms ")
            fmt_str(sp, sn, 128, "RT-1" if gt.rt_enabled != 0 else "T0")
    if state.ai.last_status.total_tokens > 0 or state.ai.last_status.state != AI_STATE_IDLE or state.ai.last_status.queued_count > 0:
        fmt_str(sp, sn, 128, "   AI:")
        var ast = state.ai.last_status.state
        fmt_str(sp, sn, 128, "THINK" if ast == AI_STATE_THINKING else ("STREAM" if ast == AI_STATE_STREAMING else ("TOOL" if ast == AI_STATE_TOOL_WAIT else ("ERR" if ast == AI_STATE_ERROR else "OK"))))
        if state.ai.last_status.queued_count > 0:
            fmt_str(sp, sn, 128, " Q"); fmt_u64(sp, sn, 128, UInt64(state.ai.last_status.queued_count))
        if state.ai.last_status.total_tokens > 0:
            fmt_str(sp, sn, 128, " "); fmt_u64(sp, sn, 128, UInt64(state.ai.last_status.total_tokens)); fmt_str(sp, sn, 128, "tok")
    fmt_str(sp, sn, 128, "   R"); fmt_u64(sp, sn, 128, UInt64(state.reload_count))

    var stat_w = rect.x1() - th.pad_md - right_msg_w - x - pad * 2
    var stats = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(sp))
    # Drop whole counters before a narrow window can slice a value in half.
    if ui_measure_bytes_ctx(state.ui_ctx, stats, sn, th.font_sm) > stat_w:
        sn = 0
        fmt_str(sp, sn, 128, "Objects "); fmt_u64(sp, sn, 128, UInt64(state.ecs.alive_entity_count))
        fmt_str(sp, sn, 128, "    UI "); fmt_u64(sp, sn, 128, UInt64(state.ui_ctx.prim_count))
        fmt_str(sp, sn, 128, " / "); fmt_u64(sp, sn, 128, UInt64(state.ui_ctx.out_cap))
    if ui_measure_bytes_ctx(state.ui_ctx, stats, sn, th.font_sm) <= stat_w:
        ui_label_bytes(
            state.ui_ctx, UiRect(x + pad, rect.y, stat_w, rect.h),
            stats, sn, th.text_muted, th.font_sm,
        )
    _ = sbuf.unsafe_ptr()

    if state.undo.failed:
        ui_label(state.ui_ctx, UiRect(rect.x1() - right_msg_w - th.pad_md, rect.y, right_msg_w, rect.h), String("Edit outside history. Save now"), th.danger, th.font_sm)
    elif state.status_len > 0:
        var msg_r = UiRect(rect.x1() - right_msg_w - th.pad_md, rect.y, right_msg_w, rect.h)
        ui_label_bytes(
            state.ui_ctx, msg_r,
            Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=state.status_buf))),
            Int(state.status_len), th.text_secondary, th.font_sm, True, False,
        )
