"""Exercise the editor end of host-supplied atomic recovery and close negotiation."""

from std.testing import assert_equal, assert_false, assert_true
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
from workbench.window_close import FILE_CLOSE, FILE_CLOSE_FAILED, handle_close
from workbench.recovery import (
    RETIRE_FAILED, CloseChoice, draw_recovery_banner, recovery_due, recovery_open, recovery_retire, recovery_save_if_due,
    recovery_save_on_shutdown, recovery_tick, resolve_close,
)
from workbench.state import EditorWorldState, RecoverySession, editor_set_custom_accent
from workbench.state_fmt import text_ptr
from workbench.undo import undo_push
from ui.ui import UIPrimitive, UiRect, ui_begin_frame, ui_end_frame
from scene_fixtures import (
    WRITE_FAILS, disk_counter, disk_exists, disk_io, disk_read, disk_remove_dir, disk_temp_dir, disk_write, move_x, name_scene, run,
    use_project,
)
from workbench.commands import CMD_LOAD_SCENE, CMD_PLAY_TOGGLE, CMD_SAVE_SCENE
from workbench.workspace_io import (
    workbench_layout_flush,
    workbench_layout_load,
)

comptime LOGGED_BYTES: Int = 6  # The word after FILE_TABLE.


def check_native_close(mut state: EditorWorldState, mut frame: FrameState) raises:
    def request(mut s: EditorWorldState, mut f: FrameState, choice: CloseChoice = CloseChoice.wait) -> Bool:
        f.frame_flags &= ~FRAME_FLAG_CLOSE_APPROVED
        if choice == CloseChoice.wait: f.frame_flags |= FRAME_FLAG_CLOSE_REQUEST
        handle_close(s, f, choice, _test_alloc_pages, _test_free_pages)
        return (f.frame_flags & FRAME_FLAG_CLOSE_APPROVED) != 0

    assert_true(request(state, frame))
    var eid = state.selected_entity_id
    ecs_set_local_pos(state.ecs.raw_mut(), eid, 24, 0, 0)
    assert_true(undo_push(state.undo, state.ecs, eid, _test_alloc_pages, _test_free_pages))
    state.ui_ctx.input.active_id = 1
    assert_true(not request(state, frame))
    assert_equal(state.file_mode, UInt8(0))
    state.ui_ctx.input.active_id = 0
    assert_true(not request(state, frame))
    assert_equal(state.file_mode, FILE_CLOSE)
    assert_true(not request(state, frame, CloseChoice.cancel))
    assert_true(document_dirty(state))
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(24))

    assert_true(pie_enter(state, _test_alloc_pages, _test_free_pages))
    ecs_set_local_pos(state.ecs.raw_mut(), eid, 117, 0, 0)
    var authored = state.pie_authored.raw().entities_ptr
    state.pie_authored.raw_mut().entities_ptr = 0
    assert_true(not request(state, frame))
    assert_equal(state.file_mode, UInt8(0))
    state.pie_authored.raw_mut().entities_ptr = authored
    assert_true(not request(state, frame))
    assert_equal(state.file_mode, FILE_CLOSE)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(24))
    var writer = frame.io_table_ptr
    frame.io_table_ptr = 0
    assert_true(not request(state, frame, CloseChoice.save))
    assert_equal(state.file_mode, FILE_CLOSE_FAILED)
    assert_true(document_dirty(state))
    frame.io_table_ptr = writer
    assert_true(request(state, frame, CloseChoice.save))
    assert_true(document_can_close(state))

    ecs_set_local_pos(state.ecs.raw_mut(), eid, 42, 0, 0)
    assert_true(undo_push(state.undo, state.ecs, eid, _test_alloc_pages, _test_free_pages))
    assert_true(not request(state, frame))
    assert_true(request(state, frame, CloseChoice.discard))
    assert_equal(scene_load_default(state, frame, _test_alloc_pages, _test_free_pages), Int32(0))
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(24))

    state.document.untitled = True
    var st_cam = scene_state_get(state.ecs)
    st_cam.cam_dist += 1
    scene_state_set(state.ecs, st_cam)
    for save in [False, True]:
        assert_true(not request(state, frame))
        assert_true(not request(state, frame, CloseChoice.save))
        assert_equal(state.file_mode, FILE_SAVE_AS)
        if save:
            state.cmd_palette_buf[0] = 65
            state.cmd_palette_len = 1
            assert_true(not submit_filename(state, frame, _test_alloc_pages, _test_free_pages))
            assert_true(submit_filename(state, frame, _test_alloc_pages, _test_free_pages))
        else:
            finish_file_dialog(state)
        handle_close(state, frame, CloseChoice.wait, _test_alloc_pages, _test_free_pages)
        assert_equal((frame.frame_flags & FRAME_FLAG_CLOSE_APPROVED) != 0, save)


