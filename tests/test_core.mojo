from std.benchmark import keep
from std.memory import OpaquePointer
from std.ffi import external_call
from std.math import cos, sin
from std.testing import assert_equal, assert_true, assert_almost_equal, TestSuite
from std.utils import StaticTuple
from abi.host import (
    FrameState,
    GpuTelemetry,
    HostIoTable,
    InputEvent,
    VkCaps,
    EVENT_KEY,
    EVENT_KEY_UP,
    EVENT_POINTER_BTN,
    FRAME_FLAG_CAMERA_WRITTEN,
    FRAME_FLAG_SHOW_GUIDES_OVERLAY,
    KEY_ESC,
    KEY_F1,
    KEY_F11,
    MOD_CTRL,
    MOUSE_LEFT,
    MOUSE_RELEASE_BIT,
    VK_CAP_REBAR,
    verify_abi_sizes,
)
from math.vec import Vec2f, Vec3f, TileF32, clarberg_oct_encode, clarberg_oct_decode, pack_rgb9e5
from ecs import Entity, World
from ecs.registry import (
    STORAGE_TABLE_BLOB,
    STORAGE_SPARSE_SET,
    CompMask128,
    EventRecord,
    EventReader,
    schedule_add_system,
    schedule_build,
)
from ecs.sparse_rel import (
    REL_FLAG_EXCLUSIVE,
    REL_FLAG_ON_DELETE_REMOVE,
    REL_FLAG_ON_DELETE_CASCADE,
    WILDCARD_TARGET,
)
from ecs.slab import (
    COMP_TRANSFORM,
    COMP_VELOCITY,
    COMP_WORLD,
    COMP_RENDER,
    COMP_HIERARCHY,
    COMP_DATA,
    SLAB_SMALL_BYTES,
    SLAB_SMALL_2K_BYTES,
    SLAB_MEDIUM_BYTES,
    SLAB_LARGE_BYTES,
    ColumnDirtyMasks,
    tag_bit,
    select_slab_bytes,
    integrate_position_soa_tile,
    pop_next_dirty_tile,
)
from ecs.archetype import (
    INVALID_ENTITY,
    CMD_REMOVE_COMP,
    CMD_SET_POS,
    CMD_DESPAWN,
    CMD_SPAWN,
    OBS_ON_REMOVE,
    OBS_ON_SET,
    entity_index,
    entity_generation,
)
from ecs.query import (
    SYS_INTEGRATE_READ,
    SYS_INTEGRATE_WRITE,
    SYS_PROPAGATE_READ,
    SYS_PROPAGATE_WRITE,
    SYS_GPU_FLUSH_READ,
    SYS_GPU_FLUSH_WRITE,
    can_run_in_parallel,
    sincos_tile,
    query_changed_since_epoch,
    query_dynamic_blobs_update,
    query_frag_data_scale,
    query_integrate_pos_vel_simd,
)
from ecs.world import (
    EcsWorld,
    ecs_add_relation,
    ecs_advance_epoch,
    ecs_cmd_flush,
    ecs_cmd_push,
    ecs_cmd_push_worker,
    ecs_despawn,
    ecs_despawn_recursive,
    ecs_ensure_cmd_buffers,
    ecs_events_swap_frame,
    ecs_get_dynamic_blob,
    ecs_get_local_x_fast,
    ecs_get_pos_checked,
    ecs_get_resource,
    ecs_get_sparse_component,
    ecs_get_telemetry,
    ecs_has_relation,
    ecs_is_alive,
    ecs_make_query_cache,
    ecs_make_schedule,
    ecs_propagate_waves,
    ecs_query_relation_targets,
    ecs_read_events,
    ecs_register_component,
    ecs_register_event_channel,
    ecs_register_observer,
    ecs_register_relation,
    ecs_register_resource,
    ecs_register_typed,
    ecs_remove_sparse_component,
    ecs_reparent,
    ecs_resource_changed_since,
    ecs_schedule_run,
    ecs_send_event,
    ecs_set_dynamic_blob,
    ecs_set_local_pos,
    ecs_set_resource,
    ecs_set_sparse_component,
    ecs_set_typed,
    ecs_spawn_archetype,
    ecs_spawn_batch_from_buffers,
    ecs_spawn_dynamic_archetype,
    ecs_transition_comp_id,
    ecs_transition_component,
    ecs_world_destroy,
    ecs_world_init,
    ecs_world_snapshot_load,
    ecs_world_snapshot_save,
    verify_ecs_layouts,
)
from scene.scene_prefabs import (
    PREFAB_AMBER,
    PREFAB_EMERALD,
    PREFAB_MONOLITH,
    PREFAB_PEDESTAL,
    scene_populate_default_scene,
    scene_spawn_from_prefab,
)
from scene.scene_runtime import scene_step_simulation, scene_world_init
from scene.scene_state import scene_root, scene_sim_running, scene_state_get, scene_state_set
from renderer.planner import (
    CameraDataGPU,
    DirtyXformPacket,
    build_orbit_camera_gpu,
    build_ortho_2d_camera_gpu,
    project_world_to_screen,
    rhi_pack_dirty_xform_packets,
    rhi_step_and_sync,
    verify_rhi_layouts,
)
from sirius.light_guide import LightGuideCell, PathThroughput, make_spatial_guide_key, verify_sirius_layouts
from ui.ui import UI_ATLAS_H, UI_ATLAS_W, UI_CURSOR_DEFAULT, UIPrimitive, rgba8, verify_all_ui_layouts
from vfs.vfs import VFS_OK, verify_vfs_layouts
from std.sys import size_of
from workbench.ai_bridge import ai_execute_tool_json
from workbench.commands import (
    CMD_ATTACH_SCENE_COMP,
    CMD_AUDIO_BAKE_FDTD,
    CMD_AUDIO_IMPACT,
    CMD_CHECKPOINT_RESTORE,
    CMD_CHECKPOINT_SAVE,
    CMD_DELETE,
    CMD_ERR_NON_FINITE,
    CMD_ERR_PIE_ACTIVE,
    CMD_ERR_WRITES_LOCKED,
    CMD_FLAG_HAS_SCALE,
    CMD_FLAG_HAS_X,
    CMD_FLAG_HAS_Y,
    CMD_FLAG_HAS_YAW,
    CMD_FLAG_HAS_Z,
    CMD_FLAG_NON_UNIFORM_SCALE,
    CMD_FOCUS_SELECTED,
    CMD_PLAY_STOP,
    CMD_PLAY_TOGGLE,
    CMD_REDO,
    CMD_SET_TRANSFORM,
    CMD_SPAWN as ED_CMD_SPAWN,
    CMD_SET_VISIBILITY,
    CMD_SPAWN_PRIMITIVE,
    CMD_SRC_AGENT,
    CMD_SRC_HUMAN,
    CMD_UNDO,
    EditorCommand,
    editor_dispatch_command,
)
from scene.scene_components import PRIM_CAMERA, PRIM_POINT_LIGHT, PRIM_SPHERE
from workbench.state import (
    BOTTOM_TAB_ASSETS,
    BOTTOM_TAB_CONSOLE,
    EDITOR_MODE_EDIT,
    EDITOR_MODE_PAUSED,
    EDITOR_MODE_PLAY,
    GIZMO_AXIS_X,
    GIZMO_MODE_MOVE,
    GIZMO_MODE_ROTATE,
    GIZMO_MODE_SCALE,
    TREE_FILTER_ALL,
    TREE_FILTER_CAM,
    TREE_FILTER_LIGHT,
    VIEW_MODE_2D,
    VIEW_MODE_3D,
    VIS_ENTITY_EDITOR_GIZMO_BIT,
    VIS_ENTITY_GPU_SWARM_BIT,
    EditorWorldState,
    UndoStack,
    editor_cycle_accent,
    editor_log_count,
    editor_toggle_expanded,
    fmt_i32,
)
from workbench.undo import (
    undo_apply_redo,
    undo_apply_undo,
    undo_can_redo,
    undo_can_undo,
    undo_capture_baseline,
    undo_destroy,
    undo_push,
    undo_seal_coalesce,
)
from workbench.play_session import (
    pie_enter,
    pie_step_physics,
    pie_stop,
    pie_toggle_pause,
    scene_load_mscene_path,
    scene_save_mscene_path,
)
from workbench.scene_tree import (
    TreeRow,
    build_scene_tree_dfs,
    scene_is_hidden,
)
from workbench.inspector import inspector_read_field_f32, inspector_write_field_f32
from workbench.gizmos import is_picked_gpu_swarm, resolve_picked_entity, resolve_picked_gizmo_axis
from workbench.app import editor_world_destroy, editor_world_init, step_workbench_world
from workbench.workspace_io import WORKSPACE_LAYOUT_BYTES


# Exact PAL alloc/free leak tracker for freestanding Mojo tests
def _trk_env_key() -> List[UInt8]:
    var k = List[UInt8](capacity=24)
    var b = String("MALPHAS_CORE_TRK").as_bytes()
    for i in range(len(b)):
        k.append(b[i])
    k.append(0)
    return k^


def _trk_addr() -> Int:
    var key = _trk_env_key()
    var kp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(key.unsafe_ptr()))
    var val_addr = external_call["getenv", Int](kp)
    keep(key)
    if val_addr == 0:
        return 0
    var val = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=val_addr)
    var addr: UInt64 = 0
    var i = 0
    while True:
        var ch = val[unsafe_offset=i]
        if ch == 0:
            break
        addr = addr * 10 + UInt64(ch - 48)
        i += 1
    return Int(addr)


comptime MOCK_FILE_CAP: UInt64 = 262144


def _trk_begin() -> Pointer[UInt64, MutUntrackedOrigin]:
    var blk_op = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(64), UInt64(64) + MOCK_FILE_CAP)
    var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(blk_op))
    for i in range(8):
        blk[unsafe_offset=i] = 0
    var tmp = UInt64(Int(blk))
    var rev = StaticTuple[UInt8, 32](fill=0)
    var buf = StaticTuple[UInt8, 32](fill=0)
    var n = 0
    while tmp > 0:
        rev[n] = UInt8(48 + (tmp % 10))
        tmp //= 10
        n += 1
    for i in range(n):
        buf[i] = rev[n - 1 - i]
    buf[n] = 0
    var key = _trk_env_key()
    var kp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(key.unsafe_ptr()))
    var vp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=buf)))
    _ = external_call["setenv", Int32](kp, vp, Int32(1))
    keep(key)
    keep(buf)
    return blk


def _trk_end(blk: Pointer[UInt64, MutUntrackedOrigin]):
    var key = _trk_env_key()
    var kp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(key.unsafe_ptr()))
    _ = external_call["unsetenv", Int32](kp)
    keep(key)
    external_call["free", NoneType](OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(blk)))


# Tracker block slots: [0] allocs [1] frees [2] bytes_alloc [3] bytes_freed [4] mock file len
# [5] fault-inject: fail allocs >= N bytes [6] live-pointer table addr [7] double/foreign frees
comptime TRK_LIVE_CAP: Int = 8192


def _test_alloc_pages(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var tr0 = _trk_addr()
    if tr0 != 0:
        var fail_at = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr0)[unsafe_offset=5]
        if fail_at != 0 and size_bytes >= fail_at:
            return None
    var align = max(UInt64(align_bytes), UInt64(64))
    var eff_size = (size_bytes + align - 1) & ~(align - 1)
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](align, eff_size)
    var bp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(p))
    for i in range(Int(eff_size)):
        bp[unsafe_offset=i] = 0
    var tr = _trk_addr()
    if tr != 0:
        var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr)
        blk[unsafe_offset=0] += 1
        blk[unsafe_offset=2] += size_bytes
        if blk[unsafe_offset=6] != 0:
            var live = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(blk[unsafe_offset=6]))
            for i in range(TRK_LIVE_CAP):
                if live[unsafe_offset=i] == 0:
                    live[unsafe_offset=i] = UInt64(Int(p))
                    break
    return p


