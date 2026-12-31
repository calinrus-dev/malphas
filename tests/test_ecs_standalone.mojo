from std.memory import OpaquePointer
# 100% Standalone verification suite for `malphas_ecs` (`src/ecs` + `src/math` ONLY).
# Must compile and pass with ZERO visibility of `abi`, `pal`, `rhi`, `sirius`, `ui`, `vfs`, or `editor`.

from std.benchmark import keep
from std.ffi import external_call
from std.math import cos as f64_cos, isnan, isinf, sin as f64_sin
from std.sys import size_of
from std.testing import assert_equal, assert_false, assert_true, assert_almost_equal, TestSuite
from math.vec import TILE_WIDTH, TileF32
from math.xform import sincos_tile_fast
from ecs.planar_meta import EcsColdTag, PersistedComponent, PlanarView, RenamedComponent, has_struct_annotation
from ecs.registry import COMP_FLAG_RETIRED, COMP_FLAG_SHARED, COMP_FLAG_UNBOUND
from ecs.typed_views import (
    EcsStatus,
    StorageClass,
    UiColorTag,
    UiReadOnlyTag,
    ecs_for_each_planar,
    ecs_for_each_planar_ctx,
    planar_col_named,
    planar_field_index,
    planar_load_tile_named,
    planar_read_row,
    planar_span_named,
    planar_store_tile_named,
    planar_write_row,
)
from ecs.types import (
    AllocPagesFn,
    FreePagesFn,
    DispatchJobsFn,
    PlanarSchemaInfo,
    verify_types_layouts,
)
from ecs.registry import (
    STORAGE_TABLE_BLOB,
    STORAGE_TABLE_COLD,
    STORAGE_TABLE_PLANAR_SOA,
    STORAGE_SPARSE_SET,
    STORAGE_TAG_ZERO,
    DTYPE_F32,
    DTYPE_F64,
    DTYPE_U32,
    DTYPE_I32,
    DTYPE_BOOL,
    DTYPE_OPAQUE_POD,
    FIELD_FLAG_COLD,
    FIELD_FLAG_GPU_POD,
    FIELD_FLAG_PLANAR_SOA,
    FIELD_FLAG_UI_ANGLE,
    FIELD_FLAG_UI_COLOR,
    FIELD_FLAG_UI_READONLY,
    FIELD_FLAG_UI_VEC3_GROUP,
    FIELD_FLAG_UI_CHECKBOX,
    CompMask256,
    CompPlanarLayout,
    CompNameEntry,
    FieldDesc,
    schedule_build,
)
from ecs.access import Mut, Without
from ecs.api import Query, World
from ecs.handle import EcsError, Entity, Sparse
from ecs.snapshot_ids import ecs_snapshot_renumber
from ecs.views import MutSlab
from ecs.slab import (
    COMP_TRANSFORM,
    COMP_VELOCITY,
    COMP_WORLD,
    COMP_RENDER,
    COMP_HIERARCHY,
    COMP_DATA,
    COMP_DISABLED,
    COMP_PREFAB,
    COL_LOCAL_X,
    COL_WORLD_X,
    COL_VEL_X, COL_VEL_Y, COL_VEL_Z, COL_YAW,
    SlabHeader,
    slab_header,
    slab_col_f32,
)
from ecs.archetype import (
    CMD_DESPAWN,
    INVALID_ENTITY,
    MAX_WORKERS,
    OBS_ON_REMOVE,
    REL_ISA,
    RESIDENCY_CPU_HOT,
    RESIDENCY_GPU_SWARM,
    Archetype,
    ObserverFn,
    QueryCache,
    archetype_matches,
    entity_index,
    entity_generation,
)
from ecs.sparse_rel import (
    REL_FLAG_EXCLUSIVE,
    REL_FLAG_ON_DELETE_CASCADE,
    REL_FLAG_ON_DELETE_REMOVE,
    relation_collect_sources,
    relation_collect_targets,
)
from ecs.query import (
    IntegrateJobCtx,
    sincos_tile,
    system_integrate_velocity_parallel,
)
from ecs.world_core import ecs_register_observer_comp_id
from ecs.world_migrate import _read_struct, ecs_claim_component, ecs_claim_names, ecs_copy_registrations, ecs_migrate_components
from ecs.world_mutate import ecs_mark_position_synced
from ecs.world_storage import ecs_component_rows
from ecs.access import (
    CoreTransform,
    CoreVelocity,
    CoreRender,
    CoreData,
    Read,
    Mut,
    With,
    Without,
    access_is_disjoint,
    assert_disjoint_access,
    ecs_schedule_add_typed,
    ecs_make_query_typed,
)
from ecs.world import (
    EcsWorld,
    MAX_SLAB_SCRATCH,
    SNAP_FLAG_EXACT_HANDLES,
    SNAP_FLAG_HAS_GENERATIONS,
    SNAP_FLAG_HAS_SCHEMAS,
    Cold,
    PlanarSchema,
    PlanarView,
    verify_ecs_layouts,
    ecs_world_init,
    ecs_world_reset,
    ecs_world_destroy,
    ecs_ensure_cmd_buffers,
    ecs_cmd_push_worker,
    ecs_cmd_flush,
    ecs_advance_epoch,
    ecs_clear_dirty_channel,
    ecs_is_alive,
    ecs_spawn_archetype,
    ecs_spawn_dynamic_archetype_256,
    ecs_spawn_batch_dynamic_256,
    ecs_despawn,
    ecs_despawn_recursive,
    ecs_set_local_pos,
    ecs_get_pos_checked,
    ecs_get_telemetry,
    ecs_transition_component,
    ecs_register_typed,
    ecs_register_cold,
    ecs_set_typed,
    ecs_get_typed,
    ecs_set_cold,
    ecs_get_cold,
    ecs_arch_planar_view,
    ecs_get_comp_name,
    ecs_get_component_field_range,
    ecs_make_query_cache_256,
    ecs_make_schedule,
    ecs_schedule_run,
    ecs_propagate_waves,
    ecs_register_relation,
    ecs_reparent,
    ecs_set_sparse_component,
    ecs_get_sparse_component,
    ecs_add_relation,
    ecs_remove_relation,
    ecs_has_relation,
    ecs_instantiate_prefab,
    ecs_get_inherited,
    ecs_register_component,
    ecs_register_component_at_id,
    ecs_find_component_by_hash,
    ecs_transition_comp_id,
    ecs_set_dynamic_blob,
    ecs_get_dynamic_blob,
    ecs_world_snapshot_save,
    ecs_world_snapshot_load,
)


# =========================================================================
# Standalone C-ABI Allocator (no PAL/ABI dependency) + Leak Tracking
# =========================================================================
def _standalone_alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var a = UInt64(align) if align >= 64 else UInt64(64)
    var s = (size + a - 1) & ~(a - 1)
    if s == 0:
        s = a
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](a, s)
    if Int(p) == 0:
        return None
    var bytes = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(p))
    for i in range(Int(s)):
        bytes[unsafe_offset=i] = 0
    return p


def _standalone_free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    _ = size
    if Int(ptr) != 0:
        external_call["free", NoneType](ptr)


# Tracked allocator using a fixed thread-local/static-like global counter slot via malloc'd cell
struct LeakTracker(TrivialRegisterPassable):
    var live_allocs: Int64
    var live_bytes: Int64


# Store address of active tracker in a 64B header prefix so callbacks remain pure thin abi("C")!
def _tracked_alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    return _standalone_alloc(size, align)


def _tracked_free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    _standalone_free(ptr, size)


# =========================================================================
# Test Component Structs
# =========================================================================
@fieldwise_init
struct WrapHealth(TrivialRegisterPassable):
    var hp: Float32


@fieldwise_init
struct BoolFlags(TrivialRegisterPassable):
    var active: Bool
    var layer: UInt8
    var mask: UInt16


@fieldwise_init
struct Vec3Pod(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct RigidState(TrivialRegisterPassable):
    var pos: Vec3Pod
    var vel: Vec3Pod
    var yaw_angle: Float32
    var mass: Float64
    var flags: UInt32
    var active: Bool


@fieldwise_init
struct PrefabStats(TrivialRegisterPassable):
    var armor: Float32
    var xp_reward: UInt32
    var faction: UInt64


struct UnregComp(TrivialRegisterPassable):
    var v: UInt32


def _poison_free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    """Scribbles freed pages so any use-after-free read yields 0xAB garbage."""
    var bytes = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(ptr))
    for i in range(Int(size)):
        bytes[unsafe_offset=i] = 0xAB
    _standalone_free(ptr, size)


def _field_name_str(fd: FieldDesc) -> String:
    var out = String()
    var n = Int(fd.name_len)
    if n > 24:
        n = 24
    for i in range(n):
        out += chr(Int(fd.name_byte(i)))
    return out


def _comp_name_str(world: EcsWorld, cid: Int) -> String:
    var buf = List[UInt8](capacity=32)
    for _ in range(32):
        buf.append(0)
    var out_p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var n = ecs_get_comp_name(world, cid, out_p, 32)
    var out = String()
    for i in range(n):
        out += chr(Int(buf[i]))
    return out


def _matches(world: EcsWorld, query: QueryCache) -> List[Int]:
    """Archetypes that a query with these masks visits."""
    var found = List[Int]()
    for i in range(Int(world.archetype_count)):
        if archetype_matches(world.archetypes()[unsafe_offset=i], query):
            found.append(i)
    return found^


# =========================================================================
# 1. Layouts, Defaults, and Pure ECS Velocity Integration
# =========================================================================
def test_standalone_layouts_and_step() raises:
    verify_types_layouts()
    verify_ecs_layouts()
    assert_equal(size_of[PlanarSchemaInfo](), 32)
    assert_equal(size_of[Archetype](), 512)
    assert_equal(size_of[SlabHeader](), 128)
    assert_equal(size_of[CompPlanarLayout](), 64)
    assert_equal(size_of[CompNameEntry](), 32)

    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 1024, _standalone_free), Int32(0))
    var e = ecs_spawn_archetype(
        w, _standalone_alloc, _standalone_free,
        COMP_TRANSFORM | COMP_VELOCITY | COMP_WORLD | COMP_RENDER, 0, INVALID_ENTITY,
        1.0, 2.0, 3.0, 10.0, 0.0, 0.0,
    )
    assert_true(e != INVALID_ENTITY)
    var ep = ecs_advance_epoch(w)
    _ = system_integrate_velocity_parallel(
        w.archetypes(), Int(w.archetype_count), w.job_ctx(), w.slab_scratch(),
        MAX_SLAB_SCRATCH, Float32(0.1), ep, None, False, w.entities_ptr,
    )
    _ = ecs_propagate_waves(w, False)
    assert_equal(w.alive_entity_count, UInt32(1))
    assert_almost_equal(ecs_get_telemetry(w, e).world_x, Float32(2.0), atol=1e-4)
    ecs_world_destroy(w, _standalone_free)


def test_default_velocity_integration() raises:
    for vy, lane, render in [
        (-5, 0, False), (0, 0, False), (5, 0, False), (5, 7, False), (5, 0, True), (5, 7, True),
    ]:
        var w = EcsWorld.empty()
        assert_equal(ecs_world_init(w, _standalone_alloc, 1024, _standalone_free), Int32(0))
        var mask = COMP_TRANSFORM | COMP_WORLD | COMP_VELOCITY
        if render: mask |= COMP_RENDER
        var e = INVALID_ENTITY
        for _ in range(lane + 1):
            e = ecs_spawn_archetype(
                w, _standalone_alloc, _standalone_free, mask, 0, INVALID_ENTITY,
                0, 0, 0, 1, Float32(vy), 1, yaw=0.25,
            )
        assert_true(e != INVALID_ENTITY)
        var rec = w.entities()[unsafe_offset=Int(entity_index(e))]
        assert_equal(Int(rec.row_in_slab), lane)
        for _ in range(60):
            var ep = ecs_advance_epoch(w)
            _ = system_integrate_velocity_parallel(
                w.archetypes(), Int(w.archetype_count), w.job_ctx(), w.slab_scratch(),
                MAX_SLAB_SCRATCH, Float32(1.0 / 60.0), ep, None, False, w.entities_ptr,
            )
            _ = ecs_propagate_waves(w, False)
        var p = ecs_get_telemetry(w, e)
        assert_almost_equal(p.world_x, Float32(1), atol=0.001)
        assert_almost_equal(p.world_y, Float32(vy), atol=0.001)
        assert_almost_equal(p.world_z, Float32(1), atol=0.001)
        assert_equal(slab_col_f32(rec.slab_ptr, COL_VEL_X)[unsafe_offset=lane], Float32(1))
        assert_equal(slab_col_f32(rec.slab_ptr, COL_VEL_Y)[unsafe_offset=lane], Float32(vy))
        assert_equal(slab_col_f32(rec.slab_ptr, COL_VEL_Z)[unsafe_offset=lane], Float32(1))
        if render:
            assert_equal(slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=lane], Float32(0.25))
        ecs_world_destroy(w, _standalone_free)


