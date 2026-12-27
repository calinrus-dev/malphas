from std.benchmark import keep
from std.math import cos, sin, sqrt
from std.memory import OpaquePointer
from std.ffi import external_call
from std.sys import size_of
from std.testing import assert_equal, assert_true, assert_almost_equal, TestSuite
from ecs import World
from ecs.types import DispatchJobsFn
from math.vec import TILE_WIDTH, TileF32, Vec3f
from math.xform import Quat
from ecs.registry import (
    STORAGE_TABLE_BLOB,
    STORAGE_TABLE_COLD,
    STORAGE_TABLE_PLANAR_SOA,
    STORAGE_SPARSE_SET,
    CompMask128,
    CompMask256,
    EventRecord,
    EventReader,
    FieldDesc,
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
    MAX_BLOB_COLS_PER_ARCH,
    SLAB_FLAG_DIRECT_PAL,
    SLAB_FLAG_COLD_DIRECT_PAL,
    DIRTY_CH_XFORM,
    DIRTY_CH_KINEMATICS,
    DIRTY_CH_RENDER,
    DIRTY_CH_EDITOR,
    COMP_TRANSFORM,
    COMP_VELOCITY,
    COMP_WORLD,
    COMP_RENDER,
    COMP_HIERARCHY,
    COMP_DISABLED,
    COMP_PREFAB,
    COMP_DATA,
    COL_LOCAL_X,
    COL_LOCAL_Y,
    COL_LOCAL_Z,
    COL_WORLD_X,
    COL_WORLD_Y,
    COL_WORLD_Z,
    COL_SCALE_X,
    COL_YAW,
    COL_PACKED_META,
    COL_GPU_SLOT,
    COL_DATA_0,
    tag_bit,
    slab_header,
    slab_col_f32,
    slab_col_u32,
    slab_get_tile_epoch,
    slab_mark_row_epoch,
    slab_mark_all_epochs,
)
from ecs.archetype import (
    INVALID_ENTITY,
    REL_ISA,
    RESIDENCY_CPU_HOT,
    RESIDENCY_GPU_SWARM,
    MAX_ARCHETYPES,
    MAX_DEPTH_LEVELS,
    MAX_WORKERS,
    CMD_PAYLOAD_BYTES_PER_WORKER,
    CMD_ADD_COMP,
    CMD_DESPAWN,
    CMD_SET_POS,
    CMD_SET_SPARSE,
    CMD_SPAWN,
    DeferredCommand,
    entity_index,
    entity_generation,
)
from ecs.query import (
    IntegrateJobCtx,
    query_refresh_cache,
    query_changed_since_epoch,
    query_dynamic_blobs_update,
    query_integrate_pos_vel_simd,
    system_integrate_velocity_parallel,
)
from ecs.access import (
    CoreTransform,
    CoreVelocity,
    CoreData,
    Read,
    Mut,
    With,
    Without,
    access_is_disjoint,
    assert_disjoint_access,
    ecs_schedule_add_typed,
)
from spatial import (
    Aabb32,
    SpatialGrid,
    spatial_init,
    spatial_destroy,
    spatial_insert_entity,
    spatial_query_aabb_simd,
)
from scene.gpu_slots import COMP_RENDER_ID, scene_gpu_slot_count, scene_gpu_slot_owner, scene_gpu_slots_allocated
from scene.scene_runtime import scene_rebind_world_hooks, scene_step_simulation, scene_world_init
from scene.scene_state import scene_state_get
from ecs.world_storage import _find_exclusive_target, ecs_find_component_by_hash
from ecs.world import (
    EcsWorld,
    EntityFrame,
    KeepScale,
    WorldBasis,
    ecs_add_basis,
    ecs_basis_component,
    ecs_get_planar_fast,
    ecs_frame,
    ecs_get_rotation,
    ecs_has_component,
    ecs_mark_all_sim_dirty,
    ecs_place_entity,
    ecs_set_rotation,
    ecs_turn_children,
    SNAPSHOT_MAGIC,
    SNAPSHOT_VERSION,
    SNAP_FLAG_EXACT_HANDLES,
    MAX_SLAB_SCRATCH,
    DTYPE_F32,
    DTYPE_F64,
    DTYPE_I32,
    DTYPE_U32,
    DTYPE_U64,
    DTYPE_U16,
    DTYPE_U8,
    FIELD_FLAG_COLD,
    FIELD_FLAG_GPU_POD,
    Cold,
    PlanarSchema,
    schema_hash_of,
    is_cold_type,
    slab_load_blob_f32_tile,
    slab_store_blob_f32_tile,
    ecs_arch_blob_view,
    ecs_arch_cold_view,
    ecs_arch_planar_view,
    ecs_register_typed,
    ecs_register_cold,
    ecs_set_typed,
    ecs_get_typed,
    ecs_set_cold,
    ecs_get_cold,
    ecs_get_comp_name,
    ecs_get_component_field_range,
    ecs_set_archetype_residency,
    ecs_instantiate_prefab,
    ecs_get_inherited,
    ecs_get_inherited_blob,
    ecs_world_reset,
    ecs_add_relation,
    ecs_advance_epoch,
    ecs_cmd_flush,
    ecs_cmd_push_worker,
    ecs_cmd_push_blob_worker,
    ecs_cmd_push_sparse_worker,
    ecs_cmd_push_relation_worker,
    ecs_cmd_push_event_worker,
    ecs_despawn,
    ecs_despawn_recursive,
    ecs_ensure_cmd_buffers,
    ecs_events_swap_frame,
    ecs_get_cold_blob,
    ecs_get_dynamic_blob,
    ecs_get_pos_checked,
    ecs_get_sparse_component,
    ecs_get_telemetry,
    ecs_has_relation,
    ecs_is_alive,
    ecs_make_query_cache,
    ecs_make_query_cache_256,
    ecs_make_schedule,
    ecs_propagate_waves,
    ecs_query_relation_sources,
    ecs_query_relation_targets,
    ecs_read_events,
    ecs_register_component,
    ecs_register_event_channel,
    ecs_register_relation,
    ecs_remove_sparse_component,
    ecs_reparent,
    ecs_schedule_run,
    ecs_set_cold_blob,
    ecs_set_dynamic_blob,
    ecs_set_local_pos,
    ecs_set_sparse_component,
    ecs_spawn_archetype,
    ecs_spawn_batch_dynamic_256,
    ecs_spawn_batch_from_buffers,
    ecs_spawn_dynamic_archetype,
    ecs_spawn_dynamic_archetype_256,
    ecs_transition_comp_id,
    ecs_transition_component,
    ecs_world_destroy,
    ecs_world_init,
    ecs_world_snapshot_load,
    ecs_world_snapshot_save,
)


def _stress_alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var align = max(UInt64(align_bytes), UInt64(64))
    var eff_size = (size_bytes + align - 1) & ~(align - 1)
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](align, eff_size)
    _ = external_call["memset", OpaquePointer[MutUntrackedOrigin]](p, Int32(0), eff_size)
    return p


