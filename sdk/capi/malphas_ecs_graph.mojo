"""Slab queries, change tracking, relations, hierarchy, deferred commands and snapshots behind `MecsWorld*`."""

from std.bit import pop_count

from ecs.archetype import CMD_PAYLOAD_BYTES_PER_WORKER, MAX_WORKERS, entity_index, make_entity_id
from ecs.registry import (
    CompMask256,
    MAX_COMPONENTS,
    STORAGE_SPARSE_SET,
)
from ecs.slab import (
    COL_LOCAL_X,
    COL_VEL_X,
    COMP_HIERARCHY,
    COMP_TRANSFORM,
    COMP_WORLD,
    align_up_64,
    slab_blob_col_addr,
    slab_col_entity_ids,
    slab_col_f32,
    slab_has_col,
    slab_header,
    tile_bitmask_all,
)
from ecs.slab_ops import slab_slot_changed_mask, slab_slot_mark_all
from ecs.sparse_rel import RelationEdge, RelationTypeDesc
from ecs.world import ecs_despawn, ecs_despawn_recursive
from ecs.world_core import EcsWorld, ecs_is_alive, ecs_world_destroy, ecs_world_init
from ecs.world_migrate import ecs_copy_registrations
from ecs.world_storage import (
    ecs_add_relation,
    ecs_find_relation_by_hash,
    ecs_has_relation,
    ecs_register_relation,
    ecs_remove_relation,
)
from ecs.world_hierarchy import ecs_propagate_waves
from ecs.world_runtime import ecs_cmd_push_worker, ecs_ensure_cmd_buffers
from ecs.world_spawn import ecs_spawn_batch_dynamic_256, ecs_spawn_dynamic_archetype_256
from ecs.world_snapshot import ecs_world_snapshot_load, ecs_world_snapshot_save
from malphas_ecs_handle import (
    Handle,
    ID_HIERARCHY,
    MECS_ERR_BAD_SNAPSHOT,
    MECS_ERR_CAPACITY,
    MECS_ERR_HIERARCHY,
    MECS_ERR_INVALID_ARGUMENT,
    MECS_ERR_MISSING_COMPONENT,
    MECS_ERR_NOT_REGISTERED,
    MECS_ERR_OUT_OF_MEMORY,
    MECS_ERR_SCHEMA_MISMATCH,
    MECS_ERR_STALE_HANDLE,
    MECS_INVALID_ENTITY,
    MECS_OK,
    add_component,
    builtin_column,
    builtin_lanes,
    copy_bytes,
    ensure_hierarchy,
    entity_mask,
    name_hash_of,
    parent_of,
    pop_component,
    registered,
    remove_component,
    reparent,
    set_component,
    value_bytes,
)

comptime CMD_DESPAWN_C: UInt32 = 1
comptime CMD_DESPAWN_RECURSIVE_C: UInt32 = 2
comptime CMD_ADD_COMPONENT_C: UInt32 = 3
comptime CMD_REMOVE_COMPONENT_C: UInt32 = 4
comptime CMD_SET_COMPONENT_C: UInt32 = 5
comptime CMD_SET_PARENT_C: UInt32 = 6
comptime CMD_ADD_RELATION_C: UInt32 = 7
comptime CMD_REMOVE_RELATION_C: UInt32 = 8

# Relations 1 (is-a) and 2 (child-of) are maintained by instantiation and parenting.
comptime FIRST_USER_RELATION: UInt32 = 3


@fieldwise_init
struct MecsSlabViewC(TrivialRegisterPassable):
    """72-byte C11 ABI mirror of `MecsSlabView` in `sdk/include/malphas_ecs.h`."""
    var entity_ids: UInt64
    var local_x: UInt64
    var local_y: UInt64
    var local_z: UInt64
    var vel_x: UInt64
    var vel_y: UInt64
    var vel_z: UInt64
    var count: UInt32
    var arch_index: UInt32
    var slab_index: UInt32
    var reserved: UInt32


@fieldwise_init
struct MecsQueryC(TrivialRegisterPassable):
    var all0: UInt64; var all1: UInt64; var all2: UInt64; var all3: UInt64
    var any0: UInt64; var any1: UInt64; var any2: UInt64; var any3: UInt64
    var none0: UInt64; var none1: UInt64; var none2: UInt64; var none3: UInt64
    var changed_component: UInt32
    var changed_since: UInt32