# =========================================================================
# 2. STORAGE_TABLE_PLANAR_SOA, PlanarView[T], Reflection, GPU Layout 10M
# =========================================================================
def test_standalone_planar_soa_reflection_and_gpu_layout() raises:
    # A. 1-field wrapper struct MUST NOT collapse to DTYPE_OPAQUE_POD
    comptime assert PlanarSchema[WrapHealth].LEAF_COUNT == 1
    comptime assert PlanarSchema[WrapHealth].IS_GPU_POD
    comptime assert PlanarSchema[WrapHealth].IS_PLANAR_ELIGIBLE
    var wh_dt = PlanarSchema[WrapHealth].leaf_dtypes()
    assert_equal(wh_dt[0], DTYPE_F32)
    assert_true(wh_dt[0] != DTYPE_OPAQUE_POD)

    # B. Bool leaf: DTYPE_BOOL, rejected by _is_gpu_pod, allowed in CPU planar SoA
    comptime assert PlanarSchema[BoolFlags].LEAF_COUNT == 3
    comptime assert not PlanarSchema[BoolFlags].IS_GPU_POD
    comptime assert PlanarSchema[BoolFlags].IS_PLANAR_ELIGIBLE
    var bf_dt = PlanarSchema[BoolFlags].leaf_dtypes()
    assert_equal(bf_dt[0], DTYPE_BOOL)

    # C. Nested RigidState: 10 leaves (pos.{x,y,z}, vel.{x,y,z}, yaw_angle, mass, flags, active)
    comptime assert PlanarSchema[RigidState].LEAF_COUNT == 10
    comptime assert not PlanarSchema[RigidState].IS_GPU_POD  # has Bool!
    comptime assert PlanarSchema[RigidState].IS_PLANAR_ELIGIBLE

    # D. 10M GPU_SWARM layout: exact per-leaf align_up_64, 64-bit overflow-safe col_offsets_64!
    var gpu10m = PlanarSchema[RigidState].gpu_layout(10_000_000)
    assert_equal(gpu10m.leaf_count, UInt32(10))
    assert_equal(gpu10m.is_gpu_pod_compatible, UInt8(0))
    # Leaf 0..6 are 4B (40_000_000 B each -> 625_000 blocks of 64B)
    assert_equal(gpu10m.leaf_byte_offset(0), UInt64(0))
    assert_equal(gpu10m.leaf_byte_offset(1), UInt64(40_000_000))
    assert_equal(gpu10m.leaf_byte_offset(7), UInt64(280_000_000))  # mass: Float64
    # Leaf 7 is 8B (80_000_000 B -> NOT 40_000_000!)
    assert_equal(gpu10m.leaf_byte_offset(8), UInt64(360_000_000))  # flags: UInt32
    assert_equal(gpu10m.leaf_byte_offset(9), UInt64(400_000_000))  # active: Bool (1B -> 10_000_000 B)
    assert_equal(gpu10m.total_chunk_bytes, UInt64(410_000_000))
    assert_equal(gpu10m.stride_64, UInt32(80_000_000 >> 6))
    assert_equal(gpu10m.total_blocks_64, UInt32(410_000_000 >> 6))

    # E. Runtime STORAGE_TABLE_PLANAR_SOA lifecycle: register, FieldDesc dotted paths,
    #    chunk promotion (8 -> 64 -> 512), PlanarView[T] 64B-aligned AVX2 tiles,
    #    swap-remove, archetype transition, and binary snapshot roundtrip!
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 2048, _standalone_free), Int32(0))
    var cid_wh = ecs_register_typed[WrapHealth](w, _standalone_alloc, _standalone_free)
    var cid_rs = ecs_register_typed[RigidState](w, _standalone_alloc, _standalone_free)
    assert_equal(w.comp_descs()[unsafe_offset=cid_wh].storage_kind, STORAGE_TABLE_PLANAR_SOA)
    assert_equal(w.comp_descs()[unsafe_offset=cid_rs].storage_kind, STORAGE_TABLE_PLANAR_SOA)

    # Verify dotted nested FieldDesc paths & UI hint flags
    var fs = 0
    var fc = 0
    assert_true(ecs_get_component_field_range(w, cid_rs, fs, fc))
    assert_equal(fc, 10)
    var fds = w.field_descs()
    assert_equal(_field_name_str(fds[unsafe_offset=fs + 0]), "pos.x")
    assert_equal(_field_name_str(fds[unsafe_offset=fs + 2]), "pos.z")
    assert_equal(_field_name_str(fds[unsafe_offset=fs + 3]), "vel.x")
    assert_equal(_field_name_str(fds[unsafe_offset=fs + 6]), "yaw_angle")
    assert_equal(_field_name_str(fds[unsafe_offset=fs + 7]), "mass")
    assert_equal(_field_name_str(fds[unsafe_offset=fs + 9]), "active")
    assert_true((fds[unsafe_offset=fs + 0].flags & FIELD_FLAG_PLANAR_SOA) != 0)
    assert_true((fds[unsafe_offset=fs + 0].flags & FIELD_FLAG_UI_VEC3_GROUP) != 0)
    assert_true((fds[unsafe_offset=fs + 6].flags & FIELD_FLAG_UI_ANGLE) != 0)
    assert_true((fds[unsafe_offset=fs + 9].flags & FIELD_FLAG_UI_CHECKBOX) != 0)

    var wfs = 0
    var wfc = 0
    assert_true(ecs_get_component_field_range(w, cid_wh, wfs, wfc))
    assert_equal(wfc, 1)
    assert_equal(_field_name_str(fds[unsafe_offset=wfs]), "hp")

    # Spawn 80 entities one by one to exercise 8 -> 64 -> 512 chunk promotion on PLANAR_SOA!
    var m = CompMask256.zero()
    m.w0 = COMP_TRANSFORM
    m = m.with_bit(cid_rs)
    var eids = List[UInt64](capacity=80)
    for i in range(80):
        var e = ecs_spawn_dynamic_archetype_256(w, _standalone_alloc, _standalone_free, m.w0, m.w1, m.w2, m.w3)
        assert_true(e != INVALID_ENTITY)
        eids.append(e)
        var rs = RigidState(
            Vec3Pod(Float32(i) * 2.0, Float32(-i), 1.5),
            Vec3Pod(0.5, 0.25, -0.5),
            Float32(i) * 0.1,
            Float64(10.0 + Float64(i) * 0.5),
            UInt32(0x1000 + i),
            (i & 1) == 0,
        )
        assert_true(ecs_set_typed[RigidState](w, _standalone_alloc, _standalone_free, e, cid_rs, rs))

    # All 80 entities must live in promoted 512-cap slab with 100% intact data!
    var r0 = w.entities()[unsafe_offset=Int(entity_index(eids[0]))]
    var arch = w.archetypes()[unsafe_offset=Int(r0.archetype_idx)]
    assert_equal(slab_header(r0.slab_ptr)[].entity_capacity, UInt16(512))
    assert_equal(slab_header(r0.slab_ptr)[].entity_count, UInt16(80))

    # PlanarView[RigidState]: verify 64B alignment on every leaf & 1-instruction AVX2 SIMD tile edit!
    var pv = ecs_arch_planar_view[RigidState](arch, r0.slab_ptr, cid_rs)
    assert_true(pv.is_valid())
    for lf in range(10):
        assert_equal(Int(pv.leaf_col_addrs[lf]) & 63, 0)
    var t_px = pv.load_f32_tile(0, 0)
    var t_vx = pv.load_f32_tile(3, 0)
    pv.store_f32_tile(0, 0, t_px + t_vx * TileF32(10.0))
    assert_almost_equal(pv.col_f32(0)[unsafe_offset=5], Float32(15.0), atol=1e-5)
    assert_almost_equal(pv.col_ptr[DType.float64](7)[unsafe_offset=79], Float64(49.5), atol=1e-6)
    assert_equal(pv.col_u32(8)[unsafe_offset=79], UInt32(0x1000 + 79))

    # Swap-remove middle entity (eids[10]): tail entity (eids[79]) moves into row 10 with ALL 10 leaves intact!
    assert_true(ecs_despawn(w, eids[10]))
    var out79 = RigidState(Vec3Pod(0, 0, 0), Vec3Pod(0, 0, 0), 0.0, 0.0, 0, False)
    assert_true(ecs_get_typed[RigidState](w, eids[79], cid_rs, out79))
    assert_almost_equal(out79.pos.x, Float32(158.0), atol=1e-5)
    assert_almost_equal(out79.mass, Float64(49.5), atol=1e-6)
    assert_equal(out79.flags, UInt32(0x1000 + 79))
    assert_equal(out79.active, False)

    # Archetype transition (+COMP_VELOCITY) preserves ALL 10 planar leaves cleanly!
    assert_true(ecs_transition_component(w, _standalone_alloc, _standalone_free, eids[5], COMP_VELOCITY, 0))
    var out5 = RigidState(Vec3Pod(0, 0, 0), Vec3Pod(0, 0, 0), 0.0, 0.0, 0, False)
    assert_true(ecs_get_typed[RigidState](w, eids[5], cid_rs, out5))
    assert_almost_equal(out5.pos.x, Float32(15.0), atol=1e-5)
    assert_almost_equal(out5.mass, Float64(12.5), atol=1e-6)
    assert_equal(out5.flags, UInt32(0x1005))
    assert_equal(out5.active, False)

    # binary snapshot roundtrip preserves STORAGE_TABLE_PLANAR_SOA cleanly!
    var snap_buf = _standalone_alloc(1 << 18, 64).value()
    var slen = ecs_world_snapshot_save(w, UInt64(Int(snap_buf)), 1 << 18, True)
    assert_true(slen > 64)
    var w2 = EcsWorld.empty()
    assert_equal(ecs_world_init(w2, _standalone_alloc, 2048, _standalone_free), Int32(0))
    _ = ecs_register_typed[WrapHealth](w2, _standalone_alloc, _standalone_free)
    var cid_rs2 = ecs_register_typed[RigidState](w2, _standalone_alloc, _standalone_free)
    assert_equal(cid_rs2, cid_rs)
    assert_equal(ecs_world_snapshot_load(w2, _standalone_alloc, _standalone_free, UInt64(Int(snap_buf)), slen), Int32(79))
    var out5_b = RigidState(Vec3Pod(0, 0, 0), Vec3Pod(0, 0, 0), 0.0, 0.0, 0, False)
    assert_true(ecs_get_typed[RigidState](w2, eids[5], cid_rs2, out5_b))
    assert_almost_equal(out5_b.pos.x, Float32(15.0), atol=1e-5)
    assert_almost_equal(out5_b.mass, Float64(12.5), atol=1e-6)
    assert_equal(out5_b.flags, UInt32(0x1005))

    _standalone_free(snap_buf, 1 << 18)
    ecs_world_destroy(w2, _standalone_free)
    ecs_world_destroy(w, _standalone_free)


# =========================================================================
# 3. Compile-Time AccessSpec & Auto-DAG Scheduler
# =========================================================================
@fieldwise_init
struct AutoDagCtx(TrivialRegisterPassable):
    var trace_ptr: UInt64
    var count: UInt32
    var pad0: UInt32


def _auto_sys_0(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var c = Pointer[AutoDagCtx, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c[].trace_ptr))[unsafe_offset=Int(c[].count)] = 0
    c[].count += 1
    _ = w_addr ^ UInt64(wid) ^ UInt64(ep)


def _auto_sys_1(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var c = Pointer[AutoDagCtx, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c[].trace_ptr))[unsafe_offset=Int(c[].count)] = 0
    c[].count += 1
    c[].pad0 += 1
    _ = w_addr ^ UInt64(wid) ^ UInt64(ep)


def _auto_sys_2(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var c = Pointer[AutoDagCtx, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c[].trace_ptr))[unsafe_offset=Int(c[].count)] = 1
    c[].count += 1
    _ = w_addr ^ UInt64(wid) ^ UInt64(ep)


def _auto_sys_3(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var c = Pointer[AutoDagCtx, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c[].trace_ptr))[unsafe_offset=Int(c[].count)] = 2
    c[].count += 1
    _ = w_addr ^ UInt64(wid) ^ UInt64(ep)


def test_standalone_access_spec_auto_dag() raises:
    # Compile-time disjointness & aliasing detection
    comptime assert access_is_disjoint[Read[CoreTransform], Mut[CoreVelocity], With[CoreRender], Without[CoreData]]()
    comptime assert access_is_disjoint[Read[CoreTransform], Read[CoreTransform]]()
    comptime assert not access_is_disjoint[Mut[CoreTransform], Read[CoreTransform]]()
    comptime assert not access_is_disjoint[Mut[CoreTransform], Mut[CoreTransform]]()
    comptime assert not access_is_disjoint[With[CoreTransform], Without[CoreTransform]]()
    comptime assert not access_is_disjoint[Mut[WrapHealth], Read[WrapHealth]]()
    comptime assert not access_is_disjoint[Mut[WrapHealth], Mut[WrapHealth]]()
    assert_disjoint_access[Read[CoreTransform], Mut[CoreVelocity], Mut[WrapHealth]]()

    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 512, _standalone_free), Int32(0))
    var cid_hp = ecs_register_typed[WrapHealth](w, _standalone_alloc, _standalone_free)
    var cid_bf = ecs_register_typed[BoolFlags](w, _standalone_alloc, _standalone_free)

    var trace = List[UInt32](capacity=8)
    for _ in range(8):
        trace.append(99)
    var ctx = AutoDagCtx(UInt64(Int(trace.unsafe_ptr())), 0, 0)
    var c_addr = UInt64(Int(Pointer(to=ctx)))

    var f0: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _auto_sys_0
    var f1: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _auto_sys_1
    var f2: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _auto_sys_2
    var f3: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _auto_sys_3

    var sched = ecs_make_schedule(w)
    assert_equal(ecs_schedule_add_typed[Mut[CoreTransform]](w, sched, Pointer(to=f0).unsafe_bitcast[UInt64]()[], c_addr), 0)
    assert_equal(ecs_schedule_add_typed[Mut[WrapHealth]](w, sched, Pointer(to=f1).unsafe_bitcast[UInt64]()[], c_addr), 1)
    assert_equal(ecs_schedule_add_typed[Read[CoreTransform], Mut[CoreVelocity]](w, sched, Pointer(to=f2).unsafe_bitcast[UInt64]()[], c_addr), 2)
    assert_equal(ecs_schedule_add_typed[Read[CoreVelocity], Read[WrapHealth], Mut[BoolFlags]](w, sched, Pointer(to=f3).unsafe_bitcast[UInt64]()[], c_addr), 3)

    assert_equal(schedule_build(sched), UInt32(3))
    var waves = ecs_schedule_run(w, sched, _standalone_alloc, _standalone_free, None, False)
    assert_equal(waves, UInt32(3))
    assert_equal(ctx.count, UInt32(4))
    assert_equal(ctx.pad0, UInt32(1))
    assert_equal(trace[0], UInt32(0))
    assert_equal(trace[1], UInt32(0))
    assert_equal(trace[2], UInt32(1))
    assert_equal(trace[3], UInt32(2))

    # Typed query builder
    var qc = ecs_make_query_typed[Read[CoreTransform], With[WrapHealth], Without[BoolFlags]](w, 0)
    var inc = CompMask256(qc.include_lo, qc.include_hi, qc.include_w2, qc.include_w3)
    var exc = CompMask256(qc.exclude_lo, qc.exclude_hi, qc.exclude_w2, qc.exclude_w3)
    assert_true(inc.has(0))
    assert_true(inc.has(cid_hp))
    assert_true(exc.has(cid_bf))
    assert_true(exc.has(5))  # COMP_PREFAB (bit 5) auto-excluded!
    assert_true(exc.has(6))  # COMP_DISABLED (bit 6) auto-excluded!

    # Unregistered required component matches nothing (never silently matches all)
    for _ in range(5):
        _ = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
    assert_true(len(_matches(w, ecs_make_query_typed[Read[CoreTransform]](w, 0))) > 0)
    assert_equal(len(_matches(w, ecs_make_query_typed[Read[CoreTransform], Read[UnregComp]](w, 1))), 0)
    _ = trace[0]
    ecs_world_destroy(w, _standalone_free)


