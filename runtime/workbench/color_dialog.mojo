"""Stage the visual or hexadecimal choice until the user applies it."""

from std.utils import StaticTuple
from abi.host import AllocPagesFn, FrameState, FreePagesFn
from scene.scene_components import SceneCompIds, rhi_lookup_scene_comp_ids
from ui.ui import (
    ICON_COLOR_PICK, UI_BTN_LEFT, UI_CURSOR_CROSSHAIR, UI_CURSOR_POINTER,
    UI_KEY_ENTER, UI_KEY_ESC, UiColorPickerState, UiContext, UiRect, UiTheme,
    ui_button, ui_emit_icon_ctx, ui_format_f32_into, ui_format_hex_color,
    ui_hit_test, ui_hsv_to_rgba8, ui_id, ui_id_u64, ui_label, ui_next_rect,
    ui_overlay_begin, ui_overlay_end, ui_panel, ui_parse_hex_color, ui_text_input, ui_tooltip,
)
from workbench.commands import CMD_SET_COLOR, EditorCommand, editor_dispatch_command
from workbench.scene_color import (
    COLOR_ALBEDO, COLOR_EMISSION, color_byte, linear_channel, preview_linear, scene_color,
)
from workbench.state import EditorWorldState, editor_set_status, ui_label_bytes
from workbench.undo import current_revision


def _title(target: UInt32) -> String:
    if target == COLOR_ALBEDO:
        return String("Albedo tint")
    if target == COLOR_EMISSION:
        return String("Emission")
    return String("Light color")


def _ink(color: UInt32) -> UInt32:
    var r = linear_channel(color_byte(color, 0))
    var g = linear_channel(color_byte(color, 1))
    var b = linear_channel(color_byte(color, 2))
    var light = r * 0.2126 + g * 0.7152 + b * 0.0722
    return UInt32(0x000000FF) if light > 0.179 else UInt32(0xFFFFFFFF)


def _format_hex(rgba: UInt32, into: Pointer[UInt8, MutAnyOrigin]) -> Int:
    """Takes an any-origin pointer: Mojo 1.3 marks a call with only untracked ones `tail call`, unsafe for a stack buffer."""
    return ui_format_hex_color(rgba, into.unsafe_origin_cast[MutUntrackedOrigin](), 8)


def _hex(mut ctx: UiContext, rect: UiRect, rgba: UInt32, ink: UInt32):
    var buf = Array[UInt8, 8](fill=0)
    var ptr = buf.unsafe_ptr().as_unsafe_any_origin()
    var n = _format_hex(rgba, ptr)
    ui_label_bytes(ctx, rect, ptr, n, ink, ctx.theme.font_md, False, True)


def _sample(mut ctx: UiContext, rect: UiRect, color: UInt32, border: UInt32):
    # A border on the fill itself would tint its pixels under the pointer.
    ui_panel(ctx, rect, border, 0, ctx.theme.radius_sm, 0)
    ui_panel(ctx, rect.inset(Float32(ctx.theme.border_px)), color, 0, ctx.theme.radius_sm, 0)


def draw_color_row(mut state: EditorWorldState, eid: UInt64, ids: SceneCompIds, target: UInt32):
    var rgba = scene_color(state.ecs, eid, ids, target)
    if rgba == 0:
        return
    var th = state.ui_ctx.theme
    var row = ui_next_rect(state.ui_ctx, 0, th.scaled(26))
    var width = min(max(row.w * Float32(0.58), th.scaled(130)), min(row.w * Float32(0.7), th.scaled(170)))
    var field = UiRect(row.x1() - width, row.y, width, row.h)
    var label = UiRect(row.x, row.y, row.w - width, row.h)
    ui_label(state.ui_ctx, label, _title(target), th.text_secondary, th.font_sm)
    if target == COLOR_ALBEDO and not state.inspector_input.picker.open:
        ui_tooltip(state.ui_ctx, label, String("Tint multiplies base color. White leaves it unchanged."))
    if ui_button(state.ui_ctx, ui_id_u64(ui_id("scene_color"), UInt64(target)), field, String("")):
        state.inspector_input.picker = UiColorPickerState()
        state.inspector_input.picker.open = True
        state.inspector_input.picker.sync_from_rgba(rgba)
        state.inspector_input.color_target = target
        state.inspector_input.color_draft = rgba
        state.inspector_input.color_revision = current_revision(state.undo)
        state.inspector_input.color_entity = eid
        state.inspector_input.invalid_hex = False
        state.ui_ctx.input.text_edit.active = False
        state.ui_ctx.input.focused_id = 0
        state.layout_dirty = 1
    var inner = field.inset(th.scaled(2))
    var ink = _ink(rgba)
    ui_panel(state.ui_ctx, inner, rgba, 0, th.radius_sm, 0)
    _hex(state.ui_ctx, inner, rgba, ink)
    if width >= th.scaled(122):
        var icon = th.scaled(14)
        _ = ui_emit_icon_ctx(state.ui_ctx, inner.x1() - icon - th.pad_xs, field.y + (field.h - icon)*0.5,
                             icon, ICON_COLOR_PICK, ink, state.ui_ctx.clip.current().intersect(field))