def check_crash_copy() raises:
    """A copy survives an unclean exit, waits for the user, and belongs to one project and scene."""
    var dir = disk_temp_dir()
    var elsewhere = disk_temp_dir()
    var io = disk_io()
    var frame = _make_empty_frame()
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var copy = dir + "/hall.mscene.recovery"

    def tick(mut s: EditorWorldState, mut f: FrameState, now: Float32, idle: Bool = False):
        f.time_seconds = now
        _ = recovery_tick(s, f, _test_alloc_pages, _test_free_pages, idle)

    def session(mut s: EditorWorldState, mut f: FrameState, project: String) raises:
        assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
        use_project(s, project)
        name_scene(s, "hall")

    var first = EditorWorldState()
    session(first, frame, dir)
    assert_true(run(first, frame, CMD_SAVE_SCENE))
    var moved = first.selected_entity_id
    tick(first, frame, 0)
    move_x(first, frame, 31)
    tick(first, frame, 1)
    move_x(first, frame, 32)
    tick(first, frame, 2)
    var early = disk_read(copy)
    assert_true(len(early) > 0)
    tick(first, frame, 3, True)  # About to sleep: the interval does not apply.
    var crashed = disk_read(copy)
    assert_false(crashed == early)
    editor_world_destroy(first, _test_free_pages)  # No close negotiation: a crash.

    var other = EditorWorldState()
    session(other, frame, elsewhere)
    tick(other, frame, 0)
    assert_false(other.recovery.pending)
    editor_world_destroy(other, _test_free_pages)

    var next = EditorWorldState()
    session(next, frame, dir)
    assert_true(run(next, frame, CMD_LOAD_SCENE))
    tick(next, frame, 0)
    assert_true(next.recovery.pending)
    move_x(next, frame, -4)
    tick(next, frame, 100, True)
    recovery_save_on_shutdown(next, frame, _test_alloc_pages, _test_free_pages)
    assert_true(disk_read(copy) == crashed)
    var offer = next.recovery.copy()
    assert_true(recovery_open(offer, next, frame, io, text_ptr(offer.path), _test_alloc_pages, _test_free_pages))
    next.recovery = offer^
    assert_equal(ecs_get_telemetry(next.ecs.raw(), moved).local_x, Float32(32))
    assert_true(document_dirty(next))
    assert_true(run(next, frame, CMD_SAVE_SCENE))
    tick(next, frame, 101)
    assert_false(disk_exists(copy))

    move_x(next, frame, 33)
    tick(next, frame, 200)
    assert_true(len(disk_read(copy)) > 0)
    frame.frame_flags |= FRAME_FLAG_CLOSE_REQUEST
    handle_close(next, frame, CloseChoice.wait, _test_alloc_pages, _test_free_pages)
    handle_close(next, frame, CloseChoice.save, _test_alloc_pages, _test_free_pages)
    assert_true((frame.frame_flags & FRAME_FLAG_CLOSE_APPROVED) != 0)
    assert_false(disk_exists(copy))
    editor_world_destroy(next, _test_free_pages)

    _ = io.audio_table_ptr
    disk_remove_dir(dir, ["hall.mscene", "hall.mscene.recovery"])
    disk_remove_dir(elsewhere, [])