# =========================================================================
# 4. Unfragmented Lazy Prefabs (`(IsA, Prefab)` + COW Override + Depth-8 Chain)
# =========================================================================
def test_standalone_unfragmented_prefabs() raises:
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 2048, _standalone_free), Int32(0))
    var cid_hp = ecs_register_typed[WrapHealth](w, _standalone_alloc, _standalone_free)
    var cid_stats = ecs_register_cold[PrefabStats](w, _standalone_alloc, _standalone_free)

    # Create 2 distinct prefabs (base + elite inheriting from base)
    var pm = CompMask256.zero()
    pm.w0 = COMP_TRANSFORM | COMP_VELOCITY | COMP_PREFAB
    pm = pm.with_bit(cid_hp)
    pm = pm.with_bit(cid_stats)

    var pref_base = ecs_spawn_dynamic_archetype_256(w, _standalone_alloc, _standalone_free, pm.w0, pm.w1, pm.w2, pm.w3)
    var pref_elite = ecs_spawn_dynamic_archetype_256(w, _standalone_alloc, _standalone_free, pm.w0, pm.w1, pm.w2, pm.w3)
    ecs_set_local_pos(w, pref_base, 1.0, 2.0, 3.0)
    ecs_set_local_pos(w, pref_elite, 10.0, 20.0, 30.0)
    assert_true(ecs_set_typed[WrapHealth](w, _standalone_alloc, _standalone_free, pref_base, cid_hp, WrapHealth(100.0)))
    assert_true(ecs_set_typed[WrapHealth](w, _standalone_alloc, _standalone_free, pref_elite, cid_hp, WrapHealth(500.0)))
    assert_true(ecs_set_cold[PrefabStats](w, _standalone_alloc, _standalone_free, pref_base, cid_stats, PrefabStats(25.0, 50, 0xA1)))
    assert_true(ecs_set_cold[PrefabStats](w, _standalone_alloc, _standalone_free, pref_elite, cid_stats, PrefabStats(90.0, 250, 0xE2)))

    # Instantiate 64 from base and 64 from elite -> MUST land in the SAME 1 unfragmented archetype!
    var b_eids = List[UInt64](capacity=64)
    var e_eids = List[UInt64](capacity=64)
    for _ in range(64):
        b_eids.append(0)
        e_eids.append(0)
    assert_equal(ecs_instantiate_prefab(w, _standalone_alloc, _standalone_free, pref_base, 64, UInt64(Int(b_eids.unsafe_ptr()))), 64)
    assert_equal(ecs_instantiate_prefab(w, _standalone_alloc, _standalone_free, pref_elite, 64, UInt64(Int(e_eids.unsafe_ptr()))), 64)

    var rb = w.entities()[unsafe_offset=Int(entity_index(b_eids[0]))]
    var re = w.entities()[unsafe_offset=Int(entity_index(e_eids[0]))]
    assert_equal(rb.archetype_idx, re.archetype_idx)
    var inst_arch = w.archetypes()[unsafe_offset=Int(rb.archetype_idx)]
    assert_equal(inst_arch.prefab_pair, UInt64(0))
    assert_equal(inst_arch.comp_mask & COMP_PREFAB, UInt64(0))
    assert_equal(Int(inst_arch.cold_blob_col_count), 0)  # Cold data stays on prefab, zero per-instance copy!

    # Verify REL_ISA edges & hot copied values
    assert_true(ecs_has_relation(w, b_eids[0], REL_ISA, pref_base))
    assert_true(ecs_has_relation(w, e_eids[0], REL_ISA, pref_elite))
    var hp_b = WrapHealth(0.0)
    var hp_e = WrapHealth(0.0)
    assert_true(ecs_get_typed[WrapHealth](w, b_eids[7], cid_hp, hp_b))
    assert_true(ecs_get_typed[WrapHealth](w, e_eids[7], cid_hp, hp_e))
    assert_almost_equal(hp_b.hp, Float32(100.0), atol=1e-5)
    assert_almost_equal(hp_e.hp, Float32(500.0), atol=1e-5)

    # Verify O(1) lazy inheritance of cold PrefabStats via ecs_get_inherited[T]!
    var st_b = PrefabStats(0.0, 0, 0)
    var st_e = PrefabStats(0.0, 0, 0)
    assert_true(ecs_get_inherited[PrefabStats](w, b_eids[3], cid_stats, st_b))
    assert_true(ecs_get_inherited[PrefabStats](w, e_eids[3], cid_stats, st_e))
    assert_almost_equal(st_b.armor, Float32(25.0), atol=1e-5)
    assert_equal(st_b.xp_reward, UInt32(50))
    assert_almost_equal(st_e.armor, Float32(90.0), atol=1e-5)
    assert_equal(st_e.faction, UInt64(0xE2))

    # COW override on instance does NOT mutate prefab or siblings
    assert_true(ecs_set_typed[WrapHealth](w, _standalone_alloc, _standalone_free, b_eids[3], cid_hp, WrapHealth(42.0)))
    var hp_ov = WrapHealth(0.0)
    var hp_sib = WrapHealth(0.0)
    assert_true(ecs_get_inherited[WrapHealth](w, b_eids[3], cid_hp, hp_ov))
    assert_true(ecs_get_inherited[WrapHealth](w, b_eids[4], cid_hp, hp_sib))
    assert_almost_equal(hp_ov.hp, Float32(42.0), atol=1e-5)
    assert_almost_equal(hp_sib.hp, Float32(100.0), atol=1e-5)

    # Multi-level REL_ISA chain (depth 6): inst -> p5 -> p4 -> p3 -> p2 -> p1 -> p0(has PrefabStats)
    var p_prev = pref_base
    for _ in range(5):
        var p_next = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM | COMP_PREFAB, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
        assert_true(ecs_add_relation(w, _standalone_alloc, _standalone_free, p_next, REL_ISA, p_prev))
        p_prev = p_next
    var deep_inst = INVALID_ENTITY
    assert_equal(ecs_instantiate_prefab(w, _standalone_alloc, _standalone_free, p_prev, 1, UInt64(Int(Pointer(to=deep_inst)))), 1)
    var st_deep = PrefabStats(0.0, 0, 0)
    assert_true(ecs_get_inherited[PrefabStats](w, deep_inst, cid_stats, st_deep))
    assert_equal(st_deep.xp_reward, UInt32(50))

    # Default query excludes COMP_PREFAB entities (sees only 129 instances, not the 7 prefabs!)
    var visited = _matches(w, ecs_make_query_cache_256(w, 0, CompMask256.from_lo(COMP_TRANSFORM)))
    assert_equal(len(visited), 2)
    for aidx in visited:
        assert_equal(w.archetypes()[unsafe_offset=aidx].comp_mask & COMP_PREFAB, UInt64(0))

    ecs_world_destroy(w, _standalone_free)


def test_standalone_instantiate_non_prefab_promotes_source_chunk() raises:
    # Instancing a non-COMP_PREFAB source targets its own archetype; chunk promotion must not leave a dangling source row.
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 512, _poison_free), Int32(0))
    var cid = ecs_register_component(w, _standalone_alloc, 0xB10B_0256, 256, 16, STORAGE_TABLE_BLOB, free_fn=_poison_free)
    var m = CompMask256.zero().with_bit(cid)
    m.w0 = COMP_TRANSFORM
    var eids = List[UInt64](capacity=70)
    for _ in range(70):
        eids.append(0)
    # 16 fillers promote the archetype to a 64-row (> 16 KiB, PAL-freed) chunk before the source spawns
    assert_equal(ecs_spawn_batch_dynamic_256(w, _standalone_alloc, _poison_free, 16, m, UInt64(Int(eids.unsafe_ptr()))), 16)
    var src = ecs_spawn_dynamic_archetype_256(w, _standalone_alloc, _poison_free, m.w0, m.w1, m.w2, m.w3)
    ecs_set_local_pos(w, src, 4.0, 5.0, 6.0)
    var pat = List[UInt8](capacity=256)
    for i in range(256):
        pat.append(UInt8(i))
    assert_true(ecs_set_dynamic_blob(w, _standalone_alloc, _poison_free, src, cid, UInt64(Int(pat.unsafe_ptr())), 256))

    assert_equal(ecs_instantiate_prefab(w, _standalone_alloc, _poison_free, src, 70, UInt64(Int(eids.unsafe_ptr()))), 70)
    for k in range(70):
        var x: Float32 = 0.0
        var y: Float32 = 0.0
        var z: Float32 = 0.0
        assert_true(ecs_get_pos_checked(w, eids[k], x, y, z))
        assert_almost_equal(z, Float32(6.0), atol=1e-6)
        var b = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(ecs_get_dynamic_blob(w, eids[k], cid)))
        for i in range(0, 256, 17):
            assert_equal(b[unsafe_offset=i], UInt8(i))
    ecs_world_destroy(w, _poison_free)


# =========================================================================
# 5. Residency Filter, CompNameEntry + Core FieldDesc, Reset + Exact Handles
# =========================================================================
def test_standalone_residency_names_reset_and_exact_handles() raises:
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 1024, _standalone_free), Int32(0))

    # A. Core CompNameEntry + built-in FieldDescs for cid 0..7
    assert_equal(_comp_name_str(w, 0), "Transform")
    assert_equal(_comp_name_str(w, 1), "Velocity")
    assert_equal(_comp_name_str(w, 2), "WorldTransform")
    assert_equal(_comp_name_str(w, 3), "Render")
    assert_equal(_comp_name_str(w, 4), "Hierarchy")
    assert_equal(_comp_name_str(w, 5), "Prefab")
    assert_equal(_comp_name_str(w, 6), "Disabled")
    assert_equal(_comp_name_str(w, 7), "Data")
    var cf_start = 0
    var cf_cnt = 0
    assert_true(ecs_get_component_field_range(w, 0, cf_start, cf_cnt))
    assert_equal(cf_cnt, 3)  # local_x, local_y, local_z
    assert_equal(_field_name_str(w.field_descs()[unsafe_offset=cf_start]), "local_x")
    var rf_start = 0
    var rf_cnt = 0
    assert_true(ecs_get_component_field_range(w, 3, rf_start, rf_cnt))
    assert_equal(rf_cnt, 6)  # scale_x/y/z, yaw, packed_meta, gpu_slot
    assert_equal(_field_name_str(w.field_descs()[unsafe_offset=rf_start + 3]), "yaw")

    var cid_hp = ecs_register_typed[WrapHealth](w, _standalone_alloc, _standalone_free)
    var hp_nm = _comp_name_str(w, cid_hp)
    assert_true(hp_nm.byte_length() > 0)

    # B. Archetype.residency filtering (RESIDENCY_GPU_SWARM skipped by CPU queries & integrate!)
    var e_cpu = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM | COMP_VELOCITY, 0, INVALID_ENTITY, 1.0, 0.0, 0.0)
    var e_gpu = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM | COMP_VELOCITY | COMP_DATA, 0, INVALID_ENTITY, 1.0, 0.0, 0.0)
    var r_cpu = w.entities()[unsafe_offset=Int(entity_index(e_cpu))]
    var r_gpu = w.entities()[unsafe_offset=Int(entity_index(e_gpu))]
    slab_col_f32(r_cpu.slab_ptr, 3)[unsafe_offset=Int(r_cpu.row_in_slab)] = 10.0
    slab_col_f32(r_gpu.slab_ptr, 3)[unsafe_offset=Int(r_gpu.row_in_slab)] = 10.0
    w.archetypes()[unsafe_offset=Int(r_gpu.archetype_idx)].residency = RESIDENCY_GPU_SWARM

    var visited = _matches(w, ecs_make_query_cache_256(w, 0, CompMask256.from_lo(COMP_TRANSFORM | COMP_VELOCITY)))
    assert_equal(len(visited), 1)
    assert_equal(visited[0], Int(r_cpu.archetype_idx))

    var jctx = IntegrateJobCtx(0, 0.0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    var scratch = List[UInt64](capacity=8)
    for _ in range(8):
        scratch.append(0)
    _ = system_integrate_velocity_parallel(
        w.archetypes(), Int(w.archetype_count),
        Pointer[IntegrateJobCtx, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=jctx))),
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(scratch.unsafe_ptr())),
        8, Float32(1.0), ecs_advance_epoch(w), None, False, w.entities_ptr,
    )
    var cx: Float32 = 0.0; var cy: Float32 = 0.0; var cz: Float32 = 0.0
    var gx: Float32 = 0.0; var gy: Float32 = 0.0; var gz: Float32 = 0.0
    assert_true(ecs_get_pos_checked(w, e_cpu, cx, cy, cz))
    assert_true(ecs_get_pos_checked(w, e_gpu, gx, gy, gz))
    assert_almost_equal(cx, Float32(11.0), atol=1e-5)  # Integrated on CPU!
    assert_almost_equal(gx, Float32(1.0), atol=1e-5)   # Skipped (GPU_SWARM)!

    # C. ecs_world_reset + SNAP_FLAG_EXACT_HANDLES Undo/Redo & Play-in-Editor!
    # ecs_world_reset clears all entities/slabs/archetypes while preserving registered schemas (comp_count == 65)!
    ecs_world_reset(w, _standalone_free)
    assert_equal(w.alive_entity_count, UInt32(0))
    assert_equal(w.archetype_count, UInt32(0))
    assert_equal(w.comp_count, UInt32(65))

    var cid_h2 = ecs_register_typed[WrapHealth](w, _standalone_alloc, _standalone_free)
    assert_equal(cid_h2, cid_hp)  # Idempotent schema preservation across reset!
    var rel_ally = ecs_register_relation(w, _standalone_alloc, _standalone_free, 0xBEEF, REL_FLAG_ON_DELETE_REMOVE)
    var e0 = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY, 0, INVALID_ENTITY, 1.0, 2.0, 3.0)
    var e1 = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY, 0, e0, 4.0, 5.0, 6.0)
    var e2 = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 7.0, 8.0, 9.0)
    var e3 = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 11.0, 12.0, 13.0)
    # Despawn e1 and respawn -> bumps generation on slot 2; despawn e2 -> creates interior free-list hole below e3!
    assert_true(ecs_despawn(w, e1))
    var e1_gen2 = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY, 0, e0, 40.0, 50.0, 60.0)
    assert_equal(entity_index(e1_gen2), entity_index(e1))
    assert_true(entity_generation(e1_gen2) > entity_generation(e1))
    assert_true(ecs_despawn(w, e2))  # Interior hole (slot 3 < slot 4)!
    assert_true(ecs_set_typed[WrapHealth](w, _standalone_alloc, _standalone_free, e1_gen2, cid_h2, WrapHealth(77.5)))
    assert_true(ecs_add_relation(w, _standalone_alloc, _standalone_free, e1_gen2, rel_ally, e0, 99))

    var buf = _standalone_alloc(1 << 18, 64).value()
    var slen = ecs_world_snapshot_save(w, UInt64(Int(buf)), 1 << 18, True)
    assert_true(slen > 64)
    var flags = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(buf) + 24)[]
    assert_true((flags & SNAP_FLAG_EXACT_HANDLES) != 0)

    # Mutate heavily during "Play-in-Editor", then Reset + Restore exact handles!
    ecs_set_local_pos(w, e0, 999.0, 999.0, 999.0)
    assert_true(ecs_despawn(w, e1_gen2))
    ecs_world_reset(w, _standalone_free)
    assert_equal(ecs_register_typed[WrapHealth](w, _standalone_alloc, _standalone_free), cid_h2)
    assert_equal(ecs_world_snapshot_load(w, _standalone_alloc, _standalone_free, UInt64(Int(buf)), slen), Int32(3))

    # Exact handles preserved bit-for-bit, stale gen-1 handle still rejected (ABA safe)!
    assert_true(ecs_is_alive(w, e0))
    assert_true(ecs_is_alive(w, e1_gen2))
    assert_true(ecs_is_alive(w, e3))
    assert_true(not ecs_is_alive(w, e1))
    assert_true(not ecs_is_alive(w, e2))
    var hp_rest = WrapHealth(0.0)
    assert_true(ecs_get_typed[WrapHealth](w, e1_gen2, cid_h2, hp_rest))
    assert_almost_equal(hp_rest.hp, Float32(77.5), atol=1e-5)
    assert_true(ecs_has_relation(w, e1_gen2, rel_ally, e0))
    # Hierarchy restored cleanly
    _ = ecs_propagate_waves(w, True)
    var r_c = w.entities()[unsafe_offset=Int(entity_index(e1_gen2))]
    assert_almost_equal(slab_col_f32(r_c.slab_ptr, COL_WORLD_X)[unsafe_offset=Int(r_c.row_in_slab)], Float32(41.0), atol=1e-4)

    # Free-list reconstructed cleanly: next spawn pops interior hole slot 3 with bumped generation!
    var e_reused = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
    assert_equal(entity_index(e_reused), entity_index(e2))
    assert_true(entity_generation(e_reused) > entity_generation(e2))
    # Non-empty world rejects SNAP_FLAG_EXACT_HANDLES atomically!
    assert_true(ecs_world_snapshot_load(w, _standalone_alloc, _standalone_free, UInt64(Int(buf)), slen) < 0)
    assert_equal(w.alive_entity_count, UInt32(4))

    # Replacement validates the entire snapshot before releasing live entities.
    var addr = UInt64(Int(buf))
    var version = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(buf) + 8)
    var saved_version = version[]
    version[] = 0
    assert_true(ecs_world_snapshot_load(w, _standalone_alloc, _standalone_free, addr, slen, replace_existing=True) < 0)
    version[] = saved_version
    assert_true(ecs_world_snapshot_load(w, _standalone_alloc, _standalone_free, addr, slen - 1, replace_existing=True) < 0)
    assert_equal(w.alive_entity_count, UInt32(4))
    assert_true(ecs_is_alive(w, e_reused))
    assert_true(ecs_has_relation(w, e1_gen2, rel_ally, e0))

    assert_equal(ecs_world_snapshot_load(w, _standalone_alloc, _standalone_free, addr, slen, replace_existing=True), Int32(3))
    assert_equal(w.alive_entity_count, UInt32(3))
    assert_true(not ecs_is_alive(w, e_reused))
    assert_true(ecs_has_relation(w, e1_gen2, rel_ally, e0))
    assert_true(ecs_get_typed[WrapHealth](w, e1_gen2, cid_h2, hp_rest))
    assert_almost_equal(hp_rest.hp, Float32(77.5), atol=1e-5)

    _standalone_free(buf, 1 << 18)
    ecs_world_destroy(w, _standalone_free)


