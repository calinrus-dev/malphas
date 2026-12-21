from std.memory import OpaquePointer
from std.bit import count_trailing_zeros
from std.sys import size_of
from ecs.types import AllocPagesFn, DispatchJobsFn, FreePagesFn
from ecs.registry import (
    STORAGE_TABLE_BLOB,
    STORAGE_TABLE_COLD,
    STORAGE_TABLE_PLANAR_SOA,
    STORAGE_SPARSE_SET,
    MAX_COMPONENTS,
    SystemRunFn,
    SystemNode,
    EventRecord,
    ScheduleWaveDispatchCtx,
    EcsSchedule,
    _job_run_schedule_wave,
    schedule_build,
)
from ecs.sparse_rel import INVALID_SPARSE_SLOT
from ecs.slab import (
    SLAB_FLAG_DIRECT_PAL,
    SLAB_FLAG_COLD_DIRECT_PAL,
    COMP_VELOCITY,
    COL_LOCAL_X,
    COL_LOCAL_Y,
    COL_LOCAL_Z,
    COL_WORLD_X,
    COL_WORLD_Y,
    COL_WORLD_Z,
    COL_SCALE_X,
    COL_SCALE_Y,
    COL_SCALE_Z,
    slab_header,
    slab_has_col,
    slab_col_f32,
    slab_mark_all_epochs,
)
from ecs.archetype import (
    INVALID_ENTITY,
    ARCH_HASH_SLOTS,
    MAX_DEPTH_LEVELS,
    MAX_WORKERS,
    CMDS_PER_WORKER,
    CMD_PAYLOAD_BYTES_PER_WORKER,
    CMD_DESPAWN,
    CMD_ADD_COMP,
    CMD_REMOVE_COMP,
    CMD_SET_POS,
    CMD_SPAWN,
    CMD_REPARENT,
    CMD_DESPAWN_RECURSIVE,
    CMD_SET_BLOB,
    CMD_SET_SPARSE,
    CMD_ADD_RELATION,
    CMD_REMOVE_RELATION,
    CMD_SEND_EVENT,
    HierarchyNode,
    DeferredCommand,
    entity_index,
    pair_target_id,
)
from ecs.query import (
    INTEGRATE_DEMO, INTEGRATE_LINEAR,
    SYS_INTEGRATE_READ,
    SYS_INTEGRATE_WRITE,
    SYS_PROPAGATE_READ,
    SYS_PROPAGATE_WRITE,
    SYS_GPU_FLUSH_READ,
    SYS_GPU_FLUSH_WRITE,
    can_run_in_parallel,
    system_integrate_velocity_parallel,
)
from ecs.world_core import (
    OFF_SCHEDULE_SYSTEMS,
    OFF_SCHEDULE_ORDER,
    OFF_SCHEDULE_STARTS,
    OFF_SCHEDULE_CTX,
    POOL_CMDS_BYTES,
    POOL_CMD_PAYLOAD_BYTES,
    MAX_SLAB_SCRATCH,
    SLAB_ARENA_BLOCK_BYTES,
    PREFAB_MONOLITH,
    PREFAB_AMBER,
    PREFAB_EMERALD,
    PREFAB_PEDESTAL,
    PREFAB_WALL_CRIMSON,
    PREFAB_WALL_TEAL,
    PREFAB_WALL_BACK,
    PREFAB_COLUMN,
    PREFAB_LIGHT_CANOPY,
    PREFAB_CHROME_ORB,
    PREFAB_GOLD_ORB,
    EntityTelemetry,
    EcsWorld,
    _alloc_raw,
    _round_page_4k,
    _zero_u64_aligned,
    _copy_raw_bytes,
    _zero_raw_bytes,
    ecs_advance_epoch,
    ecs_is_alive,
)
from ecs.world_storage import (
    ecs_send_event,
    ecs_set_sparse_component,
    ecs_add_relation,
    ecs_remove_relation,
)
from ecs.world_hierarchy import ecs_reparent, ecs_propagate_waves
from ecs.world_spawn import (
    ecs_spawn_archetype,
    ecs_spawn_from_prefab,
)
from ecs.world_mutate import (
    ecs_despawn,
    ecs_despawn_recursive,
    ecs_set_dynamic_blob,
    ecs_transition_comp_id,
    ecs_set_local_pos,
)


