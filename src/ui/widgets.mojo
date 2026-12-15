from std.utils import StaticTuple
from ui.primitive import UIPrimitive, rgba8_with_alpha
from ui.atlas import (
    ICON_CARET_DOWN,
    ICON_CARET_RIGHT,
    ICON_CHECK,
)
from ui.input import (
    UI_BTN_LEFT,
    UI_BTN_RIGHT,
    UI_CURSOR_POINTER,
    UI_CURSOR_RESIZE_EW,
    UI_CURSOR_RESIZE_NS,
    UI_CURSOR_TEXT,
    UI_MOD_SHIFT,
    ui_format_f32_into,
    ui_id_u64,
    ui_input_process_text_edit,
)
from ui.layout import (
    UiContext,
    UiRect,
    ui_emit_bytes_ctx,
    ui_emit_icon_ctx,
    ui_emit_text_ctx,
    ui_hit_test,
    ui_measure_bytes_ctx,
    ui_measure_text_ctx,
    ui_overlay_begin,
    ui_overlay_end,
    ui_push_prim,
)


@fieldwise_init
struct UiScrubResult(TrivialRegisterPassable):
    """Undo-friendly result: changed during drag/type, committed on release/Enter."""
    var changed: Bool
    var committed: Bool
    var editing: Bool

    @staticmethod
    @always_inline
    def none() -> Self:
        return Self(False, False, False)

    @always_inline
    def merged(self, other: Self) -> Self:
        return Self(self.changed or other.changed, self.committed or other.committed, self.editing or other.editing)


@fieldwise_init
struct UiTreeRowResult(TrivialRegisterPassable):
    var clicked: Bool
    var double_clicked: Bool
    var right_clicked: Bool
    var toggled_expand: Bool
    var trailing_clicked: Bool

    @staticmethod
    @always_inline
    def none() -> Self:
        return Self(False, False, False, False, False)


def ui_panel(
    mut ctx: UiContext, rect: UiRect,
    bg_rgba8: UInt32 = 0, border_rgba8: UInt32 = 0,
    radius_px: UInt8 = 255, border_px: UInt8 = 255, shadow_px: UInt8 = 0,
):
    if not ctx.clip.rect_visible(rect):
        return
    var cl = ctx.clip.current()
    var bg = ctx.theme.bg_panel if bg_rgba8 == 0 else bg_rgba8
    var bd = ctx.theme.border if border_rgba8 == 0 else border_rgba8
    var r = ctx.theme.radius_md if radius_px == 255 else radius_px
    var bp = ctx.theme.border_px if border_px == 255 else border_px
    ui_push_prim(ctx, UIPrimitive.panel_clipped(
        rect.x, rect.y, rect.x1(), rect.y1(),
        cl.x, cl.y, cl.x1(), cl.y1(),
        bg, bd, r, bp, shadow_px,
    ))


def ui_label(
    mut ctx: UiContext, rect: UiRect, text: String,
    color_rgba8: UInt32 = 0, font_size: Float32 = 0.0,
    align_right: Bool = False, align_center: Bool = False,
):
    if not ctx.clip.rect_visible(rect):
        return
    var fs = ctx.theme.font_md if font_size <= 0.0 else font_size
    var col = ctx.theme.text_primary if color_rgba8 == 0 else color_rgba8
    var tw = ui_measure_text_ctx(ctx, text, fs)
    var tx = rect.x
    if align_center:
        tx = rect.x + max((rect.w - tw) * 0.5, Float32(0.0))
    elif align_right:
        tx = rect.x + max(rect.w - tw, Float32(0.0))
    var ty = rect.y + (rect.h - fs) * 0.5
    var cl = ctx.clip.current().intersect(rect)
    _ = ui_emit_text_ctx(ctx, tx, ty, text, fs, col, cl)


def ui_button(mut ctx: UiContext, id: UInt64, rect: UiRect, label: String, accent: Bool = False) -> Bool:
    var clicked = False
    var hov = ui_hit_test(ctx, rect)
    if hov:
        ctx.input.hot_id = id
        ctx.input.hover_consumed = True
        ctx.input.cursor_shape = UI_CURSOR_POINTER
        if ctx.input.mouse_pressed(UI_BTN_LEFT):
            ctx.input.active_id = id
    var is_act = ctx.input.active_id == id
    if is_act and ctx.input.mouse_released(UI_BTN_LEFT):
        if hov:
            clicked = True
        ctx.input.active_id = 0

    if not ctx.clip.rect_visible(rect):
        return clicked
    var bg: UInt32
    var bd: UInt32
    var fg: UInt32
    if accent:
        bg = ctx.theme.accent_hover if hov else ctx.theme.accent
        bd = ctx.theme.accent_hover
        fg = ctx.theme.text_on_accent
    else:
        bg = ctx.theme.bg_active if is_act else (ctx.theme.bg_hover if hov else ctx.theme.bg_card)
        bd = ctx.theme.border_focus if is_act else ctx.theme.border
        fg = ctx.theme.text_primary
    ui_panel(ctx, rect, bg, bd, ctx.theme.radius_sm, ctx.theme.border_px)
    ui_label(ctx, rect.inset_xy(ctx.theme.pad_xs, 0.0), label, fg, ctx.theme.font_sm, False, True)
    return clicked