def test_simd_sincos_range_reduction() raises:
    # 1. Sweep 4097 evenly spaced angles in [-2*pi, 2*pi], rounding each to Float32
    #    before evaluating Float64 reference; both ECS and math must be within 2e-7.
    comptime N = 4097
    comptime TWO_PI: Float64 = 6.28318530717958647692
    var tol: Float64 = 2e-7
    var i = 0
    while i < N:
        var v = TileF32(0.0)
        for lane in range(TILE_WIDTH):
            var idx = i + lane if i + lane < N else N - 1
            var ang64 = -TWO_PI + (Float64(idx) / Float64(N - 1)) * (2.0 * TWO_PI)
            v[lane] = Float32(ang64)
        var ecs_sc = sincos_tile(v)
        var math_sc = sincos_tile_fast(v)
        for lane in range(TILE_WIDTH):
            var x_f64 = Float64(v[lane])
            var ref_s = f64_sin(x_f64)
            var ref_c = f64_cos(x_f64)
            assert_equal(ecs_sc[0][lane], math_sc[0][lane])
            assert_equal(ecs_sc[1][lane], math_sc[1][lane])
            assert_true(abs(Float64(ecs_sc[0][lane]) - ref_s) < tol)
            assert_true(abs(Float64(ecs_sc[1][lane]) - ref_c) < tol)
        i += TILE_WIDTH

    # 2. Mixed SIMD lanes with normal + large angles (+-100000000 and +-123456792 rad)
    var mixed = TileF32(
        Float32(0.5),
        Float32(100000000.0),
        Float32(-100000000.0),
        Float32(123456792.0),
        Float32(-123456792.0),
        Float32(-1.25),
        Float32(3.1415926),
        Float32(-6.2831853),
    )
    var ecs_m = sincos_tile(mixed)
    var math_m = sincos_tile_fast(mixed)
    for lane in range(TILE_WIDTH):
        var s = ecs_m[0][lane]
        var c = ecs_m[1][lane]
        assert_false(isnan(s) or isinf(s))
        assert_false(isnan(c) or isinf(c))
        assert_true(s >= Float32(-1.0) and s <= Float32(1.0))
        assert_true(c >= Float32(-1.0) and c <= Float32(1.0))
        assert_equal(s, math_m[0][lane])
        assert_equal(c, math_m[1][lane])
        var x_f64 = Float64(mixed[lane])
        assert_true(abs(Float64(s) - f64_sin(x_f64)) < tol)
        assert_true(abs(Float64(c) - f64_cos(x_f64)) < tol)

    # 3. Extreme float32 inputs beyond 2e9 rad remain finite and bounded in [-1, 1]
    var extreme = TileF32(
        Float32(1e12),
        Float32(-1e12),
        Float32(1e20),
        Float32(-1e20),
        Float32(123456792.0),
        Float32(-123456792.0),
        Float32(0.0),
        Float32(1.0),
    )
    var ext_sc = sincos_tile(extreme)
    var ext_math = sincos_tile_fast(extreme)
    for lane in range(TILE_WIDTH):
        var s = ext_sc[0][lane]
        var c = ext_sc[1][lane]
        assert_false(isnan(s) or isinf(s))
        assert_false(isnan(c) or isinf(c))
        assert_true(s >= Float32(-1.0) and s <= Float32(1.0))
        assert_true(c >= Float32(-1.0) and c <= Float32(1.0))
        assert_equal(s, ext_math[0][lane])
        assert_equal(c, ext_math[1][lane])


@__annotation(EcsColdTag(1))
@fieldwise_init
struct AnnotatedColdMeta(TrivialRegisterPassable):
    var lod_bias: Float32
    var sector_id: UInt32


@__annotation(UiColorTag(1))
@fieldwise_init
struct Kin13(TrivialRegisterPassable):
    var x: Float32
    var vx: Float32
    var id: UInt32


def _sweep_kin13_add_vx(view: PlanarView[Kin13]):
    var xs = planar_span_named[Kin13, "x", DType.float32](view)
    var vxs = planar_span_named[Kin13, "vx", DType.float32](view)
    for t in range(view.full_tiles()):
        var xt = planar_load_tile_named[Kin13, "x", DType.float32](view, t)
        var vt = planar_load_tile_named[Kin13, "vx", DType.float32](view, t)
        planar_store_tile_named[Kin13, "x", DType.float32](view, t, xt + vt)
    for row in range(view.full_tiles() * TILE_WIDTH, Int(view.entity_count)):
        xs[row] = xs[row] + vxs[row]


def _sweep_kin13_count(view: PlanarView[Kin13], mut total: Int):
    total += Int(view.entity_count)


def test_mojo_13_typed_views_spans_and_annotations() raises:
    # 1. Enum roundtrips
    assert_true(StorageClass.from_u8(StorageClass.planar_soa.to_u8()) == StorageClass.planar_soa)
    assert_true(StorageClass.from_u8(StorageClass.table_cold.to_u8()) == StorageClass.table_cold)
    assert_true(StorageClass.from_u8(StorageClass.sparse_set.to_u8()) == StorageClass.sparse_set)
    assert_true(EcsStatus.from_code(0) == EcsStatus.ok)
    assert_true(EcsStatus.from_code(-1) == EcsStatus.invalid_entity)
    assert_true(EcsStatus.from_code(-4) == EcsStatus.corrupt_snapshot)

    # 2. Annotation detection & automatic Cold routing
    assert_true(has_struct_annotation[AnnotatedColdMeta, EcsColdTag]())
    assert_false(has_struct_annotation[Kin13, EcsColdTag]())
    assert_true(has_struct_annotation[Kin13, UiColorTag]())

    var world = EcsWorld.empty()
    assert_equal(ecs_world_init(world, _standalone_alloc, 128, _standalone_free), Int32(0))
    var cold_cid = ecs_register_typed[AnnotatedColdMeta](world, _standalone_alloc, _standalone_free)
    var kin_cid = ecs_register_typed[Kin13](world, _standalone_alloc, _standalone_free)
    assert_true(cold_cid >= 0 and kin_cid >= 0)
    assert_equal(world.comp_descs()[unsafe_offset=cold_cid].storage_kind, STORAGE_TABLE_COLD)
    assert_equal(world.comp_descs()[unsafe_offset=kin_cid].storage_kind, STORAGE_TABLE_PLANAR_SOA)

    # 3. Named field index, Span, SIMD tile load/store, and field_ref scatter/gather
    assert_equal(planar_field_index[Kin13, "x"](), 0)
    assert_equal(planar_field_index[Kin13, "vx"](), 1)
    assert_equal(planar_field_index[Kin13, "id"](), 2)

    var mask = CompMask256.zero()
    mask = mask.with_bit(kin_cid)
    for i in range(10):
        var e = ecs_spawn_dynamic_archetype_256(world, _standalone_alloc, _standalone_free, mask.w0, mask.w1, mask.w2, mask.w3)
        assert_true(e != INVALID_ENTITY)
        var rec = world.entities()[unsafe_offset=Int(entity_index(e))]
        var arch = world.archetypes()[unsafe_offset=Int(rec.archetype_idx)]
        var pv = ecs_arch_planar_view[Kin13](arch, rec.slab_ptr, kin_cid)
        assert_true(pv.is_valid())
        planar_write_row[Kin13](pv, Int(rec.row_in_slab), Kin13(Float32(i), Float32(2.5), UInt32(100 + i)))

    ecs_for_each_planar[Kin13, _sweep_kin13_add_vx](world, kin_cid)
    var seen_rows = 0
    ecs_for_each_planar_ctx[Kin13, Int, _sweep_kin13_count](world, kin_cid, seen_rows)
    assert_equal(seen_rows, 10)

    # Check both SIMD tile rows (0..7) and tail rows (8..9) via field_ref read
    var archs = world.archetypes()
    for ai in range(Int(world.archetype_count)):
        var arch = archs[unsafe_offset=ai]
        var slot = arch.find_blob_slot(UInt8(kin_cid))
        if slot < 0:
            continue
        var pv = ecs_arch_planar_view[Kin13](arch, arch.head_slab_ptr, kin_cid)
        var xs = planar_span_named[Kin13, "x", DType.float32](pv)
        assert_equal(len(xs), 10)
        for row in range(10):
            var out_k = Kin13(0.0, 0.0, 0)
            planar_read_row[Kin13](pv, row, out_k)
            assert_almost_equal(out_k.x, Float32(row) + Float32(2.5), atol=1e-5)
            assert_almost_equal(xs[row], out_k.x, atol=1e-5)
            assert_equal(out_k.id, UInt32(100 + row))
    _ = planar_col_named[Kin13, "x", DType.float32]
    ecs_world_destroy(world, _standalone_free)


@__annotation(UiColorTag(1))
@__annotation(UiReadOnlyTag(1))
@fieldwise_init
struct AnnotatedSwatch(Copyable, Movable, TrivialRegisterPassable):
    var c0: Float32
    var c1: Float32
    var c2: Float32


def test_annotation_driven_ui_metadata() raises:
    var out = Array[FieldDesc, 4](fill=FieldDesc.empty())
    var ptr = Pointer[FieldDesc, MutUntrackedOrigin](unsafe_from_address=Int(out.unsafe_ptr()))
    var count = PlanarSchema[AnnotatedSwatch].emit_field_descs(ptr, 4, 7)
    assert_equal(count, 3)
    for i in range(3):
        assert_true((out[i].flags & FIELD_FLAG_UI_COLOR) != 0)
        assert_true((out[i].flags & FIELD_FLAG_UI_READONLY) != 0)


def test_dead_handle_no_resurrection_31bit_gen_and_64_workers() raises:
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 256, _standalone_free), Int32(0))

    # 1. Dead-slot generation preservation across snapshot save/load (prevents resurrection!)
    var s1_g0 = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 1.0, 0.0, 0.0)
    assert_true(ecs_despawn(w, s1_g0))  # slot 1 -> gen 1
    var s1_g1 = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 2.0, 0.0, 0.0)
    assert_equal(entity_index(s1_g1), entity_index(s1_g0))
    assert_equal(entity_generation(s1_g1), UInt32(1))
    assert_true(ecs_despawn(w, s1_g1))  # slot 1 -> gen 2 (dead hole)
    var s1_g2 = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 3.0, 0.0, 0.0)
    assert_equal(entity_generation(s1_g2), UInt32(2))
    assert_true(ecs_despawn(w, s1_g2))  # slot 1 -> gen 3 (dead hole)
    var live_anchor = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 4.0, 0.0, 0.0)
    var s2_g0 = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 5.0, 0.0, 0.0)
    assert_true(ecs_despawn(w, s2_g0))  # trailing dead slot above max live index (gen 1)
    assert_true(not ecs_is_alive(w, s1_g0) and not ecs_is_alive(w, s1_g1) and not ecs_is_alive(w, s1_g2) and not ecs_is_alive(w, s2_g0))

    var buf = _standalone_alloc(1 << 16, 64).value()
    var slen = ecs_world_snapshot_save(w, UInt64(Int(buf)), 1 << 16, True)
    assert_true(slen > 64)
    var snap_flags = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(buf) + 24)[]
    assert_true((snap_flags & SNAP_FLAG_HAS_GENERATIONS) != 0)

    ecs_world_reset(w, _standalone_free)
    assert_equal(ecs_world_snapshot_load(w, _standalone_alloc, _standalone_free, UInt64(Int(buf)), slen), Int32(1))
    assert_true(ecs_is_alive(w, live_anchor))
    assert_true(not ecs_is_alive(w, s1_g0) and not ecs_is_alive(w, s1_g1) and not ecs_is_alive(w, s1_g2) and not ecs_is_alive(w, s2_g0))

    # Spawning into recycled slots must NEVER resurrect s1_g1 (gen 1) or s1_g2 (gen 2) or s2_g0 (gen 0)!
    var reused_a = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 6.0, 0.0, 0.0)
    var reused_b = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 7.0, 0.0, 0.0)
    assert_true(not ecs_is_alive(w, s1_g0) and not ecs_is_alive(w, s1_g1) and not ecs_is_alive(w, s1_g2) and not ecs_is_alive(w, s2_g0))
    assert_true(reused_a != s1_g1 and reused_a != s1_g2 and reused_a != s2_g0)
    assert_true(reused_b != s1_g1 and reused_b != s1_g2 and reused_b != s2_g0)
    _standalone_free(buf, 1 << 16)

    # 2. 31-bit entity generations exceed 16-bit 65536 wrap limit without ABA collision
    ecs_world_reset(w, _standalone_free)
    var first_h = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
    var stale_4464 = INVALID_ENTITY
    var cur_h = first_h
    for cyc in range(70000):
        if cyc == 4464:
            stale_4464 = cur_h
        assert_true(ecs_despawn(w, cur_h))
        cur_h = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
    assert_equal(entity_index(cur_h), entity_index(first_h))
    assert_equal(entity_generation(cur_h), entity_generation(first_h) + UInt32(70000))
    assert_true(ecs_is_alive(w, cur_h))
    assert_true(not ecs_is_alive(w, first_h))
    assert_true(not ecs_is_alive(w, stale_4464))

    # 3. 64-worker lock-free command rings: workers 0..63 distinct, out-of-range rejected
    assert_equal(MAX_WORKERS, 64)
    assert_true(ecs_ensure_cmd_buffers(w, _standalone_alloc))
    var targets = List[UInt64](capacity=5)
    for _ in range(5):
        targets.append(ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 0.0, 0.0, 0.0))
    assert_true(ecs_cmd_push_worker(w, 0, CMD_DESPAWN, targets[0], 0))
    assert_true(ecs_cmd_push_worker(w, 16, CMD_DESPAWN, targets[1], 0))
    assert_true(ecs_cmd_push_worker(w, 31, CMD_DESPAWN, targets[2], 0))
    assert_true(ecs_cmd_push_worker(w, 48, CMD_DESPAWN, targets[3], 0))
    assert_true(ecs_cmd_push_worker(w, 63, CMD_DESPAWN, targets[4], 0))
    assert_equal(w.worker_cmd_count_ptr(0)[], UInt32(1))
    assert_equal(w.worker_cmd_count_ptr(16)[], UInt32(1))
    assert_equal(w.worker_cmd_count_ptr(63)[], UInt32(1))
    assert_false(ecs_cmd_push_worker(w, -1, CMD_DESPAWN, cur_h, 0))
    assert_false(ecs_cmd_push_worker(w, 64, CMD_DESPAWN, cur_h, 0))
    assert_equal(ecs_cmd_flush(w, _standalone_alloc, _standalone_free), UInt32(5))
    for i in range(5):
        assert_false(ecs_is_alive(w, targets[i]))
    assert_true(ecs_is_alive(w, cur_h))
    ecs_world_destroy(w, _standalone_free)


