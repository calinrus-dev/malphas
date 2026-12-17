"""Keep batch operations separate from the primary object's properties."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ui.ui import UiRect, ui_toggle_pill, ui_id, ui_id_u64, ui_next_rect, ui_hit_test
from workbench.arrange import arrangement, CMD_ALIGN, CMD_DISTRIBUTE
from workbench.commands import EditorCommand, editor_dispatch_command
from workbench.state import EditorWorldState, fmt_str, fmt_u64, fmt_f32, ui_label_bytes
from workbench.tree_selection import selection_count


def draw_selection_bar(
    mut state: EditorWorldState, mut frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    var count = selection_count(state.tree_selection, state.ecs, state.selected_entity_id)
    if count < 2:
        return False
    var th = state.ui_ctx.theme
    var buf = Array[UInt8, 80](fill=0)
    var p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var n = 0
    var title = ui_next_rect(state.ui_ctx, 0, th.scaled(20))
    fmt_u64(p, n, 80, UInt64(count))
    fmt_str(p, n, 80, " selected    Mixed")
    var any_mixed = False
    var eligible = False
    var hint = 0
    var preview = Float32(0)
    var row = ui_next_rect(state.ui_ctx, 0, th.scaled(24))
    var w = (row.w - th.pad_xs * 2) / 3
    var offer_space = count >= 3
    var other = ui_next_rect(state.ui_ctx, 0, th.scaled(24)) if offer_space else UiRect.empty()
    for axis in range(3):
        var plan = arrangement(state, axis)
        eligible = plan.valid
        if plan.valid and plan.low != plan.high:
            any_mixed = True
            fmt_str(p, n, 80, " X" if axis == 0 else (" Y" if axis == 1 else " Z"))
            for k in range(2 if offer_space else 1):
                var r = UiRect(row.x + Float32(axis) * (w + th.pad_xs), row.y if k == 0 else other.y, w, row.h)
                if ui_hit_test(state.ui_ctx, r):
                    hint = k + 1
                    preview = plan.target if k == 0 else plan.spacing()
                var text = String("Align X") if axis == 0 else (String("Align Y") if axis == 1 else String("Align Z"))
                if k == 1:
                    text = String("Space X") if axis == 0 else (String("Space Y") if axis == 1 else String("Space Z"))
                if ui_toggle_pill(state.ui_ctx, ui_id_u64(ui_id("arrange"), UInt64(axis + k * 3)), r, text, False):
                    var cmd = EditorCommand.make(CMD_ALIGN if k == 0 else CMD_DISTRIBUTE)
                    cmd.arg0 = UInt32(axis)
                    _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
                    return True
    if not any_mixed:
        n = 0
        fmt_u64(p, n, 80, UInt64(count))
        fmt_str(p, n, 80, " selected   Same position" if eligible else " selected   Select siblings to align")
    ui_label_bytes(state.ui_ctx, title, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(p)), n, th.accent, th.font_sm)
    n = 0
    if hint != 0:
        fmt_str(p, n, 80, "Align to primary at " if hint == 1 else "Selection order, spacing ")
        fmt_f32(p, n, 80, preview, 3)
    else:
        fmt_str(p, n, 80, "Properties below affect only the primary")
    var h = ui_next_rect(state.ui_ctx, 0, th.scaled(20))
    ui_label_bytes(state.ui_ctx, h, Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(p)), n, th.text_secondary, th.font_sm)
    _ = buf.unsafe_ptr()
    return False
