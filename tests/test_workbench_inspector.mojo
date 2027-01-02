"""Reflected inspector properties, pointer gestures and scene archive round trips."""

from std.testing import assert_almost_equal, assert_equal, assert_true
from abi.host import (
    EVENT_KEY, EVENT_POINTER_BTN, EVENT_POINTER_MOV, EVENT_TEXT_CHAR, KEY_BACKSPACE,
    KEY_ENTER, KEY_ESC, KEY_TAB, MOD_SHIFT, MOUSE_LEFT, MOUSE_RELEASE_BIT, VK_CAP_REBAR,
    FrameState, GpuTelemetry, HostIoTable, InputEvent, MESH_POOL_BUILTIN, VkCaps,
)
from ecs.archetype import entity_index
from ecs.world import ecs_get_component_field_range, ecs_get_planar_leaf_ptr, ecs_register_typed
from math.vec import Vec3f
from scene.scene_components import PRIM_CAMERA, PRIM_CUBE, PRIM_POINT_LIGHT, SceneCompIds, rhi_lookup_scene_comp_ids
from scene.scene_state import scene_root, scene_state_get
from test_core import (
    _make_empty_frame, _mock_read_file, _mock_write_file, _test_alloc_pages,
    _test_free_pages, _trk_begin, _trk_end,
)
from ui.ui import ICON_UNDO, UIPrimitive, UI_KIND_GLYPH_MTSDF, UiRect, ui_begin_frame, ui_end_frame
from workbench.play_session import scene_load_default
from workbench.property_names import draw_tree_name
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import (
    CMD_ATTACH_SCENE_COMP, CMD_CYCLE_MATERIAL, CMD_DELETE, CMD_LOAD_SCENE, CMD_REDO, CMD_RESET_PROPERTIES, CMD_SAVE_SCENE,
    CMD_DUPLICATE, CMD_SET_COLOR, CMD_SET_FIELD_F32, CMD_SET_SCENE_CHOICE, CMD_SET_SELECTION, CMD_SPAWN_PRIMITIVE, CMD_UNDO,
    EditorCommand, editor_dispatch_command,
)
from workbench.inspector import inspector_read_field_f32
from workbench.inspector_fields import FieldWidget, field_widget
from workbench.state import EditorWorldState
from workbench.ai_bridge import ai_execute_tool_json
from workbench.scene_color import COLOR_ALBEDO, COLOR_EMISSION, COLOR_LIGHT, linear_channel, scene_color, srgb_byte


def _choice(state: EditorWorldState, eid: UInt64, cid: Int, index: Int) raises -> UInt32:
    var addr = ecs_get_planar_leaf_ptr(state.ecs.raw(), eid, cid, index)
    assert_true(addr != 0)
    return Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(addr))[]


def _value(state: EditorWorldState, eid: UInt64, cid: Int, index: Int) raises -> Float32:
    var number: Float32 = 0
    assert_true(inspector_read_field_f32(state.ecs, eid, cid, index, number))
    return number


def _label_at(
    s: EditorWorldState, f: FrameState, text: StringSpan, left: Float32, below: Float32 = 0
) -> Optional[Tuple[Float32, Float32]]:
    """Center of the last glyph of the first label under `below` whose clip reaches past `left`."""
    # The test atlas emits one glyph per printable non-space character.
    var expected = text.as_bytes()
    var cells = Pointer[UIPrimitive, ImmAnyOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
    var matched = 0
    for i in range(Int(s.ui_ctx.prim_count)):
        var cell = cells[unsafe_offset=i]
        if cell.kind != UI_KIND_GLYPH_MTSDF or cell.clip_x1 < left or cell.y0 < below:
            matched = 0
            continue
        if cell.glyph_or_tex_id + 32 != UInt32(expected[matched]):
            matched = 0
            continue
        matched += 1
        while matched < len(expected) and expected[matched] == 32:
            matched += 1
        if matched == len(expected):
            return ((cell.x0 + cell.x1) * 0.5, (cell.y0 + cell.y1) * 0.5)
    return None


def _label_y(s: EditorWorldState, f: FrameState, text: StringSpan) raises -> Float32:
    var at = _label_at(s, f, text, Float32(f.fb_width) - s.right_w)
    if not at:
        raise Error(String("Missing inspector label ") + String(text))
    return at.value()[1]


def _command(mut s: EditorWorldState, mut f: FrameState, kind: UInt16,
             arg: Int = 0, index: Int = 0, option: UInt8 = 0, value: Float32 = 0) -> Bool:
    var cmd = EditorCommand.make(kind)
    cmd.arg0 = UInt32(arg)
    cmd.arg1 = UInt32(index)
    cmd.flags = option
    cmd.f0 = value
    return editor_dispatch_command(s, f, cmd, _test_alloc_pages, _test_free_pages).ok


def _send(mut s: EditorWorldState, mut f: FrameState, kind: UInt32, code: UInt32,
          x: Float32 = 0, y: Float32 = 0, mods: UInt32 = 0, quick_click: Bool = False):
    var events = Array[InputEvent, 2](fill=InputEvent(kind, code, x, y))
    events[1] = InputEvent(EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, x, y)
    f.input_events_ptr = UInt64(Int(events.unsafe_ptr()))
    f.input_count = UInt32(2 if quick_click else 1)
    f.key_modifiers = mods
    f.time_seconds += 0.5
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(f.ui_primitives_ptr))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    _ = step_workbench_world(s, f, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    _ = events.unsafe_ptr()


def _click(mut s: EditorWorldState, mut f: FrameState, x: Float32, y: Float32):
    _send(s, f, EVENT_POINTER_BTN, MOUSE_LEFT, x, y)
    _send(s, f, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, x, y)


def _tool(mut s: EditorWorldState, mut f: FrameState, text: String) -> Bool:
    var bytes = text.as_bytes()
    var result = Array[UInt8, 256](fill=0)
    var ok = ai_execute_tool_json(s, f, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(bytes.unsafe_ptr())),
        len(bytes), Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(result.unsafe_ptr())), 255,
        _test_alloc_pages, _test_free_pages)
    _ = result.unsafe_ptr()
    return ok == 1


