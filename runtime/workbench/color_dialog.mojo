"""Stage the visual or hexadecimal choice until the user applies it."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from scene.scene_components import SceneCompIds, rhi_lookup_scene_comp_ids
from ui.ui import (
    UI_BTN_LEFT, UI_KEY_ENTER, UI_KEY_ESC, UiColorPickerState, UiRect, UiTheme,
    ui_button, ui_color_picker, ui_format_hex_color, ui_id, ui_id_u64,
    ui_label, ui_next_rect, ui_panel, ui_parse_hex_color,
)
from workbench.commands import CMD_SET_COLOR, EditorCommand, editor_dispatch_command
from workbench.scene_color import COLOR_ALBEDO, COLOR_EMISSION, scene_color
from workbench.state import EditorWorldState, editor_set_status, ui_label_bytes
from workbench.undo import current_revision


def _title(target: UInt32) -> String:
    if target == COLOR_ALBEDO:
        return String("Albedo")
    if target == COLOR_EMISSION:
        return String("Emission")
    return String("Light color")


def draw_color_row(mut state: EditorWorldState, eid: UInt64, ids: SceneCompIds, target: UInt32):
    var rgba = scene_color(state.ecs, eid, ids, target)
    if rgba == 0:
        return
    var th = state.ui_ctx.theme
    var row = ui_next_rect(state.ui_ctx, 0, th.scaled(26))
    var width = min(row.w * Float32(0.58), th.scaled(172))
    var field = UiRect(row.x1() - width, row.y, width, row.h)
    ui_label(state.ui_ctx, UiRect(row.x, row.y, row.w - width, row.h), _title(target), th.text_secondary, th.font_sm)
    if ui_button(state.ui_ctx, ui_id_u64(ui_id("scene_color"), UInt64(target)), field, String("")):
        state.inspector_input.picker = UiColorPickerState()
        state.inspector_input.picker.open = True
        state.inspector_input.color_target = target
        state.inspector_input.color_draft = rgba
        state.inspector_input.color_revision = current_revision(state.undo)
        state.inspector_input.color_entity = eid
        state.inspector_input.invalid_hex = False
        state.ui_ctx.input.text_edit.active = False
        state.ui_ctx.input.focused_id = 0
        state.layout_dirty = 1
    var side = min(field.h - th.pad_xs * 2, field.w)
    var swatch = UiRect(field.x + th.pad_xs, field.y + th.pad_xs, side, side)
    ui_panel(state.ui_ctx, swatch, rgba, th.border, th.radius_sm, th.border_px)
    var buf = Array[UInt8, 8](fill=0)
    var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var n = ui_format_hex_color(rgba, ptr, 8)
    var x = swatch.x1() + th.pad_sm
    if x < field.x1():
        ui_label_bytes(state.ui_ctx, UiRect(x, field.y, field.x1() - x, field.h),
                       Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(ptr)), n, th.text_primary, th.font_sm)
    _ = buf.unsafe_ptr()


def _close(mut state: EditorWorldState):
    state.inspector_input.picker.open = False
    state.ui_ctx.input.text_edit.active = False
    state.ui_ctx.input.focused_id = 0
    state.ui_ctx.input.active_id = 0
    state.layout_dirty = 1


def draw_color_dialog(
    mut state: EditorWorldState, mut frame: FrameState, width: Float32, height: Float32,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    # Keep both confirmation buttons visible in compact, scaled windows.
    var original = state.ui_ctx.theme
    var scale = min(original.dpi_scale, min(height / 330, width / 248))
    if scale < original.dpi_scale:
        state.ui_ctx.theme = UiTheme.make(scale, original.is_light, original.accent_id, original.custom_accent)
    _draw_picker(state, frame, width, height, alloc_fn, free_fn)
    state.ui_ctx.theme = original


def _draw_picker(
    mut state: EditorWorldState, mut frame: FrameState, width: Float32, height: Float32,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var eid = state.inspector_input.color_entity
    var target = state.inspector_input.color_target
    var th = state.ui_ctx.theme
    var w = th.scaled(216)
    var h = th.scaled(322)
    var panel = UiRect((width - w) * 0.5 - th.pad_md, max((height - h) * 0.5, Float32(0)), w + th.pad_md * 2, h)
    var outside = not panel.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y)
    if (
        state.ui_ctx.input.key_pressed(UI_KEY_ESC)
        or (outside and state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT))
        or state.selected_entity_id != eid or current_revision(state.undo) != state.inspector_input.color_revision
    ):
        _close(state)
        return
    var x = panel.x + th.pad_md
    var row = th.scaled(26)
    var field = UiRect(x, panel.y + row + th.pad_xs, w, row)
    ui_panel(state.ui_ctx, panel, th.bg_overlay, th.border, th.radius_lg, th.border_px, th.shadow_px)
    var title = UiRect(x, panel.y, w, row)
    ui_label(state.ui_ctx, title, _title(target), th.text_primary, th.font_sm)
    ui_label(state.ui_ctx, title, String("sRGB"), th.text_muted, th.font_sm, True)
    var id = ui_id("color_dialog")
    var hex_id = ui_id_u64(id, 1)
    var editing = state.ui_ctx.input.focused_id == hex_id
    state.inspector_input.picker.owner_id = id
    var picked = ui_color_picker(state.ui_ctx, id, field, state.inspector_input.color_draft, state.inspector_input.picker)
    # The dialog owns dismissal and commits the entire interaction as one edit.
    state.inspector_input.picker.open = True
    if editing or state.ui_ctx.input.focused_id == hex_id:
        var bytes = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=state.ui_ctx.input.text_edit.buf)))
        var length = Int(state.ui_ctx.input.text_edit.length)
        var parsed: UInt32 = 0
        state.inspector_input.invalid_hex = length > 7 or not ui_parse_hex_color(bytes, length, parsed)
    elif picked:
        state.inspector_input.invalid_hex = False
    var y = panel.y1() - row - th.pad_sm
    var half = (w - th.pad_sm) * 0.5
    if ui_button(state.ui_ctx, ui_id("color_cancel"), UiRect(x, y, half, row), String("Cancel")):
        _close(state)
        return
    var ok = UiRect(x + half + th.pad_sm, y, half, row)
    if state.inspector_input.invalid_hex:
        ui_label(state.ui_ctx, ok, String("#RRGGBB"), th.danger, th.font_sm, False, True)
    elif ui_button(state.ui_ctx, ui_id("color_apply"), ok, String("Apply"), True) or state.ui_ctx.input.key_pressed(UI_KEY_ENTER):
        var cmd = EditorCommand.make(CMD_SET_COLOR)
        cmd.arg0 = target
        cmd.arg1 = state.inspector_input.color_draft
        cmd.entity_id = eid
        _close(state)
        if cmd.arg1 != scene_color(state.ecs, eid, rhi_lookup_scene_comp_ids(state.ecs), target):
            if editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn).ok:
                editor_set_status(state, "Color applied")