@fieldwise_init
struct MecsSparseViewC(TrivialRegisterPassable):
    var entity_ids: UInt64
    var data: UInt64
    var epochs: UInt64
    var count: UInt32
    var stride_bytes: UInt32


@fieldwise_init
struct MecsRelationQueryC(TrivialRegisterPassable):
    var source: UInt64
    var target: UInt64
    var relation: UInt32
    var reserved: UInt32


@fieldwise_init
struct MecsCommandC(TrivialRegisterPassable):
    var op: UInt32
    var component: UInt32
    var entity: UInt64
    var target: UInt64
    var data: UInt64


# =========================================================================
# Slabs, queries and change tracking
# =========================================================================
def _column_f32(slab: UInt64, col: Int) -> UInt64:
    if not slab_has_col(slab_header(slab)[], col):
        return 0
    return UInt64(Int(slab_col_f32(slab, col)))


@always_inline
def fill_view(slab: UInt64, arch_index: Int, slab_index: UInt32) -> MecsSlabViewC:
    # The three lanes of a built-in are adjacent columns and exist together.
    var stride = UInt64(slab_header(slab)[].col_stride_64) << 6
    var pos = _column_f32(slab, COL_LOCAL_X)
    var vel = _column_f32(slab, COL_VEL_X)
    var pos_stride = stride if pos != 0 else UInt64(0)
    var vel_stride = stride if vel != 0 else UInt64(0)
    return MecsSlabViewC(
        UInt64(Int(slab_col_entity_ids(slab))),
        pos,
        pos + pos_stride,
        pos + 2 * pos_stride,
        vel,
        vel + vel_stride,
        vel + 2 * vel_stride,
        UInt32(slab_header(slab)[].entity_count),
        UInt32(arch_index),
        slab_index,
        0,
    )


def resolve_view(w: EcsWorld, view: MecsSlabViewC) -> UInt64:
    """Slab behind a view, or 0 when the view no longer describes this world."""
    if view.arch_index >= w.archetype_count:
        return 0
    var arch_p = w.archetypes().unsafe_offset(Int(view.arch_index))
    if view.slab_index >= arch_p[].slab_count:
        return 0
    # Slabs are only appended and released at the tail, so the array keeps the order of the chain.
    var slab = arch_p[].head_slab_ptr
    if view.slab_index != 0:
        slab = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(arch_p[].slab_ptrs_ptr))[unsafe_offset=Int(view.slab_index)]
    return slab if UInt64(Int(slab_col_entity_ids(slab))) == view.entity_ids else UInt64(0)


def _epoch_slot(w: EcsWorld, arch_index: Int, cid: Int) -> Int:
    """Change-epoch lane of `cid` in an archetype, or -1. Planar built-ins and tags share lane 0."""
    var arch_p = w.archetypes().unsafe_offset(arch_index)
    if not arch_p[].mask256().has(cid):
        return -1
    if cid < 64:
        return 0
    return arch_p[].find_blob_slot(UInt8(cid))


def changed_tiles(w: EcsWorld, view: MecsSlabViewC, cid: Int, since: UInt32) -> UInt64:
    var slab = resolve_view(w, view)
    if slab == 0 or not registered(w, cid):
        return 0
    var slot = _epoch_slot(w, Int(view.arch_index), cid)
    if slot < 0:
        return 0
    return slab_slot_changed_mask(slab, slab_header(slab)[], slot, since)


def mark_changed(mut w: EcsWorld, view: MecsSlabViewC, cid: Int) -> Int32:
    var slab = resolve_view(w, view)
    if slab == 0:
        return MECS_ERR_INVALID_ARGUMENT
    if not registered(w, cid):
        return MECS_ERR_NOT_REGISTERED
    var slot = _epoch_slot(w, Int(view.arch_index), cid)
    if slot < 0:
        return MECS_ERR_MISSING_COMPONENT
    slab_slot_mark_all(slab, slot, Int(slab_header(slab)[].entity_count), w.change_epoch)
    return MECS_OK