def _check_add_comp_and_camera_edits(
    mut state: EditorWorldState, mut frame: FrameState, ids: SceneCompIds, mem_addr: Int
) raises -> UInt64:
    # The final + in the inspector opens Components. In a short window the menu
    # moves up over that button. Neither layout may act on the opening press twice.
    var selected_at_start = state.selected_entity_id
    var initial_cursor = state.undo.cursor
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=mem_addr)
    var button_y: Float32 = 0
    for height in [480, 720]:
        frame.fb_height = UInt32(height)
        _send(state, frame, EVENT_POINTER_MOV, 0)
        button_y = 0
        for i in range(Int(state.ui_ctx.prim_count)):
            var glyph = prims[unsafe_offset=i]
            if glyph.x0 > 1000 and glyph.kind == UI_KIND_GLYPH_MTSDF and glyph.glyph_or_tex_id == UInt32(43 - 32):
                button_y = max(button_y, (glyph.y0 + glyph.y1) * 0.5)
        assert_true(button_y > 330 and button_y < 452)
        _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 1120, button_y, quick_click=True)
        assert_equal(state.add_comp_open, UInt32(1))
        assert_equal(state.undo.cursor, initial_cursor)
        _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 986, 210, quick_click=True)
        assert_equal(state.add_comp_open, UInt32(0))
        assert_equal(state.undo.cursor, initial_cursor)
    frame.fb_height = UInt32(900)
    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 1120, button_y, quick_click=True)
    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 1120, button_y + 34, quick_click=True)
    frame.fb_height = UInt32(720)
    assert_equal(state.add_comp_open, UInt32(0))
    assert_true(ecs_get_planar_leaf_ptr(state.ecs.raw(), selected_at_start, ids.light_cid, 0) != 0)
    assert_equal(state.undo.cursor, initial_cursor + 1)
    assert_true(_command(state, frame, CMD_UNDO))
    assert_true(ecs_get_planar_leaf_ptr(state.ecs.raw(), selected_at_start, ids.light_cid, 0) == 0)

    var cid = ids.camera_cid
    assert_true(_command(state, frame, CMD_SPAWN_PRIMITIVE, Int(PRIM_CAMERA)))
    var camera = state.selected_entity_id
    assert_true(_command(state, frame, CMD_SET_FIELD_F32, cid, 1, 0, 63.123456))
    var cursor = state.undo.cursor
    # Only non-default values expose the per-field revert arrow.
    _send(state, frame, EVENT_POINTER_MOV, 0)
    var arrow: Float32 = 0
    for i in range(Int(state.ui_ctx.prim_count)):
        var icon = prims[unsafe_offset=i]
        if icon.glyph_or_tex_id == ICON_UNDO and icon.y0 <= 321 and icon.y1 >= 321 and icon.x0 > 1200:
            arrow = (icon.x0 + icon.x1) * 0.5
    assert_true(arrow > 1200)
    _click(state, frame, arrow, 321)
    assert_equal(_value(state, camera, cid, 1), Float32(60))
    assert_equal(state.undo.cursor, cursor + 1)
    _click(state, frame, arrow, 321)
    assert_equal(state.undo.cursor, cursor + 1)
    for i in range(Int(state.ui_ctx.prim_count)):
        var icon = prims[unsafe_offset=i]
        if icon.y0 <= 321 and icon.y1 >= 321 and icon.x0 > 1200:
            assert_true(icon.glyph_or_tex_id != ICON_UNDO)
    assert_true(_command(state, frame, CMD_UNDO))
    assert_equal(_value(state, camera, cid, 1), Float32(63.123456))
    # Keep logical pointer targets stable while changing the physical framebuffer.
    for scale in [Float32(1.25), Float32(1.5), Float32(2), Float32(1)]:
        frame.dpi_scale = scale
        frame.fb_width = UInt32(1280 * scale)
        frame.fb_height = UInt32(720 * scale)
        _send(state, frame, EVENT_POINTER_MOV, 0)
        _click(state, frame, 1180 * scale, 321 * scale)
        assert_true(state.ui_ctx.input.text_edit.active)
        _send(state, frame, EVENT_KEY, KEY_ESC)
        assert_true(not state.ui_ctx.input.text_edit.active)
        assert_equal(_value(state, camera, cid, 1), Float32(63.123456))
        assert_equal(state.undo.cursor, cursor)
    _click(state, frame, 1180, 321)
    assert_true(state.ui_ctx.input.text_edit.active)
    var focus = state.ui_ctx.input.focused_id
    _send(state, frame, EVENT_KEY, KEY_TAB)
    assert_true(state.ui_ctx.input.focused_id != focus)
    _send(state, frame, EVENT_KEY, KEY_TAB, 0, 0, MOD_SHIFT)
    assert_equal(state.ui_ctx.input.focused_id, focus)
    _send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_equal(_value(state, camera, cid, 1), Float32(63.123456))
    _click(state, frame, 1180, 321)
    _click(state, frame, 1060, 54)  # Defocus on the title above the parent link.
    assert_equal(state.selected_entity_id, camera)
    assert_equal(_value(state, camera, cid, 1), Float32(63.123456))
    assert_equal(state.undo.cursor, cursor)

    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 1180, 321)
    for dx in range(10, 41, 10):
        _send(state, frame, EVENT_POINTER_MOV, 0, Float32(1180 + dx), 321)
    _send(state, frame, EVENT_KEY, KEY_ESC)
    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, 1220, 321)
    assert_equal(state.undo.cursor, cursor)
    assert_equal(_value(state, camera, cid, 1), Float32(63.123456))
    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 1180, 321)
    for dx in range(10, 41, 10):
        _send(state, frame, EVENT_POINTER_MOV, 0, Float32(1180 + dx), 321)
    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, 1220, 321)
    assert_equal(state.undo.cursor, cursor + 1)
    assert_true(_command(state, frame, CMD_UNDO))
    assert_equal(_value(state, camera, cid, 1), Float32(63.123456))
    assert_true(_command(state, frame, CMD_REDO))
    assert_equal(_value(state, camera, cid, 1), Float32(63.123456) + 10)

    # Invalid FOV stays inline and in the log, without a stale global warning.
    var prior_status = state.status_len
    _click(state, frame, 1180, 321)
    for _ in range(6):
        _send(state, frame, EVENT_KEY, KEY_BACKSPACE)
    for _ in range(3):
        _send(state, frame, EVENT_TEXT_CHAR, 57)
    _send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_true(state.inspector_input.error_id != 0)
    assert_equal(state.status_len, prior_status)
    assert_equal(state.undo.cursor, cursor + 1)
    # Corrections can arrive through the bus without reopening the text editor.
    var warning = state.inspector_input.error_id
    assert_true(_command(state, frame, CMD_SET_FIELD_F32, cid, 2, 0, 0.1))
    assert_equal(state.inspector_input.error_id, warning)
    assert_true(_command(state, frame, CMD_SET_FIELD_F32, cid, 1, 0, 45))
    _send(state, frame, EVENT_POINTER_MOV, 0)
    assert_equal(_value(state, camera, cid, 1), Float32(45))
    assert_equal(state.inspector_input.error_id, UInt64(0))
    assert_true(_command(state, frame, CMD_UNDO))
    assert_true(_command(state, frame, CMD_UNDO))
    _click(state, frame, 1180, 321)
    _send(state, frame, EVENT_KEY, KEY_ESC)

    _click(state, frame, 1180, 292)
    assert_true(state.mat_picker.open)
    _click(state, frame, 1180, 345)
    assert_equal(_choice(state, camera, cid, 0), UInt32(1))
    assert_true(not _command(state, frame, CMD_SET_SCENE_CHOICE, cid, 0, 2))
    assert_true(not _command(state, frame, CMD_SET_SCENE_CHOICE, cid, 1, 0))
    assert_true(_command(state, frame, CMD_SAVE_SCENE))
    assert_true(_command(state, frame, CMD_RESET_PROPERTIES, cid))
    assert_equal(_choice(state, camera, cid, 0), UInt32(0))
    assert_equal(_value(state, camera, cid, 1), Float32(60))
    assert_true(_command(state, frame, CMD_UNDO))
    assert_equal(_choice(state, camera, cid, 0), UInt32(1))
    assert_equal(_value(state, camera, cid, 1), Float32(63.123456) + 10)
    assert_true(_command(state, frame, CMD_REDO))
    # The command keeps unsaved edits. Exercise the restore itself.
    assert_equal(scene_load_default(state, frame, _test_alloc_pages, _test_free_pages), Int32(0))
    assert_equal(_choice(state, camera, cid, 0), UInt32(1))
    assert_equal(_value(state, camera, cid, 1), Float32(63.123456) + 10)
    return camera