def ui_tooltip(mut ctx: UiContext, anchor: UiRect, text: String):
    """Deferred Z-overlay tooltip shown while the pointer rests over `anchor` (suppressed during drags)."""
    var n = len(text.as_bytes())
    if n == 0 or ctx.input.active_id != 0:
        return
    var vis = ctx.clip.current().intersect(anchor)
    if vis.is_empty() or not vis.contains(ctx.input.mouse_x, ctx.input.mouse_y):
        return
    var fs = ctx.theme.font_sm
    var w = ui_measure_text_ctx(ctx, text, fs) + ctx.theme.pad_sm * 2.0
    var h = fs + ctx.theme.pad_xs * 2.0 + ctx.theme.scaled(4.0)
    var x = min(max(anchor.x + (anchor.w - w) * 0.5, Float32(2.0)), max(ctx.fb_width - w - 2.0, Float32(2.0)))
    var y = anchor.y1() + ctx.theme.scaled(6.0)
    if y + h > ctx.fb_height - 2.0:
        y = max(anchor.y - h - ctx.theme.scaled(6.0), Float32(2.0))
    var was_overlay = ctx.in_overlay
    if not was_overlay:
        ui_overlay_begin(ctx)
    var r = UiRect(x, y, w, h)
    ui_panel(ctx, r, ctx.theme.bg_overlay, ctx.theme.border, ctx.theme.radius_sm, ctx.theme.border_px, ctx.theme.shadow_px)
    ui_label(ctx, r, text, ctx.theme.text_primary, fs, False, True)
    if not was_overlay:
        ui_overlay_end(ctx)


def ui_icon_button(
    mut ctx: UiContext, id: UInt64, rect: UiRect, icon_id: UInt32,
    active_state: Bool = False, icon_color: UInt32 = 0, tooltip: String = String(""),
) -> Bool:
    """Square subtle icon button: transparent idle, neutral hover/press, accent indicator when toggled on."""
    var clicked = False
    var hov = ui_hit_test(ctx, rect)
    if hov:
        ctx.input.hot_id = id
        ctx.input.hover_consumed = True
        ctx.input.cursor_shape = UI_CURSOR_POINTER
        if ctx.input.mouse_pressed(UI_BTN_LEFT):
            ctx.input.active_id = id
    var is_act = ctx.input.active_id == id
    if is_act and ctx.input.mouse_released(UI_BTN_LEFT):
        if hov:
            clicked = True
        ctx.input.active_id = 0

    if not ctx.clip.rect_visible(rect):
        return clicked
    var cl = ctx.clip.current().intersect(rect)
    if is_act or hov or active_state:
        var bg = ctx.theme.bg_active if is_act else (ctx.theme.bg_hover if hov else ctx.theme.accent_soft)
        ui_panel(ctx, rect, bg, 0, ctx.theme.radius_sm, 0)
    if active_state:
        var iw = rect.w * Float32(0.36)
        var bh = max(ctx.theme.scaled(2.0), Float32(2.0))
        var ux = rect.x + (rect.w - iw) * 0.5
        ui_push_prim(ctx, UIPrimitive.panel_clipped(
            ux, rect.y1() - bh - 1.0, ux + iw, rect.y1() - 1.0,
            cl.x, cl.y, cl.x1(), cl.y1(), ctx.theme.accent, 0, UInt8(1), 0,
        ))
    var fg = icon_color if icon_color != 0 else (ctx.theme.accent if active_state else (ctx.theme.text_primary if hov else ctx.theme.text_secondary))
    var isz = min(rect.w, rect.h) * Float32(0.6)
    var ix = rect.x + (rect.w - isz) * 0.5
    var iy = rect.y + (rect.h - isz) * 0.5
    _ = ui_emit_icon_ctx(ctx, ix, iy, isz, icon_id, fg, cl)
    if hov:
        ui_tooltip(ctx, rect, tooltip)
    return clicked


