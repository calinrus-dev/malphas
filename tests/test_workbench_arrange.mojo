"""A sibling selection can be spaced, aligned and restored as a unit."""

from std.testing import assert_equal, assert_true
from ecs.archetype import make_entity_id
from ecs.world import ecs_get_telemetry, ecs_set_local_pos
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from workbench.app import editor_world_destroy, editor_world_init
from workbench.arrange import arrangement, CMD_ALIGN, CMD_DISTRIBUTE
from workbench.commands import CMD_UNDO, CMD_REDO, EditorCommand, editor_dispatch_command
from workbench.state import EditorWorldState
from workbench.undo import undo_capture_baseline


def select_three(mut s: EditorWorldState) raises:
    assert_true(s.tree_selection.reserve(3, _test_alloc_pages, _test_free_pages))
    var ids = s.tree_selection.ids()
    for i in range(3):
        ids[unsafe_offset=i] = make_entity_id(UInt32(i + 2), s.ecs.entities()[unsafe_offset=i + 2].generation)
    s.tree_selection.count = 3
    s.tree_selection.primary_slot = 1
    s.tree_selection.primary = ids[unsafe_offset=1]
    s.selected_entity_id = ids[unsafe_offset=1]


def main() raises:
    var tracker = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    select_three(state)
    var ids = state.tree_selection.ids()
    var a = ids[]
    var b = ids[unsafe_offset=1]
    var c = ids[unsafe_offset=2]
    ecs_set_local_pos(state.ecs, a, -4, 2, 0)
    ecs_set_local_pos(state.ecs, b, -2, 3, 0)
    ecs_set_local_pos(state.ecs, c, 6, 4, 0)
    assert_true(undo_capture_baseline(state.undo, state.ecs, b, _test_alloc_pages, _test_free_pages))
    var plan = arrangement(state, 0)
    assert_true(plan.valid)
    assert_equal(plan.spacing(), Float32(5))
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_DISTRIBUTE), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(ecs_get_telemetry(state.ecs, b).local_x, Float32(1))
    assert_equal(state.undo.cursor, Int32(1))
    tracker[unsafe_offset=5] = 65536
    assert_true(not editor_dispatch_command(state, frame, EditorCommand.make(CMD_ALIGN), _test_alloc_pages, _test_free_pages).ok)
    tracker[unsafe_offset=5] = 0
    assert_equal(ecs_get_telemetry(state.ecs, a).local_x, Float32(-4))
    assert_equal(ecs_get_telemetry(state.ecs, c).local_x, Float32(6))
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_ALIGN), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(ecs_get_telemetry(state.ecs, a).local_x, Float32(1))
    assert_equal(ecs_get_telemetry(state.ecs, c).local_y, Float32(4))
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(ecs_get_telemetry(state.ecs, a).local_x, Float32(-4))
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_REDO), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(ecs_get_telemetry(state.ecs, a).local_x, Float32(1))
    editor_world_destroy(state, _test_free_pages)
    assert_equal(tracker[], tracker[unsafe_offset=1])
    assert_equal(tracker[unsafe_offset=2], tracker[unsafe_offset=3])
    _trk_end(tracker)
