"""A drag previews in the ECS, then emits one command on release."""

from std.math import atan2, cos, sin
from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs.archetype import INVALID_ENTITY
from ecs.world import EntityFrame, ecs_frame, ecs_get_telemetry, ecs_parent_frame, ecs_set_local_pos
from math.vec import Vec3f
from math.xform import Quat
from renderer.planner import ScreenProj
from scene.scene_state import scene_state_get
from ui.ui import UI_MOD_SHIFT
from workbench.commands import (
    CMD_FLAG_HAS_X, CMD_FLAG_HAS_Y, CMD_FLAG_HAS_Z, CMD_FLAG_HAS_YAW,
    CMD_FLAG_NON_UNIFORM_SCALE, CMD_SET_ROTATION, CMD_SET_TRANSFORM, CMD_SRC_HUMAN,
    EditorCommand, editor_dispatch_command,
)
from workbench.inspector import inspector_write_field_f32
from workbench.rotation import DEGREES, turn_object, turns_alone, write_angle
from workbench.spatial import RENDER, gizmo_step, read_render_transform, snap_value
from workbench.state import (
    EditorWorldState, GIZMO_AXIS_NONE, GIZMO_AXIS_X, GIZMO_AXIS_Y, GIZMO_AXIS_Z,
    GIZMO_AXIS_XY, GIZMO_AXIS_XZ, GIZMO_AXIS_YZ, GIZMO_AXIS_UNIFORM,
    GIZMO_MODE_MOVE, GIZMO_MODE_SCALE, GIZMO_MODE_ROTATE, VIEW_MODE_3D,
)
from workbench.undo import undo_restore_current


def _preview(mut state: EditorWorldState, x: Float32, y: Float32, z: Float32, yaw: Float32, turn: Quat):
    var eid = state.gizmo_drag_entity
    if state.gizmo_drag_mode == GIZMO_MODE_MOVE:
        ecs_set_local_pos(state.ecs.raw_mut(), eid, x, y, z)
        state.ecs.raw_mut().waves_dirty = 1
    elif state.gizmo_drag_mode == GIZMO_MODE_SCALE:
        _ = inspector_write_field_f32(state.ecs, eid, RENDER, 0, x)
        _ = inspector_write_field_f32(state.ecs, eid, RENDER, 1, y)
        _ = inspector_write_field_f32(state.ecs, eid, RENDER, 2, z)
    elif turns_alone(state.ecs, eid) and turn.x == 0 and turn.z == 0:
        _ = write_angle(state.ecs, eid, 1, yaw)
    else:
        _ = turn_object(state.ecs, eid, turn)
    state.layout_dirty = 1


def finish_drag(
    mut state: EditorWorldState, mut frame: FrameState, cancel: Bool,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var eid = state.gizmo_drag_entity
    var tel = ecs_get_telemetry(state.ecs.raw(), eid)
    var mode = state.gizmo_drag_mode
    var x = state.gizmo_drag_start_x
    var y = state.gizmo_drag_start_y
    var z = state.gizmo_drag_start_z
    var yaw = state.gizmo_drag_start_yaw
    var turn = state.gizmo_drag_from.turn
    if tel.alive != 0:
        if cancel and mode == GIZMO_MODE_ROTATE and not turns_alone(state.ecs, eid):
            # The first step of the drag may have given components to the whole tree.
            if not undo_restore_current(state.undo, state.ecs, alloc_fn, free_fn):
                _preview(state, x, y, z, yaw, turn)
        elif cancel:
            _preview(state, x, y, z, yaw, turn)
        elif mode == GIZMO_MODE_ROTATE and not turns_alone(state.ecs, eid):
            var now = ecs_frame(state.ecs.raw(), eid).turn
            var cmd = EditorCommand.make(CMD_SET_ROTATION, CMD_SRC_HUMAN)
            cmd.entity_id = eid
            cmd.f0 = now.x
            cmd.f1 = now.y
            cmd.f2 = now.z
            cmd.f3 = now.w
            if now.x != turn.x or now.y != turn.y or now.z != turn.z or now.w != turn.w:
                if not editor_dispatch_command(state, frame, cmd, alloc_fn, free_fn).ok:
                    _preview(state, x, y, z, yaw, turn)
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
                    _preview(state, x, y, z, yaw, turn)
    state.gizmo_drag_entity = INVALID_ENTITY
    state.gizmo_drag_axis = GIZMO_AXIS_NONE
    state.layout_dirty = 1


def _bounded_scale(v: Float32) -> Float32:
    return min(max(v, Float32(0.08)), Float32(100))


def preview_drag(mut state: EditorWorldState, origin: ScreenProj, axes: EntityFrame) -> Float32:
    """Moves the object with the pointer, along or about `axes`. Returns what the readout shows."""
    var mx = state.ui_ctx.input.mouse_x
    var my = state.ui_ctx.input.mouse_y
    var mdx = mx - state.gizmo_drag_start_mx
    var mdy = my - state.gizmo_drag_start_my
    var fine = Float32(0.25) if (state.ui_ctx.input.modifiers & UI_MOD_SHIFT) != 0 else Float32(1)
    var x = state.gizmo_drag_start_x
    var y = state.gizmo_drag_start_y
    var z = state.gizmo_drag_start_z
    var yaw = state.gizmo_drag_start_yaw
    var from_ = state.gizmo_drag_from
    var turn = from_.turn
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
        var move = axes.carry(Vec3f(
            d if use_x else Float32(0),
            (e if axis == GIZMO_AXIS_XY else d) if use_y else Float32(0),
            (e if plane else d) if use_z else Float32(0),
        ))
        var up = ecs_parent_frame(state.ecs.raw(), state.gizmo_drag_entity)
        if not state.gizmo_local and step > 0:
            # The grid belongs to the world, whatever the parent does.
            if use_x: move.x = snap_value(from_.at.x + move.x, step) - from_.at.x
            if use_y: move.y = snap_value(from_.at.y + move.y, step) - from_.at.y
            if use_z: move.z = snap_value(from_.at.z + move.z, step) - from_.at.z
        var local = up.bring(move)
        x += local.x
        y += local.y
        z += local.z
        val = move.length()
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
        var swept = angle - state.gizmo_drag_angle
        if swept > 3.14159265: swept -= 6.28318530
        elif swept < -3.14159265: swept += 6.28318530
        state.gizmo_drag_angle = angle
        # Seen from behind, the ring turns the other way on screen.
        var spindle = axes.x if axis == GIZMO_AXIS_X else (axes.y if axis == GIZMO_AXIS_Y else axes.z)
        var eye = Vec3f(0, 0, 1)
        if state.view_mode == VIEW_MODE_3D:
            var cam = scene_state_get(state.ecs.raw())
            eye = Vec3f(sin(cam.cam_yaw) * cos(cam.cam_pitch), sin(cam.cam_pitch), cos(cam.cam_yaw) * cos(cam.cam_pitch))
        state.gizmo_drag_turn += (swept if spindle.dot(eye) < 0 else -swept) * fine
        if axis == GIZMO_AXIS_Y and turn.x == 0 and turn.z == 0:
            # An upright object snaps to round angles, not to steps from where it was.
            yaw = snap_value(yaw + state.gizmo_drag_turn, step)
            turn = Quat.from_yaw(yaw)
            val = yaw * DEGREES
        else:
            var angle = snap_value(state.gizmo_drag_turn, step)
            turn = Quat.from_axis_angle(spindle, angle).mul(turn)
            val = angle * DEGREES
    _preview(state, x, y, z, yaw, turn)
    return val
