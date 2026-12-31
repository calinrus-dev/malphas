"""Exercise real Workbench input, history and the in-memory scene archive."""
from std.memory import OpaquePointer

from std.utils import StaticTuple
from std.testing import assert_almost_equal, assert_equal, assert_true
from abi.host import (
    EVENT_KEY, EVENT_TEXT_CHAR, KEY_ENTER, MOD_SHIFT, FRAME_FLAG_SCENE_WRITTEN,
    EVENT_POINTER_BTN, MOUSE_LEFT, MOUSE_RELEASE_BIT,
    KEY_ESC, MOD_CTRL, VK_CAP_REBAR, FrameState,
    HostIoTable, InputEvent, VkCaps,
)
from ecs import World
from ecs.archetype import DEFAULT_MAX_ENTITIES, INVALID_ENTITY, make_entity_id
from ecs.slab import COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD, COMP_DATA, COMP_HIERARCHY
from ecs.world import ecs_get_telemetry, ecs_set_local_pos
from scene.gpu_slots import _gpu_slots, scene_gpu_slot_count, world_from_hook
from scene.scene_components import PRIM_EMPTY_GROUP, PRIM_PLANE, PRIM_CUBE, PRIM_SPHERE, PRIM_CAMERA, PRIM_SPOT_LIGHT, rhi_lookup_scene_comp_ids, rhi_register_scene_components
from scene.scene_refs import ecs_get_authored_mesh
from scene.scene_runtime import scene_step_simulation, scene_world_init
from scene.scene_state import scene_root, scene_set_root, scene_state_get, scene_state_set
from sim_runtime import LogText, sim_load_mscene
from vfs.vfs import VFS_ERR_CORRUPT, MsceneCamera
from workbench.play_session import scene_load_default, scene_load_mscene_path, scene_save_mscene_path
from workbench.hierarchy_move import tree_parent, can_reparent
from workbench.inspector import inspector_read_field_f32
from test_core import (
    _buf_contains, _make_empty_frame, _mock_read_file, _mock_write_file, _test_alloc_pages,
    _test_free_pages, _trk_begin, _trk_end, _trk_addr,
)
from ui.ui import UIPrimitive, UI_KIND_GLYPH_MTSDF, UiRect, ui_begin_frame, ui_end_frame
from workbench.ai_bridge import ai_execute_tool_json
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import (
    CMD_SET_TRANSFORM, CMD_SET_SIRIUS_GI, CMD_FLAG_HAS_X, CMD_UNDO, CMD_REDO, CMD_SRC_HUMAN,
    CMD_SPAWN_CHILD, CMD_SPAWN_PRIMITIVE, CMD_TOGGLE_DATA, CMD_SET_CAMERA, CMD_FLAG_HAS_Z, CMD_SET_FIELD_F32,
    CMD_NEW_SCENE, CMD_PLAY_TOGGLE, CMD_PLAY_STOP, CMD_GROUP, CMD_SPAWN, CMD_FLAG_HAS_Y,
    CMD_DELETE, CMD_LOAD_SCENE, CMD_SAVE_SCENE, CMD_SRC_AGENT, EditorCommand, editor_dispatch_command,
)
from workbench.documents import (
    document_can_close, document_dirty, draw_document_name, valid_scene_name, FILE_CONFIRM,
    FILE_SAVE_AS, FILE_OPEN, FILE_PROJECT, begin_file_dialog, submit_filename,
)
from abi.host import FRAME_FLAG_PROJECT
from workbench.project_systems import ProjectIo, SystemsTick, play_frame, sync_project
from workbench.project import ProjectSpec, parse_project
from workbench.project_updates import (
    ProjectUpdateIo, PROJECT_UPDATES_FLAG, UPDATE_CHECK, UPDATE_APPLY, request_update, sync_updates,
)
from workbench.play_session import document_path, scene_path
from workbench.undo import (
    stage_snapshot, undo_apply_redo, undo_apply_undo, undo_can_redo, undo_destroy, undo_held_bytes, undo_push,
)
from ecs.world import (
    ecs_get_typed, ecs_register_component, ecs_set_typed, ecs_spawn_archetype, ecs_spawn_dynamic_archetype_256, ecs_world_snapshot_save,
)
from sim_runtime.project_runtime import SIM_MAX_SNAP_BYTES
from workbench.state import CheckpointBank, UNDO_MAX_HELD_BYTES, UndoStack
from workbench.undo import checkpoint_save_pre_agent, checkpoint_restore_slot, checkpoint_bank_destroy
from workbench.state import EDITOR_MODE_EDIT, EDITOR_MODE_PLAY, EDITOR_MODE_PAUSED, EditorWorldState


def check_checkpoint_capacity() raises:
    # Rows of 1,104 bytes take a full world past the 64 MiB of a snapshot.
    var world = World.empty()
    assert_equal(scene_world_init(world, _test_alloc_pages, 0, DEFAULT_MAX_ENTITIES, _test_free_pages), Int32(0))
    var bank = CheckpointBank()
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_VELOCITY | COMP_DATA
    assert_equal(ecs_register_component(world.raw_mut(), _test_alloc_pages, 0xAA01, 1056, 16), 64)
    var first = ecs_spawn_dynamic_archetype_256(world.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 1)
    assert_true(first != INVALID_ENTITY)
    ecs_set_local_pos(world.raw_mut(), first, -7, 0, 0)
    assert_true(checkpoint_save_pre_agent(bank, world, first, 3, 0, _test_alloc_pages, _test_free_pages) != 0)
    var saved = bank.slots[0]
    for _ in range(33000):
        _ = ecs_spawn_dynamic_archetype_256(world.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 1)
    # A step of this world takes a buffer of 64 MiB, so the history holds eight.
    var history = UndoStack()
    for _ in range(10):
        assert_true(undo_push(history, world, first, _test_alloc_pages, _test_free_pages))
        assert_true(undo_held_bytes(history) <= UNDO_MAX_HELD_BYTES)
    assert_equal((history.count, history.cursor), (Int32(8), Int32(7)))
    undo_destroy(history, _test_free_pages)
    for _ in range(65535 - 33001):
        _ = ecs_spawn_dynamic_archetype_256(world.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 1)
    assert_equal(world.entity_count(), 65535)
    var probe = _test_alloc_pages(SIM_MAX_SNAP_BYTES * 2, 64).value()
    var size = ecs_world_snapshot_save(world.raw(), UInt64(Int(probe)), SIM_MAX_SNAP_BYTES * 2, True)
    _test_free_pages(probe, SIM_MAX_SNAP_BYTES * 2)
    assert_true(size > SIM_MAX_SNAP_BYTES)
    assert_equal(checkpoint_save_pre_agent(bank, world, first, 1, 1, _test_alloc_pages, _test_free_pages), UInt32(0))
    assert_equal(bank.slots[0].id, saved.id)
    assert_equal(bank.slots[0].buf_ptr, saved.buf_ptr)
    var selected = INVALID_ENTITY
    var mode: UInt32 = 0
    assert_true(checkpoint_restore_slot(bank, 0, world, selected, mode, _test_alloc_pages, _test_free_pages))
    assert_equal(world.entity_count(), 1)
    assert_equal(selected, first)
    assert_equal(mode, UInt32(3))
    assert_equal(ecs_get_telemetry(world.raw(), first).local_x, Float32(-7))
    checkpoint_bank_destroy(bank, _test_free_pages)