# =========================================================================
# Thread-Safe Lock-Free 16-Worker Command Buffers + Payload Arena + Merge
# =========================================================================
def ecs_ensure_cmd_buffers(mut world: EcsWorld, alloc_fn: AllocPagesFn) -> Bool:
    if world.cmds_ptr == 0:
        world.cmds_ptr = _alloc_raw(alloc_fn, POOL_CMDS_BYTES)
        if world.cmds_ptr == 0:
            return False
    if world.cmd_payload_ptr == 0:
        world.cmd_payload_ptr = _alloc_raw(alloc_fn, POOL_CMD_PAYLOAD_BYTES)
        if world.cmd_payload_ptr == 0:
            return False
    return True


@always_inline
def ecs_cmd_push_worker(
    mut world: EcsWorld,
    worker_id: Int,
    op: UInt32,
    entity_id: UInt64,
    comp_id: UInt32,
    aux_u64: UInt64 = 0,
    x: Float32 = 0.0,
    y: Float32 = 0.0,
    z: Float32 = 0.0,
    extra_u64: UInt64 = 0,
    payload_len: UInt32 = 0,
) -> Bool:
    """
    Lock-free thread-safe deferred command push into worker_id's private command ring (0..15)
    with 64B-padded per-worker counters eliminating both data races and false sharing.
    """
    if world.cmds_ptr == 0:
        return False
    var wid = worker_id & (MAX_WORKERS - 1)
    var cnt_p = world.worker_cmd_count_ptr(wid)
    var n = Int(cnt_p[])
    if n >= CMDS_PER_WORKER:
        return False
    world.worker_cmds(wid)[unsafe_offset=n] = DeferredCommand(
        op, comp_id, entity_id, aux_u64, extra_u64, x, y, z, payload_len
    )
    cnt_p[] = UInt32(n + 1)
    return True


@always_inline
def ecs_cmd_push_blob_worker(
    mut world: EcsWorld,
    worker_id: Int,
    entity_id: UInt64,
    comp_id: Int,
    data_addr: UInt64,
    size_bytes: Int,
) -> Bool:
    """Lock-free worker deferred write for any hot (BLOB/PLANAR_SOA) or cold (COLD) component."""
    if world.cmds_ptr == 0 or world.cmd_payload_ptr == 0 or size_bytes <= 0 or comp_id < 64 or comp_id >= MAX_COMPONENTS:
        return False
    var cd = world.comp_descs()[unsafe_offset=comp_id]
    if cd.name_hash == 0 or (
        cd.storage_kind != STORAGE_TABLE_BLOB
        and cd.storage_kind != STORAGE_TABLE_COLD
        and cd.storage_kind != STORAGE_TABLE_PLANAR_SOA
    ):
        return False
    var wid = worker_id & (MAX_WORKERS - 1)
    var cnt_p = world.worker_cmd_count_ptr(wid)
    var n = Int(cnt_p[])
    if n >= CMDS_PER_WORKER:
        return False
    var pay_p = world.worker_payload_used_ptr(wid)
    var off = (Int(pay_p[]) + 7) & ~7
    if off + size_bytes > CMD_PAYLOAD_BYTES_PER_WORKER:
        return False
    var dst = world.worker_payload_base(wid) + UInt64(off)
    if data_addr != 0:
        _copy_raw_bytes(dst, data_addr, size_bytes)
    else:
        _zero_raw_bytes(dst, size_bytes)
    pay_p[] = UInt32(off + size_bytes)
    world.worker_cmds(wid)[unsafe_offset=n] = DeferredCommand(
        CMD_SET_BLOB, UInt32(comp_id), entity_id, 0, UInt64(off), 0.0, 0.0, 0.0, UInt32(size_bytes)
    )
    cnt_p[] = UInt32(n + 1)
    return True