def _check_clip_planes_and_filter(
    mut state: EditorWorldState, mut frame: FrameState, ids: SceneCompIds, camera: UInt64
) raises:
    var cid = ids.camera_cid
    # The bus honors the inspector domains, including their inclusive endpoints.
    state.selected_entity_id = camera
    var cursor = state.undo.cursor
    for bad in [Float32(0.99), Float32(179.1), Float32(999)]:
        assert_true(not _command(state, frame, CMD_SET_FIELD_F32, cid, 1, 0, bad))
    assert_true(not _command(state, frame, CMD_SET_FIELD_F32, cid, 2, 0, 0))
    assert_true(not _command(state, frame, CMD_SET_FIELD_F32, cid, 5, 0, 33))
    assert_equal(state.undo.cursor, cursor)
    for bound in [Float32(1), Float32(179)]:
        assert_true(_command(state, frame, CMD_SET_FIELD_F32, cid, 1, 0, bound))
        assert_equal(_value(state, camera, cid, 1), bound)

    # A prior editor could save an invalid FOV. Loading must preserve it until correction.
    var old_fov = ecs_get_planar_leaf_ptr(state.ecs.raw(), camera, cid, 1)
    assert_true(old_fov != 0)
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(old_fov))[] = 999
    assert_true(_command(state, frame, CMD_SAVE_SCENE))
    assert_true(_command(state, frame, CMD_SET_FIELD_F32, cid, 1, 0, 60))
    # The command keeps unsaved edits. Exercise the restore itself.
    assert_equal(scene_load_default(state, frame, _test_alloc_pages, _test_free_pages), Int32(0))
    state.selected_entity_id = camera
    assert_equal(_value(state, camera, cid, 1), Float32(999))
    _send(state, frame, EVENT_POINTER_MOV, 0)
    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 1180, 321)
    _send(state, frame, EVENT_POINTER_MOV, 0, 1200, 321)
    assert_equal(_value(state, camera, cid, 1), Float32(179))
    _send(state, frame, EVENT_KEY, KEY_ESC)
    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, 1200, 321)
    assert_equal(_value(state, camera, cid, 1), Float32(999))
    assert_true(_command(state, frame, CMD_SET_FIELD_F32, cid, 1, 0, 75))
    assert_true(_command(state, frame, CMD_UNDO))
    assert_equal(_value(state, camera, cid, 1), Float32(999))
    assert_true(_command(state, frame, CMD_REDO))
    assert_true(_command(state, frame, CMD_SAVE_SCENE))
    assert_true(_command(state, frame, CMD_LOAD_SCENE))
    assert_equal(_value(state, camera, cid, 1), Float32(75))

    # Each clip edit must keep the near plane strictly below the far plane.
    var select_camera = EditorCommand.make(CMD_SET_SELECTION)
    select_camera.entity_id = camera
    assert_true(editor_dispatch_command(state, frame, select_camera, _test_alloc_pages, _test_free_pages).ok)
    cursor = state.undo.cursor
    for near in [Float32(1000), Float32(1001)]:
        assert_true(not _command(state, frame, CMD_SET_FIELD_F32, cid, 2, 0, near))
    for far in [Float32(0.1), Float32(0.05)]:
        assert_true(not _command(state, frame, CMD_SET_FIELD_F32, cid, 3, 0, far))
    assert_equal(state.undo.cursor, cursor)
    assert_equal(_value(state, camera, cid, 2), Float32(0.1))
    assert_equal(_value(state, camera, cid, 3), Float32(1000))

    # An old inverted pair can be repaired from either side. Escape keeps its original bits.
    var old_near = ecs_get_planar_leaf_ptr(state.ecs.raw(), camera, cid, 2)
    assert_true(old_near != 0)
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(old_near))[] = 1001
    assert_true(_command(state, frame, CMD_SAVE_SCENE))
    assert_true(_command(state, frame, CMD_LOAD_SCENE))
    assert_true(editor_dispatch_command(state, frame, select_camera, _test_alloc_pages, _test_free_pages).ok)
    _send(state, frame, EVENT_POINTER_MOV, 0)
    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 1180, 374)
    _send(state, frame, EVENT_POINTER_MOV, 0, 1060, 374)
    assert_true(_value(state, camera, cid, 2) < 1000)
    _send(state, frame, EVENT_KEY, KEY_ESC)
    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, 1060, 374)
    assert_equal(_value(state, camera, cid, 2), Float32(1001))
    _click(state, frame, 1180, 374)
    for _ in range(8):
        _send(state, frame, EVENT_KEY, KEY_BACKSPACE)
    _send(state, frame, EVENT_TEXT_CHAR, 50)
    _send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_equal(_value(state, camera, cid, 2), Float32(2))
    assert_true(_command(state, frame, CMD_UNDO))
    assert_equal(_value(state, camera, cid, 2), Float32(1001))
    # Undo restores the root selection captured by Open Scene.
    assert_true(editor_dispatch_command(state, frame, select_camera, _test_alloc_pages, _test_free_pages).ok)
    assert_true(_command(state, frame, CMD_SET_FIELD_F32, cid, 3, 0, 1024))
    assert_equal(_value(state, camera, cid, 3), Float32(1024))

    # Reset writes near before far. The previous far can be below the default near.
    var old_far = ecs_get_planar_leaf_ptr(state.ecs.raw(), camera, cid, 3)
    assert_true(old_far != 0)
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(old_far))[] = 0.05
    assert_true(_command(state, frame, CMD_RESET_PROPERTIES, cid))
    assert_equal(_value(state, camera, cid, 2), Float32(0.1))
    assert_equal(_value(state, camera, cid, 3), Float32(1000))
    assert_true(_command(state, frame, CMD_SET_FIELD_F32, cid, 1, 0, 75))

    # A newer file can contain a projection unknown to this editor.
    var addr = ecs_get_planar_leaf_ptr(state.ecs.raw(), camera, cid, 0)
    assert_true(addr != 0)
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(addr))[] = 77
    state.selected_entity_id = camera
    assert_true(_command(state, frame, CMD_RESET_PROPERTIES, cid))
    assert_equal(_choice(state, camera, cid, 0), UInt32(77))
    assert_true(_command(state, frame, CMD_SET_SCENE_CHOICE, cid, 0, 0))
    assert_equal(_choice(state, camera, cid, 0), UInt32(0))

    _click(state, frame, 1235, 65)
    assert_true(state.inspector_input.filtering)
    _click(state, frame, 1040, 105)
    var query = String("FIELD OF VIEW")
    for ch in query.as_bytes():
        _send(state, frame, EVENT_TEXT_CHAR, UInt32(ch))
    var filtered_h = state.insp_scroll.content_height
    _click(state, frame, 1210, 105)
    assert_true(state.inspector_input.changed_only)
    assert_true(state.insp_scroll.content_height < filtered_h)
    _click(state, frame, 1235, 65)
    assert_true(not state.inspector_input.filtering)
    assert_true(_command(state, frame, CMD_SPAWN_PRIMITIVE, Int(PRIM_POINT_LIGHT)))
    var light = state.selected_entity_id
    assert_true(_command(state, frame, CMD_SET_SCENE_CHOICE, ids.light_cid, 0, 2))
    assert_true(_command(state, frame, CMD_ATTACH_SCENE_COMP, 4))
    assert_true(_command(state, frame, CMD_SET_SCENE_CHOICE, ids.env_cid, 0, 2))
    assert_true(_command(state, frame, CMD_SET_SCENE_CHOICE, ids.env_cid, 8, 1))
    assert_equal(_choice(state, light, ids.light_cid, 0), UInt32(2))
    assert_equal(_choice(state, light, ids.env_cid, 0), UInt32(2))
    assert_equal(_choice(state, light, ids.env_cid, 8), UInt32(1))
    cursor = state.undo.cursor
    assert_true(not _command(state, frame, CMD_SET_FIELD_F32, ids.env_cid, 1, 0, 361))
    assert_true(not _command(state, frame, CMD_SET_FIELD_F32, ids.env_cid, 2, 0, -91))
    assert_true(not _command(state, frame, CMD_SET_FIELD_F32, ids.env_cid, 3, 0, -1))
    assert_true(not _command(state, frame, CMD_SET_FIELD_F32, ids.env_cid, 4, 0, -33))
    assert_equal(state.undo.cursor, cursor)
    assert_true(_command(state, frame, CMD_SET_FIELD_F32, ids.env_cid, 2, 0, -90))
    assert_equal(_value(state, light, ids.env_cid, 2), Float32(-90))

    # A second Environment is refused and the status names the owner. Deleting the owner frees it.
    state.selected_entity_id = scene_root(state.ecs)
    var serial = state.undo.serial
    assert_true(not _command(state, frame, CMD_ATTACH_SCENE_COMP, 4))
    assert_equal(state.undo.serial, serial)
    assert_true(ecs_get_planar_leaf_ptr(state.ecs.raw(), state.selected_entity_id, ids.env_cid, 0) == 0)
    var status = String("")
    for i in range(Int(state.status_len)):
        status += chr(Int(state.status_buf[i]))
    assert_equal(status, String("Environment is already on Spot Light #") + String(UInt32(light)))
    state.selected_entity_id = light
    assert_true(_command(state, frame, CMD_DUPLICATE))  # the copy gets no second Environment
    assert_true(state.selected_entity_id != light)
    assert_true(ecs_get_planar_leaf_ptr(state.ecs.raw(), state.selected_entity_id, ids.env_cid, 0) == 0)
    assert_true(_command(state, frame, CMD_DELETE))
    state.selected_entity_id = light
    assert_true(_command(state, frame, CMD_DELETE))


