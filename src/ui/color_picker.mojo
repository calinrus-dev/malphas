from std.utils import StaticTuple
from ui.primitive import UIPrimitive, rgba8
from ui.theme import (
    ui_format_hex_color,
    ui_hsv_to_rgba8,
    ui_parse_hex_color,
    ui_rgba8_to_hsv,
)
from ui.input import (
    UI_BTN_LEFT,
    UI_CURSOR_CROSSHAIR,
    UI_CURSOR_POINTER,
    ui_id_u64,
)
from ui.layout import (
    UiContext,
    UiRect,
    ui_hit_test,
    ui_overlay_begin,
    ui_overlay_end,
    ui_push_prim,
)
from ui.widgets import ui_label, ui_panel, ui_text_input


struct UiColorPickerState(Copyable, Movable):
    """Retained state for interactive HSV + #RRGGBB visual color picker popovers."""
    var open: Bool
    var owner_id: UInt64
    var hue: Float32
    var sat: Float32
    var val: Float32
    var last_rgba: UInt32
    var hex_buf: StaticTuple[UInt8, 16]
    var hex_len: Int32

    def __init__(out self):
        self.open = False
        self.owner_id = 0
        self.hue = 210.0
        self.sat = 0.72
        self.val = 0.92
        self.last_rgba = 0
        self.hex_buf = StaticTuple[UInt8, 16](fill=0)
        self.hex_len = 0

    def sync_from_rgba(mut self, color_rgba8: UInt32):
        if color_rgba8 == self.last_rgba and self.hex_len == 7:
            return
        self.last_rgba = color_rgba8
        var hsv = ui_rgba8_to_hsv(color_rgba8)
        if hsv[1] > 0.01:
            self.hue = hsv[0]
        self.sat = hsv[1]
        self.val = hsv[2]
        var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=self.hex_buf)))
        self.hex_len = Int32(ui_format_hex_color(color_rgba8, p, 16))