def ui_toggle_pill(
    mut ctx: UiContext, id: UInt64, rect: UiRect, label: String,
    active: Bool, icon_id: UInt32 = 0, active_color: UInt32 = 0,
) -> Bool:
    var clicked = False
    var hov = ui_hit_test(ctx, rect)
    if hov:
        ctx.input.hot_id = id
        ctx.input.hover_consumed = True
        ctx.input.cursor_shape = UI_CURSOR_POINTER
        if ctx.input.mouse_pressed(UI_BTN_LEFT):
            ctx.input.active_id = id
    var is_act = ctx.input.active_id == id
    if is_act and ctx.input.mouse_released(UI_BTN_LEFT):
        if hov:
            clicked = True
        ctx.input.active_id = 0

    if not ctx.clip.rect_visible(rect):
        return clicked
    var on_col = ctx.theme.accent if active_color == 0 else active_color
    var bg = ctx.theme.accent_soft if active else (ctx.theme.bg_hover if hov else ctx.theme.bg_card)
    var bd = on_col if active else ctx.theme.border
    var fg = ctx.theme.text_primary if active else ctx.theme.text_secondary
    ui_panel(ctx, rect, bg, bd, ctx.theme.radius_sm, ctx.theme.border_px)
    var cl = ctx.clip.current().intersect(rect)
    var pad = ctx.theme.pad_sm
    if icon_id != 0:
        var isz = ctx.theme.font_md
        var iy = rect.y + (rect.h - isz) * 0.5
        _ = ui_emit_icon_ctx(ctx, rect.x + pad, iy, isz, icon_id, on_col if active else fg, cl)
        var text_r = UiRect(rect.x + pad + isz + ctx.theme.pad_xs, rect.y, max(rect.w - pad * 2.0 - isz - ctx.theme.pad_xs, Float32(0.0)), rect.h)
        ui_label(ctx, text_r, label, fg, ctx.theme.font_sm, False, False)
    else:
        ui_label(ctx, rect.inset_xy(pad, 0.0), label, fg, ctx.theme.font_sm, False, True)
    return clicked


def ui_splitter(
    mut ctx: UiContext, id: UInt64, rect: UiRect, vertical: Bool,
    mut value: Float32, min_val: Float32, max_val: Float32,
    invert_delta: Bool = False,
) -> Bool:
    var changed = False
    var hov = ui_hit_test(ctx, rect)
    if hov or ctx.input.active_id == id:
        ctx.input.cursor_shape = UI_CURSOR_RESIZE_EW if vertical else UI_CURSOR_RESIZE_NS
    if hov:
        ctx.input.hot_id = id
        ctx.input.hover_consumed = True
        if ctx.input.mouse_pressed(UI_BTN_LEFT):
            ctx.input.active_id = id
            ctx.input.drag_origin_x = ctx.input.mouse_x
            ctx.input.drag_origin_y = ctx.input.mouse_y
            ctx.input.drag_start_val = value
    if ctx.input.active_id == id and ctx.input.mouse_down(UI_BTN_LEFT):
        var delta = (ctx.input.mouse_x - ctx.input.drag_origin_x) if vertical else (ctx.input.mouse_y - ctx.input.drag_origin_y)
        if invert_delta:
            delta = -delta
        var next_v = min(max(ctx.input.drag_start_val + delta, min_val), max_val)
        if abs(next_v - value) > 1e-4:
            value = next_v
            changed = True
        ctx.input.hover_consumed = True

    if ctx.clip.rect_visible(rect):
        var col = ctx.theme.splitter_hover if (hov or ctx.input.active_id == id) else ctx.theme.splitter_idle
        var cl = ctx.clip.current()
        if vertical:
            var cx = rect.x + rect.w * 0.5
            ui_push_prim(ctx, UIPrimitive.panel_clipped(cx - 1.0, rect.y, cx + 1.0, rect.y1(), cl.x, cl.y, cl.x1(), cl.y1(), col, 0, 0, 0))
        else:
            var cy = rect.y + rect.h * 0.5
            ui_push_prim(ctx, UIPrimitive.panel_clipped(rect.x, cy - 1.0, rect.x1(), cy + 1.0, cl.x, cl.y, cl.x1(), cl.y1(), col, 0, 0, 0))
    return changed


