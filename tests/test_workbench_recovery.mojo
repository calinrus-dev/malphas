"""Exercise the editor end of host-supplied atomic recovery and close negotiation."""

from std.testing import assert_equal, assert_true
from abi.host import HostIoTable
from ecs.world import ecs_get_telemetry, ecs_set_local_pos
from test_core import (
    _make_empty_frame, _mock_read_file, _mock_write_file, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end,
)
from workbench.app import editor_world_destroy, editor_world_init
from workbench.documents import document_can_close, document_dirty
from workbench.recovery import CLOSE_CANCEL, CLOSE_DISCARD, CLOSE_SAVE, RecoverySession, resolve_close
from workbench.state import EditorWorldState
from workbench.undo import undo_push


def main() raises:
    var tracker = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, 0)
    var path = String("test-recovery.mscene\0")
    var ptr = Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(path.as_bytes().unsafe_ptr()))
    var session = RecoverySession()
    assert_true(not session.due(state, 1))
    var eid = state.selected_entity_id
    ecs_set_local_pos(state.ecs, eid, -8, 0, 0)
    assert_true(undo_push(state.undo, state.ecs, eid, _test_alloc_pages, _test_free_pages))
    state.ui_ctx.input.active_id = 1
    assert_true(not session.due(state, 1))
    state.ui_ctx.input.active_id = 0
    assert_true(session.save_if_due(state, frame, 1, io, ptr, _test_alloc_pages, _test_free_pages))
    assert_true(document_dirty(state))
    assert_true(not session.due(state, 80))
    ecs_set_local_pos(state.ecs, eid, 2, 0, 0)
    assert_true(undo_push(state.undo, state.ecs, eid, _test_alloc_pages, _test_free_pages))
    assert_true(not session.due(state, 30))
    tracker[unsafe_offset=5] = 1
    assert_true(not session.save_if_due(state, frame, 80, io, ptr, _test_alloc_pages, _test_free_pages))
    tracker[unsafe_offset=5] = 0
    assert_true(not session.due(state, 81))
    assert_true(session.due(state, 85))
    assert_true(session.recover(state, frame, io, ptr, _test_alloc_pages, _test_free_pages))
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(-8))
    assert_true(document_dirty(state))
    assert_true(not resolve_close(state, frame, CLOSE_CANCEL, _test_alloc_pages, _test_free_pages))
    assert_true(not resolve_close(state, frame, CLOSE_SAVE, _test_alloc_pages, _test_free_pages))
    assert_true(resolve_close(state, frame, CLOSE_DISCARD, _test_alloc_pages, _test_free_pages))
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    assert_true(resolve_close(state, frame, CLOSE_SAVE, _test_alloc_pages, _test_free_pages))
    assert_true(document_can_close(state))
    _ = io.audio_table_ptr
    _ = path.as_bytes()[0]
    editor_world_destroy(state, _test_free_pages)
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