def slab_column(w: EcsWorld, view: MecsSlabViewC, cid: Int, field: Int) -> UInt64:
    var slab = resolve_view(w, view)
    if slab == 0 or not registered(w, cid) or field < 0:
        return 0
    if cid < 64:
        var has_cid = w.archetypes().unsafe_offset(Int(view.arch_index))[].mask256().has(cid)
        if not has_cid or field >= builtin_lanes(cid) or value_bytes(w, cid) == 0:
            return 0
        return _column_f32(slab, builtin_column(cid) + field)
    var arch_p = w.archetypes().unsafe_offset(Int(view.arch_index))
    var b_slot = arch_p[].find_blob_slot(UInt8(cid))
    if b_slot < 0:
        return 0
    var hdr = slab_header(slab)[]
    var base = slab_blob_col_addr(slab, hdr, b_slot, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask)
    if ((arch_p[].blob_planar_mask >> UInt32(b_slot)) & 1) == 0:
        return base if field == 0 else UInt64(0)
    var lay = w.comp_planar_layouts()[unsafe_offset=cid]
    if field >= Int(lay.leaf_count):
        return 0
    for k in range(field):
        base += UInt64(align_up_64(Int(hdr.entity_capacity) * Int(lay.leaf_sizes[k])))
    return base


def query_slabs(w: EcsWorld, q: MecsQueryC, out_addr: UInt64, max_views: UInt32) -> Int32:
    """Total number of matching nonempty slabs. Writes at most `max_views` of them."""
    var need = CompMask256(q.all0, q.all1, q.all2, q.all3)
    var one_of = CompMask256(q.any0, q.any1, q.any2, q.any3)
    var without = CompMask256(q.none0, q.none1, q.none2, q.none3)
    var named = need.union(one_of).union(without)
    var cid = pop_component(named)
    while cid >= 0:
        if registered(w, cid) and w.comp_descs()[unsafe_offset=cid].storage_kind == STORAGE_SPARSE_SET:
            return MECS_ERR_INVALID_ARGUMENT
        cid = pop_component(named)
    var changed = Int(q.changed_component)
    if q.changed_since != 0 and not registered(w, changed):
        return MECS_ERR_NOT_REGISTERED
    var has_any = not one_of.equals(CompMask256.zero())
    var out = Pointer[MecsSlabViewC, MutUntrackedOrigin](unsafe_from_address=Int(out_addr) if out_addr != 0 else 64)
    var found: UInt32 = 0
    for ai in range(Int(w.archetype_count)):
        var arch_p = w.archetypes().unsafe_offset(ai)
        var mask = arch_p[].mask256()
        if not mask.contains_all(need) or mask.overlaps(without) or (has_any and not mask.overlaps(one_of)):
            continue
        var slot = -1
        if q.changed_since != 0:
            slot = _epoch_slot(w, ai, changed)
            if slot < 0:
                continue
        var cur = arch_p[].head_slab_ptr
        var si: UInt32 = 0
        while cur != 0:
            var hdr = slab_header(cur)
            if hdr[].entity_count > 0 and (slot < 0 or slab_slot_changed_mask(cur, hdr[], slot, q.changed_since) != 0):
                if out_addr != 0 and found < max_views:
                    out[unsafe_offset=Int(found)] = fill_view(cur, ai, si)
                found += 1
            cur = hdr[].next_slab_ptr
            si += 1
    return Int32(found)


# =========================================================================
# Archetype spawning
# =========================================================================
def spawn_archetype(h: Handle, mask: CompMask256, count: UInt32, out_addr: UInt64) -> UInt32:
    var m = mask.with_bit(0)
    if m.has(ID_HIERARCHY):
        m = m.with_bit(2)
    var custom = CompMask256(m.w0 & ~UInt64(0xFF), m.w1, m.w2, m.w3)
    var cid = pop_component(custom)
    while cid >= 0:
        if not registered(h[].world, cid) or h[].world.comp_descs()[unsafe_offset=cid].storage_kind == STORAGE_SPARSE_SET:
            return 0
        cid = pop_component(custom)
    var want = min(Int(count), Int(h[].world.max_entities))
    if not m.has(ID_HIERARCHY):
        return UInt32(max(ecs_spawn_batch_dynamic_256(h[].world, h[].alloc_fn, h[].free_fn, want, m, out_addr), 0))
    var out = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_addr) if out_addr != 0 else 64)
    var spawned = 0
    for i in range(want):
        var eid = ecs_spawn_dynamic_archetype_256(h[].world, h[].alloc_fn, h[].free_fn, m.w0, m.w1, m.w2, m.w3)
        if eid == 0:
            break
        _ = reparent(h, eid, 0)
        if out_addr != 0:
            out[unsafe_offset=i] = eid
        spawned += 1
    return UInt32(spawned)