# The test tracker reserves 256 KiB for the mock file. Split it into two named banks.
def bank(name: UInt8) -> Int:
    return _trk_addr() + 64 + (131072 if name == 66 else 0)

def save_mem(
    path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin],
    size: UInt64, flags: UInt32,
) abi("C") -> Int32:
    if path[] == 0 and size == 0 and flags == 1:
        return 1
    if (path[] != 65 and path[] != 66) or size > 131064:
        return -1
    var b = bank(path[])
    if flags == 1 and Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=b)[] != 0:
        return -9
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=b)[] = size
    var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(data))
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=b+8)
    for i in range(Int(size)):
        dst[unsafe_offset=i] = src[unsafe_offset=i]
    return 0

def legacy_save_mem(
    path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin],
    size: UInt64, flags: UInt32,
) abi("C") -> Int32:
    # Old hosts replace any valid destination and ignore the flags.
    _ = flags
    return save_mem(path, data, size, 0)


def read_mem(
    path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[MutUntrackedOrigin],
    cap: UInt64, n: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    var b = bank(path[])
    var size = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=b)[]
    if (path[] != 65 and path[] != 66) or size == 0:
        return -1
    n[] = size
    if size > cap:
        return -2
    var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=b+8)
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(data))
    for i in range(Int(size)):
        dst[unsafe_offset=i] = src[unsafe_offset=i]
    return 0

def command(mut s: EditorWorldState, mut f: FrameState, kind: UInt16, x: Float32 = 0) -> Bool:
    var c = EditorCommand.make(kind, CMD_SRC_HUMAN)
    if kind == CMD_SET_TRANSFORM:
        c.entity_id = scene_root(s.ecs)
        c.flags = CMD_FLAG_HAS_X
        c.f0 = x
    if kind == CMD_SET_SIRIUS_GI:
        c.arg0 = 1 if f.sirius_guiding_enabled == 0 else 0
    return editor_dispatch_command(s, f, c, _test_alloc_pages, _test_free_pages).ok

def file(mut s: EditorWorldState, mut f: FrameState, kind: UInt8, name: UInt8) raises:
    begin_file_dialog(s, kind)
    s.cmd_palette_buf[0] = name
    s.cmd_palette_len = 1
    if kind == FILE_SAVE_AS:
        assert_true(not submit_filename(s, f, _test_alloc_pages, _test_free_pages))
    assert_true(submit_filename(s, f, _test_alloc_pages, _test_free_pages))

def x_pos(s: EditorWorldState) -> Float32:
    return ecs_get_telemetry(s.ecs.raw(), scene_root(s.ecs)).local_x

def check_round_trip() raises:
    var io = HostIoTable(read_mem, save_mem, 0, 0, 0)
    var f = _make_empty_frame()
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var ids = rhi_lookup_scene_comp_ids(s.ecs)
    assert_true(command(s, f, CMD_SPAWN_CHILD))
    var cube = INVALID_ENTITY
    for kind in [PRIM_CUBE, PRIM_SPOT_LIGHT, PRIM_CAMERA, PRIM_CUBE]:
        var spawn = EditorCommand.make(CMD_SPAWN_PRIMITIVE)
        spawn.arg0 = kind
        assert_true(editor_dispatch_command(s, f, spawn, _test_alloc_pages, _test_free_pages).ok)
        if cube == INVALID_ENTITY:
            cube = s.selected_entity_id
    # Moving the first cube to another archetype reverses their order in the snapshot.
    var toggle = EditorCommand.make(CMD_TOGGLE_DATA)
    toggle.entity_id = cube
    assert_true(editor_dispatch_command(s, f, toggle, _test_alloc_pages, _test_free_pages).ok)
    var tint = EditorCommand.make(CMD_SET_FIELD_F32, CMD_SRC_AGENT)
    tint.entity_id = cube
    tint.arg0 = UInt32(ids.material_cid)
    tint.f0 = 0.125
    assert_true(editor_dispatch_command(s, f, tint, _test_alloc_pages, _test_free_pages).ok)
    var cam = EditorCommand.make(CMD_SET_CAMERA)
    cam.flags = CMD_FLAG_HAS_Z
    cam.f2 = 73
    assert_true(editor_dispatch_command(s, f, cam, _test_alloc_pages, _test_free_pages).ok)
    assert_true(command(s, f, CMD_SET_TRANSFORM, 9))
    file(s, f, FILE_SAVE_AS, 65)
    var count = s.ecs.entity_count()
    editor_world_destroy(s, _test_free_pages)

    var reopened = EditorWorldState()
    assert_equal(editor_world_init(reopened, _test_alloc_pages, _test_free_pages), Int32(0))
    f = _make_empty_frame()
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    assert_true(reopened.document.animate_demo)
    file(reopened, f, FILE_OPEN, 65)
    assert_true(not reopened.document.animate_demo)
    assert_equal(reopened.ecs.entity_count(), count)
    var red: Float32 = 0
    assert_true(inspector_read_field_f32(reopened.ecs, cube, ids.material_cid, 0, red))
    assert_equal(red, tint.f0)
    assert_true(command(reopened, f, CMD_SET_TRANSFORM, 19))
    assert_true(command(reopened, f, CMD_UNDO))
    _ = scene_step_simulation(reopened.ecs, 0, 1, None, False)
    var live_epoch = reopened.ecs.epoch()
    file(reopened, f, FILE_SAVE_AS, 66)
    assert_equal(reopened.ecs.epoch(), live_epoch)
    var size = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=bank(65))[]
    var after = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=bank(66))[]
    var a = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=bank(65) + 8)
    var b = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=bank(66) + 8)
    assert_equal(scene_state_get(reopened.ecs).cam_dist, Float32(73))
    assert_true(size > 0)
    assert_equal(size, after)
    for i in range(Int(size)):
        assert_equal(a[unsafe_offset=i], b[unsafe_offset=i])
    editor_world_destroy(reopened, _test_free_pages)
    _ = io.audio_table_ptr


