"""No path may lose or silently replace a saved or unsaved scene."""
from std.testing import assert_equal, assert_false, assert_true
from abi.host import FrameState, HostIoTable
from ecs.world import EcsWorld, ecs_world_destroy
from scene.scene_runtime import scene_world_init
from sim_runtime import sim_load_mscene
from vfs.scene_fmt import MsceneView, mscene_load, mscene_save
from vfs.vfs import MsceneCamera, VFS_OK
from scene_fixtures import (
    WRITE_ATTEMPTS, WRITE_FAILS, disk_counter, disk_io, disk_read, disk_remove_dir, disk_temp_dir, disk_write,
    move_x, name_scene, run, use_project, x_of,
)
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from workbench.app import editor_world_destroy, editor_world_init
from workbench.commands import (
    CMD_CHECKPOINT_RESTORE, CMD_CHECKPOINT_SAVE, CMD_LOAD_SCENE, CMD_NEW_SCENE, CMD_SAVE_SCENE,
    CMD_SRC_AGENT, CMD_SRC_HUMAN, EditorCommand, editor_dispatch_command,
)
from workbench.documents import FILE_OPEN, FILE_SAVE_AS, document_dirty, submit_filename
from workbench.state import EditorWorldState
from workbench.workspace_io import workbench_workspace_tick


def ticks(mut state: EditorWorldState, mut frame: FrameState, count: Int):
    for _ in range(count):
        frame.time_seconds += frame.dt_seconds
        workbench_workspace_tick(state, frame, _test_alloc_pages, _test_free_pages)


def submit(mut state: EditorWorldState, mut frame: FrameState, mode: UInt8, name: String) -> Bool:
    var bytes = name.as_bytes()
    state.file_mode = mode
    for i in range(len(bytes)):
        state.cmd_palette_buf[i] = bytes[i]
    state.cmd_palette_len = Int32(len(bytes))
    return submit_filename(state, frame, _test_alloc_pages, _test_free_pages)


def check_load_guard(mut state: EditorWorldState, mut frame: FrameState, dir: String) raises:
    name_scene(state, "yard")
    assert_true(run(state, frame, CMD_SAVE_SCENE))
    name_scene(state, "hall")
    assert_true(submit(state, frame, FILE_SAVE_AS, "hall") or submit_filename(state, frame, _test_alloc_pages, _test_free_pages))
    move_x(state, frame, 99)
    assert_false(run(state, frame, CMD_LOAD_SCENE))
    assert_false(run(state, frame, CMD_LOAD_SCENE, CMD_SRC_AGENT))
    assert_false(submit(state, frame, FILE_OPEN, "yard"))
    assert_equal(x_of(state), Float32(99))
    assert_true(document_dirty(state))
    assert_true(run(state, frame, CMD_SAVE_SCENE))
    assert_true(submit(state, frame, FILE_OPEN, "yard"))


def check_external_edit(mut state: EditorWorldState, mut frame: FrameState, dir: String) raises:
    var other = disk_read(dir + "/yard.mscene")
    name_scene(state, "hall")
    assert_true(run(state, frame, CMD_LOAD_SCENE))
    move_x(state, frame, 5)
    assert_true(run(state, frame, CMD_SAVE_SCENE))
    disk_write(dir + "/hall.mscene", other)
    move_x(state, frame, 6)
    assert_false(run(state, frame, CMD_SAVE_SCENE))
    assert_false(run(state, frame, CMD_SAVE_SCENE, CMD_SRC_AGENT))
    assert_true(disk_read(dir + "/hall.mscene") == other)
    assert_true(document_dirty(state))
    # Confirming the name in Save as is the explicit way to replace it.
    assert_false(submit(state, frame, FILE_SAVE_AS, "hall"))
    assert_true(submit_filename(state, frame, _test_alloc_pages, _test_free_pages))
    assert_false(disk_read(dir + "/hall.mscene") == other)
    # A scene bound to a name but never read from that file must not replace it.
    var fresh = EditorWorldState()
    assert_equal(editor_world_init(fresh, _test_alloc_pages, _test_free_pages), Int32(0))
    use_project(fresh, dir)
    name_scene(fresh, "yard")
    assert_false(run(fresh, frame, CMD_SAVE_SCENE))
    assert_true(disk_read(dir + "/yard.mscene") == other)
    editor_world_destroy(fresh, _test_free_pages)