def ui_color_picker(
    mut ctx: UiContext,
    id: UInt64,
    rect: UiRect,
    mut color_rgba8: UInt32,
    mut picker: UiColorPickerState,
) -> Bool:
    """
    Inline color swatch + editable '#RRGGBB' hex field + deferred Z-overlay HSV picker popover.
    Returns True whenever color_rgba8 changes.
    """
    var changed = False
    var hex_id = ui_id_u64(id, 1)
    if ctx.input.focused_id != hex_id:
        picker.sync_from_rgba(color_rgba8)

    var th = ctx.theme
    var sw_sz = min(max(rect.h - th.scaled(4.0), Float32(12.0)), th.scaled(20.0))
    var sw_r = UiRect(rect.x, rect.y + (rect.h - sw_sz) * 0.5, sw_sz, sw_sz)
    var hov_sw = ui_hit_test(ctx, sw_r)
    if hov_sw:
        ctx.input.cursor_shape = UI_CURSOR_POINTER
        ctx.input.hover_consumed = True
        if ctx.input.mouse_pressed(UI_BTN_LEFT):
            if picker.open and picker.owner_id == id:
                picker.open = False
            else:
                picker.open = True
                picker.owner_id = id
    var sw_border = th.accent if (hov_sw or (picker.open and picker.owner_id == id)) else th.border
    ui_panel(ctx, sw_r, color_rgba8, sw_border, th.radius_sm, th.border_px)

    # Editable #RRGGBB hex field beside swatch (bounded cleanly inside rect)
    var hex_x = sw_r.x1() + th.pad_xs
    var hex_w = max(rect.x1() - hex_x, Float32(48.0))
    var hex_r = UiRect(hex_x, rect.y, hex_w, rect.h)
    var hex_ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=picker.hex_buf)))
    var hres = ui_text_input(ctx, hex_id, hex_r, hex_ptr, picker.hex_len, 8, String("#RRGGBB"))
    if hres.changed or hres.committed:
        var parsed: UInt32 = 0
        if ui_parse_hex_color(Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(hex_ptr)), Int(picker.hex_len), parsed):
            if parsed != color_rgba8:
                color_rgba8 = parsed
                picker.last_rgba = parsed
                var hsv = ui_rgba8_to_hsv(parsed)
                if hsv[1] > 0.01:
                    picker.hue = hsv[0]
                picker.sat = hsv[1]
                picker.val = hsv[2]
                changed = True

    if not (picker.open and picker.owner_id == id):
        return changed

    # Deferred Z-overlay visual HSV picker + hue bar + 6 sober presets
    ui_overlay_begin(ctx)
    var pop_w = th.scaled(216.0)
    var pop_h = th.scaled(204.0)
    var px = min(max(rect.x, Float32(8.0)), max(ctx.fb_width - pop_w - Float32(8.0), Float32(8.0)))
    var py = rect.y1() + th.pad_xs
    if py + pop_h > ctx.fb_height - Float32(8.0):
        py = max(rect.y - pop_h - th.pad_xs, Float32(8.0))
    var pop = UiRect(px, py, pop_w, pop_h)
    ui_panel(ctx, pop, th.bg_overlay, th.border, th.radius_md, th.border_px, th.shadow_px)

    var pad = th.pad_sm
    var sv_r = UiRect(pop.x + pad, pop.y + pad, pop.w - pad * 2.0, th.scaled(112.0))
    comptime SV_COLS: Int = 12
    comptime SV_ROWS: Int = 8
    var cw = sv_r.w / Float32(SV_COLS)
    var ch = sv_r.h / Float32(SV_ROWS)
    var cl = ctx.clip.current()
    for row in range(SV_ROWS):
        var vf = Float32(1.0) - (Float32(row) + 0.5) / Float32(SV_ROWS)
        for col in range(SV_COLS):
            var sf = (Float32(col) + 0.5) / Float32(SV_COLS)
            var cell_col = ui_hsv_to_rgba8(picker.hue, sf, vf)
            var x0 = sv_r.x + Float32(col) * cw
            var y0 = sv_r.y + Float32(row) * ch
            ui_push_prim(ctx, UIPrimitive.panel_clipped(x0, y0, x0 + cw + 0.5, y0 + ch + 0.5, cl.x, cl.y, cl.x1(), cl.y1(), cell_col, 0, 0, 0))
    ui_panel(ctx, sv_r, 0, th.border, 0, th.border_px)

    var sv_id = ui_id_u64(id, 2)
    var hov_sv = ui_hit_test(ctx, sv_r)
    if hov_sv:
        ctx.input.cursor_shape = UI_CURSOR_CROSSHAIR
        ctx.input.hover_consumed = True
        if ctx.input.mouse_pressed(UI_BTN_LEFT):
            ctx.input.active_id = sv_id
    if ctx.input.active_id == sv_id and ctx.input.mouse_down(UI_BTN_LEFT):
        ctx.input.cursor_shape = UI_CURSOR_CROSSHAIR
        ctx.input.hover_consumed = True
        picker.sat = min(max((ctx.input.mouse_x - sv_r.x) / max(sv_r.w, Float32(1.0)), Float32(0.0)), Float32(1.0))
        picker.val = min(max(Float32(1.0) - (ctx.input.mouse_y - sv_r.y) / max(sv_r.h, Float32(1.0)), Float32(0.0)), Float32(1.0))
        color_rgba8 = ui_hsv_to_rgba8(picker.hue, picker.sat, picker.val)
        picker.last_rgba = color_rgba8
        picker.hex_len = Int32(ui_format_hex_color(color_rgba8, hex_ptr, 16))
        changed = True

    # Crosshair dot on SV plane
    var dot_x = sv_r.x + picker.sat * sv_r.w
    var dot_y = sv_r.y + (Float32(1.0) - picker.val) * sv_r.h
    var dot_sz = th.scaled(8.0)
    ui_panel(ctx, UiRect(dot_x - dot_sz * 0.5, dot_y - dot_sz * 0.5, dot_sz, dot_sz), color_rgba8, rgba8(255, 255, 255), UInt8(Int(dot_sz * 0.5)), 2)

    # Hue rainbow bar (18 discrete bands, smooth drag)
    var hue_r = UiRect(sv_r.x, sv_r.y1() + th.pad_sm, sv_r.w, th.scaled(16.0))
    comptime HUE_STEPS: Int = 18
    var hw = hue_r.w / Float32(HUE_STEPS)
    for k in range(HUE_STEPS):
        var hk = Float32(k) * (Float32(360.0) / Float32(HUE_STEPS))
        var x0 = hue_r.x + Float32(k) * hw
        ui_push_prim(ctx, UIPrimitive.panel_clipped(x0, hue_r.y, x0 + hw + 0.5, hue_r.y1(), cl.x, cl.y, cl.x1(), cl.y1(), ui_hsv_to_rgba8(hk, 0.90, 0.95), 0, 0, 0))
    ui_panel(ctx, hue_r, 0, th.border, 0, th.border_px)

    var hue_id = ui_id_u64(id, 3)
    var hov_h = ui_hit_test(ctx, hue_r)
    if hov_h:
        ctx.input.cursor_shape = UI_CURSOR_POINTER
        ctx.input.hover_consumed = True
        if ctx.input.mouse_pressed(UI_BTN_LEFT):
            ctx.input.active_id = hue_id
    if ctx.input.active_id == hue_id and ctx.input.mouse_down(UI_BTN_LEFT):
        ctx.input.cursor_shape = UI_CURSOR_POINTER
        ctx.input.hover_consumed = True
        var ht = min(max((ctx.input.mouse_x - hue_r.x) / max(hue_r.w, Float32(1.0)), Float32(0.0)), Float32(0.999))
        picker.hue = ht * Float32(360.0)
        color_rgba8 = ui_hsv_to_rgba8(picker.hue, picker.sat, picker.val)
        picker.last_rgba = color_rgba8
        picker.hex_len = Int32(ui_format_hex_color(color_rgba8, hex_ptr, 16))
        changed = True
    var h_x = hue_r.x + (picker.hue / Float32(360.0)) * hue_r.w
    ui_panel(ctx, UiRect(h_x - 2.0, hue_r.y - 2.0, 4.0, hue_r.h + 4.0), rgba8(255, 255, 255), rgba8(20, 20, 24), 2, 1)

    # 6 sober preset swatches + Done
    var sw_y = hue_r.y1() + th.pad_sm
    var q_sz = th.scaled(20.0)
    var presets = StaticTuple[UInt32, 6](
        rgba8(76, 154, 236), rgba8(122, 152, 184), rgba8(212, 158, 80),
        rgba8(120, 170, 136), rgba8(214, 104, 112), rgba8(168, 132, 232),
    )
    for k in range(6):
        var qr = UiRect(sv_r.x + Float32(k) * (q_sz + th.pad_xs), sw_y, q_sz, q_sz)
        var qh = ui_hit_test(ctx, qr)
        if qh:
            ctx.input.cursor_shape = UI_CURSOR_POINTER
            ctx.input.hover_consumed = True
            if ctx.input.mouse_pressed(UI_BTN_LEFT):
                color_rgba8 = presets[k]
                picker.sync_from_rgba(color_rgba8)
                changed = True
        ui_panel(ctx, qr, presets[k], th.text_primary if qh else th.border, th.radius_sm, th.border_px)

    # Dismiss if clicked outside popover & outside anchor rect
    if ctx.input.mouse_pressed(UI_BTN_LEFT) and not pop.contains(ctx.input.mouse_x, ctx.input.mouse_y) and not rect.contains(ctx.input.mouse_x, ctx.input.mouse_y):
        picker.open = False

    ui_overlay_end(ctx)
    return changed