def agent_command(mut s: EditorWorldState, mut f: FrameState, text: StringSpan) -> Bool:
    var req = text.as_bytes()
    var buf = Array[UInt8, 256](fill=0)
    var result = ai_execute_tool_json(
        s, f, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(req.unsafe_ptr())), len(req),
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr())), 255,
        _test_alloc_pages, _test_free_pages,
    )
    _ = buf.unsafe_ptr()
    return result == 1


def check_agent_files() raises:
    for dest in [65, 66]:
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=bank(UInt8(dest)))[] = 0
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var f = _make_empty_frame()
    var io = HostIoTable(read_mem, save_mem, 0, 0, 0)
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    assert_true(agent_command(s, f, '{"tool":"new_scene"}'))
    s.ai.writes_locked = 1
    assert_true(not agent_command(s, f, '{"tool":"save_scene","name":"A"}'))
    s.ai.writes_locked = 0
    assert_true(s.document.untitled)
    assert_true(agent_command(s, f, '{"tool":"save_scene","name":"A"}'))
    assert_true(command(s, f, CMD_SET_TRANSFORM, 7))
    assert_true(agent_command(s, f, '{"tool":"save_scene","name":"B"}'))
    assert_true(command(s, f, CMD_SET_TRANSFORM, 9))
    var legacy = HostIoTable(read_mem, legacy_save_mem, 0, 0, 0)
    f.io_table_ptr = UInt64(Int(Pointer(to=legacy)))
    assert_true(not agent_command(s, f, '{"tool":"save_scene","name":"A"}'))
    assert_true(document_dirty(s) and scene_path(s)[0] == 66)
    _ = legacy.audio_table_ptr
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    for invalid in [
        '{"tool":"save_scene","name":"A/b","confirm":true}',
        '{"tool":"save_scene","name":"A1234567890123456789012345678901","confirm":true}',
        '{"tool":"save_scene","name":"A","name":"B","confirm":true}',
        '{"tool":"save_scene","name":null}',
        '{"tool":"save_scene","name":"A"}',
        '{"tool":"save_scene","name":"A","confirm":"true"}',
        '{"tool":"save_scene","name":"A","confirm":true,"confirm":false}',
        '{"tool":"load_scene","name":"A"}',
    ]:
        assert_true(not agent_command(s, f, invalid))
        assert_true(document_dirty(s))
        assert_equal(scene_path(s)[0], UInt8(66))
    assert_true(not agent_command(s, f, '{"tool":"load_scene"}'))  # Reload keeps unsaved edits.
    assert_equal(x_pos(s), Float32(9))
    assert_true(command(s, f, CMD_UNDO))
    assert_true(agent_command(s, f, '{"tool":"load_scene"}'))
    assert_equal(x_pos(s), Float32(7))
    assert_true(agent_command(s, f, '{"tool":"load_scene","name":"A"}'))
    assert_equal(x_pos(s), Float32(0))
    assert_true(command(s, f, CMD_UNDO))
    assert_equal(scene_path(s)[0], UInt8(66))
    assert_true(command(s, f, CMD_SET_TRANSFORM, 13))
    assert_true(agent_command(s, f, '{"tool":"save_scene"}'))
    assert_true(agent_command(s, f, '{"tool":"save_scene","name":"A","confirm":true}'))
    assert_true(command(s, f, CMD_SET_TRANSFORM, 21))
    assert_true(not agent_command(s, f, '{"tool":"load_scene"}'))
    assert_true(command(s, f, CMD_UNDO))
    assert_true(agent_command(s, f, '{"tool":"load_scene"}'))
    assert_equal(x_pos(s), Float32(13))
    editor_world_destroy(s, _test_free_pages)
    _ = io.audio_table_ptr