@always_inline
def ecs_cmd_push_sparse_worker(
    mut world: EcsWorld,
    worker_id: Int,
    entity_id: UInt64,
    comp_id: Int,
    data_addr: UInt64,
    size_bytes: Int,
) -> Bool:
    """Lock-free worker deferred write for Non-fragmenting SparsePool components (bounds-checked)."""
    if world.cmds_ptr == 0 or world.cmd_payload_ptr == 0 or size_bytes <= 0 or comp_id < 64 or comp_id >= MAX_COMPONENTS:
        return False
    var cd = world.comp_descs()[unsafe_offset=comp_id]
    if cd.name_hash == 0 or cd.storage_kind != STORAGE_SPARSE_SET or cd.sparse_pool_idx < 0:
        return False
    var pool = world.sparse_pools()[unsafe_offset=Int(cd.sparse_pool_idx)]
    if pool.active == 0 or size_bytes < Int(pool.elem_bytes):
        return False
    var wid = worker_id & (MAX_WORKERS - 1)
    var cnt_p = world.worker_cmd_count_ptr(wid)
    var n = Int(cnt_p[])
    if n >= CMDS_PER_WORKER:
        return False
    var pay_p = world.worker_payload_used_ptr(wid)
    var off = (Int(pay_p[]) + 7) & ~7
    if off + size_bytes > CMD_PAYLOAD_BYTES_PER_WORKER:
        return False
    var dst = world.worker_payload_base(wid) + UInt64(off)
    if data_addr != 0:
        _copy_raw_bytes(dst, data_addr, size_bytes)
    else:
        _zero_raw_bytes(dst, size_bytes)
    pay_p[] = UInt32(off + size_bytes)
    world.worker_cmds(wid)[unsafe_offset=n] = DeferredCommand(
        CMD_SET_SPARSE, UInt32(comp_id), entity_id, 0, UInt64(off), 0.0, 0.0, 0.0, UInt32(size_bytes)
    )
    cnt_p[] = UInt32(n + 1)
    return True


@always_inline
def ecs_cmd_push_relation_worker(
    mut world: EcsWorld,
    worker_id: Int,
    is_remove: Bool,
    source_entity: UInt64,
    rel_id: UInt32,
    target_entity: UInt64,
    payload_u32: UInt32 = 0,
) -> Bool:
    """Lock-free worker deferred M:N relation add or remove."""
    var op = CMD_REMOVE_RELATION if is_remove else CMD_ADD_RELATION
    return ecs_cmd_push_worker(
        world, worker_id, op, source_entity, rel_id, target_entity, 0.0, 0.0, 0.0, 0, payload_u32
    )


@always_inline
def ecs_cmd_push_event_worker(
    mut world: EcsWorld,
    worker_id: Int,
    channel_id: Int,
    ev: EventRecord,
) -> Bool:
    """Lock-free worker deferred pull-event emission."""
    return ecs_cmd_push_worker(
        world, worker_id, CMD_SEND_EVENT, ev.entity_a, UInt32(channel_id),
        ev.entity_b, ev.f0, ev.f1, 0.0, ev.payload_u64, 0,
    )


@always_inline
def ecs_cmd_push(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    op: UInt32,
    entity_id: UInt64,
    comp_bit: UInt64,
    x: Float32 = 0.0,
    y: Float32 = 0.0,
    z: Float32 = 0.0,
) -> Bool:
    if not ecs_ensure_cmd_buffers(world, alloc_fn):
        return False
    var cid = UInt32(count_trailing_zeros(comp_bit)) if comp_bit != 0 else UInt32(0)
    return ecs_cmd_push_worker(world, 0, op, entity_id, cid, comp_bit, x, y, z)