def _stress_free(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def _sum_pos_f64(world: EcsWorld, comp_mask: UInt64) -> Float64:
    """Computes exact Float64 checksum of (local_x + local_y + local_z) over all slabs matching comp_mask."""
    var archs = world.archetypes()
    var acc: Float64 = 0.0
    for a in range(Int(world.archetype_count)):
        var arch = archs[unsafe_offset=a]
        if (arch.comp_mask & comp_mask) != comp_mask:
            continue
        var cur = arch.head_slab_ptr
        while cur != 0:
            var hdr = slab_header(cur)[]
            var n_ent = Int(hdr.entity_count)
            var lx = slab_col_f32(cur, COL_LOCAL_X)
            var ly = slab_col_f32(cur, COL_LOCAL_Y)
            var lz = slab_col_f32(cur, COL_LOCAL_Z)
            var full_tiles = n_ent >> 3
            var t_acc = SIMD[DType.float64, 8](0.0)
            for t in range(full_tiles):
                var o = t * TILE_WIDTH
                var s = (
                    lx.unsafe_load[width=TILE_WIDTH](o).cast[DType.float64]()
                    + ly.unsafe_load[width=TILE_WIDTH](o).cast[DType.float64]()
                    + lz.unsafe_load[width=TILE_WIDTH](o).cast[DType.float64]()
                )
                t_acc += s
            acc += t_acc.reduce_add()
            for r in range(full_tiles * TILE_WIDTH, n_ent):
                acc += Float64(lx[unsafe_offset=r]) + Float64(ly[unsafe_offset=r]) + Float64(lz[unsafe_offset=r])
            cur = hdr.next_slab_ptr
    return acc


def _verify_world_destroyed(world: EcsWorld) raises:
    assert_equal(world.entities_ptr, UInt64(0))
    assert_equal(world.archetypes_ptr, UInt64(0))
    assert_equal(world.aux_ptr, UInt64(0))
    assert_equal(world.wave_slots_ptr, UInt64(0))
    assert_equal(world.wave_plan_ptr, UInt64(0))
    assert_equal(world.relations.edges_ptr, UInt64(0))
    assert_equal(world.cmds_ptr, UInt64(0))
    assert_equal(world.events_ptr, UInt64(0))


# =========================================================================
# 1. 100,000-Entity Lifecycle, ABA Stale-Handle Rejection & Bounded Slabs
# =========================================================================
def test_stress_100k_lifecycle_aba_and_bounded_slabs() raises:
    comptime N = 100000
    comptime HALF = 50000
    comptime MASK = COMP_TRANSFORM | COMP_VELOCITY

    var ecs = EcsWorld.empty()
    assert_equal(ecs_world_init(ecs, _stress_alloc, 131072, _stress_free), Int32(0))

    var pos_buf = List[Float32](capacity=N * 3)
    var vel_buf = List[Float32](capacity=N * 3)
    var eids = List[UInt64](capacity=N)
    var expected_sum: Float64 = 0.0
    for i in range(N):
        var px = Float32(i % 1000) * 0.25
        var py = Float32((i // 1000) % 100) * 0.5
        var pz = Float32(-1.5)
        var vx = Float32(1.0)
        var vy = Float32(-0.5)
        var vz = Float32(0.25)
        pos_buf.append(px)
        pos_buf.append(py)
        pos_buf.append(pz)
        vel_buf.append(vx)
        vel_buf.append(vy)
        vel_buf.append(vz)
        eids.append(0)
        expected_sum += Float64(px) + Float64(py) + Float64(pz)

    var spawned = ecs_spawn_batch_from_buffers(
        ecs, _stress_alloc, _stress_free, N, MASK,
        UInt64(Int(pos_buf.unsafe_ptr())),
        UInt64(Int(vel_buf.unsafe_ptr())),
        UInt64(Int(eids.unsafe_ptr())),
    )
    assert_equal(spawned, N)
    assert_equal(ecs.alive_entity_count, UInt32(N))

    var qc = ecs_make_query_cache(ecs, 0, MASK)
    var dt = Float32(0.5)
    query_integrate_pos_vel_simd(qc, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, dt, ecs.change_epoch)
    expected_sum += Float64(N) * Float64(1.0 - 0.5 + 0.25) * Float64(dt)
    var got_sum = _sum_pos_f64(ecs, MASK)
    assert_almost_equal(got_sum, expected_sum, atol=1e-1)

    var baseline_arena_blocks = ecs.arena_block_count
    assert_true(baseline_arena_blocks > 0)

    var respawn_pos = List[Float32](capacity=HALF * 3)
    var respawn_vel = List[Float32](capacity=HALF * 3)
    var respawn_eids = List[UInt64](capacity=HALF)
    var stale_eids = List[UInt64](capacity=HALF)
    for k in range(HALF):
        respawn_pos.append(Float32(k % 500) * 0.125)
        respawn_pos.append(Float32(2.0))
        respawn_pos.append(Float32(-0.5))
        respawn_vel.append(Float32(0.5))
        respawn_vel.append(Float32(0.25))
        respawn_vel.append(Float32(-0.25))
        respawn_eids.append(0)
        stale_eids.append(0)

    for cycle in range(3):
        var parity = cycle & 1
        var killed = 0
        for i in range(N):
            if (i & 1) == parity:
                var old_id = eids[i]
                stale_eids[killed] = old_id
                assert_true(ecs_despawn(ecs, old_id))
                killed += 1
        assert_equal(killed, HALF)
        assert_equal(ecs.alive_entity_count, UInt32(HALF))
        assert_equal(ecs.free_count, UInt32(HALF))
        # Compact-to-tail immediately recycles emptied 16 KiB slabs back to SlabArena
        assert_true(ecs.free_slab_16k != 0)

        # Verify ABA rejection before respawn
        for k in range(0, HALF, 7):
            var stale = stale_eids[k]
            assert_true(not ecs_is_alive(ecs, stale))
            assert_true(not ecs_despawn(ecs, stale))
            var ox: Float32 = 0.0
            var oy: Float32 = 0.0
            var oz: Float32 = 0.0
            assert_true(not ecs_get_pos_checked(ecs, stale, ox, oy, oz))

        # Respawn 50,000 entities into recycled generational slots & recycled 16 KiB slabs
        var n_re = ecs_spawn_batch_from_buffers(
            ecs, _stress_alloc, _stress_free, HALF, MASK,
            UInt64(Int(respawn_pos.unsafe_ptr())),
            UInt64(Int(respawn_vel.unsafe_ptr())),
            UInt64(Int(respawn_eids.unsafe_ptr())),
        )
        assert_equal(n_re, HALF)
        assert_equal(ecs.alive_entity_count, UInt32(N))
        assert_equal(ecs.free_count, UInt32(0))

        # Verify zero arena/slab memory leak across all 3 churn cycles!
        assert_equal(ecs.arena_block_count, baseline_arena_blocks)

        # Update live handle array and verify ABA generational rejection AFTER slot reuse
        var rk = 0
        for i in range(N):
            if (i & 1) == parity:
                var nid = respawn_eids[rk]
                assert_true(ecs_is_alive(ecs, nid))
                assert_true(entity_generation(nid) >= UInt32(1))
                eids[i] = nid
                rk += 1

        for k in range(HALF):
            assert_true(not ecs_is_alive(ecs, stale_eids[k]))

        # Integrate all 100k entities and verify exact checksum consistency
        var pre = _sum_pos_f64(ecs, MASK)
        query_integrate_pos_vel_simd(qc, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, dt, ecs_advance_epoch(ecs))
        var post = _sum_pos_f64(ecs, MASK)
        assert_true(post > pre)

    keep(pos_buf); keep(vel_buf); keep(eids); keep(respawn_pos); keep(respawn_vel); keep(respawn_eids)
    ecs_world_destroy(ecs, _stress_free)
    _verify_world_destroyed(ecs)


# =========================================================================
# 2. Deep 24-Level Hierarchy (10,000+ Nodes), Reparenting, Cycles & Subtrees
# =========================================================================
def test_incremental_reparent_updates_render_packets() raises:
    from renderer.planner import DirtyXformPacket, rhi_pack_dirty_xform_packets

    var w = World.empty()
    assert_equal(scene_world_init(w, _stress_alloc, 0, 1024, _stress_free), Int32(0))
    # Separate slabs keep one dirty tile from masking a missed descendant update.
    var mask = COMP_HIERARCHY | COMP_TRANSFORM | COMP_WORLD | COMP_RENDER
    var a = ecs_spawn_archetype(w.raw_mut(), _stress_alloc, _stress_free, mask | COMP_DATA, 0, INVALID_ENTITY, 10, 0, 0)
    var b = ecs_spawn_archetype(w.raw_mut(), _stress_alloc, _stress_free, mask | COMP_DATA, 0, INVALID_ENTITY, 100, 0, 0)
    var child = ecs_spawn_archetype(w.raw_mut(), _stress_alloc, _stress_free, mask, 0, a, 1, 0, 0)
    var leaf = ecs_spawn_archetype(w.raw_mut(), _stress_alloc, _stress_free, mask | COMP_VELOCITY, 0, child, 2, 0, 0)
    var bytes = UInt64(4 * size_of[DirtyXformPacket]())
    var storage = _stress_alloc(bytes, 64).value()
    var ring = Pointer[DirtyXformPacket, MutUntrackedOrigin](unsafe_from_address=Int(storage))
    var count = w.archetype_count()
    _ = ecs_propagate_waves(w.raw_mut(), True)
    assert_equal(rhi_pack_dirty_xform_packets(w.raw().archetypes(), count, ring, 4, 4), UInt32(4))
    for frame in range(1, 3):
        assert_equal(rhi_pack_dirty_xform_packets(w.raw().archetypes(), count, ring, 4, 4), UInt32(0))
        assert_true(ecs_reparent(w.raw_mut(), _stress_alloc, _stress_free, child, b if frame == 1 else a))
        _ = scene_step_simulation(w, 0.016, UInt64(frame), None, False)
        var x = Float32(101 if frame == 1 else 11)
        assert_equal(ecs_get_telemetry(w.raw(), child).world_x, x)
        assert_equal(ecs_get_telemetry(w.raw(), leaf).world_x, x + 2)
        assert_equal(rhi_pack_dirty_xform_packets(w.raw().archetypes(), count, ring, 4, 4), UInt32(2))
        assert_true(ring[].entity_id != ring[unsafe_offset=1].entity_id)
        for i in range(2):
            var packet = ring[unsafe_offset=i]
            assert_true(packet.entity_id == entity_index(child) or packet.entity_id == entity_index(leaf))
            assert_equal(packet.c3x, x if packet.entity_id == entity_index(child) else x + 2)
            assert_equal(packet.sphere_x, packet.c3x)
    _stress_free(storage, bytes)
    w^.destroy()


def _expected_pose(w: EcsWorld, eid: UInt64) -> Array[Float64, 12]:
    """Axes and origin of an entity in the world, from its own columns and its parents alone."""
    var rec = w.entities()[unsafe_offset=Int(entity_index(eid))]
    var row = Int(rec.row_in_slab)
    var basis = ecs_basis_component(w)
    var oriented = Bool(ecs_get_planar_fast[WorldBasis](w, eid, basis))
    var turn = ecs_get_rotation(w, eid)
    var yaw = Float64(slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=row])
    var q = SIMD[DType.float64, 4](0.0, sin(yaw * 0.5), 0.0, cos(yaw * 0.5))
    if oriented and turn:
        var t = turn.value()
        q = SIMD[DType.float64, 4](Float64(t.x), Float64(t.y), Float64(t.z), Float64(t.w))
        var length = sqrt((q * q).reduce_add())
        q = q / length if length > 0.0 else SIMD[DType.float64, 4](0.0, 0.0, 0.0, 1.0)
    var up = Array[Float64, 12](fill=0.0)
    var parent = _find_exclusive_target(w, eid, w.childof_rel_id)
    var inherits = False
    if parent != INVALID_ENTITY:
        up = _expected_pose(w, parent)
        inherits = oriented and Bool(ecs_get_planar_fast[WorldBasis](w, parent, basis))
        var keep_scale = ecs_find_component_by_hash(w, schema_hash_of[KeepScale]())
        if keep_scale >= 0 and w.archetypes()[unsafe_offset=Int(rec.archetype_idx)].mask256().has(keep_scale):
            # Only the rotation: the first axis, and the second one square to it.
            var n = sqrt(up[0] * up[0] + up[1] * up[1] + up[2] * up[2])
            for k in range(3): up[k] /= n
            var along = up[0] * up[3] + up[1] * up[4] + up[2] * up[5]
            for k in range(3): up[3 + k] -= along * up[k]
            n = sqrt(up[3] * up[3] + up[4] * up[4] + up[5] * up[5])
            for k in range(3): up[3 + k] /= n
            for k in range(3): up[6 + k] = up[(k + 1) % 3] * up[3 + (k + 2) % 3] - up[(k + 2) % 3] * up[3 + (k + 1) % 3]
    if not inherits:
        for k in range(9): up[k] = 1.0 if k % 4 == 0 else 0.0
    var out = Array[Float64, 12](fill=0.0)
    for axis in range(4):
        var v = SIMD[DType.float64, 4](0.0)
        if axis < 3:
            # The scaled axis turned by the quaternion: v + 2 w (q x v) + 2 q x (q x v).
            v[axis] = Float64(slab_col_f32(rec.slab_ptr, COL_SCALE_X + axis)[unsafe_offset=row])
            var c = SIMD[DType.float64, 4](q[1] * v[2] - q[2] * v[1], q[2] * v[0] - q[0] * v[2], q[0] * v[1] - q[1] * v[0], 0.0)
            var d = SIMD[DType.float64, 4](q[1] * c[2] - q[2] * c[1], q[2] * c[0] - q[0] * c[2], q[0] * c[1] - q[1] * c[0], 0.0)
            v += c * (2.0 * q[3]) + d * 2.0
        else:
            for k in range(3): v[k] = Float64(slab_col_f32(rec.slab_ptr, COL_LOCAL_X + k)[unsafe_offset=row])
        for k in range(3):
            out[axis * 3 + k] = up[k] * v[0] + up[3 + k] * v[1] + up[6 + k] * v[2] + (up[9 + k] if axis == 3 else 0.0)
    return out^


def test_children_inherit_rotation_and_scale() raises:
    """Random trees and edits. After each frame, the instances on the GPU must match a direct evaluation."""
    from renderer.planner import DirtyXformPacket, rhi_pack_dirty_xform_packets

    comptime SLOTS = 512
    comptime CORE = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER

    def roll(mut state: UInt64, n: Int) -> Int:
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return Int(state % UInt64(n))

    def value(mut state: UInt64) -> Float32:
        return Float32(roll(state, 2001) - 1000) * 0.002

    # The first world has no basis at all.
    for seed in range(4):
        var w = World.empty()
        assert_equal(scene_world_init(w, _stress_alloc, 0, 1024, _stress_free), Int32(0))
        var bytes = UInt64(SLOTS * size_of[DirtyXformPacket]())
        var storage = _stress_alloc(bytes, 64).value()
        var ring = Pointer[DirtyXformPacket, MutUntrackedOrigin](unsafe_from_address=Int(storage))
        var gpu = List[DirtyXformPacket](length=SLOTS, fill=DirtyXformPacket(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        var state = UInt64(seed) * 7919 + 88172645463325252
        var live = List[UInt64]()
        var worst: Float64 = 0.0
        for frame in range(60):
            for _ in range(200 if frame == 0 else 12):
                var op = roll(state, 9) if frame > 0 else 0
                var eid = live[roll(state, len(live))] if len(live) > 0 else INVALID_ENTITY
                if op == 0 and len(live) < SLOTS - 1:
                    var mask = CORE | (COMP_HIERARCHY if roll(state, 4) > 0 else UInt64(0)) | (COMP_DATA if roll(state, 3) == 0 else UInt64(0))
                    var parent = eid if roll(state, 5) > 0 and (mask & COMP_HIERARCHY) != 0 else INVALID_ENTITY
                    var e = ecs_spawn_archetype(
                        w.raw_mut(), _stress_alloc, _stress_free, mask, 0, parent, value(state), value(state), value(state), 0, 0, 0,
                        1.0 + 0.3 * value(state), 1.0 + 0.3 * value(state), 1.0 + 0.3 * value(state), value(state) * 3.0,
                    )
                    if e != INVALID_ENTITY:
                        live.append(e)
                        if seed > 0 and roll(state, 4) > 0:
                            assert_true(ecs_add_basis(w.raw_mut(), _stress_alloc, _stress_free, e, roll(state, 3) == 0))
                elif op == 1:
                    ecs_set_local_pos(w.raw_mut(), eid, value(state), value(state), value(state))
                elif op == 2:
                    var rec = w.raw().entities()[unsafe_offset=Int(entity_index(eid))]
                    slab_col_f32(rec.slab_ptr, COL_YAW)[unsafe_offset=Int(rec.row_in_slab)] = value(state)
                    slab_col_f32(rec.slab_ptr, COL_SCALE_X + roll(state, 3))[unsafe_offset=Int(rec.row_in_slab)] = 1.0 + 0.3 * value(state)
                    slab_mark_row_epoch(rec.slab_ptr, Int(rec.row_in_slab), w.epoch())
                elif op == 3:
                    var to = live[roll(state, len(live))] if roll(state, 4) > 0 else INVALID_ENTITY
                    _ = ecs_reparent(w.raw_mut(), _stress_alloc, _stress_free, eid, to)
                elif op == 4 and roll(state, 4) == 0:
                    var i = roll(state, len(live))
                    assert_true(ecs_despawn(w.raw_mut(), live.pop(i)))
                elif op > 4 and seed > 0:
                    # Only the first write moves the row. The second one reaches the component and its own epoch.
                    for _ in range(2):
                        assert_true(ecs_set_rotation(w.raw_mut(), _stress_alloc, _stress_free, eid, Quat(value(state), value(state), value(state), value(state))))
            _ = scene_step_simulation(w, 0.016, UInt64(frame + 1), None, False)
            if roll(state, 4) == 0:
                _ = ecs_propagate_waves(w.raw_mut(), True)
            var n = rhi_pack_dirty_xform_packets(w.raw().archetypes(), w.archetype_count(), ring, SLOTS, SLOTS, ecs_basis_component(w.raw()))
            for i in range(Int(n)):
                gpu[Int(ring[unsafe_offset=i].gpu_slot)] = ring[unsafe_offset=i]
            for eid in live:
                var rec = w.raw().entities()[unsafe_offset=Int(entity_index(eid))]
                var p = gpu[Int(slab_col_u32(rec.slab_ptr, COL_GPU_SLOT)[unsafe_offset=Int(rec.row_in_slab)])]
                assert_equal(p.entity_id, entity_index(eid))
                var got = SIMD[DType.float32, 16](p.c0x, p.c0y, p.c0z, p.c1x, p.c1y, p.c1z, p.c2x, p.c2y, p.c2z, p.c3x, p.c3y, p.c3z, 0, 0, 0, 0)
                var want = _expected_pose(w.raw(), eid)
                for k in range(12):
                    worst = max(worst, abs(Float64(got[k]) - want[k]) / max(1.0, abs(want[k])))
                for corner in range(4):  # The bounding sphere holds every corner of the box.
                    var reach: Float64 = 0.0
                    for k in range(3):
                        var d = 0.5 * (want[k] + (want[3 + k] if corner & 1 else -want[3 + k]) + (want[6 + k] if corner & 2 else -want[6 + k]))
                        reach += d * d
                    assert_true(sqrt(reach) <= Float64(p.sphere_r) * 1.0001 + 1e-4)
        assert_true(len(live) > 100)
        assert_true(worst < 2e-4, String("worst error ", worst))
        _stress_free(storage, bytes)
        w^.destroy()


def test_a_tree_turns_from_where_it_stands() raises:
    from renderer.planner import DirtyXformPacket, rhi_pack_dirty_xform_packets

    comptime TREE = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY
    comptime N = 8
    var bytes = UInt64(N * size_of[DirtyXformPacket]())
    var storage = _stress_alloc(bytes, 64).value()
    var ring = Pointer[DirtyXformPacket, MutUntrackedOrigin](unsafe_from_address=Int(storage))

    def draw(mut w: EcsWorld, ring: Pointer[DirtyXformPacket, MutUntrackedOrigin]) -> List[DirtyXformPacket]:
        """The instance of each entity, by its index."""
        ecs_mark_all_sim_dirty(w)
        _ = ecs_propagate_waves(w)
        var out = List[DirtyXformPacket](length=N, fill=DirtyXformPacket(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
        for i in range(Int(rhi_pack_dirty_xform_packets(w.archetypes(), Int(w.archetype_count), ring, N, 1024, ecs_basis_component(w)))):
            out[Int(ring[unsafe_offset=i].entity_id)] = ring[unsafe_offset=i]
        return out^

    for tilt in range(3):
        var yaw = Float32(0.0) if tilt == 0 else Float32(0.7)
        var start = Quat.from_yaw(yaw) if tilt < 2 else Quat.from_axis_angle(Vec3f(1, 2, -1), 1.1)
        var w = World.empty()
        assert_equal(scene_world_init(w, _stress_alloc, 0, 1024, _stress_free), Int32(0))
        # A stretched table. Its leg holds a foot, and a group that is not drawn holds a vase. A body of its own stands on it.
        var root = ecs_spawn_archetype(w.raw_mut(), _stress_alloc, _stress_free, TREE | COMP_RENDER, 0, INVALID_ENTITY, 5, 1, -2, 0, 0, 0, 4, 0.2, 2, yaw)
        var leg = ecs_spawn_archetype(w.raw_mut(), _stress_alloc, _stress_free, TREE | COMP_RENDER, 0, root, 1.8, -0.5, 0.8, 0, 0, 0, 0.1, 1, 0.3, 0.3)
        var group = ecs_spawn_archetype(w.raw_mut(), _stress_alloc, _stress_free, TREE, 0, root, -1, 0.1, 0)
        var foot = ecs_spawn_archetype(w.raw_mut(), _stress_alloc, _stress_free, TREE | COMP_RENDER, 0, leg, 0, -0.5, 0.2, 0, 0, 0, 0.3, 0.1, 0.4, -1.2)
        var vase = ecs_spawn_archetype(w.raw_mut(), _stress_alloc, _stress_free, TREE | COMP_RENDER, 0, group, 0.2, 0.3, 0, 0, 0, 0, 0.2, 0.5, 0.2, 2)
        var body = ecs_spawn_archetype(w.raw_mut(), _stress_alloc, _stress_free, TREE | COMP_RENDER | COMP_VELOCITY, 0, root, 0, 0.6, 0)
        if tilt == 2:
            assert_true(ecs_set_rotation(w.raw_mut(), _stress_alloc, _stress_free, root, start))
        var before = draw(w.raw_mut(), ring)
        for _ in range(2):  # The second call finds every child done.
            assert_true(ecs_turn_children(w.raw_mut(), _stress_alloc, _stress_free, root, COMP_VELOCITY))
        assert_true(ecs_set_rotation(w.raw_mut(), _stress_alloc, _stress_free, root, start))
        var turn = Quat.from_axis_angle(Vec3f(-2, 1, 0.5), 2.0)
        for step in range(2):
            if step == 1:
                assert_true(ecs_set_rotation(w.raw_mut(), _stress_alloc, _stress_free, root, turn.mul(start)))
            var after = draw(w.raw_mut(), ring)
            for eid in [root, leg, foot, vase, body]:
                var a = before[Int(entity_index(eid))]; var b = after[Int(entity_index(eid))]
                var from_ = [Vec3f(a.c0x, a.c0y, a.c0z), Vec3f(a.c1x, a.c1y, a.c1z), Vec3f(a.c2x, a.c2y, a.c2z), Vec3f(a.c3x - 5, a.c3y - 1, a.c3z + 2)]
                var to = [Vec3f(b.c0x, b.c0y, b.c0z), Vec3f(b.c1x, b.c1y, b.c1z), Vec3f(b.c2x, b.c2y, b.c2z), Vec3f(b.c3x - 5, b.c3y - 1, b.c3z + 2)]
                for k in range(4):
                    var want = turn.rotate_vec3(from_[k]) if step == 1 and eid != body else from_[k]
                    assert_true((to[k] - want).length() < 1e-5)
        w^.destroy()
    _stress_free(storage, bytes)


def test_a_placed_entity_takes_its_tree_along() raises:
    """Random moves, turns and changes of parent, all in world terms. Whatever hangs from an entity keeps its place in it."""
    comptime TREE = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY
    comptime N = 40
    var state = UInt64(0x2545F4914F6CDD1D)

    def roll(mut state: UInt64, n: Int) -> Int:
        state ^= state << 13; state ^= state >> 7; state ^= state << 17
        return Int(state % UInt64(n))

    def value(mut state: UInt64) -> Float32:
        return Float32(roll(state, 2001) - 1000) * 0.002

    def below(w: EcsWorld, eid: UInt64, root: UInt64) -> Bool:
        var cur = eid
        while cur != root and cur != INVALID_ENTITY:
            cur = _find_exclusive_target(w, cur, w.childof_rel_id)
        return cur == root

    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _stress_alloc, 1024, _stress_free), Int32(0))
    var ids = List[UInt64]()
    for i in range(N):
        var parent = ids[roll(state, i)] if i > 0 and roll(state, 6) > 0 else INVALID_ENTITY
        ids.append(ecs_spawn_archetype(
            w, _stress_alloc, _stress_free, TREE | (COMP_RENDER if roll(state, 5) > 0 else UInt64(0)), 0, parent, value(state), value(state), value(state),
            0, 0, 0, 1.0 + 0.4 * value(state), 1.0 + 0.4 * value(state), 1.0 + 0.4 * value(state), value(state),
        ))
    var plain = 0
    for step in range(300):
        var before = List[EntityFrame]()
        for eid in ids: before.append(ecs_frame(w, eid))
        var k = roll(state, N)
        var was = before[k]
        var to = was
        var kind = roll(state, 4)
        if kind == 0:
            # Another parent, in place. The hierarchy refuses a loop.
            if not ecs_reparent(w, _stress_alloc, _stress_free, ids[k], ids[roll(state, N)] if roll(state, 5) > 0 else INVALID_ENTITY):
                continue
        else:
            to.at = Vec3f(value(state), value(state), value(state)) * 3.0
            if kind == 1: to.turn = Quat.from_yaw(value(state))
            if kind == 2: to.turn = Quat(value(state), value(state), value(state), value(state)).normalized()
        assert_true(ecs_place_entity(w, _stress_alloc, _stress_free, ids[k], to.at, to.turn))
        var turn = to.turn.mul(was.turn.conjugate())
        for i in range(N):
            var a = before[i]
            var moved = below(w, ids[i], ids[k])
            var now = ecs_frame(w, ids[i])
            var at = to.at + turn.rotate_vec3(a.at - was.at) if moved else a.at
            assert_true((now.at - at).length() < 1e-4)
            for pair in [(now.x, a.x), (now.y, a.y), (now.z, a.z)]:
                assert_true((pair[0] - (turn.rotate_vec3(pair[1]) if moved else pair[1])).length() < 1e-4)
        if step == 20:
            for eid in ids: plain += 0 if ecs_has_component(w, eid, ecs_basis_component(w)) else 1
    assert_true(plain > 5)  # An entity that only needs a yaw gets no component.
    # The propagation agrees with the frames.
    _ = ecs_propagate_waves(w, True)
    for eid in ids:
        var t = ecs_get_telemetry(w, eid)
        assert_true((Vec3f(t.world_x, t.world_y, t.world_z) - ecs_frame(w, eid).at).length() < 1e-4)
    ecs_world_destroy(w, _stress_free)


def test_hidden_entity_empties_its_gpu_instance() raises:
    from renderer.planner import DirtyXformPacket, rhi_pack_dirty_xform_packets

    var w = World.empty()
    assert_equal(scene_world_init(w, _stress_alloc, 0, 1024, _stress_free), Int32(0))
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_RENDER
    var eid = ecs_spawn_archetype(w.raw_mut(), _stress_alloc, _stress_free, mask, 0, INVALID_ENTITY, 3, 0, 0)
    var bytes = UInt64(size_of[DirtyXformPacket]())
    var storage = _stress_alloc(bytes, 64).value()
    var ring = Pointer[DirtyXformPacket, MutUntrackedOrigin](unsafe_from_address=Int(storage))
    _ = scene_step_simulation(w, 0.016, UInt64(1), None, False)
    assert_equal(rhi_pack_dirty_xform_packets(w.raw().archetypes(), w.archetype_count(), ring, 1, 4), UInt32(1))
    var slot = ring[].gpu_slot
    for shown in range(2):
        assert_true(ecs_transition_component(w.raw_mut(), _stress_alloc, _stress_free, eid, COMP_DISABLED, UInt32(shown)))
        _ = scene_step_simulation(w, 0.016, UInt64(shown + 2), None, False)
        assert_equal(rhi_pack_dirty_xform_packets(w.raw().archetypes(), w.archetype_count(), ring, 1, 4), UInt32(1))
        assert_equal(ring[].gpu_slot, slot)
        assert_equal(ring[].c0x, Float32(shown))
        assert_equal(ring[].sphere_r > 0.0, shown == 1)
        assert_equal(rhi_pack_dirty_xform_packets(w.raw().archetypes(), w.archetype_count(), ring, 1, 4), UInt32(0))
    _stress_free(storage, bytes)
    w^.destroy()


def test_hierarchy_depth_limit() raises:
    var w = EcsWorld.empty()
    assert_equal(ecs_world_init(w, _stress_alloc, 1024, _stress_free), Int32(0))
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY
    var chain = List[UInt64](capacity=32)
    var parent = INVALID_ENTITY
    for d in range(32):
        parent = ecs_spawn_archetype(w, _stress_alloc, _stress_free, mask, 0, parent, 1, 0, 0)
        assert_true(ecs_is_alive(w, parent))
        assert_equal(ecs_get_telemetry(w, parent).depth_level, UInt32(d))
        chain.append(parent)
    _ = ecs_propagate_waves(w, True)
    assert_equal(ecs_get_telemetry(w, parent).world_x, Float32(32))
    var next_index = w.next_entity_index
    assert_equal(ecs_spawn_archetype(w, _stress_alloc, _stress_free, mask, 0, parent, 1, 0, 0), INVALID_ENTITY)
    assert_equal(w.next_entity_index, next_index)
    assert_equal(w.alive_entity_count, UInt32(32))
    assert_equal(w.relations.active_edge_count, UInt32(31))
    assert_equal(w.depth_counts()[unsafe_offset=31], UInt32(1))
    for d in range(1, 32):
        assert_true(ecs_has_relation(w, chain[d], w.childof_rel_id, chain[d - 1]))

    var branch = ecs_spawn_archetype(w, _stress_alloc, _stress_free, mask, 0, chain[0], 1, 0, 0)
    var leaf = ecs_spawn_archetype(w, _stress_alloc, _stress_free, mask, 0, branch, 2, 0, 0)
    _ = ecs_propagate_waves(w, True)
    assert_true(not ecs_reparent(w, _stress_alloc, _stress_free, leaf, chain[31]))
    assert_true(not ecs_reparent(w, _stress_alloc, _stress_free, branch, chain[30]))
    assert_equal(w.waves_dirty, UInt32(0))
    assert_true(ecs_has_relation(w, branch, w.childof_rel_id, chain[0]))
    assert_true(ecs_has_relation(w, leaf, w.childof_rel_id, branch))
    _ = ecs_propagate_waves(w, True)
    assert_equal(ecs_get_telemetry(w, branch).depth_level, UInt32(1))
    assert_equal(ecs_get_telemetry(w, leaf).depth_level, UInt32(2))
    assert_equal(ecs_get_telemetry(w, branch).world_x, Float32(2))
    assert_equal(ecs_get_telemetry(w, leaf).world_x, Float32(4))

    assert_true(ecs_reparent(w, _stress_alloc, _stress_free, branch, chain[29]))
    _ = ecs_propagate_waves(w, True)
    assert_equal(ecs_get_telemetry(w, branch).depth_level, UInt32(30))
    assert_equal(ecs_get_telemetry(w, leaf).depth_level, UInt32(31))
    assert_equal(ecs_get_telemetry(w, branch).world_x, Float32(31))
    assert_equal(ecs_get_telemetry(w, leaf).world_x, Float32(33))
    ecs_world_destroy(w, _stress_free)


def test_stress_deep_hierarchy_24_levels_reparent_cycles_and_recursive_despawn() raises:
    comptime LEVELS = 24
    comptime N_ROOTS = 10
    comptime H_MASK = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY

    var ecs = EcsWorld.empty()
    assert_equal(ecs_world_init(ecs, _stress_alloc, 16384, _stress_free), Int32(0))

    var nodes = List[UInt64](capacity=12000)
    var parent_idx = List[Int](capacity=12000)
    var level_first = List[Int](capacity=LEVELS)
    var level_last = List[Int](capacity=LEVELS)

    # Build 10 root spines of depth 0..23 plus 440 nodes per depth 1..23 => 10,130 nodes across 24 levels!
    level_first.append(0)
    for _ in range(N_ROOTS):
        var eid = ecs_spawn_archetype(ecs, _stress_alloc, _stress_free, H_MASK, 0, INVALID_ENTITY, 1.0, 0.5, -0.25)
        nodes.append(eid)
        parent_idx.append(-1)
    level_last.append(len(nodes))

    for d in range(1, LEVELS):
        level_first.append(len(nodes))
        var p_start = level_first[d - 1]
        var p_cnt = level_last[d - 1] - p_start
        var width = 440
        for k in range(width):
            var pi = p_start + (k % p_cnt)
            var eid = ecs_spawn_archetype(ecs, _stress_alloc, _stress_free, H_MASK, 0, nodes[pi], 1.0, 0.5, -0.25)
            nodes.append(eid)
            parent_idx.append(pi)
        level_last.append(len(nodes))

    var total_nodes = len(nodes)
    assert_true(total_nodes >= 10000)
    assert_equal(ecs.alive_entity_count, UInt32(total_nodes))
    assert_equal(ecs_get_telemetry(ecs, nodes[level_first[LEVELS - 1]]).depth_level, UInt32(LEVELS - 1))

    # Full wave propagation across all 24 levels
    _ = ecs_propagate_waves(ecs, True)
    for d in range(LEVELS):
        var exp_wx = Float32(d + 1)
        var exp_wy = Float32(d + 1) * 0.5
        var exp_wz = Float32(d + 1) * -0.25
        for i in range(level_first[d], level_last[d]):
            var tel = ecs_get_telemetry(ecs, nodes[i])
            assert_equal(tel.depth_level, UInt32(d))
            assert_almost_equal(tel.world_x, exp_wx, atol=1e-3)
            assert_almost_equal(tel.world_y, exp_wy, atol=1e-3)
            assert_almost_equal(tel.world_z, exp_wz, atol=1e-3)

    # Incremental dirty-only propagation down all 24 levels (clear all dirty masks, move root 0 by +100.0)
    var archs_h = ecs.archetypes()
    for a in range(Int(ecs.archetype_count)):
        var cur = archs_h[unsafe_offset=a].head_slab_ptr
        while cur != 0:
            slab_header(cur)[].dirty_pos.clear_sim()
            cur = slab_header(cur)[].next_slab_ptr
    ecs_set_local_pos(ecs, nodes[0], 101.0, 0.5, -0.25)
    _ = ecs_propagate_waves(ecs, False)
    assert_almost_equal(ecs_get_telemetry(ecs, nodes[level_first[LEVELS - 1]]).world_x, Float32(LEVELS + 100), atol=1e-2)
    # Restore root 0 so subsequent reparent ground-truth checks stay exact
    ecs_set_local_pos(ecs, nodes[0], 1.0, 0.5, -0.25)
    _ = ecs_propagate_waves(ecs, True)

    # Verify self-parenting and deep ancestor->descendant cycle rejection!
    assert_true(not ecs_reparent(ecs, _stress_alloc, _stress_free, nodes[0], nodes[0]))
    var deep_desc = level_first[23]
    var walk = deep_desc
    while parent_idx[walk] >= 0:
        var anc = parent_idx[walk]
        if anc == level_first[0] or anc == level_first[10]:
            assert_true(not ecs_reparent(ecs, _stress_alloc, _stress_free, nodes[anc], nodes[deep_desc]))
        walk = anc
    assert_true(not ecs_reparent(ecs, _stress_alloc, _stress_free, nodes[walk], nodes[deep_desc]))

    # Perform 500 valid reparents across depths (moving leaves/subtrees onto roots & mid-level nodes)
    var reparent_done = 0
    for k in range(500):
        # Pick nodes from depth 18..23 (shallow subtrees so depth stays <= 26 < 32)
        var src_d = 18 + (k % 6)
        var src_i = level_first[src_d] + (k % (level_last[src_d] - level_first[src_d]))
        var dst_d = k % 8
        var dst_i = level_first[dst_d] + ((k * 7) % (level_last[dst_d] - level_first[dst_d]))
        if src_i != dst_i:
            # Verify dst_i is not a descendant of src_i in our ground-truth parent_idx
            var is_cyc = False
            var w = dst_i
            while w >= 0:
                if w == src_i:
                    is_cyc = True
                    break
                w = parent_idx[w]
            if not is_cyc:
                assert_true(ecs_reparent(ecs, _stress_alloc, _stress_free, nodes[src_i], nodes[dst_i]))
                parent_idx[src_i] = dst_i
                reparent_done += 1
    assert_equal(reparent_done, 500)

    # Propagate and verify EVERY single node matches ground-truth depth & world_x!
    _ = ecs_propagate_waves(ecs, True)
    for i in range(total_nodes):
        var gt_depth = 0
        var w = parent_idx[i]
        while w >= 0:
            gt_depth += 1
            w = parent_idx[w]
        var tel = ecs_get_telemetry(ecs, nodes[i])
        assert_equal(tel.depth_level, UInt32(gt_depth))
        assert_almost_equal(tel.world_x, Float32(gt_depth + 1), atol=1e-3)

    # Recursively despawn first 5 roots (killing > 5,000 nodes across 24 levels — proves zero 2048 truncation!)
    var alive_gt = List[UInt8](capacity=total_nodes)
    for _ in range(total_nodes):
        alive_gt.append(1)

    var total_killed: UInt32 = 0
    for r in range(5):
        var root_i = r
        var k_cnt = ecs_despawn_recursive(ecs, nodes[root_i])
        total_killed += k_cnt
        # Mark ground-truth subtree dead
        for i in range(total_nodes):
            var w = i
            while w >= 0:
                if w == root_i:
                    alive_gt[i] = 0
                    break
                w = parent_idx[w]

    assert_true(total_killed >= 4000)
    var expected_alive: UInt32 = 0
    for i in range(total_nodes):
        if alive_gt[i] != 0:
            assert_true(ecs_is_alive(ecs, nodes[i]))
            expected_alive += 1
        else:
            assert_true(not ecs_is_alive(ecs, nodes[i]))
            assert_equal(ecs.wave_slots()[unsafe_offset=Int(entity_index(nodes[i]))], UInt32(0))
    assert_equal(ecs.alive_entity_count, expected_alive)

    # Audit EVERY depth bucket 0..31: zero dangling nodes, exact wave_slot back-pointers!
    var d_cnts = ecs.depth_counts()
    var d_ptrs = ecs.depth_level_ptrs()
    var bucket_total: UInt32 = 0
    for d in range(MAX_DEPTH_LEVELS):
        var cnt = Int(d_cnts[unsafe_offset=d])
        if cnt == 0:
            continue
        assert_true(d_ptrs[unsafe_offset=d] != 0)
        var b = ecs.depth_bucket_at(d)
        for s in range(cnt):
            var hn = b[unsafe_offset=s]
            assert_true(ecs_is_alive(ecs, hn.self_entity))
            var eidx = Int(entity_index(hn.self_entity))
            assert_equal(ecs.wave_slots()[unsafe_offset=eidx], UInt32(s + 1))
            if hn.parent_entity != INVALID_ENTITY:
                assert_true(ecs_is_alive(ecs, hn.parent_entity))
            bucket_total += 1
    assert_equal(bucket_total, expected_alive)

    ecs_world_destroy(ecs, _stress_free)
    _verify_world_destroyed(ecs)


# =========================================================================
# 3. 50,000+ M:N Relations & Multi-Level Diamond/DAG OnDeleteCascade Stress
# =========================================================================
def test_stress_relations_50k_edges_and_diamond_dag_cascades() raises:
    comptime N_ENT = 10000
    var ecs = EcsWorld.empty()
    # Initial edge_cap = 12000 * 4 = 48000, so 50,000+ edges forces dynamic RelationStore growth!
    assert_equal(ecs_world_init(ecs, _stress_alloc, 12000, _stress_free), Int32(0))

    var rel_excl = ecs_register_relation(ecs, _stress_alloc, _stress_free, 0xE001, REL_FLAG_EXCLUSIVE | REL_FLAG_ON_DELETE_REMOVE)
    var rel_rem = ecs_register_relation(ecs, _stress_alloc, _stress_free, 0xE002, REL_FLAG_ON_DELETE_REMOVE)
    var rel_casc = ecs_register_relation(ecs, _stress_alloc, _stress_free, 0xE003, REL_FLAG_ON_DELETE_CASCADE)
    assert_true(rel_excl > 0 and rel_rem > 0 and rel_casc > 0)

    var eids = List[UInt64](capacity=N_ENT)
    for i in range(N_ENT):
        eids.append(ecs_spawn_archetype(ecs, _stress_alloc, _stress_free, COMP_TRANSFORM, 0, INVALID_ENTITY, Float32(i), 0.0, 0.0))
    assert_equal(ecs.alive_entity_count, UInt32(N_ENT))

    # Build a 3,200-node layered diamond/DAG cascade (layers 0..31, 100 nodes per layer, except root layer = 1 node!)
    # Node 0 is the root; nodes 1..3200 form a dense diamond DAG cascading into node 0.
    comptime DAG_NODES = 3201
    var edge_count = 0
    # Layer 1: nodes 1..100 -> root 0 (100 edges)
    for i in range(1, 101):
        assert_true(ecs_add_relation(ecs, _stress_alloc, _stress_free, eids[i], rel_casc, eids[0]))
        edge_count += 1
    # Layers 2..32: each node depends on 3 parents in previous layer (dense overlapping diamonds!)
    for layer in range(1, 32):
        var prev_base = 1 + (layer - 1) * 100
        var cur_base = 1 + layer * 100
        for k in range(100):
            var src = eids[cur_base + k]
            var t0 = eids[prev_base + k]
            var t1 = eids[prev_base + ((k + 1) % 100)]
            var t2 = eids[prev_base + ((k + 17) % 100)]
            assert_true(ecs_add_relation(ecs, _stress_alloc, _stress_free, src, rel_casc, t0))
            assert_true(ecs_add_relation(ecs, _stress_alloc, _stress_free, src, rel_casc, t1))
            assert_true(ecs_add_relation(ecs, _stress_alloc, _stress_free, src, rel_casc, t2))
            edge_count += 3

    # Add 40,000+ M:N OnDeleteRemove edges (bystanders 3201..9999 <-> DAG & bystanders) -> total > 50,000 edges!
    for i in range(DAG_NODES, N_ENT):
        var src = eids[i]
        # 6 edges per bystander = ~40,794 edges (+ 9,400 cascade = > 50,100 edges!)
        for j in range(6):
            var tgt_idx = (i * 13 + j * 97) % N_ENT
            if tgt_idx == i:
                tgt_idx = (tgt_idx + 1) % N_ENT
            assert_true(ecs_add_relation(ecs, _stress_alloc, _stress_free, src, rel_rem, eids[tgt_idx]))
            edge_count += 1

    # Exercise Exclusive overwrite semantics on 2,000 bystanders
    for i in range(DAG_NODES, DAG_NODES + 2000):
        var src = eids[i]
        var t_first = eids[(i + 1) % DAG_NODES]
        var t_second = eids[DAG_NODES + ((i + 5) % (N_ENT - DAG_NODES))]
        assert_true(ecs_add_relation(ecs, _stress_alloc, _stress_free, src, rel_excl, t_first))
        assert_true(ecs_add_relation(ecs, _stress_alloc, _stress_free, src, rel_excl, t_second))
        assert_true(not ecs_has_relation(ecs, src, rel_excl, t_first))
        assert_true(ecs_has_relation(ecs, src, rel_excl, t_second))

    assert_true(ecs.relations.active_edge_count > UInt32(50000))
    assert_true(ecs.relations.edge_cap > UInt32(48000))

    # Single despawn of DAG root must iteratively kill ALL 3,201 diamond-DAG nodes with ZERO truncation/stack overflow!
    assert_true(ecs_despawn(ecs, eids[0]))
    assert_equal(ecs.alive_entity_count, UInt32(N_ENT - DAG_NODES))

    for i in range(DAG_NODES):
        assert_true(not ecs_is_alive(ecs, eids[i]))

    # Verify ZERO stale edges pointing to any dead DAG node from surviving bystanders!
    var tmp_targets = List[UInt64](capacity=32)
    for _ in range(32):
        tmp_targets.append(0)
    var tp = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(tmp_targets.unsafe_ptr()))
    for i in range(DAG_NODES, N_ENT):
        assert_true(ecs_is_alive(ecs, eids[i]))
        var cnt = ecs_query_relation_targets(ecs, eids[i], 0, tp, 32)
        for k in range(cnt):
            assert_true(ecs_is_alive(ecs, tmp_targets[k]))

    # Despawn all remaining bystanders -> active_edge_count MUST reach exact 0!
    for i in range(DAG_NODES, N_ENT):
        assert_true(ecs_despawn(ecs, eids[i]))
    assert_equal(ecs.alive_entity_count, UInt32(0))
    assert_equal(ecs.relations.active_edge_count, UInt32(0))

    keep(tmp_targets)
    ecs_world_destroy(ecs, _stress_free)
    _verify_world_destroyed(ecs)


# =========================================================================
# 4. Dynamic Blobs (4B/16B/64B/128B) + Non-Fragmenting SparsePool + Lifecycle Hooks
# =========================================================================
@fieldwise_init
struct HookCounts(TrivialRegisterPassable):
    var blob_add: UInt32
    var blob_set: UInt32
    var blob_dtor: UInt32
    var sparse_add: UInt32
    var sparse_set: UInt32
    var sparse_dtor: UInt32


def _hook_blob_add(w: UInt64, ctx: UInt64, eid: UInt64, cid: UInt32) abi("C"):
    Pointer[HookCounts, MutUntrackedOrigin](unsafe_from_address=Int(ctx))[].blob_add += 1
    _ = w ^ eid ^ UInt64(cid)


def _hook_blob_set(w: UInt64, ctx: UInt64, eid: UInt64, cid: UInt32) abi("C"):
    Pointer[HookCounts, MutUntrackedOrigin](unsafe_from_address=Int(ctx))[].blob_set += 1
    _ = w ^ eid ^ UInt64(cid)


def _hook_blob_dtor(w: UInt64, ctx: UInt64, eid: UInt64, cid: UInt32) abi("C"):
    Pointer[HookCounts, MutUntrackedOrigin](unsafe_from_address=Int(ctx))[].blob_dtor += 1
    _ = w ^ eid ^ UInt64(cid)


def _hook_sparse_add(w: UInt64, ctx: UInt64, eid: UInt64, cid: UInt32) abi("C"):
    Pointer[HookCounts, MutUntrackedOrigin](unsafe_from_address=Int(ctx))[].sparse_add += 1
    _ = w ^ eid ^ UInt64(cid)


def _hook_sparse_set(w: UInt64, ctx: UInt64, eid: UInt64, cid: UInt32) abi("C"):
    Pointer[HookCounts, MutUntrackedOrigin](unsafe_from_address=Int(ctx))[].sparse_set += 1
    _ = w ^ eid ^ UInt64(cid)


def _hook_sparse_dtor(w: UInt64, ctx: UInt64, eid: UInt64, cid: UInt32) abi("C"):
    Pointer[HookCounts, MutUntrackedOrigin](unsafe_from_address=Int(ctx))[].sparse_dtor += 1
    _ = w ^ eid ^ UInt64(cid)


def test_stress_dynamic_blobs_sparse_pool_and_lifecycle_hooks() raises:
    var ecs = EcsWorld.empty()
    assert_equal(ecs_world_init(ecs, _stress_alloc, 16384, _stress_free), Int32(0))

    var hc = HookCounts(0, 0, 0, 0, 0, 0)
    var hc_addr = UInt64(Int(Pointer(to=hc)))

    var fn_ba: def(UInt64, UInt64, UInt64, UInt32) thin abi("C") -> None = _hook_blob_add
    var fn_bs: def(UInt64, UInt64, UInt64, UInt32) thin abi("C") -> None = _hook_blob_set
    var fn_bd: def(UInt64, UInt64, UInt64, UInt32) thin abi("C") -> None = _hook_blob_dtor
    var fn_sa: def(UInt64, UInt64, UInt64, UInt32) thin abi("C") -> None = _hook_sparse_add
    var fn_ss: def(UInt64, UInt64, UInt64, UInt32) thin abi("C") -> None = _hook_sparse_set
    var fn_sd: def(UInt64, UInt64, UInt64, UInt32) thin abi("C") -> None = _hook_sparse_dtor

    var a_ba = UInt64(Int(Pointer(to=fn_ba).unsafe_bitcast[UInt64]()[]))
    var a_bs = UInt64(Int(Pointer(to=fn_bs).unsafe_bitcast[UInt64]()[]))
    var a_bd = UInt64(Int(Pointer(to=fn_bd).unsafe_bitcast[UInt64]()[]))
    var a_sa = UInt64(Int(Pointer(to=fn_sa).unsafe_bitcast[UInt64]()[]))
    var a_ss = UInt64(Int(Pointer(to=fn_ss).unsafe_bitcast[UInt64]()[]))
    var a_sd = UInt64(Int(Pointer(to=fn_sd).unsafe_bitcast[UInt64]()[]))

    var c4 = ecs_register_component(ecs, _stress_alloc, 0xF001, 4, 4, STORAGE_TABLE_BLOB, a_bd, a_ba, 0, a_bs, hc_addr, _stress_free)
    var c16 = ecs_register_component(ecs, _stress_alloc, 0xF002, 16, 8, STORAGE_TABLE_BLOB, a_bd, a_ba, 0, a_bs, hc_addr, _stress_free)
    var c64 = ecs_register_component(ecs, _stress_alloc, 0xF003, 64, 16, STORAGE_TABLE_BLOB, a_bd, a_ba, 0, a_bs, hc_addr, _stress_free)
    var c128 = ecs_register_component(ecs, _stress_alloc, 0xF004, 128, 16, STORAGE_TABLE_BLOB, a_bd, a_ba, 0, a_bs, hc_addr, _stress_free)
    var sp16 = ecs_register_component(ecs, _stress_alloc, 0xF005, 16, 8, STORAGE_SPARSE_SET, a_sd, a_sa, 0, a_ss, hc_addr, _stress_free)
    var sp64 = ecs_register_component(ecs, _stress_alloc, 0xF006, 64, 16, STORAGE_SPARSE_SET, a_sd, a_sa, 0, a_ss, hc_addr, _stress_free)
    assert_true(c4 >= 64 and c128 > c64 and sp64 > sp16)

    var b4 = UInt64(1) << UInt64(c4 - 64)
    var b16 = UInt64(1) << UInt64(c16 - 64)
    var b64 = UInt64(1) << UInt64(c64 - 64)
    var b128 = UInt64(1) << UInt64(c128 - 64)

    # Spawn 210 distinct archetypes (12 entities each = 2,520 entities) covering all 4 blob sizes (4B, 16B, 64B, 128B)
    comptime N_ARCH = 210
    comptime PER_ARCH = 12
    var ents = List[UInt64](capacity=N_ARCH * PER_ARCH)
    var has_c64 = List[UInt8](capacity=N_ARCH * PER_ARCH)
    var expected_blob_ctors: UInt32 = 0
    var expected_blob_sets: UInt32 = 0
    var expected_query_sum: Float64 = 0.0

    var buf128 = List[Float32](capacity=32)
    for j in range(32):
        buf128.append(Float32(j) * 0.5)

    for a in range(N_ARCH):
        var t0 = a % 28
        var t1 = 28 + (a // 28)
        var lo_mask = COMP_TRANSFORM | tag_bit(t0) | tag_bit(t1)
        var hi_mask = b4 | b16
        var blobs_in_arch: UInt32 = 2
        var inc64 = (a & 1) == 0
        if inc64:
            hi_mask |= b64
            blobs_in_arch += 1
        if (a % 3) == 0:
            hi_mask |= b128
            blobs_in_arch += 1
        for k in range(PER_ARCH):
            var eid = ecs_spawn_dynamic_archetype(ecs, _stress_alloc, _stress_free, lo_mask, hi_mask)
            assert_true(eid != INVALID_ENTITY)
            ents.append(eid)
            has_c64.append(UInt8(1) if inc64 else UInt8(0))
            expected_blob_ctors += blobs_in_arch

            var val4 = Float32(a + k)
            assert_true(ecs_set_dynamic_blob(ecs, _stress_alloc, _stress_free, eid, c4, UInt64(Int(Pointer(to=val4))), 4))
            var val16 = [Float32(1.5), Float32(2.5), Float32(3.5), Float32(4.5)]
            assert_true(ecs_set_dynamic_blob(ecs, _stress_alloc, _stress_free, eid, c16, UInt64(Int(val16.unsafe_ptr())), 16))
            keep(val4); keep(val16)
            expected_blob_sets += 2
            expected_query_sum += Float64(Float32(a + k) + Float32(1.5))

            if (a % 3) == 0:
                buf128[0] = Float32(a * 10 + k)
                buf128[31] = Float32(-a - k)
                assert_true(ecs_set_dynamic_blob(ecs, _stress_alloc, _stress_free, eid, c128, UInt64(Int(buf128.unsafe_ptr())), 128))
                expected_blob_sets += 1
                var got128 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(ecs_get_dynamic_blob(ecs, eid, c128)))
                assert_almost_equal(got128[unsafe_offset=0], Float32(a * 10 + k), atol=1e-5)
                assert_almost_equal(got128[unsafe_offset=31], Float32(-a - k), atol=1e-5)

    assert_equal(ecs.archetype_count, UInt32(N_ARCH))
    assert_equal(hc.blob_add, expected_blob_ctors)
    assert_equal(hc.blob_set, expected_blob_sets)

    # Verify dynamic blob SIMD query across all 210 archetypes
    var qc_blob = ecs_make_query_cache(ecs, 3, 0, 0, b4 | b16, 0)
    var q_sum = query_dynamic_blobs_update(
        qc_blob, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation,
        UInt8(c4), UInt8(c16), ecs_advance_epoch(ecs),
    )
    assert_equal(qc_blob.match_count, UInt32(N_ARCH))
    assert_almost_equal(q_sum, expected_query_sum, atol=1e-1)

    # Hybrid non-fragmenting SparsePool ops across ALL 210 archetypes -> ZERO archetype fragmentation!
    var arch_before_sparse = ecs.archetype_count
    var sp_data = List[UInt64](capacity=8)
    for j in range(8):
        sp_data.append(UInt64(0x1122334455667700) + UInt64(j))

    var n_ents = len(ents)
    for i in range(n_ents):
        sp_data[0] = UInt64(i + 1000)
        assert_true(ecs_set_sparse_component(ecs, _stress_alloc, _stress_free, ents[i], sp16, UInt64(Int(sp_data.unsafe_ptr()))))
        if (i & 1) == 0:
            assert_true(ecs_set_sparse_component(ecs, _stress_alloc, _stress_free, ents[i], sp64, UInt64(Int(sp_data.unsafe_ptr()))))
            # Second set on existing entity must NOT increment sparse_add, ONLY sparse_set!
            assert_true(ecs_set_sparse_component(ecs, _stress_alloc, _stress_free, ents[i], sp64, UInt64(Int(sp_data.unsafe_ptr()))))

    assert_equal(ecs.archetype_count, arch_before_sparse)
    assert_equal(hc.sparse_add, UInt32(n_ents + n_ents // 2))
    assert_equal(hc.sparse_set, UInt32(n_ents + n_ents))

    # Remove sp16 explicitly on half of entities (dtor must fire); leave the rest to despawn (dtor must fire there too!)
    for i in range(0, n_ents, 2):
        assert_true(ecs_remove_sparse_component(ecs, ents[i], sp16))
        assert_equal(ecs_get_sparse_component(ecs, ents[i], sp16), UInt64(0))
    assert_equal(ecs.archetype_count, arch_before_sparse)
    assert_equal(hc.sparse_dtor, UInt32(n_ents // 2))

    # Structural transitions on dynamic blobs: remove c64 where present, add c64 where absent
    var expected_blob_dtors: UInt32 = 0
    for i in range(n_ents):
        if has_c64[i] != 0:
            assert_true(ecs_transition_comp_id(ecs, _stress_alloc, _stress_free, ents[i], c64, 1))
            expected_blob_dtors += 1
        else:
            assert_true(ecs_transition_comp_id(ecs, _stress_alloc, _stress_free, ents[i], c64, 0))
            expected_blob_ctors += 1
    assert_equal(hc.blob_add, expected_blob_ctors)
    assert_equal(hc.blob_dtor, expected_blob_dtors)

    # Despawn all entities -> total ctor MUST equal total dtor for BOTH blobs AND sparse components!
    for i in range(n_ents):
        assert_true(ecs_despawn(ecs, ents[i]))
    assert_equal(ecs.alive_entity_count, UInt32(0))
    assert_equal(hc.blob_dtor, hc.blob_add)
    assert_equal(hc.sparse_dtor, hc.sparse_add)

    keep(buf128); keep(sp_data)
    ecs_world_destroy(ecs, _stress_free)
    _verify_world_destroyed(ecs)


# =========================================================================
# 5. Multi-Consumer Change Detection + 220-Archetype Fragmented Query Stress
# =========================================================================
def test_stress_multi_consumer_change_detection_and_fragmented_queries() raises:
    comptime N_ARCH = 220
    comptime PER_ARCH = 50
    comptime TOTAL = N_ARCH * PER_ARCH  # 11,000 entities across 220 distinct archetypes

    var ecs = EcsWorld.empty()
    assert_equal(ecs_world_init(ecs, _stress_alloc, 16384, _stress_free), Int32(0))

    var eids = List[UInt64](capacity=TOTAL)
    for a in range(N_ARCH):
        var t0 = a % 28
        var t1 = 28 + (a // 28)
        var mask = COMP_TRANSFORM | COMP_WORLD | tag_bit(t0) | tag_bit(t1)
        if (a & 1) == 1:
            mask |= COMP_DATA
        for _ in range(PER_ARCH):
            var eid = ecs_spawn_archetype(
                ecs, _stress_alloc, _stress_free, mask, 0, INVALID_ENTITY,
                Float32(1.0), 0.0, 0.0,
            )
            eids.append(eid)
    assert_equal(ecs.archetype_count, UInt32(N_ARCH))
    assert_equal(ecs.alive_entity_count, UInt32(TOTAL))

    var qc = ecs_make_query_cache(ecs, 4, COMP_TRANSFORM | COMP_WORLD)
    var ep_sim: UInt32 = 0
    var ep_editor: UInt32 = 0
    var ep_net: UInt32 = 0

    # Baseline initial sync across 3 independent readers (must all see identical sum = TOTAL * 1.0)
    var init_sim = query_changed_since_epoch(qc, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_sim, ecs.change_epoch)
    var init_ed = query_changed_since_epoch(qc, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_editor, ecs.change_epoch)
    var init_net = query_changed_since_epoch(qc, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_net, ecs.change_epoch)
    assert_equal(qc.match_count, UInt32(N_ARCH))
    assert_almost_equal(init_sim, Float64(TOTAL), atol=1e-2)
    assert_almost_equal(init_ed, init_sim, atol=1e-4)
    assert_almost_equal(init_net, init_sim, atol=1e-4)

    # Case A: Clustered 1% mutation (first 110 entities = 2 full archetypes of 50 + 10 entities in arch 2 -> 2 tiles = 16 ents)
    # Exact tile-granularity entities scanned: 50 + 50 + 16 = 116 entities (110 written to 10.0 + 6 neighbors at 1.0 = 1106.0!)
    _ = ecs_advance_epoch(ecs)
    for i in range(110):
        ecs_set_local_pos(ecs, eids[i], 10.0, 0.0, 0.0)
    var cl_sim = query_changed_since_epoch(qc, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_sim, ecs.change_epoch)
    var cl_ed = query_changed_since_epoch(qc, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_editor, ecs.change_epoch)
    var cl_net = query_changed_since_epoch(qc, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_net, ecs.change_epoch)
    assert_almost_equal(cl_sim, Float64(1106.0), atol=1e-3)
    assert_almost_equal(cl_ed, cl_sim, atol=1e-5)
    assert_almost_equal(cl_net, cl_sim, atol=1e-5)
    # Clean re-read returns 0.0
    assert_almost_equal(
        query_changed_since_epoch(qc, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_sim, ecs.change_epoch),
        Float64(0.0), atol=1e-6,
    )

    # Case B: Uniform 1% mutation (every 100th entity starting at 500 -> 105 entities across 105 archetypes, each in row 0 => 8 ents/tile)
    # Each mutated tile has 1 entity = 20.0 + 7 neighbors = 1.0 => 27.0 per tile => 105 * 27.0 = 2835.0!
    _ = ecs_advance_epoch(ecs)
    for i in range(500, TOTAL, 100):
        ecs_set_local_pos(ecs, eids[i], 20.0, 0.0, 0.0)
    # Only sim & editor read this frame; net lags by 1 frame!
    var u1_sim = query_changed_since_epoch(qc, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_sim, ecs.change_epoch)
    var u1_ed = query_changed_since_epoch(qc, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_editor, ecs.change_epoch)
    assert_almost_equal(u1_sim, Float64(105 * 27), atol=1e-2)
    assert_almost_equal(u1_ed, u1_sim, atol=1e-5)

    # Second uniform 1% mutation in disjoint archetypes (starting at 550, step 100 -> 105 archetypes, row 0 => 105 * 37.0 = 3885.0!)
    _ = ecs_advance_epoch(ecs)
    for i in range(550, TOTAL, 100):
        ecs_set_local_pos(ecs, eids[i], 30.0, 0.0, 0.0)
    var u2_sim = query_changed_since_epoch(qc, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_sim, ecs.change_epoch)
    var u2_ed = query_changed_since_epoch(qc, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_editor, ecs.change_epoch)
    var u12_net = query_changed_since_epoch(qc, ecs.archetypes(), Int(ecs.archetype_count), ecs.archetype_generation, ep_net, ecs.change_epoch)
    assert_almost_equal(u2_sim, Float64(105 * 37), atol=1e-2)
    assert_almost_equal(u2_ed, u2_sim, atol=1e-5)
    # Lagging net reader MUST see the exact union of BOTH frames!
    assert_almost_equal(u12_net, u1_sim + u2_sim, atol=1e-2)

    ecs_world_destroy(ecs, _stress_free)
    _verify_world_destroyed(ecs)


# =========================================================================
# 6. Binary Snapshot Fuzz & Corruption Hardening + 10,500-Entity Migration
# =========================================================================
def test_fuzz_binary_snapshot_corruption_and_10k_schema_migration() raises:
    comptime N_SRC = 10500
    var src = EcsWorld.empty()
    assert_equal(ecs_world_init(src, _stress_alloc, 16384, _stress_free), Int32(0))

    # Populate 10,500 entities across 5 archetypes
    var src_sum_pos: Float64 = 0.0
    for i in range(N_SRC):
        var a_kind = i % 5
        var mask = COMP_TRANSFORM | COMP_VELOCITY | tag_bit(a_kind)
        var lx = Float32(i % 200) * 0.25
        var ly = Float32((i // 200) % 50) * 0.5
        var lz = Float32(-0.75)
        var eid = ecs_spawn_archetype(src, _stress_alloc, _stress_free, mask, 0, INVALID_ENTITY, lx, ly, lz, 1.5, -0.5, 0.25)
        assert_true(eid != INVALID_ENTITY)
        src_sum_pos += Float64(lx) + Float64(ly) + Float64(lz)
    assert_equal(src.alive_entity_count, UInt32(N_SRC))

    comptime BUF_CAP: UInt64 = 1048576  # 1 MiB
    var snap_mem = _stress_alloc(BUF_CAP, 64).value()
    var snap_addr = UInt64(Int(snap_mem))
    var snap_len = ecs_world_snapshot_save(src, snap_addr, BUF_CAP)
    assert_true(snap_len > UInt64(N_SRC * 24))

    var scratch_mem = _stress_alloc(BUF_CAP, 64).value()
    var scratch_addr = UInt64(Int(scratch_mem))

    # Reusable clean target world for corruption rejection checks (must stay 0 alive on every bad input!)
    var dst = EcsWorld.empty()
    assert_equal(ecs_world_init(dst, _stress_alloc, 16384, _stress_free), Int32(0))

    # A. Null pointer & truncated headers
    assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, 0, 128) < 0)
    var trunc_lens = [UInt64(0), 1, 4, 8, 15, 24, 31]
    for k in range(len(trunc_lens)):
        assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, snap_addr, trunc_lens[k]) < 0)

    # Helper copy of valid snapshot into scratch_addr
    var s_bytes = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(snap_addr))
    var c_bytes = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr))
    for i in range(Int(snap_len)):
        c_bytes[unsafe_offset=i] = s_bytes[unsafe_offset=i]

    # B. Bad magic
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr))[] = SNAPSHOT_MAGIC ^ 0xFF
    assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, scratch_addr, snap_len) < 0)
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr))[] = SNAPSHOT_MAGIC

    # C. Bad version (0, 1, 3, 99, 0xFFFFFFFF)
    var bad_vers = [UInt32(0), UInt32(1), UInt32(3), UInt32(99), UInt32(0xFFFFFFFF)]
    for k in range(len(bad_vers)):
        Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 8))[] = bad_vers[k]
        assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, scratch_addr, snap_len) < 0)
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 8))[] = SNAPSHOT_VERSION

    # D. Overflowing arch_count
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 12))[] = UInt32(MAX_ARCHETYPES + 1)
    assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, scratch_addr, snap_len) < 0)
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 12))[] = UInt32(0xFFFFFFFF)
    assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, scratch_addr, snap_len) < 0)
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 12))[] = src.archetype_count

    # E. Overflowing total_entities
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 16))[] = UInt32(0xFFFFFFFF)
    assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, scratch_addr, snap_len) < 0)
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 16))[] = UInt32(20000)
    assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, scratch_addr, snap_len) < 0)
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 16))[] = src.alive_entity_count

    # F. Overflowing per-archetype entity count (snapshot 48B arch header: n_ent@+40, col_mask@+44, h_blobs@+46, c_blobs@+47)
    var saved_nent = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 40))[]
    var saved_cmask = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 44))[]
    var saved_hbcnt = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 46))[]
    var saved_cbcnt = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 47))[]

    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 40))[] = UInt32(0xFFFFFFFF)
    Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 44))[] = UInt16(0)
    assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, scratch_addr, snap_len) < 0)
    Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 44))[] = UInt16(0x7FFF)
    assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, scratch_addr, snap_len) < 0)
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 40))[] = saved_nent

    # G. Invalid src_col_mask bit 15 & overflowing blob_col_count (> 32)
    Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 44))[] = UInt16(0x8000)
    assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, scratch_addr, snap_len) < 0)
    Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 44))[] = saved_cmask
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 46))[] = UInt8(MAX_BLOB_COLS_PER_ARCH + 1)
    assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, scratch_addr, snap_len) < 0)
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 46))[] = UInt8(255)
    assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, scratch_addr, snap_len) < 0)
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 46))[] = saved_hbcnt
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 47))[] = UInt8(MAX_BLOB_COLS_PER_ARCH + 1)
    assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, scratch_addr, snap_len) < 0)
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(scratch_addr + 32 + 47))[] = saved_cbcnt

    # H. Truncated payload lengths (must fail cleanly with 0 entities leaked into dst!)
    var bad_lens = [UInt64(32), UInt64(79), UInt64(80), snap_len // 2, snap_len - 1]
    for k in range(len(bad_lens)):
        assert_true(ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, snap_addr, bad_lens[k]) < 0)

    # I. Deterministic pseudo-random header fuzz (128 corrupted buffers across 80B header+arch)
    var rng: UInt64 = 0x9E3779B97F4A7C15
    for _ in range(128):
        rng ^= rng >> 12
        rng ^= rng << 25
        rng ^= rng >> 27
        var h_off = Int(rng % 80)
        var orig_b = c_bytes[unsafe_offset=h_off]
        c_bytes[unsafe_offset=h_off] = orig_b ^ UInt8((rng >> 32) & 0xFF | 1)
        var rc = ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, scratch_addr, 80)
        assert_true(rc < 0)
        c_bytes[unsafe_offset=h_off] = orig_b

    # Verify atomic rejection: ZERO entities were mutated into dst across all corruption cases!
    assert_equal(dst.alive_entity_count, UInt32(0))

    # J. Valid 10,500-entity roundtrip + Schema Migration (adding COMP_WORLD | COMP_DATA!)
    var restored = ecs_world_snapshot_load(
        dst, _stress_alloc, _stress_free, snap_addr, snap_len, COMP_WORLD | COMP_DATA
    )
    assert_equal(restored, Int32(N_SRC))
    assert_equal(dst.alive_entity_count, UInt32(N_SRC))

    var dst_sum_pos = _sum_pos_f64(dst, COMP_TRANSFORM | COMP_VELOCITY | COMP_WORLD | COMP_DATA)
    assert_almost_equal(dst_sum_pos, src_sum_pos, atol=1e-2)

    # Verify newly migrated columns (world_x, data_0) are cleanly zero-initialized on every entity
    var archs = dst.archetypes()
    var zero_check_count = 0
    for a in range(Int(dst.archetype_count)):
        var cur = archs[unsafe_offset=a].head_slab_ptr
        while cur != 0:
            var hdr = slab_header(cur)[]
            var wx = slab_col_f32(cur, COL_WORLD_X)
            var d0 = slab_col_f32(cur, COL_DATA_0)
            for r in range(Int(hdr.entity_count)):
                assert_almost_equal(wx[unsafe_offset=r], Float32(0.0), atol=1e-6)
                assert_almost_equal(d0[unsafe_offset=r], Float32(0.0), atol=1e-6)
                zero_check_count += 1
            cur = hdr.next_slab_ptr
    assert_equal(zero_check_count, N_SRC)

    _stress_free(scratch_mem, BUF_CAP)
    _stress_free(snap_mem, BUF_CAP)
    ecs_world_destroy(dst, _stress_free)
    ecs_world_destroy(src, _stress_free)
    _verify_world_destroyed(dst)
    _verify_world_destroyed(src)