def _test_free_pages(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C"):
    var tr = _trk_addr()
    if tr != 0:
        var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr)
        blk[unsafe_offset=1] += 1
        blk[unsafe_offset=3] += size_bytes
        if blk[unsafe_offset=6] != 0:
            var live = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(blk[unsafe_offset=6]))
            var found = False
            for i in range(TRK_LIVE_CAP):
                if live[unsafe_offset=i] == UInt64(Int(ptr)):
                    live[unsafe_offset=i] = 0
                    found = True
                    break
            if not found:
                blk[unsafe_offset=7] += 1
                return
    external_call["free", NoneType](ptr)


def _spawn_spread(mut world: EcsWorld, count: Int, mask: UInt64, velocity: Vec3f, mut first: UInt64) -> Int:
    """Spawns a row of entities with distinct positions and one velocity."""
    var positions = List[Float32](capacity=count * 3)
    var velocities = List[Float32](capacity=count * 3)
    var ids = List[UInt64](length=count, fill=0)
    for i in range(count):
        positions.extend([Float32(i) * 0.01, Float32(i) * 0.02, Float32(i) * 0.03])
        velocities.extend([velocity.x, velocity.y, velocity.z])
    var spawned = ecs_spawn_batch_from_buffers(
        world, _test_alloc_pages, _test_free_pages, count, mask, UInt64(Int(positions.unsafe_ptr())),
        UInt64(Int(velocities.unsafe_ptr())), UInt64(Int(ids.unsafe_ptr())),
    )
    keep(positions)
    keep(velocities)
    keep(ids)
    first = ids[0]
    return spawned


# Pure in-memory mock file I/O backed by _trk_begin block[64..64+256KiB] (zero disk / zero fopen)
def _is_recovery_copy(path_cstr: Pointer[UInt8, ImmAnyOrigin]) -> Bool:
    """The one-file mocks model the scene file only, never its recovery copy."""
    var n = 0
    while path_cstr[unsafe_offset=n] != 0:
        n += 1
    var suffix = StaticString(".recovery").as_bytes()
    if n < len(suffix):
        return False
    for i in range(len(suffix)):
        if path_cstr[unsafe_offset=n - len(suffix) + i] != suffix[i]:
            return False
    return True


def _mock_write_file(
    path_cstr: Pointer[UInt8, ImmAnyOrigin],
    data_ptr: OpaquePointer[ImmAnyOrigin],
    byte_count: UInt64,
    flags: UInt32,
) abi("C") -> Int32:
    if _is_recovery_copy(path_cstr):
        return 0
    var tr = _trk_addr()
    if tr == 0 or byte_count > MOCK_FILE_CAP:
        return -1
    var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr)
    blk[unsafe_offset=4] = byte_count
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=tr + 64)
    var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(data_ptr))
    for i in range(Int(byte_count)):
        dst[unsafe_offset=i] = src[unsafe_offset=i]
    _ = path_cstr[unsafe_offset=0]
    _ = flags
    return 0


def _mock_read_file(
    path_cstr: Pointer[UInt8, ImmAnyOrigin],
    out_buf: OpaquePointer[MutUntrackedOrigin],
    max_bytes: UInt64,
    out_size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    if _is_recovery_copy(path_cstr):
        return -1
    var tr = _trk_addr()
    if tr == 0:
        return -1
    var blk = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=tr)
    var n = blk[unsafe_offset=4]
    if n == 0 or n > max_bytes:
        return -2
    var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=tr + 64)
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(out_buf))
    for i in range(Int(n)):
        dst[unsafe_offset=i] = src[unsafe_offset=i]
    out_size[] = n
    _ = path_cstr[unsafe_offset=0]
    return 0


def _make_empty_frame() -> FrameState:
    return FrameState(
        0, 0.016, 0.0, 1280, 720, 1.0, 0, 0.0, 0.0, 0, 0, 0, 1, 1, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 16384, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0,
    )


def test_binary_layouts() raises:
    verify_abi_sizes()
    verify_ecs_layouts()
    verify_rhi_layouts()
    verify_sirius_layouts()
    verify_vfs_layouts()
    verify_all_ui_layouts()
    assert_equal(select_slab_bytes(4, 24), 1024)
    assert_equal(select_slab_bytes(80, 24), 4096)
    assert_equal(select_slab_bytes(400, 24), 16384)
    assert_true(not can_run_in_parallel[SYS_INTEGRATE_READ, SYS_INTEGRATE_WRITE, SYS_PROPAGATE_READ, SYS_PROPAGATE_WRITE]())
    assert_true(can_run_in_parallel[SYS_GPU_FLUSH_READ, SYS_GPU_FLUSH_WRITE, SYS_GPU_FLUSH_READ, SYS_GPU_FLUSH_WRITE]())


def test_soa_tile_and_dual_dirty_masks() raises:
    var px = TileF32(1.0); var py = TileF32(2.0); var pz = TileF32(3.0)
    var vx = TileF32(4.0); var vy = TileF32(-2.0); var vz = TileF32(0.5)
    var dirty = ColumnDirtyMasks(0, 0)

    integrate_position_soa_tile(px, py, pz, vx, vy, vz, 0.5, dirty, 3)
    assert_almost_equal(px[0], Float32(3.0), atol=1e-6)
    assert_almost_equal(py[7], Float32(1.0), atol=1e-6)
    assert_almost_equal(pz[4], Float32(3.25), atol=1e-6)

    var m = dirty.changed_sim_mask
    assert_equal(pop_next_dirty_tile(m), 3)
    assert_equal(m, UInt64(0))
    dirty.clear_sim()
    assert_equal(dirty.changed_sim_mask, UInt64(0))
    assert_equal(dirty.changed_editor_mask, UInt64(1) << 3)


def test_clarberg_roundtrip_and_furnace_unbiasedness() raises:
    var dirs = [
        Vec3f(0.3, -0.7, 0.648074).normalized(),
        Vec3f(-0.8, 0.2, -0.565685).normalized(),
        Vec3f(0.0, 0.0, 1.0),
        Vec3f(0.0, 0.0, -1.0),
    ]
    for i in range(4):
        var d = dirs[i]
        var rt = clarberg_oct_decode(clarberg_oct_encode(d))
        assert_true(d.dot(rt) > 0.9999)

    var bins = SIMD[DType.uint8, 16](1, 3, 2, 1, 4, 255, 42, 2, 1, 18, 9, 1, 2, 1, 190, 5)
    var key = make_spatial_guide_key(Vec3f(1.2, 0.5, -3.4), Vec3f(0.0, 1.0, 0.0), 0.25, 0)
    assert_equal(key & 1, UInt64(1))

    var cell = LightGuideCell(key, 64, 1, bins, pack_rgb9e5(1.5, 0.8, 0.3))
    var acc: Float64 = 0.0
    comptime N_SAMPLES = 1048576
    for i in range(N_SAMPLES):
        var fi = Float64(i)
        var u_sel = (fi * 0.6180339887498949 + 0.5 / Float64(N_SAMPLES)) % 1.0
        var u1 = Float32((fi * 0.7548776662466927 + 0.25) % 1.0)
        var u2 = Float32((fi * 0.5698402909980532 + 0.75) % 1.0)
        var guide_pdf: Float32 = 0.0
        if u_sel < 0.75:
            var d = cell.sample_direction(u1, u2, guide_pdf)
            if i < 4096:
                assert_almost_equal(guide_pdf, cell.eval_pdf(d), atol=1e-5)
        else:
            var d = clarberg_oct_decode(Vec2f(u1, u2))
            guide_pdf = cell.eval_pdf(d)
        var mix_pdf = 0.75 * guide_pdf + 0.25 * Float32(0.07957747154594767)
        acc += Float64(0.07957747154594767) / Float64(mix_pdf)

    assert_true(abs(acc / Float64(N_SAMPLES) - 1.0) < 1e-4)
    var tp = PathThroughput(Vec3f(12.0, 8.0, 4.0), Vec3f(0.8, 0.8, 0.8))
    assert_almost_equal(tp.rr_survival_prob(), Float32(0.8), atol=1e-4)


