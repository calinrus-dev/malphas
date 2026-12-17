"""Sanctum material slots in the order baked into the showcase pack."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ui.ui import (
    ICON_CARET_DOWN, ICON_CARET_RIGHT, UI_KEY_ESC, UiRect, ui_id_u64,
    ui_label, ui_next_rect, ui_toggle_pill,
)
from workbench.commands import CMD_CYCLE_MATERIAL, CMD_SRC_HUMAN, EditorCommand, editor_dispatch_command
from workbench.state import EditorWorldState


@always_inline
def _sanctum_material(slot: UInt32) -> String:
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


def draw_material_menu(
    mut state: EditorWorldState, mut frame: FrameState, eid: UInt64,
    fid: UInt64, row: UiRect, slot: UInt32, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var th = state.ui_ctx.theme
    var label_w = min(row.w * Float32(0.30), th.scaled(76.0))
    ui_label(state.ui_ctx, UiRect(row.x, row.y, label_w, row.h), String("Material"), th.text_secondary, th.font_md)
    var button = UiRect(row.x + label_w, row.y, row.w - label_w, row.h)
    var opened = state.mat_picker.open
    if ui_toggle_pill(state.ui_ctx, fid, button, _sanctum_material(slot), opened,
                      ICON_CARET_DOWN if opened else ICON_CARET_RIGHT):
        state.mat_picker.open = not opened
    if not state.mat_picker.open:
        return
    if state.ui_ctx.input.key_pressed(UI_KEY_ESC):
        state.ui_ctx.input.keyboard_consumed = True
        state.mat_picker.open = False
        return

    # Inline choices share the Inspector clip, including its scroll and hit testing.
    for i in range(1, 11):
        var option = ui_next_rect(state.ui_ctx, 0.0, th.scaled(23.0))
        var active = slot == UInt32(i)
        if ui_toggle_pill(state.ui_ctx, ui_id_u64(fid, UInt64(i)), option, _sanctum_material(UInt32(i)), active):
            state.mat_picker.open = False
            if not active:
                var cmd = EditorCommand.make(CMD_CYCLE_MATERIAL, CMD_SRC_HUMAN)
                cmd.entity_id = eid
                cmd.arg0 = UInt32(i)
                _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
