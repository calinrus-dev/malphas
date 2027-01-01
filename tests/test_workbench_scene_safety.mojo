"""No path may lose or silently replace a saved or unsaved scene."""
from std.memory import OpaquePointer
from std.testing import assert_equal, assert_false, assert_true
from abi.host import FrameState, HostIoTable
from ecs import Entity, World
from ecs.world_memory import free_pages
from scene.scene_animation import SCENE_CUE_CAPACITY, AnimBlend, AnimCues, MorphWeights
from scene.scene_components import SceneAnimator, rhi_lookup_scene_comp_ids
from scene.scene_runtime import scene_world_init
from sim_runtime import LogText, sim_load_mscene, sim_world_destroy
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
from test_skin_runtime import STATE_BYTES, _make_frame, _make_mock_state, _test_free
from workbench.app import editor_world_destroy, editor_world_init
from animation.cues import AnimCue
from anim_runtime.skin_cues import skin_cue_track
from anim_runtime.skin_runtime import skin_runtime_release, skin_runtime_sync
from workbench.commands import (
    CMD_ANIM_CUE, CMD_ATTACH_SCENE_COMP, CMD_CHECKPOINT_RESTORE, CMD_CHECKPOINT_SAVE, CMD_ERR_FAILED, CMD_ERR_INVALID_ENTITY,
    CMD_ERR_NONE, CMD_ERR_NON_FINITE, CMD_LOAD_SCENE, CMD_NEW_SCENE, CMD_REDO, CMD_REMOVE_COMPONENT, CMD_SAVE_SCENE, CMD_SET_ANIM, CMD_SET_FIELD_F32,
    CMD_SRC_AGENT, CMD_SRC_HUMAN, CMD_UNDO, EditorCommand, editor_dispatch_command,
)
from workbench.documents import FILE_OPEN, FILE_SAVE_AS, document_dirty, submit_filename
from workbench.play_session import scene_load_mscene_path, scene_save_mscene_path
from workbench.state import EditorWorldState, editor_overrides_clear, editor_overrides_span
from workbench.workspace_io import workbench_workspace_tick


def animate(
    mut state: EditorWorldState, mut frame: FrameState, kind: UInt16, action: UInt32, value: Float32, other: Float32 = 0.0,
    tag: UInt64 = 0, speed: Float32 = 0.0, payload: Float32 = 0.0, slot: UInt32 = 0, scope: Float32 = 0.0,
) -> UInt32:
    """Sends a cue command (time or index, kind, tag, `payload_f32`, `payload_u32` and clip) or a `CMD_SET_ANIM`."""
    var cmd = EditorCommand.make(kind, CMD_SRC_HUMAN)
    cmd.arg0 = slot; cmd.arg1 = action
    cmd.f0 = value; cmd.f1 = other; cmd.f2 = speed; cmd.f3 = payload; cmd.f4 = scope
    cmd.merge_key = tag
    return editor_dispatch_command(state, frame, cmd, _test_alloc_pages, _test_free_pages).err_code


def cue_tags(world: World, owner: UInt64) -> String:
    var places = Array[AnimCue, SCENE_CUE_CAPACITY](fill=AnimCue(0, 0.0, 0, 0, 0.0))
    var track = skin_cue_track(world, owner, Span(places))
    var tags = String("")
    for i in range(track.count):
        tags += String(track.storage[i].tag_hash) + " "
    return tags


def cue_scopes(world: World, owner: UInt64) raises -> String:
    var cues = world.get[AnimCues](Entity.from_raw(owner)).value().copy()
    var scopes = String("")
    for i in range(Int(cues.count)): scopes += String(cues.clip[i]) + " "
    return scopes


def assert_saved_animation(world: World, owner: UInt64, scoped: Bool = True) raises:
    """The 32 cues, two weights and the clips of a blend space and a layer that `check_anim_cues` authors. Without `scoped`,
    as v0.4.0 saved them, every cue is for every clip."""
    var cues = world.get[AnimCues](Entity.from_raw(owner)).value().copy()
    assert_equal(cues.count, UInt32(SCENE_CUE_CAPACITY))
    for i in range(SCENE_CUE_CAPACITY):
        var n = SCENE_CUE_CAPACITY - i  # Added from the last to the first
        assert_equal((cues.tag_hash[i], cues.time_s[i]), (UInt64(100 + n), Float32(i) * 0.25))
        assert_equal((cues.kind[i], cues.payload_u32[i], cues.payload_f32[i]), (UInt32(n % 4), UInt32(n), Float32(n) * 0.5))
        assert_equal(cues.clip[i], UInt32(n % 3) if scoped else UInt32(0))
    var weights = world.get[MorphWeights](Entity.from_raw(owner)).value()
    assert_equal((weights.w0, weights.w1), (Float32(0.75), Float32(2.0)))
    assert_equal(world.get[AnimBlend](Entity.from_raw(owner)).value().clip1, UInt32(1))
    assert_equal(world.get[SceneAnimator](Entity.from_raw(owner)).value().layer_clip, UInt32(1))


