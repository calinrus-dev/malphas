"""No path may lose or silently replace a saved or unsaved scene."""
from std.testing import assert_equal, assert_false, assert_true
from abi.host import FrameState, HostIoTable
from ecs.world import EcsWorld, ecs_world_destroy
from scene.scene_runtime import scene_world_init
from sim_runtime import sim_load_mscene
from vfs.archive import vfs_fnv1a_64_span, vfs_wr_u64_span
from vfs.scene_fmt import (
    MSCENE_FLAG_PREFAB_OVERRIDES, MSCENE_HEADER_BYTES, MsceneOverrideOp, MsceneOverrideTable,
    MscenePrefabOverride, MsceneView, mscene_encode_overrides_span, mscene_load,
    mscene_load_overrides_span, mscene_open_overrides_span, mscene_overrides_required_size, mscene_required_size, mscene_save,
)
from vfs.vfs import MsceneCamera, VFS_OK
from scene_fixtures import (
    WRITE_ATTEMPTS, WRITE_FAILS, disk_counter, disk_io, disk_read, disk_remove_dir, disk_temp_dir, disk_write,
    move_x, name_scene, run, use_project, x_of,
)
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_begin, _trk_end
from workbench.app import editor_world_destroy, editor_world_init
from animation.cues import AnimCue
from animation.curves import WRAP_CLAMP, WRAP_LOOP
from workbench.anim_cues import ANIM_CUE_MAX_PER_SLOT, ANIM_CUE_MAX_SLOTS, anim_cues_tick_with_skin
from workbench.commands import (
    CMD_ANIM_CUE, CMD_CHECKPOINT_RESTORE, CMD_CHECKPOINT_SAVE, CMD_LOAD_SCENE, CMD_NEW_SCENE, CMD_SAVE_SCENE,
    CMD_SRC_AGENT, CMD_SRC_HUMAN, EditorCommand, editor_dispatch_command,
)
from workbench.documents import FILE_OPEN, FILE_SAVE_AS, document_dirty, submit_filename
from workbench.play_session import scene_load_mscene_path, scene_save_mscene_path
from workbench.state import (
    EditorWorldState, editor_overrides_clear, editor_overrides_set, editor_overrides_span,
)
from workbench.workspace_io import workbench_workspace_tick


