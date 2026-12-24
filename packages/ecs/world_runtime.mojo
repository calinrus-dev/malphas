from std.benchmark import keep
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
    slab_header,
    slab_has_col,
    slab_col_f32,
    slab_get_channel_mask,
    slab_clear_channel,
    slab_mark_all_epochs,
    slab_tile_epochs,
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
    ENTITY_GEN_MASK,
    EntityRecord,
    entity_index,
    pair_target_id,
)
from ecs.world_core import (
    POOL_CMDS_BYTES,
    POOL_CMD_PAYLOAD_BYTES,
    SLAB_ARENA_BLOCK_BYTES,
    EntityTelemetry,
    EcsWorld,
    _alloc_raw,
    _round_page_4k,
    _zero_u64_aligned,
    _copy_raw_bytes,
    _zero_raw_bytes,
    _fire_world_hooks_reset,
    ecs_advance_epoch,
    ecs_is_alive,
)
from ecs.world_storage import (
    ecs_send_event,
    ecs_set_sparse_component,
    ecs_add_relation,
    ecs_remove_relation,
    ecs_remove_sparse_component,
)
from ecs.world_hierarchy import ecs_remove_parent, ecs_reparent
from ecs.world_spawn import ecs_spawn_archetype
from ecs.world_despawn import ecs_despawn, ecs_despawn_recursive
from ecs.world_mutate import (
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
    Lock-free thread-safe deferred command push into worker_id's private command ring (0..63)
    with 64B-padded per-worker counters eliminating both data races and false sharing.
    Rejects out-of-range worker_id rather than aliasing onto another worker's slot.
    """
    if world.cmds_ptr == 0 or worker_id < 0 or worker_id >= MAX_WORKERS:
        return False
    var wid = worker_id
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
    if world.cmds_ptr == 0 or world.cmd_payload_ptr == 0 or worker_id < 0 or worker_id >= MAX_WORKERS or size_bytes <= 0 or comp_id < 64 or comp_id >= MAX_COMPONENTS:
        return False
    var cd = world.comp_descs()[unsafe_offset=comp_id]
    if cd.name_hash == 0 or (
        cd.storage_kind != STORAGE_TABLE_BLOB
        and cd.storage_kind != STORAGE_TABLE_COLD
        and cd.storage_kind != STORAGE_TABLE_PLANAR_SOA
    ):
        return False
    var wid = worker_id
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
    if world.cmds_ptr == 0 or world.cmd_payload_ptr == 0 or worker_id < 0 or worker_id >= MAX_WORKERS or size_bytes <= 0 or comp_id < 64 or comp_id >= MAX_COMPONENTS:
        return False
    var cd = world.comp_descs()[unsafe_offset=comp_id]
    if cd.name_hash == 0 or cd.storage_kind != STORAGE_SPARSE_SET or cd.sparse_pool_idx < 0:
        return False
    var pool = world.sparse_pools()[unsafe_offset=Int(cd.sparse_pool_idx)]
    if pool.active == 0 or size_bytes < Int(pool.elem_bytes):
        return False
    var wid = worker_id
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
    """Deterministic barrier merge across workers 0..63 in strict (worker_id, seq) order. Commands wait while a query
    loop is alive."""
    if world.cmds_ptr == 0 or world.readers != 0:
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
                if c.comp_id < UInt32(MAX_COMPONENTS) and world.comp_descs()[unsafe_offset=Int(c.comp_id)].storage_kind == STORAGE_SPARSE_SET:
                    _ = ecs_remove_sparse_component(world, c.entity_id, Int(c.comp_id))
                else:
                    _ = ecs_transition_comp_id(world, alloc_fn, free_fn, c.entity_id, Int(c.comp_id), 1)
            elif c.op == CMD_SET_POS:
                ecs_set_local_pos(world, c.entity_id, c.x, c.y, c.z)
            elif c.op == CMD_SPAWN:
                _ = ecs_spawn_archetype(world, alloc_fn, free_fn, c.aux_u64, 0, INVALID_ENTITY, c.x, c.y, c.z)
            elif c.op == CMD_REPARENT:
                _ = ecs_reparent(world, alloc_fn, free_fn, c.entity_id, c.aux_u64, require_core_comps=False)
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
                if c.comp_id == 0:  # `unrelate[ChildOf]`; relation ids start at 1.
                    _ = ecs_remove_parent(world, alloc_fn, free_fn, c.entity_id, c.aux_u64)
                else:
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
    return EcsSchedule()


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
    - Advances the epoch after each wave, so a system sees what later waves and command flushes write
    """
    if sched.built == 0:
        _ = schedule_build(sched)
    if sched.wave_count == 0:
        return 0
    _ = ecs_advance_epoch(world)
    var w_addr = UInt64(Int(Pointer(to=world)))

    for w in range(Int(sched.wave_count)):
        var w_start = Int(sched.wave_starts[w])
        var w_end = Int(sched.wave_starts[w + 1])
        var w_len = w_end - w_start
        if w_len <= 0:
            continue
        if w_len == 1 or not has_dispatch or not dispatch_jobs:
            for k in range(w_start, w_end):
                var s_idx = Int(sched.wave_order[k])
                var node = sched.systems[s_idx]
                if node.enabled != 0 and node.fn_addr != 0:
                    var fp = Pointer(to=node.fn_addr).unsafe_bitcast[SystemRunFn]()[]
                    fp(w_addr, node.ctx_addr, 0, node.last_run_epoch)
        else:
            var dctx = ScheduleWaveDispatchCtx(
                w_addr, UInt64(Int(Pointer(to=sched.systems))), UInt64(Int(Pointer(to=sched.wave_order))),
                UInt32(w_start), UInt32(w_len),
            )
            var fn_ptr: def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None = _job_run_schedule_wave
            var fn_addr = UInt64(Int(Pointer(to=fn_ptr).unsafe_bitcast[UInt64]()[]))
            dispatch_jobs.value()(fn_addr, UInt64(Int(Pointer(to=dctx))), UInt32(w_len), 1)
            keep(dctx)
        for k in range(w_start, w_end):
            sched.systems[Int(sched.wave_order[k])].last_run_epoch = world.change_epoch
        _ = ecs_advance_epoch(world)
        if world.cmds_ptr != 0:
            _ = ecs_cmd_flush(world, alloc_fn, free_fn)
    return sched.wave_count


# =========================================================================
# Telemetry, Dirty Channels & World Reset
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


def ecs_any_dirty_channel(world: EcsWorld, channel: Int) -> Bool:
    var archs = world.archetypes()
    for a in range(Int(world.archetype_count)):
        var cur = archs[unsafe_offset=a].head_slab_ptr
        while cur != 0:
            var hdr = slab_header(cur)[]
            if slab_get_channel_mask(hdr, channel) != 0:
                return True
            cur = hdr.next_slab_ptr
    return False


def ecs_clear_dirty_channel(mut world: EcsWorld, channel: Int):
    var archs = world.archetypes()
    for a in range(Int(world.archetype_count)):
        var cur = archs[unsafe_offset=a].head_slab_ptr
        while cur != 0:
            slab_clear_channel(cur, channel)
            cur = slab_header(cur)[].next_slab_ptr


def ecs_mark_all_sim_dirty(mut world: EcsWorld):
    var archs = world.archetypes()
    for a in range(Int(world.archetype_count)):
        var cur = archs[unsafe_offset=a].head_slab_ptr
        while cur != 0:
            var hdr = slab_header(cur)
            slab_mark_all_epochs(cur, Int(hdr[].entity_count), world.change_epoch)
            cur = hdr[].next_slab_ptr


def ecs_restart_epochs(mut world: EcsWorld):
    """Restarts the epoch counter before it wraps. Every stamp becomes 1, so readers must drop the ticks they hold."""
    var archs = world.archetypes()
    for a in range(Int(world.archetype_count)):
        var cur = archs[unsafe_offset=a].head_slab_ptr
        while cur != 0:
            var hdr = slab_header(cur)
            hdr[].slab_max_epoch = min(hdr[].slab_max_epoch, UInt32(1))
            hdr[].uniform_epoch = min(hdr[].uniform_epoch, UInt32(1))
            hdr[].cold_max_epoch = min(hdr[].cold_max_epoch, UInt32(1))
            hdr[].cold_uniform_epoch = min(hdr[].cold_uniform_epoch, UInt32(1))
            var stamps = slab_tile_epochs(cur)      # the lanes of every slot and their (max, uniform) pairs
            for i in range(Int(hdr[].epoch_col_bytes) >> 2):
                stamps[unsafe_offset=i] = min(stamps[unsafe_offset=i], UInt32(1))
            cur = hdr[].next_slab_ptr
    for rid in range(Int(world.resource_count)):
        world.resources()[unsafe_offset=rid].changed_epoch = min(world.resources()[unsafe_offset=rid].changed_epoch, UInt32(1))
    world.change_epoch = 2


def ecs_world_reset(mut world: EcsWorld, free_fn: FreePagesFn):
    """
    Resets all live entities, slabs, archetypes, hierarchy buckets, sparse entries, and relation edges
    with 0 PAL leaks while preserving registered component schemas, CompPlanarLayouts, CompNameEntries,
    FieldDescs, relation types, world hooks, resources and entity generations, so handles taken before
    the reset stay dead. Slots are reused in index order. Does nothing while a query loop is alive.
    """
    if world.archetypes_ptr == 0 or world.readers != 0:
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

    # Generations outlive the records: every used slot goes to the free list, so the next handle of a
    # slot differs from the ones already issued. Index 1 is popped first.
    var used = Int(world.next_entity_index) - 1
    if world.entities_ptr != 0:
        var ents = world.entities()
        var gens = world.generations()
        var free = world.free_list()
        for i in range(1, used + 1):
            if ents[unsafe_offset=i].is_alive():
                gens[unsafe_offset=i] = max((gens[unsafe_offset=i] + 1) & ENTITY_GEN_MASK, 1)
            free[unsafe_offset=used - i] = UInt32(i)
        _zero_u64_aligned(world.entities_ptr, UInt64(max_e * size_of[EntityRecord]()))
    if world.wave_slots_ptr != 0:
        _zero_raw_bytes(world.wave_slots_ptr, max_e * 4)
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
    world.free_count = UInt32(used)
    world.alive_entity_count = 0
    world.waves_dirty = 0
    world.has_pending_cmds = 0
    world.change_epoch += 1
    _fire_world_hooks_reset(world, free_fn)
