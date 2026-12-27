"""A selection of several objects can be spaced, aligned, copied, deleted and restored as a unit."""

from std.testing import assert_almost_equal, assert_equal, assert_true
from abi.host import FrameState
from ecs import Entity
from ecs.archetype import INVALID_ENTITY, make_entity_id
from ecs.world import (
    STORAGE_SPARSE_SET, STORAGE_TABLE_COLD, ecs_get_dynamic_blob, ecs_get_sparse_component, ecs_get_telemetry,
    ecs_register_component, ecs_set_dynamic_blob, ecs_set_local_pos, ecs_set_sparse_component,
    ecs_transition_comp_id,
)
from scene.scene_state import scene_root
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from workbench.app import editor_world_destroy, editor_world_init
from workbench.arrange import arrangement
from workbench.commands import (
    CMD_ALIGN, CMD_DELETE, CMD_DISTRIBUTE, CMD_DUPLICATE, CMD_REDO, CMD_SPAWN_CHILD, CMD_SRC_AGENT, CMD_SRC_HUMAN,
    CMD_UNDO, CommandResult, EditorCommand, editor_dispatch_command,
)
from workbench.state import EditorWorldState
from workbench.tree_selection import selection_at, selection_count
from workbench.undo import undo_capture_baseline


def select_three(mut s: EditorWorldState) raises:
    select(s, [make_entity_id(UInt32(i), s.ecs.raw().generation_of(i)) for i in range(2, 5)])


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
    var b = make_entity_id(UInt32(3), s.ecs.raw().generation_of(3))
    var c = make_entity_id(UInt32(4), s.ecs.raw().generation_of(4))
    var x = ecs_get_telemetry(s.ecs.raw(), b).local_x
    var alive = s.ecs.entity_count()
    var step = s.undo.cursor
    select_three(s)
    assert_true(run(s, f, CMD_DUPLICATE).ok)
    assert_equal(s.ecs.entity_count(), alive + 3)
    assert_equal(s.undo.cursor, step + 1)
    assert_equal(selection_count(s.tree_selection, s.ecs, s.selected_entity_id), 3)  # The copies
    assert_almost_equal(ecs_get_telemetry(s.ecs.raw(), s.selected_entity_id).local_x, x + 0.65, atol=1e-5)
    for i in range(3):
        assert_true(selection_at(s.tree_selection, s.ecs, s.selected_entity_id, i) > c)
    assert_true(run(s, f, CMD_UNDO).ok)
    assert_equal(s.ecs.entity_count(), alive)

    # The primary row goes with its parent before the last row
    var a = make_entity_id(UInt32(2), s.ecs.raw().generation_of(2))
    var child = run(s, f, CMD_SPAWN_CHILD, a).entity_id
    step = s.undo.cursor
    select(s, [a, child, b])
    assert_true(run(s, f, CMD_DELETE, c).ok)  # An object given by name goes alone
    for eid in [a, child, b]:
        assert_true(s.ecs.is_alive(Entity.from_raw(eid)))
    assert_true(run(s, f, CMD_UNDO).ok)
    select(s, [a, child, b])
    assert_true(run(s, f, CMD_DELETE).ok)
    assert_equal(s.undo.cursor, step + 1)
    assert_equal(s.selected_entity_id, scene_root(s.ecs.raw()))
    assert_equal(s.ecs.entity_count(), alive - 2)
    assert_true(run(s, f, CMD_UNDO).ok)
    assert_equal(s.ecs.entity_count(), alive + 1)

    # An agent that names no object still deletes one
    select(s, [a, b, c])
    s.ai.writes_locked = 0
    assert_true(run(s, f, CMD_DELETE, source=CMD_SRC_AGENT).ok)
    for eid in [a, b, c]:
        assert_equal(s.ecs.is_alive(Entity.from_raw(eid)), eid != b)


def _stored(addr: UInt64) raises -> UInt64:
    assert_true(addr != 0)
    return Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(addr))[]


def check_duplicate_storage(mut s: EditorWorldState, mut f: FrameState) raises:
    """A copy holds the components of a project in any storage. A cold one has no memory before the first write."""
    var cold = ecs_register_component(s.ecs.raw_mut(), _test_alloc_pages, 0x434F4C44, 8, 8, STORAGE_TABLE_COLD)
    var hot = ecs_register_component(s.ecs.raw_mut(), _test_alloc_pages, 0x484F54, 8, 8)
    var sparse = ecs_register_component(
        s.ecs.raw_mut(), _test_alloc_pages, 0x535041525345, 8, 8, STORAGE_SPARSE_SET, free_fn=_test_free_pages
    )
    var src = make_entity_id(UInt32(2), s.ecs.raw().generation_of(2))
    var value = _test_alloc_pages(64, 64).value().unsafe_bitcast[UInt64]()
    var at = UInt64(Int(value))
    value[] = 75
    assert_true(ecs_transition_comp_id(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, src, cold, 0))
    assert_true(ecs_set_dynamic_blob(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, src, hot, at, 8))
    assert_true(ecs_set_sparse_component(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, src, sparse, at))
    assert_equal(ecs_get_dynamic_blob(s.ecs.raw(), src, cold), UInt64(0))
    for note in [UInt64(0), UInt64(42)]:
        if note != 0:
            value[] = note
            assert_true(ecs_set_dynamic_blob(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, src, cold, at, 8))
        var copy = run(s, f, CMD_DUPLICATE, src).entity_id
        assert_equal(_stored(ecs_get_dynamic_blob(s.ecs.raw(), copy, cold)), note)
        assert_equal(_stored(ecs_get_dynamic_blob(s.ecs.raw(), copy, hot)), UInt64(75))
        assert_equal(_stored(ecs_get_sparse_component(s.ecs.raw(), copy, sparse)), UInt64(75))
    _test_free_pages(value.unsafe_bitcast[NoneType](), 64)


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
    ecs_set_local_pos(state.ecs.raw_mut(), a, -4, 2, 0)
    ecs_set_local_pos(state.ecs.raw_mut(), b, -2, 3, 0)
    ecs_set_local_pos(state.ecs.raw_mut(), c, 6, 4, 0)
    assert_true(undo_capture_baseline(state.undo, state.ecs, b, _test_alloc_pages, _test_free_pages))
    var plan = arrangement(state, 0)
    assert_true(plan.valid)
    assert_equal(plan.spacing(), Float32(5))
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_DISTRIBUTE), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), b).local_x, Float32(1))
    assert_equal(state.undo.cursor, Int32(1))
    tracker[unsafe_offset=5] = 65536
    assert_true(not editor_dispatch_command(state, frame, EditorCommand.make(CMD_ALIGN), _test_alloc_pages, _test_free_pages).ok)
    tracker[unsafe_offset=5] = 0
    assert_equal(ecs_get_telemetry(state.ecs.raw(), a).local_x, Float32(-4))
    assert_equal(ecs_get_telemetry(state.ecs.raw(), c).local_x, Float32(6))
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_ALIGN), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), a).local_x, Float32(1))
    assert_equal(ecs_get_telemetry(state.ecs.raw(), c).local_y, Float32(4))
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), a).local_x, Float32(-4))
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_REDO), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), a).local_x, Float32(1))
    check_delete_and_duplicate(state, frame)
    check_duplicate_storage(state, frame)
    editor_world_destroy(state, _test_free_pages)
    assert_equal(tracker[], tracker[unsafe_offset=1])
    assert_equal(tracker[unsafe_offset=2], tracker[unsafe_offset=3])
    _trk_end(tracker)