def ecs_cmd_flush(mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> UInt32:
    """Deterministic barrier merge across workers 0..15 in strict (worker_id, seq) order."""
    if world.cmds_ptr == 0:
        return 0
    var total: UInt32 = 0
    for wid in range(MAX_WORKERS):
        var cnt_p = world.worker_cmd_count_ptr(wid)
        var n = Int(cnt_p[])
        if n == 0:
            continue
        var cmds = world.worker_cmds(wid)
        var pay_base = world.worker_payload_base(wid)
        for i in range(n):
            var c = cmds[unsafe_offset=i]
            if c.op == CMD_DESPAWN:
                _ = ecs_despawn(world, c.entity_id)
            elif c.op == CMD_DESPAWN_RECURSIVE:
                _ = ecs_despawn_recursive(world, c.entity_id)
            elif c.op == CMD_ADD_COMP:
                _ = ecs_transition_comp_id(world, alloc_fn, free_fn, c.entity_id, Int(c.comp_id), 0)
            elif c.op == CMD_REMOVE_COMP:
                _ = ecs_transition_comp_id(world, alloc_fn, free_fn, c.entity_id, Int(c.comp_id), 1)
            elif c.op == CMD_SET_POS:
                ecs_set_local_pos(world, c.entity_id, c.x, c.y, c.z)
            elif c.op == CMD_SPAWN:
                _ = ecs_spawn_archetype(world, alloc_fn, free_fn, c.aux_u64, 0, INVALID_ENTITY, c.x, c.y, c.z)
            elif c.op == CMD_REPARENT:
                _ = ecs_reparent(world, alloc_fn, free_fn, c.entity_id, c.aux_u64)
            elif c.op == CMD_SET_BLOB:
                if (
                    world.cmd_payload_ptr != 0
                    and c.payload_len > 0
                    and c.extra_u64 <= UInt64(CMD_PAYLOAD_BYTES_PER_WORKER)
                    and UInt64(c.payload_len) <= UInt64(CMD_PAYLOAD_BYTES_PER_WORKER) - c.extra_u64
                ):
                    _ = ecs_set_dynamic_blob(
                        world, alloc_fn, free_fn, c.entity_id, Int(c.comp_id),
                        pay_base + c.extra_u64, Int(c.payload_len),
                    )
            elif c.op == CMD_SET_SPARSE:
                var s_cid = Int(c.comp_id)
                if world.cmd_payload_ptr != 0 and s_cid >= 64 and s_cid < MAX_COMPONENTS:
                    var s_cd = world.comp_descs()[unsafe_offset=s_cid]
                    if s_cd.storage_kind == STORAGE_SPARSE_SET and s_cd.sparse_pool_idx >= 0:
                        var s_pool = world.sparse_pools()[unsafe_offset=Int(s_cd.sparse_pool_idx)]
                        var need_b = UInt64(s_pool.elem_bytes)
                        if (
                            s_pool.active != 0
                            and UInt64(c.payload_len) >= need_b
                            and c.extra_u64 <= UInt64(CMD_PAYLOAD_BYTES_PER_WORKER)
                            and need_b <= UInt64(CMD_PAYLOAD_BYTES_PER_WORKER) - c.extra_u64
                        ):
                            _ = ecs_set_sparse_component(
                                world, alloc_fn, free_fn, c.entity_id, s_cid,
                                pay_base + c.extra_u64,
                            )
            elif c.op == CMD_ADD_RELATION:
                _ = ecs_add_relation(world, alloc_fn, free_fn, c.entity_id, c.comp_id, c.aux_u64, c.payload_len)
            elif c.op == CMD_REMOVE_RELATION:
                _ = ecs_remove_relation(world, c.entity_id, c.comp_id, c.aux_u64)
            elif c.op == CMD_SEND_EVENT:
                _ = ecs_send_event(world, Int(c.comp_id), EventRecord(c.entity_id, c.aux_u64, c.extra_u64, c.x, c.y))
            total += 1
        cnt_p[] = 0
        world.worker_payload_used_ptr(wid)[] = 0
    return total


# =========================================================================
# Automatic Parallel DAG System Schedule Executor
# =========================================================================
def ecs_make_schedule(world: EcsWorld) -> EcsSchedule:
    return EcsSchedule(
        world.archetypes_ptr + UInt64(OFF_SCHEDULE_SYSTEMS),
        world.archetypes_ptr + UInt64(OFF_SCHEDULE_ORDER),
        world.archetypes_ptr + UInt64(OFF_SCHEDULE_STARTS),
        world.archetypes_ptr + UInt64(OFF_SCHEDULE_CTX),
        0, 0, 0, 0,
    )


def ecs_schedule_run(
    mut world: EcsWorld,
    mut sched: EcsSchedule,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    dispatch_jobs: Optional[DispatchJobsFn],
    has_dispatch: Bool,
) -> UInt32:
    """Executes all scheduled DAG waves with deterministic command barriers.

    - Conflict-free multi-system waves run concurrently over host_dispatch_jobs (<=4 C ABI args)
    - Deterministic per-worker command flush executes between waves automatically
    - Updates each system's independent last_run_epoch for non-destructive Change Detection
    """
    if sched.built == 0:
        _ = schedule_build(sched)
    if sched.wave_count == 0:
        return 0
    var cur_epoch = ecs_advance_epoch(world)
    var w_addr = UInt64(Int(Pointer(to=world)))
    var sys_arr = Pointer[SystemNode, MutUntrackedOrigin](unsafe_from_address=Int(sched.systems_ptr))
    var order = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(sched.wave_order_ptr))
    var starts = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(sched.wave_starts_ptr))
    var dctx = Pointer[ScheduleWaveDispatchCtx, MutUntrackedOrigin](unsafe_from_address=Int(sched.dispatch_ctx_ptr))

    for w in range(Int(sched.wave_count)):
        var w_start = Int(starts[unsafe_offset=w])
        var w_end = Int(starts[unsafe_offset=w + 1])
        var w_len = w_end - w_start
        if w_len <= 0:
            continue
        if w_len == 1 or not has_dispatch or not dispatch_jobs:
            for k in range(w_start, w_end):
                var s_idx = Int(order[unsafe_offset=k])
                var node = sys_arr[unsafe_offset=s_idx]
                if node.enabled != 0 and node.fn_addr != 0:
                    var fp = Pointer(to=node.fn_addr).unsafe_bitcast[SystemRunFn]()[]
                    fp(w_addr, node.ctx_addr, 0, node.last_run_epoch)
        else:
            dctx[] = ScheduleWaveDispatchCtx(w_addr, sched.systems_ptr, sched.wave_order_ptr, UInt32(w_start), UInt32(w_len))
            var fn_ptr: def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None = _job_run_schedule_wave
            var fn_addr = UInt64(Int(Pointer(to=fn_ptr).unsafe_bitcast[UInt64]()[]))
            dispatch_jobs.value()(fn_addr, sched.dispatch_ctx_ptr, UInt32(w_len), 1)
        for k in range(w_start, w_end):
            var s_idx = Int(order[unsafe_offset=k])
            var node = sys_arr[unsafe_offset=s_idx]
            node.last_run_epoch = cur_epoch
            sys_arr[unsafe_offset=s_idx] = node
        if world.cmds_ptr != 0:
            _ = ecs_cmd_flush(world, alloc_fn, free_fn)
    return sched.wave_count