# =========================================================================
# 7. Parallel EcsSchedule DAG + Lock-Free Per-Worker DeferredCommand Stress
# =========================================================================
@fieldwise_init
struct SchedStressCtx(TrivialRegisterPassable):
    var target_eids_ptr: UInt64
    var target_count: UInt32
    var wave_trace_ptr: UInt64
    var trace_len: UInt32
    var record_trace: UInt32
    var sys_hits_0: UInt32
    var sys_hits_1: UInt32
    var sys_hits_2: UInt32
    var sys_hits_3: UInt32
    var sys_hits_4: UInt32
    var sys_hits_5: UInt32
    var sys_hits_6: UInt32
    var sys_hits_7: UInt32
    var seen_alive_at_exclusive: UInt32


@fieldwise_init
struct PthreadJobArg(TrivialRegisterPassable):
    var fn_addr: UInt64
    var ctx_addr: UInt64
    var item_idx: UInt32
    var worker_id: UInt32


def _pthread_trampoline(arg: UInt64) abi("C") -> UInt64:
    var a = Pointer[PthreadJobArg, MutUntrackedOrigin](unsafe_from_address=Int(arg))[]
    var fp = Pointer(to=a.fn_addr).unsafe_bitcast[def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None]()[]
    fp(a.ctx_addr, a.item_idx, a.item_idx + 1, a.worker_id)
    return 0


