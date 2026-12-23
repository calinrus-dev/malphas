"""A drag previews in the ECS, then emits one command on release."""

from std.math import atan2, sqrt
from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs.archetype import INVALID_ENTITY
from ecs.world import EntityTelemetry, ecs_get_telemetry, ecs_set_local_pos
from renderer.planner import ScreenProj
from scene.scene_state import scene_state_get
from ui.ui import UI_MOD_SHIFT
from workbench.commands import (
    CMD_FLAG_HAS_X, CMD_FLAG_HAS_Y, CMD_FLAG_HAS_Z, CMD_FLAG_HAS_YAW,
    CMD_FLAG_NON_UNIFORM_SCALE, CMD_SET_TRANSFORM, CMD_SRC_HUMAN,
    EditorCommand, editor_dispatch_command,
)
from workbench.inspector import inspector_write_field_f32
from workbench.spatial import RENDER, YAW, gizmo_step, read_render_transform, snap_value
from workbench.state import (
    EditorWorldState, GIZMO_AXIS_NONE, GIZMO_AXIS_X, GIZMO_AXIS_Y, GIZMO_AXIS_Z,
    GIZMO_AXIS_XY, GIZMO_AXIS_XZ, GIZMO_AXIS_YZ, GIZMO_AXIS_UNIFORM,
    GIZMO_MODE_MOVE, GIZMO_MODE_SCALE, GIZMO_MODE_ROTATE, VIEW_MODE_3D,
)


def _preview(mut state: EditorWorldState, x: Float32, y: Float32, z: Float32, yaw: Float32):
    var eid = state.gizmo_drag_entity
    if state.gizmo_drag_mode == GIZMO_MODE_MOVE:
        ecs_set_local_pos(state.ecs, eid, x, y, z)
        state.ecs.waves_dirty = 1
    elif state.gizmo_drag_mode == GIZMO_MODE_SCALE:
        _ = inspector_write_field_f32(state.ecs, eid, RENDER, 0, x)
        _ = inspector_write_field_f32(state.ecs, eid, RENDER, 1, y)
        _ = inspector_write_field_f32(state.ecs, eid, RENDER, 2, z)
    else:
        _ = inspector_write_field_f32(state.ecs, eid, RENDER, YAW, yaw)
    state.layout_dirty = 1


def finish_drag(
    mut state: EditorWorldState, mut frame: FrameState, cancel: Bool,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var eid = state.gizmo_drag_entity
    var tel = ecs_get_telemetry(state.ecs, eid)
    var mode = state.gizmo_drag_mode
    var x = state.gizmo_drag_start_x
    var y = state.gizmo_drag_start_y
    var z = state.gizmo_drag_start_z
    var yaw = state.gizmo_drag_start_yaw
    if tel.alive != 0:
        if cancel:
            _preview(state, x, y, z, yaw)
        else:
            var cmd = EditorCommand.make(CMD_SET_TRANSFORM, CMD_SRC_HUMAN)
            cmd.entity_id = eid
            if mode == GIZMO_MODE_MOVE:
                cmd.flags = CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z
                cmd.f0 = tel.local_x
                cmd.f1 = tel.local_y
                cmd.f2 = tel.local_z
            elif read_render_transform(state, eid, cmd.f0, cmd.f1, cmd.f2, cmd.f4):
                cmd.flags = CMD_FLAG_NON_UNIFORM_SCALE if mode == GIZMO_MODE_SCALE else CMD_FLAG_HAS_YAW
            var changed = cmd.f4 != yaw if mode == GIZMO_MODE_ROTATE else (cmd.f0 != x or cmd.f1 != y or cmd.f2 != z)
            if cmd.flags != 0 and changed:
                if not editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn).ok:
                    _preview(state, x, y, z, yaw)
    state.gizmo_drag_entity = INVALID_ENTITY
    state.gizmo_drag_axis = GIZMO_AXIS_NONE
    state.layout_dirty = 1


def _bounded_scale(v: Float32) -> Float32:
    return min(max(v, Float32(0.08)), Float32(100))


