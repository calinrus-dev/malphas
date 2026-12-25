"""A drag previews in the ECS, then emits one command on release."""

from std.math import atan2, cos, sin
from abi.host import AllocPagesFn, FrameState, FreePagesFn
from ecs.archetype import INVALID_ENTITY
from ecs.world import EntityFrame, ecs_frame, ecs_get_telemetry, ecs_parent_frame, ecs_set_local_pos
from math.vec import Vec3f
from math.xform import Quat
from renderer.planner import ScreenProj
from scene.scene_state import scene_state_get
from ui.ui import UI_MOD_SHIFT, UiRect, ui_panel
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
    GIZMO_AXIS_XY, GIZMO_AXIS_XZ, GIZMO_AXIS_YZ, GIZMO_AXIS_UNIFORM, VIEW_MODE_3D,
    fmt_f32, fmt_str, ui_label_bytes,
)
from workbench.undo import undo_restore_current


enum GizmoMode(TrivialRegisterPassable, Equatable):
    """Decoded `GIZMO_MODE_*`. The editor state keeps the integer."""

    case move
    case rotate
    case scale

    @staticmethod
    def from_u32(raw: UInt32) -> Self:
        match raw:
            case 0: return GizmoMode.move
            case 2: return GizmoMode.scale
            case _: return GizmoMode.rotate


enum GizmoAxis(TrivialRegisterPassable, Equatable):
    """Decoded `GIZMO_AXIS_*`. The editor state and GPU picks keep the integer."""

    case none
    case x
    case y
    case z
    case xy
    case xz
    case yz
    case uniform

    @staticmethod
    def from_u32(raw: UInt32) -> Self:
        match raw:
            case 1: return GizmoAxis.x
            case 2: return GizmoAxis.y
            case 3: return GizmoAxis.z
            case 4: return GizmoAxis.xy
            case 5: return GizmoAxis.xz
            case 6: return GizmoAxis.yz
            case 7: return GizmoAxis.uniform
            case _: return GizmoAxis.none

    def to_u32(self) -> UInt32:
        match self:
            case GizmoAxis.none: return GIZMO_AXIS_NONE
            case GizmoAxis.x: return GIZMO_AXIS_X
            case GizmoAxis.y: return GIZMO_AXIS_Y
            case GizmoAxis.z: return GIZMO_AXIS_Z
            case GizmoAxis.xy: return GIZMO_AXIS_XY
            case GizmoAxis.xz: return GIZMO_AXIS_XZ
            case GizmoAxis.yz: return GIZMO_AXIS_YZ
            case GizmoAxis.uniform: return GIZMO_AXIS_UNIFORM

    def is_plane(self) -> Bool:
        match self:
            case GizmoAxis.xy | GizmoAxis.xz | GizmoAxis.yz: return True
            case GizmoAxis.none | GizmoAxis.x | GizmoAxis.y | GizmoAxis.z | GizmoAxis.uniform: return False

    def along(self, d: Float32, e: Float32) -> Vec3f:
        """A step of `d` on the first axis of the handle and `e` on the second."""
        match self:
            case GizmoAxis.x: return Vec3f(d, 0, 0)
            case GizmoAxis.y: return Vec3f(0, d, 0)
            case GizmoAxis.z: return Vec3f(0, 0, d)
            case GizmoAxis.xy: return Vec3f(d, e, 0)
            case GizmoAxis.xz: return Vec3f(d, 0, e)
            case GizmoAxis.yz: return Vec3f(0, d, e)
            case GizmoAxis.none | GizmoAxis.uniform: return Vec3f(0, 0, 0)

    def label(self) -> String:
        match self:
            case GizmoAxis.x: return String("X")
            case GizmoAxis.y: return String("Y")
            case GizmoAxis.z: return String("Z")
            case GizmoAxis.none | GizmoAxis.xy | GizmoAxis.xz | GizmoAxis.yz | GizmoAxis.uniform: return String("")


@fieldwise_init
struct AxisTips(TrivialRegisterPassable):
    """The pivot and the end of each axis on the screen, and the world length of an axis."""
    var origin: ScreenProj
    var x: ScreenProj
    var y: ScreenProj
    var z: ScreenProj
    var length: Float32


def _preview(mut state: EditorWorldState, x: Float32, y: Float32, z: Float32, yaw: Float32, turn: Quat):
    var eid = state.gizmo_drag_entity
    match GizmoMode.from_u32(state.gizmo_drag_mode):
        case GizmoMode.move:
            ecs_set_local_pos(state.ecs, eid, x, y, z)
            state.ecs.waves_dirty = 1
        case GizmoMode.scale:
            _ = inspector_write_field_f32(state.ecs, eid, RENDER, 0, x)
            _ = inspector_write_field_f32(state.ecs, eid, RENDER, 1, y)
            _ = inspector_write_field_f32(state.ecs, eid, RENDER, 2, z)
        case GizmoMode.rotate:
            if turns_alone(state.ecs, eid) and turn.x == 0 and turn.z == 0:
                _ = write_angle(state.ecs, eid, 1, yaw)
            else:
                _ = turn_object(state.ecs, eid, turn)
    state.layout_dirty = 1