# =========================================================================
# Relations and hierarchy
# =========================================================================
@always_inline
def _relation_exists(w: EcsWorld, rel: UInt32) -> Bool:
    return rel >= 1 and rel <= w.relations.type_count


def register_relation(h: Handle, name_addr: UInt64, flags: UInt32) -> Int32:
    var hash = name_hash_of(name_addr)
    if hash == 0 or (flags & ~UInt32(7)) != 0:
        return MECS_ERR_INVALID_ARGUMENT
    var found = ecs_find_relation_by_hash(h[].world, hash)
    if found != 0:
        var types = Pointer[RelationTypeDesc, MutUntrackedOrigin](unsafe_from_address=Int(h[].world.relations.types_ptr))
        return Int32(found) if types[unsafe_offset=Int(found) - 1].flags == flags else MECS_ERR_SCHEMA_MISMATCH
    var rid = ecs_register_relation(h[].world, h[].alloc_fn, h[].free_fn, hash, flags)
    return Int32(rid) if rid != 0 else MECS_ERR_CAPACITY


def edit_relation(h: Handle, source: UInt64, rel: UInt32, target: UInt64, remove: Bool) -> Int32:
    if not ecs_is_alive(h[].world, source) or not ecs_is_alive(h[].world, target):
        return MECS_ERR_STALE_HANDLE
    if rel < FIRST_USER_RELATION:
        return MECS_ERR_INVALID_ARGUMENT
    if not _relation_exists(h[].world, rel):
        return MECS_ERR_NOT_REGISTERED
    if remove:
        return MECS_OK if ecs_remove_relation(h[].world, source, rel, target) else MECS_ERR_MISSING_COMPONENT
    if ecs_has_relation(h[].world, source, rel, target):
        return MECS_OK
    return MECS_OK if ecs_add_relation(h[].world, h[].alloc_fn, h[].free_fn, source, rel, target) else MECS_ERR_CAPACITY


def query_relation(w: EcsWorld, q: MecsRelationQueryC, out_addr: UInt64, max_out: UInt32) -> Int32:
    """Matches of (source, relation, target), where 0 matches anything on one side."""
    if (q.source == 0 and q.target == 0) or q.reserved != 0:
        return MECS_ERR_INVALID_ARGUMENT
    if (q.source != 0 and not ecs_is_alive(w, q.source)) or (q.target != 0 and not ecs_is_alive(w, q.target)):
        return MECS_ERR_STALE_HANDLE
    if w.relations.edges_ptr == 0:
        return 0
    if q.relation != 0 and not _relation_exists(w, q.relation):
        return MECS_ERR_NOT_REGISTERED
    var edges = Pointer[RelationEdge, ImmAnyOrigin](unsafe_from_address=Int(w.relations.edges_ptr))
    var from_source = q.source != 0
    var head_addr = w.relations.src_head_ptr if from_source else w.relations.tgt_head_ptr
    var anchor = q.source if from_source else q.target
    var cur = Int(Pointer[Int32, ImmAnyOrigin](unsafe_from_address=Int(head_addr))[unsafe_offset=Int(entity_index(anchor))])
    var out = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_addr) if out_addr != 0 else 64)
    var found: UInt32 = 0
    while cur >= 0:
        var e = edges[unsafe_offset=cur]
        var other = e.target_entity if from_source else e.source_entity
        var wanted = q.target if from_source else UInt64(0)
        if (q.relation == 0 or e.rel_id == q.relation) and (wanted == 0 or other == wanted):
            if out_addr != 0 and found < max_out:
                out[unsafe_offset=Int(found)] = other
            found += 1
        cur = Int(e.next_src_edge if from_source else e.next_tgt_edge)
    return Int32(found)


def set_parent(h: Handle, child: UInt64, parent: UInt64) -> Int32:
    if not ecs_is_alive(h[].world, child):
        return MECS_ERR_STALE_HANDLE
    if parent == 0 or parent == MECS_INVALID_ENTITY:
        if entity_mask(h[].world, child).has(ID_HIERARCHY):
            return MECS_OK if reparent(h, child, 0) else MECS_ERR_HIERARCHY
        return MECS_OK
    if not ecs_is_alive(h[].world, parent):
        return MECS_ERR_STALE_HANDLE
    var up = parent
    while up != 0:
        if up == child:
            return MECS_ERR_HIERARCHY
        up = parent_of(h[].world, up)
    if not ensure_hierarchy(h, parent) or not ensure_hierarchy(h, child):
        return MECS_ERR_CAPACITY
    return MECS_OK if reparent(h, child, parent) else MECS_ERR_HIERARCHY


