"""Local position editing. Preview the gesture and record only the release."""

from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs.world import ecs_set_local_pos
from ui.ui import UI_KEY_ESC, UiRect, ui_id, ui_id_u64, ui_vec3_row
from workbench.commands import (
    CMD_FLAG_HAS_X, CMD_FLAG_HAS_Y, CMD_FLAG_HAS_Z, CMD_SET_TRANSFORM,
    CMD_SRC_HUMAN, EditorCommand, editor_dispatch_command,
)
from workbench.state import EditorWorldState, LOG_WARN, editor_set_status


def _position_axis(eid: UInt64, widget: UInt64) -> Int:
    if widget != 0:
        var base = ui_id_u64(ui_id("insp_vec3"), eid)
        for axis in range(1, 4):
            if widget == ui_id_u64(base, UInt64(axis)):
                return axis
    return 0


def editor_cancel_position_text(mut state: EditorWorldState):
    if _position_axis(state.inspector_entity, state.ui_ctx.input.focused_id) != 0:
        state.ui_ctx.input.text_edit.active = False
        state.ui_ctx.input.focused_id = 0
        state.position_text_changed = False


def draw_position_row(
    mut state: EditorWorldState, mut frame: FrameState, eid: UInt64, rect: UiRect,
    var x: Float32, var y: Float32, var z: Float32,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var axis = _position_axis(eid, state.ui_ctx.input.active_id)
    var editing = _position_axis(eid, state.ui_ctx.input.focused_id) != 0
    var start = state.ui_ctx.input.drag_start_val
    var dragging = axis != 0 and state.ui_ctx.input.drag_moved
    if axis != 0:
        state.ui_ctx.input.keyboard_consumed = True
        if state.ui_ctx.input.key_pressed(UI_KEY_ESC):
            state.ui_ctx.input.active_id = 0
            state.ui_ctx.input.drag_moved = False
            if dragging:
                if axis == 1: x = start
                if axis == 2: y = start
                if axis == 3: z = start
                ecs_set_local_pos(state.ecs, eid, x, y, z)
                state.ecs.waves_dirty = 1
            dragging = False

    var result = ui_vec3_row(
        state.ui_ctx, ui_id_u64(ui_id("insp_vec3"), eid), rect, String(""),
        x, y, z, 0.02 / state.ui_ctx.theme.dpi_scale, -1000.0, 1000.0, 3,
    )
    if editing:
        state.position_text_changed |= state.ui_ctx.input.text_edit.changed
        if not result.editing and not result.committed and not state.ui_ctx.input.text_edit.cancelled:
            editor_set_status(state, "Invalid position. Enter a number.", LOG_WARN)
        # Committing a rounded display string must leave the exact float intact.
        if not state.position_text_changed:
            return
    else:
        state.position_text_changed = False

    if result.changed and not result.committed:
        ecs_set_local_pos(state.ecs, eid, x, y, z)
        state.ecs.waves_dirty = 1
    elif result.committed and (result.changed or dragging):
        if dragging and (x if axis == 1 else (y if axis == 2 else z)) == start:
            return
        var cmd = EditorCommand.make(CMD_SET_TRANSFORM, CMD_SRC_HUMAN)
        cmd.entity_id = eid
        cmd.flags = CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z
        cmd.f0 = x
        cmd.f1 = y
        cmd.f2 = z
        _ = editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn)
