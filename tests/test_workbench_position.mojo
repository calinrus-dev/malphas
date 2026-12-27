"""Exercise real Workbench input, history and the in-memory scene archive."""

from std.testing import assert_equal, assert_true
from abi.host import (
    EVENT_KEY, EVENT_POINTER_BTN, EVENT_POINTER_MOV, EVENT_TEXT_CHAR, KEY_ENTER, KEY_BACKSPACE,
    KEY_ESC, MOD_CTRL, MOUSE_LEFT, MOUSE_RELEASE_BIT, VK_CAP_REBAR, FrameState,
    HostIoTable, InputEvent, VkCaps,
)
from ecs.archetype import entity_index
from ecs.slab import COL_PACKED_META, slab_col_u32, unpack_material_id
from ecs.world import ecs_get_telemetry, ecs_set_local_pos
from test_core import (
    _make_empty_frame, _mock_read_file, _mock_write_file, _test_alloc_pages,
    _test_free_pages, _trk_begin, _trk_end,
)
from ui.ui import UIPrimitive
from workbench.play_session import scene_load_default
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import CMD_LOAD_SCENE, CMD_SAVE_SCENE, EditorCommand, editor_dispatch_command
from workbench.state import (
    EDITOR_MODE_EDIT, EDITOR_MODE_PLAY, EDITOR_MODE_PAUSED, EditorWorldState,
    GIZMO_MODE_MOVE, GIZMO_MODE_ROTATE, GIZMO_MODE_SCALE, VIEW_MODE_2D, VIEW_MODE_3D,
)