def begin_drag(
    mut state: EditorWorldState, axis: GizmoAxis, tips: AxisTips, stands: EntityFrame, scale: Vec3f, yaw: Float32,
):
    var eid = state.selected_entity_id
    var mx = state.ui_ctx.input.mouse_x
    var my = state.ui_ctx.input.mouse_y
    state.cam_anim_active = 0
    state.gizmo_drag_entity = eid
    state.gizmo_drag_mode = state.gizmo_mode
    state.gizmo_drag_axis = axis.to_u32()
    state.gizmo_drag_start_mx = mx
    state.gizmo_drag_start_my = my
    state.gizmo_drag_angle = atan2(my - tips.origin.sy, mx - tips.origin.sx)
    state.gizmo_drag_turn = 0
    state.gizmo_drag_from = stands
    var start = scale
    if GizmoMode.from_u32(state.gizmo_mode) == GizmoMode.move:
        var tel = ecs_get_telemetry(state.ecs, eid)
        start = Vec3f(tel.local_x, tel.local_y, tel.local_z)
    else:
        state.gizmo_drag_start_yaw = yaw if turns_alone(state.ecs, eid) else stands.turn.angles().y
    state.gizmo_drag_start_x = start.x
    state.gizmo_drag_start_y = start.y
    state.gizmo_drag_start_z = start.z
    var first = tips.z
    var second = tips.z
    match axis:
        case GizmoAxis.x | GizmoAxis.xz: first = tips.x
        case GizmoAxis.y | GizmoAxis.yz: first = tips.y
        case GizmoAxis.xy:
            first = tips.x
            second = tips.y
        case GizmoAxis.none | GizmoAxis.z | GizmoAxis.uniform: pass
    state.gizmo_axis_sx = (first.sx - tips.origin.sx) / tips.length
    state.gizmo_axis_sy = (first.sy - tips.origin.sy) / tips.length
    state.gizmo_axis2_sx = (second.sx - tips.origin.sx) / tips.length
    state.gizmo_axis2_sy = (second.sy - tips.origin.sy) / tips.length
    state.ui_ctx.input.hover_consumed = True
    state.layout_dirty = 1