def ui_float_scrubber(
    mut ctx: UiContext, id: UInt64, rect: UiRect, label: String,
    mut value: Float32, speed: Float32 = 0.02,
    min_val: Float32 = -1e9, max_val: Float32 = 1e9,
    accent_rgba: UInt32 = 0, decimals: Int = 2,
) -> UiScrubResult:
    var res = UiScrubResult.none()
    var hov = ui_hit_test(ctx, rect)
    var is_editing = ctx.input.focused_id == id and ctx.input.text_edit.active and ctx.input.text_edit.owner_id == id

    if is_editing:
        res.editing = True
        ui_input_process_text_edit(ctx.input)
        var click_away = ctx.input.mouse_pressed(UI_BTN_LEFT) and not hov
        if ctx.input.text_edit.committed or click_away:
            var parsed: Float32 = value
            if ctx.input.text_edit.parse_f32(parsed):
                var clamped = min(max(parsed, min_val), max_val)
                if abs(clamped - value) > 1e-6:
                    value = clamped
                    res.changed = True
                res.committed = True
            ctx.input.text_edit.active = False
            ctx.input.focused_id = 0
            is_editing = False
            res.editing = False
        elif ctx.input.text_edit.cancelled:
            is_editing = False
            res.editing = False
    else:
        if hov:
            ctx.input.hot_id = id
            ctx.input.hover_consumed = True
            ctx.input.cursor_shape = UI_CURSOR_RESIZE_EW
            if ctx.input.double_clicked:
                ctx.input.focused_id = id
                ctx.input.active_id = 0
                ctx.input.text_edit.begin_f32(id, value, decimals)
                is_editing = True
                res.editing = True
            elif ctx.input.mouse_pressed(UI_BTN_LEFT):
                ctx.input.active_id = id
                ctx.input.drag_origin_x = ctx.input.mouse_x
                ctx.input.drag_start_val = value
                ctx.input.drag_moved = False

        if ctx.input.active_id == id:
            if ctx.input.mouse_down(UI_BTN_LEFT):
                var dx = ctx.input.mouse_x - ctx.input.drag_origin_x
                if abs(dx) > 2.0:
                    ctx.input.drag_moved = True
                if ctx.input.drag_moved:
                    var fine: Float32 = 0.1 if (ctx.input.modifiers & UI_MOD_SHIFT) != 0 else 1.0
                    var next_v = min(max(ctx.input.drag_start_val + dx * speed * fine, min_val), max_val)
                    if abs(next_v - value) > 1e-6:
                        value = next_v
                        res.changed = True
                ctx.input.cursor_shape = UI_CURSOR_RESIZE_EW
                ctx.input.hover_consumed = True
            elif ctx.input.mouse_released(UI_BTN_LEFT):
                if ctx.input.drag_moved:
                    res.committed = True
                elif hov:
                    ctx.input.focused_id = id
                    ctx.input.text_edit.begin_f32(id, value, decimals)
                    is_editing = True
                    res.editing = True
                ctx.input.active_id = 0
                ctx.input.drag_moved = False

    if not ctx.clip.rect_visible(rect):
        return res
    var cl = ctx.clip.current().intersect(rect)
    var bd = ctx.theme.border_focus if (is_editing or ctx.input.active_id == id) else ctx.theme.border
    var bg = ctx.theme.bg_input if is_editing else (ctx.theme.bg_hover if hov else ctx.theme.bg_input)
    ui_panel(ctx, rect, bg, bd, ctx.theme.radius_sm, ctx.theme.border_px)

    var text_x = rect.x + ctx.theme.pad_xs
    if accent_rgba != 0:
        var bar_w = ctx.theme.scaled(3.0)
        var bar_pad = ctx.theme.scaled(3.0)
        ui_push_prim(ctx, UIPrimitive.panel_clipped(
            rect.x + ctx.theme.scaled(2.0), rect.y + bar_pad, rect.x + ctx.theme.scaled(2.0) + bar_w, rect.y1() - bar_pad,
            cl.x, cl.y, cl.x1(), cl.y1(), accent_rgba, 0, UInt8(2), 0,
        ))
        text_x += bar_w + ctx.theme.pad_xs + ctx.theme.scaled(1.0)

    var fs = ctx.theme.font_sm
    var ty = rect.y + (rect.h - fs) * 0.5
    if len(label.as_bytes()) > 0 and not is_editing:
        var lw = ui_measure_text_ctx(ctx, label, fs)
        _ = ui_emit_text_ctx(ctx, text_x, ty, label, fs, ctx.theme.text_muted, cl)
        text_x += lw + ctx.theme.pad_xs

    if is_editing:
        var bp = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=ctx.input.text_edit.buf)))
        _ = ui_emit_bytes_ctx(ctx, text_x, ty, bp, Int(ctx.input.text_edit.length), fs, ctx.theme.text_primary, cl)
        var caret_x = text_x + ui_measure_bytes_ctx(ctx, bp, Int(ctx.input.text_edit.cursor), fs)
        ui_push_prim(ctx, UIPrimitive.panel_clipped(caret_x, ty, caret_x + 1.5, ty + fs, cl.x, cl.y, cl.x1(), cl.y1(), ctx.theme.border_focus, 0, 0, 0))
    else:
        var num_buf = StaticTuple[UInt8, 32](fill=0)
        var np = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=num_buf)))
        var n_len = ui_format_f32_into(value, decimals, np, 31)
        var im_np = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=num_buf)))
        var nw = ui_measure_bytes_ctx(ctx, im_np, n_len, fs)
        var nx = max(text_x, rect.x1() - ctx.theme.pad_xs - nw)
        _ = ui_emit_bytes_ctx(ctx, nx, ty, im_np, n_len, fs, ctx.theme.text_primary, cl)
        _ = num_buf[0]
    return res