def check_new_scene() raises:
    var trk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_trk_addr())
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages, 8), Int32(0))
    var f = _make_empty_frame()
    var io = HostIoTable(read_mem, save_mem, 0, 0, 0)
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    s.ai.writes_locked = 1
    assert_true(not agent_command(s, f, '{"tool":"new_scene"}'))
    s.ai.writes_locked = 0
    assert_true(command(s, f, CMD_PLAY_TOGGLE))
    assert_true(not command(s, f, CMD_NEW_SCENE))
    assert_true(command(s, f, CMD_PLAY_STOP))
    var camera = EditorCommand.make(CMD_SET_CAMERA)
    camera.flags = CMD_FLAG_HAS_Z
    camera.f2 = 23
    assert_true(editor_dispatch_command(s, f, camera, _test_alloc_pages, _test_free_pages).ok)
    assert_true(not command(s, f, CMD_NEW_SCENE))
    assert_true(command(s, f, CMD_SET_TRANSFORM, 9))
    assert_true(not agent_command(s, f, '{"tool":"new_scene"}'))
    file(s, f, FILE_SAVE_AS, 65)
    var previous = s.ecs.raw().entities_ptr
    trk[unsafe_offset=5] = 1
    assert_true(not command(s, f, CMD_NEW_SCENE))
    trk[unsafe_offset=5] = 0
    assert_equal(s.ecs.raw().entities_ptr, previous)
    assert_true(agent_command(s, f, '{"tool":"new_scene"}'))
    assert_true(s.document.untitled and document_can_close(s))
    assert_true(not s.document.animate_demo)
    assert_equal(s.ecs.entity_count(), 1)
    assert_equal(scene_gpu_slot_count(s.ecs), UInt32(0))
    assert_equal(s.selected_entity_id, scene_root(s.ecs))
    assert_true(not command(s, f, CMD_DELETE))
    assert_true(not command(s, f, CMD_SAVE_SCENE))
    assert_true(command(s, f, CMD_UNDO))
    assert_equal(scene_path(s)[0], UInt8(65))
    assert_equal(x_pos(s), Float32(9))
    assert_equal(scene_state_get(s.ecs).cam_dist, Float32(23))
    assert_true(s.document.animate_demo)
    assert_true(not s.document.untitled and document_can_close(s))
    assert_true(command(s, f, CMD_REDO))
    assert_true(s.document.untitled and document_can_close(s))
    file(s, f, FILE_SAVE_AS, 66)
    assert_true(command(s, f, CMD_UNDO))
    assert_true(command(s, f, CMD_REDO))
    assert_equal(scene_path(s)[0], UInt8(66))
    var c = EditorCommand.make(CMD_SPAWN_PRIMITIVE)
    c.arg0 = PRIM_CUBE
    assert_true(editor_dispatch_command(s, f, c, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(scene_gpu_slot_count(s.ecs), UInt32(1))
    assert_true(not command(s, f, CMD_LOAD_SCENE))  # Unsaved cube.
    assert_equal(scene_gpu_slot_count(s.ecs), UInt32(1))
    assert_true(command(s, f, CMD_UNDO))
    assert_true(command(s, f, CMD_LOAD_SCENE))
    assert_equal(scene_gpu_slot_count(s.ecs), UInt32(0))
    assert_equal(s.ecs.entity_count(), 1)
    editor_world_destroy(s, _test_free_pages)
    _ = io.audio_table_ptr


def check_reopened_scene() raises:
    """A scene that two sessions edited loads in the Player, whatever ids its components were saved with."""
    comptime EXTRA: UInt64 = 0x7E57  # A component that this version does not have
    var io = HostIoTable(read_mem, save_mem, 0, 0, 0)
    var name = String("A\0")
    var path = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(name.as_bytes().unsafe_ptr()))
    for shifted in [False, True]:
        for session in range(2):
            var s = EditorWorldState()
            assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
            var f = _make_empty_frame()
            f.io_table_ptr = UInt64(Int(Pointer(to=io)))
            s.meshes.published = True
            for i in range(6):
                s.meshes.slots[i] = Int32(i)
            if session == 1:
                assert_equal(scene_load_mscene_path(s, f, _test_alloc_pages, _test_free_pages, path), Int32(0))
            elif not shifted:
                assert_true(command(s, f, CMD_NEW_SCENE))
            else:
                assert_equal(scene_world_init(s.ecs, _test_alloc_pages, 0, 4096, _test_free_pages), Int32(0))
                var extra = ecs_register_component(s.ecs.raw_mut(), _test_alloc_pages, EXTRA, 4, 4, free_fn=_test_free_pages)
                var ids = rhi_register_scene_components(s.ecs, _test_alloc_pages, _test_free_pages)
                assert_equal(ids.light_cid, extra + 1)
                var root = ecs_spawn_archetype(
                    s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY, 0, INVALID_ENTITY, 0, 0, 0
                )
                scene_set_root(s.ecs, root)
                assert_true(ecs_set_typed(s.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, root, extra, UInt32(77)))
            var spawn = EditorCommand.make(CMD_SPAWN_PRIMITIVE)
            spawn.arg0 = PRIM_SPHERE if session == 1 else PRIM_CUBE
            assert_true(editor_dispatch_command(s, f, spawn, _test_alloc_pages, _test_free_pages).ok)
            assert_equal(scene_save_mscene_path(s, f, _test_alloc_pages, _test_free_pages, path), Int32(0))
            editor_world_destroy(s, _test_free_pages)

        var w = World.empty()
        var cam = MsceneCamera(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 6.0, 45.0)
        var flags: UInt32 = 0
        var snap: UInt64 = 0
        var cap: UInt64 = 0
        var size: UInt64 = 0
        var note = LogText(); var cubes = False
        assert_equal(
            sim_load_mscene(w, UInt64(Int(Pointer(to=io))), path, _test_alloc_pages, _test_free_pages, cam, flags, snap, cap, size, note, cubes), Int32(0)
        )
        var kinds: List[UInt32] = [0, PRIM_CUBE, PRIM_SPHERE]
        assert_equal(w.entity_count(), 3)
        for i in range(3):
            assert_equal(ecs_get_authored_mesh(w, make_entity_id(UInt32(i + 1), w.raw().generation_of(i + 1))), kinds[i])
        if shifted:
            var kept: UInt32 = 0
            var cid = rhi_lookup_scene_comp_ids(w).light_cid + 18  # The first id after the scene components
            assert_true(ecs_get_typed(w.raw(), scene_root(w), cid, kept))
            assert_equal(kept, UInt32(77))
        _test_free_pages(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(snap)), cap)
        w^.destroy()
    _ = io.audio_table_ptr
    _ = name