def update_world_positions(mut w: EcsWorld):
    """Recomputes every world position. Writes through slab views carry no mark, so none is skipped."""
    for ai in range(Int(w.archetype_count)):
        var arch_p = w.archetypes().unsafe_offset(ai)
        var mask = arch_p[].comp_mask
        if (mask & (COMP_TRANSFORM | COMP_WORLD)) != (COMP_TRANSFORM | COMP_WORLD) or (mask & COMP_HIERARCHY) != 0:
            continue
        var cur = arch_p[].head_slab_ptr
        while cur != 0:
            var hdr = slab_header(cur)
            hdr[].dirty_pos.changed_sim_mask |= tile_bitmask_all(Int(hdr[].entity_count))
            cur = hdr[].next_slab_ptr
    _ = ecs_propagate_waves(w, True)


def despawn_all(mut w: EcsWorld):
    """Despawns one by one, so slot generations advance and old handles stay stale."""
    for i in range(Int(w.next_entity_index) - 1, 0, -1):
        if w.entities()[unsafe_offset=i].is_alive():
            _ = ecs_despawn(w, make_entity_id(UInt32(i), w.generation_of(i)))
    _drop_commands(w)


# =========================================================================
# Deferred commands
# =========================================================================
def _drop_commands(mut w: EcsWorld):
    for wid in range(MAX_WORKERS):
        w.worker_cmd_count_ptr(wid)[] = 0
        w.worker_payload_used_ptr(wid)[] = 0


def push_command(mut w: EcsWorld, worker: UInt32, c: MecsCommandC) -> Int32:
    """Safe to call from several threads when each uses its own `worker`."""
    if w.cmds_ptr == 0 or w.cmd_payload_ptr == 0 or worker >= UInt32(MAX_WORKERS):
        return MECS_ERR_INVALID_ARGUMENT
    if c.op < CMD_DESPAWN_C or c.op > CMD_REMOVE_RELATION_C or c.component >= UInt32(MAX_COMPONENTS):
        return MECS_ERR_INVALID_ARGUMENT
    var wid = Int(worker)
    var offset = 0
    var size = 0
    if c.op == CMD_SET_COMPONENT_C:
        if not registered(w, Int(c.component)):
            return MECS_ERR_NOT_REGISTERED
        size = value_bytes(w, Int(c.component))
        if c.data == 0 or size == 0:
            return MECS_ERR_INVALID_ARGUMENT
        offset = (Int(w.worker_payload_used_ptr(wid)[]) + 7) & ~7
        if offset + size > CMD_PAYLOAD_BYTES_PER_WORKER:
            return MECS_ERR_CAPACITY
        copy_bytes(w.worker_payload_base(wid) + UInt64(offset), c.data, size)
    if not ecs_cmd_push_worker(w, wid, c.op, c.entity, c.component, c.target, 0.0, 0.0, 0.0, UInt64(offset), UInt32(size)):
        return MECS_ERR_CAPACITY
    if size != 0:
        w.worker_payload_used_ptr(wid)[] = UInt32(offset + size)
    return MECS_OK