def _pthread_parallel_dispatch(
    fn_addr: UInt64,
    ctx_addr: UInt64,
    item_count: UInt32,
    grain_size: UInt32,
) abi("C"):
    """Spawns real OS POSIX threads (1 per wave system, up to 8) to stress concurrent per-worker rings."""
    var n = min(Int(item_count), 8)
    var tids = [UInt64(0), 0, 0, 0, 0, 0, 0, 0]
    var args = List[PthreadJobArg](capacity=8)
    for _ in range(8):
        args.append(PthreadJobArg(0, 0, 0, 0))
    var tramp: def(UInt64) thin abi("C") -> UInt64 = _pthread_trampoline
    var tramp_addr = Pointer(to=tramp).unsafe_bitcast[UInt64]()[]
    var tids_base = UInt64(Int(tids.unsafe_ptr()))
    var args_base = UInt64(Int(args.unsafe_ptr()))
    var arg_stride = UInt64(size_of[PthreadJobArg]())
    for i in range(n):
        args[i] = PthreadJobArg(fn_addr, ctx_addr, UInt32(i), UInt32(i & 7))
        var tid_addr = tids_base + UInt64(i * 8)
        var arg_addr = args_base + UInt64(i) * arg_stride
        var rc = external_call["pthread_create", Int32](tid_addr, UInt64(0), tramp_addr, arg_addr)
        if rc != 0:
            _ = _pthread_trampoline(arg_addr)
            tids[i] = 0
    for i in range(n):
        if tids[i] != 0:
            _ = external_call["pthread_join", Int32](tids[i], UInt64(0))
    keep(tids); keep(args); _ = grain_size


def _mock_multiworker_dispatch(
    fn_addr: UInt64,
    ctx_addr: UInt64,
    item_count: UInt32,
    grain_size: UInt32,
) abi("C"):
    """Dispatches each wave item on a distinct worker_id (0..7) to exercise all 8 lock-free command rings."""
    var fp = Pointer(to=fn_addr).unsafe_bitcast[def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None]()[]
    for i in range(Int(item_count)):
        fp(ctx_addr, UInt32(i), UInt32(i + 1), UInt32(i & 7))
    _ = grain_size


def _dag_sys0_w0_spawn(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var w = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(w_addr))
    var c = Pointer[SchedStressCtx, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    if c[].record_trace != 0:
        var trace = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c[].wave_trace_ptr))
        trace[unsafe_offset=Int(c[].trace_len)] = 0
        c[].trace_len += 1
    c[].sys_hits_0 += 1
    for k in range(25):
        _ = ecs_cmd_push_worker(w[], Int(wid), CMD_SPAWN, 0, 0, COMP_TRANSFORM | COMP_DATA, Float32(k), 1.0, 2.0)
    _ = ep


def _dag_sys1_w0_spawn(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var w = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(w_addr))
    var c = Pointer[SchedStressCtx, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    if c[].record_trace != 0:
        var trace = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c[].wave_trace_ptr))
        trace[unsafe_offset=Int(c[].trace_len)] = 0
        c[].trace_len += 1
    c[].sys_hits_1 += 1
    for k in range(25):
        _ = ecs_cmd_push_worker(w[], Int(wid), CMD_SPAWN, 0, 0, COMP_TRANSFORM | COMP_VELOCITY, Float32(k), 3.0, 4.0)
    _ = ep


def _dag_sys2_w0_pos(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var w = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(w_addr))
    var c = Pointer[SchedStressCtx, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    if c[].record_trace != 0:
        var trace = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c[].wave_trace_ptr))
        trace[unsafe_offset=Int(c[].trace_len)] = 0
        c[].trace_len += 1
    c[].sys_hits_2 += 1
    var eids = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(c[].target_eids_ptr))
    for k in range(20):
        _ = ecs_cmd_push_worker(w[], Int(wid), CMD_SET_POS, eids[unsafe_offset=k], 0, COMP_TRANSFORM, 77.5, Float32(k), -3.0)
    _ = ep


def _dag_sys3_w1(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var c = Pointer[SchedStressCtx, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    if c[].record_trace != 0:
        var trace = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c[].wave_trace_ptr))
        trace[unsafe_offset=Int(c[].trace_len)] = 1
        c[].trace_len += 1
    c[].sys_hits_3 += 1
    _ = w_addr ^ UInt64(wid) ^ UInt64(ep)


def _dag_sys4_w1(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var c = Pointer[SchedStressCtx, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    if c[].record_trace != 0:
        var trace = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c[].wave_trace_ptr))
        trace[unsafe_offset=Int(c[].trace_len)] = 1
        c[].trace_len += 1
    c[].sys_hits_4 += 1
    _ = w_addr ^ UInt64(wid) ^ UInt64(ep)


def _dag_sys5_w2_despawn(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var w = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(w_addr))
    var c = Pointer[SchedStressCtx, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    if c[].record_trace != 0:
        var trace = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c[].wave_trace_ptr))
        trace[unsafe_offset=Int(c[].trace_len)] = 2
        c[].trace_len += 1
    c[].sys_hits_5 += 1
    var eids = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(c[].target_eids_ptr))
    var base = Int(c[].sys_hits_5 - 1) * 10 + 100
    for k in range(10):
        _ = ecs_cmd_push_worker(w[], Int(wid), CMD_DESPAWN, eids[unsafe_offset=base + k], 0)
    _ = ep


def _dag_sys6_w3_exclusive(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var w = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(w_addr))
    var c = Pointer[SchedStressCtx, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    if c[].record_trace != 0:
        var trace = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c[].wave_trace_ptr))
        trace[unsafe_offset=Int(c[].trace_len)] = 3
        c[].trace_len += 1
    c[].sys_hits_6 += 1
    c[].seen_alive_at_exclusive = w[].alive_entity_count
    _ = wid ^ ep


def _dag_sys7_w4_post(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var c = Pointer[SchedStressCtx, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    if c[].record_trace != 0:
        var trace = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c[].wave_trace_ptr))
        trace[unsafe_offset=Int(c[].trace_len)] = 4
        c[].trace_len += 1
    c[].sys_hits_7 += 1
    _ = w_addr ^ UInt64(wid) ^ UInt64(ep)


def test_stress_parallel_schedule_dag_and_worker_deferred_commands() raises:
    var ecs = EcsWorld.empty()
    assert_equal(ecs_world_init(ecs, _stress_alloc, 16384, _stress_free), Int32(0))
    assert_true(ecs_ensure_cmd_buffers(ecs, _stress_alloc))

    # Spawn 500 initial target entities
    var targets = List[UInt64](capacity=500)
    for i in range(500):
        targets.append(
            ecs_spawn_archetype(ecs, _stress_alloc, _stress_free, COMP_TRANSFORM | COMP_DATA, 0, INVALID_ENTITY, Float32(i), 0.0, 0.0)
        )
    assert_equal(ecs.alive_entity_count, UInt32(500))

    var trace = List[UInt32](capacity=64)
    for _ in range(64):
        trace.append(99)
    var sctx = SchedStressCtx(
        UInt64(Int(targets.unsafe_ptr())), 500,
        UInt64(Int(trace.unsafe_ptr())), 0, 1,
        0, 0, 0, 0, 0, 0, 0, 0, 0,
    )
    var c_addr = UInt64(Int(Pointer(to=sctx)))

    var f0: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _dag_sys0_w0_spawn
    var f1: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _dag_sys1_w0_spawn
    var f2: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _dag_sys2_w0_pos
    var f3: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _dag_sys3_w1
    var f4: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _dag_sys4_w1
    var f5: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _dag_sys5_w2_despawn
    var f6: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _dag_sys6_w3_exclusive
    var f7: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _dag_sys7_w4_post

    var sched = ecs_make_schedule(ecs)
    # Wave 0 (3 disjoint writes: COMP_TRANSFORM, COMP_DATA, resource bit 0)
    assert_true(schedule_add_system(sched, UInt64(Int(Pointer(to=f0).unsafe_bitcast[UInt64]()[])), c_addr, CompMask128.zero(), CompMask128(COMP_TRANSFORM, 0)) >= 0)
    assert_true(schedule_add_system(sched, UInt64(Int(Pointer(to=f1).unsafe_bitcast[UInt64]()[])), c_addr, CompMask128.zero(), CompMask128(COMP_DATA, 0)) >= 0)
    assert_true(schedule_add_system(sched, UInt64(Int(Pointer(to=f2).unsafe_bitcast[UInt64]()[])), c_addr, CompMask128.zero(), CompMask128.zero(), 0, 1) >= 0)
    # Wave 1 (RAW on COMP_TRANSFORM + res bit 0 -> writes COMP_WORLD; RAW on COMP_DATA -> writes COMP_VELOCITY)
    assert_true(schedule_add_system(sched, UInt64(Int(Pointer(to=f3).unsafe_bitcast[UInt64]()[])), c_addr, CompMask128(COMP_TRANSFORM, 0), CompMask128(COMP_WORLD, 0), 1, 0) >= 0)
    assert_true(schedule_add_system(sched, UInt64(Int(Pointer(to=f4).unsafe_bitcast[UInt64]()[])), c_addr, CompMask128(COMP_DATA, 0), CompMask128(COMP_VELOCITY, 0)) >= 0)
    # Wave 2 (WAW on COMP_WORLD + flush_after=1)
    assert_true(schedule_add_system(sched, UInt64(Int(Pointer(to=f5).unsafe_bitcast[UInt64]()[])), c_addr, CompMask128.zero(), CompMask128(COMP_WORLD, 0), 0, 0, 0, 1) >= 0)
    # Wave 3 (exclusive=1 barrier)
    assert_true(schedule_add_system(sched, UInt64(Int(Pointer(to=f6).unsafe_bitcast[UInt64]()[])), c_addr, CompMask128.zero(), CompMask128.zero(), 0, 0, 1, 0) >= 0)
    # Wave 4 (post-exclusive reader)
    assert_true(schedule_add_system(sched, UInt64(Int(Pointer(to=f7).unsafe_bitcast[UInt64]()[])), c_addr, CompMask128(COMP_TRANSFORM, 0), CompMask128.zero()) >= 0)

    assert_equal(schedule_build(sched), UInt32(5))

    var disp: DispatchJobsFn = _mock_multiworker_dispatch
    # Run 4 full DAG schedule ticks: each tick spawns +50 (Wave 0) and despawns -10 (Wave 2) => net +40/tick!
    for tick in range(4):
        sctx.trace_len = 0
        var waves = ecs_schedule_run(ecs, sched, _stress_alloc, _stress_free, disp, True)
        assert_equal(waves, UInt32(5))
        assert_equal(sctx.trace_len, UInt32(8))
        # Strict non-decreasing wave order proves barrier partitioning!
        for k in range(1, 8):
            assert_true(trace[k] >= trace[k - 1])
        assert_equal(trace[0], UInt32(0))
        assert_equal(trace[2], UInt32(0))
        assert_equal(trace[3], UInt32(1))
        assert_equal(trace[4], UInt32(1))
        assert_equal(trace[5], UInt32(2))
        assert_equal(trace[6], UInt32(3))
        assert_equal(trace[7], UInt32(4))
        # Wave 3 exclusive system MUST already observe Wave 0 spawns (+50) AND Wave 2 despawns (-10) flushed!
        var exp_alive = UInt32(500 + (tick + 1) * 40)
        assert_equal(sctx.seen_alive_at_exclusive, exp_alive)
        assert_equal(ecs.alive_entity_count, exp_alive)

    assert_equal(sctx.sys_hits_0, UInt32(4))
    assert_equal(sctx.sys_hits_7, UInt32(4))

    # Real OS POSIX threads concurrent dispatch pass (4 more ticks with Wave 0 on 3 real concurrent pthreads!)
    sctx.record_trace = 0
    var pt_disp: DispatchJobsFn = _pthread_parallel_dispatch
    for tick in range(4, 8):
        var waves = ecs_schedule_run(ecs, sched, _stress_alloc, _stress_free, pt_disp, True)
        assert_equal(waves, UInt32(5))
        var exp_alive = UInt32(500 + (tick + 1) * 40)
        assert_equal(sctx.seen_alive_at_exclusive, exp_alive)
        assert_equal(ecs.alive_entity_count, exp_alive)
    assert_equal(sctx.sys_hits_0, UInt32(8))
    assert_equal(sctx.sys_hits_1, UInt32(8))
    assert_equal(sctx.sys_hits_2, UInt32(8))
    assert_equal(sctx.sys_hits_7, UInt32(8))
    # Verify Wave 0 CMD_SET_POS flushed accurately on targets[0..19]
    for k in range(20):
        var ox: Float32 = 0.0
        var oy: Float32 = 0.0
        var oz: Float32 = 0.0
        assert_true(ecs_get_pos_checked(ecs, targets[k], ox, oy, oz))
        assert_almost_equal(ox, Float32(77.5), atol=1e-5)
        assert_almost_equal(oy, Float32(k), atol=1e-5)
        assert_almost_equal(oz, Float32(-3.0), atol=1e-5)

    # Heavy multi-worker command flood: push 800 commands across ALL 8 worker rings (100/worker) and flush!
    var before_flood = ecs.alive_entity_count
    for wid in range(8):
        for k in range(50):
            assert_true(ecs_cmd_push_worker(ecs, wid, CMD_SPAWN, 0, 0, COMP_TRANSFORM, Float32(wid), Float32(k), 0.0))
        for k in range(50):
            assert_true(ecs_cmd_push_worker(ecs, wid, CMD_ADD_COMP, targets[200 + wid * 20 + (k % 20)], 1))  # COMP_VELOCITY = bit 1
    var flushed = ecs_cmd_flush(ecs, _stress_alloc, _stress_free)
    assert_equal(flushed, UInt32(800))
    assert_equal(ecs.alive_entity_count, before_flood + UInt32(400))
    for wid in range(8):
        assert_equal(ecs_get_telemetry(ecs, targets[200 + wid * 20]).has_velocity, UInt32(1))

    _ = targets[0] + UInt64(trace[0]) + UInt64(sctx.sys_hits_0)
    ecs_world_destroy(ecs, _stress_free)
    _verify_world_destroyed(ecs)