def _check_color_picker_and_materials(
    mut state: EditorWorldState, mut frame: FrameState, ids: SceneCompIds, mem_addr: Int
) raises -> Tuple[UInt64, Int32]:
    # Color picker editing is staged until Apply. The bus writes all channels together.
    for i in range(256):
        assert_equal(srgb_byte(linear_channel(UInt8(i))), UInt8(i))
    assert_true(_command(state, frame, CMD_SPAWN_PRIMITIVE, Int(PRIM_CUBE)))
    var cube = state.selected_entity_id
    var colors = ids.material_cid
    var baseline = scene_color(state.ecs, cube, ids, COLOR_ALBEDO)
    var precise = _value(state, cube, colors, 0)
    var start = state.undo.cursor
    _send(state, frame, EVENT_POINTER_MOV, 0)
    var cells = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=mem_addr)
    var y: Float32 = 0
    for i in range(Int(state.ui_ctx.prim_count)):
        var cell = cells[unsafe_offset=i]
        if cell.x0 > 1000 and cell.bg_rgba8 == baseline:
            y = (cell.y0 + cell.y1) * 0.5
            break
    assert_true(y > 0)
    # The built-in cube has both a packed base material and an independent PBR tint.
    var gpu = _test_alloc_pages(128, 64).value().unsafe_bitcast[GpuTelemetry]()
    gpu[] = GpuTelemetry.empty()
    gpu[].mesh_count = 4
    gpu[].reserved0 = MESH_POOL_BUILTIN
    frame.gpu_telemetry_ptr = UInt64(Int(gpu))
    assert_true(_command(state, frame, CMD_SET_COLOR, Int(COLOR_ALBEDO), 0xF9A250FF))
    _send(state, frame, EVENT_POINTER_MOV, 0)
    _ = _label_y(state, frame, "Albedo tint")
    _ = _label_y(state, frame, "Base material")
    var base_y = _label_y(state, frame, "Obsidian titanium")
    _click(state, frame, 1180, base_y)
    assert_true(state.mat_picker.open)
    var basalt_y = _label_y(state, frame, "Honed basalt")
    _click(state, frame, 1180, basalt_y)
    assert_true(not state.mat_picker.open)
    assert_equal(state.undo.cursor, start + 2)
    assert_true(_command(state, frame, CMD_CYCLE_MATERIAL, 4))
    assert_equal(state.undo.cursor, start + 2)
    for step in range(3):
        if step == 1:
            assert_true(_command(state, frame, CMD_UNDO))
        if step == 2:
            assert_true(_command(state, frame, CMD_REDO))
        var handle = 1 if step == 1 else 4
        _send(state, frame, EVENT_POINTER_MOV, 0)
        _ = _label_y(state, frame, "Honed basalt" if handle == 4 else "Obsidian titanium")
        assert_equal(scene_color(state.ecs, cube, ids, COLOR_ALBEDO), UInt32(0xF9A250FF))
        var samples = 0
        for i in range(Int(state.ui_ctx.prim_count)):
            var cell = cells[unsafe_offset=i]
            if cell.kind == 128 and cell.glyph_or_tex_id == entity_index(cube):
                assert_equal(cell.bg_rgba8, UInt32(handle))
                samples += 1
        assert_true(samples > 0)
    frame.gpu_telemetry_ptr = 0
    _test_free_pages(gpu.unsafe_bitcast[NoneType](), 128)
    _send(state, frame, EVENT_POINTER_MOV, 0)
    _ = _label_y(state, frame, "Pietra limestone")
    assert_true(_command(state, frame, CMD_UNDO))
    assert_true(_command(state, frame, CMD_UNDO))
    assert_equal(scene_color(state.ecs, cube, ids, COLOR_ALBEDO), baseline)
    assert_equal(state.undo.cursor, start)
    # Reject an out-of-range albedo, then correct the same channel as a triplet or section.
    for correction in range(2):
        _click(state, frame, 1044, y + 28)
        for _ in range(7):
            _send(state, frame, EVENT_KEY, KEY_BACKSPACE)
        _send(state, frame, EVENT_TEXT_CHAR, 57)
        _send(state, frame, EVENT_KEY, KEY_ENTER)
        var warning = state.inspector_input.error_id
        assert_true(warning != 0)
        assert_true(not _command(state, frame, CMD_SET_FIELD_F32, colors, 0, 0, -1))
        assert_true(_command(state, frame, CMD_SET_COLOR, Int(COLOR_EMISSION), 0xFFAABBFF))
        assert_equal(state.inspector_input.error_id, warning)
        if correction == 0:
            assert_true(_command(state, frame, CMD_SET_COLOR, Int(COLOR_ALBEDO), 0xFF0033FF))
        else:
            assert_true(_command(state, frame, CMD_RESET_PROPERTIES, colors))
        assert_equal(state.inspector_input.error_id, UInt64(0))
        assert_true(_command(state, frame, CMD_UNDO))
        assert_true(_command(state, frame, CMD_UNDO))
        _send(state, frame, EVENT_POINTER_MOV, 0)
    assert_equal(state.undo.cursor, start)
    _click(state, frame, 1180, y)
    assert_true(state.inspector_input.picker.open)
    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 545, 320, quick_click=True)
    var draft = state.inspector_input.color_draft
    assert_true(draft != baseline)
    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 634, 382, quick_click=True)
    assert_true(state.inspector_input.color_draft != draft)
    var previews = 0
    var overlay = Int(state.ui_ctx.prim_count) - state.ui_ctx.overlay_count
    assert_true(overlay > 0 and state.ui_ctx.overlay_count < state.ui_ctx.overlay_cap)
    for i in range(overlay, Int(state.ui_ctx.prim_count)):
        var cell = cells[unsafe_offset=i]
        if cell.x0 > 660 and cell.x1 < 880 and cell.y0 > 270 and cell.y1 < 330:
            if cell.x1 - cell.x0 > 90 and cell.y1 - cell.y0 > 50:
                if cell.bg_rgba8 == baseline or cell.bg_rgba8 == state.inspector_input.color_draft:
                    previews += 1
    assert_equal(previews, 2)
    _click(state, frame, 702, 302)
    assert_equal(state.inspector_input.color_draft, baseline)
    _click(state, frame, 480, 489)
    assert_true(state.inspector_input.color_draft != baseline)
    assert_equal(state.undo.cursor, start)
    _send(state, frame, EVENT_KEY, KEY_ESC)
    assert_true(not state.inspector_input.picker.open)
    assert_equal(_value(state, cube, colors, 0), precise)
    assert_equal(state.undo.cursor, start)
    _click(state, frame, 1180, y)
    frame.fb_width = 520
    frame.fb_height = 344
    frame.dpi_scale = 2
    _click(state, frame, 116, 170)
    _click(state, frame, 324, 302)
    assert_true(not state.inspector_input.picker.open)
    assert_equal(state.undo.cursor, start)
    frame.fb_width = 1280
    frame.fb_height = 720
    frame.dpi_scale = 1
    _send(state, frame, EVENT_POINTER_MOV, 0)
    _click(state, frame, 1180, y)
    _click(state, frame, 545, 320)
    var visual = state.inspector_input.color_draft
    _click(state, frame, 822, 489)
    assert_equal(scene_color(state.ecs, cube, ids, COLOR_ALBEDO), visual)
    assert_equal(state.undo.cursor, start + 1)
    assert_true(_command(state, frame, CMD_UNDO))
    assert_equal(_value(state, cube, colors, 0), precise)
    _click(state, frame, 1180, y)
    _click(state, frame, 822, 224)
    for _ in range(8):
        _send(state, frame, EVENT_KEY, KEY_BACKSPACE)
    for ch in String("#800AFF").as_bytes():
        _send(state, frame, EVENT_TEXT_CHAR, UInt32(ch))
    assert_equal(state.undo.cursor, start)
    _send(state, frame, EVENT_TEXT_CHAR, 48)
    _send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_true(state.inspector_input.invalid_hex)
    _click(state, frame, 822, 489)
    assert_true(state.inspector_input.picker.open)
    assert_equal(state.undo.cursor, start)
    _click(state, frame, 822, 224)
    for _ in range(8):
        _send(state, frame, EVENT_KEY, KEY_BACKSPACE)
    for ch in String("#800AFF").as_bytes():
        _send(state, frame, EVENT_TEXT_CHAR, UInt32(ch))
    _send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_true(not state.inspector_input.picker.open)
    assert_equal(state.undo.cursor, start + 1)
    assert_almost_equal(_value(state, cube, colors, 0), Float32(0.2158605), atol=1e-6)
    assert_almost_equal(_value(state, cube, colors, 1), Float32(0.00303527), atol=1e-6)
    assert_equal(_value(state, cube, colors, 2), Float32(1))
    assert_true(_command(state, frame, CMD_UNDO))
    assert_equal(_value(state, cube, colors, 0), precise)
    assert_equal(scene_color(state.ecs, cube, ids, COLOR_ALBEDO), baseline)
    assert_true(_command(state, frame, CMD_REDO))
    assert_equal(scene_color(state.ecs, cube, ids, COLOR_ALBEDO), UInt32(0x800AFFFF))
    return (cube, start)