def check_anim_cues(mut frame: FrameState) raises:
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))

    # Add cues out of order (0.9 before 0.1) via CMD_ANIM_CUE; track must keep sorted order.
    var c0 = EditorCommand.make(CMD_ANIM_CUE, CMD_SRC_HUMAN)
    c0.arg0 = 0; c0.arg1 = 0; c0.f0 = Float32(0.9); c0.f1 = Float32(0); c0.merge_key = 0xAA01
    assert_true(editor_dispatch_command(state, frame, c0, _test_alloc_pages, _test_free_pages).ok)
    var c1 = EditorCommand.make(CMD_ANIM_CUE, CMD_SRC_HUMAN)
    c1.arg0 = 0; c1.arg1 = 0; c1.f0 = Float32(0.1); c1.f1 = Float32(1); c1.merge_key = 0xAA02
    assert_true(editor_dispatch_command(state, frame, c1, _test_alloc_pages, _test_free_pages).ok)
    var c2 = EditorCommand.make(CMD_ANIM_CUE, CMD_SRC_HUMAN)
    c2.arg0 = 0; c2.arg1 = 0; c2.f0 = Float32(1.0); c2.f1 = Float32(2); c2.merge_key = 0xAA03
    assert_true(editor_dispatch_command(state, frame, c2, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.anim_cues.slot_count(0), 3)
    assert_equal(state.anim_cues.get(0, 0).tag_hash, UInt64(0xAA02))
    assert_equal(state.anim_cues.get(0, 1).tag_hash, UInt64(0xAA01))
    assert_equal(state.anim_cues.get(0, 2).tag_hash, UInt64(0xAA03))

    # Reject bad slot, negative time, NaN, and out-of-range removal.
    var bad = EditorCommand.make(CMD_ANIM_CUE, CMD_SRC_HUMAN)
    bad.arg0 = UInt32(ANIM_CUE_MAX_SLOTS); bad.arg1 = 0; bad.f0 = Float32(0.2)
    assert_false(editor_dispatch_command(state, frame, bad, _test_alloc_pages, _test_free_pages).ok)
    bad.arg0 = 0; bad.f0 = Float32(-0.1)
    assert_false(editor_dispatch_command(state, frame, bad, _test_alloc_pages, _test_free_pages).ok)
    bad.f0 = Float32(0.0) / Float32(0.0)
    assert_false(editor_dispatch_command(state, frame, bad, _test_alloc_pages, _test_free_pages).ok)
    bad.arg1 = 0; bad.f0 = Float32(0.2); bad.f1 = Float32(0.0); bad.f3 = Float32(1e20)
    assert_false(editor_dispatch_command(state, frame, bad, _test_alloc_pages, _test_free_pages).ok)
    bad.arg1 = 1; bad.f0 = Float32(1e20)
    assert_false(editor_dispatch_command(state, frame, bad, _test_alloc_pages, _test_free_pages).ok)
    bad.arg1 = 1; bad.f0 = Float32(9.0)
    assert_false(editor_dispatch_command(state, frame, bad, _test_alloc_pages, _test_free_pages).ok)

    # Unattached skin / missing render table must not fire authored cues.
    state.anim_cues.last_fired_count = 0
    state.anim_cues.last_fired_hash = 0
    assert_equal(anim_cues_tick_with_skin(state.anim_cues, state.skin, state.audio, state.ecs, frame, 0.5, True), 0)
    assert_equal(state.anim_cues.last_fired_count, UInt32(0))
    assert_equal(state.anim_cues.last_fired_hash, UInt64(0))

    # Pre-wrap loop crossing from 0.9 to 1.1 over 1.0 s fires 0.9, 1.0, then 0.1 in playback order.
    var fired = Array[AnimCue, 8](fill=AnimCue(0, 0.0, 0, 0, 0.0))
    var n_loop = state.anim_cues.step_slot(0, Float32(0.9), Float32(1.1), Float32(1.0), WRAP_LOOP, Span(fired))
    assert_equal(n_loop, 3)
    assert_equal(fired[0].tag_hash, UInt64(0xAA01))
    assert_equal(fired[1].tag_hash, UInt64(0xAA03))
    assert_equal(fired[2].tag_hash, UInt64(0xAA02))
    assert_equal(state.anim_cues.last_fired_count, UInt32(3))
    assert_equal(state.anim_cues.last_fired_hash, UInt64(0xAA02))

    # Clamped clip fires end cue (1.0) on arrival.
    var n_clamp = state.anim_cues.step_slot(0, Float32(0.85), Float32(1.2), Float32(1.0), WRAP_CLAMP, Span(fired))
    assert_equal(n_clamp, 2)
    assert_equal(fired[0].tag_hash, UInt64(0xAA01))
    assert_equal(fired[1].tag_hash, UInt64(0xAA03))

    # Remove cue 1 (0.9) and verify capacity cap rejection at ANIM_CUE_MAX_PER_SLOT.
    var rm = EditorCommand.make(CMD_ANIM_CUE, CMD_SRC_HUMAN)
    rm.arg0 = 0; rm.arg1 = 1; rm.f0 = Float32(1.0)
    assert_true(editor_dispatch_command(state, frame, rm, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.anim_cues.slot_count(0), 2)
    assert_equal(state.anim_cues.get(0, 1).tag_hash, UInt64(0xAA03))
    for k in range(ANIM_CUE_MAX_PER_SLOT - 2):
        var fill = EditorCommand.make(CMD_ANIM_CUE, CMD_SRC_HUMAN)
        fill.arg0 = 0; fill.arg1 = 0; fill.f0 = Float32(0.01) * Float32(k + 1); fill.merge_key = UInt64(100 + k)
        assert_true(editor_dispatch_command(state, frame, fill, _test_alloc_pages, _test_free_pages).ok)
    var over = EditorCommand.make(CMD_ANIM_CUE, CMD_SRC_HUMAN)
    over.arg0 = 0; over.arg1 = 0; over.f0 = Float32(0.5); over.merge_key = 999
    assert_false(editor_dispatch_command(state, frame, over, _test_alloc_pages, _test_free_pages).ok)

    # Clear slot and destroy; PAL tracker must return to zero net bytes.
    var clr = EditorCommand.make(CMD_ANIM_CUE, CMD_SRC_HUMAN)
    clr.arg0 = 0; clr.arg1 = 2
    assert_true(editor_dispatch_command(state, frame, clr, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.anim_cues.slot_count(0), 0)
    assert_true(state.anim_cues.ptr != 0)
    editor_world_destroy(state, _test_free_pages)
    assert_equal(state.anim_cues.ptr, UInt64(0))
    assert_equal(state.anim_cues.cap, UInt64(0))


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




def check_prefab_overrides_roundtrip(mut frame: FrameState, dir: String) raises:
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    use_project(state, dir)
    name_scene(state, "prefab")
    assert_equal(len(editor_overrides_span(state)), 0)

    # Zero-override save stays byte-identical to legacy .mscene without the override flag.
    var legacy_path = dir + "/prefab_legacy.mscene\0"
    var legacy_ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(legacy_path.as_bytes().unsafe_ptr()))
    assert_equal(scene_save_mscene_path(state, frame, _test_alloc_pages, _test_free_pages, legacy_ptr), VFS_OK)
    var legacy_bytes = disk_read(dir + "/prefab_legacy.mscene")
    var legacy_view = MsceneView.empty()
    assert_equal(mscene_load(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(legacy_bytes.unsafe_ptr())), UInt64(len(legacy_bytes)), legacy_view), VFS_OK)
    assert_equal(legacy_view.header.flags & MSCENE_FLAG_PREFAB_OVERRIDES, UInt32(0))
    _ = legacy_path.as_bytes()[0]

    # Encode a nested prefab override section and retain it across save/load roundtrip.
    var prefab_p = StaticString("prefabs/tower.mscene").as_bytes()
    var target_p = StaticString("root/courtyard/tower_01/lantern").as_bytes()
    var payload = List[UInt8](length=4, fill=0)
    payload[0] = 0x11; payload[1] = 0x22; payload[2] = 0x33; payload[3] = 0x44
    var rec = MscenePrefabOverride.from_paths(
        MsceneOverrideOp.modify,
        Span[UInt8, ImmAnyOrigin](unsafe_ptr=prefab_p.unsafe_ptr().unsafe_origin_cast[ImmAnyOrigin](), length=len(prefab_p)),
        Span[UInt8, ImmAnyOrigin](unsafe_ptr=target_p.unsafe_ptr().unsafe_origin_cast[ImmAnyOrigin](), length=len(target_p)),
        UInt64(0xCAFEBABE12345678),
        Span[UInt8, ImmAnyOrigin](unsafe_ptr=Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(payload.unsafe_ptr())), length=len(payload)),
        field_offset=12,
    )
    var records = List[MscenePrefabOverride[ImmAnyOrigin]]()
    records.append(rec)
    var section = List[UInt8](length=Int(mscene_overrides_required_size(Span(records))), fill=0)
    var encoded_len: UInt64 = 0
    assert_true(mscene_encode_overrides_span(Span(records), Span(section), encoded_len).is_ok())
    var sec_span = Span[UInt8, ImmAnyOrigin](
        unsafe_ptr=Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(section.unsafe_ptr())), length=Int(encoded_len)
    )
    assert_true(editor_overrides_set(state, _test_alloc_pages, _test_free_pages, sec_span))
    move_x(state, frame, 42)
    var p_ok = dir + "/prefab.mscene\0"
    var p_ok_ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(p_ok.as_bytes().unsafe_ptr()))
    assert_equal(scene_save_mscene_path(state, frame, _test_alloc_pages, _test_free_pages, p_ok_ptr), VFS_OK)

    # Clear live buffer, reload from disk, and verify exact override records survive.
    editor_overrides_clear(state)
    assert_equal(len(editor_overrides_span(state)), 0)
    assert_equal(scene_load_mscene_path(state, frame, _test_alloc_pages, _test_free_pages, p_ok_ptr), VFS_OK)
    var saved_bytes = disk_read(dir + "/prefab.mscene")
    var saved_view = MsceneView.empty()
    var saved_span = Span[UInt8, ImmAnyOrigin](
        unsafe_ptr=Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(saved_bytes.unsafe_ptr())), length=len(saved_bytes)
    )
    assert_equal(mscene_load(saved_span.unsafe_ptr(), UInt64(len(saved_bytes)), saved_view), VFS_OK)
    assert_true((saved_view.header.flags & MSCENE_FLAG_PREFAB_OVERRIDES) != 0)
    var loaded_tbl = MsceneOverrideTable(saved_span, 0)
    assert_true(mscene_load_overrides_span(saved_span, saved_view, loaded_tbl).is_ok())
    assert_equal(loaded_tbl.count, UInt32(1))
    var retained_span = editor_overrides_span(state)
    assert_equal(len(retained_span), len(loaded_tbl.section))
    var retained_tbl = MsceneOverrideTable(retained_span, 0)
    assert_true(mscene_open_overrides_span(retained_span, retained_tbl).is_ok())
    var got_idx = retained_tbl.find(rec.target_hash, rec.schema_hash)
    assert_true(Bool(got_idx))
    var got = retained_tbl.at(got_idx.value()).value()
    assert_true(got.op == MsceneOverrideOp.modify)
    assert_equal(got.field_offset, UInt32(12))
    assert_equal(len(got.payload), 4)
    assert_equal(got.payload[3], UInt8(0x44))

    # Corrupt a byte inside MSCNOVR1 and recompute body checksum: loader must reject and keep live scene.
    var bad_bytes = saved_bytes.copy()
    var ovr_start = Int(mscene_required_size(saved_view.header.schema_count, 0))
    bad_bytes[ovr_start + 16] ^= 0xFF
    var bad_body = Span[UInt8, ImmAnyOrigin](
        unsafe_ptr=Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(bad_bytes.unsafe_ptr()) + Int(MSCENE_HEADER_BYTES)),
        length=len(bad_bytes) - Int(MSCENE_HEADER_BYTES),
    )
    _ = vfs_wr_u64_span(Span(bad_bytes), 88, vfs_fnv1a_64_span(bad_body))
    disk_write(dir + "/prefab_bad.mscene", bad_bytes)
    var prev_x = x_of(state)
    var prev_ovr_len = len(editor_overrides_span(state))
    var p_bad = dir + "/prefab_bad.mscene\0"
    var p_bad_ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(p_bad.as_bytes().unsafe_ptr()))
    assert_true(scene_load_mscene_path(state, frame, _test_alloc_pages, _test_free_pages, p_bad_ptr) != VFS_OK)
    assert_equal(x_of(state), prev_x)
    assert_equal(len(editor_overrides_span(state)), prev_ovr_len)

    # New scene clears retained overrides cleanly, and destroy frees the PAL buffer.
    assert_true(run(state, frame, CMD_SAVE_SCENE))
    assert_true(run(state, frame, CMD_NEW_SCENE))
    assert_equal(len(editor_overrides_span(state)), 0)
    _ = p_ok.as_bytes()[0]
    _ = p_bad.as_bytes()[0]
    editor_world_destroy(state, _test_free_pages)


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
    try: check_prefab_overrides_roundtrip(frame, dir)
    except e: failed += "\n  prefab overrides: " + String(e)
    try: check_anim_cues(frame)
    except e: failed += "\n  anim cues: " + String(e)
    if failed:
        raise Error("Scene safety failures:" + failed)

    _ = io.audio_table_ptr
    editor_world_destroy(state, _test_free_pages)
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
    disk_remove_dir(dir, [
        "hall.mscene", "yard.mscene", "bad.mscene", "hall.mscene.recovery", "yard.mscene.recovery",
        "+untitled.mscene.recovery", "prefab_legacy.mscene", "prefab.mscene", "prefab_bad.mscene",
    ])