def ui_vec3_row(
    mut ctx: UiContext, base_id: UInt64, rect: UiRect, label: String,
    mut x: Float32, mut y: Float32, mut z: Float32,
    speed: Float32 = 0.02, min_val: Float32 = -1e9, max_val: Float32 = 1e9,
    decimals: Int = 2,
) -> UiScrubResult:
    var has_lbl = len(label.as_bytes()) > 0
    var lbl_w = min(rect.w * Float32(0.28), ctx.theme.scaled(74.0)) if has_lbl else Float32(0.0)
    if has_lbl:
        ui_label(ctx, UiRect(rect.x, rect.y, lbl_w, rect.h), label, ctx.theme.text_secondary, ctx.theme.font_sm)
    var gap = ctx.theme.pad_xs
    var field_x = rect.x + lbl_w + (gap if has_lbl else Float32(0.0))
    var avail_w = max(rect.x1() - field_x, Float32(0.0))
    var cw = max((avail_w - gap * 2.0) / Float32(3.0), Float32(0.0))
    var rx = ui_float_scrubber(ctx, ui_id_u64(base_id, 1), UiRect(field_x, rect.y, cw, rect.h), String("X"), x, speed, min_val, max_val, ctx.theme.axis_x, decimals)
    var ry = ui_float_scrubber(ctx, ui_id_u64(base_id, 2), UiRect(field_x + cw + gap, rect.y, cw, rect.h), String("Y"), y, speed, min_val, max_val, ctx.theme.axis_y, decimals)
    var rz = ui_float_scrubber(ctx, ui_id_u64(base_id, 3), UiRect(field_x + (cw + gap) * 2.0, rect.y, cw, rect.h), String("Z"), z, speed, min_val, max_val, ctx.theme.axis_z, decimals)
    return rx.merged(ry).merged(rz)


def ui_checkbox(mut ctx: UiContext, id: UInt64, rect: UiRect, label: String, mut checked: Bool, enabled: Bool = True) -> Bool:
    var toggled = False
    var hov = enabled and ui_hit_test(ctx, rect)
    if hov:
        ctx.input.hot_id = id
        ctx.input.hover_consumed = True
        ctx.input.cursor_shape = UI_CURSOR_POINTER
        if ctx.input.mouse_pressed(UI_BTN_LEFT):
            ctx.input.active_id = id
    if ctx.input.active_id == id and ctx.input.mouse_released(UI_BTN_LEFT):
        if hov:
            checked = not checked
            toggled = True
        ctx.input.active_id = 0

    if not ctx.clip.rect_visible(rect):
        return toggled
    var box_s = min(rect.h - 4.0, ctx.theme.scaled(16.0))
    var bx = rect.x + 2.0
    var by = rect.y + (rect.h - box_s) * 0.5
    var box_r = UiRect(bx, by, box_s, box_s)
    var bg = (ctx.theme.accent if enabled else ctx.theme.text_muted) if checked else (ctx.theme.bg_hover if hov else ctx.theme.bg_input)
    var bd = bg if checked else ctx.theme.border
    ui_panel(ctx, box_r, bg, bd, ctx.theme.radius_sm, ctx.theme.border_px)
    if checked:
        var cl = ctx.clip.current().intersect(box_r)
        _ = ui_emit_icon_ctx(ctx, bx + 2.0, by + 2.0, max(box_s - 4.0, Float32(4.0)), ICON_CHECK, ctx.theme.text_on_accent, cl)
    var lbl_x = bx + box_s + ctx.theme.pad_sm
    ui_label(ctx, UiRect(lbl_x, rect.y, max(rect.x1() - lbl_x, Float32(0.0)), rect.h), label, ctx.theme.text_primary, ctx.theme.font_sm)
    return toggled


