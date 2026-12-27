"""Turn objects and whole trees with the gizmo, the inspector and the agent tools, and take it back."""

from std.math import atan2, cos, sin
from std.testing import assert_equal, assert_true
from abi.host import (
    EVENT_KEY, EVENT_POINTER_BTN, EVENT_POINTER_MOV, KEY_ESC, MOUSE_LEFT, MOUSE_RELEASE_BIT, VK_CAP_REBAR, FrameState,
    InputEvent, VkCaps,
)
from ecs.archetype import entity_index
from ecs.world import EntityFrame, ecs_basis_component, ecs_frame, ecs_get_telemetry, ecs_has_component
from math.vec import Vec3f
from math.xform import Quat
from renderer.planner import project_world_to_screen
from scene.scene_components import PRIM_CUBE, PRIM_EMPTY_GROUP
from scene.scene_state import scene_root, scene_state_get
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from ui.ui import UIPrimitive
from workbench.ai_bridge import ai_execute_tool_json
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import (
    CMD_FLAG_HAS_X, CMD_FLAG_HAS_Y, CMD_FLAG_HAS_Z, CMD_NEW_SCENE, CMD_REDO, CMD_SPAWN_PRIMITIVE, CMD_UNDO,
    EditorCommand, editor_dispatch_command,
)
from workbench.inspector import inspector_read_field_f32
from workbench.rotation import ROTATION_ID
from workbench.state import GIZMO_AXIS_NONE, GIZMO_AXIS_X, GIZMO_MODE_ROTATE, EditorWorldState


def run(mut s: EditorWorldState, mut f: FrameState, kind: UInt16) raises:
    assert_true(editor_dispatch_command(s, f, EditorCommand.make(kind), _test_alloc_pages, _test_free_pages).ok)


def spawn(mut s: EditorWorldState, mut f: FrameState, kind: UInt32, at: Vec3f) raises -> UInt64:
    var c = EditorCommand.make(CMD_SPAWN_PRIMITIVE)
    c.arg0 = kind
    c.flags = CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z
    c.f0 = at.x
    c.f1 = at.y
    c.f2 = at.z
    assert_true(editor_dispatch_command(s, f, c, _test_alloc_pages, _test_free_pages).ok)
    return s.selected_entity_id


def tool(mut s: EditorWorldState, mut f: FrameState, text: String) -> Bool:
    var bytes = text.as_bytes()
    var result = Array[UInt8, 256](fill=0)
    var ok = ai_execute_tool_json(
        s, f, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(bytes.unsafe_ptr())), len(bytes),
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(result.unsafe_ptr())), 255, _test_alloc_pages, _test_free_pages,
    )
    _ = result.unsafe_ptr()
    return ok == 1


