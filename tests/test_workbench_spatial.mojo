"""Drive Workbench projection, spatial controls and drag history with pointer events."""

from std.math import atan2, cos, sin
from std.testing import assert_equal, assert_true
from abi.host import (
    EVENT_KEY, EVENT_POINTER_BTN, EVENT_POINTER_MOV, KEY_ESC,
    MOD_CTRL, MOD_SHIFT, MOUSE_LEFT, MOUSE_RELEASE_BIT, VK_CAP_REBAR, FrameState, InputEvent, VkCaps,
)
from ecs.world import ecs_get_telemetry
from scene.scene_components import PRIM_CAMERA, PRIM_POINT_LIGHT
from scene.scene_state import scene_root, scene_state_get, scene_state_set
from workbench.commands import (
    CMD_FLAG_HAS_X, CMD_FOCUS_SELECTED, CMD_SET_SCENE_ICONS, CMD_SPAWN_PRIMITIVE, EditorCommand, editor_dispatch_command,
)
from renderer.planner import build_orbit_camera_gpu, project_world_to_screen
from test_core import (
    _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end,
)
from ui.ui import UIPrimitive, UiRect
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.asset_browser import _project_cursor_to_ground
from workbench.inspector import inspector_write_field_f32
from workbench.spatial import grid_line_alpha, gizmo_step, read_render_transform, snap_value
from workbench.spatial_drag import GizmoAxis, GizmoMode
from workbench.state import (
    EDITOR_MODE_EDIT, EDITOR_MODE_PLAY, GIZMO_AXIS_X, GIZMO_AXIS_XY, GIZMO_AXIS_Y, GIZMO_AXIS_YZ, GIZMO_AXIS_UNIFORM,
    GIZMO_MODE_MOVE, GIZMO_MODE_ROTATE, GIZMO_MODE_SCALE, VIEW_MODE_2D, EditorWorldState,
)