def ui_text_input(
    mut ctx: UiContext, id: UInt64, rect: UiRect,
    buf_ptr: Pointer[UInt8, MutUntrackedOrigin], mut buf_len: Int32, buf_cap: Int,
    placeholder: String = String(""),
) -> UiScrubResult:
    var res = UiScrubResult.none()
    var hov = ui_hit_test(ctx, rect)
    var is_focused = ctx.input.focused_id == id and ctx.input.text_edit.active and ctx.input.text_edit.owner_id == id

    if hov:
        ctx.input.hot_id = id
        ctx.input.hover_consumed = True
        ctx.input.cursor_shape = UI_CURSOR_TEXT
        if ctx.input.mouse_pressed(UI_BTN_LEFT) and not is_focused:
            ctx.input.focused_id = id
            var im_p = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(buf_ptr))
            ctx.input.text_edit.begin(id, im_p, Int(buf_len))
            is_focused = True

    if is_focused:
        res.editing = True
        ui_input_process_text_edit(ctx.input)
        var click_away = ctx.input.mouse_pressed(UI_BTN_LEFT) and not hov
        if ctx.input.text_edit.changed or ctx.input.text_edit.committed or click_away:
            var copy_n = min(Int(ctx.input.text_edit.length), max(buf_cap - 1, 0))
            for i in range(copy_n):
                buf_ptr[unsafe_offset=i] = ctx.input.text_edit.buf[i]
            if buf_cap > 0:
                buf_ptr[unsafe_offset=copy_n] = 0
            buf_len = Int32(copy_n)
            if ctx.input.text_edit.changed:
                res.changed = True
        if ctx.input.text_edit.committed or click_away:
            res.committed = True
            ctx.input.text_edit.active = False
            ctx.input.focused_id = 0
            is_focused = False
            res.editing = False
        elif ctx.input.text_edit.cancelled:
            is_focused = False
            res.editing = False

    if not ctx.clip.rect_visible(rect):
        return res
    var bd = ctx.theme.border_focus if is_focused else ctx.theme.border
    ui_panel(ctx, rect, ctx.theme.bg_input, bd, ctx.theme.radius_sm, ctx.theme.border_px)
    var fs = ctx.theme.font_sm
    var tx = rect.x + ctx.theme.pad_sm
    var ty = rect.y + (rect.h - fs) * 0.5
    var cl = ctx.clip.current().intersect(rect.inset_xy(ctx.theme.pad_xs, 0.0))
    if is_focused:
        var bp = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=ctx.input.text_edit.buf)))
        _ = ui_emit_bytes_ctx(ctx, tx, ty, bp, Int(ctx.input.text_edit.length), fs, ctx.theme.text_primary, cl)
        var cx = tx + ui_measure_bytes_ctx(ctx, bp, Int(ctx.input.text_edit.cursor), fs)
        ui_push_prim(ctx, UIPrimitive.panel_clipped(cx, ty, cx + 1.5, ty + fs, cl.x, cl.y, cl.x1(), cl.y1(), ctx.theme.border_focus, 0, 0, 0))
    elif buf_len > 0:
        var im_p = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(buf_ptr))
        _ = ui_emit_bytes_ctx(ctx, tx, ty, im_p, Int(buf_len), fs, ctx.theme.text_primary, cl)
    elif len(placeholder.as_bytes()) > 0:
        _ = ui_emit_text_ctx(ctx, tx, ty, placeholder, fs, ctx.theme.text_muted, cl)
    return res