def check_copy_after_play() raises:
    """If the copy before Play fails, the shutdown saves the authored scene and not the world of Play."""
    var dir = disk_temp_dir()
    var io = disk_io()
    var frame = _make_empty_frame()
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    use_project(state, dir)
    name_scene(state, "hall")
    var moved = state.selected_entity_id
    move_x(state, frame, 31)
    disk_counter(WRITE_FAILS)[] = 1
    assert_true(run(state, frame, CMD_PLAY_TOGGLE))
    disk_counter(WRITE_FAILS)[] = 0
    ecs_set_local_pos(state.ecs.raw_mut(), moved, 117, 0, 0)
    recovery_save_on_shutdown(state, frame, _test_alloc_pages, _test_free_pages)
    var offer = state.recovery.copy()
    move_x(state, frame, 5)
    assert_true(recovery_open(offer, state, frame, io, text_ptr(offer.path), _test_alloc_pages, _test_free_pages))
    assert_equal(ecs_get_telemetry(state.ecs.raw(), moved).local_x, Float32(31))
    editor_world_destroy(state, _test_free_pages)
    _ = io.audio_table_ptr
    disk_remove_dir(dir, ["hall.mscene.recovery"])


def check_retire_without_delete() raises:
    """A host that cannot delete the copy empties it, and a copy that stays is reported."""
    var dir = disk_temp_dir()
    var copy = dir + "/hall.mscene.recovery"
    var session = RecoverySession()
    var bytes = copy.as_bytes()
    for i in range(len(bytes)): session.path[i] = bytes[i]
    for locked in [False, True]:
        var io = disk_io(locked)
        if not locked: io.file_table_ptr = 0
        disk_write(copy, [1, 2, 3])
        for fails in [True, False]:
            disk_counter(WRITE_FAILS)[] = UInt64(fails)
            assert_equal(recovery_retire(session, UInt64(Int(Pointer(to=io)))), not fails)
            assert_equal(len(disk_read(copy)), 3 if fails else 0)
        _ = io.audio_table_ptr
    disk_remove_dir(dir, ["hall.mscene.recovery"])


def _count_log(level: UInt32, text: Pointer[UInt8, ImmAnyOrigin], length: UInt32) abi("C"):
    disk_counter(LOGGED_BYTES)[] += UInt64(length)


def check_locked_copy_is_reported() raises:
    """Discard copy keeps its offer while the copy stays, and a close writes the warning to the host log."""
    var dir = disk_temp_dir()
    var copy = dir + "/hall.mscene.recovery"
    disk_write(copy, [1, 2, 3])
    var io = disk_io(locked=True)
    var frame = _make_empty_frame()
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    use_project(state, dir)
    name_scene(state, "hall")
    _ = recovery_tick(state, frame, _test_alloc_pages, _test_free_pages)
    assert_true(state.recovery.pending)

    comptime PRIM_BYTES: UInt64 = 1 << 20
    var pages = _test_alloc_pages(PRIM_BYTES, 64).value()
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(pages))
    for fails in [True, False]:
        disk_counter(WRITE_FAILS)[] = UInt64(fails)
        for pressed in [True, False]:
            ui_begin_frame(state.ui_ctx, 1280, 720, 1, prims, 1024, None, 0, 1)
            state.ui_ctx.input.mouse_x, state.ui_ctx.input.mouse_y = 618, 668  # Discard copy
            state.ui_ctx.input.mouse_pressed_mask = 2 if pressed else 0
            state.ui_ctx.input.mouse_down_mask = 2 if pressed else 0
            state.ui_ctx.input.mouse_released_mask = 0 if pressed else 2
            draw_recovery_banner(state, frame, UiRect(0, 0, 1280, 720), _test_alloc_pages, _test_free_pages)
            _ = ui_end_frame(state.ui_ctx)
        assert_equal(state.recovery.pending, fails)
        assert_equal(len(disk_read(copy)), 3 if fails else 0)
    _test_free_pages(pages, PRIM_BYTES)

    for fails in [True, False]:
        disk_counter(WRITE_FAILS)[] = UInt64(fails)
        disk_counter(LOGGED_BYTES)[] = 0
        state.recovery.owns = True
        frame.frame_flags = FRAME_FLAG_CLOSE_REQUEST
        handle_close(state, frame, CloseChoice.wait, _test_alloc_pages, _test_free_pages, _count_log)
        assert_true((frame.frame_flags & FRAME_FLAG_CLOSE_APPROVED) != 0)
        assert_equal(Int(disk_counter(LOGGED_BYTES)[]), RETIRE_FAILED.byte_length() if fails else 0)
    editor_world_destroy(state, _test_free_pages)
    _ = io.audio_table_ptr
    disk_remove_dir(dir, ["hall.mscene.recovery"])


