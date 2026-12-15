from abi.host import (
    AllocPagesFn,
    FrameState,
    FreePagesFn,
    VK_CAP_ASYNC_TRANSFER,
    VK_CAP_REBAR,
    VK_CAP_UMA_COHERENT,
    VkCaps,
)
from ui.ui import (
    ICON_ACCENT_DOT,
    ICON_CARET_DOWN,
    ICON_CONSOLE,
    ICON_GIZMO_MOVE,
    ICON_GIZMO_ROTATE,
    ICON_GIZMO_SCALE,
    ICON_GRID,
    ICON_OPEN,
    ICON_PAUSE,
    ICON_PLAY,
    ICON_PLUS,
    ICON_REDO,
    ICON_SAVE,
    ICON_SIRIUS,
    ICON_STOP,
    ICON_THEME_MOON,
    ICON_THEME_SUN,
    ICON_TRASH,
    ICON_UNDO,
    UIPrimitive,
    UiRect,
    UiTheme,
    ui_emit_icon_ctx,
    ui_icon_button,
    ui_id,
    ui_label,
    ui_measure_text_px,
    ui_next_rect,
    ui_panel,
    ui_push_prim,
    ui_scroll_begin,
    ui_scroll_end,
    ui_split_h,
    ui_splitter,
)
from editor.play_session import (
    pie_enter,
    pie_stop,
    pie_toggle_pause,
    scene_load_default,
    scene_save_default,
)
from editor.scene_tree import scene_spawn_entity
from editor.state import (
    EDITOR_MODE_EDIT,
    EDITOR_MODE_PAUSED,
    EDITOR_MODE_PLAY,
    GIZMO_MODE_MOVE,
    GIZMO_MODE_ROTATE,
    GIZMO_MODE_SCALE,
    LOG_ERR,
    LOG_WARN,
    EditorWorldState,
    editor_cycle_accent,
    editor_log_at,
    editor_log_count,
    editor_set_status,
    editor_toggle_theme,
    fmt_f32,
    fmt_str,
    fmt_u64,
    ui_label_bytes,
)
from editor.undo import undo_apply_redo, undo_apply_undo, undo_can_redo, undo_can_undo


@fieldwise_init
struct DockLayout(TrivialRegisterPassable):
    """Dockable workbench geometry: topbar, side panels, viewport, optional console drawer, status bar."""
    var topbar: UiRect
    var left_panel: UiRect
    var left_splitter: UiRect
    var viewport: UiRect
    var right_splitter: UiRect
    var right_panel: UiRect
    var console: UiRect
    var bottom_bar: UiRect


def compute_dock_layout(
    fb_w: Float32,
    fb_h: Float32,
    theme: UiTheme,
    mut left_w: Float32,
    mut right_w: Float32,
    bottom_h: Float32,
    console_h: Float32 = 0.0,
) -> DockLayout:
    var s = theme.dpi_scale
    var top_h = theme.topbar_height
    var bot_h = min(max(bottom_h * s, Float32(24.0)), Float32(96.0))
    var sp_w = theme.splitter_w

    var min_l = Float32(220.0) * s
    var max_l = max(fb_w * Float32(0.32), min_l)
    var min_r = Float32(280.0) * s
    var max_r = max(fb_w * Float32(0.36), min_r)

    var lw_px = min(max(left_w * s, min_l), max_l)
    var rw_px = min(max(right_w * s, min_r), max_r)
    if lw_px + rw_px + sp_w * 2.0 + Float32(240.0) * s > fb_w:
        var avail = max(fb_w - sp_w * 2.0 - Float32(160.0), Float32(120.0))
        lw_px = avail * Float32(0.42)
        rw_px = avail * Float32(0.58)
    left_w = lw_px / s
    right_w = rw_px / s

    var topbar = UiRect(0.0, 0.0, fb_w, top_h)
    var bottom = UiRect(0.0, max(fb_h - bot_h, top_h), fb_w, bot_h)
    var con_px = min(max(console_h * s, Float32(0.0)), max(bottom.y - top_h - Float32(160.0) * s, Float32(0.0)))
    var console = UiRect(0.0, bottom.y - con_px, fb_w, con_px)
    var mid = UiRect(0.0, top_h, fb_w, max(console.y - top_h, Float32(80.0)))

    var s_left = ui_split_h(mid, lw_px, sp_w)
    var vp_w = max(s_left.second.w - rw_px - sp_w, Float32(120.0))
    var s_right = ui_split_h(s_left.second, vp_w, sp_w)

    return DockLayout(
        topbar,
        s_left.first,
        s_left.splitter,
        s_right.first,
        s_right.splitter,
        s_right.second,
        console,
        bottom,
    )