def _check_tool_color_and_camera(
    mut state: EditorWorldState, mut frame: FrameState, ids: SceneCompIds, cube: UInt64, start: Int32
) raises:
    assert_true(not _tool(state, frame, String('{"tool":"set_color","target":"light","hex":"#112233"}')))
    assert_true(not _tool(state, frame, String('{"tool":"set_color","target":"albedo","hex":"#11223300"}')))
    assert_true(not _tool(state, frame, String('{"tool":"set_color","target":"albedo","hex":"#FFFFFG"}')))
    assert_equal(state.undo.cursor, start + 1)
    assert_true(_tool(state, frame, String('{"tool":"set_color","target":"emission","hex":"#FF8800"}')))
    assert_equal(scene_color(state.ecs, cube, ids, COLOR_EMISSION), UInt32(0xFF8800FF))
    assert_equal(scene_color(state.ecs, cube, ids, COLOR_ALBEDO), UInt32(0x800AFFFF))
    assert_equal(state.undo.cursor, start + 2)
    assert_true(_command(state, frame, CMD_ATTACH_SCENE_COMP, 1))
    assert_true(_tool(state, frame, String('{"tool":"set_color","target":"light","hex":"#008080"}')))
    assert_equal(scene_color(state.ecs, cube, ids, COLOR_LIGHT), UInt32(0x008080FF))
    assert_true(_tool(state, frame, String('{"tool":"set_color","target":"albedo","hex":"#EEDDCC"}')))
    assert_true(_command(state, frame, CMD_UNDO))
    assert_equal(scene_color(state.ecs, cube, ids, COLOR_ALBEDO), UInt32(0x800AFFFF))
    assert_true(_command(state, frame, CMD_REDO))
    assert_equal(scene_color(state.ecs, cube, ids, COLOR_ALBEDO), UInt32(0xEEDDCCFF))

    # Repeating Add must never reset a configured component.
    var original_serial = state.undo.serial
    assert_true(not _command(state, frame, CMD_ATTACH_SCENE_COMP, 2))
    assert_true(not _command(state, frame, CMD_ATTACH_SCENE_COMP, 1))
    assert_equal(scene_color(state.ecs, cube, ids, COLOR_ALBEDO), UInt32(0xEEDDCCFF))
    assert_equal(scene_color(state.ecs, cube, ids, COLOR_LIGHT), UInt32(0x008080FF))
    assert_equal(state.undo.serial, original_serial)

    # The orbit, target and orthographic zoom share a single 64-byte command.
    assert_true(_tool(state, frame, String('{"tool":"set_camera","yaw":0.5,"pitch":-1,"dist":10,"target_x":1,"target_y":2,"target_z":-6.25,"ortho_zoom":3.5}')))
    var c0 = scene_state_get(state.ecs)
    assert_equal(c0.cam_yaw, Float32(0.5))
    assert_equal(c0.cam_pitch, Float32(-1))
    assert_equal(c0.cam_dist, Float32(10))
    assert_equal(c0.cam_target_x, Float32(1))
    assert_equal(c0.cam_target_y, Float32(2))
    assert_equal(c0.cam_target_z, Float32(-6.25))
    assert_equal(state.ortho_zoom, Float32(3.5))
    assert_true(_tool(state, frame, String('{"tool":"set_camera","target_z":-7}')))
    assert_equal(state.ortho_zoom, Float32(3.5))
    assert_true(_tool(state, frame, String('{"tool":"set_camera","target_y":4,"ortho_zoom":90}')))
    var c1 = scene_state_get(state.ecs)
    assert_equal(c1.cam_target_y, Float32(4))
    assert_equal(c1.cam_target_z, Float32(-7))
    assert_equal(state.ortho_zoom, Float32(30))
    assert_true(_tool(state, frame, String('{"tool":"set_camera","ortho_zoom":1.75}')))
    assert_true(not _tool(state, frame, String('{"tool":"set_camera","target_z":5,"ortho_zoom":10000e35}')))
    assert_equal(scene_state_get(state.ecs).cam_target_z, Float32(-7))
    assert_equal(state.ortho_zoom, Float32(1.75))