def ui_segmented_3(
    mut ctx: UiContext,
    base_id: UInt64,
    rect: UiRect,
    l0: String,
    l1: String,
    l2: String,
    mut active_idx: UInt32,
) -> Bool:
    """Compact 3-way segmented control (e.g. 3D | 2D | UI viewport mode switcher)."""
    var th = ctx.theme
    ui_panel(ctx, rect, th.bg_input, th.border_subtle, th.radius_sm, th.border_px)
    var pad = Float32(2.0)
    var seg_w = max((rect.w - pad * 2.0) / Float32(3.0), Float32(16.0))
    var seg_h = max(rect.h - pad * 2.0, Float32(14.0))
    var changed = False
    for i in range(3):
        var sr = UiRect(rect.x + pad + Float32(i) * seg_w, rect.y + pad, seg_w, seg_h)
        var hov = ui_hit_test(ctx, sr)
        if hov:
            ctx.input.cursor_shape = UI_CURSOR_POINTER
            ctx.input.hover_consumed = True
            if ctx.input.mouse_pressed(UI_BTN_LEFT):
                if active_idx != UInt32(i):
                    active_idx = UInt32(i)
                    changed = True
        var is_act = active_idx == UInt32(i)
        var bg = th.accent if is_act else (th.bg_hover if hov else UInt32(0))
        if bg != 0:
            ui_panel(ctx, sr, bg, 0, th.radius_sm, 0)
        var fg = th.text_on_accent if is_act else (th.text_primary if hov else th.text_secondary)
        var lbl = l0 if i == 0 else (l1 if i == 1 else l2)
        ui_label(ctx, sr, lbl, fg, th.font_sm, False, True)
    return changed