def test_ecs_slabs_edge_transitions_and_rhi_192b() raises:
    var ecs = EcsWorld.empty()
    assert_equal(scene_world_init(ecs, _test_alloc_pages, 0), Int32(0))

    var root = scene_spawn_from_prefab(ecs, _test_alloc_pages, _test_free_pages, PREFAB_PEDESTAL, INVALID_ENTITY, 1.0, 2.0, 3.0)
    var child = scene_spawn_from_prefab(ecs, _test_alloc_pages, _test_free_pages, PREFAB_MONOLITH, root, 0.5, 1.0, -0.5)
    var grand = scene_spawn_from_prefab(ecs, _test_alloc_pages, _test_free_pages, PREFAB_MONOLITH, child, 0.25, 0.5, 0.25)

    var t_child = ecs_get_telemetry(ecs, child)
    var t_grand = ecs_get_telemetry(ecs, grand)
    assert_equal(t_child.archetype_idx, t_grand.archetype_idx)
    assert_equal(t_child.depth_level, UInt32(1))
    assert_equal(t_grand.depth_level, UInt32(2))
    assert_equal(t_child.slab_bytes, UInt32(SLAB_SMALL_2K_BYTES))

    # Typed 192B FrameState UploadRing + Camera sync
    var pkts = List[DirtyXformPacket](capacity=512)
    for _ in range(512):
        pkts.append(DirtyXformPacket(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    var cams = [CameraDataGPU.identity()]
    var frame = _make_empty_frame()
    frame.upload_ring_ptr = UInt64(Int(pkts.unsafe_ptr()))
    frame.upload_ring_capacity = 512
    frame.camera_gpu_ptr = UInt64(Int(cams.unsafe_ptr()))

    rhi_step_and_sync(ecs, frame, 720.0, 682.0, None, False)
    var g_after = ecs_get_telemetry(ecs, grand)
    assert_almost_equal(g_after.world_x, Float32(1.75), atol=1e-5)
    assert_almost_equal(g_after.world_y, Float32(3.50), atol=1e-5)
    assert_almost_equal(g_after.world_z, Float32(2.75), atol=1e-5)
    assert_equal(frame.dirty_packet_count, UInt32(3))
    assert_equal(frame.active_entity_count, UInt32(3))
    assert_true(pkts[0].entity_id != 0 and pkts[0].sphere_r > 0.0)
    assert_true((frame.frame_flags & FRAME_FLAG_CAMERA_WRITTEN) != 0)

    # Clean second frame emits 0 packets (O(0) CTZ skip)
    frame.frame_index = 1
    rhi_step_and_sync(ecs, frame, 720.0, 682.0, None, False)
    assert_equal(ecs.last_flushed_tiles, UInt32(0))
    assert_equal(frame.dirty_packet_count, UInt32(0))

    # Moving root cascades through Depth 0 -> Depth 1 -> Depth 2
    ecs_set_local_pos(ecs, root, 3.0, 2.0, 3.0)
    frame.frame_index = 2
    rhi_step_and_sync(ecs, frame, 720.0, 682.0, None, False)
    assert_almost_equal(ecs_get_telemetry(ecs, grand).world_x, Float32(3.75), atol=1e-5)
    assert_equal(frame.dirty_packet_count, UInt32(3))

    # Edge-cached O(1) archetype transition + generational reuse + slab promotion
    var orig_arch = ecs_get_telemetry(ecs, child).archetype_idx
    assert_true(ecs_transition_component(ecs, _test_alloc_pages, _test_free_pages, child, COMP_VELOCITY, 1))
    assert_equal(ecs_get_telemetry(ecs, child).has_velocity, UInt32(0))
    assert_true(ecs_transition_component(ecs, _test_alloc_pages, _test_free_pages, child, COMP_VELOCITY, 0))
    assert_equal(ecs_get_telemetry(ecs, child).archetype_idx, orig_arch)

    var old_idx = entity_index(grand)
    var old_gen = entity_generation(grand)
    assert_true(ecs_despawn(ecs, grand))
    var respawned = scene_spawn_from_prefab(ecs, _test_alloc_pages, _test_free_pages, PREFAB_AMBER, root, 0.0, 0.0, 0.0)
    assert_equal(entity_index(respawned), old_idx)
    assert_equal(entity_generation(respawned), old_gen + 1)

    var last_amber = respawned
    for i in range(260):
        last_amber = scene_spawn_from_prefab(ecs, _test_alloc_pages, _test_free_pages, PREFAB_AMBER, INVALID_ENTITY, Float32(i), 0.0, 0.0)
    assert_true(ecs.total_promotions >= 2)
    assert_equal(ecs_get_telemetry(ecs, last_amber).slab_bytes, UInt32(SLAB_LARGE_BYTES))
    assert_true(cams[0].m11 < 0.0)
    keep(pkts)
    keep(cams)

    # 32-bit gpu_slot > 65,535 check via rhi_pack_dirty_xform_packets
    var ecs_big = EcsWorld.empty()
    assert_equal(scene_world_init(ecs_big, _test_alloc_pages, 0, 70000, _test_free_pages), Int32(0))
    var first_big: UInt64 = 0
    assert_equal(_spawn_spread(ecs_big, 66000, COMP_TRANSFORM | COMP_WORLD | COMP_RENDER, Vec3f(0.0, 0.0, 0.0), first_big), 66000)
    var big_ring = List[DirtyXformPacket](capacity=66000)
    for _ in range(66000):
        big_ring.append(DirtyXformPacket(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
    var emitted_big = rhi_pack_dirty_xform_packets(
        ecs_big.archetypes(), Int(ecs_big.archetype_count),
        Pointer[DirtyXformPacket, MutUntrackedOrigin](unsafe_from_address=Int(big_ring.unsafe_ptr())),
        66000, 70000,
    )
    assert_equal(emitted_big, UInt32(66000))
    assert_equal(big_ring[65999].gpu_slot, UInt32(65999))
    keep(big_ring)
    ecs_world_destroy(ecs_big, _test_free_pages)
    ecs_world_destroy(ecs, _test_free_pages)


@fieldwise_init
struct CustomPointLight(Copyable, Movable, TrivialRegisterPassable):
    var intensity: Float32
    var radius: Float32


def test_godot_workbench_undo_pie_mscene_dfs_inspector_gizmo_and_pick_drain() raises:
    var trk = _trk_begin()
    # 1. Init Godot-class Workbench + verify embedded 256x128 SDF atlas upload + UI primitives
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages, 0), Int32(0))
    assert_true(state.ui_atlas_ptr != 0)
    assert_equal(state.ecs.entity_count(), 4)

    var prims = List[UIPrimitive](capacity=16384)
    for _ in range(16384):
        prims.append(UIPrimitive.panel(0.0, 0.0, 0.0, 0.0, 0, 0, 0, 0))
    var prim_ptr = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(prims.unsafe_ptr()))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    var frame = _make_empty_frame()
    frame.ui_primitives_ptr = UInt64(Int(prim_ptr))

    frame.ui_primitive_count = step_workbench_world(
        state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False
    )
    assert_true(frame.ui_primitive_count > 80)
    assert_equal(frame.ui_atlas_dirty, (UInt32(UI_ATLAS_H) << 16) | UInt32(UI_ATLAS_W))
    assert_equal(frame.cursor_shape, UI_CURSOR_DEFAULT)
    assert_equal(frame.ui_atlas_rgba_ptr, state.ui_atlas_ptr)
    assert_true(frame.vp_w >= 400 and frame.vp_h >= 400)
    assert_equal(frame.request_idle_wait, UInt32(0))
    frame.ui_atlas_dirty = 0

    # 2. Exact-handle binary snapshot Undo/Redo + merge-key coalescing during continuous drags
    var orig_sel = state.selected_entity_id
    var spawned = editor_dispatch_command(state, frame, EditorCommand.make(ED_CMD_SPAWN), _test_alloc_pages, _test_free_pages).entity_id
    assert_true(state.ecs.is_alive(Entity.from_raw(spawned)))
    var sp_idx = entity_index(spawned)
    var sp_gen = entity_generation(spawned)
    var sp_x0 = ecs_get_telemetry(state.ecs.raw(), spawned).local_x

    # Coalesced 2-step continuous drag collapses into 1 Undo entry
    ecs_set_local_pos(state.ecs.raw_mut(), spawned, sp_x0 + 1.0, 0.5, 0.0)
    assert_true(undo_push(state.undo, state.ecs, spawned, _test_alloc_pages, _test_free_pages, 0xCAFE))
    ecs_set_local_pos(state.ecs.raw_mut(), spawned, sp_x0 + 3.25, 0.5, 0.0)
    assert_true(undo_push(state.undo, state.ecs, spawned, _test_alloc_pages, _test_free_pages, 0xCAFE))
    undo_seal_coalesce(state.undo)

    # Delete entity, then Undo restores EXACT (index, generation) & dragged position
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_DELETE), _test_alloc_pages, _test_free_pages).ok)
    assert_true(not state.ecs.is_alive(Entity.from_raw(spawned)))
    assert_true(undo_can_undo(state.undo))
    assert_true(undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, _test_alloc_pages, _test_free_pages))
    assert_true(state.ecs.is_alive(Entity.from_raw(spawned)))
    assert_equal(entity_index(state.selected_entity_id), sp_idx)
    assert_equal(entity_generation(state.selected_entity_id), sp_gen)
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), spawned).local_x, sp_x0 + 3.25, atol=1e-4)

    # Second Undo undoes BOTH coalesced drag steps back to sp_x0 in ONE step!
    assert_true(undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, _test_alloc_pages, _test_free_pages))
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), spawned).local_x, sp_x0, atol=1e-4)
    assert_true(undo_can_redo(state.undo))
    assert_true(undo_apply_redo(state.undo, state.ecs, state.selected_entity_id, _test_alloc_pages, _test_free_pages))
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), spawned).local_x, sp_x0 + 3.25, atol=1e-4)

    # Undo back to baseline (removes spawned)
    assert_true(undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, _test_alloc_pages, _test_free_pages))
    assert_true(undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, _test_alloc_pages, _test_free_pages))
    assert_equal(state.ecs.entity_count(), 4)
    assert_equal(state.selected_entity_id, orig_sel)

    # 3. Play-in-Editor (PIE) Sandbox: enter -> step SoA physics -> mutate -> pause -> stop restores exact authored world
    var authored_x = ecs_get_telemetry(state.ecs.raw(), orig_sel).local_x
    assert_true(pie_enter(state, _test_alloc_pages, _test_free_pages))
    assert_equal(state.mode, EDITOR_MODE_PLAY)
    assert_equal(scene_sim_running(state.ecs.raw()), UInt32(1))
    assert_true(state.physics.body_count >= 2)
    pie_step_physics(state, Float32(1.0 / 60.0))
    ecs_set_local_pos(state.ecs.raw_mut(), orig_sel, 99.5, 4.0, -3.0)
    var temp_play = editor_dispatch_command(state, frame, EditorCommand.make(ED_CMD_SPAWN), _test_alloc_pages, _test_free_pages).entity_id
    assert_true(state.ecs.is_alive(Entity.from_raw(temp_play)))
    pie_toggle_pause(state)
    assert_equal(state.mode, EDITOR_MODE_PAUSED)
    assert_equal(scene_sim_running(state.ecs.raw()), UInt32(0))
    assert_true(pie_stop(state, _test_alloc_pages, _test_free_pages))
    assert_equal(state.physics.storage_ptr, 0)
    assert_equal(state.mode, EDITOR_MODE_EDIT)
    assert_equal(state.ecs.entity_count(), 4)
    assert_true(not state.ecs.is_alive(Entity.from_raw(temp_play)))
    assert_true(state.ecs.is_alive(Entity.from_raw(orig_sel)))
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), orig_sel).local_x, authored_x, atol=1e-5)

    # 4. .mscene Save/Load via mock HostIoTable (exact handles + camera + Sirius flags)
    var io_tbl = HostIoTable(_mock_read_file, _mock_write_file, 0, 0, 0)
    frame.io_table_ptr = UInt64(Int(Pointer(to=io_tbl)))
    ecs_set_local_pos(state.ecs.raw_mut(), orig_sel, 7.25, 2.5, -1.5)
    var st_save = scene_state_get(state.ecs.raw())
    st_save.cam_yaw = 1.25
    st_save.cam_target_x = 3.5
    scene_state_set(state.ecs.raw_mut(), st_save)
    frame.sirius_guiding_enabled = 0
    var path_str = String("/tmp/malphas_test_workbench.mscene\0")
    var path_ptr = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(path_str.as_bytes().unsafe_ptr()))
    assert_equal(scene_save_mscene_path(state, frame, _test_alloc_pages, _test_free_pages, path_ptr), VFS_OK)

    # Scramble scene & camera, then Load .mscene back
    ecs_set_local_pos(state.ecs.raw_mut(), orig_sel, -10.0, 0.0, 0.0)
    var st_scr = scene_state_get(state.ecs.raw())
    st_scr.cam_yaw = 0.0
    st_scr.cam_target_x = 0.0
    scene_state_set(state.ecs.raw_mut(), st_scr)
    frame.sirius_guiding_enabled = 1
    assert_equal(scene_load_mscene_path(state, frame, _test_alloc_pages, _test_free_pages, path_ptr), VFS_OK)
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), orig_sel).local_x, Float32(7.25), atol=1e-5)
    var st_loaded = scene_state_get(state.ecs.raw())
    assert_almost_equal(st_loaded.cam_yaw, Float32(1.25), atol=1e-5)
    assert_almost_equal(st_loaded.cam_target_x, Float32(3.5), atol=1e-5)
    assert_equal(frame.sirius_guiding_enabled, UInt32(0))
    keep(path_str)

    # 5. DFS Pre-Order Scene Tree across multi-branch hierarchy (root -> A -> {A1, A2}, root -> B -> {B1})
    var br_a = scene_spawn_from_prefab(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, PREFAB_MONOLITH, scene_root(state.ecs.raw()), 1.0, 0.0, 0.0)
    var br_b = scene_spawn_from_prefab(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, PREFAB_EMERALD, scene_root(state.ecs.raw()), 2.0, 0.0, 0.0)
    var a1 = scene_spawn_from_prefab(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, PREFAB_AMBER, br_a, 0.5, 0.0, 0.0)
    var b1 = scene_spawn_from_prefab(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, PREFAB_AMBER, br_b, 0.5, 0.0, 0.0)
    var a2 = scene_spawn_from_prefab(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, PREFAB_AMBER, br_a, 1.0, 0.0, 0.0)

    var rows_arr = Array[TreeRow, 64](fill=TreeRow.empty())
    var rows_p = Pointer[TreeRow, MutUntrackedOrigin](unsafe_from_address=Int(rows_arr.unsafe_ptr()))
    var empty_s = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=state.tree_search_buf)))
    var n_rows = build_scene_tree_dfs(state.ecs, state.collapsed_bits, empty_s, 0, rows_p, 64)
    assert_equal(n_rows, 9)
    # Verify A1 and A2 appear immediately after A and BEFORE B (true DFS pre-order, not BFS depth buckets!)
    var pos_a = -1; var pos_a1 = -1; var pos_a2 = -1; var pos_b = -1; var pos_b1 = -1
    for i in range(n_rows):
        var reid = rows_p[unsafe_offset=i].entity_id
        if reid == br_a: pos_a = i
        elif reid == a1: pos_a1 = i
        elif reid == a2: pos_a2 = i
        elif reid == br_b: pos_b = i
        elif reid == b1: pos_b1 = i
    assert_true(pos_a > 0 and pos_a1 == pos_a + 1 and pos_a2 == pos_a + 2 and pos_b == pos_a + 3 and pos_b1 == pos_b + 1)
    assert_equal(rows_p[unsafe_offset=pos_a1].depth, UInt16(2))

    # Collapse branch A -> A1, A2 hidden while B, B1 stay visible
    editor_toggle_expanded(state, br_a)
    var n_col = build_scene_tree_dfs(state.ecs, state.collapsed_bits, empty_s, 0, rows_p, 64)
    assert_equal(n_col, 7)
    keep(rows_arr)

    # 6. Dynamic FieldDesc Inspector on core cid=0 AND custom registered PlanarSchema[T]
    var cid_light = ecs_register_typed[CustomPointLight](state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages)
    assert_true(cid_light >= 64)
    assert_true(ecs_transition_comp_id(state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, br_a, cid_light, 0))
    assert_true(ecs_set_typed[CustomPointLight](state.ecs.raw_mut(), _test_alloc_pages, _test_free_pages, br_a, cid_light, CustomPointLight(12.5, 4.0)))
    var rd_int: Float32 = 0.0
    assert_true(inspector_read_field_f32(state.ecs, br_a, cid_light, 0, rd_int))
    assert_almost_equal(rd_int, Float32(12.5), atol=1e-5)
    assert_true(inspector_write_field_f32(state.ecs, br_a, cid_light, 0, 42.0))
    assert_true(inspector_read_field_f32(state.ecs, br_a, cid_light, 0, rd_int))
    assert_almost_equal(rd_int, Float32(42.0), atol=1e-5)
    assert_true(inspector_write_field_f32(state.ecs, br_a, 0, 1, 5.75))
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), br_a).local_y, Float32(5.75), atol=1e-5)

    # 7. 3D Gizmo projection + bit 31/30 pick filtering + pick_drain_frames=2 idle gate
    var cam = build_orbit_camera_gpu(16.0 / 9.0, 0.0, 0.0, 6.0, 1.0, 2.0, 3.0)
    var p_ctr = project_world_to_screen(cam, 1.0, 2.0, 3.0, 200.0, 40.0, 800.0, 450.0)
    var p_rx = project_world_to_screen(cam, 2.0, 2.0, 3.0, 200.0, 40.0, 800.0, 450.0)
    var p_uy = project_world_to_screen(cam, 1.0, 3.0, 3.0, 200.0, 40.0, 800.0, 450.0)
    assert_true(p_ctr.visible)
    assert_almost_equal(p_ctr.sx, Float32(600.0), atol=1e-2)
    assert_almost_equal(p_ctr.sy, Float32(265.0), atol=1e-2)
    assert_true(p_rx.sx > p_ctr.sx and p_uy.sy < p_ctr.sy)
    var far_cam = build_orbit_camera_gpu(16.0 / 9.0, 0.3, 0.2, 250.0)
    assert_true(project_world_to_screen(far_cam, 0.0, 0.72, 0.0, 200.0, 40.0, 800.0, 450.0).visible)

    assert_true(is_picked_gpu_swarm(UInt64(VIS_ENTITY_GPU_SWARM_BIT | 7)))
    assert_equal(resolve_picked_entity(state.ecs, UInt64(VIS_ENTITY_GPU_SWARM_BIT | 7)), INVALID_ENTITY)
    assert_equal(resolve_picked_gizmo_axis(UInt64(VIS_ENTITY_EDITOR_GIZMO_BIT | GIZMO_AXIS_X)), GIZMO_AXIS_X)
    assert_equal(resolve_picked_entity(state.ecs, UInt64(VIS_ENTITY_EDITOR_GIZMO_BIT | GIZMO_AXIS_X)), INVALID_ENTITY)

    # Click inside central viewport sets pick_drain_frames=2 and blocks idle sleep until drained
    var vp_cx = Float32(frame.vp_x) + Float32(frame.vp_w) * 0.25
    var vp_cy = Float32(frame.vp_y) + Float32(frame.vp_h) * 0.25
    var click_evs = [
        InputEvent(EVENT_POINTER_BTN, MOUSE_LEFT, vp_cx, vp_cy),
        InputEvent(EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, vp_cx, vp_cy),
    ]
    frame.frame_index = 2
    frame.input_count = 2
    frame.input_events_ptr = UInt64(Int(click_evs.unsafe_ptr()))
    _ = step_workbench_world(state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_equal(frame.pick_drain_frames, UInt32(2))
    assert_equal(frame.request_idle_wait, UInt32(0))

    # Simulate PAL decrementing pick_drain_frames over 2 frames -> then 0.0% idle gate activates!
    frame.input_count = 0
    frame.input_events_ptr = 0
    frame.pick_drain_frames = 1
    frame.frame_index = 3
    _ = step_workbench_world(state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_equal(frame.request_idle_wait, UInt32(0))

    frame.pick_drain_frames = 0
    frame.frame_index = 4
    _ = step_workbench_world(state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False)
    frame.frame_index = 5
    state.left_w += Float32(8.0)
    _ = step_workbench_world(state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_equal(frame.request_idle_wait, UInt32(1))
    assert_equal(trk[unsafe_offset=4], UInt64(WORKSPACE_LAYOUT_BYTES))  # The new layout was saved before the host sleeps
    keep(io_tbl)

    # Key 'L' wakes and toggles Sirius guide overlay
    var key_evs = [InputEvent(EVENT_KEY, 76, 0.0, 0.0)]
    frame.input_count = 1
    frame.input_events_ptr = UInt64(Int(key_evs.unsafe_ptr()))
    frame.frame_index = 6
    _ = step_workbench_world(state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_true((frame.frame_flags & FRAME_FLAG_SHOW_GUIDES_OVERLAY) != 0)

    # Key 'T' toggles Light Mode, accent cycling + Console drawer ('`') + Scene Tree visibility toggle
    var vp_h_closed = frame.vp_h
    var theme_evs = [InputEvent(EVENT_KEY, 84, 0.0, 0.0), InputEvent(EVENT_KEY, 96, 0.0, 0.0)]
    frame.input_count = 2
    frame.input_events_ptr = UInt64(Int(theme_evs.unsafe_ptr()))
    frame.frame_index = 7
    _ = step_workbench_world(state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_true(state.ui_ctx.theme.is_light)
    assert_equal(state.console_open, UInt32(1))
    assert_true(editor_log_count(state) >= 5)
    editor_cycle_accent(state)
    assert_equal(state.ui_ctx.theme.accent_id, UInt32(1))
    frame.input_count = 0
    frame.input_events_ptr = 0
    frame.frame_index = 8
    var light_prims = step_workbench_world(state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_true(light_prims > 100)
    assert_true(frame.vp_h < vp_h_closed)  # Console drawer resized viewport cleanly

    # Scene Tree eye toggle adds/removes COMP_DISABLED and pushes Undo
    assert_true(not scene_is_hidden(state, br_a))
    var hide = EditorCommand.make(CMD_SET_VISIBILITY)
    hide.entity_id = br_a
    assert_true(editor_dispatch_command(state, frame, hide, _test_alloc_pages, _test_free_pages).ok)
    assert_true(scene_is_hidden(state, br_a))
    assert_true(undo_apply_undo(state.undo, state.ecs, state.selected_entity_id, _test_alloc_pages, _test_free_pages))
    assert_true(not scene_is_hidden(state, br_a))

    # Signed Int32 formatter check (P2 #2)
    var ibuf = StaticTuple[UInt8, 16](fill=0)
    var ip = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=ibuf)))
    var in_len = 0
    fmt_i32(ip, in_len, 16, Int32(-42))
    assert_equal(in_len, 3)
    assert_equal(ibuf[0], UInt8(45))  # '-'
    assert_equal(ibuf[1], UInt8(52))  # '4'
    assert_equal(ibuf[2], UInt8(50))  # '2'
    keep(ibuf)

    keep(click_evs)
    keep(key_evs)
    keep(theme_evs)
    keep(prims)

    editor_world_destroy(state, _test_free_pages)
    # 8. Assert ZERO PAL leaks across full Workbench lifecycle (allocs == frees, bytes_alloc == bytes_freed)
    assert_true(trk[unsafe_offset=0] > 0)
    assert_equal(trk[unsafe_offset=0], trk[unsafe_offset=1])
    assert_equal(trk[unsafe_offset=2], trk[unsafe_offset=3])
    _trk_end(trk)


def _test_observer_cb(world_addr: UInt64, user_ctx: UInt64, entity_id: UInt64, cid_and_kind: UInt32) abi("C"):
    if user_ctx != 0:
        var cnt_p = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(user_ctx))
        cnt_p[] += 1
    _ = world_addr ^ entity_id ^ UInt64(cid_and_kind)


def _test_sched_sys(world_addr: UInt64, ctx_addr: UInt64, worker_id: UInt32, last_epoch: UInt32) abi("C"):
    if ctx_addr != 0:
        var p = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(ctx_addr))
        p[] += 1
    _ = world_addr ^ UInt64(worker_id) ^ UInt64(last_epoch)


def test_undo_snapshot_growth_oom_keeps_prior_entry() raises:
    var trk = _trk_begin()
    var live_op = external_call["calloc", OpaquePointer[MutUntrackedOrigin]](UInt64(TRK_LIVE_CAP), UInt64(8))
    trk[unsafe_offset=6] = UInt64(Int(live_op))
    var raw = EcsWorld.empty()
    assert_equal(ecs_world_init(raw, _test_alloc_pages, 8192, _test_free_pages), Int32(0))
    var ecs = World.from_raw(raw^)
    var first: UInt64 = 0
    _ = _spawn_spread(ecs.raw_mut(), 16, COMP_TRANSFORM | COMP_VELOCITY, Vec3f(1.0, 0.0, 0.0), first)
    var stack = UndoStack()

    # Baseline OOM: nothing leaks, stack stays empty
    trk[unsafe_offset=5] = 1
    assert_true(not undo_capture_baseline(stack, ecs, first, _test_alloc_pages, _test_free_pages))
    assert_equal(stack.count, Int32(0))
    trk[unsafe_offset=5] = 0
    assert_true(undo_capture_baseline(stack, ecs, first, _test_alloc_pages, _test_free_pages))
    assert_true(undo_push(stack, ecs, first, _test_alloc_pages, _test_free_pages, 0xD1))
    var e1 = stack.entries[1]
    assert_equal(e1.buf_cap, UInt64(65536))

    # Grow world past the 64 KiB slot, then fail the 128 KiB coalesce resize
    var more: UInt64 = 0
    _ = _spawn_spread(ecs.raw_mut(), 4000, COMP_TRANSFORM | COMP_VELOCITY, Vec3f(2.0, 0.0, 0.0), more)
    trk[unsafe_offset=5] = 131072
    assert_true(not undo_push(stack, ecs, more, _test_alloc_pages, _test_free_pages, 0xD1))
    var e1b = stack.entries[1]
    assert_equal(e1b.buf_ptr, e1.buf_ptr)
    assert_equal(e1b.byte_len, e1.byte_len)
    trk[unsafe_offset=5] = 0
    assert_true(undo_push(stack, ecs, more, _test_alloc_pages, _test_free_pages, 0xD1))
    assert_true(stack.entries[1].buf_cap > UInt64(65536))
    assert_true(undo_apply_undo(stack, ecs, more, _test_alloc_pages, _test_free_pages))
    assert_equal(ecs.entity_count(), 16)

    undo_destroy(stack, _test_free_pages)
    ecs^.destroy()
    assert_true(trk[unsafe_offset=0] > 0)
    assert_equal(trk[unsafe_offset=0], trk[unsafe_offset=1])
    assert_equal(trk[unsafe_offset=2], trk[unsafe_offset=3])
    assert_equal(trk[unsafe_offset=7], UInt64(0))
    trk[unsafe_offset=6] = 0
    external_call["free", NoneType](live_op)
    _trk_end(trk)


def test_planar_ecs_sincos_arena_queries_commands_and_observers() raises:
    var max_sin_err: Float32 = 0.0
    var max_cos_err: Float32 = 0.0
    for step in range(-250, 250):
        var base = Float32(step) * 4.0
        var v = TileF32(base, base + 0.37, base + 0.91, base + 1.57, base + 2.23, base + 3.14, base + 3.61, base + 3.99)
        var sc = sincos_tile(v)
        for lane in range(8):
            var se = abs(sc[0][lane] - sin(v[lane]))
            var ce = abs(sc[1][lane] - cos(v[lane]))
            if se > max_sin_err: max_sin_err = se
            if ce > max_cos_err: max_cos_err = ce
    assert_true(max_sin_err < 5e-6 and max_cos_err < 5e-6)

    var ecs = EcsWorld.empty()
    assert_equal(ecs_world_init(ecs, _test_alloc_pages, 4096), Int32(0))
    var first_id: UInt64 = 0
    assert_equal(_spawn_spread(ecs, 1000, COMP_TRANSFORM | COMP_VELOCITY, Vec3f(2.0, -1.0, 0.5), first_id), 1000)
    var qc_int = ecs_make_query_cache(ecs, 0, COMP_TRANSFORM | COMP_VELOCITY)
    query_integrate_pos_vel_simd(qc_int, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, 0.5)
    assert_almost_equal(ecs_get_local_x_fast(ecs, first_id), Float32(1.0), atol=1e-5)

    for i in range(1, 1001):
        assert_true(ecs_transition_component(ecs, _test_alloc_pages, _test_free_pages, UInt64(i), COMP_VELOCITY, 1))
    assert_true(ecs.free_slab_16k != 0)
    for i in range(1, 1001):
        assert_true(ecs_transition_component(ecs, _test_alloc_pages, _test_free_pages, UInt64(i), COMP_VELOCITY, 0))
    assert_equal(ecs.alive_entity_count, UInt32(1000))

    for t in range(26):
        var mask = COMP_DATA | tag_bit(t)
        for _ in range(16):
            _ = ecs_spawn_archetype(ecs, _test_alloc_pages, _test_free_pages, mask, 0, INVALID_ENTITY, 0, 0, 0, 0, 0, 0, 1, 1, 1, 0, 1, 2.0)
    var qc_frag = ecs_make_query_cache(ecs, 1, COMP_DATA)
    var frag_sum = query_frag_data_scale(qc_frag, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, 1.5, ecs.change_epoch)
    assert_equal(qc_frag.match_count, UInt32(26))
    assert_almost_equal(frag_sum, Float64(26 * 16 * 3.0), atol=1e-2)

    var obs_hits: UInt32 = 0
    var obs_ctx = UInt64(Int(Pointer(to=obs_hits)))
    var obs_fn: def(UInt64, UInt64, UInt64, UInt32) thin abi("C") -> None = _test_observer_cb
    var obs_addr = UInt64(Int(Pointer(to=obs_fn).unsafe_bitcast[UInt64]()[]))
    assert_true(ecs_register_observer(ecs, COMP_TRANSFORM, OBS_ON_SET, obs_addr, obs_ctx) >= 0)
    assert_true(ecs_register_observer(ecs, COMP_VELOCITY, OBS_ON_REMOVE, obs_addr, obs_ctx) >= 0)
    assert_true(ecs_cmd_push(ecs, _test_alloc_pages, CMD_SET_POS, first_id, COMP_TRANSFORM, 42.5, 3.0, -7.25))
    assert_true(ecs_cmd_push(ecs, _test_alloc_pages, CMD_REMOVE_COMP, first_id, COMP_VELOCITY))
    assert_equal(ecs_cmd_flush(ecs, _test_alloc_pages, _test_free_pages), UInt32(2))
    var ox: Float32 = 0.0; var oy: Float32 = 0.0; var oz: Float32 = 0.0
    assert_true(ecs_get_pos_checked(ecs, first_id, ox, oy, oz))
    assert_almost_equal(ox, Float32(42.5), atol=1e-5)
    assert_true(obs_hits >= 2)
    keep(obs_hits)
    assert_true(ecs_cmd_push(ecs, _test_alloc_pages, CMD_DESPAWN, first_id, 0))
    assert_equal(ecs_cmd_flush(ecs, _test_alloc_pages, _test_free_pages), UInt32(1))

    var s_first: UInt64 = 0
    _ = _spawn_spread(ecs, 64, COMP_TRANSFORM | COMP_WORLD, Vec3f(0.0, 0.0, 0.0), s_first)
    var qc_sp = ecs_make_query_cache(ecs, 2, COMP_TRANSFORM | COMP_WORLD)
    var ep_r1: UInt32 = 0; var ep_r2: UInt32 = 0
    _ = query_changed_since_epoch(qc_sp, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_r1, ecs.change_epoch)
    _ = query_changed_since_epoch(qc_sp, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_r2, ecs.change_epoch)
    _ = ecs_advance_epoch(ecs)
    ecs_set_local_pos(ecs, s_first, 9.5, 0.0, 0.0)
    var sum_r1 = query_changed_since_epoch(qc_sp, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_r1, ecs.change_epoch)
    var sum_r2 = query_changed_since_epoch(qc_sp, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_r2, ecs.change_epoch)
    assert_true(sum_r1 >= 9.5)
    assert_almost_equal(sum_r1, sum_r2, atol=1e-5)
    ecs_world_destroy(ecs, _test_free_pages)


def test_planar_ecs_dynamic_sparse_relations_resources_events_dag_snapshot() raises:
    var ecs = EcsWorld.empty()
    assert_equal(ecs_world_init(ecs, _test_alloc_pages, 4096, _test_free_pages), Int32(0))

    var cid_4 = ecs_register_component(ecs, _test_alloc_pages, 0xA001, 4, 4, STORAGE_TABLE_BLOB)
    var cid_64 = ecs_register_component(ecs, _test_alloc_pages, 0xA003, 64, 16, STORAGE_TABLE_BLOB)
    var cid_sparse = ecs_register_component(ecs, _test_alloc_pages, 0xA004, 16, 8, STORAGE_SPARSE_SET)
    var mask_hi = (UInt64(1) << UInt64(cid_4 - 64)) | (UInt64(1) << UInt64(cid_64 - 64))
    var de1 = ecs_spawn_dynamic_archetype(ecs, _test_alloc_pages, _test_free_pages, COMP_TRANSFORM, mask_hi)
    var val4: Float32 = 10.0
    var v64 = List[Float32](capacity=16)
    for _ in range(16): v64.append(2.5)
    assert_true(ecs_set_dynamic_blob(ecs, _test_alloc_pages, _test_free_pages, de1, cid_4, UInt64(Int(Pointer(to=val4))), 4))
    assert_true(ecs_set_dynamic_blob(ecs, _test_alloc_pages, _test_free_pages, de1, cid_64, UInt64(Int(v64.unsafe_ptr())), 64))
    keep(val4)
    keep(v64)
    var qc_dyn = ecs_make_query_cache(ecs, 10, 0, 0, mask_hi, 0)
    assert_almost_equal(query_dynamic_blobs_update(qc_dyn, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, UInt8(cid_4), UInt8(cid_64), ecs.change_epoch), Float64(12.5), atol=1e-5)

    var arch_before = ecs_get_telemetry(ecs, de1).archetype_idx
    var sp_payload = [UInt64(0xDEADBEEF), UInt64(0xCAFEBABE)]
    assert_true(ecs_set_sparse_component(ecs, _test_alloc_pages, _test_free_pages, de1, cid_sparse, UInt64(Int(sp_payload.unsafe_ptr()))))
    keep(sp_payload)
    assert_equal(ecs_get_telemetry(ecs, de1).archetype_idx, arch_before)
    assert_true(ecs_remove_sparse_component(ecs, de1, cid_sparse))

    var rel_likes = ecs_register_relation(ecs, _test_alloc_pages, _test_free_pages, 0xB001, REL_FLAG_ON_DELETE_REMOVE)
    var rel_owned = ecs_register_relation(ecs, _test_alloc_pages, _test_free_pages, 0xB002, REL_FLAG_EXCLUSIVE | REL_FLAG_ON_DELETE_CASCADE)
    var target_a = ecs_spawn_archetype(ecs, _test_alloc_pages, _test_free_pages, COMP_TRANSFORM, 0, INVALID_ENTITY, 1.0, 0.0, 0.0)
    var target_b = ecs_spawn_archetype(ecs, _test_alloc_pages, _test_free_pages, COMP_TRANSFORM, 0, INVALID_ENTITY, 2.0, 0.0, 0.0)
    var minion = ecs_spawn_archetype(ecs, _test_alloc_pages, _test_free_pages, COMP_TRANSFORM, 0, INVALID_ENTITY, 3.0, 0.0, 0.0)
    assert_true(ecs_add_relation(ecs, _test_alloc_pages, _test_free_pages, de1, rel_likes, target_a))
    assert_true(ecs_add_relation(ecs, _test_alloc_pages, _test_free_pages, de1, rel_likes, target_b))
    assert_true(ecs_has_relation(ecs, de1, rel_likes, WILDCARD_TARGET))
    var t_buf = [UInt64(0), 0, 0, 0]
    assert_equal(ecs_query_relation_targets(ecs, de1, rel_likes, Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(t_buf.unsafe_ptr())), 4), 2)
    keep(t_buf)
    assert_true(ecs_add_relation(ecs, _test_alloc_pages, _test_free_pages, minion, rel_owned, target_b))
    assert_true(ecs_despawn(ecs, target_b))
    assert_true(not ecs_is_alive(ecs, minion))

    var res_id = ecs_register_resource(ecs, 0xC001, 16, 8)
    var res_val = [UInt64(123456789), UInt64(0)]
    assert_true(ecs_set_resource(ecs, res_id, UInt64(Int(res_val.unsafe_ptr())), 8))
    keep(res_val)
    assert_equal(Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ecs_get_resource(ecs, res_id)))[], UInt64(123456789))
    assert_true(ecs_resource_changed_since(ecs, res_id, 0))

    var ch = ecs_register_event_channel(ecs, _test_alloc_pages, 0xD001)
    assert_true(ecs_send_event(ecs, ch, EventRecord(de1, target_a, 77, 1.5, 2.5)))
    ecs_events_swap_frame(ecs)
    assert_true(ecs_send_event(ecs, ch, EventRecord(de1, target_a, 88, 3.5, 4.5)))
    var r_a = EventReader(UInt32(ch), 0)
    var ev_out = List[EventRecord](capacity=8)
    for _ in range(8): ev_out.append(EventRecord.empty())
    assert_equal(ecs_read_events(ecs, r_a, Pointer[EventRecord, MutUntrackedOrigin](unsafe_from_address=Int(ev_out.unsafe_ptr())), 8), 2)
    assert_equal(ev_out[1].payload_u64, UInt64(88))
    keep(ev_out)

    var h_mask = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY
    var chain = List[UInt64](capacity=12)
    var par = INVALID_ENTITY
    for _ in range(12):
        var c_id = ecs_spawn_archetype(ecs, _test_alloc_pages, _test_free_pages, h_mask, 0, par, 1.0, 0.0, 0.0)
        chain.append(c_id)
        par = c_id
    _ = ecs_propagate_waves(ecs, True)
    assert_almost_equal(ecs_get_telemetry(ecs, chain[11]).world_x, Float32(12.0), atol=1e-4)
    assert_true(ecs_reparent(ecs, _test_alloc_pages, _test_free_pages, chain[6], chain[1]))
    _ = ecs_propagate_waves(ecs, True)
    assert_almost_equal(ecs_get_telemetry(ecs, chain[11]).world_x, Float32(8.0), atol=1e-4)
    assert_equal(ecs_despawn_recursive(ecs, chain[6]), UInt32(6))

    var sched = ecs_make_schedule(ecs)
    var s_hits = [UInt32(0), UInt32(0), UInt32(0)]
    var s_base = UInt64(Int(s_hits.unsafe_ptr()))
    var s_fn: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _test_sched_sys
    var s_addr = UInt64(Int(Pointer(to=s_fn).unsafe_bitcast[UInt64]()[]))
    _ = schedule_add_system(sched, s_addr, s_base, CompMask128.zero(), CompMask128(COMP_TRANSFORM, 0))
    _ = schedule_add_system(sched, s_addr, s_base + 4, CompMask128.zero(), CompMask128(COMP_DATA, 0))
    _ = schedule_add_system(sched, s_addr, s_base + 8, CompMask128(COMP_TRANSFORM, 0), CompMask128(COMP_WORLD, 0))
    assert_equal(schedule_build(sched), UInt32(2))
    assert_equal(ecs_schedule_run(ecs, sched, _test_alloc_pages, _test_free_pages, None, False), UInt32(2))
    assert_equal(s_hits[0] + s_hits[1] + s_hits[2], UInt32(3))
    keep(s_hits)

    assert_true(ecs_ensure_cmd_buffers(ecs, _test_alloc_pages))
    assert_true(ecs_cmd_push_worker(ecs, 1, CMD_SPAWN, 0, 0, COMP_TRANSFORM, 7.0, 8.0, 9.0))
    assert_equal(ecs_cmd_flush(ecs, _test_alloc_pages, _test_free_pages), UInt32(1))

    var snap_mem = _test_alloc_pages(65536, 64).value()
    var snap_bytes = ecs_world_snapshot_save(ecs, UInt64(Int(snap_mem)), 65536)
    assert_true(snap_bytes > 64)
    var ecs2 = EcsWorld.empty()
    assert_equal(ecs_world_init(ecs2, _test_alloc_pages, 4096, _test_free_pages), Int32(0))
    assert_equal(ecs_world_snapshot_load(ecs2, _test_alloc_pages, _test_free_pages, UInt64(Int(snap_mem)), snap_bytes, COMP_VELOCITY), Int32(ecs.alive_entity_count))
    _test_free_pages(snap_mem, 65536)
    ecs_world_destroy(ecs2, _test_free_pages)
    ecs_world_destroy(ecs, _test_free_pages)