def test_waves_follow_orphans_and_late_hierarchy_tags() raises:
    comptime H = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 512, _standalone_free), Int32(0))
    # One archetype per depth, so that each row has its own dirty tile
    var parent = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, H | (UInt64(1) << 8), 0, INVALID_ENTITY, 100.0, 0.0, 0.0)
    var child = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, H | (UInt64(1) << 9), 0, parent, 10.0, 0.0, 0.0)
    var grand = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, H | (UInt64(1) << 10), 0, child, 1.0, 0.0, 0.0)
    _ = ecs_propagate_waves(w, False)
    assert_equal(ecs_get_telemetry(w, grand).world_x, Float32(111.0))
    ecs_clear_dirty_channel(w, 0)
    assert_true(ecs_despawn(w, parent))
    _ = ecs_propagate_waves(w, False)
    assert_equal(ecs_get_telemetry(w, child).world_x, Float32(10.0))
    assert_equal(ecs_get_telemetry(w, grand).world_x, Float32(11.0))
    var child_slab = w.entities()[unsafe_offset=Int(entity_index(child))].slab_ptr
    assert_true((slab_header(child_slab)[].dirty_pos.changed_sim_mask & 1) != 0)

    # COMP_HIERARCHY added by a transition, a dynamic spawn or an empty batch joins the waves as a root
    var late = Array[UInt64, 3](fill=0)
    late[0] = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM | COMP_WORLD, 0, INVALID_ENTITY, 1.0, 0.0, 0.0)
    assert_true(ecs_transition_component(w, _standalone_alloc, _standalone_free, late[0], COMP_HIERARCHY, 0))
    late[1] = ecs_spawn_dynamic_archetype_256(w, _standalone_alloc, _standalone_free, H, 0)
    assert_equal(ecs_spawn_batch_dynamic_256(w, _standalone_alloc, _standalone_free, 1, CompMask256.from_lo(H), UInt64(Int(Pointer(to=late[2])))), 1)
    for i in range(3):
        ecs_set_local_pos(w, late[i], 7.0, 0.0, 0.0)
    _ = ecs_propagate_waves(w, False)
    for i in range(3):
        assert_equal(ecs_get_telemetry(w, late[i]).world_x, Float32(7.0))
    ecs_world_destroy(w, _standalone_free)


def _react_to_remove(world_addr: UInt64, ctx: UInt64, entity: UInt64, cid_kind: UInt32) abi("C"):
    """`ctx` picks the reaction: 0 despawns the entity again, 1 spawns an heir that it owns, any other sets that sparse component."""
    ref w = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(world_addr))[]
    if ctx == 0:
        _ = ecs_despawn(w, entity)
    elif ctx == 1:
        var heir = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
        _ = ecs_add_relation(w, _standalone_alloc, _standalone_free, heir, w.relations.type_count, entity)
    else:
        var value: UInt64 = 7
        _ = ecs_set_sparse_component(w, _standalone_alloc, _standalone_free, entity, Int(ctx), UInt64(Int(Pointer(to=value))))
        keep(value)


def _world_reacting_to(comp_id: Int, ctx: UInt64) raises -> EcsWorld:
    """No component has the id -1."""
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 4096, _standalone_free), Int32(0))
    _ = ecs_register_observer_comp_id(w, comp_id, OBS_ON_REMOVE, _react_addr(), ctx)
    return w^


def _react_addr() -> UInt64:
    var react: ObserverFn = _react_to_remove
    return Pointer(to=react).unsafe_bitcast[UInt64]()[]


def _spawn_at_origin(mut w: EcsWorld, mask: UInt64) -> UInt64:
    return ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, mask, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)


def test_despawn_from_its_own_callback_is_ignored() raises:
    var w = _world_reacting_to(0, 0)      # no relation store
    assert_true(ecs_despawn(w, _spawn_at_origin(w, COMP_TRANSFORM)))
    assert_equal(w.alive_entity_count, UInt32(0))
    ecs_world_destroy(w, _standalone_free)


def test_despawn_clears_sparse_components_that_callbacks_set() raises:
    var w = _world_reacting_to(-1, 0)
    var cids = Array[Int, 2](fill=0)
    for i in range(2):
        cids[i] = ecs_register_component(w, _standalone_alloc, 0xA1 + UInt64(i), 8, 8, STORAGE_SPARSE_SET, 0, 0, 0, 0, 0, _standalone_free)
    var e = _spawn_at_origin(w, COMP_TRANSFORM)
    _react_to_remove(UInt64(Int(Pointer(to=w))), UInt64(cids[1]), e, 0)
    for i in range(2):          # removing either one sets the other one
        _ = ecs_register_observer_comp_id(w, cids[i], OBS_ON_REMOVE, _react_addr(), UInt64(cids[1 - i]))
    assert_true(ecs_despawn(w, e))
    var reused = _spawn_at_origin(w, COMP_TRANSFORM)
    assert_equal(entity_index(reused), entity_index(e))
    for i in range(2):
        assert_equal(ecs_get_sparse_component(w, reused, cids[i]), UInt64(0))
    ecs_world_destroy(w, _standalone_free)


def test_despawn_reaches_more_victims_than_the_world_holds() raises:
    comptime HEIR = UInt64(1) << 9
    var w = _world_reacting_to(9, 1)
    var owns = ecs_register_relation(w, _standalone_alloc, _standalone_free, 0xA3, REL_FLAG_ON_DELETE_CASCADE)
    var line = Array[UInt64, 4](fill=_spawn_at_origin(w, COMP_TRANSFORM))      # root > hub > middle > leaf
    for i in range(1, 4):
        line[i] = _spawn_at_origin(w, COMP_TRANSFORM)
        assert_true(ecs_reparent(w, _standalone_alloc, _standalone_free, line[i], line[i - 1], require_core_comps=False))
    # Each victim leaves an heir. The hub survives, and its subtree walk shares the list with the victims below it.
    for _ in range(3000):
        var victim = _spawn_at_origin(w, HEIR)
        assert_true(ecs_add_relation(w, _standalone_alloc, _standalone_free, victim, owns, line[0]))
        assert_true(ecs_reparent(w, _standalone_alloc, _standalone_free, victim, line[1], require_core_comps=False))
    assert_true(ecs_despawn(w, line[0]))
    assert_equal(w.alive_entity_count, UInt32(3))
    assert_equal(w.entities()[unsafe_offset=Int(entity_index(line[3]))].depth(), 2)
    ecs_world_destroy(w, _standalone_free)


def _check_same_relation_order(a: EcsWorld, b: EcsWorld, entities: List[UInt64]) raises:
    var in_a = List[UInt64](length=64, fill=0)
    var in_b = List[UInt64](length=64, fill=0)
    var pa = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(in_a.unsafe_ptr()))
    var pb = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(in_b.unsafe_ptr()))
    for e in entities:
        var n = relation_collect_sources(a.relations, 0, e, pa, 64)
        assert_equal(relation_collect_sources(b.relations, 0, e, pb, 64), n)
        for i in range(n):
            assert_equal(in_b[i], in_a[i], "source order")
        n = relation_collect_targets(a.relations, e, 0, pa, 64)
        assert_equal(relation_collect_targets(b.relations, e, 0, pb, 64), n)
        for i in range(n):
            assert_equal(in_b[i], in_a[i], "target order")
    keep(in_a)
    keep(in_b)


def test_snapshots_keep_relation_order_after_reparenting() raises:
    # 0 rounds: one reparent reuses the first edge slot. Later rounds mix parent changes with a many-to-many relation.
    for rounds in [0, 7, 60, 400]:
        var live = _world_reacting_to(-1, 0)
        var likes = ecs_register_relation(live, _standalone_alloc, _standalone_free, 0xA4)
        var e = List[UInt64]()
        for _ in range(16):
            e.append(_spawn_at_origin(live, COMP_TRANSFORM))
        for pair in [(1, 0), (2, 0), (3, 1), (4, 2), (3, 2)]:
            assert_true(ecs_reparent(live, _standalone_alloc, _standalone_free, e[pair[0]], e[pair[1]], require_core_comps=False))
        var seed = 12345
        for _ in range(rounds):
            seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF
            var a = (seed >> 8) % 15 + 1
            var b = (seed >> 16) % 16
            if (seed >> 24) % 3 == 0:
                _ = ecs_reparent(live, _standalone_alloc, _standalone_free, e[a], e[b % a], require_core_comps=False)
            elif not ecs_remove_relation(live, e[a], likes, e[b]):
                assert_true(ecs_add_relation(live, _standalone_alloc, _standalone_free, e[a], likes, e[b]))

        var snap = List[UInt8](length=1 << 18, fill=0)
        var addr = UInt64(Int(snap.unsafe_ptr()))
        var size = ecs_world_snapshot_save(live, addr, UInt64(len(snap)), True)
        assert_true(size > 0)
        var loaded = _world_reacting_to(-1, 0)
        assert_equal(ecs_world_snapshot_load(loaded, _standalone_alloc, _standalone_free, addr, size), Int32(16))
        keep(snap)
        _check_same_relation_order(live, loaded, e)
        # The next spawns reuse the indices in the order that the despawn freed them.
        var expected = ecs_despawn_recursive(live, e[0])
        assert_equal(ecs_despawn_recursive(loaded, e[0]), expected)
        for _ in range(Int(expected)):
            assert_equal(_spawn_at_origin(loaded, COMP_TRANSFORM), _spawn_at_origin(live, COMP_TRANSFORM), "reused handle")
        ecs_world_destroy(live, _standalone_free)
        ecs_world_destroy(loaded, _standalone_free)


def _linked_tags(w: EcsWorld, index: UInt64) -> String:
    """The source count, then the local x of each source and each target in list order."""
    var ends = List[UInt64](length=16, fill=0)
    var p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ends.unsafe_ptr()))
    var sources = relation_collect_sources(w.relations, 0, index, p, 8)
    var tags = String(sources)
    for i in range(sources + relation_collect_targets(w.relations, index, 0, p.unsafe_offset(sources), 8)):
        var rec = w.entities()[unsafe_offset=Int(entity_index(ends[i]))]
        tags += String(" ", slab_col_f32(rec.slab_ptr, COL_LOCAL_X)[unsafe_offset=Int(rec.row_in_slab)])
    keep(ends)
    return tags^


def test_snapshots_keep_relation_order_after_a_despawn() raises:
    var live = _world_reacting_to(-1, 0)
    var likes = ecs_register_relation(live, _standalone_alloc, _standalone_free, 0xA5)
    var e = List[UInt64]()
    for i in range(6):
        e.append(ecs_spawn_archetype(live, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, Float32(i), 0.0, 0.0))
    # The last three edges reuse the slots that the despawn frees, so slot order is not list order.
    for pair in [(0, 5), (1, 5), (2, 5), (3, 5), (2, 0), (2, 1), (3, 0), (3, 1), (4, 0), (4, 1), (0, 3)]:
        if pair[0] == 4 and pair[1] == 0:
            assert_true(ecs_despawn(live, e[2]))
        assert_true(ecs_add_relation(live, _standalone_alloc, _standalone_free, e[pair[0]], likes, e[pair[1]]))
    var snap = List[UInt8](length=1 << 16, fill=0)
    var addr = UInt64(Int(snap.unsafe_ptr()))
    var granted = live.alloc_fn_addr
    var refuse: AllocPagesFn = _no_pages
    for exact in [True, False]:
        live.alloc_fn_addr = Pointer(to=refuse).unsafe_bitcast[UInt64]()[]
        assert_equal(ecs_world_snapshot_save(live, addr, UInt64(len(snap)), exact), UInt64(0))
        live.alloc_fn_addr = granted
        var size = ecs_world_snapshot_save(live, addr, UInt64(len(snap)), exact)
        var loaded = _world_reacting_to(-1, 0)
        assert_equal(ecs_world_snapshot_load(loaded, _standalone_alloc, _standalone_free, addr, size), Int32(5))
        assert_equal(loaded.relations.active_edge_count, UInt32(8))
        for index in range(1, Int(loaded.next_entity_index)):
            var rec = loaded.entities()[unsafe_offset=index]
            if rec.is_alive():  # Without exact handles the indices change, and local x still names the entity
                var tag = Int(slab_col_f32(rec.slab_ptr, COL_LOCAL_X)[unsafe_offset=Int(rec.row_in_slab)])
                assert_equal(_linked_tags(loaded, UInt64(index)), _linked_tags(live, UInt64(entity_index(e[tag]))), "edge order")
        ecs_world_destroy(loaded, _standalone_free)
    keep(snap)
    ecs_world_destroy(live, _standalone_free)


def test_exact_snapshots_accept_every_world_that_saves() raises:
    # Render rows without a slot table, and more rows than the index limit for snapshots without handles
    comptime ROWS = 1050000
    comptime BYTES = 1 << 24
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, ROWS + 16, _standalone_free), Int32(0))
    var render = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM | COMP_RENDER, 0, INVALID_ENTITY, 5.0, 0.0, 0.0)
    assert_equal(ecs_spawn_batch_dynamic_256(w, _standalone_alloc, _standalone_free, ROWS, CompMask256.from_lo(UInt64(1) << 8)), ROWS)
    var last = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 9.0, 0.0, 0.0)
    var buf = _standalone_alloc(BYTES, 64).value()
    var saved = ecs_world_snapshot_save(w, UInt64(Int(buf)), BYTES, True)
    assert_true(saved > 0)
    assert_equal(
        ecs_world_snapshot_load(w, _standalone_alloc, _standalone_free, UInt64(Int(buf)), saved, replace_existing=True), Int32(ROWS + 2)
    )
    assert_equal(ecs_get_telemetry(w, render).local_x, Float32(5.0))
    assert_equal(ecs_get_telemetry(w, last).local_x, Float32(9.0))
    _standalone_free(buf, BYTES)
    ecs_world_destroy(w, _standalone_free)


def _register_saved(mut w: EcsWorld, reverse: Bool) -> Array[Int, 4]:
    """One component of each storage. The order changes their ids."""
    var ids = Array[Int, 4](fill=0)
    for k in range(4):
        var i = 3 - k if reverse else k
        if i == 0:
            ids[0] = ecs_register_typed[RigidState](w, _standalone_alloc, _standalone_free)
        elif i == 1:
            ids[1] = ecs_register_typed[PrefabStats](w, _standalone_alloc, _standalone_free, STORAGE_TABLE_BLOB)
        elif i == 2:
            ids[2] = ecs_register_typed[WrapHealth](w, _standalone_alloc, _standalone_free, STORAGE_SPARSE_SET)
        else:
            ids[3] = ecs_register_typed[Vec3Pod](w, _standalone_alloc, _standalone_free, STORAGE_TABLE_COLD)
    return ids^


def _spawn_saved(mut w: EcsWorld, saved_ids: Array[Int, 4]) raises -> List[UInt64]:
    var rows = List[UInt64]()
    for i in range(71):  # The last row is alone in its archetype
        var eid = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, Float32(i), 0.0, 0.0)
        if i < 70:
            var v = Vec3Pod(Float32(i), 2.0, 3.0)
            assert_true(ecs_set_typed(w, _standalone_alloc, _standalone_free, eid, saved_ids[0], RigidState(v, v, 4.0, 5.0, UInt32(i), True)))
            assert_true(ecs_set_typed(w, _standalone_alloc, _standalone_free, eid, saved_ids[3], v))
        assert_true(ecs_set_typed(w, _standalone_alloc, _standalone_free, eid, saved_ids[1], PrefabStats(6.0, UInt32(i), 7)))
        assert_true(ecs_set_typed(w, _standalone_alloc, _standalone_free, eid, saved_ids[2], WrapHealth(Float32(i))))
        rows.append(eid)
    return rows^