def check_primitive_parent(empty: Bool) raises:
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var f = _make_empty_frame()
    var io = HostIoTable(read_mem, save_mem, 0, 0, 0)
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    if empty:
        assert_true(command(s, f, CMD_NEW_SCENE))
        assert_true(command(s, f, CMD_SPAWN))
    var root = scene_root(s.ecs)
    var sibling = s.selected_entity_id
    assert_true(command(s, f, CMD_SET_TRANSFORM, 3))
    var root_pos = ecs_get_telemetry(s.ecs.raw(), root)
    s.meshes.begin_pack()
    assert_true(s.meshes.bind(PRIM_CUBE, 0, 2, -0.5))
    assert_true(s.meshes.bind(PRIM_PLANE, 1, 2, -0.5))
    var cmd = EditorCommand.make(CMD_SPAWN_PRIMITIVE)
    cmd.flags = CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z
    cmd.f0 = 5
    cmd.f1 = 2
    cmd.f2 = -1
    for kind in [PRIM_CUBE, PRIM_SPOT_LIGHT, PRIM_CAMERA, PRIM_EMPTY_GROUP, PRIM_PLANE]:
        cmd.arg0 = kind
        assert_true(editor_dispatch_command(s, f, cmd, _test_alloc_pages, _test_free_pages).ok)
        var eid = s.selected_entity_id
        var p = ecs_get_telemetry(s.ecs.raw(), eid)
        assert_equal(tree_parent(s.ecs, eid), root)
        assert_true(can_reparent(s, eid, sibling))
        assert_almost_equal(p.world_x, cmd.f0 + root_pos.local_x, atol=1e-5)
        assert_almost_equal(p.world_y, cmd.f1 + root_pos.local_y, atol=1e-5)
        assert_almost_equal(p.world_z, cmd.f2 + root_pos.local_z, atol=1e-5)
    var plane = s.selected_entity_id
    var sy: Float32 = 0
    assert_true(inspector_read_field_f32(s.ecs, plane, 3, 1, sy))
    assert_equal(sy, Float32(0.08))
    assert_true(s.tree_selection.reserve(2, _test_alloc_pages, _test_free_pages))
    s.tree_selection.primary = plane
    s.tree_selection.count = 2
    s.tree_selection.ids()[] = plane
    s.tree_selection.ids()[unsafe_offset=1] = sibling
    assert_true(command(s, f, CMD_GROUP))
    var group = s.selected_entity_id
    assert_true(command(s, f, CMD_UNDO))
    assert_equal(tree_parent(s.ecs, plane), root)
    assert_true(command(s, f, CMD_REDO))
    file(s, f, FILE_SAVE_AS, 65)
    file(s, f, FILE_OPEN, 65)
    assert_equal(tree_parent(s.ecs, plane), group)
    assert_equal(tree_parent(s.ecs, sibling), group)
    assert_equal(tree_parent(s.ecs, group), root)
    assert_equal(scene_root(s.ecs), root)
    var pose = ecs_get_telemetry(s.ecs.raw(), plane)
    assert_almost_equal(pose.world_x, cmd.f0 + root_pos.local_x, atol=1e-5)
    assert_almost_equal(pose.world_y, cmd.f1 + root_pos.local_y, atol=1e-5)
    assert_almost_equal(pose.world_z, cmd.f2 + root_pos.local_z, atol=1e-5)
    assert_true(inspector_read_field_f32(s.ecs, plane, 3, 1, sy))
    assert_equal(sy, Float32(0.08))
    editor_world_destroy(s, _test_free_pages)
    _ = io.audio_table_ptr


def check_named_history() raises:
    var trk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_trk_addr())
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var f = _make_empty_frame()
    var io = HostIoTable(read_mem, save_mem, 0, 0, 0)
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    assert_true(command(s, f, CMD_SET_TRANSFORM, 22))
    file(s, f, FILE_SAVE_AS, 66)
    assert_true(command(s, f, CMD_SET_TRANSFORM, 11))
    var st_cam = scene_state_get(s.ecs)
    st_cam.cam_target_x = 7
    scene_state_set(s.ecs, st_cam)
    assert_true(command(s, f, CMD_SET_SIRIUS_GI))
    file(s, f, FILE_SAVE_AS, 65)
    var guiding = f.sirius_guiding_enabled
    file(s, f, FILE_OPEN, 66)
    assert_equal(x_pos(s), Float32(22))
    assert_true(command(s, f, CMD_UNDO))
    assert_equal(x_pos(s), Float32(11))
    assert_equal(scene_path(s)[0], UInt8(65))
    assert_equal(scene_state_get(s.ecs).cam_target_x, Float32(7))
    assert_equal(f.sirius_guiding_enabled, guiding)
    assert_true(document_can_close(s))
    assert_true(command(s, f, CMD_SAVE_SCENE))
    assert_true(command(s, f, CMD_REDO))
    assert_equal(scene_path(s)[0], UInt8(66))
    assert_true(f.sirius_guiding_enabled != guiding)
    file(s, f, FILE_OPEN, 66)
    assert_equal(x_pos(s), Float32(22))
    file(s, f, FILE_OPEN, 65)
    assert_equal(x_pos(s), Float32(11))
    assert_true(command(s, f, CMD_SET_SIRIUS_GI))
    assert_true(document_dirty(s) and not document_can_close(s))
    assert_true(command(s, f, CMD_SET_SIRIUS_GI))
    assert_true(document_can_close(s))
    var st_cam2 = scene_state_get(s.ecs)
    st_cam2.cam_target_x += 1
    scene_state_set(s.ecs, st_cam2)
    assert_true(not document_can_close(s))
    assert_true(command(s, f, CMD_SAVE_SCENE))
    assert_true(document_can_close(s))

    assert_true(command(s, f, CMD_SET_TRANSFORM, 33))
    assert_true(command(s, f, CMD_SET_TRANSFORM, 44))
    assert_true(command(s, f, CMD_UNDO))
    trk[unsafe_offset=5] = 1
    assert_true(not command(s, f, CMD_SET_TRANSFORM, 55))
    trk[unsafe_offset=5] = 0
    assert_true(s.undo.failed and document_dirty(s) and not undo_can_redo(s.undo))
    assert_true(not command(s, f, CMD_REDO))
    assert_equal(x_pos(s), Float32(55))
    assert_true(command(s, f, CMD_UNDO))
    assert_equal(x_pos(s), Float32(33))
    editor_world_destroy(s, _test_free_pages)
    _ = io.audio_table_ptr


def project_read(
    path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[MutUntrackedOrigin],
    cap: UInt64, n: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    if path[] == 65 and path[unsafe_offset=1] == 47 and path[unsafe_offset=2] == 109:
        var manifest = StaticString("schema=1\r\nscenes=A,B\nassets=assets\nsystems=systems\nwidth=1280\nheight=720\n").as_bytes()
        if cap < UInt64(len(manifest)): return -1
        var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(data))
        for i in range(len(manifest)): dst[unsafe_offset=i] = manifest[i]
        n[] = UInt64(len(manifest))
        return 0
    return read_mem(path, data, cap, n)


def probe_tick(world: UInt64, keys: UInt64, dt: UInt32, layout: UInt64) abi("C") -> Int32:
    ref w = world_from_hook(world)
    ecs_set_local_pos(w.raw_mut(), scene_root(w), Float32(17), 0, 0)
    return 0


