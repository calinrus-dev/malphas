"""Exercise the editor end of host-supplied atomic recovery and close negotiation."""

from std.testing import assert_equal, assert_true
from abi.host import FRAME_FLAG_CLOSE_APPROVED, FRAME_FLAG_CLOSE_REQUEST, FrameState, HostIoTable
from ecs.world import ecs_get_telemetry, ecs_set_local_pos
from scene.scene_state import scene_state_get, scene_state_set
from test_core import (
    _make_empty_frame, _mock_read_file, _mock_write_file, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end,
)
from workbench.app import editor_world_destroy, editor_world_init
from workbench.documents import (
    FILE_SAVE_AS, document_can_close, document_dirty, finish_file_dialog, submit_filename,
)
from workbench.play_session import pie_enter, scene_load_default
from workbench.window_close import CLOSE_WAIT, FILE_CLOSE, FILE_CLOSE_FAILED, handle_close
from workbench.recovery import CLOSE_CANCEL, CLOSE_DISCARD, CLOSE_SAVE, RecoverySession, resolve_close
from workbench.state import EditorWorldState
from workbench.undo import undo_push
from workbench.workspace_io import (
    workbench_autosave_recover,
    workbench_autosave_write,
    workbench_layout_load,
    workbench_layout_save,
)


def check_native_close(mut state: EditorWorldState, mut frame: FrameState) raises:
    def request(mut s: EditorWorldState, mut f: FrameState, choice: UInt8 = CLOSE_WAIT) -> Bool:
        f.frame_flags &= ~FRAME_FLAG_CLOSE_APPROVED
        if choice == CLOSE_WAIT: f.frame_flags |= FRAME_FLAG_CLOSE_REQUEST
        handle_close(s, f, choice, _test_alloc_pages, _test_free_pages)
        return (f.frame_flags & FRAME_FLAG_CLOSE_APPROVED) != 0

    assert_true(request(state, frame))
    var eid = state.selected_entity_id
    ecs_set_local_pos(state.ecs, eid, 24, 0, 0)
    assert_true(undo_push(state.undo, state.ecs, eid, _test_alloc_pages, _test_free_pages))
    state.ui_ctx.input.active_id = 1
    assert_true(not request(state, frame))
    assert_equal(state.file_mode, UInt8(0))
    state.ui_ctx.input.active_id = 0
    assert_true(not request(state, frame))
    assert_equal(state.file_mode, FILE_CLOSE)
    assert_true(not request(state, frame, CLOSE_CANCEL))
    assert_true(document_dirty(state))
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(24))

    assert_true(pie_enter(state, _test_alloc_pages, _test_free_pages))
    ecs_set_local_pos(state.ecs, eid, 117, 0, 0)
    var authored = state.pie_authored.entities_ptr
    state.pie_authored.entities_ptr = 0
    assert_true(not request(state, frame))
    assert_equal(state.file_mode, UInt8(0))
    state.pie_authored.entities_ptr = authored
    assert_true(not request(state, frame))
    assert_equal(state.file_mode, FILE_CLOSE)
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(24))
    var writer = frame.io_table_ptr
    frame.io_table_ptr = 0
    assert_true(not request(state, frame, CLOSE_SAVE))
    assert_equal(state.file_mode, FILE_CLOSE_FAILED)
    assert_true(document_dirty(state))
    frame.io_table_ptr = writer
    assert_true(request(state, frame, CLOSE_SAVE))
    assert_true(document_can_close(state))

    ecs_set_local_pos(state.ecs, eid, 42, 0, 0)
    assert_true(undo_push(state.undo, state.ecs, eid, _test_alloc_pages, _test_free_pages))
    assert_true(not request(state, frame))
    assert_true(request(state, frame, CLOSE_DISCARD))
    assert_equal(scene_load_default(state, frame, _test_alloc_pages, _test_free_pages), Int32(0))
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(24))

    state.document.untitled = True
    var st_cam = scene_state_get(state.ecs)
    st_cam.cam_dist += 1
    scene_state_set(state.ecs, st_cam)
    for save in [False, True]:
        assert_true(not request(state, frame))
        assert_true(not request(state, frame, CLOSE_SAVE))
        assert_equal(state.file_mode, FILE_SAVE_AS)
        if save:
            state.cmd_palette_buf[0] = 65
            state.cmd_palette_len = 1
            assert_true(not submit_filename(state, frame, _test_alloc_pages, _test_free_pages))
            assert_true(submit_filename(state, frame, _test_alloc_pages, _test_free_pages))
        else:
            finish_file_dialog(state)
        handle_close(state, frame, CLOSE_WAIT, _test_alloc_pages, _test_free_pages)
        assert_equal((frame.frame_flags & FRAME_FLAG_CLOSE_APPROVED) != 0, save)


def main() raises:
    var tracker = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, 0)
    var path = String("test-recovery.mscene\0")
    var ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(path.as_bytes().unsafe_ptr()))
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
    check_native_close(state, frame)

    # Verify dock layout persistence (.malphas/layout.cfg) roundtrips and rejects corrupt bytes
    state.left_w = 312.0
    state.right_w = 364.0
    state.ai.panel_w = 410.0
    state.console_h = 220.0
    state.left_collapsed = 1
    state.ai.open = 1
    assert_true(workbench_layout_save(state, frame))
    state.left_w = 248.0
    state.right_w = 308.0
    state.ai.panel_w = 320.0
    state.left_collapsed = 0
    state.ai.open = 0
    assert_true(workbench_layout_load(state, frame))
    assert_equal(state.left_w, Float32(312.0))
    assert_equal(state.right_w, Float32(364.0))
    assert_equal(state.ai.panel_w, Float32(410.0))
    assert_equal(state.left_collapsed, UInt32(1))
    assert_equal(state.ai.open, UInt32(1))

    # Corrupt checksum must be rejected without mutating live layout
    var raw_mock = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(tracker) + 64)
    raw_mock[unsafe_offset=60] ^= UInt8(0xFF)
    state.left_w = 277.0
    assert_true(not workbench_layout_load(state, frame))
    assert_equal(state.left_w, Float32(277.0))

    # Separate .malphas/autosave.mscene write & recover keeps document dirty
    var aeid = state.selected_entity_id
    ecs_set_local_pos(state.ecs, aeid, 77.0, 0.0, 0.0)
    assert_true(undo_push(state.undo, state.ecs, aeid, _test_alloc_pages, _test_free_pages))
    assert_equal(workbench_autosave_write(state, frame, _test_alloc_pages, _test_free_pages), Int32(0))
    assert_true(document_dirty(state))
    ecs_set_local_pos(state.ecs, aeid, -19.0, 0.0, 0.0)
    assert_equal(workbench_autosave_recover(state, frame, _test_alloc_pages, _test_free_pages), Int32(0))
    assert_equal(ecs_get_telemetry(state.ecs, aeid).local_x, Float32(77.0))
    assert_true(document_dirty(state))

    _ = io.audio_table_ptr
    _ = path.as_bytes()[0]
    editor_world_destroy(state, _test_free_pages)
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