def test_ai_scene_tools_panel_maximize_2d_ortho_and_custom_hex() raises:
    var trk = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages, 0), Int32(0))

    var prims = List[UIPrimitive](capacity=16384)
    for _ in range(16384):
        prims.append(UIPrimitive.panel(0.0, 0.0, 0.0, 0.0, 0, 0, 0, 0))
    var prim_ptr = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(prims.unsafe_ptr()))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    var frame = _make_empty_frame()
    frame.ui_primitives_ptr = UInt64(Int(prim_ptr))

    # 1. Baseline 3-panel layout -> Ctrl+I opens AI panel, F11 maximizes viewport, F1 opens shortcuts
    _ = step_workbench_world(state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False)
    var base_vp_w = frame.vp_w

    var ai_ev = [InputEvent(EVENT_KEY, 73, 0.0, 0.0)]  # Ctrl+I
    frame.key_modifiers = MOD_CTRL
    frame.input_count = 1
    frame.input_events_ptr = UInt64(Int(ai_ev.unsafe_ptr()))
    frame.frame_index = 1
    _ = step_workbench_world(state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_equal(state.ai.open, UInt32(1))
    frame.key_modifiers = 0
    frame.input_count = 0
    frame.frame_index = 2
    var ai_prims = step_workbench_world(state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_true(ai_prims > 100)
    assert_true(frame.vp_w < base_vp_w)

    # F11 maximizes viewport to full framebuffer width
    var max_ev = [InputEvent(EVENT_KEY, KEY_F11, 0.0, 0.0)]
    frame.input_count = 1
    frame.input_events_ptr = UInt64(Int(max_ev.unsafe_ptr()))
    frame.frame_index = 3
    _ = step_workbench_world(state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_equal(state.viewport_maximized, UInt32(1))
    frame.input_count = 0
    frame.frame_index = 4
    _ = step_workbench_world(state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_equal(frame.vp_w, frame.fb_width)

    # F1 toggles Shortcuts overlay
    var f1_ev = [InputEvent(EVENT_KEY, KEY_F1, 0.0, 0.0)]
    frame.input_count = 1
    frame.input_events_ptr = UInt64(Int(f1_ev.unsafe_ptr()))
    frame.frame_index = 5
    _ = step_workbench_world(state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_equal(state.shortcuts_open, UInt32(1))

    # 2. Live AI tools: spawn_entity, set_transform, set_view_mode(2d), set_theme(#FF8822), undo
    var res_buf = Array[UInt8, 1024](fill=0)
    var rp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(res_buf.unsafe_ptr()))
    var before_alive = state.ecs.entity_count()

    var q_spawn = String('{"tool":"spawn_entity","prefab":"amber","x":2.5,"y":1.25,"z":-1.0,"scale":1.5}')
    var sb = q_spawn.as_bytes()
    assert_equal(ai_execute_tool_json(state, frame, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(sb.unsafe_ptr())), len(sb), rp, 1023, _test_alloc_pages, _test_free_pages), Int32(1))
    keep(q_spawn)
    assert_equal(state.ecs.entity_count(), before_alive + 1)
    var tel_s = ecs_get_telemetry(state.ecs.raw(), state.selected_entity_id)
    assert_almost_equal(tel_s.local_x, Float32(2.5), atol=1e-4)
    assert_almost_equal(tel_s.local_y, Float32(1.25), atol=1e-4)

    var q_mv = String('{"tool":"set_transform","x":-4.0,"y":3.0,"z":0.5}')
    var mb = q_mv.as_bytes()
    assert_equal(ai_execute_tool_json(state, frame, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(mb.unsafe_ptr())), len(mb), rp, 1023, _test_alloc_pages, _test_free_pages), Int32(1))
    keep(q_mv)
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), state.selected_entity_id).local_x, Float32(-4.0), atol=1e-4)

    var q_2d = String('{"tool":"set_view_mode","mode":"2d"}')
    var b2 = q_2d.as_bytes()
    assert_equal(ai_execute_tool_json(state, frame, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(b2.unsafe_ptr())), len(b2), rp, 1023, _test_alloc_pages, _test_free_pages), Int32(1))
    keep(q_2d)
    assert_equal(state.view_mode, VIEW_MODE_2D)

    # Verify orthographic 2D camera projection puts (pan_x, pan_y, 0) at exact viewport center
    var ocam = build_ortho_2d_camera_gpu(16.0 / 9.0, 4.0, 1.0, 2.0)
    var oproj = project_world_to_screen(ocam, 1.0, 2.0, 0.0, 100.0, 50.0, 800.0, 450.0)
    assert_true(oproj.visible)
    assert_almost_equal(oproj.sx, Float32(500.0), atol=1e-3)
    assert_almost_equal(oproj.sy, Float32(275.0), atol=1e-3)

    var q_th = String('{"tool":"set_theme","light":1,"accent_hex":"#FF8822"}')
    var bt = q_th.as_bytes()
    assert_equal(ai_execute_tool_json(state, frame, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(bt.unsafe_ptr())), len(bt), rp, 1023, _test_alloc_pages, _test_free_pages), Int32(1))
    keep(q_th)
    assert_true(state.ui_ctx.theme.is_light)
    assert_equal(state.custom_accent_rgba, rgba8(0xFF, 0x88, 0x22))

    # AI undo reverts set_transform atomically back to x=2.5
    var q_un = String('{"tool":"undo"}')
    var bu = q_un.as_bytes()
    assert_equal(ai_execute_tool_json(state, frame, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(bu.unsafe_ptr())), len(bu), rp, 1023, _test_alloc_pages, _test_free_pages), Int32(1))
    keep(q_un)
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), state.selected_entity_id).local_x, Float32(2.5), atol=1e-4)

    keep(ai_ev)
    keep(max_ev)
    keep(f1_ev)
    keep(res_buf)
    keep(prims)
    editor_world_destroy(state, _test_free_pages)
    assert_true(trk[unsafe_offset=0] > 0)
    assert_equal(trk[unsafe_offset=0], trk[unsafe_offset=1])
    assert_equal(trk[unsafe_offset=2], trk[unsafe_offset=3])
    _trk_end(trk)