def _check_invalid_targets_and_prefab(
    mut state: EditorWorldState, mut frame: FrameState, ids: SceneCompIds
) raises:
    var colors = ids.material_cid
    # An explicit invalid target must never change the selected entity or history.
    var selected = state.selected_entity_id
    var tab_revision = state.undo.serial
    assert_true(_tool(state, frame, String('{"tool":"set_inspector_section","section":1}')))
    assert_equal(state.inspector_section, UInt32(1))
    assert_true(not _tool(state, frame, String('{"tool":"set_inspector_section","section":3}')))
    assert_equal(state.inspector_section, UInt32(1))
    _click(state, frame, 1010, 105)
    assert_equal(state.inspector_section, UInt32(0))
    assert_equal(state.undo.serial, tab_revision)
    var index = String(UInt32(selected))
    var revision = state.undo.serial
    var writes = state.ai.tool_exec_count
    var pending = state.ai.agent_burst_armed
    for raw in [
        String("999999"), String("null"), String("-1"), String("0"), String('"1"'),
        String("4294967296"), String("4294967297"), String("18446744073709551616"),
        index + String(".0"), index + String("e2"), String("0") + index, index + String("abc"),
    ]:
        var body = String('{"tool":"set_transform","x":17,"entity_id":') + raw + String('}')
        assert_true(not _tool(state, frame, body))
    for op in ["delete_entity", "spawn_child", "duplicate_entity", "set_selection", "toggle_velocity", "add_coverage"]:
        assert_true(not _tool(state, frame, String('{"tool":"') + String(op) + String('","entity_id":999999}')))
    assert_true(not _tool(state, frame, String('{"tool":"set_field","entity_id":null,"comp_id":0,"field_idx":0,"value":51}')))
    assert_true(not _tool(state, frame, String('{"tool":"set_color","target":"albedo","hex":"#FFFFFF","entity_id":-2}')))
    assert_true(not _tool(state, frame, String('{"tool":"set_field","comp_id":4294967296,"field_idx":0,"value":13}')))
    assert_true(not _tool(state, frame, String('{"tool":"set_field","comp_id":0,"field_idx":4294967296,"value":14}')))
    assert_true(not _tool(state, frame, String('{"tool":"set_field","comp_id":0,"field_idx":0.5,"value":15}')))
    assert_true(not _tool(state, frame, String('{"tool":"set_visibility","visible":4294967296}')))
    assert_true(not _tool(state, frame, String('{"tool":"checkpoint_restore","id":4294967296}')))
    var duplicate = String('{"tool":"delete_entity","entity_id":') + index + String(',"entity_id":1234}')
    assert_true(not _tool(state, frame, duplicate))
    assert_equal(state.selected_entity_id, selected)
    assert_equal(state.undo.serial, revision)
    assert_equal(state.ai.tool_exec_count, writes)
    assert_equal(state.ai.agent_burst_armed, pending)
    assert_equal(_value(state, selected, 0, 0), Float32(0))
    assert_true(_tool(state, frame, String('{"tool":"set_selection","entity_id":0}')))
    assert_equal(state.selected_entity_id, UInt64(0))
    assert_true(_tool(state, frame, String('{"tool":"set_selection","entity_id": ') + index + String(' }')))
    assert_equal(state.selected_entity_id, selected)
    assert_true(_tool(state, frame, String('{"tool":"set_transform","meta":{"entity_id":-1},"x":7}')))
    assert_equal(_value(state, selected, 0, 0), Float32(7))
    assert_true(_command(state, frame, CMD_UNDO))
    assert_equal(_value(state, selected, 0, 0), Float32(0))

    # Open a prefab material for editing without touching the asset or other instances.
    assert_true(_tool(state, frame, String('{"tool":"set_selection","entity_id":2}')))
    var prefab = state.selected_entity_id
    assert_true(ecs_get_planar_leaf_ptr(state.ecs.raw(), prefab, colors, 0) == 0)
    assert_true(_tool(state, frame, String('{"tool":"add_material"}')))
    assert_true(_tool(state, frame, String('{"tool":"set_inspector_section","section":1}')))
    assert_true(_tool(state, frame, String('{"tool":"set_color","target":"albedo","hex":"#341234"}')))
    assert_true(not _tool(state, frame, String('{"tool":"add_material"}')))
    assert_true(not _tool(state, frame, String('{"tool":"add_material","entity_id":999999}')))
    assert_equal(scene_color(state.ecs, prefab, ids, COLOR_ALBEDO), UInt32(0x341234FF))
    assert_true(_command(state, frame, CMD_UNDO))
    assert_true(_command(state, frame, CMD_UNDO))
    assert_true(ecs_get_planar_leaf_ptr(state.ecs.raw(), prefab, colors, 0) == 0)
    assert_true(_command(state, frame, CMD_REDO))
    assert_true(ecs_get_planar_leaf_ptr(state.ecs.raw(), prefab, colors, 0) != 0)