def expect_document(mut s: EditorWorldState, f: FrameState, text: StaticString, width: Float32 = 360) raises:
    var mem = _test_alloc_pages(128 * 64, 64).value()
    var cells = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(mem))
    ui_begin_frame(s.ui_ctx, 800, 480, 1, cells, 128, None, 0, 0)
    _ = draw_document_name(s, f, UiRect(0, 0, width, 28))
    var count = Int(ui_end_frame(s.ui_ctx))
    # The test atlas emits one glyph per printable non-space character.
    var title = Array[UInt8, 129](fill=0)
    var n = 0
    for i in range(count):
        var glyph = cells[unsafe_offset=i]
        if glyph.kind != UI_KIND_GLYPH_MTSDF: continue
        assert_true(glyph.clip_x1 <= width)
        title[n] = UInt8(glyph.glyph_or_tex_id + 32)
        n += 1
    assert_true(_buf_contains(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(title.unsafe_ptr())), text))
    _ = title.unsafe_ptr()
    _test_free_pages(mem, 128 * 64)


def check_project_play(mut s: EditorWorldState, mut f: FrameState, base: HostIoTable) raises:
    var root = Array[UInt8, 2](fill=0)
    root[0] = 65
    expect_document(s, f, "A/A.msceneDataonly")
    var tick: SystemsTick = probe_tick
    var io = ProjectIo(base, UInt64(Int(root.unsafe_ptr())), Pointer(to=tick).unsafe_bitcast[UInt64]()[],
                       1, 0, StaticTuple[UInt8, 80](fill=0))
    var previous = f.io_table_ptr
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    f.frame_flags |= FRAME_FLAG_PROJECT
    f.frame_index = 1
    sync_project(s, f, _test_alloc_pages, _test_free_pages)
    expect_document(s, f, "Systemsready")
    assert_true(not request_update(s, f, UPDATE_CHECK))
    var updates = ProjectUpdateIo(io, 0, 0, 1, 0, 0, StaticTuple[UInt8, 400](fill=0))
    f.io_table_ptr = UInt64(Int(Pointer(to=updates)))
    f.frame_flags |= PROJECT_UPDATES_FLAG
    s.layout_dirty = 0
    sync_updates(s, f)
    assert_equal(s.layout_dirty, 1)
    assert_true(not request_update(s, f, UPDATE_APPLY))
    assert_true(request_update(s, f, UPDATE_CHECK))
    assert_equal(updates.request, UPDATE_CHECK)
    updates.request = 0
    updates.can_apply = 1
    updates.busy = 1
    assert_true(not request_update(s, f, UPDATE_APPLY))
    updates.busy = 0
    assert_true(request_update(s, f, UPDATE_APPLY))
    assert_equal(updates.request, UPDATE_APPLY)
    assert_true(not request_update(s, f, UPDATE_APPLY))
    updates.request = 0
    assert_true(command(s, f, CMD_SET_TRANSFORM, 8))
    assert_true(not request_update(s, f, UPDATE_APPLY))
    assert_true(command(s, f, CMD_UNDO))
    assert_true(command(s, f, CMD_PLAY_TOGGLE))
    assert_true(not request_update(s, f, UPDATE_APPLY))
    root[0] = 66
    assert_true(not request_update(s, f, UPDATE_CHECK))
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    f.frame_flags &= ~PROJECT_UPDATES_FLAG
    _ = Pointer(to=updates)
    expect_document(s, f, "Dataonly")
    play_frame(s, f)
    assert_equal(x_pos(s), Float32(7))
    root[0] = 65
    expect_document(s, f, "Systemsactive")
    play_frame(s, f)
    assert_equal(x_pos(s), Float32(17))
    for failure in [-1, -2]:
        io.generation += 1
        io.status = Int32(failure)
        var before = s.log_total
        sync_project(s, f, _test_alloc_pages, _test_free_pages)
        assert_equal(s.log_total, before + 2)
        sync_project(s, f, _test_alloc_pages, _test_free_pages)
        assert_equal(s.log_total, before + 2)
        expect_document(s, f, "Lastgoodbuild")
    io.tick = 0
    expect_document(s, f, "Systemsfailed")
    io.status = 1
    expect_document(s, f, "Compilingsystems")
    io.status = 0
    expect_document(s, f, "Dataonly")
    assert_true(command(s, f, CMD_PLAY_STOP))
    assert_equal(x_pos(s), Float32(7))
    f.frame_flags &= ~FRAME_FLAG_PROJECT
    f.io_table_ptr = previous
    assert_true(command(s, f, CMD_SET_TRANSFORM, 8))
    expect_document(s, f, "A/A.mscene*Dataonly")
    expect_document(s, f, "*Dataonly", 140)
    assert_true(command(s, f, CMD_UNDO))
    _ = root.unsafe_ptr()
    _ = Pointer(to=io)


def check_projects() raises:
    for dest in [65, 66]:
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=bank(UInt8(dest)))[] = 0
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var f = _make_empty_frame()
    var io = HostIoTable(project_read, save_mem, 0, 0, 0)
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    assert_true(command(s, f, CMD_SET_TRANSFORM, 7))
    assert_true(agent_command(s, f, '{"tool":"save_scene","name":"A"}'))
    assert_true(command(s, f, CMD_SET_TRANSFORM, 3))
    assert_true(not agent_command(s, f, '{"tool":"open_project","path":"A"}'))
    assert_true(agent_command(s, f, '{"tool":"save_scene","name":"B"}'))
    var prior = s.undo.serial
    s.ai.writes_locked = 1
    assert_true(not agent_command(s, f, '{"tool":"open_project","path":"A"}'))
    s.ai.writes_locked = 0
    assert_true(not agent_command(s, f, '{"tool":"open_project","path":"missing"}'))
    assert_true(not agent_command(s, f, '{"tool":"open_project","path":"A","path":"missing"}'))
    assert_equal(s.undo.serial, prior)
    assert_true(agent_command(s, f, '{"tool":"open_project","path":"A"}'))
    assert_equal(x_pos(s), Float32(7))
    check_project_play(s, f, io)
    assert_equal(s.document.project.width, UInt32(1280))
    assert_equal(s.document.project.height, UInt32(720))
    assert_equal(document_path(s)[1], UInt8(47))
    assert_true(command(s, f, CMD_UNDO))
    assert_equal(x_pos(s), Float32(3))
    assert_equal(s.document.project.length, Int32(0))
    assert_true(command(s, f, CMD_REDO))
    assert_equal(document_path(s)[1], UInt8(47))
    assert_true(command(s, f, CMD_NEW_SCENE))
    assert_equal(s.document.project.length, Int32(1))
    assert_true(command(s, f, CMD_UNDO))
    begin_file_dialog(s, FILE_PROJECT)
    s.project_request[0] = 65
    s.cmd_palette_len = 1
    assert_true(submit_filename(s, f, _test_alloc_pages, _test_free_pages))
    assert_equal(x_pos(s), Float32(7))
    for bad in [
        "schema=2\nscenes=A", "schema=1\nscenes=A\nschema=1", "schema=1\nscenes=A\nunknown=a",
        "schema=1\nscenes=../A", "schema=1\nscenes=A,", "schema=1", "scenes=A",
    ]:
        var manifest = String(bad) + String("\nassets=assets\nsystems=systems\nwidth=1\nheight=1\n")
        var bytes = manifest.as_bytes()
        var spec = ProjectSpec.empty()
        assert_true(not parse_project(spec, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(bytes.unsafe_ptr())), len(bytes)))
    editor_world_destroy(s, _test_free_pages)
    _ = io.audio_table_ptr