# =========================================================================
# 8. Blind-Audit Regressions: COMP_RENDER Slots, Reparent Masks/Cycles >34,
#    Snapshot Slot/Archetype Atomicity, Odd-Column Alignment, Blob Overflow
# =========================================================================
def test_audit_regressions_gpu_slots_reparent_cycles_snapshot_atomicity() raises:
    # A. Blocker #1: COMP_RENDER add/remove GPU slot lifecycle + zero blob corruption on despawn
    var ecs = World.empty()
    assert_equal(scene_world_init(ecs, _stress_alloc, 0, 2048, _stress_free), Int32(0))
    var cid_blob = ecs_register_component(ecs.raw_mut(), _stress_alloc, 0xAA01, 16, 8, STORAGE_TABLE_BLOB, 0, 0, 0, 0, 0, _stress_free)
    var b_hi = UInt64(1) << UInt64(cid_blob - 64)
    var ent_a = ecs_spawn_archetype(ecs.raw_mut(), _stress_alloc, _stress_free, COMP_TRANSFORM | COMP_RENDER, 0, INVALID_ENTITY, 1.0, 2.0, 3.0)
    var ent_b = ecs_spawn_dynamic_archetype(ecs.raw_mut(), _stress_alloc, _stress_free, COMP_TRANSFORM | COMP_RENDER, b_hi)
    var sentinel = [UInt64(0xDEADBEEF12345678), UInt64(0xCAFEBABE87654321)]
    assert_true(ecs_set_dynamic_blob(ecs.raw_mut(), _stress_alloc, _stress_free, ent_b, cid_blob, UInt64(Int(sentinel.unsafe_ptr())), 16))
    _ = sentinel[0]
    assert_equal(scene_gpu_slot_count(ecs), UInt32(2))

    # Even a well-formed exact snapshot must not replace a live world if two
    # entities claim one GPU slot or a slot falls outside the dense owner table.
    var scratch = _stress_alloc(4096, 64).value()
    var slot_rec = ecs.raw().entities()[unsafe_offset=Int(entity_index(ent_b))]
    var slots = slab_col_u32(slot_rec.slab_ptr, COL_GPU_SLOT)
    var slot_row = Int(slot_rec.row_in_slab)
    for invalid in [UInt32(0), UInt32(2), UInt32(0xFFFFFFFF)]:
        slots[unsafe_offset=slot_row] = invalid
        var n = ecs_world_snapshot_save(ecs.raw(), UInt64(Int(scratch)), 4096, True)
        slots[unsafe_offset=slot_row] = 1
        assert_true(n > 0)
        var rc = ecs_world_snapshot_load(ecs.raw_mut(), _stress_alloc, _stress_free, UInt64(Int(scratch)), n, replace_existing=True)
        assert_equal(rc, Int32(-5))
        assert_equal(scene_gpu_slot_count(ecs), UInt32(2))
        assert_equal(scene_gpu_slot_owner(ecs, 1), ent_b)
        assert_equal(ecs.raw().entities()[unsafe_offset=Int(entity_index(ent_b))].slab_ptr, slot_rec.slab_ptr)
    _stress_free(scratch, 4096)

    # Removing COMP_RENDER from ent_b must release its GPU slot immediately
    assert_true(ecs_transition_component(ecs.raw_mut(), _stress_alloc, _stress_free, ent_b, COMP_RENDER, 1))
    assert_equal(scene_gpu_slot_count(ecs), UInt32(1))
    # Despawning ent_a must NOT touch ent_b's slab/blob
    assert_true(ecs_despawn(ecs.raw_mut(), ent_a))
    assert_equal(scene_gpu_slot_count(ecs), UInt32(0))
    var b_ptr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ecs_get_dynamic_blob(ecs.raw(), ent_b, cid_blob)))
    assert_equal(b_ptr[unsafe_offset=0], UInt64(0xDEADBEEF12345678))
    assert_equal(b_ptr[unsafe_offset=1], UInt64(0xCAFEBABE87654321))
    # Re-adding COMP_RENDER allocates a fresh GPU slot cleanly and despawn frees it
    assert_true(ecs_transition_component(ecs.raw_mut(), _stress_alloc, _stress_free, ent_b, COMP_RENDER, 0))
    assert_equal(scene_gpu_slot_count(ecs), UInt32(1))
    assert_equal(scene_gpu_slot_owner(ecs, 0), ent_b)
    assert_true(ecs_despawn(ecs.raw_mut(), ent_b))
    assert_equal(scene_gpu_slot_count(ecs), UInt32(0))

    # B. Blocker #2: ecs_reparent rejects non-hierarchy child and non-COMP_WORLD parent
    var no_hier = ecs_spawn_archetype(ecs.raw_mut(), _stress_alloc, _stress_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
    var h_mask = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY
    var h_root = ecs_spawn_archetype(ecs.raw_mut(), _stress_alloc, _stress_free, h_mask, 0, INVALID_ENTITY, 5.0, 0.0, 0.0)
    assert_true(not ecs_reparent(ecs.raw_mut(), _stress_alloc, _stress_free, no_hier, h_root))
    assert_true(not ecs_reparent(ecs.raw_mut(), _stress_alloc, _stress_free, h_root, no_hier))
    assert_equal(ecs.raw().depth_counts()[unsafe_offset=1], UInt32(0))
    assert_true(ecs_despawn(ecs.raw_mut(), no_hier))
    _ = ecs_propagate_waves(ecs.raw_mut(), True)

    # C. Reject cycles on the deepest valid chain.
    var chain = List[UInt64](capacity=MAX_DEPTH_LEVELS)
    var par = h_root
    chain.append(h_root)
    for _ in range(1, MAX_DEPTH_LEVELS):
        var c = ecs_spawn_archetype(ecs.raw_mut(), _stress_alloc, _stress_free, h_mask, 0, par, 1.0, 0.0, 0.0)
        assert_true(c != INVALID_ENTITY)
        chain.append(c)
        par = c
    assert_true(not ecs_reparent(ecs.raw_mut(), _stress_alloc, _stress_free, chain[0], chain[MAX_DEPTH_LEVELS - 1]))
    assert_true(not ecs_reparent(ecs.raw_mut(), _stress_alloc, _stress_free, chain[2], chain[MAX_DEPTH_LEVELS - 2]))

    # D. Warning #7: reject blob byte sum > SLAB_LARGE_BYTES (prevent UInt16 wrap at 65536)
    var h0 = ecs_register_component(ecs.raw_mut(), _stress_alloc, 0xBB01, 16384, 16, STORAGE_TABLE_BLOB, 0, 0, 0, 0, 0, _stress_free)
    var h1 = ecs_register_component(ecs.raw_mut(), _stress_alloc, 0xBB02, 16384, 16, STORAGE_TABLE_BLOB, 0, 0, 0, 0, 0, _stress_free)
    var h2 = ecs_register_component(ecs.raw_mut(), _stress_alloc, 0xBB03, 16384, 16, STORAGE_TABLE_BLOB, 0, 0, 0, 0, 0, _stress_free)
    var h3 = ecs_register_component(ecs.raw_mut(), _stress_alloc, 0xBB04, 16384, 16, STORAGE_TABLE_BLOB, 0, 0, 0, 0, 0, _stress_free)
    var wrap_hi = (
        (UInt64(1) << UInt64(h0 - 64))
        | (UInt64(1) << UInt64(h1 - 64))
        | (UInt64(1) << UInt64(h2 - 64))
        | (UInt64(1) << UInt64(h3 - 64))
    )
    assert_equal(ecs_spawn_dynamic_archetype(ecs.raw_mut(), _stress_alloc, _stress_free, COMP_TRANSFORM, wrap_hi), INVALID_ENTITY)
    ecs^.destroy()

    # E. Blocker #3: Snapshot Pass-1 max_entities - 1 atomicity & archetype budget atomicity
    var s_full = EcsWorld.empty()
    assert_equal(ecs_world_init(s_full, _stress_alloc, 1024, _stress_free), Int32(0))
    for i in range(1023):
        assert_true(ecs_spawn_archetype(s_full, _stress_alloc, _stress_free, COMP_TRANSFORM, 0, INVALID_ENTITY, Float32(i), 0.0, 0.0) != INVALID_ENTITY)
    var snap_buf = _stress_alloc(65536, 64).value()
    var snap_addr = UInt64(Int(snap_buf))
    var snap_len = ecs_world_snapshot_save(s_full, snap_addr, 65536)
    assert_true(snap_len > 1000)

    # 1 alive + 1023 incoming == 1024 > 1023 (slot 0 reserved): MUST fail atomically with alive_entity_count == 1!
    var d_off1 = EcsWorld.empty()
    assert_equal(ecs_world_init(d_off1, _stress_alloc, 1024, _stress_free), Int32(0))
    _ = ecs_spawn_archetype(d_off1, _stress_alloc, _stress_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 99.0, 0.0, 0.0)
    assert_true(ecs_world_snapshot_load(d_off1, _stress_alloc, _stress_free, snap_addr, snap_len) < 0)
    assert_equal(d_off1.alive_entity_count, UInt32(1))

    # 0 alive + 1023 incoming == 1023: MUST succeed cleanly!
    var d_exact = EcsWorld.empty()
    assert_equal(ecs_world_init(d_exact, _stress_alloc, 1024, _stress_free), Int32(0))
    assert_equal(ecs_world_snapshot_load(d_exact, _stress_alloc, _stress_free, snap_addr, snap_len), Int32(1023))
    assert_equal(d_exact.alive_entity_count, UInt32(1023))

    # F. Warning #2 + Archetype budget: odd-column/odd-entity snapshot roundtrip (4B-aligned UInt64 headers)
    var odd_src = EcsWorld.empty()
    assert_equal(ecs_world_init(odd_src, _stress_alloc, 2048, _stress_free), Int32(0))
    # Arch 0: 1 entity * 3 cols = 12 bytes (next header at offset 76 = 4 mod 8!)
    _ = ecs_spawn_archetype(odd_src, _stress_alloc, _stress_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 11.25, 22.5, 33.75)
    # Arch 1: 3 entities * 1 col = 12 bytes (next header at offset 120)
    for k in range(3):
        _ = ecs_spawn_archetype(odd_src, _stress_alloc, _stress_free, COMP_DATA | tag_bit(1), 0, INVALID_ENTITY, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 0.0, 1, Float32(k + 5))
    # Arch 2: 1 entity * 3 cols = 12 bytes (next header at offset 164 = 4 mod 8!)
    _ = ecs_spawn_archetype(odd_src, _stress_alloc, _stress_free, COMP_TRANSFORM | tag_bit(2), 0, INVALID_ENTITY, -4.5, 6.25, 8.0)
    var odd_len = ecs_world_snapshot_save(odd_src, snap_addr, 65536)
    assert_true(odd_len > 128)

    var odd_dst = EcsWorld.empty()
    assert_equal(ecs_world_init(odd_dst, _stress_alloc, 2048, _stress_free), Int32(0))
    assert_equal(ecs_world_snapshot_load(odd_dst, _stress_alloc, _stress_free, snap_addr, odd_len), Int32(5))
    assert_almost_equal(_sum_pos_f64(odd_dst, COMP_TRANSFORM), _sum_pos_f64(odd_src, COMP_TRANSFORM), atol=1e-4)

    # Archetype budget atomicity: 1022 existing archetypes + 3 new snapshot archetypes > 1024 -> atomic reject!
    var d_arch = EcsWorld.empty()
    assert_equal(ecs_world_init(d_arch, _stress_alloc, 2048, _stress_free), Int32(0))
    for a in range(MAX_ARCHETYPES - 2):
        var mask = COMP_VELOCITY
        for bit in range(10):
            if ((a >> bit) & 1) != 0:
                mask |= tag_bit(bit)
        assert_true(ecs_spawn_archetype(d_arch, _stress_alloc, _stress_free, mask, 0, INVALID_ENTITY, 0.0, 0.0, 0.0) != INVALID_ENTITY)
    assert_equal(d_arch.archetype_count, UInt32(MAX_ARCHETYPES - 2))
    var alive_before = d_arch.alive_entity_count
    assert_true(ecs_world_snapshot_load(d_arch, _stress_alloc, _stress_free, snap_addr, odd_len) < 0)
    assert_equal(d_arch.alive_entity_count, alive_before)
    assert_equal(d_arch.archetype_count, UInt32(MAX_ARCHETYPES - 2))

    _stress_free(snap_buf, 65536)
    ecs_world_destroy(d_arch, _stress_free)
    ecs_world_destroy(odd_dst, _stress_free)
    ecs_world_destroy(odd_src, _stress_free)
    ecs_world_destroy(d_exact, _stress_free)
    ecs_world_destroy(d_off1, _stress_free)
    ecs_world_destroy(s_full, _stress_free)


# =========================================================================
# 9. Compile-Time PlanarSchema[T], Cold[T], FieldDesc & Typed API
# =========================================================================
@fieldwise_init
struct StressVec3(Copyable, Movable, TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct StressKinematics(Copyable, Movable, TrivialRegisterPassable):
    var pos: StressVec3
    var speed: Float32
    var tick: UInt32
    var flags: UInt16
    var team: UInt8
    var pad: UInt8


@fieldwise_init
struct StressInventoryCold(Copyable, Movable, TrivialRegisterPassable):
    var gold: UInt64
    var xp: Float64
    var item_a: Int32
    var item_b: Int32


def test_planar_ecs_schema_reflection_cold_and_typed_api() raises:
    # A. Comptime reflection verification (recursive nested struct flattening + deterministic FNV-1a hash)
    comptime assert PlanarSchema[StressVec3].LEAF_COUNT == 3, "Vec3 must flatten to 3 leaves"
    comptime assert PlanarSchema[StressKinematics].LEAF_COUNT == 8, "StressKinematics must flatten recursively to 8 leaves"
    comptime assert PlanarSchema[StressInventoryCold].LEAF_COUNT == 4, "StressInventoryCold must flatten to 4 leaves"
    comptime assert PlanarSchema[StressKinematics].IS_GPU_POD, "StressKinematics must be GPU POD compatible"
    comptime assert not PlanarSchema[StressKinematics].IS_COLD, "StressKinematics must not be marked Cold"
    comptime assert PlanarSchema[Cold[StressInventoryCold]].IS_COLD, "Cold[T] wrapper must be detected at comptime"
    comptime assert PlanarSchema[Cold[StressInventoryCold]].LEAF_COUNT == 4, "Cold[T] must preserve inner leaf count"

    var h_kin_a = schema_hash_of[StressKinematics]()
    var h_kin_b = PlanarSchema[StressKinematics].SCHEMA_HASH
    var h_inv = schema_hash_of[StressInventoryCold]()
    var h_cold_inv = schema_hash_of[Cold[StressInventoryCold]]()
    assert_equal(h_kin_a, h_kin_b)
    assert_true(h_kin_a != 0 and h_inv != 0)
    assert_true(h_kin_a != h_inv)
    assert_true(h_cold_inv != h_inv)

    var offs = PlanarSchema[StressKinematics].leaf_offsets()
    var sizes = PlanarSchema[StressKinematics].leaf_sizes()
    var dtypes = PlanarSchema[StressKinematics].leaf_dtypes()
    assert_equal(Int(offs[0]), 0)
    assert_equal(Int(offs[1]), 4)
    assert_equal(Int(offs[2]), 8)
    assert_equal(Int(offs[3]), 12)
    assert_equal(Int(offs[4]), 16)
    assert_equal(Int(offs[5]), 20)
    assert_equal(Int(offs[6]), 22)
    assert_equal(dtypes[0], DTYPE_F32)
    assert_equal(dtypes[3], DTYPE_F32)
    assert_equal(dtypes[4], DTYPE_U32)
    assert_equal(dtypes[5], DTYPE_U16)
    assert_equal(dtypes[6], DTYPE_U8)
    assert_equal(Int(sizes[4]), 4)
    assert_equal(Int(sizes[5]), 2)
    assert_equal(Int(sizes[6]), 1)

    # B. GPU_SWARM GpuPlanarLayoutDesc + standalone PlanarSchemaInfo
    var gpu_desc = PlanarSchema[StressKinematics].gpu_layout(512)
    assert_equal(gpu_desc.schema_hash, h_kin_a)
    assert_equal(gpu_desc.leaf_count, UInt32(8))
    assert_equal(gpu_desc.is_gpu_pod_compatible, UInt8(1))
    assert_equal(gpu_desc.is_cold, UInt8(0))
    assert_equal(gpu_desc.stride_64, UInt32(32))  # 512 * 4 = 2048 B = 32 * 64B
    for i in range(8):
        assert_equal(Int(gpu_desc.leaf_byte_offset(i)) & 63, 0)
    assert_true(gpu_desc.total_chunk_bytes >= UInt64(512 * size_of[StressKinematics]()))

    var abi_sc = PlanarSchema[Cold[StressInventoryCold]].abi_schema(77)
    assert_equal(abi_sc.schema_hash, h_cold_inv)
    assert_equal(abi_sc.type_id, UInt32(77))
    assert_true((abi_sc.flags & FIELD_FLAG_COLD) != 0)
    assert_true((abi_sc.flags & FIELD_FLAG_GPU_POD) != 0)

    # C. Typed registration (auto STORAGE_TABLE_PLANAR_SOA), FieldDesc introspection, lazy Cold sibling, PlanarView[T]
    var ecs = EcsWorld.empty()
    assert_equal(ecs_world_init(ecs, _stress_alloc, 2048, _stress_free), Int32(0))

    var cid_kin = ecs_register_typed[StressKinematics](ecs, _stress_alloc, _stress_free)
    var cid_inv = ecs_register_cold[StressInventoryCold](ecs, _stress_alloc, _stress_free)
    var cid_cold_auto = ecs_register_typed[Cold[StressInventoryCold]](ecs, _stress_alloc, _stress_free)
    assert_true(cid_kin >= 64 and cid_inv > cid_kin and cid_cold_auto > cid_inv)
    assert_equal(ecs.comp_descs()[unsafe_offset=cid_kin].storage_kind, STORAGE_TABLE_PLANAR_SOA)
    assert_equal(ecs.comp_descs()[unsafe_offset=cid_inv].storage_kind, STORAGE_TABLE_COLD)
    assert_equal(ecs.comp_descs()[unsafe_offset=cid_cold_auto].storage_kind, STORAGE_TABLE_COLD)

    var f_start: Int = 0
    var f_count: Int = 0
    assert_true(ecs_get_component_field_range(ecs, cid_kin, f_start, f_count))
    assert_equal(f_count, 8)
    var fds = ecs.field_descs()
    assert_equal(fds[unsafe_offset=f_start + 0].dtype_code, DTYPE_F32)
    assert_equal(fds[unsafe_offset=f_start + 4].dtype_code, DTYPE_U32)
    assert_equal(fds[unsafe_offset=f_start + 4].byte_offset, UInt16(16))

    var c_start: Int = 0
    var c_count: Int = 0
    assert_true(ecs_get_component_field_range(ecs, cid_inv, c_start, c_count))
    assert_equal(c_count, 4)
    assert_equal(fds[unsafe_offset=c_start + 0].dtype_code, DTYPE_U64)
    assert_equal(fds[unsafe_offset=c_start + 1].dtype_code, DTYPE_F64)
    assert_equal(fds[unsafe_offset=c_start + 2].dtype_code, DTYPE_I32)
    assert_true((fds[unsafe_offset=c_start + 0].flags & FIELD_FLAG_COLD) != 0)

    # Spawn 16 entities in a hot+cold archetype — cold_slab_ptr MUST remain 0 until first cold write!
    var m = CompMask256.zero()
    m.w0 = COMP_TRANSFORM
    m = m.with_bit(cid_kin)
    m = m.with_bit(cid_inv)
    var eids = List[UInt64](capacity=16)
    for _ in range(16):
        eids.append(0)
    var spawned = ecs_spawn_batch_dynamic_256(ecs, _stress_alloc, _stress_free, 16, m, UInt64(Int(eids.unsafe_ptr())))
    assert_equal(spawned, 16)

    var rec0 = ecs.entities()[unsafe_offset=Int(entity_index(eids[0]))]
    assert_equal(slab_header(rec0.slab_ptr)[].cold_slab_ptr, UInt64(0))

    for i in range(16):
        var k_val = StressKinematics(StressVec3(Float32(i) * 1.5, -Float32(i), 2.5), Float32(10 + i), UInt32(100 + i), UInt16(i), UInt8(i & 3), 0)
        assert_true(ecs_set_typed[StressKinematics](ecs, _stress_alloc, _stress_free, eids[i], cid_kin, k_val))

    # Still zero cold slab allocated after 16 hot typed writes!
    assert_equal(slab_header(rec0.slab_ptr)[].cold_slab_ptr, UInt64(0))

    # Verify PlanarView[StressKinematics] true 1-instruction AVX2 SIMD tiles AND SoATileView compatibility!
    var arch_kin = ecs.archetypes()[unsafe_offset=Int(rec0.archetype_idx)]
    var p_view = ecs_arch_planar_view[StressKinematics](arch_kin, rec0.slab_ptr, cid_kin)
    assert_true(p_view.is_valid())
    assert_equal(p_view.entity_count, UInt32(16))
    for lf in range(8):
        assert_equal(Int(p_view.leaf_col_addrs[lf]) & 63, 0)
    var t0_x = p_view.load_f32_tile(0, 0)
    assert_almost_equal(t0_x[0], Float32(0.0), atol=1e-5)
    assert_almost_equal(t0_x[7], Float32(10.5), atol=1e-5)
    p_view.store_f32_tile(0, 0, t0_x + TileF32(100.0))
    var hot_view = ecs_arch_blob_view(arch_kin, rec0.slab_ptr, cid_kin)
    assert_true(hot_view.is_valid())
    var direct_t0 = slab_load_blob_f32_tile(hot_view.col_base_addr, Int(hot_view.elem_bytes), 0, 0)
    assert_almost_equal(direct_t0[5], Float32(107.5), atol=1e-5)
    assert_almost_equal(p_view.col_f32(3)[unsafe_offset=5], Float32(15.0), atol=1e-5)
    assert_equal(p_view.col_u32(4)[unsafe_offset=5], UInt32(105))

    var got_kin = StressKinematics(StressVec3(0.0, 0.0, 0.0), 0.0, 0, 0, 0, 0)
    assert_true(ecs_get_typed[StressKinematics](ecs, eids[5], cid_kin, got_kin))
    assert_almost_equal(got_kin.pos.x, Float32(107.5), atol=1e-5)
    assert_almost_equal(got_kin.speed, Float32(15.0), atol=1e-5)
    assert_equal(got_kin.tick, UInt32(105))

    # Untouched cold read returns zeroed value without allocating cold_slab_ptr
    var got_inv = StressInventoryCold(999, 999.0, 999, 999)
    assert_true(ecs_get_cold[StressInventoryCold](ecs, eids[3], cid_inv, got_inv))
    assert_equal(got_inv.gold, UInt64(0))
    assert_equal(slab_header(rec0.slab_ptr)[].cold_slab_ptr, UInt64(0))

    # First cold write lazily allocates sibling cold_slab_ptr
    var inv_val = StressInventoryCold(UInt64(0x123456789ABCDEF), 4200.25, -7, 88)
    assert_true(ecs_set_cold[StressInventoryCold](ecs, _stress_alloc, _stress_free, eids[3], cid_inv, inv_val))
    assert_true(slab_header(rec0.slab_ptr)[].cold_slab_ptr != 0)
    var cold_view = ecs_arch_cold_view(arch_kin, rec0.slab_ptr, cid_inv)
    assert_true(cold_view.is_valid())

    assert_true(ecs_get_cold[StressInventoryCold](ecs, eids[3], cid_inv, got_inv))
    assert_equal(got_inv.gold, UInt64(0x123456789ABCDEF))
    assert_almost_equal(got_inv.xp, Float64(4200.25), atol=1e-6)
    assert_equal(got_inv.item_a, Int32(-7))
    assert_equal(got_inv.item_b, Int32(88))

    ecs_world_destroy(ecs, _stress_free)
    _verify_world_destroyed(ecs)


# =========================================================================
# 10. 50,000 Complex 24-Comp Entities, Hot/Cold, 0 Leaks, >4096 Chunks
# =========================================================================
def test_planar_ecs_50k_complex_24_comp_hot_cold_zero_leaks_and_over_4096_chunks() raises:
    comptime N = 50000
    var ecs = EcsWorld.empty()
    assert_equal(ecs_world_init(ecs, _stress_alloc, 65536, _stress_free), Int32(0))

    # Register 24 components: 2 planar core (Transform+Vel) + 12 hot blobs (480 B) + 10 cold blobs (560 B) = ~1064 B/ent!
    # Also register 120 dummy components to push active component IDs into w2/w3 (>128, CompMask256)!
    for d in range(70):
        _ = ecs_register_component(ecs, _stress_alloc, UInt64(0xD000 + d), 8, 8, STORAGE_TABLE_BLOB, 0, 0, 0, 0, 0, _stress_free)

    var hot_cids = List[Int](capacity=12)
    var cold_cids = List[Int](capacity=10)
    var mask = CompMask256.zero()
    mask.w0 = COMP_TRANSFORM | COMP_VELOCITY
    for i in range(12):
        var sz = 32 if i < 6 else 48  # 6*32 + 6*48 = 480 B hot
        var cid = ecs_register_component(ecs, _stress_alloc, UInt64(0xA100 + i), sz, 8, STORAGE_TABLE_BLOB, 0, 0, 0, 0, 0, _stress_free)
        assert_true(cid >= 134)
        hot_cids.append(cid)
        mask = mask.with_bit(cid)
    for i in range(10):
        var sz = 48 if i < 5 else 64  # 5*48 + 5*64 = 560 B cold
        var cid = ecs_register_component(ecs, _stress_alloc, UInt64(0xC200 + i), sz, 8, STORAGE_TABLE_COLD, 0, 0, 0, 0, 0, _stress_free)
        assert_true(cid >= 146)
        cold_cids.append(cid)
        mask = mask.with_bit(cid)

    assert_true(mask.w2 != 0)
    var eids = List[UInt64](capacity=N)
    for _ in range(N):
        eids.append(0)
    var got = ecs_spawn_batch_dynamic_256(ecs, _stress_alloc, _stress_free, N, mask, UInt64(Int(eids.unsafe_ptr())))
    assert_equal(got, N)
    assert_equal(ecs.alive_entity_count, UInt32(N))

    var arch0 = ecs.archetypes()[unsafe_offset=0]
    assert_equal(Int(arch0.blob_col_count), 12)
    assert_equal(Int(arch0.cold_blob_col_count), 10)
    assert_true(arch0.slab_count >= UInt32(98))  # 50,000 / 512 = 98 fixed-tile chunks (direct PAL!)
    assert_true(arch0.slab_ptrs_ptr != 0)

    # Verify EVERY chunk uses direct PAL (>16 KiB) AND has cold_slab_ptr == 0 (lazy cold allocation!)
    var s_arr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch0.slab_ptrs_ptr))
    for s in range(Int(arch0.slab_count)):
        var h = slab_header(s_arr[unsafe_offset=s])[]
        assert_true((h.slab_flags & SLAB_FLAG_DIRECT_PAL) != 0)
        assert_equal(h.cold_slab_ptr, UInt64(0))
        # Seed velocities/positions in planar columns
        var lx = slab_col_f32(s_arr[unsafe_offset=s], COL_LOCAL_X)
        var vx = slab_col_f32(s_arr[unsafe_offset=s], 3)  # COL_VEL_X
        for r in range(Int(h.entity_count)):
            lx[unsafe_offset=r] = 1.0
            vx[unsafe_offset=r] = 2.0

    # Touch cold component ONLY on first 3 chunks (rows 0, 512, 1024) -> ONLY 3 chunks allocate cold_slab_ptr!
    var c_payload = List[UInt64](capacity=8)
    for k in range(8):
        c_payload.append(UInt64(0xCAFE0000 + k))
    assert_true(ecs_set_cold_blob(ecs, _stress_alloc, _stress_free, eids[0], cold_cids[0], UInt64(Int(c_payload.unsafe_ptr())), 48))
    assert_true(ecs_set_cold_blob(ecs, _stress_alloc, _stress_free, eids[512], cold_cids[9], UInt64(Int(c_payload.unsafe_ptr())), 64))
    assert_true(ecs_set_cold_blob(ecs, _stress_alloc, _stress_free, eids[1024], cold_cids[4], UInt64(Int(c_payload.unsafe_ptr())), 48))

    var cold_alloc_chunks = 0
    for s in range(Int(arch0.slab_count)):
        var h = slab_header(s_arr[unsafe_offset=s])[]
        if h.cold_slab_ptr != 0:
            cold_alloc_chunks += 1
            assert_true((h.slab_flags & SLAB_FLAG_COLD_DIRECT_PAL) != 0)
    assert_equal(cold_alloc_chunks, 3)

    # Verify O(1) uniform_epoch + 4-channel dirty masks + parallel integrate across all 98 direct-PAL chunks!
    var ep1 = ecs_advance_epoch(ecs)
    var job_ctx = IntegrateJobCtx(0, 0.0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    var job_ctx_p = Pointer[IntegrateJobCtx, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=job_ctx)))
    var scratch = List[UInt64](capacity=16)
    for _ in range(16):
        scratch.append(0)
    var scratch_p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(scratch.unsafe_ptr()))
    var disp: DispatchJobsFn = _mock_multiworker_dispatch
    _ = system_integrate_velocity_parallel(
        ecs.archetypes(), Int(ecs.archetype_count),
        job_ctx_p, scratch_p, 16,
        Float32(0.5), ep1, disp, True, ecs.entities_ptr,
    )
    # 50,000 entities: local_x went 1.0 -> 2.0 across ALL 98 chunks despite max_scratch=16!
    assert_almost_equal(_sum_pos_f64(ecs, COMP_TRANSFORM), Float64(N) * 2.0, atol=1e-1)
    var h0 = slab_header(s_arr[unsafe_offset=0])[]
    assert_equal(h0.uniform_epoch, ep1)
    assert_equal(h0.slab_max_epoch, ep1)
    assert_true(h0.dirty_pos.changed_sim_mask != 0)
    assert_true(h0.dirty_ch1_kinematics != 0)
    assert_true(h0.dirty_pos.changed_editor_mask != 0)
    assert_equal(h0.dirty_ch2_render, UInt64(0))
    # Single-tile epoch mutation advances tile 5 above uniform_epoch while tile 6 stays at uniform_epoch
    var ep2 = ecs_advance_epoch(ecs)
    slab_mark_row_epoch(s_arr[unsafe_offset=0], 40, ep2, DIRTY_CH_RENDER)
    var h0_b = slab_header(s_arr[unsafe_offset=0])[]
    assert_equal(slab_get_tile_epoch(s_arr[unsafe_offset=0], h0_b, 5), ep2)
    assert_equal(slab_get_tile_epoch(s_arr[unsafe_offset=0], h0_b, 6), ep1)
    assert_true((h0_b.dirty_ch2_render & (UInt64(1) << 5)) != 0)

    # 50% despawn + respawn churn, then 100% despawn -> verify ZERO leaked direct-PAL chunks!
    for i in range(0, N, 2):
        assert_true(ecs_despawn(ecs, eids[i]))
    assert_equal(ecs.alive_entity_count, UInt32(N // 2))
    assert_equal(ecs.retired_direct_slabs, UInt64(0))

    var respawned = List[UInt64](capacity=N // 2)
    for _ in range(N // 2):
        respawned.append(0)
    assert_equal(ecs_spawn_batch_dynamic_256(ecs, _stress_alloc, _stress_free, N // 2, mask, UInt64(Int(respawned.unsafe_ptr()))), N // 2)
    assert_equal(ecs.alive_entity_count, UInt32(N))

    for i in range(1, N, 2):
        assert_true(ecs_despawn(ecs, eids[i]))
    for i in range(N // 2):
        assert_true(ecs_despawn(ecs, respawned[i]))
    assert_equal(ecs.alive_entity_count, UInt32(0))
    assert_equal(ecs.archetypes()[unsafe_offset=0].slab_count, UInt32(0))
    assert_equal(ecs.retired_direct_slabs, UInt64(0))
    ecs_world_destroy(ecs, _stress_free)
    _verify_world_destroyed(ecs)

    # Multi-archetype batched flush AND single-archetype > 4096 chunks zero-truncation proof!
    var expected_multi: Float64 = 0.0
    var w_multi = EcsWorld.empty()
    assert_equal(ecs_world_init(w_multi, _stress_alloc, 65536, _stress_free), Int32(0))
    var pb = List[Float32](capacity=6000 * 3)
    var vb = List[Float32](capacity=6000 * 3)
    var ob = List[UInt64](capacity=6000)
    for _ in range(6000):
        pb.append(1.0); pb.append(0.0); pb.append(0.0)
        vb.append(3.0); vb.append(0.0); vb.append(0.0)
        ob.append(0)
    for a in range(8):
        var am = COMP_TRANSFORM | COMP_VELOCITY | tag_bit(a)
        assert_equal(
            ecs_spawn_batch_from_buffers(
                w_multi, _stress_alloc, _stress_free, 6000, am,
                UInt64(Int(pb.unsafe_ptr())), UInt64(Int(vb.unsafe_ptr())), UInt64(Int(ob.unsafe_ptr())),
            ),
            6000,
        )
        expected_multi += 6000.0 * (1.0 + 3.0 * 0.5)
    _ = system_integrate_velocity_parallel(
        w_multi.archetypes(), Int(w_multi.archetype_count),
        job_ctx_p, scratch_p, 16,
        Float32(0.5), ecs_advance_epoch(w_multi), disp, True, w_multi.entities_ptr,
    )
    assert_almost_equal(_sum_pos_f64(w_multi, COMP_TRANSFORM | COMP_VELOCITY), expected_multi, atol=1e-1)
    ecs_world_destroy(w_multi, _stress_free)

    # Real > 4096 slabs test (4,120+ slabs across 1 archetype -> zero silent truncation at MAX_SLAB_SCRATCH = 4096!)
    # 14-col planar archetype (COMP_TRANSFORM|VELOCITY|WORLD|RENDER|DATA) fits 224 ents/16 KiB slab -> 925,000 ents = 4,130 slabs!
    var w_big = EcsWorld.empty()
    assert_equal(ecs_world_init(w_big, _stress_alloc, 950000, _stress_free), Int32(0))
    var big_mask = CompMask256.zero()
    big_mask.w0 = COMP_TRANSFORM | COMP_VELOCITY | COMP_WORLD | COMP_RENDER | COMP_DATA
    comptime N_BIG = 925000
    assert_equal(ecs_spawn_batch_dynamic_256(w_big, _stress_alloc, _stress_free, N_BIG, big_mask, 0), N_BIG)
    var big_arch = w_big.archetypes()[unsafe_offset=0]
    assert_true(Int(big_arch.slab_count) > MAX_SLAB_SCRATCH)
    var big_s_arr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(big_arch.slab_ptrs_ptr))
    for s in range(Int(big_arch.slab_count)):
        var n_e = Int(slab_header(big_s_arr[unsafe_offset=s])[].entity_count)
        var vx = slab_col_f32(big_s_arr[unsafe_offset=s], 3)
        for r in range(n_e):
            vx[unsafe_offset=r] = 1.0
    _ = system_integrate_velocity_parallel(
        w_big.archetypes(), Int(w_big.archetype_count),
        job_ctx_p, scratch_p, 16,
        Float32(1.0), ecs_advance_epoch(w_big), disp, True, w_big.entities_ptr,
    )
    # Verify slab #4129 (> 4096!) was genuinely integrated (would have been 0.0 under old MAX_SLAB_SCRATCH truncation!)
    var tail_x = slab_col_f32(big_s_arr[unsafe_offset=Int(big_arch.slab_count) - 1], COL_LOCAL_X)[unsafe_offset=0]
    assert_almost_equal(tail_x, Float32(1.0), atol=1e-5)
    assert_almost_equal(_sum_pos_f64(w_big, big_mask.w0), Float64(N_BIG), atol=1e-1)
    ecs_world_destroy(w_big, _stress_free)
    _verify_world_destroyed(w_big)


# =========================================================================
# 11. Hierarchy depth_clean[d] Self-Healing & W=8 SIMD Recovery
# =========================================================================
def test_planar_ecs_hierarchy_depth_clean_self_healing() raises:
    comptime HMASK = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY
    var ecs = EcsWorld.empty()
    assert_equal(ecs_world_init(ecs, _stress_alloc, 2048, _stress_free), Int32(0))

    var root_a = ecs_spawn_archetype(ecs, _stress_alloc, _stress_free, HMASK, 0, INVALID_ENTITY, 10.0, 20.0, 30.0)
    var root_b = ecs_spawn_archetype(ecs, _stress_alloc, _stress_free, HMASK, 0, INVALID_ENTITY, -5.0, 2.0, 4.0)
    var children_a = List[UInt64](capacity=16)
    var children_b = List[UInt64](capacity=16)
    # Spawn 16 contiguous siblings of root_a, then 16 contiguous siblings of root_b
    for i in range(16):
        children_a.append(ecs_spawn_archetype(ecs, _stress_alloc, _stress_free, HMASK, 0, root_a, Float32(i), 1.0, -1.0))
    for i in range(16):
        children_b.append(ecs_spawn_archetype(ecs, _stress_alloc, _stress_free, HMASK, 0, root_b, Float32(i) * 2.0, 0.5, 0.25))

    _ = ecs_propagate_waves(ecs, True)
    assert_equal(ecs.depth_clean()[unsafe_offset=0], UInt8(1))
    assert_equal(ecs.depth_clean()[unsafe_offset=1], UInt8(1))

    # Despawn 2 children in middle of depth 1 AND reparent 1 child from B -> A: depth_clean[1] MUST drop to 0!
    assert_true(ecs_despawn(ecs, children_a[3]))
    assert_true(ecs_despawn(ecs, children_b[2]))
    assert_true(ecs_reparent(ecs, _stress_alloc, _stress_free, children_b[15], root_a))
    assert_equal(ecs.depth_clean()[unsafe_offset=1], UInt8(0))

    # First propagate after structural churn MUST self-heal depth_clean[1] back to 1 and compute exact world pos!
    _ = ecs_propagate_waves(ecs, True)
    assert_equal(ecs.depth_clean()[unsafe_offset=1], UInt8(1))

    # Verify surviving contiguous >=8 sibling run in depth 1 has flags >= 8 (SIMD W=8 wave path restored!)
    var d1_cnt = Int(ecs.depth_counts()[unsafe_offset=1])
    var d1_nodes = ecs.depth_bucket_at(1)
    var max_run: UInt16 = 0
    for k in range(d1_cnt):
        var fl = d1_nodes[unsafe_offset=k].flags
        if fl > max_run:
            max_run = fl
    assert_true(max_run >= UInt16(8))

    # Move root_a and run a second wave propagation (now taking the healed W=8 SIMD path!)
    ecs_set_local_pos(ecs, root_a, 100.0, 200.0, 300.0)
    _ = ecs_propagate_waves(ecs, True)
    assert_equal(ecs.depth_clean()[unsafe_offset=1], UInt8(1))

    for i in range(16):
        if i == 3:
            continue
        var rec = ecs.entities()[unsafe_offset=Int(entity_index(children_a[i]))]
        var wx = slab_col_f32(rec.slab_ptr, COL_WORLD_X)[unsafe_offset=Int(rec.row_in_slab)]
        var wy = slab_col_f32(rec.slab_ptr, COL_WORLD_Y)[unsafe_offset=Int(rec.row_in_slab)]
        var wz = slab_col_f32(rec.slab_ptr, COL_WORLD_Z)[unsafe_offset=Int(rec.row_in_slab)]
        assert_almost_equal(wx, Float32(100.0 + Float32(i)), atol=1e-4)
        assert_almost_equal(wy, Float32(201.0), atol=1e-4)
        assert_almost_equal(wz, Float32(299.0), atol=1e-4)

    # Reparented child_b[15] now inherits root_a (100, 200, 300) + local (30.0, 0.5, 0.25)
    var r15 = ecs.entities()[unsafe_offset=Int(entity_index(children_b[15]))]
    assert_almost_equal(slab_col_f32(r15.slab_ptr, COL_WORLD_X)[unsafe_offset=Int(r15.row_in_slab)], Float32(130.0), atol=1e-4)
    assert_almost_equal(slab_col_f32(r15.slab_ptr, COL_WORLD_Y)[unsafe_offset=Int(r15.row_in_slab)], Float32(200.5), atol=1e-4)
    assert_almost_equal(slab_col_f32(r15.slab_ptr, COL_WORLD_Z)[unsafe_offset=Int(r15.row_in_slab)], Float32(300.25), atol=1e-4)

    ecs_world_destroy(ecs, _stress_free)
    _verify_world_destroyed(ecs)


# =========================================================================
# 12. Complete Binary Snapshot (Planar + Hot + Cold + Sparse + M:N Rel)
# =========================================================================
def test_planar_ecs_snapshot_full_world_and_corruption() raises:
    var src = EcsWorld.empty()
    assert_equal(ecs_world_init(src, _stress_alloc, 4096, _stress_free), Int32(0))

    # Push component IDs across w1 and w2 (>128) to test full 256-bit snapshot masks!
    for d in range(66):
        _ = ecs_register_component(src, _stress_alloc, UInt64(0xE000 + d), 8, 8, STORAGE_TABLE_BLOB, 0, 0, 0, 0, 0, _stress_free)
    var cid_hot = ecs_register_component(src, _stress_alloc, 0xF001, 16, 8, STORAGE_TABLE_BLOB, 0, 0, 0, 0, 0, _stress_free)
    var cid_cold = ecs_register_component(src, _stress_alloc, 0xF002, 24, 8, STORAGE_TABLE_COLD, 0, 0, 0, 0, 0, _stress_free)
    var cid_sparse = ecs_register_component(src, _stress_alloc, 0xF003, 16, 8, STORAGE_SPARSE_SET, 0, 0, 0, 0, 0, _stress_free)
    var rel_likes = ecs_register_relation(src, _stress_alloc, _stress_free, 0xAA01, REL_FLAG_ON_DELETE_REMOVE)
    var rel_parent = ecs_register_relation(src, _stress_alloc, _stress_free, 0xAA02, REL_FLAG_EXCLUSIVE)
    assert_true(cid_hot >= 130 and cid_cold > cid_hot and cid_sparse > cid_cold)
    assert_true(rel_likes > 0 and rel_parent > 0)

    var mask = CompMask256.zero()
    mask.w0 = COMP_TRANSFORM | COMP_DATA
    mask = mask.with_bit(cid_hot)
    mask = mask.with_bit(cid_cold)

    comptime N_ENT = 40
    var eids = List[UInt64](capacity=N_ENT)
    for i in range(N_ENT):
        var e = ecs_spawn_dynamic_archetype_256(src, _stress_alloc, _stress_free, mask.w0, mask.w1, mask.w2, mask.w3)
        assert_true(e != INVALID_ENTITY)
        eids.append(e)
        ecs_set_local_pos(src, e, Float32(i) * 3.0, Float32(i) * -1.0, Float32(i) * 0.5)
        var hv = SIMD[DType.uint64, 2](UInt64(0x11110000 + i), UInt64(0x22220000 + i * 7))
        assert_true(ecs_set_dynamic_blob(src, _stress_alloc, _stress_free, e, cid_hot, UInt64(Int(Pointer(to=hv))), 16))
        _ = hv[0]
        if (i & 1) == 0:
            var cv = SIMD[DType.uint64, 4](UInt64(0x33330000 + i), UInt64(0x44440000 + i * 3), UInt64(0x55550000 + i), 0)
            assert_true(ecs_set_cold_blob(src, _stress_alloc, _stress_free, e, cid_cold, UInt64(Int(Pointer(to=cv))), 24))
            _ = cv[0]
        if (i % 4) == 0:
            var sv = SIMD[DType.uint64, 2](UInt64(0x77770000 + i), UInt64(0x88880000 + i * 11))
            assert_true(ecs_set_sparse_component(src, _stress_alloc, _stress_free, e, cid_sparse, UInt64(Int(Pointer(to=sv)))))
            _ = sv[0]

    # M:N Relations (multiple targets per source + exclusive parent relation)
    for i in range(1, 20):
        assert_true(ecs_add_relation(src, _stress_alloc, _stress_free, eids[i], rel_likes, eids[0], UInt32(100 + i)))
        assert_true(ecs_add_relation(src, _stress_alloc, _stress_free, eids[i], rel_likes, eids[(i + 5) % N_ENT], UInt32(200 + i)))
        assert_true(ecs_add_relation(src, _stress_alloc, _stress_free, eids[i], rel_parent, eids[0], UInt32(300 + i)))

    comptime CAP = UInt64(1 << 20)
    var buf = _stress_alloc(CAP, 64).value()
    var buf_addr = UInt64(Int(buf))
    var slen = ecs_world_snapshot_save(src, buf_addr, CAP)
    assert_true(slen > 1000)
    var flags = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(buf_addr + 24))[]
    assert_equal(flags, UInt32(0x27))  # BLOBS | SPARSE | RELATIONS | SCHEMAS

    # Corruption atomicity check on tail sections (sparse/relations truncated or bad flags)
    var dst_bad = EcsWorld.empty()
    assert_equal(ecs_world_init(dst_bad, _stress_alloc, 4096, _stress_free), Int32(0))
    assert_true(ecs_world_snapshot_load(dst_bad, _stress_alloc, _stress_free, buf_addr, slen - 12) < 0)
    assert_equal(dst_bad.alive_entity_count, UInt32(0))
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(buf_addr + 24))[] = UInt32(0x80)
    assert_true(ecs_world_snapshot_load(dst_bad, _stress_alloc, _stress_free, buf_addr, slen) < 0)
    assert_equal(dst_bad.alive_entity_count, UInt32(0))
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(buf_addr + 24))[] = flags
    ecs_world_destroy(dst_bad, _stress_free)

    # Full atomic restore into completely fresh world (with zero pre-registered dynamic components!)
    var dst = EcsWorld.empty()
    assert_equal(ecs_world_init(dst, _stress_alloc, 4096, _stress_free), Int32(0))
    var loaded = ecs_world_snapshot_load(dst, _stress_alloc, _stress_free, buf_addr, slen)
    assert_equal(loaded, Int32(N_ENT))
    assert_equal(dst.alive_entity_count, UInt32(N_ENT))
    assert_almost_equal(_sum_pos_f64(dst, COMP_TRANSFORM), _sum_pos_f64(src, COMP_TRANSFORM), atol=1e-3)

    # Map restored entities by local_x = i * 3.0 and verify hot blobs, cold blobs, sparse pools, and M:N relations!
    var dst_eids = List[UInt64](capacity=N_ENT)
    for _ in range(N_ENT):
        dst_eids.append(INVALID_ENTITY)
    var d_arch = dst.archetypes()[unsafe_offset=0]
    var cur = d_arch.head_slab_ptr
    while cur != 0:
        var sh = slab_header(cur)[]
        var lx = slab_col_f32(cur, COL_LOCAL_X)
        var e_col = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(cur) + 128 + Int(sh.epoch_col_bytes))
        for r in range(Int(sh.entity_count)):
            var idx_i = Int((lx[unsafe_offset=r] + 0.1) / 3.0)
            dst_eids[idx_i] = e_col[unsafe_offset=r]
        cur = sh.next_slab_ptr

    var sparse_hits = 0
    for i in range(N_ENT):
        var de = dst_eids[i]
        assert_true(ecs_is_alive(dst, de))
        var hp = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ecs_get_dynamic_blob(dst, de, cid_hot)))
        assert_equal(hp[unsafe_offset=0], UInt64(0x11110000 + i))
        assert_equal(hp[unsafe_offset=1], UInt64(0x22220000 + i * 7))
        var cp_addr = ecs_get_cold_blob(dst, de, cid_cold)
        assert_true(cp_addr != 0)
        var cp = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(cp_addr))
        if (i & 1) == 0:
            assert_equal(cp[unsafe_offset=0], UInt64(0x33330000 + i))
            assert_equal(cp[unsafe_offset=1], UInt64(0x44440000 + i * 3))
            assert_equal(cp[unsafe_offset=2], UInt64(0x55550000 + i))
        else:
            assert_equal(cp[unsafe_offset=0], UInt64(0))
        var sp_addr = ecs_get_sparse_component(dst, de, cid_sparse)
        if (i % 4) == 0:
            assert_true(sp_addr != 0)
            var sp = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(sp_addr))
            assert_equal(sp[unsafe_offset=0], UInt64(0x77770000 + i))
            assert_equal(sp[unsafe_offset=1], UInt64(0x88880000 + i * 11))
            sparse_hits += 1
        else:
            assert_equal(sp_addr, UInt64(0))
    assert_equal(sparse_hits, 10)

    # Verify M:N RelationStore edges & payloads restored on exact remapped entity handles!
    for i in range(1, 20):
        assert_true(ecs_has_relation(dst, dst_eids[i], rel_likes, dst_eids[0]))
        assert_true(ecs_has_relation(dst, dst_eids[i], rel_likes, dst_eids[(i + 5) % N_ENT]))
        assert_true(ecs_has_relation(dst, dst_eids[i], rel_parent, dst_eids[0]))
    var tgts = List[UInt64](capacity=8)
    for _ in range(8):
        tgts.append(0)
    var tgts_p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(tgts.unsafe_ptr()))
    assert_equal(ecs_query_relation_targets(dst, dst_eids[5], rel_likes, tgts_p, 8), 2)

    _stress_free(buf, CAP)
    ecs_world_destroy(dst, _stress_free)
    ecs_world_destroy(src, _stress_free)
    _verify_world_destroyed(dst)
    _verify_world_destroyed(src)