def write_field(mut state: EditorWorldState, mut frame: FrameState, cid: Int, field: UInt32, value: Float32) -> Bool:
    var cmd = EditorCommand.make(CMD_SET_FIELD_F32)
    cmd.arg0 = UInt32(cid); cmd.arg1 = field; cmd.f0 = value
    return editor_dispatch_command(state, frame, cmd, _test_alloc_pages, _test_free_pages).ok


def check_anim_cues(dir: String) raises:
    var mock = _make_mock_state()
    var tbl = 0
    var addr = 0
    _ = _make_frame(mock, tbl, addr)
    var io = disk_io()
    io.render_table_ptr = UInt64(tbl)
    var frame = _make_empty_frame()
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    use_project(state, dir)
    name_scene(state, "cues")
    assert_equal(skin_runtime_sync(state.skin, frame, _test_alloc_pages, _test_free_pages), 1)
    assert_true(run(state, frame, CMD_SAVE_SCENE))
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 0, 0.1), CMD_ERR_INVALID_ENTITY)
    assert_equal(animate(state, frame, CMD_SET_ANIM, 3, 0.0, 0.5), CMD_ERR_INVALID_ENTITY)
    assert_false(document_dirty(state))

    var owner = state.selected_entity_id
    var attach = EditorCommand.make(CMD_ATTACH_SCENE_COMP)
    for kind in [UInt32(10), UInt32(11)]:  # A blend space and a ragdoll bone need an animation.
        attach.arg0 = kind
        assert_false(editor_dispatch_command(state, frame, attach, _test_alloc_pages, _test_free_pages).ok)
    attach.arg0 = 5
    assert_true(editor_dispatch_command(state, frame, attach, _test_alloc_pages, _test_free_pages).ok)
    assert_true(run(state, frame, CMD_SAVE_SCENE))
    assert_false(document_dirty(state))
    # Added out of order. The last two share a tag and are still two steps of Undo.
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 0, 0.9, tag=1), CMD_ERR_NONE)
    assert_true(document_dirty(state))
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 0, 0.1, tag=2, scope=1.0), CMD_ERR_NONE)
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 0, 1.0, tag=2, scope=2.0), CMD_ERR_NONE)
    assert_equal((cue_tags(state.ecs, owner), cue_scopes(state.ecs, owner)), (String("2 1 2 "), String("1 0 2 ")))
    var left: List[String] = ["2 1 ", "1 ", ""]
    for tags in left:
        assert_true(run(state, frame, CMD_UNDO))
        assert_equal(cue_tags(state.ecs, owner), tags)
    assert_false(document_dirty(state))
    for _ in range(3):
        assert_true(run(state, frame, CMD_REDO))
    assert_equal(cue_scopes(state.ecs, owner), "1 0 2 ")

    # A bad slot, time, payload, clip or index changes nothing.
    var nan = Float32(0.0) / Float32(0.0)
    var serial = state.undo.serial
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 0, 0.2, slot=16), CMD_ERR_FAILED)
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 0, -0.1), CMD_ERR_FAILED)
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 0, nan), CMD_ERR_NON_FINITE)
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 0, 0.2, payload=1e20), CMD_ERR_NON_FINITE)
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 0, 0.2, scope=nan), CMD_ERR_NON_FINITE)
    for scope in [Float32(-1.0), Float32(3.0)]:  # The skin has two clips.
        assert_equal(animate(state, frame, CMD_ANIM_CUE, 0, 0.2, scope=scope), CMD_ERR_FAILED)
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 1, 1e20), CMD_ERR_NON_FINITE)
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 1, 3.0), CMD_ERR_FAILED)
    for index in [Float32(-1.0), Float32(2.0)]:  # The skin has two morph targets.
        assert_equal(animate(state, frame, CMD_SET_ANIM, 3, index, 0.5), CMD_ERR_FAILED)
    for clip in [Float32(2.0), Float32(99.0)]:  # And two clips for a layer.
        assert_equal(animate(state, frame, CMD_SET_ANIM, 5, clip, 0.5), CMD_ERR_FAILED)
    assert_equal(state.undo.serial, serial)
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 1, 1.0), CMD_ERR_NONE)
    assert_equal((cue_tags(state.ecs, owner), cue_scopes(state.ecs, owner)), (String("2 2 "), String("1 2 ")))
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 2, 0.0), CMD_ERR_NONE)
    assert_false(state.ecs.has[AnimCues](Entity.from_raw(owner)))
    serial = state.undo.serial
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 2, 0.0), CMD_ERR_NONE)
    assert_equal(state.undo.serial, serial)

    for n in range(1, SCENE_CUE_CAPACITY + 1):
        assert_equal(animate(
            state, frame, CMD_ANIM_CUE, 0, Float32(SCENE_CUE_CAPACITY - n) * 0.25, Float32(n % 4), UInt64(100 + n),
            Float32(n) * 0.5, Float32(n), scope=Float32(n % 3),
        ), CMD_ERR_NONE)
    assert_equal(animate(state, frame, CMD_ANIM_CUE, 0, 0.5), CMD_ERR_FAILED)
    assert_equal(animate(state, frame, CMD_SET_ANIM, 3, 0.0, 0.75), CMD_ERR_NONE)
    assert_equal(animate(state, frame, CMD_SET_ANIM, 3, 1.0, 5.0), CMD_ERR_NONE)
    assert_equal(animate(state, frame, CMD_SET_ANIM, 5, 0.0, 0.5), CMD_ERR_NONE)
    attach.arg0 = 10
    assert_true(editor_dispatch_command(state, frame, attach, _test_alloc_pages, _test_free_pages).ok)
    var ids = rhi_lookup_scene_comp_ids(state.ecs)
    assert_true(write_field(state, frame, ids.blend_cid, 6, 1.0))  # clip1
    assert_false(write_field(state, frame, ids.blend_cid, 6, 1.5))
    assert_true(run(state, frame, CMD_UNDO))
    assert_equal(state.ecs.get[AnimBlend](Entity.from_raw(owner)).value().clip1, UInt32(0))
    assert_true(run(state, frame, CMD_REDO))
    assert_true(write_field(state, frame, ids.animator_cid, 6, 1.0))  # layer_clip
    assert_false(write_field(state, frame, ids.animator_cid, 1, 1.0))  # clip_index
    serial = state.undo.serial
    for value in [Float32(-1.0), nan]:
        assert_false(write_field(state, frame, ids.blend_cid, 6, value))
        assert_false(write_field(state, frame, ids.animator_cid, 6, value))
    assert_equal(state.undo.serial, serial)
    assert_saved_animation(state.ecs, owner)
    assert_true(run(state, frame, CMD_SAVE_SCENE))

    var path = dir + "/cues.mscene\0"
    var path_ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(path.as_bytes().unsafe_ptr()))
    var other = EditorWorldState()
    assert_equal(editor_world_init(other, _test_alloc_pages, _test_free_pages), Int32(0))
    assert_equal(scene_load_mscene_path(other, frame, _test_alloc_pages, _test_free_pages, path_ptr), VFS_OK)
    assert_saved_animation(other.ecs, owner)
    editor_world_destroy(other, _test_free_pages)
    var world = World.empty()
    var cam = MsceneCamera.default()
    var flags = UInt32(0); var snap = UInt64(0); var cap = UInt64(0); var size = UInt64(0)
    var note = LogText(); var cubes = False
    assert_equal(sim_load_mscene(
        world, frame.io_table_ptr, path_ptr, _test_alloc_pages, _test_free_pages, cam, flags, snap, cap, size, note, cubes,
    ), VFS_OK)
    assert_saved_animation(world, owner)
    sim_world_destroy(world, _test_free_pages)
    free_pages(_test_free_pages, snap, cap)
    _ = path.as_bytes()[0]

    var remove = EditorCommand.make(CMD_REMOVE_COMPONENT)
    remove.entity_id = owner
    var bare = Entity.from_raw(owner)
    remove.arg0 = UInt32(ids.blend_cid)
    assert_true(editor_dispatch_command(state, frame, remove, _test_alloc_pages, _test_free_pages).ok)
    assert_true(state.ecs.has[SceneAnimator](bare) and not state.ecs.has[AnimBlend](bare))
    assert_true(run(state, frame, CMD_UNDO))
    assert_saved_animation(state.ecs, owner)
    remove.arg0 = UInt32(ids.animator_cid)
    assert_true(editor_dispatch_command(state, frame, remove, _test_alloc_pages, _test_free_pages).ok)
    assert_false(state.ecs.has[AnimCues](bare) or state.ecs.has[MorphWeights](bare) or state.ecs.has[AnimBlend](bare))
    assert_true(run(state, frame, CMD_UNDO))
    assert_saved_animation(state.ecs, owner)

    # A file can hold any count, order and values.
    var damaged = AnimCues()
    damaged.count = 0xFFFFFFFF
    var times: Array[Float32, 5] = [0.8, 0.2, 0.4, -1.0, Float32(1.0) / Float32(0.0)]
    for i in range(SCENE_CUE_CAPACITY):
        damaged.tag_hash[i] = UInt64(i + 1)
        damaged.time_s[i] = times[i] if i < 5 else nan
    damaged.payload_f32[1] = times[4]
    assert_true(state.ecs.insert(Entity.from_raw(owner), damaged))
    assert_equal(cue_tags(state.ecs, owner), "3 1 ")

    skin_runtime_release(state.skin, frame, _test_free_pages)
    editor_world_destroy(state, _test_free_pages)
    _ = io.audio_table_ptr
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=tbl), 64)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=addr), 32)
    _test_free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=mock), UInt64(STATE_BYTES))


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
    var alive = state.ecs.entity_count()
    for src in [CMD_SRC_HUMAN, CMD_SRC_AGENT]:
        var restore = EditorCommand.make(CMD_CHECKPOINT_RESTORE, src)
        restore.arg0 = named
        assert_false(editor_dispatch_command(state, frame, restore, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.ecs.entity_count(), alive)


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

    var world = World.empty()
    assert_equal(scene_world_init(world, _test_alloc_pages, 1, 4096, _test_free_pages), Int32(0))
    var before = world.entity_count()
    var cam = MsceneCamera.default()
    var flags = UInt32(0)
    var snap_ptr = UInt64(0)
    var snap_cap = UInt64(0)
    var snap_len = UInt64(0)
    var note = LogText(); var cubes = False
    var table = io
    var path = dir + "/bad.mscene\0"
    var rc = sim_load_mscene(
        world, UInt64(Int(Pointer(to=table))), Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(path.as_bytes().unsafe_ptr())),
        _test_alloc_pages, _test_free_pages, cam, flags, snap_ptr, snap_cap, snap_len, note, cubes,
    )
    assert_true(rc != VFS_OK)
    assert_equal(world.entity_count(), before)
    _ = path.as_bytes()[0]
    _ = table.audio_table_ptr
    world^.destroy()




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
    var rec = MscenePrefabOverride[ImmAnyOrigin](
        MsceneOverrideOp.modify, UInt32(12), vfs_fnv1a_64_span(prefab_p), vfs_fnv1a_64_span(target_p), UInt64(0xCAFEBABE12345678),
        Span[UInt8, ImmAnyOrigin](unsafe_ptr=prefab_p.unsafe_ptr().unsafe_origin_cast[ImmAnyOrigin](), length=len(prefab_p)),
        Span[UInt8, ImmAnyOrigin](unsafe_ptr=target_p.unsafe_ptr().unsafe_origin_cast[ImmAnyOrigin](), length=len(target_p)),
        Span[UInt8, ImmAnyOrigin](unsafe_ptr=Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(payload.unsafe_ptr())), length=len(payload)),
    )
    var records = List[MscenePrefabOverride[ImmAnyOrigin]]()
    records.append(rec)
    var section = List[UInt8](length=Int(mscene_overrides_required_size(Span(records))), fill=0)
    var encoded_len: UInt64 = 0
    assert_true(mscene_encode_overrides_span(Span(records), Span(section), encoded_len).is_ok())
    var sec_span = Span[UInt8, ImmAnyOrigin](
        unsafe_ptr=Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(section.unsafe_ptr())), length=Int(encoded_len)
    )
    assert_true(state.prefab_overrides.set(_test_alloc_pages, _test_free_pages, sec_span))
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
    try: check_anim_cues(dir)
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
        "cues.mscene", "cues.mscene.recovery",
    ])
