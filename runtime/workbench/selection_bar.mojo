"""Keep batch operations separate from the primary object's properties."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ui.ui import UiRect, ui_toggle_pill, ui_id, ui_id_u64, ui_next_rect, ui_hit_test
from workbench.arrange import arrangement, CMD_ALIGN, CMD_DISTRIBUTE
from workbench.commands import EditorCommand, editor_dispatch_command
from workbench.state import EditorWorldState
from workbench.state_fmt import LabelText, ui_label_span
from workbench.tree_selection import selection_count


enum BarAction(TrivialRegisterPassable, Equatable):
    """Row of axis buttons in the selection bar."""

    case align
    case space

    def command(self) -> UInt16:
        match self:
            case BarAction.align: return CMD_ALIGN
            case BarAction.space: return CMD_DISTRIBUTE

    def title(self, axis: Int) -> String:
        match self:
            case BarAction.align: return String("Align X") if axis == 0 else (String("Align Y") if axis == 1 else String("Align Z"))
            case BarAction.space: return String("Space X") if axis == 0 else (String("Space Y") if axis == 1 else String("Space Z"))

    def hint(self) -> StaticString:
        match self:
            case BarAction.align: return "Align to primary at "
            case BarAction.space: return "Selection order, spacing "


def draw_selection_bar(
    mut state: EditorWorldState, mut frame: FrameState, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
) -> Bool:
    var count = selection_count(state.tree_selection, state.ecs, state.selected_entity_id)
    if count < 2:
        return False
    var th = state.ui_ctx.theme
    var heading = LabelText[80]()
    var title = ui_next_rect(state.ui_ctx, 0, th.scaled(20))
    heading.u64(UInt64(count))
    heading.text(" selected    Mixed")
    var any_mixed = False
    var eligible = False
    var hint: Optional[BarAction] = None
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
            heading.text(" X" if axis == 0 else (" Y" if axis == 1 else " Z"))
            for k in range(2 if offer_space else 1):
                var action = BarAction.align if k == 0 else BarAction.space
                var r = UiRect(row.x + Float32(axis) * (w + th.pad_xs), row.y if k == 0 else other.y, w, row.h)
                if ui_hit_test(state.ui_ctx, r):
                    hint = action
                    preview = plan.target if k == 0 else plan.spacing()
                if ui_toggle_pill(state.ui_ctx, ui_id_u64(ui_id("arrange"), UInt64(axis + k * 3)), r, action.title(axis), False):
                    var cmd = EditorCommand.make(action.command())
                    cmd.arg0 = UInt32(axis)
                    _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
                    return True
    if not any_mixed:
        heading = LabelText[80]()
        heading.u64(UInt64(count))
        heading.text(" selected   Same position" if eligible else " selected   Select siblings to align")
    ui_label_span(state.ui_ctx, title, heading.span(), th.accent, th.font_sm)
    var detail = LabelText[80]()
    if hint:
        detail.text(hint.value().hint())
        detail.f32(preview, 3)
    else:
        detail.text("Properties below affect only the primary")
    var h = ui_next_rect(state.ui_ctx, 0, th.scaled(20))
    ui_label_span(state.ui_ctx, h, detail.span(), th.text_secondary, th.font_sm)
    return False
