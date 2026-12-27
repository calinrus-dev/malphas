"""Whose camera draws the viewport, and who has the pointer: the editor or the game."""

from std.benchmark import keep
from std.testing import assert_almost_equal, assert_equal, assert_true
from std.utils import StaticTuple
from abi.host import (
    EVENT_FOCUS_LOST, EVENT_KEY, EVENT_POINTER_BTN, EVENT_POINTER_DELTA, EVENT_POINTER_MOV, FRAME_FLAG_POINTER_CAPTURE,
    FRAME_FLAG_PROJECT, FRAME_FLAG_TOGGLE_FULLSCREEN, KEY_ESC, KEY_F11, MOD_CTRL, MOUSE_LEFT, MOUSE_RELEASE_BIT, MOUSE_RIGHT,
    VK_CAP_REBAR, FrameState, InputEvent, VkCaps,
)
from ecs.slab import COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_WORLD
from ecs.world import ecs_get_pos_checked, ecs_get_telemetry, ecs_set_local_pos, ecs_set_typed, ecs_spawn_archetype
from input import INPUT_MOUSE_RIGHT, InputActionMap
from renderer.planner import CameraDataGPU
from scene.gpu_slots import world_from_hook
from scene.scene_components import PRIM_CAMERA, SceneCamera, ecs_spawn_primitive, rhi_register_scene_components
from scene.scene_refs import ROLE_MOVE, ecs_resolve_role
from scene.scene_state import scene_capture_pointer, scene_root
from scene_fixtures import disk_io, run, use_project
from sim_runtime import ProjectIo, SystemsTick
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from test_workbench_inspect import _check
from ui.ui import UIPrimitive
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import CMD_DELETE, CMD_NEW_SCENE, CMD_PLAY_STOP, CMD_PLAY_TOGGLE
from workbench.state import EDITOR_MODE_EDIT, EDITOR_MODE_PLAY, EditorWorldState, ViewportDrag

comptime CAMERA_BYTES: UInt64 = 20480


def _look(world: UInt64, keys: UInt64, dt_bits: UInt32, layout: UInt64) abi("C") -> Int32:
    """Asks for the pointer. X adds up the pixels that the mouse moves right, and Y is 1 while its right button is down."""
    ref w = world_from_hook(world)
    ref held = Pointer[InputActionMap, ImmAnyOrigin](unsafe_from_address=Int(keys))[]
    scene_capture_pointer(w, True)
    var x: Float32 = 0
    var y: Float32 = 0
    var z: Float32 = 0
    var hero = ecs_resolve_role(w, ROLE_MOVE)
    _ = ecs_get_pos_checked(w.raw(), hero, x, y, z)
    y = Float32(1) if held.is_mouse_down(INPUT_MOUSE_RIGHT) else Float32(0)
    ecs_set_local_pos(w.raw_mut(), hero, x + held.mouse_dx, y, z)
    return 0