@always_inline
def _hairline(mut state: EditorWorldState, x0: Float32, y0: Float32, x1: Float32, y1: Float32, color: UInt32):
    var cl = state.ui_ctx.clip.current()
    ui_push_prim(state.ui_ctx, UIPrimitive.panel_clipped(x0, y0, x1, y1, cl.x, cl.y, cl.x1(), cl.y1(), color, 0, 0, 0))


@always_inline
def _vsep(mut state: EditorWorldState, mut x: Float32, cy: Float32):
    var h = state.ui_ctx.theme.scaled(16.0)
    var g = state.ui_ctx.theme.pad_sm
    _hairline(state, x + g, cy - h * 0.5, x + g + 1.0, cy + h * 0.5, state.ui_ctx.theme.border)
    x += g * 2.0 + 1.0


def _tb_button(
    mut state: EditorWorldState, mut x: Float32, y: Float32, sz: Float32,
    id: UInt64, icon: UInt32, active: Bool, tip: String, color: UInt32 = 0,
) -> Bool:
    var hit = ui_icon_button(state.ui_ctx, id, UiRect(x, y, sz, sz), icon, active, color, tip)
    x += sz + state.ui_ctx.theme.pad_xs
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
    var sz = th.scaled(28.0)
    var y = rect.y + (rect.h - sz) * 0.5
    var cy = rect.y + rect.h * 0.5
    var x = rect.x + th.pad_md

    # Brand: Sirius mark + wordmark
    var mark = th.font_lg
    _ = ui_emit_icon_ctx(state.ui_ctx, x, cy - mark * 0.5, mark, ICON_SIRIUS, th.accent, state.ui_ctx.clip.current())
    x += mark + th.pad_sm
    var brand_w = ui_measure_text_px(String("Malphas"), th.font_md)
    ui_label(state.ui_ctx, UiRect(x, rect.y, brand_w, rect.h), String("Malphas"), th.text_primary, th.font_md)
    x += brand_w
    _vsep(state, x, cy)

    if _tb_button(state, x, y, sz, ui_id("tb_save"), ICON_SAVE, False, String("Save  Ctrl+S")):
        _ = scene_save_default(state, frame, alloc_fn, free_fn)
        state.layout_dirty = 1
    if _tb_button(state, x, y, sz, ui_id("tb_load"), ICON_OPEN, False, String("Open  Ctrl+O")):
        _ = scene_load_default(state, frame, alloc_fn, free_fn)
        state.layout_dirty = 1
    _vsep(state, x, cy)

    var can_u = state.mode == EDITOR_MODE_EDIT and undo_can_undo(state.undo)
    var can_r = state.mode == EDITOR_MODE_EDIT and undo_can_redo(state.undo)
    if _tb_button(state, x, y, sz, ui_id("tb_undo"), ICON_UNDO, False, String("Undo  Ctrl+Z"), UInt32(0) if can_u else th.text_muted):
        if can_u and undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn):
            state.layout_dirty = 1
            editor_set_status(state, "Undo")
    if _tb_button(state, x, y, sz, ui_id("tb_redo"), ICON_REDO, False, String("Redo  Ctrl+Y"), UInt32(0) if can_r else th.text_muted):
        if can_r and undo_apply_redo(state.undo, state.ecs, state.selected_entity_id, alloc_fn, free_fn):
            state.layout_dirty = 1
            editor_set_status(state, "Redo")
    _vsep(state, x, cy)

    if _tb_button(state, x, y, sz, ui_id("tb_move"), ICON_GIZMO_MOVE, state.gizmo_mode == GIZMO_MODE_MOVE, String("Move  W")):
        state.gizmo_mode = GIZMO_MODE_MOVE
        state.layout_dirty = 1
    if _tb_button(state, x, y, sz, ui_id("tb_rot"), ICON_GIZMO_ROTATE, state.gizmo_mode == GIZMO_MODE_ROTATE, String("Rotate  E")):
        state.gizmo_mode = GIZMO_MODE_ROTATE
        state.layout_dirty = 1
    if _tb_button(state, x, y, sz, ui_id("tb_scale"), ICON_GIZMO_SCALE, state.gizmo_mode == GIZMO_MODE_SCALE, String("Scale  R")):
        state.gizmo_mode = GIZMO_MODE_SCALE
        state.layout_dirty = 1
    _vsep(state, x, cy)

    if _tb_button(state, x, y, sz, ui_id("tb_sirius"), ICON_SIRIUS, frame.sirius_guiding_enabled != 0, String("Sirius GI  G")):
        frame.sirius_guiding_enabled = 0 if frame.sirius_guiding_enabled != 0 else 1
        state.layout_dirty = 1
        editor_set_status(state, "Sirius GI ON" if frame.sirius_guiding_enabled != 0 else "Sirius GI OFF")
    if _tb_button(state, x, y, sz, ui_id("tb_lobes"), ICON_GRID, state.show_light_guide_lobes != 0, String("Guide lobes  L")):
        state.show_light_guide_lobes = 0 if state.show_light_guide_lobes != 0 else 1
        state.layout_dirty = 1
    var left_end = x

    # Centered transport
    var tx = max(rect.x + (rect.w - sz * 2.0 - th.pad_xs) * 0.5, left_end + th.pad_md)
    if state.mode == EDITOR_MODE_EDIT:
        if _tb_button(state, tx, y, sz, ui_id("tb_play"), ICON_PLAY, False, String("Play  Space")):
            _ = pie_enter(state, alloc_fn, free_fn)
        _ = _tb_button(state, tx, y, sz, ui_id("tb_stop"), ICON_STOP, False, String("Stop  Esc"), th.text_muted)
    else:
        var is_play = state.mode == EDITOR_MODE_PLAY
        if _tb_button(state, tx, y, sz, ui_id("tb_pause"), ICON_PAUSE if is_play else ICON_PLAY, is_play, String("Pause  Space") if is_play else String("Resume  Space")):
            pie_toggle_pause(state)
        if _tb_button(state, tx, y, sz, ui_id("tb_stop"), ICON_STOP, False, String("Stop  Esc")):
            _ = pie_stop(state, alloc_fn, free_fn)

    # Right group: add entity | theme | accent swatch
    var rx = rect.x1() - th.pad_md - sz * 3.0 - th.pad_xs * 2.0 - th.pad_sm * 2.0 - 1.0
    if _tb_button(state, rx, y, sz, ui_id("tb_add"), ICON_PLUS, False, String("Add entity  N")):
        _ = scene_spawn_entity(state, alloc_fn, free_fn)
    _vsep(state, rx, cy)
    var light = th.is_light
    if _tb_button(state, rx, y, sz, ui_id("tb_theme"), ICON_THEME_MOON if light else ICON_THEME_SUN, False, String("Dark theme  T") if light else String("Light theme  T")):
        editor_toggle_theme(state)
    if _tb_button(state, rx, y, sz, ui_id("tb_accent"), ICON_ACCENT_DOT, False, String("Accent color"), th.accent):
        editor_cycle_accent(state)