def _check_saved(r: EcsWorld, rows: List[UInt64], ids: Array[Int, 4]) raises:
    for i in range(71):
        var stats = PrefabStats(0.0, 0, 0)
        assert_true(ecs_get_typed(r, rows[i], ids[1], stats))
        assert_equal(stats.xp_reward, UInt32(i))
        var health = WrapHealth(-1.0)
        assert_true(ecs_get_typed(r, rows[i], ids[2], health))
        assert_equal(health.hp, Float32(i))
        var state = RigidState(Vec3Pod(0.0, 0.0, 0.0), Vec3Pod(0.0, 0.0, 0.0), 0.0, 0.0, 0, False)
        var cold = Vec3Pod(0.0, 0.0, 0.0)
        assert_equal(ecs_get_typed(r, rows[i], ids[0], state), i < 70)
        assert_equal(ecs_get_typed(r, rows[i], ids[3], cold), i < 70)
        if i < 70:
            assert_equal(state.vel.x, Float32(i))
            assert_equal(state.flags, UInt32(i))
            assert_equal(cold.x, Float32(i))


def test_snapshot_loads_into_a_world_with_other_component_ids() raises:
    comptime BYTES = 1 << 18
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 256, _standalone_free), Int32(0))
    var saved_ids = _register_saved(w, False)
    var rows = _spawn_saved(w, saved_ids)
    var buf = _standalone_alloc(BYTES, 64).value()
    var copy = _standalone_alloc(BYTES, 64).value()
    var src = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf))
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(copy))
    var size = ecs_world_snapshot_save(w, UInt64(Int(buf)), BYTES, True)
    assert_true(size > 0)
    ecs_world_destroy(w, _standalone_free)

    var r = EcsWorld.empty()
    assert_equal(ecs_world_init(r, _standalone_alloc, 256, _standalone_free), Int32(0))
    var ids = _register_saved(r, True)
    var id_map = List[UInt8]()
    for cid in range(256):
        id_map.append(UInt8(cid))
    for k in range(4):
        assert_true(ids[k] != saved_ids[k])
        id_map[saved_ids[k]] = UInt8(ids[k])
    var map_p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(id_map.unsafe_ptr()))

    # A cut file is refused, and nothing past the cut changes
    for cut in range(0, Int(size), 97):
        for i in range(Int(size)):
            dst[unsafe_offset=i] = src[unsafe_offset=i]
        assert_false(ecs_snapshot_renumber(UInt64(Int(copy)), UInt64(cut), map_p))
        for i in range(cut, Int(size)):
            assert_equal(dst[unsafe_offset=i], src[unsafe_offset=i])
    assert_true(ecs_snapshot_renumber(UInt64(Int(buf)), size, map_p))
    keep(id_map)
    assert_equal(ecs_world_snapshot_load(r, _standalone_alloc, _standalone_free, UInt64(Int(buf)), size), Int32(71))
    _check_saved(r, rows, ids)
    _standalone_free(buf, BYTES)
    _standalone_free(copy, BYTES)
    ecs_world_destroy(r, _standalone_free)


def test_reset_keeps_earlier_handles_dead() raises:
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 256, _standalone_free), Int32(0))
    var live = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 1.0, 0.0, 0.0)
    var dead = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 2.0, 0.0, 0.0)
    assert_true(ecs_despawn(w, dead))
    ecs_world_reset(w, _standalone_free)

    var fresh = Array[UInt64, 3](fill=INVALID_ENTITY)
    var out = UInt64(Int(fresh.unsafe_ptr()))
    assert_equal(ecs_spawn_batch_dynamic_256(w, _standalone_alloc, _standalone_free, 3, CompMask256.from_lo(COMP_TRANSFORM), out), 3)
    assert_false(ecs_is_alive(w, live))
    assert_false(ecs_is_alive(w, dead))
    for i in range(3):
        assert_true(ecs_is_alive(w, fresh[i]))
        assert_equal(entity_index(fresh[i]), UInt32(i + 1))
        assert_true(fresh[i] != live and fresh[i] != dead)
    ecs_world_destroy(w, _standalone_free)


def test_snapshot_finds_components_by_their_schema() raises:
    comptime BYTES = 1 << 18
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 256, _standalone_free), Int32(0))
    var saved_ids = _register_saved(w, False)
    var rows = _spawn_saved(w, saved_ids)
    assert_equal(ecs_register_component_at_id(w, _standalone_alloc, 100, 0x7A6, 0, 1, STORAGE_TAG_ZERO), 100)
    assert_true(ecs_transition_comp_id(w, _standalone_alloc, _standalone_free, rows[70], 100, 0))
    var buf = _standalone_alloc(BYTES, 64).value()
    var addr = UInt64(Int(buf))
    var words = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(buf))
    var size = ecs_world_snapshot_save(w, addr, BYTES, True)
    assert_true(size > 0 and (words[unsafe_offset=6] & SNAP_FLAG_HAS_SCHEMAS) != 0)
    ecs_world_destroy(w, _standalone_free)

    # Another registration order
    var r = EcsWorld.empty()
    assert_equal(ecs_world_init(r, _standalone_alloc, 256, _standalone_free), Int32(0))
    var ids = _register_saved(r, True)
    assert_equal(ecs_register_component_at_id(r, _standalone_alloc, 90, 0x7A6, 0, 1, STORAGE_TAG_ZERO), 90)
    assert_equal(ecs_world_snapshot_load(r, _standalone_alloc, _standalone_free, addr, size), Int32(71))
    _check_saved(r, rows, ids)
    var tagged = r.archetypes()[unsafe_offset=Int(r.entities()[unsafe_offset=Int(entity_index(rows[70]))].archetype_idx)].mask256()
    assert_true(tagged.has(90) and not tagged.has(100))
    ecs_world_destroy(r, _standalone_free)

    # A world that has another component under a saved id, and an empty one that refuses damaged sections
    var other = EcsWorld.empty()
    assert_equal(ecs_world_init(other, _standalone_alloc, 256, _standalone_free), Int32(0))
    var taken = ecs_register_typed[BoolFlags](other, _standalone_alloc, _standalone_free)
    assert_equal(taken, saved_ids[0])
    var fresh = EcsWorld.empty()
    assert_equal(ecs_world_init(fresh, _standalone_alloc, 256, _standalone_free), Int32(0))
    var known = fresh.comp_count
    assert_equal(ecs_world_snapshot_load(other, _standalone_alloc, _standalone_free, addr, size), Int32(-5))
    assert_equal(other.alive_entity_count, UInt32(0))
    assert_equal(other.comp_count, UInt32(taken + 1))

    var section = Int(words[unsafe_offset=7]) // 4
    var entry = section + 1  # RigidState, a planar component
    var second = entry + 5 + Int((words[unsafe_offset=entry + 4] >> 8) & 0xFF)
    var places: List[Int] = [
        7, 7, 7, 7, 7, section, section, second, entry, entry, entry + 3, entry + 4, entry + 4, entry + 5, entry + 5,
    ]
    var values = [
        UInt32(0), UInt32(section * 4 - 4), UInt32(section * 4 + 2), UInt32(size), UInt32(0xFFFFFFFC),
        words[unsafe_offset=section] + 1, UInt32(0xFFFFFFFF), words[unsafe_offset=entry], UInt32(8), UInt32(256),
        UInt32(0), UInt32(9), UInt32(0xFF05), UInt32(3), UInt32(0xFFFC0004),
    ]
    for k in range(len(places)):
        var kept = words[unsafe_offset=places[k]]
        words[unsafe_offset=places[k]] = values[k]
        assert_true(ecs_world_snapshot_load(fresh, _standalone_alloc, _standalone_free, addr, size) < 0)
        words[unsafe_offset=places[k]] = kept
    for cut in range(section * 4, Int(size), 4):
        assert_true(ecs_world_snapshot_load(fresh, _standalone_alloc, _standalone_free, addr, UInt64(cut)) < 0)
    assert_equal(fresh.alive_entity_count, UInt32(0))
    assert_equal(fresh.comp_count, known)

    # The empty world gets the components that it lacks
    assert_equal(ecs_world_snapshot_load(fresh, _standalone_alloc, _standalone_free, addr, size), Int32(71))
    assert_equal(ecs_find_component_by_hash(fresh, 0x7A6), 100)
    ids = _register_saved(fresh, True)
    for k in range(4):
        assert_equal(ids[k], saved_ids[k])
    _check_saved(fresh, rows, ids)
    ecs_world_destroy(fresh, _standalone_free)

    # Without the section the ids are taken as they are
    words[unsafe_offset=6] &= ~SNAP_FLAG_HAS_SCHEMAS
    words[unsafe_offset=7] = 0
    var same = EcsWorld.empty()
    assert_equal(ecs_world_init(same, _standalone_alloc, 256, _standalone_free), Int32(0))
    ids = _register_saved(same, False)
    assert_equal(ecs_world_snapshot_load(same, _standalone_alloc, _standalone_free, addr, UInt64(section * 4)), Int32(71))
    _check_saved(same, rows, ids)
    ecs_world_destroy(same, _standalone_free)

    # A world without runtime components in use saves no section
    _ = ecs_spawn_archetype(other, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 1.0, 0.0, 0.0)
    assert_true(ecs_world_snapshot_save(other, addr, BYTES, True) > 0)
    assert_equal(words[unsafe_offset=6], SNAP_FLAG_EXACT_HANDLES)
    assert_equal(words[unsafe_offset=7], UInt32(0))
    ecs_world_destroy(other, _standalone_free)
    _standalone_free(buf, BYTES)

def test_synced_rows_keep_their_flag_when_they_move() raises:
    comptime M = COMP_TRANSFORM | COMP_VELOCITY
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 1024, _standalone_free), Int32(0))
    var rows = Array[UInt64, 3](fill=0)
    # Row 0 follows its slab through a promotion, row 1 moves by transition, row 2 by swap-remove.
    rows[0] = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, M, 0, INVALID_ENTITY, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0)
    ecs_mark_position_synced(w, rows[0])
    for _ in range(200):
        _ = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, M, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
    rows[1] = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, M, 0, INVALID_ENTITY, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0)
    ecs_mark_position_synced(w, rows[1])
    assert_true(ecs_transition_component(w, _standalone_alloc, _standalone_free, rows[1], UInt64(1) << 8, 0))
    comptime T = M | (UInt64(1) << 9)
    var first = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, T, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
    for _ in range(511):
        _ = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, T, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
    rows[2] = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, T, 0, INVALID_ENTITY, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0)
    ecs_mark_position_synced(w, rows[2])
    assert_true(ecs_despawn(w, first))

    for step in range(2):
        _ = system_integrate_velocity_parallel(
            w.archetypes(), Int(w.archetype_count), w.job_ctx(), w.slab_scratch(), MAX_SLAB_SCRATCH, 1.0, ecs_advance_epoch(w), None,
            False, w.entities_ptr,
        )
        for i in range(3):
            assert_equal(ecs_get_telemetry(w, rows[i]).local_x, Float32(step))
    ecs_world_destroy(w, _standalone_free)


@fieldwise_init
struct LoopPos(TrivialRegisterPassable):
    var x: Float32


@fieldwise_init
struct LoopVel(TrivialRegisterPassable):
    var x: Float32


@fieldwise_init
struct LoopShield(TrivialRegisterPassable):
    var hp: Float32


@fieldwise_init
struct LoopTag(TrivialRegisterPassable):
    pass


def test_a_query_loop_refuses_changes_that_escape_its_borrow() raises:
    var world: World
    try:
        world = World.create(_standalone_alloc, _standalone_free)
    except e:
        raise Error("World.create failed")
    var q = world.query[Mut[LoopPos], Without[LoopTag]]()
    for i in range(20):
        _ = world.spawn(LoopPos(Float32(i)), Sparse(LoopShield(1.0)))
    var snap = List[UInt8](length=1 << 20, fill=0)
    var saved = world.save_snapshot(snap, exact_handles=True)
    assert_true(saved > 0)

    # Code that reaches the world through an address escapes the borrow of the views, so these calls refuse at run time.
    ref hidden = Pointer(to=world).unsafe_origin_cast[MutUntrackedOrigin]()[]
    var seen = 0
    for row in q.iter(world):
        var e = row.entity()
        # Each of these would move a row, free its slab or shift a pool under the loop.
        assert_false(hidden.despawn(e))
        assert_equal(hidden.despawn_recursive(e), 0)
        assert_false(hidden.insert(e, LoopVel(1.0)))
        assert_false(hidden.add_tag[LoopTag](e))
        assert_false(hidden.remove[LoopPos](e))
        assert_false(hidden.remove[Sparse[LoopShield]](e))
        var refused = False
        try:
            _ = hidden.load_snapshot(Span(snap)[0:saved])
        except err:
            refused = err == EcsError.world_in_use
        assert_true(refused)
        # A value in place and new entities leave the rows where they are, also when the slab is full.
        assert_true(hidden.insert(e, LoopPos(row.get[LoopPos]().x + 100.0)))
        for _ in range(40):
            _ = hidden.spawn(LoopPos(-1.0))
        if seen % 2 == 0:
            _ = hidden.commands().despawn(e)
        assert_equal(hidden.flush_commands(), 0)
        seen += 1
    assert_equal(seen, 20)

    # The loop is over: the commands that waited run, and so does everything else.
    assert_equal(world.flush_commands(), 10)
    var kept: Float32 = 0.0
    var fresh = 0
    for row in q.iter(world):
        var x = row.get[LoopPos]().x
        if x < 0.0:
            fresh += 1
        else:
            kept += x
    assert_equal(fresh, 800)
    assert_almost_equal(kept, Float32(1100.0), atol=1e-3)  # 101 + 103 + ... + 119
    for row in q.iter(world):
        if row.get[LoopPos]().x > 100.0:
            break
    var restored: Int
    try:
        restored = world.load_snapshot(Span(snap)[0:saved])
    except err:
        raise Error("the loop still counts after a break")
    assert_equal(restored, 20)


def test_a_world_destroyed_in_place_can_be_replaced() raises:
    """State in host pages holds an empty world until a live one replaces it."""
    var world = World.empty()
    for _ in range(2):
        world.destroy_in_place()  # The world is empty here.
        assert_equal(world.entity_count(), 0)
        try:
            world = World.create(_standalone_alloc, _poison_free, max_entities=1024)
        except err:
            raise Error("World.create failed")
        var e = world.spawn(LoopPos(1.0))
        assert_true(world.is_alive(e))
        world.destroy_in_place()
        assert_false(world.is_alive(e))


@fieldwise_init
struct LoopDoor(TrivialRegisterPassable):
    """Leads back to the world that stores it, and counts the changes that the world refused."""
    var world: UInt64
    var refused: Int64


def _knock[o: MutOrigin](slab: MutSlab[o, Mut[LoopDoor]]):
    var homes = slab.col[LoopDoor, "world", DType.uint64]()
    var refused = slab.mut_col[LoopDoor, "refused", DType.int64]()
    for i in range(len(slab)):
        ref world = Pointer[World, MutUntrackedOrigin](unsafe_from_address=Int(homes[i]))[]
        var e = slab.entities()[i]
        refused[i] += Int64(Int(not world.despawn(e)))
        refused[i] += Int64(Int(not world.insert(e, LoopVel(1.0))))
        refused[i] += Int64(Int(not world.remove[LoopDoor](e)))
        refused[i] += Int64(Int(world.flush_commands() == 0))


def _knock_and_count[o: MutOrigin](slab: MutSlab[o, Mut[LoopDoor]], mut rows: Int):
    _knock(slab)
    rows += len(slab)


def _knock_from_worker[o: MutOrigin](slab: MutSlab[o, Mut[LoopDoor]], tag: Int):
    _knock(slab)


def test_slab_callbacks_refuse_changes_of_their_world() raises:
    var world: World
    try:
        world = World.create(_standalone_alloc, _standalone_free)
    except e:
        raise Error("World.create failed")
    var ents = List[Entity]()
    for _ in range(20):
        ents.append(world.spawn(LoopDoor(UInt64(Int(Pointer(to=world))), 0)))
    var q = world.query[Mut[LoopDoor]]()
    _ = world.commands().despawn(ents[0])

    q.each_slab[_knock](world)
    var rows = 0
    q.each_slab_ctx[Int, _knock_and_count](world, rows)
    assert_equal(rows, 20)
    _ = q.par_each_slab[Int, _knock_from_worker](world, 0)
    for i in range(20):
        assert_equal(world.get[LoopDoor](ents[i]).value().refused, Int64(12))

    # The callbacks are over: the command that waited runs, and so does a direct change.
    assert_equal(world.flush_commands(), 1)
    assert_true(world.despawn(ents[1]))
    assert_equal(world.entity_count(), 18)