# =========================================================================
# Telemetry, Scene Helpers & Engine Step Integration
# =========================================================================
def ecs_get_telemetry(world: EcsWorld, entity_id: UInt64) -> EntityTelemetry:
    if not ecs_is_alive(world, entity_id):
        return EntityTelemetry(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    var rec = world.entities()[unsafe_offset=Int(entity_index(entity_id))]
    var s = rec.slab_ptr
    var r = Int(rec.row_in_slab)
    var hdr = slab_header(s)[]
    var arch = world.archetypes()[unsafe_offset=Int(rec.archetype_idx)]
    var has_vel: UInt32 = 1 if (hdr.comp_mask & COMP_VELOCITY) != 0 else 0
    var lx = slab_col_f32(s, COL_LOCAL_X)[unsafe_offset=r] if slab_has_col(hdr, COL_LOCAL_X) else Float32(0.0)
    var ly = slab_col_f32(s, COL_LOCAL_Y)[unsafe_offset=r] if slab_has_col(hdr, COL_LOCAL_Y) else Float32(0.0)
    var lz = slab_col_f32(s, COL_LOCAL_Z)[unsafe_offset=r] if slab_has_col(hdr, COL_LOCAL_Z) else Float32(0.0)
    var wx = slab_col_f32(s, COL_WORLD_X)[unsafe_offset=r] if slab_has_col(hdr, COL_WORLD_X) else lx
    var wy = slab_col_f32(s, COL_WORLD_Y)[unsafe_offset=r] if slab_has_col(hdr, COL_WORLD_Y) else ly
    var wz = slab_col_f32(s, COL_WORLD_Z)[unsafe_offset=r] if slab_has_col(hdr, COL_WORLD_Z) else lz
    return EntityTelemetry(
        1,
        UInt32(rec.archetype_idx),
        hdr.capacity_bytes,
        UInt32(rec.depth()),
        pair_target_id(arch.prefab_pair),
        has_vel,
        lx, ly, lz, wx, wy, wz,
    )


def ecs_any_editor_dirty(world: EcsWorld) -> Bool:
    var archs = world.archetypes()
    for a in range(Int(world.archetype_count)):
        var cur = archs[unsafe_offset=a].head_slab_ptr
        while cur != 0:
            if slab_header(cur)[].dirty_pos.changed_editor_mask != 0:
                return True
            cur = slab_header(cur)[].next_slab_ptr
    return False


def ecs_clear_all_editor_dirty(mut world: EcsWorld):
    var archs = world.archetypes()
    for a in range(Int(world.archetype_count)):
        var cur = archs[unsafe_offset=a].head_slab_ptr
        while cur != 0:
            slab_header(cur)[].dirty_pos.clear_editor()
            cur = slab_header(cur)[].next_slab_ptr


def ecs_mark_all_sim_dirty(mut world: EcsWorld):
    var archs = world.archetypes()
    for a in range(Int(world.archetype_count)):
        var cur = archs[unsafe_offset=a].head_slab_ptr
        while cur != 0:
            var hdr = slab_header(cur)
            slab_mark_all_epochs(cur, Int(hdr[].entity_count), world.change_epoch)
            cur = hdr[].next_slab_ptr


def ecs_populate_default_scene(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    extra_ring_count: Int = 0,
) -> UInt64:
    var root = ecs_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_PEDESTAL, INVALID_ENTITY, 0.0, -0.05, 0.25)
    world.root_entity_id = root
    var e1 = ecs_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_MONOLITH, root, 0.0, 1.44, -0.42)
    _ = ecs_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_AMBER, root, -2.26, 0.74, 0.20)
    _ = ecs_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_EMERALD, root, 2.22, 0.855, 0.0)

    if extra_ring_count >= 1:
        _ = ecs_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_WALL_CRIMSON, root, -3.72, 2.43, 0.0)
    if extra_ring_count >= 2:
        _ = ecs_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_WALL_TEAL, root, 3.62, 2.43, 0.0)
    if extra_ring_count >= 3:
        _ = ecs_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_WALL_BACK, root, 0.0, 2.43, -3.35)
    if extra_ring_count >= 4:
        _ = ecs_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_LIGHT_CANOPY, root, 0.0, 4.65, -0.40)
    if extra_ring_count >= 5:
        _ = ecs_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_COLUMN, root, -2.52, 2.28, -2.42)
    if extra_ring_count >= 6:
        _ = ecs_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_COLUMN, root, 2.52, 2.28, -2.42)
    if extra_ring_count >= 7:
        _ = ecs_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_CHROME_ORB, root, 0.0, 0.015, -0.35)
    if extra_ring_count >= 8:
        _ = ecs_spawn_from_prefab(world, alloc_fn, free_fn, PREFAB_GOLD_ORB, root, -0.1291, 0.186, -0.35)

    for i in range(8, extra_ring_count):
        var pf_id = UInt32(((i - 8) % 3) + 1)
        var angle = Float32(i) * 0.78539816
        var rx = Float32(-1.8 + Float32((i - 8) % 4) * 1.20)
        var rz = Float32(-0.95 if (i - 8) < 4 else 0.95)
        var ry = Float32(0.55 + Float32(i % 2) * 0.35)
        var child = ecs_spawn_from_prefab(world, alloc_fn, free_fn, pf_id, e1, rx, ry, rz, angle)
        if ecs_is_alive(world, child):
            var rec = world.entities()[unsafe_offset=Int(entity_index(child))]
            var r = Int(rec.row_in_slab)
            slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] = 0.48
            slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] = 0.48
            slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] = 0.48
    return e1


