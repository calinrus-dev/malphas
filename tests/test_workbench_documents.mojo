"""Exercise real Workbench input, history and the in-memory scene archive."""

from std.testing import assert_equal, assert_true
from abi.host import (
    EVENT_KEY, EVENT_POINTER_BTN, EVENT_POINTER_MOV, EVENT_TEXT_CHAR, KEY_ENTER, MOD_SHIFT,
    KEY_ESC, MOD_CTRL, MOUSE_LEFT, MOUSE_RELEASE_BIT, VK_CAP_REBAR, FrameState,
    HostIoTable, InputEvent, VkCaps,
)
from ecs.archetype import entity_index, INVALID_ENTITY
from ecs.slab import COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD, COMP_DATA
from ecs.slab import COL_PACKED_META, slab_col_u32, unpack_material_id
from ecs.world import ecs_get_telemetry, ecs_set_local_pos
from test_core import (
    _make_empty_frame, _mock_read_file, _mock_write_file, _test_alloc_pages,
    _test_free_pages, _trk_begin, _trk_end,
)
from ui.ui import UIPrimitive
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.commands import (
    CMD_DELETE, CMD_LOAD_SCENE, CMD_SAVE_SCENE, CMD_SRC_AGENT, EditorCommand, editor_dispatch_command,
)
from workbench.documents import document_can_close, document_dirty, valid_scene_name, FILE_CONFIRM
from workbench.play_session import scene_path
from workbench.undo import undo_apply_undo, undo_apply_redo, undo_push, undo_can_redo, stage_snapshot
from ecs.world import EcsWorld, ecs_world_init, ecs_world_destroy, ecs_spawn_archetype, ecs_world_snapshot_save
from workbench.state import CheckpointBank, UNDO_MAX_SNAP_BYTES
from workbench.undo import checkpoint_save_pre_agent, checkpoint_restore_slot, checkpoint_bank_destroy
from workbench.state import EDITOR_MODE_EDIT, EDITOR_MODE_PLAY, EDITOR_MODE_PAUSED, EditorWorldState


def check_checkpoint_capacity() raises:
    # Use a larger ECS fixture than the native editor to exercise the actual 4 MiB limit.
    var world = EcsWorld.empty()
    assert_equal(ecs_world_init(world, _test_alloc_pages, 0, 100000, _test_free_pages), Int32(0))
    var bank = CheckpointBank()
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_VELOCITY | COMP_DATA
    var first = ecs_spawn_archetype(world, _test_alloc_pages, _test_free_pages, mask, 0, INVALID_ENTITY, -7, 0, 0)
    assert_true(first != INVALID_ENTITY)
    assert_true(checkpoint_save_pre_agent(bank, world, first, 3, 0, _test_alloc_pages, _test_free_pages) != 0)
    var saved = bank.slots[0]
    for _ in range(90000):
        _ = ecs_spawn_archetype(world, _test_alloc_pages, _test_free_pages, mask, 0, INVALID_ENTITY, 1, 0, 0)
    assert_equal(world.alive_entity_count, UInt32(90001))
    var probe = _test_alloc_pages(UNDO_MAX_SNAP_BYTES * 2, 64).value()
    var size = ecs_world_snapshot_save(world, UInt64(Int(probe)), UNDO_MAX_SNAP_BYTES * 2, True)
    _test_free_pages(probe, UNDO_MAX_SNAP_BYTES * 2)
    assert_true(size > UNDO_MAX_SNAP_BYTES)
    assert_equal(checkpoint_save_pre_agent(bank, world, first, 1, 1, _test_alloc_pages, _test_free_pages), UInt32(0))
    assert_equal(bank.slots[0].id, saved.id)
    assert_equal(bank.slots[0].buf_ptr, saved.buf_ptr)
    var selected = INVALID_ENTITY
    var mode: UInt32 = 0
    assert_true(checkpoint_restore_slot(bank, 0, world, selected, mode, _test_alloc_pages, _test_free_pages))
    assert_equal(world.alive_entity_count, UInt32(1))
    assert_equal(selected, first)
    assert_equal(mode, UInt32(3))
    assert_equal(ecs_get_telemetry(world, first).local_x, Float32(-7))
    checkpoint_bank_destroy(bank, _test_free_pages)
    ecs_world_destroy(world, _test_free_pages)