@fieldwise_init
struct _Long(TrivialRegisterPassable):
    var a_rather_long_field_name_one: Float32
    var a_rather_long_field_name_two: Float32


@__annotation(EcsColdTag(1))
@fieldwise_init
struct _Kept(TrivialRegisterPassable):
    """An ordinary cold struct whose field is called `value`."""

    var value: _Long


@fieldwise_init
struct _Slots[count: Int](Copyable, Movable, PersistedComponent):
    comptime COMPONENT_NAME: StaticString = "game.Slots"
    var used: UInt32


def _field_name(w: EcsWorld, cid: Int, index: Int) -> String:
    var fd = w.field_descs()[unsafe_offset=Int(w.comp_descs()[unsafe_offset=cid].field_desc_start) + index]
    var out = String("")
    for i in range(Int(fd.name_len)):
        out += chr(Int(fd.name_byte(i)))
    return out


def test_component_names_and_claims() raises:
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 128, _standalone_free), Int32(0))
    # `Cold` takes the name and the fields of its type. No other struct loses `value.`.
    var cold = ecs_register_typed[Cold[WrapHealth]](w, _standalone_alloc, _standalone_free)
    assert_true(w.comp_names()[unsafe_offset=cold] == CompNameEntry.from_slice("WrapHealth"))
    assert_equal(_field_name(w, cold, 0), "hp")
    var kept = ecs_register_typed[_Kept](w, _standalone_alloc, _standalone_free)
    assert_equal(_field_name(w, kept, 0), "value.a_rather_long_fiel")
    # Both names are cut to the same 24 bytes, and their hashes cover the whole path.
    var first = Int(w.comp_descs()[unsafe_offset=kept].field_desc_start)
    assert_equal(_field_name(w, kept, 0), _field_name(w, kept, 1))
    var hash: UInt64 = 14695981039346656037
    for ch in StaticString("value.a_rather_long_field_name_two").as_bytes():
        hash = (hash ^ UInt64(ch)) * 1099511628211
    assert_equal(w.field_descs()[unsafe_offset=first + 1].name_hash, hash)
    var slots = ecs_register_typed[_Slots[4]](w, _standalone_alloc, _standalone_free)
    assert_true(w.comp_names()[unsafe_offset=slots] == CompNameEntry.from_slice("game.Slots"))

    # A snapshot describes a component without its names, and the type claims it in place.
    var e = ecs_spawn_dynamic_archetype_256(w, _standalone_alloc, _standalone_free, 0, UInt64(1) << UInt64(slots - 64), 0, 0)
    assert_true(e != INVALID_ENTITY)
    var buf = _standalone_alloc(65536, 64).value()
    var size = ecs_world_snapshot_save(w, UInt64(Int(buf)), 65536, True)
    var fresh = EcsWorld.empty()
    assert_equal(ecs_world_init(fresh, _standalone_alloc, 128, _standalone_free), Int32(0))
    assert_equal(ecs_world_snapshot_load(fresh, _standalone_alloc, _standalone_free, UInt64(Int(buf)), size), Int32(1))
    assert_equal(fresh.comp_descs()[unsafe_offset=slots].flags, COMP_FLAG_UNBOUND)
    assert_equal(ecs_register_typed[_Slots[4]](fresh, _standalone_alloc, _standalone_free), slots)
    assert_equal(fresh.comp_descs()[unsafe_offset=slots].flags & COMP_FLAG_UNBOUND, UInt8(0))
    assert_equal(_field_name(fresh, slots, 0), "used")

    # Without the schema section, as v0.1.0 saved it, nothing describes the column.
    var words = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(buf))
    words[unsafe_offset=6] &= ~UInt32(0x20)
    size = UInt64(words[unsafe_offset=7])
    words[unsafe_offset=7] = 0
    var bare = EcsWorld.empty()
    assert_equal(ecs_world_init(bare, _standalone_alloc, 128, _standalone_free), Int32(0))
    assert_equal(ecs_world_snapshot_load(bare, _standalone_alloc, _standalone_free, UInt64(Int(buf)), size), Int32(-5))
    assert_equal(ecs_world_snapshot_load(fresh, _standalone_alloc, _standalone_free, UInt64(Int(buf)), size, 0, True), Int32(1))
    _standalone_free(buf, 65536)
    ecs_world_destroy(bare, _standalone_free)
    ecs_world_destroy(fresh, _standalone_free)
    ecs_world_destroy(w, _standalone_free)


def _loaded(snap: List[UInt8], size: Int) raises -> World:
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _standalone_alloc, 128, _standalone_free), Int32(0))
    assert_equal(ecs_world_snapshot_load(w, _standalone_alloc, _standalone_free, UInt64(Int(snap.unsafe_ptr())), UInt64(size)), Int32(20))
    return World.from_raw(w^)


def test_a_type_claims_only_its_own_leaves() raises:
    """A crafted file can give the hash and the size of a type with a narrower leaf. Views of the type would write past it."""
    var raw = EcsWorld.empty()
    assert_equal(ecs_world_init(raw, _standalone_alloc, 128, _standalone_free), Int32(0))
    var source = World.from_raw(raw^)
    var ents = List[Entity]()
    for i in range(20):
        ents.append(source.spawn(PrefabStats(Float32(i), 2, 3), Vec3Pod(Float32(i), 5.0, 6.0)))
    var stats = source.component_id[PrefabStats]().raw()
    var snap = List[UInt8](length=65536, fill=0)
    var size = source.save_snapshot(snap, exact_handles=True)
    assert_true(size > 0)
    # Word 7 is the offset of the schemas. After their count, the first entry holds 20 bytes and 4 for each leaf.
    var leaf = Int(snap[28]) + (Int(snap[29]) << 8) + 4 + 20 + 2 * 4
    assert_equal(Int(snap[leaf - 28]), stats)
    assert_equal(Int(snap[leaf - 11]), 3)
    assert_equal(Int(snap[leaf]), 8)

    for own in [True, False]:
        if not own:
            snap[leaf] = 1  # `faction` takes 1 byte in the columns of the file and 8 in the struct.
        var typed = _loaded(snap, size)
        assert_equal(ecs_register_typed[PrefabStats](typed.raw_mut(), _standalone_alloc, _standalone_free) == stats, own)

        # Without a registration, no typed access reaches the columns of another layout either.
        var w = _loaded(snap, size)
        var q = Query[Read[PrefabStats]]()
        var rows = 0
        for _ in q.read_iter(w):
            rows += 1
        assert_equal(rows, 20 if own else 0)
        for i in range(20):
            assert_equal(Bool(w.get[PrefabStats](ents[i])), own)
            assert_equal(w.set(ents[i], PrefabStats(9.0, 9, ~UInt64(0))), own)

        assert_equal(w.register[PrefabStats]().raw() == stats, own)
        assert_equal(w.raw().comp_descs()[unsafe_offset=stats].flags & COMP_FLAG_UNBOUND, UInt8(0) if own else COMP_FLAG_UNBOUND)
        for i in range(20):
            assert_true(w.insert(ents[i], PrefabStats(Float32(i), 7, ~UInt64(0))))
        for i in range(20):
            assert_equal(w.get[PrefabStats](ents[i]).value().faction, ~UInt64(0))
            var next = w.get[Vec3Pod](ents[i]).value()  # Its columns follow those of `PrefabStats`.
            assert_true(next.x == Float32(i) and next.y == 5.0 and next.z == 6.0)


@fieldwise_init
struct _Stats(TrivialRegisterPassable, PersistedComponent):
    comptime COMPONENT_NAME: StaticString = "game.Stats"
    var points: Float32
    var lives: Int64
    var team: Int16
    var alive: Bool
    var gone: UInt32


struct _StatsNow(TrivialRegisterPassable, Defaultable, PersistedComponent, RenamedComponent):
    """`_Stats` in another order, with a field more, one less, one renamed, two wider and one that cannot keep its value."""

    comptime COMPONENT_NAME: StaticString = "game.Stats"
    comptime FORMER_NAMES: StaticString = ".team=side"
    var alive: Bool
    var side: Int32
    var armor: Float32
    var lives: Float32
    var points: Float64

    def __init__(out self):
        self.alive = False
        self.side = 0
        self.armor = 10
        self.lives = 1
        self.points = 0


@fieldwise_init
struct _Vigor(TrivialRegisterPassable, PersistedComponent):
    comptime COMPONENT_NAME: StaticString = "game.Vigor"
    var hp: Float32
    var limit: Float32


@fieldwise_init
struct _Life(TrivialRegisterPassable, PersistedComponent, RenamedComponent):
    comptime COMPONENT_NAME: StaticString = "game.Life"
    comptime FORMER_NAMES: StaticString = "game.Vigor .hp=points"
    var points: Float32
    var limit: Float32


@fieldwise_init
struct _Being(TrivialRegisterPassable, PersistedComponent, RenamedComponent):
    """`_Life` with its former names in the other order."""

    comptime COMPONENT_NAME: StaticString = "game.Being"
    comptime FORMER_NAMES: StaticString = ".hp=points game.Vigor"
    var points: Float32
    var limit: Float32


@fieldwise_init
struct _OtherLife(TrivialRegisterPassable, PersistedComponent):
    """Another type that uses the name of `_Life`."""

    comptime COMPONENT_NAME: StaticString = "game.Life"
    var years: UInt32


@fieldwise_init
struct _Narrow(TrivialRegisterPassable, PersistedComponent):
    comptime COMPONENT_NAME: StaticString = "game.Grid"
    var a: RigidState
    var last: UInt32


@fieldwise_init
struct _Wide(TrivialRegisterPassable, PersistedComponent):
    """21 leaves, too many for planar columns."""

    comptime COMPONENT_NAME: StaticString = "game.Grid"
    var last: UInt32
    var b: RigidState
    var a: RigidState


@fieldwise_init
struct _Aim(TrivialRegisterPassable, PersistedComponent):
    comptime COMPONENT_NAME: StaticString = "game.Aim"
    var turn: SIMD[DType.float32, 4]
    var near: SIMD[DType.float32, 2]


@fieldwise_init
struct _AimNow(TrivialRegisterPassable, PersistedComponent):
    comptime COMPONENT_NAME: StaticString = "game.Aim"
    var near: SIMD[DType.float32, 4]
    var turn: SIMD[DType.float32, 4]


struct _Marked(TrivialRegisterPassable, PersistedComponent):
    comptime COMPONENT_NAME: StaticString = "game.Marked"

    def __init__(out self): pass


struct _Tagged(TrivialRegisterPassable, PersistedComponent, RenamedComponent):
    comptime COMPONENT_NAME: StaticString = "game.Tagged"
    comptime FORMER_NAMES: StaticString = "game.Marked"

    def __init__(out self): pass


def _empty_world() raises -> World:
    var raw = EcsWorld.empty()
    assert_equal(ecs_world_init(raw, _standalone_alloc, 128, _standalone_free), Int32(0))
    return World.from_raw(raw^)


def _reopened(source: World) raises -> World:
    """The world of `source` in a session that has its registry, but no type for its components."""
    var raw = EcsWorld.empty()
    assert_equal(ecs_world_init(raw, _standalone_alloc, 128, _standalone_free), Int32(0))
    assert_true(ecs_copy_registrations(source.raw(), raw, _standalone_alloc, _standalone_free))
    for cid in range(8, Int(raw.comp_count)):
        raw.comp_descs()[unsafe_offset=cid].flags |= COMP_FLAG_UNBOUND
    var snap = List[UInt8](length=1 << 18, fill=0)
    var size = source.save_snapshot(snap, exact_handles=True)
    assert_true(size > 0)
    assert_true(ecs_world_snapshot_load(raw, _standalone_alloc, _standalone_free, UInt64(Int(snap.unsafe_ptr())), UInt64(size)) > 0)
    keep(snap)
    return World.from_raw(raw^)


def _end_tick(mut w: World) raises:
    """What the host does after the types of the project registered."""
    ecs_claim_names(w.raw_mut())
    assert_true(ecs_migrate_components(w.raw_mut(), _standalone_alloc, _standalone_free))


def _evolved[Old: Copyable & Deinitable, New: Copyable & Deinitable](value: Old) raises -> New:
    """The value of `New` on an object that was saved with `Old`."""
    var source = _empty_world()
    var ents = List[Entity]()
    for _ in range(20):
        ents.append(source.spawn(value.copy()))
    var w = _reopened(source)
    var old = w.component_id[Old]().raw()
    var new = w.register[New]().raw()
    _end_tick(w)
    assert_true(new != old)
    assert_equal(ecs_component_rows(w.raw(), old), 0)
    assert_equal(ecs_component_rows(w.raw(), new), 20)
    assert_equal(w.raw().comp_descs()[unsafe_offset=old].flags & COMP_FLAG_RETIRED, COMP_FLAG_RETIRED)
    # The next snapshot has nothing of the old type.
    var again = _reopened(w)
    for a in range(again.archetype_count()):
        assert_false(again.raw().archetypes()[unsafe_offset=a].mask256().has(old))
    return w.get[New](ents[13]).value().copy()


def _check_stats(s: _StatsNow) raises:
    assert_true(s.alive)
    assert_equal(s.side, Int32(-2))
    assert_equal(s.armor, Float32(10))
    assert_equal(s.lives, Float32(1))
    assert_equal(s.points, Float64(80.5))


def test_values_move_to_the_current_type() raises:
    var s = _Stats(80.5, 3, -2, True, 9)
    _check_stats(_evolved[_Stats, _StatsNow](s))
    _check_stats(_evolved[Cold[_Stats], Cold[_StatsNow]](Cold(s)).value)
    _check_stats(_evolved[Sparse[_Stats], Sparse[_StatsNow]](Sparse(s)).value)
    # Another storage class goes through the struct.
    _check_stats(_evolved[_Stats, Cold[_StatsNow]](s).value)
    _check_stats(_evolved[Cold[_Stats], Sparse[_StatsNow]](Cold(s)).value)
    _check_stats(_evolved[Sparse[_Stats], _StatsNow](Sparse(s)))

    var state = RigidState(Vec3Pod(1, 2, 3), Vec3Pod(4, 5, 6), 7, 8, 9, True)
    var wide = _evolved[_Narrow, _Wide](_Narrow(state, 11))
    assert_true(wide.last == 11 and wide.a.vel.z == 6 and wide.a.mass == 8 and wide.a.active)
    assert_true(wide.b.vel.z == 0 and wide.b.mass == 0 and not wide.b.active)
    var narrow = _evolved[_Wide, _Narrow](_Wide(11, state, state))
    assert_true(narrow.last == 11 and narrow.a.pos.y == 2 and narrow.a.flags == 9)
    # An opaque leaf keeps its bytes at one size, and starts from zero at another.
    var aim = _evolved[_Aim, _AimNow](_Aim(SIMD[DType.float32, 4](1, 2, 3, 4), SIMD[DType.float32, 2](5, 6)))
    assert_true(aim.turn[3] == 4 and aim.near[0] == 0 and aim.near[1] == 0)

    var life = _evolved[_Vigor, _Life](_Vigor(0.5, 2))
    assert_true(life.points == 0.5 and life.limit == 2)
    var being = _evolved[_Vigor, _Being](_Vigor(0.5, 2))
    assert_true(being.points == 0.5 and being.limit == 2)