def draw_splitters_and_viewport_hole(mut state: EditorWorldState, layout: DockLayout, fb_w: Float32):
    """Draws resizable dock splitters and punches the central Vulkan 3D viewport hole."""
    var s = state.ui_ctx.theme.dpi_scale
    var lw_px = state.left_w * s
    var rw_px = state.right_w * s
    if ui_splitter(state.ui_ctx, ui_id("split_left"), layout.left_splitter, True, lw_px, Float32(220.0) * s, max(fb_w * Float32(0.32), Float32(220.0) * s), False):
        state.left_w = lw_px / s
        state.layout_dirty = 1
    if ui_splitter(state.ui_ctx, ui_id("split_right"), layout.right_splitter, True, rw_px, Float32(280.0) * s, max(fb_w * Float32(0.36), Float32(280.0) * s), True):
        state.right_w = rw_px / s
        state.layout_dirty = 1

    var vp = layout.viewport
    var th = state.ui_ctx.theme
    var vp_border = th.accent if state.mode == EDITOR_MODE_PLAY else (th.warning if state.mode == EDITOR_MODE_PAUSED else th.border_subtle)
    var vp_bpx = UInt8(1) if state.mode == EDITOR_MODE_EDIT else UInt8(min(max(Int(Float32(2.0) * s + 0.5), 2), 6))
    ui_push_prim(state.ui_ctx, UIPrimitive.viewport_hole(vp.x, vp.y, vp.x1(), vp.y1(), vp_border, vp_bpx))