def ecs_spawn_next_workbench_entity(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> UInt64:
    var c = Int(world.spawn_cursor)
    world.spawn_cursor += 1
    var pf_id = UInt32((c % 3) + 1)
    var col = c % 5
    var row = (c // 5) % 4
    var lx = Float32(-2.1 + Float32(col) * 1.05)
    var lz = Float32(-1.35 + Float32(row) * 0.90)
    var ly = Float32(0.52 + Float32((c // 20) % 3) * 0.72)
    var eid = ecs_spawn_from_prefab(world, alloc_fn, free_fn, pf_id, world.root_entity_id, lx, ly, lz, Float32(c) * 0.42)
    if ecs_is_alive(world, eid):
        var rec = world.entities()[unsafe_offset=Int(entity_index(eid))]
        var r = Int(rec.row_in_slab)
        slab_col_f32(rec.slab_ptr, COL_SCALE_X)[unsafe_offset=r] = 0.56
        slab_col_f32(rec.slab_ptr, COL_SCALE_Y)[unsafe_offset=r] = 0.56
        slab_col_f32(rec.slab_ptr, COL_SCALE_Z)[unsafe_offset=r] = 0.56
    return eid


def ecs_world_reset(mut world: EcsWorld, free_fn: FreePagesFn):
    """
    Resets all live entities, slabs, archetypes, hierarchy buckets, sparse entries, and relation edges
    with 0 PAL leaks while preserving registered component schemas, CompPlanarLayouts, CompNameEntries,
    FieldDescs, relation types, prefabs, resources, and camera state (Undo/Redo & Play-in-Editor ready).
    """
    if world.archetypes_ptr == 0:
        return
    var archs = world.archetypes()
    for a in range(Int(world.archetype_count)):
        var arch = archs[unsafe_offset=a]
        var cur = arch.head_slab_ptr
        while cur != 0:
            var hdr = slab_header(cur)[]
            var nxt = hdr.next_slab_ptr
            if hdr.cold_slab_ptr != 0 and (hdr.slab_flags & SLAB_FLAG_COLD_DIRECT_PAL) != 0:
                free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(hdr.cold_slab_ptr)), UInt64(hdr.cold_capacity_bytes))
            if (hdr.slab_flags & SLAB_FLAG_DIRECT_PAL) != 0:
                free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(cur)), UInt64(hdr.capacity_bytes))
            cur = nxt
        if arch.slab_ptrs_ptr != 0 and arch.slab_ptrs_cap > 0:
            var arr_bytes = _round_page_4k(UInt64(Int(arch.slab_ptrs_cap) * 8))
            free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr)), arr_bytes)

    var ret = world.retired_direct_slabs
    while ret != 0:
        var nxt = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ret))[unsafe_offset=0]
        var rbytes = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ret))[unsafe_offset=1]
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(ret)), rbytes)
        ret = nxt
    world.retired_direct_slabs = 0

    var blocks = world.arena_blocks()
    for b in range(Int(world.arena_block_count)):
        var bp = blocks[unsafe_offset=b]
        if bp != 0:
            free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(bp)), SLAB_ARENA_BLOCK_BYTES)
            blocks[unsafe_offset=b] = 0
    world.arena_block_count = 0
    world.arena_cur_ptr = 0
    world.arena_end_ptr = 0
    world.free_slab_1k = 0
    world.free_slab_2k = 0
    world.free_slab_4k = 0
    world.free_slab_16k = 0

    var d_ptrs = world.depth_level_ptrs()
    var d_caps = world.depth_level_caps()
    var d_cnts = world.depth_counts()
    var d_cln = world.depth_clean()
    for d in range(MAX_DEPTH_LEVELS):
        var dp = d_ptrs[unsafe_offset=d]
        if dp != 0:
            var bytes = _round_page_4k(UInt64(Int(d_caps[unsafe_offset=d]) * size_of[HierarchyNode]()))
            free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(dp)), bytes)
            d_ptrs[unsafe_offset=d] = 0
            d_caps[unsafe_offset=d] = 0
        d_cnts[unsafe_offset=d] = 0
        d_cln[unsafe_offset=d] = 1

    var max_e = Int(world.max_entities)
    var pools = world.sparse_pools()
    for sp in range(Int(world.sparse_pool_count)):
        var pool = pools[unsafe_offset=sp]
        if pool.active != 0 and pool.sparse_ptr != 0:
            var sp_arr = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(pool.sparse_ptr))
            for i in range(max_e):
                sp_arr[unsafe_offset=i] = INVALID_SPARSE_SLOT
            pool.count = 0
            pools[unsafe_offset=sp] = pool

    if world.relations.edges_ptr != 0:
        var sh = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.src_head_ptr))
        var th = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.tgt_head_ptr))
        for i in range(Int(world.relations.max_entities)):
            sh[unsafe_offset=i] = -1
            th[unsafe_offset=i] = -1
        world.relations.edge_used = 0
        world.relations.active_edge_count = 0
        world.relations.free_edge_head = -1

    if world.entities_ptr != 0:
        _zero_u64_aligned(world.entities_ptr, world.entities_bytes)
    if world.wave_slots_ptr != 0:
        _zero_raw_bytes(world.wave_slots_ptr, max_e * 4)
    if world.gpu_slot_owners_ptr != 0:
        _zero_raw_bytes(world.gpu_slot_owners_ptr, max_e * 8)
    if world.wave_plan_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(world.wave_plan_ptr)), world.wave_plan_bytes)
        world.wave_plan_ptr = 0
        world.wave_plan_bytes = 0
    world.wave_plan_dirty = 1

    var ah = world.arch_hash()
    for i in range(ARCH_HASH_SLOTS):
        ah[unsafe_offset=i] = -1
    for wid in range(MAX_WORKERS):
        world.worker_cmd_count_ptr(wid)[] = 0
        world.worker_payload_used_ptr(wid)[] = 0

    world.archetype_count = 0
    world.archetype_generation += 1
    world.last_arch_mask_lo = 0
    world.last_arch_mask_hi = 0
    world.last_arch_mask_w2 = 0
    world.last_arch_mask_w3 = 0
    world.last_arch_prefab = 0
    world.last_arch_idx = -1
    world.next_entity_index = 1
    world.free_count = 0
    world.alive_entity_count = 0
    world.active_gpu_count = 0
    world.waves_dirty = 0
    world.root_entity_id = INVALID_ENTITY
    world.spawn_cursor = 0
    world.has_pending_cmds = 0
    world.change_epoch += 1