def _check_agent_attachments_parent_and_ellipsis(
    mut state: EditorWorldState, mut frame: FrameState, ids: SceneCompIds, mem_addr: Int
) raises:
    # Agent attachments and reflected choices must use the inspector's undo path.
    assert_true(_tool(state, frame, String('{"tool":"add_coverage"}')))
    assert_true(not _tool(state, frame, String('{"tool":"add_coverage"}')))
    assert_true(_tool(state, frame, String('{"tool":"spawn_primitive","kind":"group"}')))
    var group = state.selected_entity_id
    var group_id = String(UInt32(group))
    assert_true(not _tool(state, frame, String('{"tool":"add_material"}')))
    assert_true(not _tool(state, frame, String('{"tool":"add_coverage"}')))
    assert_true(not _tool(state, frame, String('{"tool":"set_scene_choice","field":"proj_kind","value":1}')))
    assert_true(not _tool(state, frame, String('{"tool":"add_light","entity_id":999999}')))
    for name in ["add_light", "add_camera", "add_environment", "add_animation", "add_collider"]:
        var body = String('{"tool":"') + String(name) + String('"}')
        assert_true(_tool(state, frame, body))
        var attached = state.undo.serial
        assert_true(not _tool(state, frame, body))
        assert_equal(state.undo.serial, attached)
    assert_equal(_choice(state, group, ids.light_cid, 0), UInt32(1))
    assert_true(ecs_get_planar_leaf_ptr(state.ecs.raw(), group, ids.animator_cid, 0) != 0)
    assert_true(_tool(state, frame, String('{"tool":"set_scene_choice","field":"proj_kind","value":1}')))
    assert_true(_tool(state, frame, String('{"tool":"set_scene_choice","field":"sky_mode","value":2}')))
    assert_true(_tool(state, frame, String('{"tool":"set_scene_choice","field":"shape","value":3}')))
    assert_true(not _tool(state, frame, String('{"tool":"set_scene_choice","field":"shape","value":5}')))
    assert_equal(_choice(state, group, ids.collider_cid, 0), UInt32(3))
    var mass = String('{"tool":"set_field","comp_id":') + String(ids.collider_cid) + String(',"field_idx":6,"value":')
    assert_true(_tool(state, frame, mass + String("20}")))
    assert_true(not _tool(state, frame, mass + String("0}")))
    assert_equal(_value(state, group, ids.collider_cid, 6), Float32(20))
    assert_true(_command(state, frame, CMD_UNDO))
    assert_equal(_value(state, group, ids.collider_cid, 6), Float32(1))
    assert_true(_tool(state, frame, String('{"tool":"set_selection","entity_id":2}')))
    var tone = String('{"tool":"set_scene_choice","field":"tonemap_mode","value":1,"entity_id":') + group_id + String('}')
    assert_true(_tool(state, frame, tone))
    assert_equal(_choice(state, group, ids.camera_cid, 0), UInt32(1))
    assert_equal(_choice(state, group, ids.env_cid, 0), UInt32(2))
    assert_equal(_choice(state, group, ids.env_cid, 8), UInt32(1))
    assert_true(_tool(state, frame, String('{"tool":"undo"}')))
    assert_equal(_choice(state, group, ids.env_cid, 8), UInt32(0))
    assert_true(_tool(state, frame, String('{"tool":"redo"}')))
    assert_equal(_choice(state, group, ids.env_cid, 8), UInt32(1))
    assert_true(_tool(state, frame, String('{"tool":"set_selection","entity_id":') + group_id + String('}')))
    var before_invalid = state.undo.serial
    for args in [
        '"field":"proj_kind","value":2', '"field":"sky_mode","value":3',
        '"field":"tonemap_mode","value":256', '"field":"sky_mode","value":-1',
        '"field":"sky_mode","value":1.5', '"field":"sky_mode","value":"1"',
        '"field":"sky_mode","value":0,"value":1', '"field":"sky_mode","field":"proj_kind","value":0',
        '"field":"flags","value":0', '"field":"fov_deg","value":0',
        '"field":"sky_mode"', '"value":0',
    ]:
        assert_true(not _tool(state, frame, String('{"tool":"set_scene_choice",') + String(args) + String('}')))
    assert_equal(state.undo.serial, before_invalid)
    assert_equal(_choice(state, group, ids.env_cid, 0), UInt32(2))
    assert_equal(_choice(state, group, ids.env_cid, 8), UInt32(1))

    # Follow the same parent from the inspector and by command, without an undo entry.
    assert_true(_tool(state, frame, String('{"tool":"set_inspector_section","section":2}')))
    _send(state, frame, EVENT_POINTER_MOV, 0)
    var parent_y = _label_y(state, frame, "Parent")
    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 1105, parent_y)
    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, 840, parent_y)
    assert_equal(state.selected_entity_id, group)
    _send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 1105, parent_y, quick_click=True)
    assert_equal(state.selected_entity_id, scene_root(state.ecs))
    assert_equal(state.inspector_section, UInt32(0))
    _click(state, frame, 1105, parent_y)
    assert_equal(state.selected_entity_id, scene_root(state.ecs))
    assert_true(_tool(state, frame, String('{"tool":"set_selection","entity_id":') + group_id + String('}')))
    _click(state, frame, 1105, parent_y)
    assert_equal(state.selected_entity_id, scene_root(state.ecs))
    assert_equal(state.undo.serial, before_invalid)

    # Glyph cells must end in three dots before the ID and visibility column.
    var glyphs = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=mem_addr)
    for scale in [Float32(1), Float32(1.25), Float32(1.5), Float32(2)]:
        ui_begin_frame(state.ui_ctx, 1280, 720, scale, glyphs, 256, None, 0, 0)
        var row = UiRect(0, 0, 220 * scale, 28 * scale)
        var badge = Float32(155) * scale
        draw_tree_name(state.ui_ctx, row, 1, badge, "Long rectangular architectural lighting fixture", 0xFFFFFFFF)
        var count = Int(ui_end_frame(state.ui_ctx))
        assert_true(count > 3 and count < 40)
        for k in range(count):
            var glyph = glyphs[unsafe_offset=k]
            assert_equal(glyph.kind, UI_KIND_GLYPH_MTSDF)
            assert_true(glyph.clip_x1 < badge)
            assert_true(glyph.clip_y1 <= row.y1())
            if k >= count - 3:
                assert_equal(glyph.glyph_or_tex_id, UInt32(46 - 32))