def test_what_the_host_moves_without_the_type() raises:
    """Stop, Undo and a restart move values with the registry alone."""
    var authored = _empty_world()
    var e = authored.spawn(_Vigor(0.5, 2))
    var s = authored.spawn(_Stats(80.5, 3, -2, True, 9))
    var tagged = authored.spawn(_Vigor(1, 1))
    assert_true(authored.add_tag[_Marked](tagged))
    var before = List[UInt8](length=1 << 18, fill=0)
    var size = authored.save_snapshot(before, exact_handles=True)
    var played = _reopened(authored)
    var life = played.register[_Life]().raw()
    var stats = played.register[_StatsNow]().raw()
    var tag = played.register[_Tagged]().raw()
    _end_tick(played)
    assert_true(played.has[_Tagged](tagged) and not played.has[_Tagged](e))
    assert_true(ecs_copy_registrations(played.raw(), authored.raw_mut(), _standalone_alloc, _standalone_free))
    for _ in range(2):
        # Without memory nothing moves, and nothing is lost.
        var vigor = authored.component_id[_Vigor]().raw()
        assert_false(ecs_migrate_components(authored.raw_mut(), _no_pages, _standalone_free))
        assert_equal(ecs_component_rows(authored.raw(), vigor), 2)
        assert_true(ecs_migrate_components(authored.raw_mut(), _standalone_alloc, _standalone_free))
        assert_equal(ecs_component_rows(authored.raw(), vigor), 0)
        assert_equal(ecs_component_rows(authored.raw(), life), 2)
        assert_equal(ecs_component_rows(authored.raw(), stats), 1)
        assert_equal(ecs_component_rows(authored.raw(), tag), 1)
        assert_equal(authored.get[_Life](e).value().points, Float32(0.5))
        _check_stats(authored.get[_StatsNow](s).value())
        # A snapshot of before has the hashes of the types that are gone.
        assert_true(ecs_world_snapshot_load(
            authored.raw_mut(), _standalone_alloc, _standalone_free, UInt64(Int(before.unsafe_ptr())), UInt64(size), 0, True,
        ) == 3)
    keep(before)


def _no_pages(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    return None


def test_a_name_that_two_use_moves_nothing() raises:
    var source = _empty_world()
    var e = source.spawn(_Vigor(0.5, 2))
    var both = source.spawn(_Vigor(3, 4), _Life(7, 8))
    var w = _reopened(source)
    var vigor = w.component_id[_Vigor]().raw()
    # An object that already has the current type keeps it.
    _ = w.register[_Life]()
    _end_tick(w)
    assert_equal(ecs_component_rows(w.raw(), vigor), 0)
    assert_equal(w.get[_Life](both).value().points, Float32(7))
    assert_equal(w.get[_Life](e).value().points, Float32(0.5))
    assert_equal(w.raw().comp_descs()[unsafe_offset=vigor].hook_ctx >> 16, UInt64(1) | UInt64(2) << 24)

    # Two types of the session have the name of what the file left.
    w = _empty_world()
    _ = w.register[_Life]()
    _ = w.register[_OtherLife]()
    var left = ecs_register_component(w.raw_mut(), _standalone_alloc, 0x1234567, 4, 4)
    w.raw_mut().comp_names()[unsafe_offset=left] = CompNameEntry.from_slice("game.Life")
    ref desc = w.raw_mut().comp_descs()[unsafe_offset=left]
    desc.field_desc_start = w.raw().comp_descs()[unsafe_offset=w.component_id[_OtherLife]().raw()].field_desc_start
    desc.field_desc_count = 1
    desc.flags = COMP_FLAG_UNBOUND
    for cid in range(8, Int(w.raw().comp_count)):
        ecs_claim_component(w.raw_mut(), cid)
    assert_equal(w.raw().comp_descs()[unsafe_offset=left].flags, COMP_FLAG_UNBOUND)

    # Values wait for the end of a query loop.
    w = _reopened(source)
    vigor = w.component_id[_Vigor]().raw()
    w.raw_mut().readers = 1
    _ = w.register[_Life]()
    ecs_claim_names(w.raw_mut())
    assert_true(ecs_migrate_components(w.raw_mut(), _standalone_alloc, _standalone_free))
    assert_equal(ecs_component_rows(w.raw(), vigor), 2)
    w.raw_mut().readers = 0
    assert_true(ecs_migrate_components(w.raw_mut(), _standalone_alloc, _standalone_free))
    assert_equal(ecs_component_rows(w.raw(), vigor), 0)


def test_two_saved_types_of_one_name_keep_their_values() raises:
    var source = _empty_world()
    var a = source.spawn(_Life(0.5, 2))
    var b = source.spawn(_OtherLife(7))
    for life_first in [True, False]:
        var w = _reopened(source)
        var life = w.component_id[_Life]().raw()
        var other = w.component_id[_OtherLife]().raw()
        if life_first: _ = w.register[_Life]()
        else: _ = w.register[_OtherLife]()
        # Stop can come before the second one registers.
        _end_tick(w)
        assert_true(ecs_component_rows(w.raw(), life) == 1 and ecs_component_rows(w.raw(), other) == 1)
        _ = w.register[_Life]()
        _ = w.register[_OtherLife]()
        _end_tick(w)
        assert_equal(w.get[_Life](a).value().points, Float32(0.5))
        assert_equal(w.get[_OtherLife](b).value().years, UInt32(7))
        assert_true(not w.has[_OtherLife](a) and not w.has[_Life](b))


def test_a_hash_wins_over_a_name() raises:
    """The file has one of two types with the same name, and the other one registers first."""
    var source = _empty_world()
    var e = source.spawn(_Life(0.5, 2))
    var w = _reopened(source)
    var other = w.register[_OtherLife]().raw()
    var life = w.register[_Life]().raw()
    for _ in range(2):
        _end_tick(w)
        assert_true(ecs_component_rows(w.raw(), life) == 1 and ecs_component_rows(w.raw(), other) == 0)
        assert_equal(w.get[_Life](e).value().points, Float32(0.5))
        # The log says of these values: kept, two types use this name.
        assert_equal(w.raw().comp_descs()[unsafe_offset=life].flags & (COMP_FLAG_SHARED | COMP_FLAG_RETIRED), COMP_FLAG_SHARED)
        assert_equal(w.raw().comp_descs()[unsafe_offset=other].flags & COMP_FLAG_SHARED, UInt8(0))


def test_objects_of_the_first_tick_do_not_hold_back_saved_values() raises:
    """A system adds an object with a type before the claim at the end of the tick."""
    var source = _empty_world()
    var saved = source.spawn(_Stats(80.5, 3, -2, True, 9))
    var w = _reopened(source)
    var old = w.component_id[_Stats]().raw()
    var new = w.register[_StatsNow]().raw()
    _ = w.spawn(_StatsNow())
    _end_tick(w)
    assert_equal(w.raw().comp_descs()[unsafe_offset=old].flags & COMP_FLAG_RETIRED, COMP_FLAG_RETIRED)
    assert_true(ecs_component_rows(w.raw(), old) == 0 and ecs_component_rows(w.raw(), new) == 2)
    _check_stats(w.get[_StatsNow](saved).value())

    # The type of the saved values is also there, and the one that shares its name registers first.
    source = _empty_world()
    var a = source.spawn(_Life(0.5, 2))
    for both in [False, True]:
        if both: _ = source.spawn(_OtherLife(7))
        w = _reopened(source)
        var b = w.spawn(_OtherLife(9))
        _ = w.register[_Life]()
        for _ in range(2):
            _end_tick(w)
            assert_equal(w.get[_Life](a).value().points, Float32(0.5))
            assert_equal(w.get[_OtherLife](b).value().years, UInt32(9))
            assert_false(w.has[_OtherLife](a))


def test_a_current_name_wins_over_a_former_one() raises:
    var source = _empty_world()
    var e = source.spawn(_Vigor(0.5, 2))
    for life_first in [True, False]:
        var w = _reopened(source)
        if life_first: _ = w.register[_Life]()
        _ = w.register[_Vigor]()
        _ = w.register[_Life]()
        _end_tick(w)
        assert_equal(w.get[_Vigor](e).value().hp, Float32(0.5))
        assert_false(w.has[_Life](e))


def _dtype_bytes(dtype: Int) -> Int:
    var bytes: List[Int] = [0, 4, 8, 4, 4, 8, 8, 2, 2, 1, 1, 0, 1]
    return bytes[dtype]


def _put(at: UInt64, dtype: Int, value: Int):
    var a = Int(at)
    if dtype == 1: Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=a)[] = Float32(value)
    elif dtype == 2: Pointer[Float64, MutUntrackedOrigin](unsafe_from_address=a)[] = Float64(value)
    elif _dtype_bytes(dtype) == 8: Pointer[Int64, MutUntrackedOrigin](unsafe_from_address=a)[] = Int64(value)
    elif _dtype_bytes(dtype) == 4: Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=a)[] = Int32(value)
    elif _dtype_bytes(dtype) == 2: Pointer[Int16, MutUntrackedOrigin](unsafe_from_address=a)[] = Int16(value)
    else: Pointer[Int8, MutUntrackedOrigin](unsafe_from_address=a)[] = Int8(value)


def _take(at: UInt64, dtype: Int) -> Int:
    var a = Int(at)
    if dtype == 1: return Int(Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=a)[])
    if dtype == 2: return Int(Pointer[Float64, MutUntrackedOrigin](unsafe_from_address=a)[])
    if _dtype_bytes(dtype) == 8: return Int(Pointer[Int64, MutUntrackedOrigin](unsafe_from_address=a)[])
    if _dtype_bytes(dtype) == 4: return Int(Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=a)[])
    if _dtype_bytes(dtype) == 2: return Int(Pointer[Int16, MutUntrackedOrigin](unsafe_from_address=a)[])
    return Int(Pointer[Int8, MutUntrackedOrigin](unsafe_from_address=a)[])


def _register_fields(mut w: EcsWorld, seed: Int, kind: UInt8, names: List[Int], dtypes: List[Int], mut offsets: List[Int]) raises -> Int:
    """A component of a list of scalars, each with the default 9. Its name is that of the seed."""
    var size = 0
    for dtype in dtypes:
        var bytes = _dtype_bytes(dtype)
        size = (size + bytes - 1) // bytes * bytes
        offsets.append(size)
        size += bytes
    var cid = ecs_register_component(
        w, _standalone_alloc, UInt64(0x700000 + Int(w.comp_count)), (size + 7) // 8 * 8, 8, kind, free_fn=_standalone_free,
    )
    assert_true(cid >= 64)
    w.comp_names()[unsafe_offset=cid] = CompNameEntry.from_slice(String("List") + String(seed))
    var layout = CompPlanarLayout.empty()
    layout.leaf_count = UInt8(len(names))
    layout.max_leaf_bytes = 8
    layout.struct_size = UInt16((size + 7) // 8 * 8)
    ref desc = w.comp_descs()[unsafe_offset=cid]
    desc.field_desc_start = UInt16(w.field_desc_count)
    desc.field_desc_count = UInt16(len(names))
    for i in range(len(names)):
        var at = Int(w.field_desc_count)
        var bytes = _dtype_bytes(dtypes[i])
        w.field_descs()[unsafe_offset=at] = FieldDesc(
            UInt64(names[i] + 100), UInt64(97 + names[i]), 0, 0, UInt16(offsets[i]), UInt16(bytes), UInt16(bytes),
            UInt8(dtypes[i]), 1, 0, UInt32(cid),
        )
        _put(UInt64(Int(w.field_defaults().unsafe_offset(at))), dtypes[i], 1 if dtypes[i] == 12 else 9)
        layout.leaf_sizes[i] = UInt8(bytes)
        layout.leaf_struct_offsets[i] = UInt16(offsets[i])
        w.field_desc_count += 1
    w.comp_planar_layouts()[unsafe_offset=cid] = layout
    return cid


def test_random_field_lists() raises:
    """256 pairs of lists under one name. The expected values come from the lists and the widening table of the contract."""
    var wider: List[List[Int]] = [
        [], [2], [], [5, 2], [6, 5, 2], [], [], [3, 5, 1, 2], [4, 6, 3, 5, 1, 2], [7, 3, 5, 1, 2], [8, 4, 6, 7, 3, 5, 1, 2], [],
        [10, 8, 4, 6, 9, 7, 3, 5, 1, 2],
    ]
    var state = UInt64(0x9E3779B97F4A7C15)
    def roll(mut state: UInt64, sides: Int) -> Int:
        state = state * 6364136223846793005 + 1442695040888963407
        return Int((state >> 33) % UInt64(sides))
    var kinds: List[UInt8] = [STORAGE_TABLE_PLANAR_SOA, STORAGE_TABLE_BLOB, STORAGE_TABLE_COLD]
    var block = _standalone_alloc(256, 64).value()
    var at = UInt64(Int(block))
    for batch in range(8):
        var w = EcsWorld.empty()
        assert_equal(ecs_world_init(w, _standalone_alloc, 128, _standalone_free), Int32(0))
        for case_ in range(32):
            var seed = batch * 32 + case_
            var names = [List[Int](), List[Int]()]
            var dtypes = [List[Int](), List[Int]()]
            var offsets = [List[Int](), List[Int]()]
            var cids = List[Int]()
            for side in range(2):
                var first = roll(state, 12)
                for k in range(1 + roll(state, 12)):  # Steps of 5 give each of the 12 names once, in another order.
                    names[side].append((first + k * (5 if side == 0 else 7)) % 12)
                    var dtype = 1 + roll(state, 11)
                    dtypes[side].append(12 if dtype == 11 else dtype)
                var kind = STORAGE_SPARSE_SET if case_ % 8 == side * 4 else kinds[roll(state, 3)]
                cids.append(_register_fields(w, seed, kind, names[side], dtypes[side], offsets[side]))
            var ents = List[UInt64]()
            for row in range(3):
                var e = ecs_spawn_archetype(w, _standalone_alloc, _standalone_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 0, 0, 0)
                for i in range(len(names[0])):
                    var signed = dtypes[0][i] % 2 == 1 or dtypes[0][i] == 2
                    _put(at + UInt64(offsets[0][i]), dtypes[0][i], (row + i) % 2 if dtypes[0][i] == 12 else -5 - row - i if signed else 20 + row + i)
                if w.comp_descs()[unsafe_offset=cids[0]].storage_kind == STORAGE_SPARSE_SET:
                    assert_true(ecs_set_sparse_component(w, _standalone_alloc, _standalone_free, e, cids[0], at))
                else:
                    assert_true(ecs_set_dynamic_blob(w, _standalone_alloc, _standalone_free, e, cids[0], at, 256))
                ents.append(e)
            w.comp_descs()[unsafe_offset=cids[0]].flags = COMP_FLAG_UNBOUND
            ecs_claim_component(w, cids[1])
            assert_true(ecs_migrate_components(w, _standalone_alloc, _standalone_free))
            assert_equal(ecs_component_rows(w, cids[0]), 0)
            assert_equal(ecs_component_rows(w, cids[1]), 3)
            for row in range(3):
                _read_struct(w, ents[row], cids[1], at)
                for i in range(len(names[1])):
                    var to = dtypes[1][i]
                    var expected = 1 if to == 12 else 9
                    for k in range(len(names[0])):
                        var source = dtypes[0][k]
                        if names[0][k] == names[1][i] and (source == to or to in wider[source]):
                            var signed = source % 2 == 1 or source == 2
                            expected = (row + k) % 2 if source == 12 else -5 - row - k if signed else 20 + row + k
                    assert_equal(_take(at + UInt64(offsets[1][i]), to), expected, String("seed ", seed, " field ", names[1][i]))
        ecs_world_destroy(w, _standalone_free)
    _standalone_free(block, 256)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