def draw_console_panel(mut state: EditorWorldState, rect: UiRect):
    """Collapsible bottom Console drawer over the fixed Console ring buffer (newest at the bottom)."""
    if rect.h <= 1.0:
        return
    var th = state.ui_ctx.theme
    var s = th.dpi_scale
    var h_px = state.console_h * s
    if ui_splitter(state.ui_ctx, ui_id("split_console"), UiRect(rect.x, rect.y - 3.0, rect.w, 6.0), False, h_px, Float32(96.0) * s, Float32(480.0) * s, True):
        state.console_h = h_px / s
        state.layout_dirty = 1
    ui_panel(state.ui_ctx, rect, th.bg_panel, 0, 0, 0)
    _hairline(state, rect.x, rect.y, rect.x1(), rect.y + 1.0, th.border)

    var hdr_h = th.scaled(28.0)
    var pad = th.pad_sm
    var n = editor_log_count(state)
    var hbuf = Array[UInt8, 32](fill=0)
    var hp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(hbuf.unsafe_ptr()))
    var hn = 0
    fmt_str(hp, hn, 32, "CONSOLE  "); fmt_u64(hp, hn, 32, UInt64(n))
    ui_label_bytes(state.ui_ctx, UiRect(rect.x + th.pad_md, rect.y, rect.w * 0.5, hdr_h), Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(hp)), hn, th.text_secondary, th.font_sm)
    _ = hbuf.unsafe_ptr()
    var bsz = th.scaled(22.0)
    var bx = rect.x1() - th.pad_md - bsz * 2.0 - th.pad_xs
    var by = rect.y + (hdr_h - bsz) * 0.5
    if ui_icon_button(state.ui_ctx, ui_id("con_clear"), UiRect(bx, by, bsz, bsz), ICON_TRASH, False, 0, String("Clear console")):
        state.log_total = 0
        state.layout_dirty = 1
    if ui_icon_button(state.ui_ctx, ui_id("con_hide"), UiRect(bx + bsz + th.pad_xs, by, bsz, bsz), ICON_CARET_DOWN, False, 0, String("Hide console")):
        state.console_open = 0
        state.layout_dirty = 1

    var list_vp = UiRect(rect.x, rect.y + hdr_h, rect.w, max(rect.h - hdr_h, Float32(0.0)))
    _ = ui_scroll_begin(state.ui_ctx, ui_id("console_scroll"), list_vp, state.console_scroll, Float32(0.0), pad)
    var line_h = th.scaled(18.0)
    var first_vis = max(Int(state.console_scroll.scroll_y / line_h) - 1, 0)
    var last_vis = min(first_vis + Int(list_vp.h / line_h) + 3, n)
    if first_vis > 0:
        _ = ui_next_rect(state.ui_ctx, 0.0, Float32(first_vis) * line_h)
    for i in range(first_vis, last_vis):
        var ln = editor_log_at(state, i)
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
    if ui_icon_button(state.ui_ctx, ui_id("sb_console"), UiRect(x, rect.y + (rect.h - bsz) * 0.5, bsz, bsz), ICON_CONSOLE, state.console_open != 0, 0, String("Console")):
        state.console_open = 0 if state.console_open != 0 else 1
        state.console_scroll.scroll_y = 1e9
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
    fmt_str(sp, sn, 128, "   R"); fmt_u64(sp, sn, 128, UInt64(state.reload_count))

    var right_msg_w = th.scaled(260.0)
    var stat_w = max(rect.x1() - x - right_msg_w - pad, Float32(100.0))
    ui_label_bytes(
        state.ui_ctx, UiRect(x + pad, rect.y, stat_w, rect.h),
        Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(sp)),
        sn, th.text_muted, th.font_sm,
    )
    _ = sbuf.unsafe_ptr()

    if state.status_len > 0:
        var msg_r = UiRect(rect.x1() - right_msg_w - th.pad_md, rect.y, right_msg_w, rect.h)
        ui_label_bytes(
            state.ui_ctx, msg_r,
            Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=state.status_buf))),
            Int(state.status_len), th.text_secondary, th.font_sm, True, False,
        )
