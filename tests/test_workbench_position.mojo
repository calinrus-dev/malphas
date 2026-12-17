"""Exercise real Workbench input, history and the in-memory scene archive."""

from std.testing import assert_equal, assert_true
from abi.host import (
    EVENT_KEY, EVENT_POINTER_BTN, EVENT_POINTER_MOV, EVENT_TEXT_CHAR, KEY_ENTER, KEY_BACKSPACE,
    KEY_ESC, MOD_CTRL, MOUSE_LEFT, MOUSE_RELEASE_BIT, VK_CAP_REBAR, FrameState,
    HostIoTable, InputEvent, VkCaps,
)
from ecs.world import ecs_get_telemetry, ecs_set_local_pos
from test_core import (
    _make_empty_frame, _mock_read_file, _mock_write_file, _test_alloc_pages,
    _test_free_pages, _trk_begin, _trk_end,
)
from ui.ui import UIPrimitive
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.state import EditorWorldState


def main() raises:
    var track = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, 0)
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
    ecs_set_local_pos(state.ecs, eid, 1.2345, 2, 3)
    click(state, frame, 1020, 135)
    assert_true(state.ui_ctx.input.text_edit.active)
    send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(1.2345))
    assert_equal(state.undo.cursor, Int32(0))
    # A menu click must not focus the search box behind it.
    click(state, frame, 125, 55)
    assert_equal(state.create_menu_open, UInt32(1))
    click(state, frame, 56, 90)
    assert_equal(state.ecs.alive_entity_count, UInt32(5))
    assert_true(not state.ui_ctx.input.text_edit.active)
    eid = state.selected_entity_id
    click(state, frame, 95, 170)
    click(state, frame, 95, 254)
    assert_equal(state.selected_entity_id, eid)
    var base = state.undo.cursor
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 1020, 135)
    for dx in range(10, 51, 10):
        send(state, frame, EVENT_POINTER_MOV, 0, Float32(1020 + dx), 135)
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(1))
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, 1070, 135)
    assert_equal(state.undo.cursor, base + 1)
    send(state, frame, EVENT_KEY, 90, 0, 0, MOD_CTRL)
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(0))
    send(state, frame, EVENT_KEY, 89, 0, 0, MOD_CTRL)
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(1))

    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT, 1020, 135)
    send(state, frame, EVENT_POINTER_MOV, 0, 1095, 135)
    send(state, frame, EVENT_KEY, KEY_ESC)
    send(state, frame, EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, 1095, 135)
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(1))
    assert_equal(state.undo.cursor, base + 1)

    click(state, frame, 1020, 135)
    send(state, frame, EVENT_TEXT_CHAR, 120)
    send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_equal(state.undo.cursor, base + 1)
    click(state, frame, 1020, 135)
    for _ in range(5):
        send(state, frame, EVENT_KEY, KEY_BACKSPACE)
    send(state, frame, EVENT_KEY, 50)
    send(state, frame, EVENT_TEXT_CHAR, 50)
    send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_equal(state.view_mode, UInt32(0))
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(2))
    send(state, frame, EVENT_KEY, 83, 0, 0, MOD_CTRL)
    click(state, frame, 1230, 108)
    click(state, frame, 1230, 108)
    assert_equal(state.undo.cursor, base + 3)
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_y, Float32(0))
    send(state, frame, EVENT_KEY, 90, 0, 0, MOD_CTRL)
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_y, Float32(1.25))
    send(state, frame, EVENT_KEY, 89, 0, 0, MOD_CTRL)
    send(state, frame, EVENT_KEY, 79, 0, 0, MOD_CTRL)
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(2))
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_y, Float32(1.25))


    editor_world_destroy(state, _test_free_pages)
    _test_free_pages(mem, 16384 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    _ = io.audio_table_ptr
    _trk_end(track)
