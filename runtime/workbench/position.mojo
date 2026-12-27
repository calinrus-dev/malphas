"""Shared numeric inspector gestures. Preview while dragging and commit once."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from scene.scene_components import rhi_lookup_scene_comp_ids
from ui.ui import (
    ICON_UNDO, UI_KEY_TAB, UI_KEY_ENTER, UI_KEY_ESC, UI_MOD_SHIFT, UiRect,
    ui_float_scrubber, ui_icon_button, ui_id_u64, ui_next_rect,
)
from workbench.commands import (
    CMD_SET_FIELD_F32, CMD_ERR_FAILED, EditorCommand, editor_dispatch_command,
)
from workbench.state import EditorWorldState, LOG_WARN, editor_log
from workbench.inspector_input import numeric_error_id
from workbench.joints import JOINT_TARGET
from workbench.rotation import ROTATION_ID, turns_alone
from workbench.undo import undo_restore_current
from workbench.inspector_values import PropertyRange, inspector_write_field_f32, cone_cosine, cone_degrees
from workbench.state_fmt import LabelText, ui_label_span


def cancel_inspector_text(mut state: EditorWorldState):
    if state.ui_ctx.input.focused_id == state.inspector_input.text_owner:
        state.ui_ctx.input.text_edit.active = False
        state.ui_ctx.input.focused_id = 0
    state.inspector_input.text_owner = 0
    state.inspector_input.modified = False
    state.inspector_input.error_id = 0


@fieldwise_init
struct NumericTarget(TrivialRegisterPassable):
    var id: UInt64
    var value: Float32
    var y: Float32


struct NumericTraversal(Copyable, Movable):
    var first: NumericTarget
    var last: NumericTarget
    var target: NumericTarget
    var forward: Bool
    var backward: Bool

    def __init__(out self):
        self.first = NumericTarget(0, 0, 0)
        self.last = self.first
        self.target = self.first
        self.forward = False
        self.backward = False

    def visit(mut self, field: NumericTarget, tab: Bool, shift: Bool):
        if self.first.id == 0:
            self.first = field
        if self.forward and self.target.id == 0:
            self.target = field
        if tab:
            self.forward = not shift
            self.backward = shift
            if shift:
                self.target = self.last
        self.last = field

    def finish(self, mut state: EditorWorldState, viewport: UiRect):
        if not (self.forward or self.backward) or state.inspector_input.error_id != 0:
            return
        var item = self.target if self.target.id != 0 else (self.first if self.forward else self.last)
        state.ui_ctx.input.focused_id = item.id
        state.ui_ctx.input.text_edit.begin_f32(item.id, item.value, 3)
        state.inspector_input.text_owner = item.id
        state.inspector_input.modified = False
        var delta = item.y - viewport.y
        state.insp_scroll.scroll_y += delta - min(max(delta, Float32(0)), max(viewport.h - state.ui_ctx.theme.row_height, Float32(0)))
        state.layout_dirty = 1


def draw_numeric_field(
    mut state: EditorWorldState, mut frame: FrameState, mut traversal: NumericTraversal,
    eid: UInt64, cid: Int, index: Int, id: UInt64, rect: UiRect,
    label: String, accent: UInt32, stored: Float32, default_value: Float32,
    limits: PropertyRange, can_reset: Bool, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    direction_axis: Bool = False, cone: Bool = False, whole: Bool = False,
):
    var warning = numeric_error_id(cid, index)
    var current = cone_degrees(stored) if cone else stored
    var domain = PropertyRange(0, 90, 0.25) if cone else limits
    var th = state.ui_ctx.theme
    var field = rect
    var reset = False
    if can_reset and rect.w >= th.scaled(76):
        var w = th.scaled(18)
        field.w -= w
        var rr = UiRect(rect.x if accent != 0 else field.x1(), rect.y, w, rect.h)
        if accent != 0:
            field.x += w
        # Reserve the slot even when empty to keep fields still during a drag.
        if stored != default_value:
            reset = ui_icon_button(state.ui_ctx, ui_id_u64(id, 17), rr, ICON_UNDO, False, th.accent, String("Reset to default"))

    var editing = state.ui_ctx.input.focused_id == id and state.ui_ctx.input.text_edit.active
    var active = state.ui_ctx.input.active_id == id
    # Keep the original cosine between frames so Escape restores its exact bits.
    var raw_start = state.ui_ctx.input.drag_start_val
    var start = cone_degrees(raw_start) if cone and active else raw_start
    if cone and active:
        state.ui_ctx.input.drag_start_val = start
    var dragging = active and state.ui_ctx.input.drag_moved
    var tab = editing and state.ui_ctx.input.key_pressed(UI_KEY_TAB)
    traversal.visit(NumericTarget(id, current, field.y), tab, (state.ui_ctx.input.modifiers & UI_MOD_SHIFT) != 0)
    if tab:
        # Keep the text FIFO order. The new focus is assigned after all sections draw.
        for i in range(Int(state.ui_ctx.input.edit_ops_count)):
            if state.ui_ctx.input.edit_ops[i] == UI_KEY_TAB:
                state.ui_ctx.input.edit_ops[i] = UI_KEY_ENTER
    var value = current
    if active:
        state.ui_ctx.input.keyboard_consumed = True
        if state.ui_ctx.input.key_pressed(UI_KEY_ESC):
            state.ui_ctx.input.active_id = 0
            state.ui_ctx.input.drag_moved = False
            if dragging:
                value = start
                # The first step of the drag may have given components to a whole tree.
                var turned = cid == ROTATION_ID and not turns_alone(state.ecs, eid)
                if not turned or not undo_restore_current(state.undo, state.ecs, alloc_fn, free_fn):
                    _ = inspector_write_field_f32(state.ecs, eid, cid, index, raw_start, restoring_preview=True)
            dragging = False
    var result = ui_float_scrubber(state.ui_ctx, id, field, label, value, domain.step / th.dpi_scale,
                                   domain.low, domain.high, accent, 0 if whole else (1 if cid == ROTATION_ID else 3))
    if cone and state.ui_ctx.input.active_id == id:
        state.ui_ctx.input.drag_start_val = raw_start if active else stored
    var commit = dragging and result.committed and stored != raw_start
    if editing:
        state.inspector_input.modified |= state.ui_ctx.input.text_edit.changed
        if not result.editing:
            state.inspector_input.text_owner = 0
            if state.inspector_input.modified and not state.ui_ctx.input.text_edit.cancelled:
                # The widget clamps and rounds. Validate its raw buffer before writing.
                if not state.ui_ctx.input.text_edit.parse_f32(value) or value < domain.low or value > domain.high:
                    state.inspector_input.error_id = warning
                    editor_log(state, LOG_WARN, "Invalid property value. Check the range.")
                else:
                    commit = value != current
            state.inspector_input.modified = False
    elif result.editing:
        state.inspector_input.text_owner = id
        state.inspector_input.modified = False
        state.inspector_input.error_id = 0
        state.ui_ctx.input.keyboard_consumed = True
    elif result.changed and not result.committed:
        var preview = value
        if cone:
            preview = raw_start if value == start and active else cone_cosine(value)
        _ = inspector_write_field_f32(state.ecs, eid, cid, index, preview)
    if reset or commit:
        var cmd = EditorCommand.make(CMD_SET_FIELD_F32)
        cmd.entity_id = eid
        cmd.arg0 = UInt32(cid)
        cmd.arg1 = UInt32(index)
        if cone and not reset:
            value = stored if dragging else cone_cosine(value)
        cmd.f0 = default_value if reset else value
        var result_cmd = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
        if not result_cmd.ok and result_cmd.err_code == CMD_ERR_FAILED:
            state.inspector_input.error_id = warning
    if state.inspector_input.error_id == warning:
        var warning_text = LabelText[64]()
        if cone:
            warning_text.text("Use 0 to 90 deg, inner below outer")
        elif direction_axis:
            warning_text.text("Use -1 to 1 and a nonzero direction")
        elif index == JOINT_TARGET and cid == rhi_lookup_scene_comp_ids(state.ecs).joint_cid:
            warning_text.text("Use the ID of another object, or 0")
        else:
            var clip = (index == 2 or index == 3) and cid == rhi_lookup_scene_comp_ids(state.ecs).camera_cid
            if clip:
                warning_text.text("Use ")
            else:
                warning_text.text("Enter a number from ")
            warning_text.f32(domain.low, 0 if whole else 3)
            warning_text.text(" to ")
            warning_text.f32(domain.high, 0)
            if clip:
                warning_text.text(", near < far")
        var error = ui_next_rect(state.ui_ctx, 0.0, th.scaled(18))
        ui_label_span(state.ui_ctx, error, warning_text.span(), th.danger, th.font_sm)