def main() raises:
    var track = _trk_begin()
    check_checkpoint_capacity()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages), Int32(0))
    var frame = _make_empty_frame()
    var count = state.ecs.alive_entity_count
    var blocked = EditorCommand.make(CMD_DELETE, CMD_SRC_AGENT)
    blocked.entity_id = state.selected_entity_id
    track[unsafe_offset=5] = 1
    assert_true(not editor_dispatch_command(state, frame, blocked, _test_alloc_pages, _test_free_pages).ok)
    track[unsafe_offset=5] = 0
    assert_equal(state.ai.agent_burst_armed, UInt32(1))
    assert_equal(state.ecs.alive_entity_count, count)

    def file_command(mut s: EditorWorldState, mut f: FrameState, kind: UInt16) -> Bool:
        return editor_dispatch_command(s, f, EditorCommand.make(kind), _test_alloc_pages, _test_free_pages).ok

    assert_true(not file_command(state, frame, CMD_SAVE_SCENE))
    assert_true(not file_command(state, frame, CMD_LOAD_SCENE))
    var io = HostIoTable(_mock_read_file, _mock_write_file, 0, 0)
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
        assert_true(not valid_scene_name(Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(b.unsafe_ptr())), len(b)))
    var eid = state.selected_entity_id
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
        ecs_set_local_pos(state.ecs, eid, Float32(i), 0, 0)
        assert_true(undo_push(state.undo, state.ecs, eid, _test_alloc_pages, _test_free_pages, 0, 5))
    assert_equal(state.undo.count, Int32(32))
    assert_true(document_dirty(state))
    assert_true(undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, _test_alloc_pages, _test_free_pages))
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(38))
    track[unsafe_offset=5] = 1
    assert_true(not undo_push(state.undo, state.ecs, eid, _test_alloc_pages, _test_free_pages))
    assert_true(undo_can_redo(state.undo))
    track[unsafe_offset=5] = 0
    assert_true(undo_apply_redo(state.undo, state.ecs, state.selected_entity_id, _test_alloc_pages, _test_free_pages))
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(39))
    assert_true(undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, _test_alloc_pages, _test_free_pages))
    assert_true(undo_push(state.undo, state.ecs, eid, _test_alloc_pages, _test_free_pages))
    assert_true(not undo_can_redo(state.undo))

    # Valid magic with an incompatible internal version. Never clear the live world.
    var original = state.ecs.entities_ptr
    var e = state.undo.entries[0]
    var v = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(e.buf_ptr) + 8)
    var old = v[]
    v[] = 0xFFFF
    var incoming = EcsWorld.empty()
    assert_true(not stage_snapshot(state.ecs, incoming, _test_alloc_pages, _test_free_pages, e.buf_ptr, e.byte_len))
    v[] = old
    assert_equal(state.ecs.entities_ptr, original)
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(38))
    var first_owner = state.ecs.gpu_slot_owners()[]
    var before_spawn = state.ecs.active_gpu_count
    send(state, frame, EVENT_KEY, 78)
    assert_equal(state.ecs.active_gpu_count, before_spawn + 1)
    assert_true(file_command(state, frame, CMD_LOAD_SCENE))
    assert_equal(state.ecs.active_gpu_count, before_spawn)
    assert_equal(state.ecs.gpu_slot_owners()[], first_owner)
    assert_true(not document_dirty(state))
    assert_true(undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, _test_alloc_pages, _test_free_pages))
    assert_true(document_dirty(state))
    assert_equal(ecs_get_telemetry(state.ecs, eid).local_x, Float32(38))
    # Keyboard palette navigation, including a command below the first page.
    send(state, frame, EVENT_KEY, 75, 0, 0, MOD_CTRL)
    for code in [112, 108, 97, 121]:
        send(state, frame, EVENT_TEXT_CHAR, UInt32(code))
    send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_equal(state.mode, EDITOR_MODE_PLAY)
    send(state, frame, EVENT_KEY, 32)
    assert_equal(state.mode, EDITOR_MODE_PAUSED)
    var before = state.ecs.sim_time
    send(state, frame, EVENT_KEY, 75, 0, 0, MOD_CTRL)
    for code in [115, 116, 101, 112]:
        send(state, frame, EVENT_TEXT_CHAR, UInt32(code))
    send(state, frame, EVENT_KEY, KEY_ENTER)
    assert_equal(state.mode, EDITOR_MODE_PAUSED)
    assert_true(state.ecs.sim_time > before)
    send(state, frame, EVENT_KEY, KEY_ESC)
    assert_equal(state.mode, EDITOR_MODE_EDIT)
    editor_world_destroy(state, _test_free_pages)
    _test_free_pages(mem, 16384 * 64)
    assert_equal(track[], track[unsafe_offset=1])
    _ = io.audio_table_ptr
    _trk_end(track)