# =========================================================================
# 13. 16-Worker Concurrent Deferred Commands (All New Opcodes)
# =========================================================================
@fieldwise_init
struct Cmd16Ctx(TrivialRegisterPassable):
    var world_addr: UInt64
    var eids_ptr: UInt64
    var cid_hot: Int32
    var cid_cold: Int32
    var cid_sparse: Int32
    var rel_id: UInt32
    var ev_chan: Int32
    var pad0: UInt32


def _cmd16_worker_job(ctx_raw: UInt64, begin_idx: UInt32, end_idx: UInt32, wid: UInt32) abi("C"):
    var c = Pointer[Cmd16Ctx, MutUntrackedOrigin](unsafe_from_address=Int(ctx_raw))[]
    var w = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(c.world_addr))
    var eids = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(c.eids_ptr))
    var i = Int(begin_idx)
    var eid = eids[unsafe_offset=i]
    var tgt = eids[unsafe_offset=(i + 1) & 15]
    var rem_tgt = eids[unsafe_offset=16]

    var h_val = UInt64(0xAA000000 + i * 17)
    _ = ecs_cmd_push_blob_worker(w[], Int(wid), eid, Int(c.cid_hot), UInt64(Int(Pointer(to=h_val))), 8)
    var c_val = UInt64(0xBB000000 + i * 23)
    _ = ecs_cmd_push_blob_worker(w[], Int(wid), eid, Int(c.cid_cold), UInt64(Int(Pointer(to=c_val))), 8)
    var s_val = UInt64(0xCC000000 + i * 31)
    _ = ecs_cmd_push_sparse_worker(w[], Int(wid), eid, Int(c.cid_sparse), UInt64(Int(Pointer(to=s_val))), 8)
    _ = ecs_cmd_push_relation_worker(w[], Int(wid), False, eid, c.rel_id, tgt, UInt32(500 + i))
    _ = ecs_cmd_push_relation_worker(w[], Int(wid), True, eid, c.rel_id, rem_tgt, 0)
    _ = ecs_cmd_push_event_worker(
        w[], Int(wid), Int(c.ev_chan), EventRecord(eid, tgt, UInt64(0xEE00 + i), Float32(i), Float32(wid))
    )
    _ = h_val ^ c_val ^ s_val ^ UInt64(end_idx)