def finish_drag(
    mut state: EditorWorldState, mut frame: FrameState, cancel: Bool,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
):
    var eid = state.gizmo_drag_entity
    var tel = ecs_get_telemetry(state.ecs, eid)
    var mode = GizmoMode.from_u32(state.gizmo_drag_mode)
    var x = state.gizmo_drag_start_x
    var y = state.gizmo_drag_start_y
    var z = state.gizmo_drag_start_z
    var yaw = state.gizmo_drag_start_yaw
    var turn = state.gizmo_drag_from.turn
    if tel.alive != 0:
        if cancel and mode == GizmoMode.rotate and not turns_alone(state.ecs, eid):
            # The first step of the drag may have given components to the whole tree.
            if not undo_restore_current(state.undo, state.ecs, alloc_fn, free_fn):
                _preview(state, x, y, z, yaw, turn)
        elif cancel:
            _preview(state, x, y, z, yaw, turn)
        elif mode == GizmoMode.rotate and not turns_alone(state.ecs, eid):
            var now = ecs_frame(state.ecs, eid).turn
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
            if mode == GizmoMode.move:
                cmd.flags = CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z
                cmd.f0 = tel.local_x
                cmd.f1 = tel.local_y
                cmd.f2 = tel.local_z
            elif read_render_transform(state, eid, cmd.f0, cmd.f1, cmd.f2, cmd.f4):
                cmd.flags = CMD_FLAG_NON_UNIFORM_SCALE if mode == GizmoMode.scale else CMD_FLAG_HAS_YAW
            var changed = cmd.f4 != yaw if mode == GizmoMode.rotate else (cmd.f0 != x or cmd.f1 != y or cmd.f2 != z)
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
    var axis = GizmoAxis.from_u32(state.gizmo_drag_axis)
    var step = gizmo_step(state)
    var val: Float32 = 0
    var ax = state.gizmo_axis_sx
    var ay = state.gizmo_axis_sy
    var d = (mdx * ax + mdy * ay) * fine / max(ax * ax + ay * ay, Float32(16))
    # A click, or a return to the press point, must not quantize the object.
    if abs(mdx) > 1 or abs(mdy) > 1:
        match GizmoMode.from_u32(state.gizmo_drag_mode):
            case GizmoMode.move:
                var e: Float32 = 0
                if axis.is_plane():
                    var bx = state.gizmo_axis2_sx
                    var by = state.gizmo_axis2_sy
                    var det = ax * by - ay * bx
                    if abs(det) > 4:
                        d = (mdx * by - mdy * bx) * fine / det
                        e = (ax * mdy - ay * mdx) * fine / det
                if state.gizmo_local:
                    d = snap_value(d, step)
                    e = snap_value(e, step)
                var move = axes.carry(axis.along(d, e))
                var up = ecs_parent_frame(state.ecs, state.gizmo_drag_entity)
                if not state.gizmo_local and step > 0:
                    # The grid belongs to the world, whatever the parent does.
                    var on = axis.along(1, 1)
                    if on.x != 0: move.x = snap_value(from_.at.x + move.x, step) - from_.at.x
                    if on.y != 0: move.y = snap_value(from_.at.y + move.y, step) - from_.at.y
                    if on.z != 0: move.z = snap_value(from_.at.z + move.z, step) - from_.at.z
                var local = up.bring(move)
                x += local.x
                y += local.y
                z += local.z
                val = move.length()
                if not axis.is_plane() and d < 0: val = -val
            case GizmoMode.scale:
                var ds = d * Float32(0.65)
                match axis:
                    case GizmoAxis.uniform:
                        val = _bounded_scale(snap_value(1 + (mdx - mdy) * Float32(0.006) * fine, step))
                        x = _bounded_scale(x * val)
                        y = _bounded_scale(y * val)
                        z = _bounded_scale(z * val)
                    case GizmoAxis.x:
                        x = _bounded_scale(snap_value(x + ds, step))
                        val = x
                    case GizmoAxis.y:
                        y = _bounded_scale(snap_value(y + ds, step))
                        val = y
                    case GizmoAxis.z:
                        z = _bounded_scale(snap_value(z + ds, step))
                        val = z
                    case GizmoAxis.none | GizmoAxis.xy | GizmoAxis.xz | GizmoAxis.yz: pass
            case GizmoMode.rotate:
                var angle = atan2(my - origin.sy, mx - origin.sx)
                var swept = angle - state.gizmo_drag_angle
                if swept > 3.14159265: swept -= 6.28318530
                elif swept < -3.14159265: swept += 6.28318530
                state.gizmo_drag_angle = angle
                # Seen from behind, the ring turns the other way on screen.
                var spindle = axes.carry(axis.along(1, 0))
                var eye = Vec3f(0, 0, 1)
                if state.view_mode == VIEW_MODE_3D:
                    var cam = scene_state_get(state.ecs)
                    eye = Vec3f(sin(cam.cam_yaw) * cos(cam.cam_pitch), sin(cam.cam_pitch), cos(cam.cam_yaw) * cos(cam.cam_pitch))
                state.gizmo_drag_turn += (swept if spindle.dot(eye) < 0 else -swept) * fine
                if axis == GizmoAxis.y and turn.x == 0 and turn.z == 0:
                    # An upright object snaps to round angles, not to steps from where it was.
                    yaw = snap_value(yaw + state.gizmo_drag_turn, step)
                    turn = Quat.from_yaw(yaw)
                    val = yaw * DEGREES
                else:
                    var snapped = snap_value(state.gizmo_drag_turn, step)
                    turn = Quat.from_axis_angle(spindle, snapped).mul(turn)
                    val = snapped * DEGREES
    _preview(state, x, y, z, yaw, turn)
    return val


def draw_drag_readout(mut state: EditorWorldState, vp: UiRect, axis: GizmoAxis, val: Float32):
    """Shows the live value of a drag in a pill next to the pointer."""
    var text = Array[UInt8, 32](fill=0)
    var out = text.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    var n = 0
    match GizmoMode.from_u32(state.gizmo_drag_mode):
        case GizmoMode.move:
            fmt_str(out, n, 32, "MOVE "); fmt_f32(out, n, 32, val, 2); fmt_str(out, n, 32, " u")
        case GizmoMode.rotate:
            fmt_str(out, n, 32, "TURN "); fmt_str(out, n, 32, axis.label()); fmt_str(out, n, 32, " ")
            fmt_f32(out, n, 32, val, 1); fmt_str(out, n, 32, " deg")
        case GizmoMode.scale:
            fmt_str(out, n, 32, "SCALE "); fmt_f32(out, n, 32, val, 2); fmt_str(out, n, 32, "x")
    var th = state.ui_ctx.theme
    var pill = UiRect(
        state.ui_ctx.input.mouse_x + th.scaled(14.0), state.ui_ctx.input.mouse_y - th.scaled(26.0),
        min(vp.w, th.scaled(142.0)), th.scaled(22.0),
    )
    pill.x = min(max(pill.x, vp.x), vp.x1() - pill.w)
    pill.y = min(max(pill.y, vp.y), vp.y1() - pill.h)
    ui_panel(state.ui_ctx, pill, th.bg_overlay, th.sirius_gold, th.radius_sm, 1, th.shadow_px)
    ui_label_bytes(state.ui_ctx, pill, text.unsafe_ptr().as_unsafe_any_origin(), n, th.text_primary, th.font_sm, False, True)