def _close(mut state: EditorWorldState):
    state.inspector_input.picker.open = False
    state.ui_ctx.input.text_edit.active = False
    state.ui_ctx.input.focused_id = 0
    state.ui_ctx.input.active_id = 0
    state.layout_dirty = 1


def _preview(mut ctx: UiContext, rect: UiRect, color: UInt32, title: String, hover: Bool):
    var th = ctx.theme
    ui_label(ctx, UiRect(rect.x, rect.y - th.scaled(24), rect.w, th.scaled(20)), title, th.text_secondary, th.font_md)
    _sample(ctx, rect, color, th.accent if hover else th.border)
    _hex(ctx, rect, color, _ink(color))


def _format_number(value: Float32, digits: Int, into: Pointer[UInt8, MutAnyOrigin]) -> Int:
    """Any-origin for the same reason as `_format_hex`."""
    return ui_format_f32_into(value, digits, into.unsafe_origin_cast[MutUntrackedOrigin](), 24)


def _number(mut ctx: UiContext, rect: UiRect, value: Float32, digits: Int):
    var buf = Array[UInt8, 24](fill=0)
    var ptr = buf.unsafe_ptr().as_unsafe_any_origin()
    var n = _format_number(value, digits, ptr)
    ui_label_bytes(ctx, rect, ptr, n, ctx.theme.text_primary, ctx.theme.font_md, True)


def _channels(mut state: EditorWorldState, x: Float32, y: Float32, ids: SceneCompIds, previous: UInt32):
    var th = state.ui_ctx.theme
    var s = th.dpi_scale
    var draft = state.inspector_input.color_draft
    var label = UiRect(x, y, 52*s, 24*s)
    var srgb = UiRect(x + 54*s, y, 42*s, 24*s)
    var linear = UiRect(x + 104*s, y, 104*s, 24*s)
    ui_label(state.ui_ctx, label, String("RGB"), th.text_secondary, th.font_sm)
    ui_label(state.ui_ctx, srgb, String("sRGB"), th.text_secondary, th.font_sm, True)
    ui_label(state.ui_ctx, linear, String("Linear"), th.text_secondary, th.font_sm, True)
    for i in range(3):
        var v = preview_linear(state.ecs, state.inspector_input.color_entity, ids,
                               state.inspector_input.color_target, previous, draft, i)
        var row = y + Float32(26 + i * 31)*s
        ui_panel(state.ui_ctx, UiRect(x, row, 208*s, s), th.border, 0, 0, 0)
        var tint = th.axis_x if i == 0 else (th.axis_y if i == 1 else th.axis_z)
        ui_panel(state.ui_ctx, UiRect(x, row + 11*s, 8*s, 8*s), tint, 0, th.radius_sm, 0)
        var name = String("R") if i == 0 else (String("G") if i == 1 else String("B"))
        ui_label(state.ui_ctx, UiRect(x + 16*s, row, 26*s, 30*s), name, th.text_primary, th.font_md)
        srgb.y = row + 3*s
        linear.y = srgb.y
        _number(state.ui_ctx, srgb, Float32(color_byte(draft, i)), 0)
        _number(state.ui_ctx, linear, v, 4)


def _pick(mut state: EditorWorldState, color: UInt32):
    state.inspector_input.color_draft = color
    state.inspector_input.invalid_hex = False
    state.inspector_input.picker.hex_len = 0
    state.inspector_input.picker.sync_from_rgba(color)


def _edit_hex(mut state: EditorWorldState, rect: UiRect):
    var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=state.inspector_input.picker.hex_buf)))
    var result = ui_text_input(state.ui_ctx, ui_id("color_hex"), rect, ptr, state.inspector_input.picker.hex_len, 16, String("#RRGGBB"))
    if result.changed or result.committed:
        var bytes = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ptr))
        var length = Int(state.inspector_input.picker.hex_len)
        var parsed: UInt32 = 0
        state.inspector_input.invalid_hex = length > 7 or not ui_parse_hex_color(bytes, length, parsed)
        if not state.inspector_input.invalid_hex:
            _pick(state, parsed)


