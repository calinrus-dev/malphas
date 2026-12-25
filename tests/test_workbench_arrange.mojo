"""A selection of several objects can be spaced, aligned, copied, deleted and restored as a unit."""

from std.testing import assert_almost_equal, assert_equal, assert_true
from abi.host import FrameState
from ecs.archetype import INVALID_ENTITY, make_entity_id
from ecs.world import ecs_get_telemetry, ecs_is_alive, ecs_set_local_pos
from scene.scene_state import scene_root
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from workbench.app import editor_world_destroy, editor_world_init
from workbench.arrange import arrangement, CMD_ALIGN, CMD_DISTRIBUTE
from workbench.commands import (
    CMD_DELETE, CMD_DUPLICATE, CMD_REDO, CMD_SPAWN_CHILD, CMD_SRC_AGENT, CMD_SRC_HUMAN, CMD_UNDO,
    CommandResult, EditorCommand, editor_dispatch_command,
)
from workbench.state import EditorWorldState
from workbench.tree_selection import selection_at, selection_count
from workbench.undo import undo_capture_baseline


def select_three(mut s: EditorWorldState) raises:
    select(s, [make_entity_id(UInt32(i), s.ecs.generation_of(i)) for i in range(2, 5)])


def select(mut s: EditorWorldState, rows: List[UInt64]) raises:
    """Three rows. The second is the primary one."""
    assert_true(s.tree_selection.reserve(3, _test_alloc_pages, _test_free_pages))
    var ids = s.tree_selection.ids()
    for i in range(3):
        ids[unsafe_offset=i] = rows[i]
    s.tree_selection.count = 3
    s.tree_selection.primary_slot = 1
    s.tree_selection.primary = ids[unsafe_offset=1]
    s.selected_entity_id = ids[unsafe_offset=1]


def run(mut s: EditorWorldState, mut f: FrameState, kind: UInt16, eid: UInt64 = INVALID_ENTITY, source: UInt8 = CMD_SRC_HUMAN) -> CommandResult:
    var c = EditorCommand.make(kind, source)
    c.entity_id = eid
    return editor_dispatch_command(s, f, c, _test_alloc_pages, _test_free_pages)


def check_delete_and_duplicate(mut s: EditorWorldState, mut f: FrameState) raises:
    var b = make_entity_id(UInt32(3), s.ecs.generation_of(3))
    var c = make_entity_id(UInt32(4), s.ecs.generation_of(4))
    var x = ecs_get_telemetry(s.ecs, b).local_x
    var alive = s.ecs.alive_entity_count
    var step = s.undo.cursor
    select_three(s)
    assert_true(run(s, f, CMD_DUPLICATE).ok)
    assert_equal(s.ecs.alive_entity_count, alive + 3)
    assert_equal(s.undo.cursor, step + 1)
    assert_equal(selection_count(s.tree_selection, s.ecs, s.selected_entity_id), 3)  # The copies
    assert_almost_equal(ecs_get_telemetry(s.ecs, s.selected_entity_id).local_x, x + 0.65, atol=1e-5)
    for i in range(3):
        assert_true(selection_at(s.tree_selection, s.ecs, s.selected_entity_id, i) > c)
    assert_true(run(s, f, CMD_UNDO).ok)
    assert_equal(s.ecs.alive_entity_count, alive)

    # The primary row goes with its parent before the last row
    var a = make_entity_id(UInt32(2), s.ecs.generation_of(2))
    var child = run(s, f, CMD_SPAWN_CHILD, a).entity_id
    step = s.undo.cursor
    select(s, [a, child, b])
    assert_true(run(s, f, CMD_DELETE, c).ok)  # An object given by name goes alone
    assert_true(ecs_is_alive(s.ecs, a) and ecs_is_alive(s.ecs, child) and ecs_is_alive(s.ecs, b))
    assert_true(run(s, f, CMD_UNDO).ok)
    select(s, [a, child, b])
    assert_true(run(s, f, CMD_DELETE).ok)
    assert_equal(s.undo.cursor, step + 1)
    assert_equal(s.selected_entity_id, scene_root(s.ecs))
    assert_equal(s.ecs.alive_entity_count, alive - 2)
    assert_true(run(s, f, CMD_UNDO).ok)
    assert_equal(s.ecs.alive_entity_count, alive + 1)

    # An agent that names no object still deletes one
    select(s, [a, b, c])
    s.ai.writes_locked = 0
    assert_true(run(s, f, CMD_DELETE, source=CMD_SRC_AGENT).ok)
    assert_true(ecs_is_alive(s.ecs, a) and not ecs_is_alive(s.ecs, b) and ecs_is_alive(s.ecs, c))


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
    select_three(state)
    var along_y = EditorCommand.make(CMD_ALIGN)
    along_y.arg0 = 1
    assert_true(editor_dispatch_command(state, frame, along_y, _test_alloc_pages, _test_free_pages).ok)
    for eid in [a, b, c]:
        var t = ecs_get_telemetry(state.ecs, eid)
        assert_true(t.local_x == 1 and t.local_y == 3 and t.local_z == 0)
    for axis in [-1, 3]:
        assert_true(not arrangement(state, axis).valid)
    check_delete_and_duplicate(state, frame)
    editor_world_destroy(state, _test_free_pages)
    assert_equal(tracker[], tracker[unsafe_offset=1])
    assert_equal(tracker[unsafe_offset=2], tracker[unsafe_offset=3])
    _trk_end(tracker)