def _buf_contains(buf: Pointer[UInt8, ImmAnyOrigin], needle: StaticString) -> Bool:
    var nb = needle.as_bytes()
    var nlen = len(nb)
    if nlen == 0:
        return True
    var slen = 0
    while slen < 4095 and buf[unsafe_offset=slen] != 0:
        slen += 1
    if slen < nlen:
        return False
    for i in range(slen - nlen + 1):
        var ok = True
        for j in range(nlen):
            if buf[unsafe_offset=i + j] != nb[j]:
                ok = False
                break
        if ok:
            return True
    return False


def test_bilingual_command_bus_checkpoints_and_spatial_vision() raises:
    assert_equal(size_of[EditorCommand](), 64)
    var trk = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages, 0), Int32(0))

    var prims = List[UIPrimitive](capacity=16384)
    for _ in range(16384):
        prims.append(UIPrimitive.panel(0.0, 0.0, 0.0, 0.0, 0, 0, 0, 0))
    var prim_ptr = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(prims.unsafe_ptr()))
    var caps = VkCaps(0, 1, 32, 0, 0, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    var frame = _make_empty_frame()
    frame.ui_primitives_ptr = UInt64(Int(prim_ptr))
    _ = step_workbench_world(state, frame, caps, prim_ptr, 16384, _test_alloc_pages, _test_free_pages, None, False)

    var out_buf = Array[UInt8, 4096](fill=0)
    var op = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(out_buf.unsafe_ptr()))
    var oim = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(out_buf.unsafe_ptr()))

    # 1. Human command spawns an entity and sets known position + camera baseline
    var hc = EditorCommand.make(ED_CMD_SPAWN, CMD_SRC_HUMAN)
    hc.arg0 = PREFAB_EMERALD
    hc.flags = CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y | CMD_FLAG_HAS_Z
    hc.f0 = 1.5; hc.f1 = 0.75; hc.f2 = -0.5
    var hres = editor_dispatch_command(state, frame, hc, _test_alloc_pages, _test_free_pages)
    assert_true(hres.ok)
    var anchor_eid = hres.entity_id
    var pre_agent_alive = state.ecs.entity_count()
    var st_base = scene_state_get(state.ecs.raw())
    st_base.cam_yaw = 0.42
    st_base.cam_pitch = 0.28
    st_base.cam_dist = 7.5
    scene_state_set(state.ecs.raw_mut(), st_base)
    assert_equal(state.checkpoints.slots[0].occupied, UInt8(0))

    # 2. NaN / Inf sanitization via single command chokepoint
    var bad_nan = EditorCommand.make(CMD_SET_TRANSFORM, CMD_SRC_AGENT)
    bad_nan.entity_id = anchor_eid
    bad_nan.flags = CMD_FLAG_HAS_X
    bad_nan.f0 = Float32(0.0) / Float32(0.0)
    var r_nan = editor_dispatch_command(state, frame, bad_nan, _test_alloc_pages, _test_free_pages)
    assert_true(not r_nan.ok)
    assert_equal(r_nan.err_code, CMD_ERR_NON_FINITE)
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), anchor_eid).local_x, Float32(1.5), atol=1e-4)

    var bad_inf = EditorCommand.make(CMD_SET_TRANSFORM, CMD_SRC_AGENT)
    bad_inf.entity_id = anchor_eid
    bad_inf.flags = CMD_FLAG_HAS_Y
    bad_inf.f1 = Float32(1e30)
    var r_inf = editor_dispatch_command(state, frame, bad_inf, _test_alloc_pages, _test_free_pages)
    assert_true(not r_inf.ok)
    assert_equal(r_inf.err_code, CMD_ERR_NON_FINITE)

    # 3. writes_locked kill-switch: blocks agent mutations, allows agent read-only & human edits
    state.ai.writes_locked = 1
    var q_blk = StaticString('{"tool":"spawn_entity","prefab":"amber","x":3.0}').as_bytes()
    assert_equal(ai_execute_tool_json(state, frame, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(q_blk.unsafe_ptr())), len(q_blk), op, 4095, _test_alloc_pages, _test_free_pages), Int32(0))
    assert_true(_buf_contains(oim, "writes_locked"))
    assert_equal(state.ecs.entity_count(), pre_agent_alive)

    # Read-only spatial_view still succeeds while writes_locked == 1
    var q_sp = StaticString('{"tool":"spatial_view"}').as_bytes()
    assert_equal(ai_execute_tool_json(state, frame, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(q_sp.unsafe_ptr())), len(q_sp), op, 4095, _test_alloc_pages, _test_free_pages), Int32(1))
    assert_true(_buf_contains(oim, '"ok":true'))
    assert_true(_buf_contains(oim, '"grid":['))
    assert_true(_buf_contains(oim, '"objects":['))
    assert_true(_buf_contains(oim, '"in_frustum":1'))

    # Human edit still succeeds while AI writes are locked
    var hm = EditorCommand.make(CMD_SET_TRANSFORM, CMD_SRC_HUMAN)
    hm.entity_id = anchor_eid
    hm.flags = CMD_FLAG_HAS_X
    hm.f0 = 2.25
    assert_true(editor_dispatch_command(state, frame, hm, _test_alloc_pages, _test_free_pages).ok)
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), anchor_eid).local_x, Float32(2.25), atol=1e-4)
    state.ai.writes_locked = 0

    # 4. PIE guard blocks agent scene mutation while Play-in-Editor is active
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_PLAY_TOGGLE, CMD_SRC_HUMAN), _test_alloc_pages, _test_free_pages).ok)
    var pie_ag = EditorCommand.make(CMD_DELETE, CMD_SRC_AGENT)
    pie_ag.entity_id = anchor_eid
    var r_pie = editor_dispatch_command(state, frame, pie_ag, _test_alloc_pages, _test_free_pages)
    assert_true(not r_pie.ok)
    assert_equal(r_pie.err_code, CMD_ERR_PIE_ACTIVE)
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_PLAY_STOP, CMD_SRC_HUMAN), _test_alloc_pages, _test_free_pages).ok)

    # 5. Drunk-Agent stress: 36 mutations exceed UNDO_MAX_SLOTS (32), yet Slot 0 auto:pre-agent survives
    for step_i in range(36):
        var ac = EditorCommand.make(ED_CMD_SPAWN, CMD_SRC_AGENT)
        ac.arg0 = PREFAB_AMBER
        ac.flags = CMD_FLAG_HAS_X | CMD_FLAG_HAS_Y
        ac.f0 = Float32(step_i) * 0.25
        ac.f1 = Float32(0.5)
        assert_true(editor_dispatch_command(state, frame, ac, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.ecs.entity_count(), pre_agent_alive + 36)
    assert_equal(state.checkpoints.slots[0].occupied, UInt8(1))
    var st_mut = scene_state_get(state.ecs.raw())
    st_mut.cam_yaw = 2.9  # Mutate camera too
    scene_state_set(state.ecs.raw_mut(), st_mut)

    # Revert Slot 0 ("auto:pre-agent") -> bit-exact ECS + camera restoration!
    var rev0 = EditorCommand.make(CMD_CHECKPOINT_RESTORE, CMD_SRC_HUMAN)
    rev0.arg0 = 0
    assert_true(editor_dispatch_command(state, frame, rev0, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.ecs.entity_count(), pre_agent_alive)
    assert_almost_equal(ecs_get_telemetry(state.ecs.raw(), anchor_eid).local_x, Float32(2.25), atol=1e-4)
    var st_rev = scene_state_get(state.ecs.raw())
    assert_almost_equal(st_rev.cam_yaw, Float32(0.42), atol=1e-4)
    assert_almost_equal(st_rev.cam_dist, Float32(7.5), atol=1e-4)

    # 6. Non-destructive Named RAM Checkpoints: jump backward (alpha) AND forward (beta)
    var cp_a = EditorCommand.make(CMD_CHECKPOINT_SAVE, CMD_SRC_HUMAN)
    var la = StaticString("alpha").as_bytes()
    for k in range(len(la)): cp_a.tag[k] = la[k]
    cp_a.tag_len = UInt32(len(la))
    var ra = editor_dispatch_command(state, frame, cp_a, _test_alloc_pages, _test_free_pages)
    assert_true(ra.ok and ra.val_u32 > 0)

    var s1 = EditorCommand.make(ED_CMD_SPAWN, CMD_SRC_HUMAN)
    s1.arg0 = PREFAB_PEDESTAL
    assert_true(editor_dispatch_command(state, frame, s1, _test_alloc_pages, _test_free_pages).ok)
    state.view_mode = VIEW_MODE_2D

    var cp_b = EditorCommand.make(CMD_CHECKPOINT_SAVE, CMD_SRC_HUMAN)
    var lb = StaticString("beta").as_bytes()
    for k in range(len(lb)): cp_b.tag[k] = lb[k]
    cp_b.tag_len = UInt32(len(lb))
    var rb = editor_dispatch_command(state, frame, cp_b, _test_alloc_pages, _test_free_pages)
    assert_true(rb.ok and rb.val_u32 > ra.val_u32)

    # Travel backward to alpha
    var go_a = EditorCommand.make(CMD_CHECKPOINT_RESTORE, CMD_SRC_HUMAN)
    go_a.arg0 = ra.val_u32
    assert_true(editor_dispatch_command(state, frame, go_a, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.ecs.entity_count(), pre_agent_alive)
    assert_equal(state.view_mode, VIEW_MODE_3D)

    # Travel forward to beta (non-destructive!)
    var go_b = EditorCommand.make(CMD_CHECKPOINT_RESTORE, CMD_SRC_HUMAN)
    go_b.arg0 = rb.val_u32
    assert_true(editor_dispatch_command(state, frame, go_b, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.ecs.entity_count(), pre_agent_alive + 1)
    assert_equal(state.view_mode, VIEW_MODE_2D)

    # checkpoint_list JSON reports auto:pre-agent, alpha, beta
    var q_cl = StaticString('{"tool":"checkpoint_list"}').as_bytes()
    assert_equal(ai_execute_tool_json(state, frame, Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(q_cl.unsafe_ptr())), len(q_cl), op, 4095, _test_alloc_pages, _test_free_pages), Int32(1))
    assert_true(_buf_contains(oim, "auto:pre-agent"))
    assert_true(_buf_contains(oim, "alpha"))
    assert_true(_buf_contains(oim, "beta"))

    keep(out_buf)
    keep(prims)
    editor_world_destroy(state, _test_free_pages)
    assert_true(trk[unsafe_offset=0] > 0)
    assert_equal(trk[unsafe_offset=0], trk[unsafe_offset=1])
    assert_equal(trk[unsafe_offset=2], trk[unsafe_offset=3])
    _trk_end(trk)


def test_workbench_gizmos_assets_and_profiler() raises:
    var trk = _trk_begin()
    var state = EditorWorldState()
    assert_equal(editor_world_init(state, _test_alloc_pages, _test_free_pages, 0), Int32(0))

    var prim_mem = _test_alloc_pages(UInt64(16384 * 64), 64)
    assert_true(Bool(prim_mem))
    var prims = Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(prim_mem.value()))
    var caps = VkCaps(0, 1, 32, 0, 8192 * 1024 * 1024, 0, 0, 0, 0, VK_CAP_REBAR, 65536)
    var gt = GpuTelemetry(
        5430.0, 12.0, 0.0, 54.3, 42.0, 310.0, 185.0, 114.7, 4712.0, 0.04,
        12, 18, 0, 2, 1, 1,
        64 * 1024 * 1024, 128 * 1024 * 1024, 2, 19, 1, 6, 6, 10, 4, 0, 0, 0, 0,
    )
    var frame = FrameState(
        0, 0.016, 0.016, 1920, 1080, 1.0, 0, 960.0, 540.0, 0, 0, 0, 1, 1, 0,
        0, 0, UInt64(Int(prims)), 0, 0, 0, 0, 0, 4096, 0, 16384, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        UInt64(Int(Pointer(to=gt))),
    )

    # Frame 0 baseline (Move gizmo)
    var n_move = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_true(n_move > 50)
    assert_equal(state.gizmo_mode, GIZMO_MODE_MOVE)

    # Switch to Rotate ('E' down + up) -> 3x32-segment 3D rings emit substantially more primitives than Move
    var ev_rot = StaticTuple[InputEvent, 2](InputEvent(EVENT_KEY, 69, 0.0, 0.0), InputEvent(EVENT_KEY_UP, 69, 0.0, 0.0))
    frame.frame_index = 1; frame.input_count = 2; frame.input_events_ptr = UInt64(Int(Pointer(to=ev_rot)))
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    keep(ev_rot)
    assert_equal(state.gizmo_mode, GIZMO_MODE_ROTATE)
    frame.frame_index = 2; frame.input_count = 0; frame.input_events_ptr = 0
    var n_rot = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_true(n_rot > n_move + 60)

    # Switch to Scale ('R') -> cube handles + center uniform-scale cube
    var ev_scl = InputEvent(EVENT_KEY, 82, 0.0, 0.0)
    frame.frame_index = 3; frame.input_count = 1; frame.input_events_ptr = UInt64(Int(Pointer(to=ev_scl)))
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    keep(ev_scl)
    assert_equal(state.gizmo_mode, GIZMO_MODE_SCALE)
    frame.frame_index = 4; frame.input_count = 0; frame.input_events_ptr = 0
    var n_scl = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_true(n_scl > 50)

    # Verify bilingual CMD_SET_TRANSFORM for Rotate (yaw) + Non-uniform Scale + Uniform Scale + Undo/Redo
    var sel = state.selected_entity_id
    var rcmd = EditorCommand.make(CMD_SET_TRANSFORM, CMD_SRC_HUMAN)
    rcmd.entity_id = sel; rcmd.flags = CMD_FLAG_HAS_YAW; rcmd.f4 = Float32(1.25)
    assert_true(editor_dispatch_command(state, frame, rcmd, _test_alloc_pages, _test_free_pages).ok)
    var scmd = EditorCommand.make(CMD_SET_TRANSFORM, CMD_SRC_HUMAN)
    scmd.entity_id = sel; scmd.flags = CMD_FLAG_NON_UNIFORM_SCALE; scmd.f0 = 1.5; scmd.f1 = 2.0; scmd.f2 = 0.75
    assert_true(editor_dispatch_command(state, frame, scmd, _test_alloc_pages, _test_free_pages).ok)
    var ucmd = EditorCommand.make(CMD_SET_TRANSFORM, CMD_SRC_HUMAN)
    ucmd.entity_id = sel; ucmd.flags = CMD_FLAG_HAS_SCALE; ucmd.f3 = 1.8
    assert_true(editor_dispatch_command(state, frame, ucmd, _test_alloc_pages, _test_free_pages).ok)
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO, CMD_SRC_HUMAN), _test_alloc_pages, _test_free_pages).ok)
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_REDO, CMD_SRC_HUMAN), _test_alloc_pages, _test_free_pages).ok)

    # Open Live GPU & ECS Profiler ('P') -> adds HUD bar primitives
    var ev_p = InputEvent(EVENT_KEY, 80, 0.0, 0.0)
    frame.frame_index = 5; frame.input_count = 1; frame.input_events_ptr = UInt64(Int(Pointer(to=ev_p)))
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    keep(ev_p)
    assert_equal(state.profiler_open, UInt32(1))
    frame.frame_index = 6; frame.input_count = 0; frame.input_events_ptr = 0
    var n_prof = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_true(n_prof > n_scl + 25)
    # Verify live EcsSchedule parallel DAG wave compilation & visualization (W0:2, W1:1, W2:1, W3:4)
    assert_equal(state.ecs_dag_built, UInt32(1))
    assert_equal(state.ecs_dag_sys_count, UInt32(8))
    assert_equal(state.ecs_dag_waves, UInt32(4))
    assert_equal(state.ecs_dag_wave_counts[0], UInt8(2))
    assert_equal(state.ecs_dag_wave_counts[3], UInt8(4))

    # Open Asset Browser ('B') -> opens bottom drawer on BOTTOM_TAB_ASSETS & renders asset cards
    var ev_b = InputEvent(EVENT_KEY, 66, 0.0, 0.0)
    frame.frame_index = 7; frame.input_count = 1; frame.input_events_ptr = UInt64(Int(Pointer(to=ev_b)))
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    keep(ev_b)
    assert_equal(state.console_open, UInt32(1))
    assert_equal(state.bottom_tab, BOTTOM_TAB_ASSETS)
    frame.frame_index = 8; frame.input_count = 0; frame.input_events_ptr = 0
    var n_ab = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_true(n_ab > n_prof + 30)

    # Verify Asset Browser -> Viewport drag-and-drop 3D ghost preview + bilingual CMD_SPAWN drop
    var alive_before_drop = state.ecs.entity_count()
    state.asset_drag_active = 1
    state.asset_drag_idx = 1
    var ev_drag_mv = InputEvent(1, 0, 960.0, 420.0)  # EVENT_POINTER_MOVE inside viewport
    frame.frame_index = 9; frame.input_count = 1; frame.input_events_ptr = UInt64(Int(Pointer(to=ev_drag_mv)))
    var n_ghost = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    keep(ev_drag_mv)
    assert_true(n_ghost > n_ab)
    assert_equal(state.asset_drag_active, UInt32(1))
    var ev_drop = InputEvent(EVENT_POINTER_BTN, MOUSE_LEFT | MOUSE_RELEASE_BIT, 960.0, 420.0)
    frame.frame_index = 10; frame.input_count = 1; frame.input_events_ptr = UInt64(Int(Pointer(to=ev_drop)))
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    keep(ev_drop)
    assert_equal(state.asset_drag_active, UInt32(0))
    assert_equal(state.ecs.entity_count(), alive_before_drop + 1)
    assert_true(editor_dispatch_command(state, frame, EditorCommand.make(CMD_UNDO, CMD_SRC_HUMAN), _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.ecs.entity_count(), alive_before_drop)

    # Verify bilingual CMD_AUDIO_IMPACT and CMD_AUDIO_BAKE_FDTD commands (Phoenix spatial audio + FDTD)
    var acmd = EditorCommand.make(CMD_AUDIO_IMPACT, CMD_SRC_AGENT)
    acmd.arg0 = 0; acmd.f0 = 1.5; acmd.f1 = 0.5; acmd.f2 = -1.0; acmd.f3 = 0.85; acmd.f4 = 1.0
    assert_true(editor_dispatch_command(state, frame, acmd, _test_alloc_pages, _test_free_pages).ok)
    assert_true(state.audio.active_voice_count > 0)
    var fcmd = EditorCommand.make(CMD_AUDIO_BAKE_FDTD, CMD_SRC_AGENT)
    fcmd.arg0 = 128
    var fres = editor_dispatch_command(state, frame, fcmd, _test_alloc_pages, _test_free_pages)
    assert_true(fres.ok and fres.val_u32 == UInt32(128))
    assert_equal(state.audio.fdtd_ir_len, UInt32(128))

    # Verify steady-state 0.0% CPU idle gate still engages cleanly with Profiler + Asset Browser open!
    state.audio.active_voice_count = 0
    frame.frame_index = 11; frame.input_count = 0; frame.input_events_ptr = 0; frame.dirty_packet_count = 0
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    frame.frame_index = 12; frame.dirty_packet_count = 0
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_equal(frame.request_idle_wait, UInt32(1))

    # Verify Milestone 11 UX: semantic cursor over 3D viewport (NEVER text I-beam!), Ctrl+K palette,
    # archetype filter chips, CMD_SPAWN_PRIMITIVE / CMD_ATTACH_SCENE_COMP, and smooth focus settling to idle=1
    var ev_vp_mv = InputEvent(1, 0, 960.0, 420.0)
    frame.frame_index = 13; frame.input_count = 1; frame.input_events_ptr = UInt64(Int(Pointer(to=ev_vp_mv)))
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    keep(ev_vp_mv)
    assert_true(frame.cursor_shape != UInt32(2))  # Never CURSOR_TEXT over 3D viewport

    # Ctrl+K opens bilingual Command Palette & Esc closes it
    var ev_ck = InputEvent(EVENT_KEY, 107, 0.0, 0.0)
    frame.frame_index = 14; frame.key_modifiers = MOD_CTRL; frame.input_count = 1; frame.input_events_ptr = UInt64(Int(Pointer(to=ev_ck)))
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    keep(ev_ck)
    assert_equal(state.cmd_palette_open, UInt32(1))
    frame.frame_index = 15; frame.key_modifiers = 0; frame.input_count = 0; frame.input_events_ptr = 0
    var n_pal = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_true(n_pal > n_ab)
    var ev_esc = InputEvent(EVENT_KEY, KEY_ESC, 0.0, 0.0)
    frame.frame_index = 16; frame.input_count = 1; frame.input_events_ptr = UInt64(Int(Pointer(to=ev_esc)))
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    keep(ev_esc)
    assert_equal(state.cmd_palette_open, UInt32(0))

    # Bilingual CMD_SPAWN_PRIMITIVE (Point Light + Camera + Sphere) + CMD_ATTACH_SCENE_COMP + filter chips
    var alive_pre_m11 = state.ecs.entity_count()
    var pcmd = EditorCommand.make(CMD_SPAWN_PRIMITIVE, CMD_SRC_HUMAN); pcmd.arg0 = PRIM_POINT_LIGHT
    assert_true(editor_dispatch_command(state, frame, pcmd, _test_alloc_pages, _test_free_pages).ok)
    pcmd.arg0 = PRIM_CAMERA
    assert_true(editor_dispatch_command(state, frame, pcmd, _test_alloc_pages, _test_free_pages).ok)
    pcmd.arg0 = PRIM_SPHERE
    var sph_res = editor_dispatch_command(state, frame, pcmd, _test_alloc_pages, _test_free_pages)
    assert_true(sph_res.ok)
    assert_equal(state.ecs.entity_count(), alive_pre_m11 + 3)
    var ac_cmd = EditorCommand.make(CMD_ATTACH_SCENE_COMP, CMD_SRC_HUMAN); ac_cmd.entity_id = sph_res.entity_id; ac_cmd.arg0 = 1
    assert_true(editor_dispatch_command(state, frame, ac_cmd, _test_alloc_pages, _test_free_pages).ok)

    # Filter lens switches cleanly without crashing and Inspector renders attached components
    state.tree_filter_chip = TREE_FILTER_LIGHT; state.layout_dirty = 1
    frame.frame_index = 17; frame.input_count = 0; frame.input_events_ptr = 0
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    state.tree_filter_chip = TREE_FILTER_CAM; state.layout_dirty = 1
    frame.frame_index = 18
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    state.tree_filter_chip = TREE_FILTER_ALL; state.layout_dirty = 1

    # Human CMD_FOCUS_SELECTED triggers smooth ease-out transition and cleanly settles to idle=1
    var st_foc = scene_state_get(state.ecs.raw())
    st_foc.cam_target_x = 10.0
    scene_state_set(state.ecs.raw_mut(), st_foc)
    var foc = EditorCommand.make(CMD_FOCUS_SELECTED, CMD_SRC_HUMAN)
    foc.entity_id = sph_res.entity_id
    assert_true(editor_dispatch_command(state, frame, foc, _test_alloc_pages, _test_free_pages).ok)
    assert_equal(state.cam_anim_active, UInt32(1))
    for k in range(80):
        frame.frame_index = UInt64(19 + k); frame.dt_seconds = Float32(1.0 / 60.0); frame.dirty_packet_count = 0
        _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_equal(state.cam_anim_active, UInt32(0))
    frame.frame_index = 105; frame.dirty_packet_count = 0
    _ = step_workbench_world(state, frame, caps, prims, 16384, _test_alloc_pages, _test_free_pages, None, False)
    assert_equal(frame.request_idle_wait, UInt32(1))

    keep(gt)
    _test_free_pages(prim_mem.value(), UInt64(16384 * 64))
    editor_world_destroy(state, _test_free_pages)
    assert_equal(trk[unsafe_offset=0], trk[unsafe_offset=1])
    assert_equal(trk[unsafe_offset=2], trk[unsafe_offset=3])
    _trk_end(trk)


def test_demo_motion_requires_opt_in() raises:
    from ecs.slab import COL_YAW, slab_col_f32

    var w = EcsWorld.empty()
    assert_equal(scene_world_init(w, _test_alloc_pages, 1, 1024, _test_free_pages), Int32(0))
    var e = scene_populate_default_scene(w, _test_alloc_pages, _test_free_pages, 8)
    assert_true(e != INVALID_ENTITY)
    var rec = w.entities()[unsafe_offset=Int(entity_index(e))]
    var yaw = slab_col_f32(rec.slab_ptr, COL_YAW)
    for frame in range(60):
        _ = scene_step_simulation(w, 1.0 / 60.0, UInt64(frame), None, False, animate_demo=True)
    assert_almost_equal(ecs_get_telemetry(w, e).world_y, Float32(1.59264), atol=0.001)
    assert_almost_equal(yaw[unsafe_offset=Int(rec.row_in_slab)], Float32(0.31), atol=0.001)
    ecs_world_destroy(w, _test_free_pages)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