# Bank A holds a sample startup scene shared by five folders. Bank B holds
# the preference file. Nothing in this test reaches the user's filesystem.
def recent_read(
    path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[MutUntrackedOrigin],
    cap: UInt64, n: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    if path[] == 46:
        var b = UInt8(66)
        return read_mem(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=b))), data, cap, n)
    if path[] >= 65 and path[] <= 69 and path[unsafe_offset=1] == 47:
        var shared = StaticString("A/malphas.project").as_bytes()
        var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(shared.unsafe_ptr()))
        if path[unsafe_offset=2] == 109: return project_read(src, data, cap, n)
        return read_mem(src, data, cap, n)
    return read_mem(path, data, cap, n)


def recent_write(
    path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin],
    size: UInt64, flags: UInt32,
) abi("C") -> Int32:
    if path[] == 46:
        var b = UInt8(66)
        return save_mem(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=b))), data, size, flags)
    return save_mem(path, data, size, flags)


def check_recent_projects() raises:
    for dest in [65, 66]:
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=bank(UInt8(dest)))[] = 0
    var s = EditorWorldState()
    assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
    var f = _make_empty_frame()
    var io = HostIoTable(recent_read, recent_write, 0, 0, 0)
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    assert_true(agent_command(s, f, '{"tool":"save_scene","name":"A"}'))
    for folder in ["A", "B", "C", "D", "E", "C"]:
        var msg = String('{"tool":"open_project","path":"') + String(folder) + String('"}')
        assert_true(agent_command(s, f, msg))
    assert_true(not agent_command(s, f, '{"tool":"open_project","path":"missing"}'))
    assert_equal(s.recent_projects.count, 4)
    for i in range(4):
        assert_equal(s.recent_projects.folders[i].path[0], StaticString("CEDB").as_bytes()[i])
    assert_true(command(s, f, CMD_UNDO))
    assert_equal(s.recent_projects.folders[0].path[0], UInt8(67))
    editor_world_destroy(s, _test_free_pages)

    # Recreate the editor at each size and click the second row in the modal.
    var mem = _test_alloc_pages(16384 * 64, 64).value()
    f.ui_primitives_ptr = UInt64(Int(mem))
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(mem))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    for h in [480, 900]:
        s = EditorWorldState()
        assert_equal(editor_world_init(s, _test_alloc_pages, _test_free_pages), Int32(0))
        f.fb_height = UInt32(h)
        f.fb_width = 800 if h == 480 else 1440
        begin_file_dialog(s, FILE_PROJECT)
        var x = Float32(f.fb_width) * 0.5
        var y = Float32(h) * 0.45 + 44
        var click = Array[InputEvent, 2](fill=InputEvent(EVENT_POINTER_BTN, MOUSE_LEFT, x, y))
        click[1] = InputEvent(EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, x, y)
        f.input_events_ptr = UInt64(Int(click.unsafe_ptr()))
        f.input_count = 2
        _ = step_workbench_world(s, f, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
        _ = click.unsafe_ptr()
        assert_equal(s.file_mode, UInt8(0))
        assert_equal(s.recent_projects.count, 4)
        var expected = UInt8(69 if h == 480 else 67)
        assert_equal(s.document.project.root[0], expected)
        expect_document(s, f, StaticString("E/A.mscene") if h == 480 else StaticString("C/A.mscene"))
        assert_equal(s.recent_projects.folders[0].path[0], expected)
        if h == 480: editor_world_destroy(s, _test_free_pages)

    # Read-only and unrecognized preference files never block opening a project.
    var ro = HostIoTable(recent_read, save_mem, 0, 0, 0)
    f.io_table_ptr = UInt64(Int(Pointer(to=ro)))
    assert_true(agent_command(s, f, '{"tool":"open_project","path":"A"}'))
    assert_equal(s.recent_projects.folders[0].path[0], UInt8(65))
    f.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var disk = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=bank(66) + 8)
    assert_equal(disk[unsafe_offset=17], UInt8(67))
    disk[] = 63
    assert_true(agent_command(s, f, '{"tool":"open_project","path":"D"}'))
    assert_equal(s.recent_projects.folders[0].path[0], UInt8(68))
    assert_equal(disk[], UInt8(63))
    editor_world_destroy(s, _test_free_pages)
    _test_free_pages(mem, 16384 * 64)
    _ = io.audio_table_ptr
    _ = ro.audio_table_ptr