def send(mut s: EditorWorldState, mut f: FrameState, kind: UInt32, code: UInt32, x: Float32 = 0, y: Float32 = 0):
    var ev = InputEvent(kind, code, x, y)
    f.input_events_ptr = UInt64(Int(Pointer(to=ev)))
    f.input_count = 1
    f.time_seconds += 0.5
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    _ = step_workbench_world(s, f, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    _ = ev.code


def check_frame(s: EditorWorldState, eid: UInt64, at: Vec3f, turn: Quat) raises:
    var f = ecs_frame(s.ecs.raw(), eid)
    assert_true((f.at - at).length() < 1e-4)
    assert_true(abs(f.turn.dot(turn)) > 0.99999)


def main() raises:
    var track = _trk_begin()
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var f = _make_empty_frame()
    var mem = _test_alloc_pages(16384 * 64, 64).value()
    f.ui_primitives_ptr = UInt64(Int(mem))
    run(s, f, CMD_NEW_SCENE)
    var table = spawn(s, f, PRIM_CUBE, Vec3f(0, 1, 0))
    var plain = s.undo.cursor

    # The ring about X, picked where no other one crosses it. Escape leaves no trace.
    s.gizmo_mode = GIZMO_MODE_ROTATE
    var eye = scene_state_get(s.ecs.raw())
    for cancel in range(2):
        send(s, f, EVENT_POINTER_MOV, 0)
        var vx = Float32(f.vp_x); var vy = Float32(f.vp_y); var vw = Float32(f.vp_w); var vh = Float32(f.vp_h)
        var rad = max(eye.cam_dist * Float32(0.18), Float32(0.45)) * Float32(0.92)
        var c = project_world_to_screen(s.last_cam, 0, 1, 0, vx, vy, vw, vh)
        var p = project_world_to_screen(s.last_cam, 0, 1 + rad * Float32(0.7071), rad * Float32(0.7071), vx, vy, vw, vh)
        send(s, f, EVENT_POINTER_BTN, MOUSE_LEFT, p.sx, p.sy)
        assert_equal(s.gizmo_drag_axis, GIZMO_AXIS_X)
        var start = atan2(p.sy - c.sy, p.sx - c.sx)
        for i in range(1, 7):
            var a = start - Float32(i) * Float32(0.1)
            send(s, f, EVENT_POINTER_MOV, 0, c.sx + 90 * cos(a), c.sy + 90 * sin(a))
        # Counterclockwise on the screen turns about the axis that points at the viewer.
        var facing = Float32(1) if sin(eye.cam_yaw) * cos(eye.cam_pitch) >= 0 else Float32(-1)
        check_frame(s, table, Vec3f(0, 1, 0), Quat.from_axis_angle(Vec3f(facing, 0, 0), 0.6))
        if cancel == 0:
            send(s, f, EVENT_KEY, KEY_ESC)
        send(s, f, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, p.sx, p.sy)
        assert_equal(s.gizmo_drag_axis, GIZMO_AXIS_NONE)
        if cancel == 0:
            check_frame(s, table, Vec3f(0, 1, 0), Quat.identity())
            assert_true(not ecs_has_component(s.ecs.raw(), table, ecs_basis_component(s.ecs.raw())))
            assert_equal(s.undo.cursor, plain)
    assert_equal(s.undo.cursor, plain + 1)
    var tilted = ecs_frame(s.ecs.raw(), table).turn
    run(s, f, CMD_UNDO)
    check_frame(s, table, Vec3f(0, 1, 0), Quat.identity())
    run(s, f, CMD_REDO)
    check_frame(s, table, Vec3f(0, 1, 0), tilted)

    # Degrees through the agent. An angle that it leaves out stays.
    s.selected_entity_id = table
    assert_true(tool(s, f, String('{"tool":"set_rotation","pitch":0,"yaw":90,"roll":0}')))
    check_frame(s, table, Vec3f(0, 1, 0), Quat.from_yaw(1.5707963))
    assert_true(tool(s, f, String('{"tool":"set_rotation","pitch":30}')))
    check_frame(s, table, Vec3f(0, 1, 0), Quat.from_angles(0.5235988, 1.5707963, 0))
    for axis in range(3):
        var shown: Float32 = 0
        assert_true(inspector_read_field_f32(s.ecs, table, ROTATION_ID, axis, shown))
        assert_true(abs(shown - Float32(30 if axis == 0 else (90 if axis == 1 else 0))) < 1e-3)
    assert_true(tool(s, f, String('{"tool":"set_field","comp_id":256,"field_idx":2,"value":15}')))
    check_frame(s, table, Vec3f(0, 1, 0), Quat.from_angles(0.5235988, 1.5707963, 0.2617994))
    assert_true(not tool(s, f, String('{"tool":"set_rotation"}')))
    assert_true(not tool(s, f, String('{"tool":"set_field","comp_id":256,"field_idx":3,"value":15}')))
    s.selected_entity_id = scene_root(s.ecs.raw())
    assert_true(not tool(s, f, String('{"tool":"set_rotation","yaw":10}')))

    # A lamp moves under the table in place. Then the table turns, and the lamp with it, with its own size.
    var lamp = spawn(s, f, PRIM_CUBE, Vec3f(2, 1.5, 0))
    var ids = String('"entity_id":') + String(entity_index(lamp)) + String(',"parent_id":') + String(entity_index(table))
    assert_true(tool(s, f, String('{"tool":"reparent",') + ids + String(',"keep_world":true}')))
    check_frame(s, lamp, Vec3f(2, 1.5, 0), Quat.identity())
    s.selected_entity_id = table
    assert_true(tool(s, f, String('{"tool":"set_rotation","pitch":0,"yaw":0,"roll":0}')))
    var back = Quat.from_angles(0.5235988, 1.5707963, 0.2617994).conjugate()
    var at = Vec3f(0, 1, 0) + back.rotate_vec3(Vec3f(2, 0.5, 0))
    check_frame(s, lamp, at, back)
    assert_true(abs(ecs_frame(s.ecs.raw(), lamp).x.length() - 1) < 1e-4)
    # What is seen agrees with the frames, and dragging the lamp follows the world.
    send(s, f, EVENT_POINTER_MOV, 0)
    var seen = ecs_get_telemetry(s.ecs.raw(), lamp)
    assert_true((Vec3f(seen.world_x, seen.world_y, seen.world_z) - at).length() < 1e-4)

    # A turned group lets its content go in place.
    var a = spawn(s, f, PRIM_CUBE, Vec3f(4, 0, 0))
    var b = spawn(s, f, PRIM_CUBE, Vec3f(6, 0, 0))
    var group = spawn(s, f, PRIM_EMPTY_GROUP, Vec3f(5, 0, 0))
    for eid in [a, b]:
        ids = String('"entity_id":') + String(entity_index(eid)) + String(',"parent_id":') + String(entity_index(group))
        assert_true(tool(s, f, String('{"tool":"reparent",') + ids + String(',"keep_world":true}')))
    s.selected_entity_id = group
    assert_true(tool(s, f, String('{"tool":"set_rotation","roll":90}')))
    check_frame(s, a, Vec3f(5, -1, 0), Quat.from_angles(0, 0, 1.5707963))
    check_frame(s, b, Vec3f(5, 1, 0), Quat.from_angles(0, 0, 1.5707963))
    s.selected_entity_id = group
    assert_true(tool(s, f, String('{"tool":"ungroup"}')))
    check_frame(s, a, Vec3f(5, -1, 0), Quat.from_angles(0, 0, 1.5707963))
    check_frame(s, b, Vec3f(5, 1, 0), Quat.from_angles(0, 0, 1.5707963))

    editor_world_destroy(s, _test_free_pages)
    _test_free_pages(mem, 16384 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