def ui_tree_row(
    mut ctx: UiContext, id: UInt64, rect: UiRect, depth: Int,
    has_children: Bool, expanded: Bool, selected: Bool,
    icon_id: UInt32, label: StringSlice, badge: StringSlice = "",
    trailing_icon: UInt32 = 0, dimmed: Bool = False,
) -> UiTreeRowResult:
    """Hierarchy row: neutral hover, accent-tinted selection with leading indicator, optional trailing toggle icon."""
    var res = UiTreeRowResult.none()
    var indent = Float32(max(depth, 0)) * ctx.theme.tree_indent + ctx.theme.pad_xs
    var caret_s = ctx.theme.scaled(14.0)
    var caret_r = UiRect(rect.x + indent, rect.y + (rect.h - caret_s) * 0.5, caret_s, caret_s)
    var trail_s = rect.h - ctx.theme.scaled(6.0) if trailing_icon != 0 else Float32(0.0)
    var trail_r = UiRect(rect.x1() - trail_s - ctx.theme.pad_xs, rect.y + (rect.h - trail_s) * 0.5, trail_s, trail_s)
    var hov = ui_hit_test(ctx, rect)
    var trail_hov = hov and trailing_icon != 0 and trail_r.contains(ctx.input.mouse_x, ctx.input.mouse_y)
    if hov:
        ctx.input.hot_id = id
        ctx.input.hover_consumed = True
        ctx.input.cursor_shape = UI_CURSOR_POINTER
        if ctx.input.mouse_pressed(UI_BTN_LEFT):
            if trail_hov:
                res.trailing_clicked = True
            elif has_children and caret_r.contains(ctx.input.mouse_x, ctx.input.mouse_y):
                res.toggled_expand = True
            else:
                res.clicked = True
                if ctx.input.double_clicked:
                    res.double_clicked = True
        elif ctx.input.mouse_pressed(UI_BTN_RIGHT):
            res.right_clicked = True

    if not ctx.clip.rect_visible(rect):
        return res
    var cl = ctx.clip.current().intersect(rect)
    if selected or hov:
        var bg = ctx.theme.bg_selected if selected else ctx.theme.bg_hover
        ui_panel(ctx, rect, bg, 0, ctx.theme.radius_sm, 0)
    if selected:
        var bar_h = rect.h * Float32(0.5)
        var bar_w = max(ctx.theme.scaled(3.0), Float32(2.0))
        var by = rect.y + (rect.h - bar_h) * 0.5
        ui_push_prim(ctx, UIPrimitive.panel_clipped(
            rect.x + 1.0, by, rect.x + 1.0 + bar_w, by + bar_h,
            cl.x, cl.y, cl.x1(), cl.y1(), ctx.theme.accent, 0, UInt8(1), 0,
        ))
    var cx = rect.x + indent
    if has_children:
        var c_icon = ICON_CARET_DOWN if expanded else ICON_CARET_RIGHT
        _ = ui_emit_icon_ctx(ctx, caret_r.x, caret_r.y, caret_s, c_icon, ctx.theme.text_muted, cl)
    cx += caret_s + ctx.theme.pad_xs
    var fg = ctx.theme.text_muted if dimmed else (ctx.theme.text_primary if selected else ctx.theme.text_secondary)
    if icon_id != 0:
        var isz = ctx.theme.font_md
        var icol = ctx.theme.accent if (selected and not dimmed) else ctx.theme.text_muted
        _ = ui_emit_icon_ctx(ctx, cx, rect.y + (rect.h - isz) * 0.5, isz, icon_id, icol, cl)
        cx += isz + ctx.theme.pad_xs

    var right_x = rect.x1()
    if trailing_icon != 0:
        if trail_hov:
            ui_panel(ctx, trail_r, ctx.theme.bg_active, 0, ctx.theme.radius_sm, 0)
        var tcol = ctx.theme.text_primary if trail_hov else ctx.theme.text_muted
        var tsz = trail_s * Float32(0.78)
        _ = ui_emit_icon_ctx(ctx, trail_r.x + (trail_s - tsz) * 0.5, trail_r.y + (trail_s - tsz) * 0.5, tsz, trailing_icon, tcol, cl)
        right_x = trail_r.x - ctx.theme.pad_xs

    var badge_w: Float32 = 0.0
    var bb = badge.as_bytes()
    if len(bb) > 0:
        var bp = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(bb.unsafe_ptr()))
        var bw_t = ui_measure_bytes_ctx(ctx, bp, len(bb), ctx.theme.font_sm)
        badge_w = bw_t + ctx.theme.pad_sm * 2.0
        var br = UiRect(right_x - badge_w - ctx.theme.pad_xs, rect.y + 3.0, badge_w, max(rect.h - 6.0, Float32(10.0)))
        var bcl = ctx.clip.current().intersect(br)
        var bx = br.x + max((br.w - bw_t) * 0.5, Float32(0.0))
        var by = br.y + (br.h - ctx.theme.font_sm) * 0.5
        _ = ui_emit_bytes_ctx(ctx, bx, by, bp, len(bb), ctx.theme.font_sm, ctx.theme.text_muted, bcl)

    var lbl_w = max(right_x - cx - badge_w - ctx.theme.pad_sm, Float32(0.0))
    var lb = label.as_bytes()
    if len(lb) > 0:
        var lr = UiRect(cx, rect.y, lbl_w, rect.h)
        var ty = lr.y + (lr.h - ctx.theme.font_sm) * 0.5
        var lcl = ctx.clip.current().intersect(lr)
        var lp = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(lb.unsafe_ptr()))
        _ = ui_emit_bytes_ctx(ctx, lr.x, ty, lp, len(lb), ctx.theme.font_sm, fg, lcl)
    return res