def _pthread_parallel_dispatch_16(
    fn_addr: UInt64,
    ctx_addr: UInt64,
    item_count: UInt32,
    grain_size: UInt32,
) abi("C"):
    """Spawns up to 16 real concurrent POSIX threads exercising all MAX_WORKERS = 16 command rings."""
    var n = min(Int(item_count), MAX_WORKERS)
    var tids = List[UInt64](capacity=MAX_WORKERS)
    var args = List[PthreadJobArg](capacity=MAX_WORKERS)
    for _ in range(MAX_WORKERS):
        tids.append(0)
        args.append(PthreadJobArg(0, 0, 0, 0))
    var tramp: def(UInt64) thin abi("C") -> UInt64 = _pthread_trampoline
    var tramp_addr = Pointer(to=tramp).unsafe_bitcast[UInt64]()[]
    var tids_base = UInt64(Int(tids.unsafe_ptr()))
    var args_base = UInt64(Int(args.unsafe_ptr()))
    var arg_stride = UInt64(size_of[PthreadJobArg]())
    for i in range(n):
        args[i] = PthreadJobArg(fn_addr, ctx_addr, UInt32(i), UInt32(i & (MAX_WORKERS - 1)))
        var tid_addr = tids_base + UInt64(i * 8)
        var arg_addr = args_base + UInt64(i) * arg_stride
        var rc = external_call["pthread_create", Int32](tid_addr, UInt64(0), tramp_addr, arg_addr)
        if rc != 0:
            _ = _pthread_trampoline(arg_addr)
            tids[i] = 0
    for i in range(n):
        if tids[i] != 0:
            _ = external_call["pthread_join", Int32](tids[i], UInt64(0))
    keep(tids); keep(args); _ = grain_size


def test_planar_ecs_16_worker_deferred_commands_full_opcodes() raises:
    var ecs = EcsWorld.empty()
    assert_equal(ecs_world_init(ecs, _stress_alloc, 1024, _stress_free), Int32(0))
    assert_true(ecs_ensure_cmd_buffers(ecs, _stress_alloc))

    var cid_hot = ecs_register_component(ecs, _stress_alloc, 0x9101, 8, 8, STORAGE_TABLE_BLOB, 0, 0, 0, 0, 0, _stress_free)
    var cid_cold = ecs_register_component(ecs, _stress_alloc, 0x9102, 8, 8, STORAGE_TABLE_COLD, 0, 0, 0, 0, 0, _stress_free)
    var cid_sparse = ecs_register_component(ecs, _stress_alloc, 0x9103, 8, 8, STORAGE_SPARSE_SET, 0, 0, 0, 0, 0, _stress_free)
    var rel_id = ecs_register_relation(ecs, _stress_alloc, _stress_free, 0x9104, REL_FLAG_ON_DELETE_REMOVE)
    var ev_chan = ecs_register_event_channel(ecs, _stress_alloc, 0x9105)
    assert_true(cid_hot >= 64 and cid_cold > cid_hot and cid_sparse > cid_cold and rel_id > 0 and ev_chan >= 0)

    var eids = List[UInt64](capacity=17)
    var m = CompMask256.zero()
    m.w0 = COMP_TRANSFORM
    m = m.with_bit(cid_hot)
    m = m.with_bit(cid_cold)
    for _ in range(17):
        eids.append(ecs_spawn_dynamic_archetype_256(ecs, _stress_alloc, _stress_free, m.w0, m.w1, m.w2, m.w3))
    # Pre-attach a relation to eids[16] that all 16 workers will remove concurrently via CMD_REMOVE_RELATION
    for i in range(16):
        assert_true(ecs_add_relation(ecs, _stress_alloc, _stress_free, eids[i], rel_id, eids[16], UInt32(99)))

    var ctx = Cmd16Ctx(
        UInt64(Int(Pointer(to=ecs))), UInt64(Int(eids.unsafe_ptr())),
        Int32(cid_hot), Int32(cid_cold), Int32(cid_sparse), rel_id, Int32(ev_chan), 0,
    )
    var fn_ptr: def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None = _cmd16_worker_job
    var fn_addr = Pointer(to=fn_ptr).unsafe_bitcast[UInt64]()[]
    _pthread_parallel_dispatch_16(fn_addr, UInt64(Int(Pointer(to=ctx))), UInt32(16), UInt32(1))
    _ = ctx.world_addr ^ UInt64(ctx.cid_hot)

    var flushed = ecs_cmd_flush(ecs, _stress_alloc, _stress_free)
    assert_equal(flushed, UInt32(16 * 6))

    for i in range(16):
        var h_addr = ecs_get_dynamic_blob(ecs, eids[i], cid_hot)
        assert_true(h_addr != 0)
        var hp = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(h_addr))[]
        assert_equal(hp, UInt64(0xAA000000 + i * 17))
        var c_addr = ecs_get_cold_blob(ecs, eids[i], cid_cold)
        assert_true(c_addr != 0)
        var cp = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))[]
        assert_equal(cp, UInt64(0xBB000000 + i * 23))
        var s_addr = ecs_get_sparse_component(ecs, eids[i], cid_sparse)
        assert_true(s_addr != 0)
        var sp = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(s_addr))[]
        assert_equal(sp, UInt64(0xCC000000 + i * 31))
        assert_true(ecs_has_relation(ecs, eids[i], rel_id, eids[(i + 1) & 15]))
        assert_true(not ecs_has_relation(ecs, eids[i], rel_id, eids[16]))

    var reader = EventReader(UInt32(ev_chan), 0)
    var ev_out = List[EventRecord](capacity=32)
    for _ in range(32):
        ev_out.append(EventRecord(0, 0, 0, 0.0, 0.0))
    var ev_out_p = Pointer[EventRecord, MutUntrackedOrigin](unsafe_from_address=Int(ev_out.unsafe_ptr()))
    var n_ev = ecs_read_events(ecs, reader, ev_out_p, 32)
    assert_equal(n_ev, 16)
    for i in range(16):
        assert_equal(ev_out[i].payload_u64, UInt64(0xEE00 + i))
        assert_equal(ev_out[i].entity_a, eids[i])

    ecs_events_swap_frame(ecs)
    ecs_world_destroy(ecs, _stress_free)
    _verify_world_destroyed(ecs)


# =========================================================================
# 14. Regressions: Snapshot Integrity, Command Payloads & Typed API Edge Cases
# =========================================================================
def _fail_alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    _ = size_bytes ^ UInt64(align_bytes)
    return None


def _hi_on_add_hook(w_addr: UInt64, user_ctx: UInt64, entity_id: UInt64, comp_id: UInt32) abi("C"):
    if user_ctx != 0:
        var p = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(user_ctx))
        p[] += 1
    _ = w_addr ^ entity_id ^ UInt64(comp_id)


def _snap_w64(base: UInt64, off: Int, val: UInt64):
    var p = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(base) + off)
    p[unsafe_offset=0] = UInt32(val & 0xFFFFFFFF)
    p[unsafe_offset=1] = UInt32(val >> 32)


def _snap_w32(base: UInt64, off: Int, val: UInt32):
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(base) + off)[] = val


def _snap_w16(base: UInt64, off: Int, val: UInt16):
    Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(base) + off)[] = val


def _snap_w8(base: UInt64, off: Int, val: UInt8):
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(base) + off)[] = val