def ecs_step_simulation(
    mut world: EcsWorld,
    dt_seconds: Float32,
    frame_index: UInt64,
    dispatch_jobs: Optional[DispatchJobsFn],
    has_dispatch: Bool,
    animate_demo: Bool = False,
) -> UInt32:
    """Advances ECS simulation epoch, integrates motion, and propagates depth waves; returns active_gpu_count."""
    comptime assert not can_run_in_parallel[SYS_INTEGRATE_READ, SYS_INTEGRATE_WRITE, SYS_PROPAGATE_READ, SYS_PROPAGATE_WRITE]()
    comptime assert can_run_in_parallel[SYS_GPU_FLUSH_READ, SYS_GPU_FLUSH_WRITE, SYS_GPU_FLUSH_READ, SYS_GPU_FLUSH_WRITE]()

    _ = ecs_advance_epoch(world)
    if frame_index == 0:
        ecs_mark_all_sim_dirty(world)

    if world.sim_running != 0:
        var dt = min(max(dt_seconds, Float32(0.001)), Float32(0.05))
        world.sim_time += dt
        world.last_worker_count = system_integrate_velocity_parallel(
            world.archetypes(),
            Int(world.archetype_count),
            world.job_ctx(),
            world.slab_scratch(),
            MAX_SLAB_SCRATCH,
            dt,
            world.sim_time,
            INTEGRATE_DEMO if animate_demo else INTEGRATE_LINEAR,
            world.change_epoch,
            dispatch_jobs,
            has_dispatch,
        )

    _ = ecs_propagate_waves(world, False)
    return world.active_gpu_count