def main() raises:
    var track = _trk_begin()
    check_round_trip()
    check_new_scene()
    check_reopened_scene()
    check_agent_files()
    check_projects()
    check_recent_projects()
    check_primitive_parent(False)
    check_primitive_parent(True)
    check_named_history()
    check_checkpoint_capacity()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var count = state.ecs.entity_count()
    var blocked = EditorCommand.make(CMD_DELETE, CMD_SRC_AGENT)
    blocked.entity_id = state.selected_entity_id
    track[unsafe_offset=5] = 1
    assert_true(not editor_dispatch_command(state, frame, blocked, _test_alloc_pages, _test_free_pages).ok)
    track[unsafe_offset=5] = 0
    assert_equal(state.ai.agent_burst_armed, UInt32(1))
    assert_equal(state.ecs.entity_count(), count)

    def file_command(mut s: EditorWorldState, mut f: FrameState, kind: UInt16) -> Bool:
        return editor_dispatch_command(s, f, EditorCommand.make(kind), _test_alloc_pages, _test_free_pages).ok

    assert_true(not file_command(state, frame, CMD_SAVE_SCENE))
    assert_true(not file_command(state, frame, CMD_LOAD_SCENE))
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, 0, 0)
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

    for word in ["..", ".hidden", "a/b", "con", "aux", "LPT1", "nul", "long name"]:
        var b = word.as_bytes()
        assert_true(not valid_scene_name(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(b.unsafe_ptr())), len(b)))
    var eid = state.selected_entity_id
    send(state, frame, EVENT_KEY, 78, 0, 0, MOD_CTRL)
    assert_true(state.document.untitled)
    assert_true((frame.frame_flags & FRAME_FLAG_SCENE_WRITTEN) != 0)
    assert_equal(frame.active_entity_count, UInt32(0))
    send(state, frame, EVENT_KEY, 83, 0, 0, MOD_CTRL)
    assert_equal(state.file_mode, FILE_SAVE_AS)
    send(state, frame, EVENT_KEY, KEY_ESC)
    send(state, frame, EVENT_KEY, 90, 0, 0, MOD_CTRL)
    assert_true(not state.document.untitled)
    assert_true(document_can_close(state))
    send(state, frame, EVENT_KEY, 83, 0, 0, MOD_CTRL | MOD_SHIFT)
    assert_true(not document_can_close(state))
    send(state, frame, EVENT_TEXT_CHAR, 78)
    send(state, frame, EVENT_KEY, KEY_ESC)
    assert_equal(state.file_mode, UInt8(0))
    assert_equal(state.selected_entity_id, eid)
    assert_equal(track[unsafe_offset=4], UInt64(0))
    send(state, frame, EVENT_KEY, 83, 0, 0, MOD_CTRL | MOD_SHIFT)
    for code in [82, 111, 111, 109]:
        send(state, frame, EVENT_TEXT_CHAR, UInt32(code))
    send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_equal(state.file_mode, FILE_CONFIRM)
    assert_equal(track[unsafe_offset=4], UInt64(0))
    send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_true(track[unsafe_offset=4] > 0)
    var path = scene_path(state)
    assert_equal(path[0], UInt8(82))
    assert_equal(path[4], UInt8(46))
    assert_equal(path[11], UInt8(0))
    assert_true(document_can_close(state))

    for i in range(40):
        ecs_set_local_pos(state.ecs.raw_mut(), eid, Float32(i), 0, 0)
        assert_true(undo_push(state.undo, state.ecs, eid, _test_alloc_pages, _test_free_pages, 0, 5))
    assert_equal(state.undo.count, Int32(32))
    assert_true(document_dirty(state))
    assert_true(undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, _test_alloc_pages, _test_free_pages))
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(38))
    track[unsafe_offset=5] = 1
    assert_true(not undo_push(state.undo, state.ecs, eid, _test_alloc_pages, _test_free_pages))
    assert_true(undo_can_redo(state.undo))
    track[unsafe_offset=5] = 0
    assert_true(undo_apply_redo(state.undo, state.ecs, state.selected_entity_id, _test_alloc_pages, _test_free_pages))
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(39))
    assert_true(undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, _test_alloc_pages, _test_free_pages))
    assert_true(undo_push(state.undo, state.ecs, eid, _test_alloc_pages, _test_free_pages))
    assert_true(not undo_can_redo(state.undo))

    # Valid magic with an incompatible internal version. Never clear the live world.
    var original = state.ecs.raw().entities_ptr
    var e = state.undo.entries[0]
    var v = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(e.buf_ptr) + 8)
    var old = v[]
    v[] = 0xFFFF
    var incoming = World.empty()
    assert_equal(stage_snapshot(state.ecs, incoming, _test_alloc_pages, _test_free_pages, e.buf_ptr, e.byte_len), VFS_ERR_CORRUPT)
    v[] = old
    assert_equal(state.ecs.raw().entities_ptr, original)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(38))
    var first_owner = _gpu_slots(state.ecs).value()[].owners()[0]
    var before_spawn = scene_gpu_slot_count(state.ecs)
    send(state, frame, EVENT_KEY, 78)
    assert_equal(scene_gpu_slot_count(state.ecs), before_spawn + 1)
    assert_true(not file_command(state, frame, CMD_LOAD_SCENE))
    # The command keeps unsaved edits. Exercise the restore itself.
    assert_equal(scene_load_default(state, frame, _test_alloc_pages, _test_free_pages), Int32(0))
    assert_equal(scene_gpu_slot_count(state.ecs), before_spawn)
    assert_equal(_gpu_slots(state.ecs).value()[].owners()[0], first_owner)
    assert_true(not document_dirty(state))
    assert_true(undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, _test_alloc_pages, _test_free_pages))
    assert_true(document_dirty(state))
    assert_equal(ecs_get_telemetry(state.ecs.raw(), eid).local_x, Float32(38))
    # Keyboard palette navigation, including a command below the first page.
    send(state, frame, EVENT_KEY, 75, 0, 0, MOD_CTRL)
    for code in [112, 108, 97, 121]:
        send(state, frame, EVENT_TEXT_CHAR, UInt32(code))
    send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_equal(state.mode, EDITOR_MODE_PLAY)
    send(state, frame, EVENT_KEY, 32)
    assert_equal(state.mode, EDITOR_MODE_PAUSED)
    var before = scene_state_get(state.ecs).sim_time
    send(state, frame, EVENT_KEY, 75, 0, 0, MOD_CTRL)
    for code in [115, 116, 101, 112]:
        send(state, frame, EVENT_TEXT_CHAR, UInt32(code))
    send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_equal(state.mode, EDITOR_MODE_PAUSED)
    assert_true(scene_state_get(state.ecs).sim_time > before)
    send(state, frame, EVENT_KEY, KEY_ESC)
    assert_equal(state.mode, EDITOR_MODE_EDIT)
    editor_world_destroy(state, _test_free_pages)
    _test_free_pages(mem, 16384 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    _ = io.audio_table_ptr
    _trk_end(track)