def flush_commands(h: Handle) -> Int32:
    """Applies commands in (worker, push) order with the rules of the direct calls. Returns how many succeeded."""
    if h[].world.cmds_ptr == 0:
        return 0
    var applied: Int32 = 0
    for wid in range(MAX_WORKERS):
        var n = Int(h[].world.worker_cmd_count_ptr(wid)[])
        if n == 0:
            continue
        for i in range(n):
            var c = h[].world.worker_cmds(wid)[unsafe_offset=i]
            var cid = Int(c.comp_id)
            var rc = MECS_ERR_STALE_HANDLE
            if c.op == CMD_DESPAWN_C:
                rc = MECS_OK if ecs_despawn(h[].world, c.entity_id) else MECS_ERR_STALE_HANDLE
            elif c.op == CMD_DESPAWN_RECURSIVE_C:
                rc = MECS_OK if ecs_despawn_recursive(h[].world, c.entity_id) > 0 else MECS_ERR_STALE_HANDLE
            elif c.op == CMD_ADD_COMPONENT_C:
                rc = add_component(h, c.entity_id, cid)
            elif c.op == CMD_REMOVE_COMPONENT_C:
                rc = remove_component(h, c.entity_id, cid)
            elif c.op == CMD_SET_COMPONENT_C:
                rc = set_component(h, c.entity_id, cid, h[].world.worker_payload_base(wid) + c.extra_u64)
            elif c.op == CMD_SET_PARENT_C:
                rc = set_parent(h, c.entity_id, c.aux_u64)
            elif c.op == CMD_ADD_RELATION_C:
                rc = edit_relation(h, c.entity_id, c.comp_id, c.aux_u64, False)
            elif c.op == CMD_REMOVE_RELATION_C:
                rc = edit_relation(h, c.entity_id, c.comp_id, c.aux_u64, True)
            if rc == MECS_OK:
                applied += 1
        h[].world.worker_cmd_count_ptr(wid)[] = 0
        h[].world.worker_payload_used_ptr(wid)[] = 0
    return applied


# =========================================================================
# Snapshots
# =========================================================================
def snapshot_save(w: EcsWorld, out_addr: UInt64, buf_bytes: UInt64) -> UInt64:
    return ecs_world_snapshot_save(w, out_addr, buf_bytes, True)


def snapshot_bytes(h: Handle) -> UInt64:
    """Bytes `snapshot_save` writes, found by saving into scratch blocks of growing size."""
    # Entity ids and planar columns alone need this much, so smaller blocks cannot fit.
    var least: UInt64 = 0
    for ai in range(Int(h[].world.archetype_count)):
        var arch_p = h[].world.archetypes().unsafe_offset(ai)
        least += 48 + UInt64(arch_p[].entity_count) * UInt64(8 + 4 * Int(pop_count(arch_p[].active_col_mask)))
    var cap: UInt64 = 4096
    while cap < least:
        cap *= 2
    while cap <= (UInt64(1) << 40):
        var mem = h[].alloc_fn(cap, 64)
        if not mem:
            return 0
        var written = snapshot_save(h[].world, UInt64(Int(mem.value())), cap)
        h[].free_fn(mem.value(), cap)
        if written != 0:
            return written
        cap *= 2
    return 0


def snapshot_load(h: Handle, in_addr: UInt64, buf_bytes: UInt64) -> Int32:
    """Builds the loaded state in a second world and swaps it in only on success."""
    var fresh = EcsWorld.empty()
    if ecs_world_init(fresh, h[].alloc_fn, Int(h[].world.max_entities), h[].free_fn) != 0:
        return MECS_ERR_OUT_OF_MEMORY
    var ok = ecs_copy_registrations(h[].world, fresh, h[].alloc_fn, h[].free_fn)
    if ok and h[].world.relations.edges_ptr != 0:
        var types = Pointer[RelationTypeDesc, MutUntrackedOrigin](unsafe_from_address=Int(h[].world.relations.types_ptr))
        for t in range(Int(FIRST_USER_RELATION) - 1, Int(h[].world.relations.type_count)):
            var td = types[unsafe_offset=t]
            ok = ok and ecs_register_relation(fresh, h[].alloc_fn, h[].free_fn, td.name_hash, td.flags) != 0
    if ok and h[].world.cmds_ptr != 0:
        ok = ecs_ensure_cmd_buffers(fresh, h[].alloc_fn)
    if not ok:
        ecs_world_destroy(fresh, h[].free_fn)
        return MECS_ERR_OUT_OF_MEMORY
    var rc = ecs_world_snapshot_load(fresh, h[].alloc_fn, h[].free_fn, in_addr, buf_bytes, 0)
    if rc < 0:
        ecs_world_destroy(fresh, h[].free_fn)
        # Package codes: -4 does not fit, -5 schema mismatch, the rest is an unreadable buffer.
        if rc == -4:
            return MECS_ERR_CAPACITY
        return MECS_ERR_SCHEMA_MISMATCH if rc == -5 else MECS_ERR_BAD_SNAPSHOT
    # Replaced state is older than the epochs callers hold, so never move the clock back.
    fresh.change_epoch = max(fresh.change_epoch, h[].world.change_epoch)
    ecs_world_destroy(h[].world, h[].free_fn)
    h[].world = fresh^
    return MECS_OK