def _drag(mut ctx: UiContext, rect: UiRect, id: UInt64) -> Bool:
    if ui_hit_test(ctx, rect):
        ctx.input.cursor_shape = UI_CURSOR_CROSSHAIR
        if ctx.input.mouse_pressed(UI_BTN_LEFT):
            ctx.input.active_id = id
    if ctx.input.active_id == id:
        # A quick tap can deliver press and release in the same frame.
        if ctx.input.mouse_pressed(UI_BTN_LEFT) or ctx.input.mouse_down(UI_BTN_LEFT):
            ctx.input.cursor_shape = UI_CURSOR_CROSSHAIR
            return True
        ctx.input.active_id = 0
    return False


def _fraction(pos: Float32, start: Float32, length: Float32) -> Float32:
    return min(max((pos - start) / max(length - 1, Float32(1)), Float32(0)), Float32(1))


def _plane(mut state: EditorWorldState, square: UiRect, strip: UiRect):
    var th = state.ui_ctx.theme
    var s = th.dpi_scale
    var hue = state.inspector_input.picker.hue
    var sat = state.inspector_input.picker.sat
    var val = state.inspector_input.picker.val
    if _drag(state.ui_ctx, strip, ui_id("color_hue")):
        hue = _fraction(state.ui_ctx.input.mouse_y, strip.y, strip.h) * 360
    elif _drag(state.ui_ctx, square, ui_id("color_sv")):
        sat = _fraction(state.ui_ctx.input.mouse_x, square.x, square.w)
        val = 1 - _fraction(state.ui_ctx.input.mouse_y, square.y, square.h)
    if hue != state.inspector_input.picker.hue or sat != state.inspector_input.picker.sat or val != state.inspector_input.picker.val:
        _pick(state, ui_hsv_to_rgba8(hue, sat, val))
        # Preserve hue and saturation at black and along the neutral edge.
        state.inspector_input.picker.hue = hue
        state.inspector_input.picker.sat = sat
        state.inspector_input.picker.val = val

    # V scales every sRGB channel equally. Composite black over the hue gradient
    # in pixel-aligned rows so the continuous plane costs O(width + height).
    var pixels = Int(square.w)
    var steps = min(256, pixels)
    for i in range(steps):
        var offset = Float32(i * pixels // steps)
        var size = Float32((i + 1) * pixels // steps) - offset
        var f = Float32(i) / Float32(steps - 1)
        var color = ui_hsv_to_rgba8(hue, f, 1)
        ui_panel(state.ui_ctx, UiRect(square.x + offset, square.y, size, square.h), color, 0, 0, 0)
        ui_panel(state.ui_ctx, UiRect(strip.x, strip.y + offset, strip.w, size), ui_hsv_to_rgba8(f*360, 1, 1), 0, 0, 0)
    for i in range(1, steps):
        var offset = Float32(i * pixels // steps)
        var size = Float32((i + 1) * pixels // steps) - offset
        var alpha = UInt32((255 * i) // (steps - 1))
        ui_panel(state.ui_ctx, UiRect(square.x, square.y + offset, square.w, size), alpha, 0, 0, 0)
    var cx = square.x + sat * (square.w - 1)
    var cy = square.y + (1 - val) * (square.h - 1)
    ui_panel(state.ui_ctx, UiRect(cx - 7*s, cy - 7*s, 14*s, 14*s), 0x101218FF, 0, UInt8(Int(7*s)), 0)
    ui_panel(state.ui_ctx, UiRect(cx - 6*s, cy - 6*s, 12*s, 12*s), state.inspector_input.color_draft,
             0xFFFFFFFF, UInt8(Int(6*s)), UInt8(max(1, Int(2*s))))
    var hy = strip.y + hue / 360 * (strip.h - 1)
    ui_panel(state.ui_ctx, UiRect(strip.x - 3*s, hy - 3*s, strip.w + 6*s, 6*s), 0xFFFFFFFF, 0x151821FF, 2, 1)


def draw_color_dialog(
    mut state: EditorWorldState, mut frame: FrameState, width: Float32, height: Float32,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var original = state.ui_ctx.theme
    # The docking layout clamps its working area to 640 x 360. Fit the actual framebuffer.
    var w = min(width, Float32(frame.fb_width)) if frame.fb_width != 0 else width
    var h = min(height, Float32(frame.fb_height)) if frame.fb_height != 0 else height
    var scale = min(original.dpi_scale, min(h / 344, w / 520))
    if scale < original.dpi_scale:
        state.ui_ctx.theme = UiTheme.make(scale, original.is_light, original.accent_id, original.custom_accent)
    # Draw above the grid and transform gizmo, emitted later by the viewport.
    ui_overlay_begin(state.ui_ctx)
    _draw_picker(state, frame, w, h, alloc_fn, free_fn)
    ui_overlay_end(state.ui_ctx)
    state.ui_ctx.theme = original


def _draw_picker(
    mut state: EditorWorldState, mut frame: FrameState, width: Float32, height: Float32,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var eid = state.inspector_input.color_entity
    var target = state.inspector_input.color_target
    var th = state.ui_ctx.theme
    var s = th.dpi_scale
    var panel = UiRect(Float32(Int((width - 504*s)*0.5)), Float32(Int((height - 328*s)*0.5)), 504*s, 328*s)
    var outside = not panel.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y)
    if (
        state.ui_ctx.input.key_pressed(UI_KEY_ESC)
        or (outside and state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT))
        or state.selected_entity_id != eid or current_revision(state.undo) != state.inspector_input.color_revision
    ):
        _close(state)
        return
    var ids = rhi_lookup_scene_comp_ids(state.ecs)
    var previous = scene_color(state.ecs, eid, ids, target)
    var x = panel.x
    var y = panel.y
    ui_panel(state.ui_ctx, UiRect(0, 0, width, height), 0x05080D73, 0, 0, 0)
    ui_panel(state.ui_ctx, panel, th.bg_panel, th.border, th.radius_lg, th.border_px, th.shadow_px)
    _ = ui_emit_icon_ctx(state.ui_ctx, x + 18*s, y + 18*s, 18*s, ICON_COLOR_PICK, th.accent, panel)
    ui_label(state.ui_ctx, UiRect(x + 46*s, y + 12*s, 194*s, 30*s), _title(target), th.text_primary, th.font_lg)
    _edit_hex(state, UiRect(x + 384*s, y + 12*s, 102*s, 30*s))

    var side = Float32(Int(204*s))
    var top = y + Float32(Int(56*s))
    var square = UiRect(x + Float32(Int(18*s)), top, side, side)
    var hue = UiRect(x + Float32(Int(236*s)), top, Float32(Int(20*s)), side)
    _plane(state, square, hue)
    var palette = StaticTuple[UInt32, 8](0xFFFFFFFF, 0x000000FF, 0xF04C52FF, 0xFFAB42FF, 0x71DB89FF, 0x34C7D9FF, 0x448AFFFF, 0xAD7AFFFF)
    for i in range(8):
        var rect = UiRect(square.x + Float32(i)*30.5*s, y + 281*s, 24*s, 24*s)
        var hover = ui_hit_test(state.ui_ctx, rect)
        _sample(state.ui_ctx, rect, palette[i], th.accent if hover else th.border)
        if hover:
            state.ui_ctx.input.cursor_shape = UI_CURSOR_POINTER
            if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT):
                _pick(state, palette[i])

    var old = UiRect(x + 278*s, y + 76*s, 99*s, 56*s)
    var hover = ui_hit_test(state.ui_ctx, old)
    if hover:
        state.ui_ctx.input.cursor_shape = UI_CURSOR_POINTER
        if state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT):
            _pick(state, previous)
    _preview(state.ui_ctx, old, previous, String("Previous"), hover)
    _preview(state.ui_ctx, UiRect(x + 387*s, old.y, old.w, old.h), state.inspector_input.color_draft, String("New"), False)
    _channels(state, old.x, y + 142*s, ids, previous)
    var invalid = state.inspector_input.invalid_hex
    ui_label(state.ui_ctx, UiRect(x + 260*s, y + 12*s, 114*s, 30*s), String("Use #RRGGBB") if invalid else String("Hex"),
             th.danger if invalid else th.text_secondary, th.font_md, True)
    var cancel = UiRect(old.x, y + 277*s, old.w, 32*s)
    if ui_button(state.ui_ctx, ui_id("color_cancel"), cancel, String("Cancel")):
        _close(state)
        return
    var ok = UiRect(x + 387*s, cancel.y, cancel.w, cancel.h)
    if invalid:
        ui_panel(state.ui_ctx, ok, th.bg_card, th.border, th.radius_sm, th.border_px)
        ui_label(state.ui_ctx, ok, String("Apply"), th.text_muted, th.font_sm, False, True)
    elif ui_button(state.ui_ctx, ui_id("color_apply"), ok, String("Apply"), True) or state.ui_ctx.input.key_pressed(UI_KEY_ENTER):
        var cmd = EditorCommand.make(CMD_SET_COLOR)
        cmd.arg0 = target
        cmd.arg1 = state.inspector_input.color_draft
        cmd.entity_id = eid
        _close(state)
        if cmd.arg1 != previous:
            if editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn).ok:
                editor_set_status(state, "Color applied")