def main() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var mem = _test_alloc_pages(16384 * 64, 64).value()
    frame.ui_primitives_ptr = UInt64(Int(mem))

    def send(mut s: EditorWorldState, mut f: FrameState, kind: UInt32, code: UInt32,
             x: Float32 = 0, y: Float32 = 0, mods: UInt32 = 0):
        var ev = InputEvent(kind, code, x, y)
        f.input_events_ptr = UInt64(Int(Pointer(to=ev)))
        f.input_count = 1
        f.key_modifiers = mods
        f.time_seconds += 0.5
        var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
        var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
        _ = step_workbench_world(s, f, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
        _ = ev.code

    def click(mut s: EditorWorldState, mut f: FrameState, x: Float32, y: Float32):
        send(s, f, EVENT_POINTER_BTN, MOUSE_LEFT, x, y)
        send(s, f, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, x, y)

    for raw in range(GIZMO_AXIS_UNIFORM + 1):
        assert_equal(GizmoAxis.from_u32(raw).to_u32(), raw)
    assert_true(GizmoMode.from_u32(GIZMO_MODE_MOVE) == GizmoMode.move)
    assert_true(GizmoMode.from_u32(GIZMO_MODE_ROTATE) == GizmoMode.rotate)
    assert_true(GizmoMode.from_u32(GIZMO_MODE_SCALE) == GizmoMode.scale)

    var eid = state.selected_entity_id
    send(state, frame, EVENT_POINTER_MOV, 0, 0, 0)
    var x = Float32(frame.vp_x + frame.vp_w) - 220
    var y = Float32(frame.vp_y + frame.vp_h) - 20
    click(state, frame, x + 20, y)
    assert_true(not state.grid_visible)
    click(state, frame, x + 130, y)
    assert_true(state.snap_enabled)
    assert_equal(state.pending_pick_click, UInt32(0))
    assert_equal(state.selected_entity_id, eid)
    assert_equal(snap_value(-1.25, 0.5), Float32(-1.5))
    var tel = ecs_get_telemetry(state.ecs, eid)
    var length = scene_state_get(state.ecs).cam_dist * Float32(0.18)
    var vx = Float32(frame.vp_x)
    var vy = Float32(frame.vp_y)
    var vw = Float32(frame.vp_w)
    var vh = Float32(frame.vp_h)
    var tip = project_world_to_screen(state.last_cam, tel.world_x, tel.world_y + length, tel.world_z, vx, vy, vw, vh)
    for cancel in range(2):
        send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, tip.sx, tip.sy)
        assert_equal(state.gizmo_drag_axis, GIZMO_AXIS_Y)
        for i in range(1, 5):
            send(state, frame, EVENT_POINTER_MOV, 0, tip.sx, tip.sy - Float32(i * 16))
        assert_true(ecs_get_telemetry(state.ecs, eid).local_y > tel.local_y)
        assert_equal(state.undo.cursor, Int32(0))
        if cancel == 0:
            send(state, frame, EVENT_KEY, KEY_ESC)
        send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, tip.sx, tip.sy - 64)
        if cancel == 0:
            assert_equal(ecs_get_telemetry(state.ecs, eid).local_y, tel.local_y)
            assert_equal(state.undo.cursor, Int32(0))
    assert_equal(state.undo.cursor, Int32(1))
    var moved = ecs_get_telemetry(state.ecs, eid)
    assert_true(abs(moved.world_y - snap_value(moved.world_y, 0.5)) < 0.00001)
    assert_equal(moved.local_x, tel.local_x)
    send(state, frame, EVENT_KEY, 90, 0, 0, MOD_CTRL)
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_y, tel.local_y)
    # A plane handle moves the object on its two axes and leaves the third alone. All three show from a corner.
    var front = scene_state_get(state.ecs)
    var corner = front
    corner.cam_yaw = 0.785
    corner.cam_pitch = 0.6
    scene_state_set(state.ecs, corner)
    send(state, frame, EVENT_POINTER_MOV, 0)
    for raw in range(GIZMO_AXIS_XY, GIZMO_AXIS_YZ + 1):
        var plane = GizmoAxis.from_u32(raw)
        var at = plane.along(length * Float32(0.35), length * Float32(0.35))
        var p = project_world_to_screen(
            state.last_cam, tel.world_x + at.x, tel.world_y + at.y, tel.world_z + at.z, vx, vy, vw, vh)
        send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, p.sx, p.sy)
        assert_equal(state.gizmo_drag_axis, raw)
        send(state, frame, EVENT_POINTER_MOV, 0, p.sx + 90, p.sy - 140)
        var now = ecs_get_telemetry(state.ecs, eid)
        var on = plane.along(1, 1)
        assert_equal(now.local_x != tel.local_x, on.x != 0)
        assert_equal(now.local_y != tel.local_y, on.y != 0)
        assert_equal(now.local_z != tel.local_z, on.z != 0)
        send(state, frame, EVENT_KEY, KEY_ESC)
        send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, p.sx, p.sy)
    scene_state_set(state.ecs, front)
    # Local X of a 90 degree yaw points down world Z.
    click(state, frame, x + 70, y)
    assert_true(state.gizmo_local)
    assert_true(inspector_write_field_f32(state.ecs, eid, 3, 3, 1.570796327))
    send(state, frame, EVENT_POINTER_MOV, 0)
    var center = project_world_to_screen(state.last_cam, tel.world_x, tel.world_y, tel.world_z, vx, vy, vw, vh)
    tip = project_world_to_screen(state.last_cam, tel.world_x, tel.world_y, tel.world_z - length, vx, vy, vw, vh)
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, tip.sx, tip.sy)
    assert_equal(state.gizmo_drag_axis, GIZMO_AXIS_X)
    send(state, frame, EVENT_POINTER_MOV, 0, tip.sx * 2 - center.sx, tip.sy * 2 - center.sy)
    moved = ecs_get_telemetry(state.ecs, eid)
    assert_true(abs(moved.local_x - tel.local_x) < 0.00001)
    assert_true(abs(moved.local_z - tel.local_z + 1.0) < 0.00001)
    send(state, frame, EVENT_KEY, KEY_ESC)
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, tip.sx, tip.sy)
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_z, tel.local_z)

    state.gizmo_mode = GIZMO_MODE_SCALE
    click(state, frame, x + 180, y)
    assert_equal(gizmo_step(state), Float32(0.25))
    var sx: Float32 = 0
    var sy: Float32 = 0
    var sz: Float32 = 0
    var yaw: Float32 = 0
    assert_true(read_render_transform(state, eid, sx, sy, sz, yaw))
    var old_y = sy
    var old_x = sx
    var old_yaw = yaw
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, center.sx, center.sy)
    assert_equal(state.gizmo_drag_axis, GIZMO_AXIS_UNIFORM)
    send(state, frame, EVENT_POINTER_MOV, 0, center.sx + 80, center.sy)
    assert_true(read_render_transform(state, eid, sx, sy, sz, yaw))
    assert_equal(sx, old_x * Float32(1.5))
    assert_equal(sy, old_y * Float32(1.5))
    send(state, frame, EVENT_KEY, KEY_ESC)
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, center.sx, center.sy)
    assert_true(read_render_transform(state, eid, sx, sy, sz, yaw))
    assert_equal(sy, old_y)
    assert_equal(sx, old_x)

    state.gizmo_mode = GIZMO_MODE_ROTATE
    tip = project_world_to_screen(state.last_cam, tel.world_x + length * Float32(0.92), tel.world_y, tel.world_z, vx, vy, vw, vh)
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, tip.sx, tip.sy)
    assert_equal(state.gizmo_drag_axis, GIZMO_AXIS_Y)
    send(state, frame, EVENT_POINTER_MOV, 0, center.sx, center.sy + 60)
    assert_true(read_render_transform(state, eid, sx, sy, sz, yaw))
    assert_true(yaw != old_yaw)
    assert_equal(snap_value(yaw, gizmo_step(state)), yaw)
    send(state, frame, EVENT_KEY, KEY_ESC)
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, center.sx, center.sy)
    assert_true(read_render_transform(state, eid, sx, sy, sz, yaw))
    assert_equal(yaw, old_yaw)
    # Shift turns by a quarter past half a circle, and the ring follows the pointer from above and below
    var above = scene_state_get(state.ecs)
    for pitch in [Float32(0.5), Float32(-0.5)]:
        var cam = above
        cam.cam_pitch = pitch
        scene_state_set(state.ecs, cam)
        send(state, frame, EVENT_POINTER_MOV, 0)
        var c = project_world_to_screen(state.last_cam, tel.world_x, tel.world_y, tel.world_z, vx, vy, vw, vh)
        tip = project_world_to_screen(state.last_cam, tel.world_x + length * Float32(0.92), tel.world_y, tel.world_z, vx, vy, vw, vh)
        send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, tip.sx, tip.sy)
        assert_equal(state.gizmo_drag_axis, GIZMO_AXIS_Y)
        var start = atan2(tip.sy - c.sy, tip.sx - c.sx)
        for i in range(1, 6):
            var a = start + Float32(i) * Float32(1.04719755)
            send(state, frame, EVENT_POINTER_MOV, 0, c.sx + 90 * cos(a), c.sy + 90 * sin(a), MOD_SHIFT)
        assert_true(read_render_transform(state, eid, sx, sy, sz, yaw))
        var turned = Float32(-1.30899694) if pitch > 0 else Float32(1.30899694)
        assert_true(abs(yaw - snap_value(old_yaw + turned, gizmo_step(state))) < 1e-4)
        send(state, frame, EVENT_KEY, KEY_ESC)
        send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, c.sx, c.sy)
    scene_state_set(state.ecs, above)
    assert_equal(state.undo.cursor, Int32(0))

    frame.fb_width = 800
    frame.fb_height = 600
    send(state, frame, EVENT_POINTER_MOV, 0)
    vx = Float32(frame.vp_x)
    vy = Float32(frame.vp_y)
    vw = Float32(frame.vp_w)
    vh = Float32(frame.vp_h)
    click(state, frame, vx + vw - 200, vy + 20)
    assert_true(state.grid_visible)
    assert_true(grid_line_alpha(-2.5, 0.5, 1) > grid_line_alpha(-2, 0.5, 1))
    assert_true(grid_line_alpha(5, 1, 0) > grid_line_alpha(5, 1, 10))
    var orig_cam = scene_state_get(state.ecs)
    var original_yaw = orig_cam.cam_yaw
    var original_pitch = orig_cam.cam_pitch
    var original_dist = orig_cam.cam_dist
    var original_x = orig_cam.cam_target_x
    click(state, frame, vx + 45, vy + vh - 73)
    assert_true(scene_state_get(state.ecs).cam_pitch > 1.56)
    click(state, frame, vx + 73, vy + vh - 45)
    assert_true(scene_state_get(state.ecs).cam_yaw > 1.56)
    click(state, frame, vx + 17, vy + vh - 45)
    assert_equal(scene_state_get(state.ecs).cam_yaw, Float32(0))
    assert_equal(scene_state_get(state.ecs).cam_pitch, Float32(0))
    state.selected_entity_id = scene_root(state.ecs)
    click(state, frame, vx + 172, vy + vh - 20)
    assert_true(scene_state_get(state.ecs).cam_dist > 6.7)
    click(state, frame, vx + 115, vy + vh - 48)
    assert_true(not state.has_previous_orbit)
    var restored_cam = scene_state_get(state.ecs)
    assert_equal(restored_cam.cam_yaw, original_yaw)
    assert_equal(restored_cam.cam_pitch, original_pitch)
    assert_equal(restored_cam.cam_dist, original_dist)
    assert_equal(restored_cam.cam_target_x, original_x)
    click(state, frame, vx + 115, vy + vh - 20)
    var reset_cam = scene_state_get(state.ecs)
    assert_equal(reset_cam.cam_dist, Float32(6.7))
    assert_equal(reset_cam.cam_pitch, Float32(0.17))
    assert_equal(reset_cam.cam_yaw, Float32(-0.22))
    assert_equal(state.pending_pick_click, UInt32(0))
    # In a narrow viewport the Icons switch stays clear of the grid and orbit controls.
    click(state, frame, vx + 27, vy + 20)
    assert_true(state.grid_visible)
    assert_true(not state.scene_icons)
    var icons = EditorCommand.make(CMD_SET_SCENE_ICONS)
    icons.arg0 = 2
    assert_true(not editor_dispatch_command(state, frame, icons, _test_alloc_pages, _test_free_pages).ok)
    icons.arg0 = 1
    assert_true(editor_dispatch_command(state, frame, icons, _test_alloc_pages, _test_free_pages).ok)
    assert_true(state.scene_icons)
    frame.fb_width = 720
    send(state, frame, EVENT_POINTER_MOV, 0)
    click(state, frame, Float32(frame.vp_x + frame.vp_w) - 200, Float32(frame.vp_y) + 20)
    assert_true(state.scene_icons and not state.grid_visible)
    click(state, frame, Float32(frame.vp_x + frame.vp_w) - 200, Float32(frame.vp_y) + 20)
    frame.fb_width = 1280
    frame.fb_height = 720
    var add = EditorCommand.make(CMD_SPAWN_PRIMITIVE)
    add.flags = CMD_FLAG_HAS_X
    add.arg0 = PRIM_POINT_LIGHT
    add.f0 = -1.5
    assert_true(editor_dispatch_command(state, frame, add, _test_alloc_pages, _test_free_pages).ok)
    var light = state.selected_entity_id
    add.arg0 = PRIM_CAMERA
    add.f0 = 1.5
    assert_true(editor_dispatch_command(state, frame, add, _test_alloc_pages, _test_free_pages).ok)
    var camera = state.selected_entity_id
    var serial = state.undo.serial
    send(state, frame, EVENT_POINTER_MOV, 0)
    for target in [light, camera]:
        var pose = ecs_get_telemetry(state.ecs, target)
        var projected = project_world_to_screen(state.last_cam, pose.world_x, pose.world_y, pose.world_z,
            Float32(frame.vp_x), Float32(frame.vp_y), Float32(frame.vp_w), Float32(frame.vp_h))
        assert_true(projected.visible)
        click(state, frame, projected.sx - 17, projected.sy - 17)
        assert_equal(state.selected_entity_id, target)
        assert_equal(state.inspector_section, UInt32(2 if target == light else 3))
        assert_equal(state.pending_pick_click, UInt32(0))
    assert_equal(state.undo.serial, serial)
    frame.fb_width = 800
    frame.fb_height = 600
    state.mode = EDITOR_MODE_PLAY
    click(state, frame, vx + vw - 200, vy + 20)
    assert_true(state.grid_visible)
    # Far from the origin, a dropped asset lands under the pointer. In 2D, Focus moves the 2D view.
    var far = scene_state_get(state.ecs)
    far.cam_target_x = 60
    scene_state_set(state.ecs, far)
    var area = UiRect(0, 0, 800, 600)
    var view = build_orbit_camera_gpu(area.w / area.h, far.cam_yaw, far.cam_pitch, far.cam_dist, 60, far.cam_target_y, far.cam_target_z)
    for offset in [(Float32(0), Float32(0)), (Float32(1.5), Float32(1)), (Float32(-1), Float32(-2))]:
        var x = 60 + offset[0]
        var z = far.cam_target_z + offset[1]
        var cursor = project_world_to_screen(view, x, far.cam_target_y, z, area.x, area.y, area.w, area.h)
        var drop = _project_cursor_to_ground(state, area, cursor.sx, cursor.sy, far.cam_target_y)
        assert_true(abs(drop[0] - x) < 1e-2 and abs(drop[2] - z) < 1e-2)
    state.mode = EDITOR_MODE_EDIT
    state.view_mode = VIEW_MODE_2D
    state.selected_entity_id = light
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_FOCUS_SELECTED), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.ortho_pan_x, ecs_get_telemetry(state.ecs, light).world_x)
    assert_equal(scene_state_get(state.ecs).cam_target_x, Float32(60))
    assert_equal(state.cam_anim_active, UInt32(0))
    editor_world_destroy(state, _test_free_pages)
    _test_free_pages(mem, 16384 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