def check_checkpoint_scope(mut state: EditorWorldState, mut frame: FrameState) raises:
    move_x(state, frame, 7)
    assert_true(run(state, frame, CMD_SAVE_SCENE))
    assert_true(run(state, frame, CMD_CHECKPOINT_SAVE))
    var named = state.checkpoints.slots[1].id
    assert_true(run(state, frame, CMD_NEW_SCENE))
    var alive = state.ecs.alive_entity_count
    for src in [CMD_SRC_HUMAN, CMD_SRC_AGENT]:
        var restore = EditorCommand.make(CMD_CHECKPOINT_RESTORE, src)
        restore.arg0 = named
        assert_false(editor_dispatch_command(state, frame, restore, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.ecs.alive_entity_count, alive)


def check_recovery_writes(mut state: EditorWorldState, mut frame: FrameState, dir: String) raises:
    name_scene(state, "hall")
    state.document.untitled = False
    assert_true(run(state, frame, CMD_LOAD_SCENE))
    var entries = state.undo.count
    move_x(state, frame, 13, 77)
    state.status_len = 0
    ticks(state, frame, 130)
    var status = String("")
    for i in range(Int(state.status_len)):
        status += chr(Int(state.status_buf[i]))
    assert_false(status == "Scene saved")
    assert_true(document_dirty(state))
    move_x(state, frame, 14, 77)
    assert_equal(state.undo.count, entries + 1)

    move_x(state, frame, 15)
    disk_counter(WRITE_FAILS)[] = 1
    ticks(state, frame, 400)
    disk_counter(WRITE_ATTEMPTS)[] = 0
    ticks(state, frame, 60)  # 15 s
    assert_true(disk_counter(WRITE_ATTEMPTS)[] <= 4)
    disk_counter(WRITE_FAILS)[] = 0


def check_player_rejects_scene(mut state: EditorWorldState, mut frame: FrameState, dir: String, io: HostIoTable) raises:
    var file = disk_read(dir + "/yard.mscene")
    var view = MsceneView.empty()
    var base = Int(file.unsafe_ptr())
    assert_equal(mscene_load(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=base), UInt64(len(file)), view), VFS_OK)
    var snapshot = List[UInt8]()
    for i in range(Int(view.payload_size)):
        snapshot.append(file[Int(view.payload_ptr) - base + i])
    snapshot[8] = 0x7F  # Unsupported snapshot version inside a valid container.
    var out = List[UInt8](length=len(snapshot) + 4096, fill=0)
    var written = UInt64(0)
    assert_equal(mscene_save(
        view.header.camera, 0, 0, None, 0, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(snapshot.unsafe_ptr())),
        UInt64(len(snapshot)), Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(out.unsafe_ptr())),
        UInt64(len(out)), written,
    ), VFS_OK)
    out.shrink(Int(written))
    disk_write(dir + "/bad.mscene", out)

    var world = EcsWorld.empty()
    assert_equal(scene_world_init(world, _test_alloc_pages, 1, 4096, _test_free_pages), Int32(0))
    var before = world.alive_entity_count
    var cam = MsceneCamera.default()
    var flags = UInt32(0)
    var snap_ptr = UInt64(0)
    var snap_cap = UInt64(0)
    var snap_len = UInt64(0)
    var table = io
    var path = dir + "/bad.mscene\0"
    var rc = sim_load_mscene(
        world, UInt64(Int(Pointer(to=table))), Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(path.as_bytes().unsafe_ptr())),
        _test_alloc_pages, _test_free_pages, cam, flags, snap_ptr, snap_cap, snap_len,
    )
    assert_true(rc != VFS_OK)
    assert_equal(world.alive_entity_count, before)
    _ = path.as_bytes()[0]
    _ = table.audio_table_ptr
    ecs_world_destroy(world, _test_free_pages)


def main() raises:
    var tracker = _trk_begin()
    var dir = disk_temp_dir()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    use_project(state, dir)
    var io = disk_io()
    var frame = _make_empty_frame()
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    frame.dt_seconds = 0.25

    var failed = String("")
    try: check_load_guard(state, frame, dir)
    except e: failed += "\n  load guard: " + String(e)
    state.file_mode = 0
    try: check_external_edit(state, frame, dir)
    except e: failed += "\n  external edit: " + String(e)
    state.file_mode = 0
    try: check_checkpoint_scope(state, frame)
    except e: failed += "\n  checkpoint scope: " + String(e)
    try: check_recovery_writes(state, frame, dir)
    except e: failed += "\n  recovery writes: " + String(e)
    try: check_player_rejects_scene(state, frame, dir, io)
    except e: failed += "\n  player: " + String(e)
    if failed:
        raise Error("Scene safety failures:" + failed)

    _ = io.audio_table_ptr
    editor_world_destroy(state, _test_free_pages)
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
    disk_remove_dir(dir, [
        "hall.mscene", "yard.mscene", "bad.mscene", "hall.mscene.recovery", "yard.mscene.recovery",
        "+untitled.mscene.recovery",
    ])