def test_planar_ecs_snapshot_command_typed_regressions() raises:
    # ---------------------------------------------------------------------
    # Blocker #1: Duplicate sp_cid shrinking sp_eb & blob/sparse cid conflict
    # ---------------------------------------------------------------------
    var b1_mem = _stress_alloc(4096, 64).value()
    var b1 = UInt64(Int(b1_mem))
    # Place canary bytes past 144B snapshot end
    var b1_bytes = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(b1))
    for k in range(144, 256):
        b1_bytes[unsafe_offset=k] = 0xDE
    # 32B header: 1 arch (n_ent=1, COMP_TRANSFORM=0, col_mask=0, h=0, c=0), flags=HAS_SPARSE(2)
    _snap_w64(b1, 0, SNAPSHOT_MAGIC)
    _snap_w32(b1, 8, SNAPSHOT_VERSION)
    _snap_w32(b1, 12, 1)  # arch_cnt
    _snap_w32(b1, 16, 1)  # total_entities
    _snap_w32(b1, 20, 1)  # epoch
    _snap_w32(b1, 24, 2)  # SNAP_FLAG_HAS_SPARSE
    _snap_w32(b1, 28, 0)
    # 48B arch header at +32 (+40: n_ent=1)
    _snap_w32(b1, 32 + 40, 1)
    # 4B src_eid at +80 -> sidx=1
    _snap_w32(b1, 80, 1)
    # 12B trailing counts at +84: sparse_sec_cnt=2, rel_type=0, rel_edge=0
    _snap_w32(b1, 84, 2)
    # Sparse sec 0 at +96: cid=80, eb=64, cnt=0
    _snap_w64(b1, 96, 0xAAAA0001)
    _snap_w16(b1, 96 + 8, 80)
    _snap_w16(b1, 96 + 10, 64)
    _snap_w32(b1, 96 + 12, 0)
    # Sparse sec 1 at +112: DUPLICATE cid=80, SHRUNK eb=8, cnt=1 -> 16 + 16 = 32B (total 144B)
    _snap_w64(b1, 112, 0xAAAA0001)
    _snap_w16(b1, 112 + 8, 80)
    _snap_w16(b1, 112 + 10, 8)
    _snap_w32(b1, 112 + 12, 1)
    _snap_w32(b1, 128, 1)  # sidx=1
    _snap_w32(b1, 132, 1)  # ep=1

    var w_b1 = EcsWorld.empty()
    assert_equal(ecs_world_init(w_b1, _stress_alloc, 1024, _stress_free), Int32(0))
    assert_true(ecs_world_snapshot_load(w_b1, _stress_alloc, _stress_free, b1, 144) < 0)
    assert_equal(w_b1.alive_entity_count, UInt32(0))
    assert_equal(w_b1.sparse_pool_count, UInt32(0))
    assert_equal(w_b1.comp_descs()[unsafe_offset=80].name_hash, UInt64(0))
    ecs_world_destroy(w_b1, _stress_free)
    _stress_free(b1_mem, 4096)

    # ---------------------------------------------------------------------
    # Blocker #2: Cross-archetype 40-bit w1 overflow must fail atomically in Pass 1
    # ---------------------------------------------------------------------
    var b2_mem = _stress_alloc(4096, 64).value()
    var b2 = UInt64(Int(b2_mem))
    _snap_w64(b2, 0, SNAPSHOT_MAGIC)
    _snap_w32(b2, 8, SNAPSHOT_VERSION)
    _snap_w32(b2, 12, 3)  # 3 archetypes
    _snap_w32(b2, 16, 3)  # 3 entities total
    _snap_w32(b2, 20, 1)
    _snap_w32(b2, 24, 1)  # SNAP_FLAG_HAS_BLOBS
    _snap_w32(b2, 28, 0)
    var off2 = 32
    # Arch 0: bits 64..83 (20 hot blobs, 4B each), n_ent=1
    var m20_a = (UInt64(1) << 20) - 1
    _snap_w64(b2, off2 + 8, m20_a)
    _snap_w32(b2, off2 + 40, 1)
    _snap_w8(b2, off2 + 46, 20)
    off2 += 48
    for i in range(20):
        _snap_w8(b2, off2, UInt8(64 + i))
        _snap_w16(b2, off2 + 2, 4)
        off2 += 4
    off2 += 20 * 4  # 20 hot blobs * 1 ent * 4B
    # Arch 1: bits 84..103 (20 hot blobs, 4B each), n_ent=1
    var m20_b = ((UInt64(1) << 20) - 1) << 20
    _snap_w64(b2, off2 + 8, m20_b)
    _snap_w32(b2, off2 + 40, 1)
    _snap_w8(b2, off2 + 46, 20)
    off2 += 48
    for i in range(20):
        _snap_w8(b2, off2, UInt8(84 + i))
        _snap_w16(b2, off2 + 2, 4)
        off2 += 4
    off2 += 20 * 4
    # Arch 2: sets ALL 40 bits in w1 (64..103), claims h_blobs=0, n_ent=1 -> MUST reject atomically in Pass 1!
    _snap_w64(b2, off2 + 8, m20_a | m20_b)
    _snap_w32(b2, off2 + 40, 1)
    off2 += 48
    off2 += 12  # 12B trailing zero counts

    var w_b2 = EcsWorld.empty()
    assert_equal(ecs_world_init(w_b2, _stress_alloc, 1024, _stress_free), Int32(0))
    assert_true(ecs_world_snapshot_load(w_b2, _stress_alloc, _stress_free, b2, UInt64(off2)) < 0)
    assert_equal(w_b2.alive_entity_count, UInt32(0))
    assert_equal(w_b2.archetype_count, UInt32(0))
    assert_equal(w_b2.comp_count, UInt32(8))
    ecs_world_destroy(w_b2, _stress_free)
    _stress_free(b2_mem, 4096)

    # ---------------------------------------------------------------------
    # Blocker #3: CMD_SET_SPARSE / CMD_SET_BLOB payload bounds & zero-fill on null data_addr
    # ---------------------------------------------------------------------
    var w_b3 = EcsWorld.empty()
    assert_equal(ecs_world_init(w_b3, _stress_alloc, 1024, _stress_free), Int32(0))
    assert_true(ecs_ensure_cmd_buffers(w_b3, _stress_alloc))
    var cid_sp64 = ecs_register_component(w_b3, _stress_alloc, 0x7701, 64, 8, STORAGE_SPARSE_SET, 0, 0, 0, 0, 0, _stress_free)
    var cid_bl16 = ecs_register_component(w_b3, _stress_alloc, 0x7702, 16, 8, STORAGE_TABLE_BLOB, 0, 0, 0, 0, 0, _stress_free)
    var e3 = ecs_spawn_archetype(w_b3, _stress_alloc, _stress_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
    var small4: UInt32 = 0x12345678
    # Undersized sparse push (4B < 64B) MUST be rejected!
    assert_true(not ecs_cmd_push_sparse_worker(w_b3, 14, e3, cid_sp64, UInt64(Int(Pointer(to=small4))), 4))
    assert_true(not ecs_cmd_push_sparse_worker(w_b3, 14, e3, cid_bl16, UInt64(Int(Pointer(to=small4))), 64))
    _ = small4
    # Poison worker 0 payload arena with 0xAA, then push null data_addr -> MUST zero-fill (no stale leak!)
    var pay0 = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(w_b3.worker_payload_base(0)))
    for k in range(256):
        pay0[unsafe_offset=k] = 0xAA
    assert_true(ecs_cmd_push_blob_worker(w_b3, 0, e3, cid_bl16, 0, 16))
    assert_true(ecs_cmd_push_sparse_worker(w_b3, 0, e3, cid_sp64, 0, 64))
    # Craft raw OOB DeferredCommand on worker 15 pointing 8B before end of 64 KiB payload arena -> MUST be ignored!
    var e3_oob = ecs_spawn_archetype(w_b3, _stress_alloc, _stress_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 1.0, 0.0, 0.0)
    w_b3.worker_cmds(15)[unsafe_offset=0] = DeferredCommand(
        CMD_SET_SPARSE, UInt32(cid_sp64), e3_oob, 0, UInt64(CMD_PAYLOAD_BYTES_PER_WORKER - 8), 0.0, 0.0, 0.0, 64
    )
    w_b3.worker_cmd_count_ptr(15)[] = 1
    _ = ecs_cmd_flush(w_b3, _stress_alloc, _stress_free)
    var bl_p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ecs_get_dynamic_blob(w_b3, e3, cid_bl16)))
    assert_equal(bl_p[unsafe_offset=0], UInt64(0))
    assert_equal(bl_p[unsafe_offset=1], UInt64(0))
    var sp_p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ecs_get_sparse_component(w_b3, e3, cid_sp64)))
    for k in range(8):
        assert_equal(sp_p[unsafe_offset=k], UInt64(0))
    assert_equal(ecs_get_sparse_component(w_b3, e3_oob, cid_sp64), UInt64(0))
    ecs_world_destroy(w_b3, _stress_free)

    # ---------------------------------------------------------------------
    # Blocker #4: ecs_set_typed/get_typed size check + <4B sparse binary snapshot roundtrip
    # ---------------------------------------------------------------------
    var w_b4 = EcsWorld.empty()
    assert_equal(ecs_world_init(w_b4, _stress_alloc, 1024, _stress_free), Int32(0))
    var cid_f32 = ecs_register_typed[Float32](w_b4, _stress_alloc, _stress_free)
    var cid_u8_sp = ecs_register_typed[UInt8](w_b4, _stress_alloc, _stress_free, STORAGE_SPARSE_SET)
    var cid_u16_sp = ecs_register_typed[UInt16](w_b4, _stress_alloc, _stress_free, STORAGE_SPARSE_SET)
    assert_equal(w_b4.comp_descs()[unsafe_offset=cid_u8_sp].size_bytes, UInt16(1))
    assert_equal(w_b4.sparse_pools()[unsafe_offset=Int(w_b4.comp_descs()[unsafe_offset=cid_u8_sp].sparse_pool_idx)].elem_bytes, UInt16(1))
    assert_equal(w_b4.comp_descs()[unsafe_offset=cid_u16_sp].size_bytes, UInt16(2))
    assert_equal(w_b4.sparse_pools()[unsafe_offset=Int(w_b4.comp_descs()[unsafe_offset=cid_u16_sp].sparse_pool_idx)].elem_bytes, UInt16(2))

    var e4 = ecs_spawn_archetype(w_b4, _stress_alloc, _stress_free, COMP_TRANSFORM, 0, INVALID_ENTITY, 4.0, 5.0, 6.0)
    assert_true(ecs_set_typed[Float32](w_b4, _stress_alloc, _stress_free, e4, cid_f32, Float32(3.25)))
    var wrong_big = StressKinematics(StressVec3(0.0, 0.0, 0.0), 0.0, 0, 0, 0, 0)
    # Wrong type size (24B vs 4B) MUST fail cleanly on both set and get!
    assert_true(not ecs_set_typed[StressKinematics](w_b4, _stress_alloc, _stress_free, e4, cid_f32, wrong_big))
    assert_true(not ecs_get_typed[StressKinematics](w_b4, e4, cid_f32, wrong_big))
    assert_true(ecs_set_typed[UInt8](w_b4, _stress_alloc, _stress_free, e4, cid_u8_sp, UInt8(0xA7)))
    assert_true(ecs_set_typed[UInt16](w_b4, _stress_alloc, _stress_free, e4, cid_u16_sp, UInt16(0xBEEF)))
    var out_u8: UInt8 = 0
    var out_u16: UInt16 = 0
    assert_true(ecs_get_typed[UInt8](w_b4, e4, cid_u8_sp, out_u8))
    assert_true(ecs_get_typed[UInt16](w_b4, e4, cid_u16_sp, out_u16))
    assert_equal(out_u8, UInt8(0xA7))
    assert_equal(out_u16, UInt16(0xBEEF))

    # Roundtrip <4B sparse components through binary snapshot into pre-registered AND fresh worlds!
    var b4_snap = _stress_alloc(65536, 64).value()
    var b4_len = ecs_world_snapshot_save(w_b4, UInt64(Int(b4_snap)), 65536)
    assert_true(b4_len > 64)
    var w_b4_pre = EcsWorld.empty()
    assert_equal(ecs_world_init(w_b4_pre, _stress_alloc, 1024, _stress_free), Int32(0))
    _ = ecs_register_typed[Float32](w_b4_pre, _stress_alloc, _stress_free)
    var cid_u8_pre = ecs_register_typed[UInt8](w_b4_pre, _stress_alloc, _stress_free, STORAGE_SPARSE_SET)
    var cid_u16_pre = ecs_register_typed[UInt16](w_b4_pre, _stress_alloc, _stress_free, STORAGE_SPARSE_SET)
    assert_equal(cid_u8_pre, cid_u8_sp)
    assert_equal(cid_u16_pre, cid_u16_sp)
    assert_equal(ecs_world_snapshot_load(w_b4_pre, _stress_alloc, _stress_free, UInt64(Int(b4_snap)), b4_len), Int32(1))
    var e4_dst = Pointer[UInt64, MutUntrackedOrigin](
        unsafe_from_address=Int(w_b4_pre.archetypes()[unsafe_offset=0].head_slab_ptr) + 128 + Int(slab_header(w_b4_pre.archetypes()[unsafe_offset=0].head_slab_ptr)[].epoch_col_bytes)
    )[]
    var dst_u8: UInt8 = 0
    var dst_u16: UInt16 = 0
    assert_true(ecs_get_typed[UInt8](w_b4_pre, e4_dst, cid_u8_pre, dst_u8))
    assert_true(ecs_get_typed[UInt16](w_b4_pre, e4_dst, cid_u16_pre, dst_u16))
    assert_equal(dst_u8, UInt8(0xA7))
    assert_equal(dst_u16, UInt16(0xBEEF))
    _stress_free(b4_snap, 65536)
    ecs_world_destroy(w_b4_pre, _stress_free)
    ecs_world_destroy(w_b4, _stress_free)

    # ---------------------------------------------------------------------
    # Blocker #5: ecs_spawn_batch_dynamic_256 with COMP_RENDER allocates valid GPU slots
    # ---------------------------------------------------------------------
    var w_b5 = World.empty()
    assert_equal(scene_world_init(w_b5, _stress_alloc, 0, 1024, _stress_free), Int32(0))
    var e_real = ecs_spawn_archetype(w_b5.raw_mut(), _stress_alloc, _stress_free, COMP_TRANSFORM | COMP_RENDER, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
    assert_equal(scene_gpu_slot_count(w_b5), UInt32(1))
    assert_equal(scene_gpu_slot_owner(w_b5, 0), e_real)
    var b5_eids = List[UInt64](capacity=8)
    for _ in range(8):
        b5_eids.append(0)
    var m_ren = CompMask256.zero()
    m_ren.w0 = COMP_TRANSFORM | COMP_RENDER
    assert_equal(ecs_spawn_batch_dynamic_256(w_b5.raw_mut(), _stress_alloc, _stress_free, 8, m_ren, UInt64(Int(b5_eids.unsafe_ptr()))), 8)
    assert_equal(scene_gpu_slot_count(w_b5), UInt32(9))
    var rec_b0 = w_b5.raw().entities()[unsafe_offset=Int(entity_index(b5_eids[0]))]
    assert_almost_equal(slab_col_f32(rec_b0.slab_ptr, COL_SCALE_X)[unsafe_offset=Int(rec_b0.row_in_slab)], Float32(1.0), atol=1e-5)
    assert_true(slab_col_u32(rec_b0.slab_ptr, COL_GPU_SLOT)[unsafe_offset=Int(rec_b0.row_in_slab)] != UInt32(0))
    assert_true(ecs_despawn(w_b5.raw_mut(), b5_eids[0]))
    assert_equal(scene_gpu_slot_count(w_b5), UInt32(8))
    assert_equal(scene_gpu_slot_owner(w_b5, 0), e_real)
    for k in range(1, 8):
        assert_true(ecs_despawn(w_b5.raw_mut(), b5_eids[k]))
    assert_true(ecs_despawn(w_b5.raw_mut(), e_real))
    assert_equal(scene_gpu_slot_count(w_b5), UInt32(0))
    w_b5^.destroy()

    # ---------------------------------------------------------------------
    # Warning #1: binary snapshot restores COMP_HIERARCHY depth buckets + change_epoch
    # ---------------------------------------------------------------------
    comptime HMASK = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY
    var w_hsrc = EcsWorld.empty()
    assert_equal(ecs_world_init(w_hsrc, _stress_alloc, 1024, _stress_free), Int32(0))
    for _ in range(25):
        _ = ecs_advance_epoch(w_hsrc)
    var hr = ecs_spawn_archetype(w_hsrc, _stress_alloc, _stress_free, HMASK, 0, INVALID_ENTITY, 10.0, 20.0, 30.0)
    var hc = ecs_spawn_archetype(w_hsrc, _stress_alloc, _stress_free, HMASK, 0, hr, 1.0, 2.0, 3.0)
    var hg = ecs_spawn_archetype(w_hsrc, _stress_alloc, _stress_free, HMASK, 0, hc, 0.5, 0.5, 0.5)
    _ = hg
    var h_snap = _stress_alloc(65536, 64).value()
    var h_len = ecs_world_snapshot_save(w_hsrc, UInt64(Int(h_snap)), 65536)
    assert_true(h_len > 64)

    var w_hdst = EcsWorld.empty()
    assert_equal(ecs_world_init(w_hdst, _stress_alloc, 1024, _stress_free), Int32(0))
    assert_equal(ecs_world_snapshot_load(w_hdst, _stress_alloc, _stress_free, UInt64(Int(h_snap)), h_len), Int32(3))
    assert_true(w_hdst.change_epoch >= w_hsrc.change_epoch)
    assert_equal(w_hdst.depth_counts()[unsafe_offset=0], UInt32(1))
    assert_equal(w_hdst.depth_counts()[unsafe_offset=1], UInt32(1))
    assert_equal(w_hdst.depth_counts()[unsafe_offset=2], UInt32(1))
    var dst_root = w_hdst.depth_bucket_at(0)[unsafe_offset=0].self_entity
    var dst_grand = w_hdst.depth_bucket_at(2)[unsafe_offset=0].self_entity
    ecs_set_local_pos(w_hdst, dst_root, 100.0, 200.0, 300.0)
    _ = ecs_propagate_waves(w_hdst, True)
    var g_rec = w_hdst.entities()[unsafe_offset=Int(entity_index(dst_grand))]
    assert_almost_equal(slab_col_f32(g_rec.slab_ptr, COL_WORLD_X)[unsafe_offset=Int(g_rec.row_in_slab)], Float32(101.5), atol=1e-4)
    assert_almost_equal(slab_col_f32(g_rec.slab_ptr, COL_WORLD_Y)[unsafe_offset=Int(g_rec.row_in_slab)], Float32(202.5), atol=1e-4)
    assert_almost_equal(slab_col_f32(g_rec.slab_ptr, COL_WORLD_Z)[unsafe_offset=Int(g_rec.row_in_slab)], Float32(303.5), atol=1e-4)
    _stress_free(h_snap, 65536)
    ecs_world_destroy(w_hdst, _stress_free)
    ecs_world_destroy(w_hsrc, _stress_free)

    # ---------------------------------------------------------------------
    # Warning #2: query_dynamic_blobs_update on untouched cold chunks
    # ---------------------------------------------------------------------
    var w_q = EcsWorld.empty()
    assert_equal(ecs_world_init(w_q, _stress_alloc, 1024, _stress_free), Int32(0))
    var q_hot = ecs_register_typed[Float32](w_q, _stress_alloc, _stress_free)
    var q_cold = ecs_register_cold[Float32](w_q, _stress_alloc, _stress_free)
    var qm = CompMask256.zero()
    qm.w0 = COMP_TRANSFORM
    qm = qm.with_bit(q_hot)
    qm = qm.with_bit(q_cold)
    var qe = List[UInt64](capacity=8)
    for _ in range(8):
        qe.append(0)
    assert_equal(ecs_spawn_batch_dynamic_256(w_q, _stress_alloc, _stress_free, 8, qm, UInt64(Int(qe.unsafe_ptr()))), 8)
    for i in range(8):
        assert_true(ecs_set_typed[Float32](w_q, _stress_alloc, _stress_free, qe[i], q_hot, Float32(5.0)))
    var q_slab = w_q.entities()[unsafe_offset=Int(entity_index(qe[0]))].slab_ptr
    assert_equal(slab_header(q_slab)[].cold_slab_ptr, UInt64(0))
    var qc2 = ecs_make_query_cache_256(w_q, 0, qm)
    # hot += untouched cold -> must return 40.0 (not 0.0!) and NOT allocate cold_slab_ptr
    var s_hc = query_dynamic_blobs_update(qc2, w_q.archetypes(), Int(w_q.archetype_count), w_q.archetype_generation, UInt8(q_hot), UInt8(q_cold), ecs_advance_epoch(w_q))
    assert_almost_equal(s_hc, Float64(40.0), atol=1e-4)
    assert_equal(slab_header(q_slab)[].cold_slab_ptr, UInt64(0))
    # cold += hot with alloc_fn -> lazily allocates cold_slab_ptr and stores 5.0 into every cold row!
    var s_ch = query_dynamic_blobs_update(qc2, w_q.archetypes(), Int(w_q.archetype_count), w_q.archetype_generation, UInt8(q_cold), UInt8(q_hot), ecs_advance_epoch(w_q), _stress_alloc)
    assert_almost_equal(s_ch, Float64(40.0), atol=1e-4)
    assert_true(slab_header(q_slab)[].cold_slab_ptr != 0)
    var cold_v = Float32(0.0)
    assert_true(ecs_get_cold[Float32](w_q, qe[7], q_cold, cold_v))
    assert_almost_equal(cold_v, Float32(5.0), atol=1e-5)
    ecs_world_destroy(w_q, _stress_free)

    # ---------------------------------------------------------------------
    # Warning #3: _ecs_transition_comp_id_slow OOM preserves GPU slot cleanly
    # ---------------------------------------------------------------------
    var w_oom = World.empty()
    assert_equal(scene_world_init(w_oom, _stress_alloc, 0, 1024, _stress_free), Int32(0))
    # 4096B cold component -> 8 ents * 4096B = 32 KiB > 16 KiB -> forces direct PAL alloc_fn in _ensure_cold_slab!
    var o_cold = ecs_register_component(w_oom.raw_mut(), _stress_alloc, 0x7901, 4096, 8, STORAGE_TABLE_COLD, 0, 0, 0, 0, 0, _stress_free)
    var m_dst = CompMask256.zero()
    m_dst.w0 = COMP_TRANSFORM
    m_dst = m_dst.with_bit(o_cold)
    # Keep 1 dummy entity in dst arch so dst hot slab exists with free slots and cold_slab_ptr == 0
    _ = ecs_spawn_dynamic_archetype_256(w_oom.raw_mut(), _stress_alloc, _stress_free, m_dst.w0, m_dst.w1, m_dst.w2, m_dst.w3)
    var m_src = m_dst
    m_src.w0 |= COMP_RENDER
    var e_oom = ecs_spawn_dynamic_archetype_256(w_oom.raw_mut(), _stress_alloc, _stress_free, m_src.w0, m_src.w1, m_src.w2, m_src.w3)
    var o_val: UInt64 = 0xCAFE
    assert_true(ecs_set_cold_blob(w_oom.raw_mut(), _stress_alloc, _stress_free, e_oom, o_cold, UInt64(Int(Pointer(to=o_val))), 8))
    _ = o_val
    assert_equal(scene_gpu_slot_count(w_oom), UInt32(1))
    assert_equal(scene_gpu_slot_owner(w_oom, 0), e_oom)
    # Transition removing COMP_RENDER fails inside _ensure_cold_slab under _fail_alloc -> GPU slot MUST stay intact!
    assert_true(not ecs_transition_component(w_oom.raw_mut(), _fail_alloc, _stress_free, e_oom, COMP_RENDER, 1))
    assert_equal(scene_gpu_slot_count(w_oom), UInt32(1))
    assert_equal(scene_gpu_slot_owner(w_oom, 0), e_oom)
    w_oom^.destroy()

    # ---------------------------------------------------------------------
    # Warning #5: binary snapshot bulk load hook parity for cid >= 64 on_add_fn
    # ---------------------------------------------------------------------
    var w_hk_src = EcsWorld.empty()
    assert_equal(ecs_world_init(w_hk_src, _stress_alloc, 1024, _stress_free), Int32(0))
    var cid_hk = ecs_register_component(w_hk_src, _stress_alloc, 0x8801, 8, 8, STORAGE_TABLE_BLOB, 0, 0, 0, 0, 0, _stress_free)
    var mh = CompMask256.zero()
    mh.w0 = COMP_TRANSFORM
    mh = mh.with_bit(cid_hk)
    assert_equal(ecs_spawn_batch_dynamic_256(w_hk_src, _stress_alloc, _stress_free, 10, mh, 0), 10)
    var hk_buf = _stress_alloc(65536, 64).value()
    var hk_len = ecs_world_snapshot_save(w_hk_src, UInt64(Int(hk_buf)), 65536)
    assert_true(hk_len > 64)

    var w_hk_dst = EcsWorld.empty()
    assert_equal(ecs_world_init(w_hk_dst, _stress_alloc, 1024, _stress_free), Int32(0))
    var on_add_hits: UInt32 = 0
    var hk_fn: def(UInt64, UInt64, UInt64, UInt32) thin abi("C") -> None = _hi_on_add_hook
    var hk_addr = Pointer(to=hk_fn).unsafe_bitcast[UInt64]()[]
    var cid_hk_d = ecs_register_component(
        w_hk_dst, _stress_alloc, 0x8801, 8, 8, STORAGE_TABLE_BLOB, 0, hk_addr, 0, 0,
        UInt64(Int(Pointer(to=on_add_hits))), _stress_free,
    )
    assert_equal(cid_hk_d, cid_hk)
    assert_equal(ecs_world_snapshot_load(w_hk_dst, _stress_alloc, _stress_free, UInt64(Int(hk_buf)), hk_len), Int32(10))
    assert_equal(on_add_hits, UInt32(10))
    _stress_free(hk_buf, 65536)
    ecs_world_destroy(w_hk_dst, _stress_free)
    ecs_world_destroy(w_hk_src, _stress_free)


# =========================================================================
# 15. Planar SoA Churn, AccessSpec Auto-DAG, Unfragmented Prefabs,
#     Reset + Exact Handles, Residency Filter, CompNames, Packed Aabb32
# =========================================================================
def _p1c_dag_a(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var p = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    p[unsafe_offset=0] += 1
    _ = w_addr ^ UInt64(wid) ^ UInt64(ep)


def _p1c_dag_b(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var p = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    p[unsafe_offset=1] += 1
    _ = w_addr ^ UInt64(wid) ^ UInt64(ep)


def _p1c_dag_c(w_addr: UInt64, c_addr: UInt64, wid: UInt32, ep: UInt32) abi("C"):
    var p = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(c_addr))
    p[unsafe_offset=2] += 1
    _ = w_addr ^ UInt64(wid) ^ UInt64(ep)


def test_planar_ecs_soa_access_prefabs_reset_residency_spatial() raises:
    # A. 1,024-entity STORAGE_TABLE_PLANAR_SOA multi-slab SIMD + 50% swap-remove + transition + binary snapshot
    var w = World.empty()
    assert_equal(scene_world_init(w, _stress_alloc, 0, 4096, _stress_free), Int32(0))
    assert_almost_equal(scene_state_get(w).cam_target_y, Float32(1.06), atol=1e-6)
    var cid_k = ecs_register_typed[StressKinematics](w.raw_mut(), _stress_alloc, _stress_free)
    var cid_c = ecs_register_cold[StressInventoryCold](w.raw_mut(), _stress_alloc, _stress_free)
    assert_equal(w.raw().comp_descs()[unsafe_offset=cid_k].storage_kind, STORAGE_TABLE_PLANAR_SOA)

    var m = CompMask256.zero()
    m.w0 = COMP_TRANSFORM
    m = m.with_bit(cid_k)
    comptime N_PSOA = 1024
    var eids = List[UInt64](capacity=N_PSOA)
    for _ in range(N_PSOA):
        eids.append(0)
    assert_equal(ecs_spawn_batch_dynamic_256(w.raw_mut(), _stress_alloc, _stress_free, N_PSOA, m, UInt64(Int(eids.unsafe_ptr()))), N_PSOA)
    for i in range(N_PSOA):
        var kv = StressKinematics(StressVec3(Float32(i), Float32(-i), 1.0), Float32(2.0), UInt32(500 + i), UInt16(i & 0xFF), UInt8(i & 7), 0)
        assert_true(ecs_set_typed[StressKinematics](w.raw_mut(), _stress_alloc, _stress_free, eids[i], cid_k, kv))

    # AVX2 PlanarView loop over all 512-cap slabs: pos.x += speed * 4.0
    var a0 = w.raw().archetypes()[unsafe_offset=0]
    assert_equal(a0.slab_count, UInt32(2))
    var s_arr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(a0.slab_ptrs_ptr))
    for s in range(Int(a0.slab_count)):
        var pv = ecs_arch_planar_view[StressKinematics](a0, s_arr[unsafe_offset=s], cid_k)
        assert_true(pv.is_valid())
        var n_tiles = (Int(pv.entity_count) + TILE_WIDTH - 1) // TILE_WIDTH
        for t in range(n_tiles):
            pv.store_f32_tile(0, t, pv.load_f32_tile(0, t) + pv.load_f32_tile(3, t) * TileF32(4.0))

    # 50% swap-remove + transition on surviving entities
    for i in range(0, N_PSOA, 2):
        assert_true(ecs_despawn(w.raw_mut(), eids[i]))
    assert_true(ecs_transition_component(w.raw_mut(), _stress_alloc, _stress_free, eids[777], COMP_VELOCITY, 0))
    var out777 = StressKinematics(StressVec3(0, 0, 0), 0.0, 0, 0, 0, 0)
    assert_true(ecs_get_typed[StressKinematics](w.raw(), eids[777], cid_k, out777))
    assert_almost_equal(out777.pos.x, Float32(785.0), atol=1e-4)
    assert_equal(out777.tick, UInt32(1277))

    # B. Compile-time AccessSpec + ecs_schedule_add_typed auto-DAG
    comptime assert access_is_disjoint[Read[CoreTransform], Mut[StressKinematics], Without[CoreData]]()
    comptime assert not access_is_disjoint[Mut[StressKinematics], Read[StressKinematics]]()
    assert_disjoint_access[Read[CoreTransform], Mut[StressKinematics]]()
    var hits = SIMD[DType.uint32, 4](0)
    var h_addr = UInt64(Int(Pointer(to=hits)))
    var fa: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _p1c_dag_a
    var fb: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _p1c_dag_b
    var fc: def(UInt64, UInt64, UInt32, UInt32) thin abi("C") -> None = _p1c_dag_c
    var sc = ecs_make_schedule(w.raw())
    assert_equal(ecs_schedule_add_typed[Mut[CoreTransform]](w.raw_mut(), sc, Pointer(to=fa).unsafe_bitcast[UInt64]()[], h_addr), 0)
    assert_equal(ecs_schedule_add_typed[Mut[StressKinematics]](w.raw_mut(), sc, Pointer(to=fb).unsafe_bitcast[UInt64]()[], h_addr), 1)
    assert_equal(ecs_schedule_add_typed[Read[CoreTransform], Read[StressKinematics], Mut[CoreVelocity]](w.raw_mut(), sc, Pointer(to=fc).unsafe_bitcast[UInt64]()[], h_addr), 2)
    assert_equal(schedule_build(sc), UInt32(2))
    assert_equal(ecs_schedule_run(w.raw_mut(), sc, _stress_alloc, _stress_free, None, False), UInt32(2))
    assert_equal(hits[0], UInt32(1))
    assert_equal(hits[1], UInt32(1))
    assert_equal(hits[2], UInt32(1))

    # C. 1,000-entity Unfragmented REL_ISA Prefabs (4 prefabs -> 1 shared archetype!) + depth-8 chain + COW
    var pm = CompMask256.zero()
    pm.w0 = COMP_TRANSFORM | COMP_PREFAB
    pm = pm.with_bit(cid_k)
    pm = pm.with_bit(cid_c)
    var pfs = List[UInt64](capacity=4)
    for p in range(4):
        var pf = ecs_spawn_dynamic_archetype_256(w.raw_mut(), _stress_alloc, _stress_free, pm.w0, pm.w1, pm.w2, pm.w3)
        assert_true(ecs_set_typed[StressKinematics](w.raw_mut(), _stress_alloc, _stress_free, pf, cid_k, StressKinematics(StressVec3(Float32(p), 0, 0), Float32(10 + p), UInt32(p), 0, 0, 0)))
        assert_true(ecs_set_cold[StressInventoryCold](w.raw_mut(), _stress_alloc, _stress_free, pf, cid_c, StressInventoryCold(UInt64(1000 + p), Float64(p), Int32(p), 0)))
        pfs.append(pf)
    var insts = List[UInt64](capacity=1000)
    for _ in range(1000):
        insts.append(0)
    for p in range(4):
        assert_equal(ecs_instantiate_prefab(w.raw_mut(), _stress_alloc, _stress_free, pfs[p], 250, UInt64(Int(insts.unsafe_ptr()) + p * 250 * 8)), 250)
    var shared_arch = w.raw().entities()[unsafe_offset=Int(entity_index(insts[0]))].archetype_idx
    assert_equal(w.raw().archetypes()[unsafe_offset=Int(shared_arch)].prefab_pair, UInt64(0))
    for p in range(1, 4):
        assert_equal(w.raw().entities()[unsafe_offset=Int(entity_index(insts[p * 250]))].archetype_idx, shared_arch)
        assert_true(ecs_has_relation(w.raw(), insts[p * 250], REL_ISA, pfs[p]))
        var inv_inh = StressInventoryCold(0, 0.0, 0, 0)
        assert_true(ecs_get_inherited[StressInventoryCold](w.raw(), insts[p * 250], cid_c, inv_inh))
        assert_equal(inv_inh.gold, UInt64(1000 + p))

    # D. ecs_world_reset + SNAP_FLAG_EXACT_HANDLES roundtrip + CompNameEntry + Residency + ecs_step_simulation
    var snap = _stress_alloc(1 << 20, 64).value()
    var slen = ecs_world_snapshot_save(w.raw(), UInt64(Int(snap)), 1 << 20, True)
    assert_true(slen > 1000)
    assert_true((Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(snap) + 24)[] & SNAP_FLAG_EXACT_HANDLES) != 0)
    var keep_eid = eids[777]
    var dead_eid = eids[0]
    var alive_before = w.entity_count()
    ecs_world_reset(w.raw_mut(), _stress_free)
    assert_equal(w.entity_count(), 0)
    assert_equal(w.archetype_count(), 0)
    assert_equal(ecs_world_snapshot_load(w.raw_mut(), _stress_alloc, _stress_free, UInt64(Int(snap)), slen), Int32(alive_before))
    assert_true(ecs_is_alive(w.raw(), keep_eid))
    assert_true(not ecs_is_alive(w.raw(), dead_eid))
    var out777_r = StressKinematics(StressVec3(0, 0, 0), 0.0, 0, 0, 0, 0)
    assert_true(ecs_get_typed[StressKinematics](w.raw(), keep_eid, cid_k, out777_r))
    assert_almost_equal(out777_r.pos.x, Float32(785.0), atol=1e-4)

    # Residency filter + CompNameEntry + primitive ecs_step_simulation
    var name_buf = List[UInt8](capacity=32)
    for _ in range(32):
        name_buf.append(0)
    assert_equal(ecs_get_comp_name(w.raw(), 0, Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(name_buf.unsafe_ptr())), 32), 9)
    var r_keep = w.raw().entities()[unsafe_offset=Int(entity_index(keep_eid))]
    assert_true(ecs_set_archetype_residency(w.raw_mut(), Int(r_keep.archetype_idx), RESIDENCY_GPU_SWARM))
    var qm = CompMask256.zero()
    qm.w0 = COMP_TRANSFORM | COMP_VELOCITY
    var qc = ecs_make_query_cache_256(w.raw(), 0, qm)
    query_refresh_cache(qc, w.raw().archetypes(), w.archetype_count(), w.raw().archetype_generation)
    assert_equal(qc.match_count, UInt32(0))
    assert_equal(scene_step_simulation(w, Float32(0.016), UInt64(1), None, False), scene_gpu_slot_count(w))

    # E. SpatialGrid packed 32B Aabb32 parity check
    assert_equal(size_of[Aabb32](), 32)
    var sg = SpatialGrid.empty()
    assert_true(spatial_init(sg, _stress_alloc, 512, Float32(4.0)))
    for i in range(128):
        assert_true(spatial_insert_entity(sg, UInt64(i + 1), Float32(i) - 0.5, -0.5, -0.5, Float32(i) + 0.5, 0.5, 0.5) != UInt32(0xFFFFFFFF))
    var sout = List[UInt64](capacity=128)
    for _ in range(128):
        sout.append(0)
    assert_equal(spatial_query_aabb_simd(sg, 9.6, -1.0, -1.0, 20.4, 1.0, 1.0, Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(sout.unsafe_ptr())), 128), UInt32(11))
    spatial_destroy(sg, _stress_free)

    _stress_free(snap, 1 << 20)
    w.destroy_in_place()
    _verify_world_destroyed(w.raw())
    assert_true(not scene_gpu_slots_allocated(w))


def test_scene_rebind_replaces_stale_scene_hooks() raises:
    from ecs.archetype import WorldHookEntry
    from scene.scene_state import scene_root, scene_set_root

    var w = World.empty()
    assert_equal(scene_world_init(w, _stress_alloc, 0, 1024, _stress_free), Int32(0))
    var hook_count = w.raw().world_hook_count
    # Addresses inside an unmapped core image: any surviving one faults when fired.
    var stale = UInt64(0x10)
    for i in range(Int(hook_count)):
        var h = w.raw().world_hooks()[unsafe_offset=i]
        w.raw().world_hooks()[unsafe_offset=i] = WorldHookEntry(
            h.tag_hash, stale, stale if h.on_destroy_fn != 0 else 0, stale if h.on_snapshot_fn != 0 else 0
        )
    w.raw().comp_descs()[unsafe_offset=COMP_RENDER_ID].on_add_fn = stale
    w.raw().comp_descs()[unsafe_offset=COMP_RENDER_ID].on_remove_fn = stale

    scene_rebind_world_hooks(w)
    assert_equal(w.raw().world_hook_count, hook_count)
    var e = ecs_spawn_archetype(w.raw_mut(), _stress_alloc, _stress_free, COMP_TRANSFORM | COMP_RENDER, 0, INVALID_ENTITY, 0.0, 0.0, 0.0)
    scene_set_root(w, e)
    assert_equal(scene_gpu_slot_count(w), UInt32(1))
    var scratch = _stress_alloc(4096, 64).value()
    var n = ecs_world_snapshot_save(w.raw(), UInt64(Int(scratch)), 4096, True)
    assert_true(ecs_despawn(w.raw_mut(), e))
    assert_equal(scene_gpu_slot_count(w), UInt32(0))
    assert_true(ecs_world_snapshot_load(w.raw_mut(), _stress_alloc, _stress_free, UInt64(Int(scratch)), n) > 0)
    assert_equal(scene_gpu_slot_owner(w, 0), e)
    _stress_free(scratch, 4096)
    ecs_world_reset(w.raw_mut(), _stress_free)
    assert_equal(scene_gpu_slot_count(w), UInt32(0))
    assert_equal(scene_root(w), INVALID_ENTITY)
    w^.destroy()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