def ui_tab_item(mut ctx: UiContext, id: UInt64, rect: UiRect, label: String, selected: Bool) -> Bool:
    var clicked = False
    var hov = ui_hit_test(ctx, rect)
    if hov:
        ctx.input.hot_id = id
        ctx.input.hover_consumed = True
        ctx.input.cursor_shape = UI_CURSOR_POINTER
        if ctx.input.mouse_pressed(UI_BTN_LEFT):
            clicked = True
    if not ctx.clip.rect_visible(rect):
        return clicked
    var bg = ctx.theme.bg_panel if selected else (ctx.theme.bg_hover if hov else ctx.theme.bg_header)
    var fg = ctx.theme.text_primary if selected else ctx.theme.text_muted
    ui_panel(ctx, rect, bg, ctx.theme.border_subtle, ctx.theme.radius_sm, 1)
    if selected:
        var cl = ctx.clip.current().intersect(rect)
        ui_push_prim(ctx, UIPrimitive.panel_clipped(rect.x + 2.0, rect.y1() - 2.0, rect.x1() - 2.0, rect.y1(), cl.x, cl.y, cl.x1(), cl.y1(), ctx.theme.accent, 0, 0, 0))
    ui_label(ctx, rect.inset_xy(ctx.theme.pad_xs, 0.0), label, fg, ctx.theme.font_sm, False, True)
    return clicked


def ui_tab_bar(
    mut ctx: UiContext, base_id: UInt64, rect: UiRect,
    t0: String, t1: String, t2: String, t3: String, tab_count: Int,
    mut active_idx: Int,
) -> Bool:
    var changed = False
    var n = min(max(tab_count, 1), 4)
    var gap = ctx.theme.pad_xs
    var tw = max((rect.w - gap * Float32(n - 1)) / Float32(n), Float32(0.0))
    for i in range(n):
        var lbl = t0 if i == 0 else (t1 if i == 1 else (t2 if i == 2 else t3))
        var r = UiRect(rect.x + Float32(i) * (tw + gap), rect.y, tw, rect.h)
        if ui_tab_item(ctx, ui_id_u64(base_id, UInt64(i + 1)), r, lbl, active_idx == i):
            if active_idx != i:
                active_idx = i
                changed = True
    return changed


def ui_context_menu_item(
    mut ctx: UiContext, id: UInt64, rect: UiRect, label: String,
    shortcut: String = String(""), icon_id: UInt32 = 0, danger: Bool = False,
) -> Bool:
    var clicked = False
    var hov = ui_hit_test(ctx, rect)
    if hov:
        ctx.input.hot_id = id
        ctx.input.hover_consumed = True
        ctx.input.cursor_shape = UI_CURSOR_POINTER
        if ctx.input.mouse_pressed(UI_BTN_LEFT):
            clicked = True
    if not ctx.clip.rect_visible(rect):
        return clicked
    if hov:
        var hbg = rgba8_with_alpha(ctx.theme.danger, 64) if danger else ctx.theme.bg_selected
        ui_panel(ctx, rect, hbg, 0, ctx.theme.radius_sm, 0)
    var cl = ctx.clip.current().intersect(rect)
    var fg = ctx.theme.danger if danger else ctx.theme.text_primary
    var cx = rect.x + ctx.theme.pad_sm
    if icon_id != 0:
        var isz = ctx.theme.font_md
        _ = ui_emit_icon_ctx(ctx, cx, rect.y + (rect.h - isz) * 0.5, isz, icon_id, fg, cl)
        cx += isz + ctx.theme.pad_sm
    var right_w: Float32 = 0.0
    if len(shortcut.as_bytes()) > 0:
        right_w = ui_measure_text_ctx(ctx, shortcut, ctx.theme.font_sm) + ctx.theme.pad_sm
        ui_label(ctx, UiRect(rect.x1() - right_w - ctx.theme.pad_xs, rect.y, right_w, rect.h), shortcut, ctx.theme.text_muted, ctx.theme.font_sm, True, False)
    ui_label(ctx, UiRect(cx, rect.y, max(rect.x1() - cx - right_w - ctx.theme.pad_xs, Float32(0.0)), rect.h), label, fg, ctx.theme.font_sm)
    return clicked


def ui_line_2d(
    mut ctx: UiContext,
    x0: Float32, y0: Float32, x1: Float32, y1: Float32,
    thickness_px: UInt8, color_rgba8: UInt32,
):
    var pad = Float32(thickness_px if thickness_px > 0 else UInt8(1)) + 1.0
    var mn_x = min(x0, x1) - pad
    var mn_y = min(y0, y1) - pad
    var mx_x = max(x0, x1) + pad
    var mx_y = max(y0, y1) + pad
    var bounds = UiRect(mn_x, mn_y, mx_x - mn_x, mx_y - mn_y)
    if not ctx.clip.rect_visible(bounds):
        return
    var cl = ctx.clip.current()
    ui_push_prim(ctx, UIPrimitive.line(x0, y0, x1, y1, cl.x, cl.y, cl.x1(), cl.y1(), thickness_px, color_rgba8))
