"""Prefer published base materials, then the native defaults or the legacy Sanctum menu."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs.registry import FieldDesc
from workbench.property_names import scene_choice
from ui.ui import (
    ICON_CARET_DOWN, ICON_CARET_RIGHT, UI_BTN_LEFT, UI_KEY_ESC, UiRect, ui_id_u64,
    ui_label, ui_next_rect, ui_toggle_pill, ui_tooltip,
)
from workbench.commands import CMD_CYCLE_MATERIAL, CMD_SET_SCENE_CHOICE, CMD_SRC_HUMAN, EditorCommand, editor_dispatch_command
from workbench.state import EditorWorldState, fmt_str, fmt_u64, ui_label_bytes
from workbench.state_fmt import ui_label_span


@always_inline
def _fallback_material(slot: UInt32, builtin: Bool) -> String:
    # malphas_default_pbr_materials in vk_mesh.c differs from the baked Sanctum palette.
    if builtin:
        if slot == 4: return String("Honed basalt")
        if slot == 9: return String("Emerald bronze")
    if slot == 1: return String("Obsidian titanium")
    if slot == 2: return String("Machined brass")
    if slot == 3: return String("Sirius jade")
    if slot == 4: return String("Pietra limestone")
    if slot == 5: return String("Basalt column")
    if slot == 6: return String("Basalt louver")
    if slot == 7: return String("Ochre travertine")
    if slot == 8: return String("Alabaster cove")
    if slot == 9: return String("Patina emerald")
    if slot == 10: return String("Mirror obsidian")
    return String("Custom")


def _show_name(mut state: EditorWorldState, row: UiRect, index: Int):
    var th = state.ui_ctx.theme
    var addr = Int(Pointer(to=state.materials.names)) + index * 48
    var ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=addr)
    var inset = th.scaled(20.0)
    var rect = UiRect(row.x + inset, row.y, max(row.w - inset - th.pad_sm, Float32(0)), row.h)
    ui_label_bytes(state.ui_ctx, rect, ptr, Int(state.materials.lengths[index]), th.text_primary, th.font_sm)


def draw_property_menu(
    mut state: EditorWorldState, mut frame: FrameState, eid: UInt64,
    fid: UInt64, row: UiRect, slot: UInt32, cid: Int, index: Int, fd: FieldDesc,
    options: Int, name: Span[UInt8, _],
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var th = state.ui_ctx.theme
    var material = cid == 3
    var label_w = min(row.w * Float32(0.39), th.scaled(105.0))
    var label = UiRect(row.x, row.y, label_w, row.h)
    ui_label_span(state.ui_ctx, label, name, th.text_secondary, th.font_sm)
    if material and not state.mat_picker.open:
        ui_tooltip(state.ui_ctx, label, String("Changing the base keeps your surface edits."))
    var button = UiRect(row.x + label_w, row.y, row.w - label_w, row.h)
    var opened = state.mat_picker.open and state.mat_picker.owner_id == fid
    var text = _fallback_material(slot, state.meshes.builtin_pool) if material else scene_choice(fd, slot)
    var resolved = material and state.materials.published
    if resolved and state.materials.count == 0:
        if opened:
            state.mat_picker.open = False
        ui_label(state.ui_ctx, button, String("Unavailable"), th.text_muted, th.font_sm)
        return
    var index_in_pack = state.materials.find(slot) if resolved else -1
    if resolved:
        text = String("")
    var unknown = index_in_pack < 0 and len(text.as_bytes()) == 0
    if ui_toggle_pill(state.ui_ctx, fid, button, text, opened, ICON_CARET_DOWN if opened else ICON_CARET_RIGHT):
        state.mat_picker.open = not opened
        state.mat_picker.owner_id = fid
        state.layout_dirty = 1
    if index_in_pack >= 0:
        _show_name(state, button, index_in_pack)
    if unknown:
        var buf = Array[UInt8, 24](fill=0)
        var ptr = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
        var n = 0
        fmt_str(ptr, n, 24, "Unknown ")
        fmt_u64(ptr, n, 24, UInt64(slot))
        ui_label_bytes(state.ui_ctx, button.inset_xy(th.pad_sm, 0), Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(ptr)), n, th.warning, th.font_sm, True)
        _ = buf.unsafe_ptr()
    if not state.mat_picker.open or state.mat_picker.owner_id != fid:
        return
    state.ui_ctx.input.keyboard_consumed = True
    if state.ui_ctx.input.key_pressed(UI_KEY_ESC):
        state.mat_picker.open = False
        state.layout_dirty = 1
        return

    # Inline choices share the Inspector clip, including its scroll and hit testing.
    var inside = button.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y)
    for i in range(state.materials.count if resolved else options):
        var value = UInt32(i + 1 if material else i)
        if resolved:
            value = state.materials.handles[i]
        var option = ui_next_rect(state.ui_ctx, 0.0, th.scaled(23.0))
        inside |= option.contains(state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y)
        var active = slot == value
        var item = _fallback_material(value, state.meshes.builtin_pool) if material else scene_choice(fd, value)
        if resolved:
            item = String("")
        var picked = ui_toggle_pill(state.ui_ctx, ui_id_u64(fid, UInt64(value) + 1 if resolved else UInt64(i + 1)), option, item, active)
        if resolved:
            _show_name(state, option, i)
        if picked:
            state.mat_picker.open = False
            state.layout_dirty = 1
            if not active:
                var cmd = EditorCommand.make(CMD_CYCLE_MATERIAL if material else CMD_SET_SCENE_CHOICE, CMD_SRC_HUMAN)
                cmd.entity_id = eid
                cmd.arg0 = value if material else UInt32(cid)
                cmd.arg1 = UInt32(index)
                cmd.flags = UInt8(0) if material else UInt8(value)
                _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
    if not inside and state.ui_ctx.input.mouse_pressed(UI_BTN_LEFT):
        state.mat_picker.open = False
        state.layout_dirty = 1