def _send(mut s: EditorWorldState, mut f: FrameState, kind: UInt32, code: UInt32 = 0, x: Float32 = 0, y: Float32 = 0, mods: UInt32 = 0):
    """One frame with one event."""
    var ev = [InputEvent(kind, code, x, y)]
    f.input_events_ptr = UInt64(Int(ev.unsafe_ptr()))
    f.input_count = 1 if kind != 0 else 0
    f.key_modifiers = mods
    f.time_seconds += 0.5
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    _ = step_workbench_world(s, f, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    keep(ev)
    f.frame_index += 1


def _press(mut s: EditorWorldState, mut f: FrameState, button: UInt32, x: Float32, y: Float32):
    _send(s, f, EVENT_POINTER_BTN, button, x, y)
    _send(s, f, EVENT_POINTER_BTN, button | MOUSE_RELEASE_BIT, x, y)


def _view(f: FrameState) -> CameraDataGPU:
    return Pointer[CameraDataGPU, MutUntrackedOrigin](unsafe_from_address=Int(f.camera_gpu_ptr))[]


def _captures(f: FrameState) -> Bool:
    return (f.frame_flags & FRAME_FLAG_POINTER_CAPTURE) != 0


def check_view(mut s: EditorWorldState, mut f: FrameState, camera: UInt64) raises:
    """`m5` is minus one over the tangent of half the field of view: 2.414 at 45 degrees and 1 at 90."""
    _send(s, f, 0)
    var x = Float32(f.vp_x) + Float32(f.vp_w) * 0.5
    var y = Float32(f.vp_y) + Float32(f.vp_h) * 0.4
    var edit = _view(f)
    assert_true(edit.cam_local_z < 8)
    assert_true(run(s, f, CMD_PLAY_TOGGLE))
    _send(s, f, 0)
    var game = _view(f)
    assert_equal((game.cam_local_x, game.cam_local_y, game.cam_local_z), (Float32(0), Float32(1), Float32(9)))
    assert_almost_equal(game.m5, Float32(-1), atol=1e-5)

    # The right button aims in the game, and neither orbits the editor nor stops the keys of the project.
    _send(s, f, EVENT_POINTER_BTN, MOUSE_RIGHT, x, y)
    assert_true(s.vp_drag_mode == ViewportDrag.none)
    assert_equal(ecs_get_telemetry(s.ecs.raw(), ecs_resolve_role(s.ecs, ROLE_MOVE)).local_y, Float32(1))
    _send(s, f, EVENT_POINTER_BTN, MOUSE_RIGHT | MOUSE_RELEASE_BIT, x, y)

    # A paused game keeps its lens, and the editor looks around in it. Resuming goes back to the camera.
    _check(s, f, '{"tool":"play_toggle","paused":true}', '"ok":true')
    _send(s, f, EVENT_POINTER_BTN, MOUSE_RIGHT, x, y)
    assert_almost_equal(_view(f).cam_local_z, Float32(9), atol=1e-4)
    _send(s, f, EVENT_POINTER_MOV, 0, x + 120, y)
    _send(s, f, EVENT_POINTER_BTN, MOUSE_RIGHT | MOUSE_RELEASE_BIT, x + 120, y)
    assert_true(abs(_view(f).cam_local_x) > 1)
    assert_almost_equal(_view(f).m5, Float32(-1), atol=1e-5)
    _check(s, f, '{"tool":"play_toggle"}', '"ok":true')
    _send(s, f, 0)
    assert_equal(_view(f).cam_local_x, Float32(0))

    # An agent that sets the camera leads until Stop, through the same lens. Edit then has its own orbit back.
    _check(s, f, '{"tool":"set_camera","yaw":0,"pitch":0,"dist":4,"target_x":0,"target_y":2,"target_z":0}', '"ok":true')
    _send(s, f, 0)
    assert_equal((_view(f).cam_local_y, _view(f).cam_local_z), (Float32(2), Float32(4)))
    assert_almost_equal(_view(f).m5, Float32(-1), atol=1e-5)
    assert_true(run(s, f, CMD_PLAY_STOP))
    _send(s, f, 0)
    assert_equal((_view(f).m0, _view(f).m5, _view(f).cam_local_x), (edit.m0, edit.m5, edit.cam_local_x))

    # Without a camera, the editor orbits the running game.
    s.selected_entity_id = camera
    assert_true(run(s, f, CMD_DELETE))
    assert_true(run(s, f, CMD_PLAY_TOGGLE))
    _send(s, f, EVENT_POINTER_BTN, MOUSE_RIGHT, x, y)
    assert_true(s.vp_drag_mode == ViewportDrag.orbit)
    assert_equal(_view(f).m5, edit.m5)
    _send(s, f, EVENT_POINTER_BTN, MOUSE_RIGHT | MOUSE_RELEASE_BIT, x, y)


def check_pointer(mut s: EditorWorldState, mut f: FrameState) raises:
    """The game asks for the pointer in each tick. A click on the viewport gives it."""
    var x = Float32(f.vp_x) + Float32(f.vp_w) * 0.5
    var y = Float32(f.vp_y) + Float32(f.vp_h) * 0.4
    var hero = ecs_resolve_role(s.ecs, ROLE_MOVE)
    _send(s, f, EVENT_POINTER_MOV, 0, x, y)
    assert_true(not _captures(f))
    _press(s, f, MOUSE_LEFT, 8, y)  # On a panel
    assert_true(not _captures(f))
    _press(s, f, MOUSE_LEFT, x, y)
    assert_true(_captures(f))
    assert_equal(s.pending_pick_click, UInt32(0))
    var from_x = ecs_get_telemetry(s.ecs.raw(), hero).local_x
    _send(s, f, EVENT_POINTER_DELTA, 0, 900, -20)
    _send(s, f, EVENT_POINTER_DELTA, 0, 900, 0)
    assert_equal(ecs_get_telemetry(s.ecs.raw(), hero).local_x - from_x, Float32(1800))

    # What gives the pointer back does not stop the game.
    for way in range(4):
        _press(s, f, MOUSE_LEFT, x, y)
        assert_true(_captures(f))
        if way == 0:
            _send(s, f, EVENT_KEY, KEY_ESC)
        elif way == 1:
            _send(s, f, EVENT_FOCUS_LOST)
        elif way == 2:
            _send(s, f, EVENT_KEY, UInt32(ord("K")), 0, 0, MOD_CTRL)
            _send(s, f, 0)
            _send(s, f, EVENT_KEY, KEY_ESC)  # Closes the palette
        else:
            _check(s, f, '{"tool":"play_toggle","paused":true}', '"ok":true')
            _send(s, f, 0)
            assert_true(not _captures(f))
            _check(s, f, '{"tool":"play_toggle"}', '"ok":true')
        _send(s, f, 0)
        assert_true(not _captures(f))
        assert_equal(s.mode, EDITOR_MODE_PLAY)

    _press(s, f, MOUSE_LEFT, x, y)
    _send(s, f, EVENT_KEY, KEY_F11, 0, 0, MOD_CTRL)
    assert_true((f.frame_flags & FRAME_FLAG_TOGGLE_FULLSCREEN) != 0 and _captures(f) and s.viewport_maximized == 0)
    f.frame_flags &= ~FRAME_FLAG_TOGGLE_FULLSCREEN
    _send(s, f, EVENT_KEY, KEY_ESC)
    _send(s, f, EVENT_KEY, KEY_ESC)
    assert_equal(s.mode, EDITOR_MODE_EDIT)
    _press(s, f, MOUSE_LEFT, x, y)
    assert_true(not _captures(f))


def main() raises:
    var track = _trk_begin()
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var root = String("/game\0")
    var look: SystemsTick = _look
    var service = ProjectIo(
        disk_io(), UInt64(Int(root.as_bytes().unsafe_ptr())), Pointer(to=look).unsafe_bitcast[UInt64]()[],
        1, 0, StaticTuple[UInt8, 80](fill=0),
    )
    var f = _make_empty_frame()
    var prims = _test_alloc_pages(16384 * 64, 64).value()
    var camera_block = _test_alloc_pages(CAMERA_BYTES, 64).value()
    f.ui_primitives_ptr = UInt64(Int(prims))
    f.camera_gpu_ptr = UInt64(Int(camera_block))
    assert_true(run(s, f, CMD_NEW_SCENE))
    use_project(s, "/game")
    f.frame_index = 1
    f.frame_flags = FRAME_FLAG_PROJECT
    f.io_table_ptr = UInt64(Int(Pointer(to=service)))
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | COMP_HIERARCHY
    s.selected_entity_id = ecs_spawn_archetype(
        s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 0, scene_root(s.ecs), 0, 0, -3
    )
    _check(s, f, '{"tool":"bind_role","role":"move"}', '"ok":true')
    var cids = rhi_register_scene_components(s.ecs, _test_alloc_pages, _test_free_pages)
    var camera = ecs_spawn_primitive(s.ecs, cids, PRIM_CAMERA, 0, 1, 9, _test_alloc_pages, _test_free_pages, scene_root(s.ecs))
    assert_true(
        ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, camera, cids.camera_cid, SceneCamera.perspective(90.0))
    )
    check_view(s, f, camera)
    check_pointer(s, f)
    keep(root); keep(service)
    editor_world_destroy(s, _test_free_pages)
    _test_free_pages(prims, 16384 * 64)
    _test_free_pages(camera_block, CAMERA_BYTES)
    assert_equal(track[], track[unsafe_offset=1])
    _trk_end(track)
