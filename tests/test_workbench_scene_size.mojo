"""Round-trip a valid snapshot whose scene header crosses the snapshot limit."""
from std.memory import OpaquePointer

from std.testing import assert_equal, assert_true
from abi.host import HostIoTable
from ecs.archetype import DEFAULT_MAX_ENTITIES, INVALID_ENTITY
from ecs.slab import COMP_DATA, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD
from ecs.world import ecs_get_telemetry, ecs_register_component, ecs_set_local_pos, ecs_spawn_dynamic_archetype_256
from scene.scene_runtime import scene_world_init
from sim_runtime.project_runtime import SIM_MAX_SNAP_BYTES
from test_core import _make_empty_frame, _test_alloc_pages, _test_free_pages, _trk_addr, _trk_begin, _trk_end
from vfs.archive import vfs_copy_bytes
from vfs.vfs import VFS_OK, VFS_ERR_OVERFLOW, MSCENE_MAX_SCHEMAS, MsceneCamera, mscene_required_size, mscene_save
from workbench.play_session import scene_load_default, scene_save_default
from workbench.state import EditorWorldState
from workbench.undo import undo_destroy


def write_scene(
    path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin], size: UInt64, flags: UInt32,
) abi("C") -> Int32:
    var file = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_trk_addr() + 64)
    if size > mscene_required_size(MSCENE_MAX_SCHEMAS, SIM_MAX_SNAP_BYTES): return -1
    file[unsafe_offset=1] = size
    vfs_copy_bytes(file[], UInt64(Int(data)), size)
    return 0


def read_scene(
    path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[MutUntrackedOrigin],
    cap: UInt64, size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    var file = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=_trk_addr() + 64)
    size[] = file[unsafe_offset=1]
    if size[] > cap: return -2
    vfs_copy_bytes(UInt64(Int(data)), file[], size[])
    return 0


def main() raises:
    var tracker = _trk_begin()
    var capacity = mscene_required_size(MSCENE_MAX_SCHEMAS, SIM_MAX_SNAP_BYTES)
    var memory = _test_alloc_pages(capacity, 64).value()
    var file = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=_trk_addr() + 64)
    file[] = UInt64(Int(memory))
    file[unsafe_offset=1] = 0  # No scene file yet. The tracker block is not zeroed past its header.
    var io = HostIoTable(read_scene, write_scene, 0, 0, 0)
    var frame = _make_empty_frame()
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var state = EditorWorldState()
    assert_equal(scene_world_init(state.ecs, _test_alloc_pages, 0, DEFAULT_MAX_ENTITIES, _test_free_pages), Int32(0))
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_VELOCITY | COMP_DATA
    # 60,786 rows of 1,104 bytes leave 1,024 bytes in the snapshot budget.
    var cid = ecs_register_component(state.ecs.raw_mut(), _test_alloc_pages, 0xAA01, 1056, 16)
    assert_equal(cid, 64)
    var last = INVALID_ENTITY
    for _ in range(60786):
        last = ecs_spawn_dynamic_archetype_256(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, mask, 1)
    assert_true(last != INVALID_ENTITY)
    ecs_set_local_pos(state.ecs.raw_mut(), last, 7, 0, 0)
    assert_equal(scene_save_default(state, frame, _test_alloc_pages, _test_free_pages), VFS_OK)
    assert_true(file[unsafe_offset=1] > SIM_MAX_SNAP_BYTES)
    ecs_set_local_pos(state.ecs.raw_mut(), last, 99, 0, 0)
    assert_equal(scene_load_default(state, frame, _test_alloc_pages, _test_free_pages), VFS_OK)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), last).local_x, Float32(7))
    # A shorter schema table must not let an oversized snapshot consume its spare space.
    var size = SIM_MAX_SNAP_BYTES + 1
    var extra = _test_alloc_pages(size, 64).value()
    var blob = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(extra))
    var dest = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(memory))
    assert_equal(mscene_save(MsceneCamera.default(), 0, 0, None, 0, blob, size, dest, capacity, file[unsafe_offset=1]), VFS_OK)
    _test_free_pages(extra, size)
    assert_equal(scene_load_default(state, frame, _test_alloc_pages, _test_free_pages), VFS_ERR_OVERFLOW)
    assert_equal(ecs_get_telemetry(state.ecs.raw(), last).local_x, Float32(7))
    undo_destroy(state.undo, _test_free_pages)
    state.ecs.destroy_in_place()
    _test_free_pages(memory, capacity)
    _ = io.audio_table_ptr
    assert_equal(tracker[], tracker[unsafe_offset=1])
    _trk_end(tracker)