def main() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    def file_command(mut s: EditorWorldState, mut f: FrameState, kind: UInt16) -> Bool:
        return editor_dispatch_command(s, f, EditorCommand.make(kind), _test_alloc_pages, _test_free_pages).ok

    assert_true(not file_command(state, frame, CMD_SAVE_SCENE))
    assert_true(not file_command(state, frame, CMD_LOAD_SCENE))
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, 0, 0)
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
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

    var first = state.selected_entity_id
    click(state, frame, 95, 226)
    var eid = state.selected_entity_id
    assert_true(eid != first)
    ecs_set_local_pos(state.ecs.raw_mut(), eid, 1.2345, 2, 3)
    click(state, frame, 1020, 135)
    assert_true(state.ui_ctx.input.text_edit.active)
    send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(1.2345))
    assert_equal(state.undo.cursor, Int32(0))
    # A menu click must not focus the search box behind it.
    click(state, frame, 125, 55)
    assert_equal(state.create_menu_open, UInt32(1))
    click(state, frame, 56, 90)
    assert_equal(state.ecs.entity_count(), 5)
    assert_true(not state.ui_ctx.input.text_edit.active)
    eid = state.selected_entity_id
    click(state, frame, 95, 170)
    click(state, frame, 95, 254)
    assert_equal(state.selected_entity_id, eid)
    # The spawned mesh has a material tab above its transform, unlike the prefab.
    var tabs = state.ui_ctx.theme.scaled(28) + 2 * state.ui_ctx.theme.pad_xs
    var base = state.undo.cursor
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 1020, 135 + tabs)
    for dx in range(10, 51, 10):
        send(state, frame, EVENT_POINTER_MOV, 0, Float32(1020 + dx), 135 + tabs)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(1))
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, 1070, 135 + tabs)
    assert_equal(state.undo.cursor, base + 1)
    send(state, frame, EVENT_KEY, 90, 0, 0, MOD_CTRL)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(0))
    send(state, frame, EVENT_KEY, 89, 0, 0, MOD_CTRL)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(1))

    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 1020, 135 + tabs)
    send(state, frame, EVENT_POINTER_MOV, 0, 1095, 135 + tabs)
    send(state, frame, EVENT_KEY, KEY_ESC)
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, 1095, 135 + tabs)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(1))
    assert_equal(state.undo.cursor, base + 1)

    click(state, frame, 1020, 135 + tabs)
    send(state, frame, EVENT_TEXT_CHAR, 120)
    send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_equal(state.undo.cursor, base + 1)
    click(state, frame, 1020, 135 + tabs)
    for _ in range(5):
        send(state, frame, EVENT_KEY, KEY_BACKSPACE)
    send(state, frame, EVENT_TEXT_CHAR, 45)  # minus sign
    send(state, frame, EVENT_KEY, 50)
    send(state, frame, EVENT_TEXT_CHAR, 50)
    send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_equal(state.view_mode, UInt32(0))
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(-2))
    send(state, frame, EVENT_KEY, 83, 0, 0, MOD_CTRL)
    click(state, frame, 1230, 108 + tabs)
    click(state, frame, 1230, 108 + tabs)
    assert_equal(state.undo.cursor, base + 3)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_y, Float32(0))
    send(state, frame, EVENT_KEY, 90, 0, 0, MOD_CTRL)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_y, Float32(1.25))
    send(state, frame, EVENT_KEY, 89, 0, 0, MOD_CTRL)
    send(state, frame, EVENT_KEY, 79, 0, 0, MOD_CTRL)  # Refused: the resets are unsaved.
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(0))
    assert_equal(scene_load_default(state, frame, _test_alloc_pages, _test_free_pages), Int32(0))
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(-2))
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_y, Float32(1.25))

    click(state, frame, 95, 254)
    assert_equal(state.selected_entity_id, eid)
    click(state, frame, 1180, 295 + tabs)
    assert_true(state.mat_picker.open)
    click(state, frame, 1180, 348 + tabs)
    assert_true(not state.mat_picker.open)
    var rec = state.ecs.raw().entities()[unsafe_offset=Int(entity_index(eid))]
    var meta = slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)]
    assert_equal(unpack_material_id(meta), UInt32(2))

    # A click on another tree row accepts the value typed for this object.
    click(state, frame, 1020, 135 + tabs)
    for _ in range(6):
        send(state, frame, EVENT_KEY, KEY_BACKSPACE)
    send(state, frame, EVENT_TEXT_CHAR, 55)
    click(state, frame, 95, 170)
    assert_equal(state.selected_entity_id, first)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(7))
    assert_true(not state.ui_ctx.input.text_edit.active)
    send(state, frame, EVENT_KEY, 90, 0, 0, MOD_CTRL)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(-2))
    assert_equal(state.selected_entity_id, eid)

    click(state, frame, 686, 20)
    assert_equal(state.mode, EDITOR_MODE_EDIT)
    click(state, frame, 604, 20)
    assert_equal(state.mode, EDITOR_MODE_PLAY)
    click(state, frame, 604, 20)
    assert_equal(state.mode, EDITOR_MODE_PAUSED)
    click(state, frame, 686, 20)
    assert_equal(state.mode, EDITOR_MODE_EDIT)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(-2))

    assert_true(file_command(state, frame, CMD_SAVE_SCENE))
    assert_true(file_command(state, frame, CMD_LOAD_SCENE))
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(-2))

    # Check the same view and transport commands at both laptop widths.
    for width in [1024, 1280]:
        frame.fb_width = UInt32(width)
        click(state, frame, 275, 20)
        assert_equal(state.gizmo_mode, GIZMO_MODE_ROTATE)
        click(state, frame, 359, 20)
        assert_equal(state.gizmo_mode, GIZMO_MODE_SCALE)
        send(state, frame, EVENT_KEY, 87)
        assert_equal(state.gizmo_mode, GIZMO_MODE_MOVE)
        click(state, frame, 450, 20)
        assert_equal(state.view_mode, VIEW_MODE_2D)
        click(state, frame, 422, 20)
        assert_equal(state.view_mode, VIEW_MODE_3D)
        click(state, frame, 604, 20)
        assert_equal(state.mode, EDITOR_MODE_PLAY)
        click(state, frame, 686, 20)
        assert_equal(state.mode, EDITOR_MODE_EDIT)
        click(state, frame, Float32(998 if width == 1024 else 1036), 20)
        assert_equal(state.create_menu_open, UInt32(1))
        send(state, frame, EVENT_KEY, KEY_ESC)
        assert_equal(state.create_menu_open, UInt32(0))

    # Width constraints apply to a frame, not to the saved panel preferences.
    frame.fb_width = 800
    frame.fb_height = 600
    send(state, frame, EVENT_POINTER_MOV, 0)
    assert_equal(frame.vp_w, UInt32(290))
    assert_equal(state.left_w, Float32(248))
    assert_equal(state.right_w, Float32(308))
    # On a narrow dock Z is below X and Y and must retain its own command target.
    click(state, frame, 95, 254)
    assert_equal(state.selected_entity_id, eid)
    var old_z = ecs_get_telemetry(state.ecs.raw(), eid).local_z
    var z_row = 135 + tabs + 2 * (state.ui_ctx.theme.scaled(22) + state.ui_ctx.theme.pad_xs)
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 680, z_row)
    send(state, frame, EVENT_POINTER_MOV, 0, 730, z_row)
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, 730, z_row)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_z, old_z + 1)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(-2))
    send(state, frame, EVENT_KEY, 90, 0, 0, MOD_CTRL)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_z, old_z)
    frame.fb_width = 1920
    frame.fb_height = 1080
    send(state, frame, EVENT_POINTER_MOV, 0)
    assert_equal(frame.vp_w, UInt32(1354))
    frame.dpi_scale = 2
    send(state, frame, EVENT_POINTER_MOV, 0)
    assert_true(frame.vp_w >= 440)
    assert_equal(state.right_w, Float32(308))
    click(state, frame, 194, 340)
    assert_equal(state.selected_entity_id, first)
    click(state, frame, 1490, 270)
    assert_true(state.ui_ctx.input.text_edit.active)
    click(state, frame, 194, 452)
    assert_true(not state.ui_ctx.input.text_edit.active)
    editor_world_destroy(state, _test_free_pages)
    _test_free_pages(mem, 16384 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    _ = io.audio_table_ptr
    _trk_end(track)