def main() raises:
    var tracker = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, 0, 0)
    var path = String("test-recovery.mscene\0")
    var ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(path.as_bytes().unsafe_ptr()))
    var session = RecoverySession()
    assert_true(not recovery_due(session, state, 1))
    var eid = state.selected_entity_id
    ecs_set_local_pos(state.ecs.raw_mut(), eid, -8, 0, 0)
    assert_true(undo_push(state.undo, state.ecs, eid, _test_alloc_pages, _test_free_pages))
    state.ui_ctx.input.active_id = 1
    assert_true(not recovery_due(session, state, 1))
    state.ui_ctx.input.active_id = 0
    assert_true(recovery_save_if_due(session, state, frame, 1, io, ptr, _test_alloc_pages, _test_free_pages))
    assert_true(document_dirty(state))
    assert_true(not recovery_due(session, state, 80))
    ecs_set_local_pos(state.ecs.raw_mut(), eid, 2, 0, 0)
    assert_true(undo_push(state.undo, state.ecs, eid, _test_alloc_pages, _test_free_pages))
    assert_true(not recovery_due(session, state, 30))
    tracker[unsafe_offset=5] = 1
    assert_true(not recovery_save_if_due(session, state, frame, 80, io, ptr, _test_alloc_pages, _test_free_pages))
    tracker[unsafe_offset=5] = 0
    assert_true(not recovery_due(session, state, 81))
    assert_true(recovery_due(session, state, 85))
    assert_true(recovery_open(session, state, frame, io, ptr, _test_alloc_pages, _test_free_pages))
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(-8))
    assert_true(document_dirty(state))
    assert_true(not resolve_close(state, frame, CloseChoice.cancel, _test_alloc_pages, _test_free_pages))
    assert_true(not resolve_close(state, frame, CloseChoice.save, _test_alloc_pages, _test_free_pages))
    assert_true(resolve_close(state, frame, CloseChoice.discard, _test_alloc_pages, _test_free_pages))
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    tracker[unsafe_offset=4] = 0  # The one-file mock holds the recovery copy. No scene file exists yet.
    assert_true(resolve_close(state, frame, CloseChoice.save, _test_alloc_pages, _test_free_pages))
    assert_true(document_can_close(state))
    check_native_close(state, frame)

    # Verify dock layout persistence (.malphas/layout.cfg) roundtrips and rejects corrupt bytes
    state.left_w = 312.0
    state.right_w = 819.0  # 32% of a 2560 px window
    state.ai.panel_w = 410.0
    state.console_h = 220.0
    editor_set_custom_accent(state, UInt32(0xFF2288FF))
    state.left_collapsed = 1
    state.ai.open = 1
    workbench_layout_flush(state, frame)
    editor_set_custom_accent(state, 0)
    state.left_w = 248.0
    state.right_w = 308.0
    state.ai.panel_w = 320.0
    state.left_collapsed = 0
    state.ai.open = 0
    assert_true(workbench_layout_load(state, frame))
    assert_equal(state.left_w, Float32(312.0))
    assert_equal(state.right_w, Float32(819.0))
    assert_equal(state.custom_accent_rgba, UInt32(0xFF2288FF))
    assert_equal(state.ai.panel_w, Float32(410.0))
    assert_equal(state.left_collapsed, UInt32(1))
    assert_equal(state.ai.open, UInt32(1))

    # Corrupt checksum must be rejected without mutating live layout
    var raw_mock = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(tracker) + 64)
    raw_mock[unsafe_offset=60] ^= UInt8(0xFF)
    state.left_w = 277.0
    assert_true(not workbench_layout_load(state, frame))
    assert_equal(state.left_w, Float32(277.0))

    check_crash_copy()
    check_copy_after_play()
    check_retire_without_delete()
    check_locked_copy_is_reported()

    _ = io.audio_table_ptr
    _ = path.as_bytes()[0]
    editor_world_destroy(state, _test_free_pages)
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