def preview_drag(
    mut state: EditorWorldState, tel: EntityTelemetry,
    origin: ScreenProj, sa: Float32, ca: Float32,
) -> Float32:
    var mx = state.ui_ctx.input.mouse_x
    var my = state.ui_ctx.input.mouse_y
    var mdx = mx - state.gizmo_drag_start_mx
    var mdy = my - state.gizmo_drag_start_my
    var fine = Float32(0.25) if (state.ui_ctx.input.modifiers & UI_MOD_SHIFT) != 0 else Float32(1)
    var x = state.gizmo_drag_start_x
    var y = state.gizmo_drag_start_y
    var z = state.gizmo_drag_start_z
    var yaw = state.gizmo_drag_start_yaw
    var axis = state.gizmo_drag_axis
    var step = gizmo_step(state)
    var val: Float32 = 0
    var ax = state.gizmo_axis_sx
    var ay = state.gizmo_axis_sy
    var d = (mdx * ax + mdy * ay) * fine / max(ax * ax + ay * ay, Float32(16))
    if abs(mdx) <= 1 and abs(mdy) <= 1:
        # A click, or a return to the press point, must not quantize the object.
        pass
    elif state.gizmo_drag_mode == GIZMO_MODE_MOVE:
        var e: Float32 = 0
        var plane = axis == GIZMO_AXIS_XY or axis == GIZMO_AXIS_XZ or axis == GIZMO_AXIS_YZ
        if plane:
            var bx = state.gizmo_axis2_sx
            var by = state.gizmo_axis2_sy
            var det = ax * by - ay * bx
            if abs(det) > 4:
                d = (mdx * by - mdy * bx) * fine / det
                e = (ax * mdy - ay * mdx) * fine / det
        if state.gizmo_local:
            d = snap_value(d, step)
            e = snap_value(e, step)
        var use_x = axis == GIZMO_AXIS_X or axis == GIZMO_AXIS_XY or axis == GIZMO_AXIS_XZ
        var use_y = axis == GIZMO_AXIS_Y or axis == GIZMO_AXIS_XY or axis == GIZMO_AXIS_YZ
        var use_z = axis == GIZMO_AXIS_Z or axis == GIZMO_AXIS_XZ or axis == GIZMO_AXIS_YZ
        var dx = d if use_x else Float32(0)
        var dz = (e if plane else d) if use_z else Float32(0)
        x += ca * dx + sa * dz
        z += ca * dz - sa * dx
        if use_y:
            y += e if axis == GIZMO_AXIS_XY else d
        if not state.gizmo_local and step > 0:
            # Hierarchy composition is additive translation only. Quantize in
            # world coordinates, then subtract the parent's world position.
            var px = tel.world_x - tel.local_x
            var py = tel.world_y - tel.local_y
            var pz = tel.world_z - tel.local_z
            if use_x: x = snap_value(x + px, step) - px
            if use_y: y = snap_value(y + py, step) - py
            if use_z: z = snap_value(z + pz, step) - pz
        var tx = x - state.gizmo_drag_start_x
        var ty = y - state.gizmo_drag_start_y
        var tz = z - state.gizmo_drag_start_z
        val = sqrt(tx * tx + ty * ty + tz * tz)
        if not plane and d < 0: val = -val
    elif state.gizmo_drag_mode == GIZMO_MODE_SCALE:
        if axis == GIZMO_AXIS_UNIFORM:
            val = _bounded_scale(snap_value(1 + (mdx - mdy) * Float32(0.006) * fine, step))
            x = _bounded_scale(x * val)
            y = _bounded_scale(y * val)
            z = _bounded_scale(z * val)
        else:
            var ds = d * Float32(0.65)
            if axis == GIZMO_AXIS_X: x = _bounded_scale(snap_value(x + ds, step))
            if axis == GIZMO_AXIS_Y: y = _bounded_scale(snap_value(y + ds, step))
            if axis == GIZMO_AXIS_Z: z = _bounded_scale(snap_value(z + ds, step))
            val = x if axis == GIZMO_AXIS_X else (y if axis == GIZMO_AXIS_Y else z)
    else:
        var angle = atan2(my - origin.sy, mx - origin.sx)
        var turn = angle - state.gizmo_drag_angle
        if turn > 3.14159265: turn -= 6.28318530
        elif turn < -3.14159265: turn += 6.28318530
        state.gizmo_drag_angle = angle
        # From below, the ring turns the other way on screen.
        var below = state.view_mode == VIEW_MODE_3D and scene_state_get(state.ecs).cam_pitch < 0
        state.gizmo_drag_turn += (turn if below else -turn) * fine
        yaw = snap_value(yaw + state.gizmo_drag_turn, step)
        val = yaw * Float32(57.2957795)
    _preview(state, x, y, z, yaw)
    return val