@fieldwise_init
struct ReflectedFields(Copyable, Movable):
    var offset: Vec3f
    var speed: Float32
    var on: Bool
    var hits: UInt32
    var delta: Int32
    var mask: UInt64


def _check_reflected_widgets(mut state: EditorWorldState) raises:
    var cid = ecs_register_typed[ReflectedFields](state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages)
    var start = 0
    var count = 0
    assert_true(ecs_get_component_field_range(state.ecs.raw(), cid, start, count))
    # Only the first axis starts a vector.
    var expected = [
        FieldWidget.vector, FieldWidget.number, FieldWidget.number, FieldWidget.number,
        FieldWidget.checkbox, FieldWidget.integer, FieldWidget.integer, FieldWidget.unsupported,
    ]
    assert_equal(count, len(expected))
    for i in range(count):
        assert_true(field_widget(state.ecs, start, count, i) == expected[i])


def main() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, 0, 0)
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var mem = _test_alloc_pages(16384 * 64, 64).value()
    frame.ui_primitives_ptr = UInt64(Int(mem))
    var ids = rhi_lookup_scene_comp_ids(state.ecs)
    var camera = _check_add_comp_and_camera_edits(state, frame, ids, Int(mem))
    _check_clip_planes_and_filter(state, frame, ids, camera)
    var cube_start = _check_color_picker_and_materials(state, frame, ids, Int(mem))
    _check_tool_color_and_camera(state, frame, ids, cube_start[0], cube_start[1])
    _check_invalid_targets_and_prefab(state, frame, ids)
    _check_agent_attachments_parent_and_ellipsis(state, frame, ids, Int(mem))
    _check_reflected_widgets(state)
    editor_world_destroy(state, _test_free_pages)
    _test_free_pages(mem, 16384 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    _ = io.audio_table_ptr
    _trk_end(track)
