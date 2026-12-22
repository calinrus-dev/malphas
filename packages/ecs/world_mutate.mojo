from std.bit import count_trailing_zeros
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.registry import (
    STORAGE_TABLE_BLOB, STORAGE_TABLE_COLD, STORAGE_TABLE_PLANAR_SOA, MAX_COMPONENTS, CompMask256,
)
from ecs.sparse_rel import (
    REL_FLAG_ON_DELETE_CASCADE, RelationEdge, sparse_pool_get, sparse_pool_remove,
    relation_type_flags, relation_unlink_edge,
)
from ecs.slab import (
    align_up_64, SLAB_HEADER_BYTES, SLAB_FLAG_DIRECT_PAL, SLAB_FLAG_COLD_DIRECT_PAL, SLAB_FLAG_HAS_SYNCED_ENTS,
    DIRTY_CH_XFORM, DIRTY_CH_RENDER, DIRTY_CH_EDITOR,
    COMP_TRANSFORM, COMP_VELOCITY, COMP_RENDER, COMP_HIERARCHY,
    COL_SCALE_X, COL_SCALE_Y, COL_SCALE_Z, COL_YAW, COL_PACKED_META, COL_GPU_SLOT, INVALID_GPU_SLOT,
    SlabHeader, slab_header, slab_has_col, slab_col0_block, slab_planar_base, slab_col_entity_ids, slab_col_f32,
    slab_col_u32, slab_blob_col_addr, cold_slab_col_addr, slab_mark_row_epoch,
    slab_mark_cold_row_epoch, pack_render_meta,
)
from ecs.slab_ops import (
    slab_copy_row_same_mask, slab_copy_row_shared, slab_slot_mark_row, slab_mark_row_all_slots,
    cold_slab_zero_row, cold_slab_copy_row_same_mask, cold_slab_copy_row_shared,
)
from ecs.planar_views import planar_is_all_4b, planar_scatter_strided, planar_scatter_uniform_4b, planar_write_slot_val
from ecs.archetype import (
    INVALID_ENTITY, ENTITY_GEN_MASK, OBS_ON_ADD, OBS_ON_REMOVE, OBS_ON_SET,
    ENTITY_FLAG_QUEUED, ENTITY_FLAG_POSITION_SYNCED, HOOK_MASK_DYN_SENTINEL,
    Archetype, EntityRecord, entity_index, entity_generation,
)
from ecs.world_core import (
    EcsWorld, _record_pal_fns, _copy_raw_bytes, _zero_raw_bytes, ecs_is_alive,
    _fire_observers, _fire_observers_comp_id, _fire_comp_lifecycle, _fire_lo_comp_lifecycles,
)
from ecs.world_arena import _free_chunk_mem, _find_or_create_archetype_256
from ecs.world_chunk import _ensure_slab_capacity, _ensure_cold_slab
from ecs.world_hierarchy import _depth_bucket_remove, _sync_node_self_ptr


# =========================================================================
# O(1) Compact-to-Tail Swap-Remove (Hot + Cold Sibling + Contiguous Array)
# =========================================================================
@always_inline
def _hdr_col0_bytes(hp: Pointer[SlabHeader, MutUntrackedOrigin]) -> Int:
    return SLAB_HEADER_BYTES + Int(hp[].epoch_col_bytes) + Int(hp[].ent_col_bytes)


@always_inline
def _slab_swap_remove_row(mut world: EcsWorld, slab: UInt64, row: Int, arch_idx: Int):
    """
    O(1) compact-to-tail swap-remove across hot chunk + cold sibling chunk,
    plus O(1) swap-remove in Archetype.slab_ptrs and immediate chunk recycle/free.
    """
    var arch_p = world.archetypes().unsafe_offset(arch_idx)
    var tail = arch_p[].tail_slab_ptr
    if tail == 0:
        tail = slab
    var tail_hdr = slab_header(tail)
    var tail_last = Int(tail_hdr[].entity_count) - 1
    var has_waves = (tail_hdr[].comp_mask & COMP_HIERARCHY) != 0 or world.wave_slots_ptr != 0

    if slab != tail or row != tail_last:
        slab_copy_row_same_mask(
            tail, tail_last, slab, row, arch_p[].blob_elem_sizes,
            arch_p[].blob_planar_mask, arch_p[].blob_comp_ids, world.comp_planar_layouts_addr(),
            Int(arch_p[].uniform_4b_leaf_count),
        )
        var c_cols = Int(arch_p[].cold_blob_col_count)
        if c_cols > 0:
            var tail_cold = tail_hdr[].cold_slab_ptr
            var dst_hdr = slab_header(slab)
            var dst_cold = dst_hdr[].cold_slab_ptr
            if tail_cold != 0 and dst_cold == 0 and world.alloc_fn_addr != 0:
                var af = Pointer(to=world.alloc_fn_addr).unsafe_bitcast[AllocPagesFn]()[]
                dst_cold = _ensure_cold_slab(world, af, slab, arch_p)
            if dst_cold != 0:
                cold_slab_copy_row_same_mask(
                    tail_cold, Int(tail_hdr[].entity_capacity), tail_last,
                    dst_cold, Int(dst_hdr[].entity_capacity), row,
                    c_cols, arch_p[].cold_blob_elem_sizes,
                )
        var moved_eid = slab_col_entity_ids(slab)[unsafe_offset=row]
        var moved_idx = Int(entity_index(moved_eid))
        var ents = world.entities()
        var mrec = ents[unsafe_offset=moved_idx]
        mrec.slab_ptr = slab
        mrec.row_in_slab = UInt16(row)
        mrec.col0_block = UInt8(_hdr_col0_bytes(slab_header(slab)) >> 6)
        ents[unsafe_offset=moved_idx] = mrec
        if has_waves and world.wave_slot_of(moved_idx) > 0:
            _sync_node_self_ptr(world, moved_idx, mrec)
            world.depth_clean()[unsafe_offset=mrec.depth()] = 0
            world.waves_dirty = 1
        slab_mark_row_epoch(slab, row, world.change_epoch)

    tail_hdr[].entity_count = UInt16(tail_last)
    if arch_p[].entity_count > 0:
        arch_p[].entity_count -= 1
    if tail_last == 0:
        var prev_s = tail_hdr[].prev_slab_ptr
        var next_s = tail_hdr[].next_slab_ptr
        if prev_s != 0:
            slab_header(prev_s)[].next_slab_ptr = next_s
        else:
            arch_p[].head_slab_ptr = next_s
        if next_s != 0:
            slab_header(next_s)[].prev_slab_ptr = prev_s
        else:
            arch_p[].tail_slab_ptr = prev_s

        # O(1) swap-remove from contiguous arch.slab_ptrs array
        if arch_p[].slab_count > 0:
            var last_arr_idx = Int(arch_p[].slab_count) - 1
            var rm_idx = Int(tail_hdr[].slab_array_idx)
            if arch_p[].slab_ptrs_ptr != 0 and rm_idx >= 0 and rm_idx <= last_arr_idx:
                var s_arr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch_p[].slab_ptrs_ptr))
                if rm_idx != last_arr_idx:
                    var moved_s = s_arr[unsafe_offset=last_arr_idx]
                    s_arr[unsafe_offset=rm_idx] = moved_s
                    slab_header(moved_s)[].slab_array_idx = UInt32(rm_idx)
            arch_p[].slab_count = UInt32(last_arr_idx)

        var tail_cold = tail_hdr[].cold_slab_ptr
        var cold_bytes = Int(tail_hdr[].cold_capacity_bytes)
        var cold_direct = (tail_hdr[].slab_flags & SLAB_FLAG_COLD_DIRECT_PAL) != 0
        var hot_bytes = Int(tail_hdr[].capacity_bytes)
        var hot_direct = (tail_hdr[].slab_flags & SLAB_FLAG_DIRECT_PAL) != 0
        if tail_cold != 0:
            _free_chunk_mem(world, tail_cold, cold_bytes, cold_direct)
        _free_chunk_mem(world, tail, hot_bytes, hot_direct)


# =========================================================================
# Iterative Deduplicated Despawn (M:N Cascades + Deep Subtree Despawn)
# =========================================================================
@always_inline
def _enqueue_victim_dedup(
    mut world: EcsWorld, victim: UInt64, q: Pointer[UInt64, MutUntrackedOrigin], mut tail: Int, q_cap: Int,
):
    if not ecs_is_alive(world, victim):
        return
    var vidx = Int(entity_index(victim))
    var ents = world.entities()
    var vrec = ents[unsafe_offset=vidx]
    if (vrec.depth_and_alive & ENTITY_FLAG_QUEUED) != 0 or tail >= q_cap:
        return
    vrec.depth_and_alive |= ENTITY_FLAG_QUEUED
    ents[unsafe_offset=vidx] = vrec
    q[unsafe_offset=tail] = victim; tail += 1


def _init_render_defaults(slab: UInt64, row: Int):
    """Initializes default render columns when adding COMP_RENDER."""
    if slab == 0 or not slab_has_col(slab_header(slab)[], COL_GPU_SLOT):
        return
    slab_col_f32(slab, COL_SCALE_X)[unsafe_offset=row] = 1.0
    slab_col_f32(slab, COL_SCALE_Y)[unsafe_offset=row] = 1.0
    slab_col_f32(slab, COL_SCALE_Z)[unsafe_offset=row] = 1.0
    slab_col_f32(slab, COL_YAW)[unsafe_offset=row] = 0.0
    slab_col_u32(slab, COL_PACKED_META)[unsafe_offset=row] = pack_render_meta(1)
    slab_col_u32(slab, COL_GPU_SLOT)[unsafe_offset=row] = INVALID_GPU_SLOT


def _ecs_despawn_single(
    mut world: EcsWorld, entity_id: UInt64, q: Pointer[UInt64, MutUntrackedOrigin],
    mut q_tail: Int, q_cap: Int, include_childof: Bool,
) -> Bool:
    """Despawns one entity and appends deduplicated cascade / ChildOf victims directly into q."""
    if not ecs_is_alive(world, entity_id):
        return False
    var idx = Int(entity_index(entity_id))
    var ents = world.entities()
    var rec = ents[unsafe_offset=idx]
    var slab = rec.slab_ptr
    var row = Int(rec.row_in_slab)
    var arch_idx = Int(rec.archetype_idx)
    var arch_p = world.archetypes().unsafe_offset(arch_idx)
    var arch_mask = arch_p[].comp_mask

    # 1. Fire observers & lifecycle destructors (hot & cold) BEFORE destroying row data
    _fire_observers(world, arch_mask, OBS_ON_REMOVE, entity_id)
    if (world.comp_hook_mask_lo & arch_mask) != 0:
        _fire_lo_comp_lifecycles(world, arch_mask, OBS_ON_REMOVE, entity_id)
    if (world.observer_mask & HOOK_MASK_DYN_SENTINEL) != 0:
        for b in range(Int(arch_p[].blob_col_count)):
            _fire_observers_comp_id(world, Int(arch_p[].blob_comp_ids[b]), OBS_ON_REMOVE, entity_id)
        for cb in range(Int(arch_p[].cold_blob_col_count)):
            _fire_observers_comp_id(world, Int(arch_p[].cold_blob_comp_ids[cb]), OBS_ON_REMOVE, entity_id)
    if (world.comp_hook_mask_lo & HOOK_MASK_DYN_SENTINEL) != 0:
        for b in range(Int(arch_p[].blob_col_count)):
            _fire_comp_lifecycle(world, Int(arch_p[].blob_comp_ids[b]), OBS_ON_REMOVE, entity_id)
        for cb in range(Int(arch_p[].cold_blob_col_count)):
            _fire_comp_lifecycle(world, Int(arch_p[].cold_blob_comp_ids[cb]), OBS_ON_REMOVE, entity_id)

    # 2. Remove from all hybrid SparseSet pools (firing dtor_fn if present)
    var pools = world.sparse_pools()
    for sp in range(Int(world.sparse_pool_count)):
        var sp_cid = Int(pools[unsafe_offset=sp].comp_id)
        if sparse_pool_get(pools[unsafe_offset=sp], idx) != 0:
            _fire_comp_lifecycle(world, sp_cid, OBS_ON_REMOVE, entity_id)
            _ = sparse_pool_remove(pools[unsafe_offset=sp], idx)

    # 3. Unconditionally remove from hierarchy depth wave bucket if registered
    var ws1 = world.wave_slot_of(idx)
    if ws1 > 0:
        _depth_bucket_remove(world, Int32(ws1 - 1), rec.depth())
        world.wave_slots()[unsafe_offset=idx] = 0
        world.waves_dirty = 1
    elif (arch_mask & COMP_HIERARCHY) != 0:
        world.waves_dirty = 1

    # 5. Compact-to-tail swap-remove from hot+cold chunk (auto-recycles/frees emptied tail chunk)
    _slab_swap_remove_row(world, slab, row, arch_idx)

    # 6. Invalidate entity handle & recycle slot (31-bit non-zero generation prevents wraparound)
    rec.depth_and_alive = 0
    rec.slab_ptr = 0
    ents[unsafe_offset=idx] = rec
    var next_gen = (world.generations()[unsafe_offset=idx] + 1) & ENTITY_GEN_MASK
    if next_gen == 0:
        next_gen = 1
    world.generations()[unsafe_offset=idx] = next_gen
    world.free_list()[unsafe_offset=Int(world.free_count)] = UInt32(idx)
    world.free_count += 1
    if world.alive_entity_count > 0:
        world.alive_entity_count -= 1

    # 7. Clean up M:N relations & enqueue deduplicated cascade / ChildOf victims directly
    if world.relations.edges_ptr != 0:
        var edges = Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.edges_ptr))
        var src_heads = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.src_head_ptr))
        var tgt_heads = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.tgt_head_ptr))

        var cur_out = Int(src_heads[unsafe_offset=idx])
        while cur_out >= 0:
            var nxt_out = Int(edges[unsafe_offset=cur_out].next_src_edge)
            relation_unlink_edge(world.relations, cur_out)
            cur_out = nxt_out

        var co_rel = world.childof_rel_id
        var cur_in = Int(tgt_heads[unsafe_offset=idx])
        while cur_in >= 0:
            var ce = edges[unsafe_offset=cur_in]
            var nxt_in = Int(ce.next_tgt_edge)
            var is_cascade = (relation_type_flags(world.relations, ce.rel_id) & REL_FLAG_ON_DELETE_CASCADE) != 0
            var is_child = include_childof and co_rel != 0 and ce.rel_id == co_rel
            if (is_cascade or is_child) and q_cap > 0:
                _enqueue_victim_dedup(world, ce.source_entity, q, q_tail, q_cap)
            relation_unlink_edge(world.relations, cur_in)
            cur_in = nxt_in
    return True


def _ecs_despawn_bfs(mut world: EcsWorld, entity_id: UInt64, include_childof: Bool) -> UInt32:
    if world.relations.edges_ptr == 0 or world.relations.worklist_ptr == 0:
        var dummy = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=64)
        var tail = 0
        return UInt32(1) if _ecs_despawn_single(world, entity_id, dummy, tail, 0, False) else UInt32(0)
    if not ecs_is_alive(world, entity_id):
        return 0
    var q = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.worklist_ptr))
    var q_cap = Int(world.relations.max_entities)
    var head = 0; var tail = 0; var killed: UInt32 = 0
    _enqueue_victim_dedup(world, entity_id, q, tail, q_cap)
    while head < tail:
        var cur = q[unsafe_offset=head]; head += 1
        if _ecs_despawn_single(world, cur, q, tail, q_cap, include_childof):
            killed += 1
    return killed


def ecs_despawn(mut world: EcsWorld, entity_id: UInt64) -> Bool:
    """Reentrancy-safe iterative despawn with unbounded deduplicated OnDeleteTarget cascade."""
    return _ecs_despawn_bfs(world, entity_id, False) > 0


def ecs_despawn_recursive(mut world: EcsWorld, entity_id: UInt64) -> UInt32:
    """Iteratively despawns entity_id, its entire ChildOf subtree, and any OnDeleteCascade victims."""
    return _ecs_despawn_bfs(world, entity_id, True)


# =========================================================================
# Hot & Cold Dynamic Blobs + 256-Bit Archetype Graph Transitions
# =========================================================================
def ecs_set_dynamic_blob(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    entity_id: UInt64, comp_id: Int, data_addr: UInt64, size_bytes: Int,
) -> Bool:
    """Attaches (if needed) and writes any arbitrary-size hot (BLOB/PLANAR_SOA) or cold (COLD) component."""
    _record_pal_fns(world, alloc_fn, free_fn)
    if not ecs_is_alive(world, entity_id) or comp_id < 64 or comp_id >= MAX_COMPONENTS:
        return False
    var sk = world.comp_descs()[unsafe_offset=comp_id].storage_kind
    if sk != STORAGE_TABLE_BLOB and sk != STORAGE_TABLE_COLD and sk != STORAGE_TABLE_PLANAR_SOA:
        return False
    var idx = Int(entity_index(entity_id))
    var ents = world.entities()
    var rec = ents[unsafe_offset=idx]
    var arch_p = world.archetypes().unsafe_offset(Int(rec.archetype_idx))
    if not arch_p[].mask256().has(comp_id):
        if not ecs_transition_comp_id(world, alloc_fn, free_fn, entity_id, comp_id, 0):
            return False
        rec = ents[unsafe_offset=idx]
        arch_p = world.archetypes().unsafe_offset(Int(rec.archetype_idx))
    if sk == STORAGE_TABLE_COLD:
        var c_slot = arch_p[].find_cold_slot(UInt8(comp_id))
        if c_slot < 0:
            return False
        var cold_ptr = _ensure_cold_slab(world, alloc_fn, rec.slab_ptr, arch_p)
        if cold_ptr == 0:
            return False
        var hdr = slab_header(rec.slab_ptr)[]
        var eb = Int(arch_p[].cold_blob_elem_sizes[c_slot])
        var dst = cold_slab_col_addr(cold_ptr, Int(hdr.entity_capacity), c_slot, arch_p[].cold_blob_elem_sizes) + UInt64(Int(rec.row_in_slab) * eb)
        if data_addr != 0:
            _copy_raw_bytes(dst, data_addr, min(size_bytes, eb))
        slab_mark_cold_row_epoch(rec.slab_ptr, Int(rec.row_in_slab), world.change_epoch)
        _fire_observers_comp_id(world, comp_id, OBS_ON_SET, entity_id)
        if (world.comp_hook_mask_lo & HOOK_MASK_DYN_SENTINEL) != 0:
            _fire_comp_lifecycle(world, comp_id, OBS_ON_SET, entity_id)
        return True

    var b_slot = arch_p[].find_blob_slot(UInt8(comp_id))
    if b_slot < 0:
        return False
    var hdr_p = slab_header(rec.slab_ptr)
    var slot_base = slab_blob_col_addr(rec.slab_ptr, hdr_p[], b_slot, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask)
    if sk == STORAGE_TABLE_PLANAR_SOA and ((arch_p[].blob_planar_mask >> UInt32(b_slot)) & 1) != 0:
        var lay = world.comp_planar_layouts()[unsafe_offset=comp_id]
        var cap = Int(hdr_p[].entity_capacity)
        var row = Int(rec.row_in_slab)
        var leaf_base = slot_base
        for k in range(Int(lay.leaf_count)):
            var lsz = Int(lay.leaf_sizes[k])
            var foff = Int(lay.leaf_struct_offsets[k])
            var dst = leaf_base + UInt64(row * lsz)
            if data_addr != 0 and foff + lsz <= size_bytes:
                if lsz == 4:
                    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(dst))[] = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(data_addr) + foff)[]
                elif lsz == 8:
                    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(dst))[] = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(data_addr) + foff)[]
                else:
                    _copy_raw_bytes(dst, data_addr + UInt64(foff), lsz)
            else:
                _zero_raw_bytes(dst, lsz)
            leaf_base += UInt64(align_up_64(cap * lsz))
    else:
        var eb = Int(arch_p[].blob_elem_sizes[b_slot])
        var dst = slot_base + UInt64(Int(rec.row_in_slab) * eb)
        if data_addr != 0:
            _copy_raw_bytes(dst, data_addr, min(size_bytes, eb))
    slab_slot_mark_row(rec.slab_ptr, b_slot, Int(rec.row_in_slab), world.change_epoch)
    if (world.observer_mask & HOOK_MASK_DYN_SENTINEL) != 0:
        _fire_observers_comp_id(world, comp_id, OBS_ON_SET, entity_id)
    if (world.comp_hook_mask_lo & HOOK_MASK_DYN_SENTINEL) != 0:
        _fire_comp_lifecycle(world, comp_id, OBS_ON_SET, entity_id)
    return True


@always_inline
def ecs_get_dynamic_blob(world: EcsWorld, entity_id: UInt64, comp_id: Int) -> UInt64:
    """Returns direct pointer to an entity's AoS hot/cold (or 1-leaf planar) component, or 0 if absent/multi-leaf planar."""
    if not ecs_is_alive(world, entity_id) or comp_id < 64 or comp_id >= MAX_COMPONENTS:
        return 0
    var rec = world.entities()[unsafe_offset=Int(entity_index(entity_id))]
    var arch_p = world.archetypes().unsafe_offset(Int(rec.archetype_idx))
    var b_slot = arch_p[].find_blob_slot(UInt8(comp_id))
    if b_slot >= 0:
        var hdr = slab_header(rec.slab_ptr)[]
        var slot_base = slab_blob_col_addr(rec.slab_ptr, hdr, b_slot, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask)
        if ((arch_p[].blob_planar_mask >> UInt32(b_slot)) & 1) != 0:
            var lay = world.comp_planar_layouts()[unsafe_offset=comp_id]
            if lay.leaf_count != 1:
                return 0
            return slot_base + UInt64(Int(rec.row_in_slab) * Int(lay.leaf_sizes[0]))
        var eb = Int(arch_p[].blob_elem_sizes[b_slot])
        return slot_base + UInt64(Int(rec.row_in_slab) * eb)
    var c_slot = arch_p[].find_cold_slot(UInt8(comp_id))
    if c_slot >= 0:
        var hdr = slab_header(rec.slab_ptr)[]
        if hdr.cold_slab_ptr == 0:
            return 0
        var eb = Int(arch_p[].cold_blob_elem_sizes[c_slot])
        return cold_slab_col_addr(hdr.cold_slab_ptr, Int(hdr.entity_capacity), c_slot, arch_p[].cold_blob_elem_sizes) + UInt64(Int(rec.row_in_slab) * eb)
    return 0


@always_inline
def ecs_get_planar_leaf_ptr(world: EcsWorld, entity_id: UInt64, comp_id: Int, leaf_idx: Int) -> UInt64:
    """Returns direct pointer to scalar leaf `leaf_idx` of an entity's STORAGE_TABLE_PLANAR_SOA component."""
    if not ecs_is_alive(world, entity_id) or comp_id < 64 or comp_id >= MAX_COMPONENTS or leaf_idx < 0:
        return 0
    var rec = world.entities()[unsafe_offset=Int(entity_index(entity_id))]
    var arch_p = world.archetypes().unsafe_offset(Int(rec.archetype_idx))
    var b_slot = arch_p[].find_blob_slot(UInt8(comp_id))
    if b_slot < 0 or ((arch_p[].blob_planar_mask >> UInt32(b_slot)) & 1) == 0:
        return 0
    var lay = world.comp_planar_layouts()[unsafe_offset=comp_id]
    if leaf_idx >= Int(lay.leaf_count):
        return 0
    var hdr = slab_header(rec.slab_ptr)[]
    var cap = Int(hdr.entity_capacity)
    var base = slab_blob_col_addr(rec.slab_ptr, hdr, b_slot, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask)
    for k in range(leaf_idx):
        base += UInt64(align_up_64(cap * Int(lay.leaf_sizes[k])))
    return base + UInt64(Int(rec.row_in_slab) * Int(lay.leaf_sizes[leaf_idx]))


@always_inline
def ecs_set_cold_blob(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    entity_id: UInt64, comp_id: Int, data_addr: UInt64, size_bytes: Int,
) -> Bool:
    """Writes a Cold[T] sibling component, lazily allocating cold_slab_ptr on first write."""
    return ecs_set_dynamic_blob(world, alloc_fn, free_fn, entity_id, comp_id, data_addr, size_bytes)


@always_inline
def ecs_get_cold_blob(world: EcsWorld, entity_id: UInt64, comp_id: Int) -> UInt64:
    """Read-only pointer to an entity's Cold[T] sibling component (returns 0 if absent or cold chunk untouched)."""
    return ecs_get_dynamic_blob(world, entity_id, comp_id)


def _ecs_transition_comp_id_slow(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    entity_id: UInt64, comp_id: Int, is_remove: UInt32,
) -> Bool:
    _record_pal_fns(world, alloc_fn, free_fn)
    var idx = Int(entity_index(entity_id))
    var ents = world.entities()
    var rec = ents[unsafe_offset=idx]
    var src_arch_idx = Int(rec.archetype_idx)
    var archs = world.archetypes()
    var src_arch_p = archs.unsafe_offset(src_arch_idx)
    var src_m = src_arch_p[].mask256()
    var dst_m = src_m.without_bit(comp_id) if is_remove != 0 else src_m.with_bit(comp_id)
    if dst_m.equals(src_m):
        return True

    var dst_arch_idx = Int(src_arch_p[].find_edge(UInt32(comp_id), is_remove))
    if dst_arch_idx < 0:
        dst_arch_idx = _find_or_create_archetype_256(
            world, dst_m.w0, dst_m.w1, dst_m.w2, dst_m.w3, src_arch_p[].prefab_pair
        )
        if dst_arch_idx < 0:
            return False
        src_arch_p[].cache_edge(UInt32(comp_id), is_remove, Int32(dst_arch_idx))

    var dst_slab = _ensure_slab_capacity(world, dst_arch_idx, alloc_fn, free_fn)
    if dst_slab == 0:
        return False

    var dst_arch_p = archs.unsafe_offset(dst_arch_idx)
    var src_hdr = slab_header(rec.slab_ptr)[]
    var dst_hdr = slab_header(dst_slab)

    # Pre-allocate destination cold sibling BEFORE firing OBS_ON_REMOVE hooks (OOM-atomic!)
    if dst_arch_p[].cold_blob_col_count > 0 and src_hdr.cold_slab_ptr != 0 and dst_hdr[].cold_slab_ptr == 0:
        if _ensure_cold_slab(world, alloc_fn, dst_slab, dst_arch_p) == 0:
            return False

    # Fire removal observers & destructors only AFTER fallible destination allocations succeed
    if is_remove != 0:
        _fire_observers_comp_id(world, comp_id, OBS_ON_REMOVE, entity_id)
        _fire_comp_lifecycle(world, comp_id, OBS_ON_REMOVE, entity_id)
        if not ecs_is_alive(world, entity_id):
            return False
        rec = ents[unsafe_offset=idx]
        if Int(rec.archetype_idx) != src_arch_idx:
            return False
        dst_slab = _ensure_slab_capacity(world, dst_arch_idx, alloc_fn, free_fn)
        if dst_slab == 0:
            return False
        src_hdr = slab_header(rec.slab_ptr)[]
        dst_hdr = slab_header(dst_slab)
        if dst_arch_p[].cold_blob_col_count > 0 and src_hdr.cold_slab_ptr != 0 and dst_hdr[].cold_slab_ptr == 0:
            if _ensure_cold_slab(world, alloc_fn, dst_slab, dst_arch_p) == 0:
                return False

    var dst_row = Int(dst_hdr[].entity_count)
    dst_hdr[].entity_count = UInt16(dst_row + 1)

    slab_copy_row_shared(
        rec.slab_ptr, Int(rec.row_in_slab), dst_slab, dst_row,
        src_arch_p[].blob_comp_ids, src_arch_p[].blob_elem_sizes,
        dst_arch_p[].blob_comp_ids, dst_arch_p[].blob_elem_sizes,
        src_arch_p[].blob_planar_mask, dst_arch_p[].blob_planar_mask,
        world.comp_planar_layouts_addr(),
    )
    if dst_arch_p[].cold_blob_col_count > 0 and dst_hdr[].cold_slab_ptr != 0:
        cold_slab_copy_row_shared(
            src_hdr.cold_slab_ptr, Int(src_hdr.entity_capacity), Int(rec.row_in_slab),
            Int(src_arch_p[].cold_blob_col_count), src_arch_p[].cold_blob_comp_ids, src_arch_p[].cold_blob_elem_sizes,
            dst_hdr[].cold_slab_ptr, Int(dst_hdr[].entity_capacity), dst_row,
            Int(dst_arch_p[].cold_blob_col_count), dst_arch_p[].cold_blob_comp_ids, dst_arch_p[].cold_blob_elem_sizes,
        )
    if (src_m.w0 & COMP_RENDER) == 0 and (dst_m.w0 & COMP_RENDER) != 0:
        _init_render_defaults(dst_slab, dst_row)
    var dirty_ch = (DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR) if (dst_m.w0 & COMP_RENDER) != 0 else (DIRTY_CH_XFORM | DIRTY_CH_EDITOR)
    slab_mark_row_all_slots(dst_slab, dst_row, world.change_epoch, dirty_ch)
    dst_arch_p[].entity_count += 1

    _slab_swap_remove_row(world, rec.slab_ptr, Int(rec.row_in_slab), src_arch_idx)

    rec.slab_ptr = dst_slab
    rec.archetype_idx = UInt16(dst_arch_idx)
    rec.row_in_slab = UInt16(dst_row)
    rec.col0_block = slab_col0_block(dst_hdr[])
    ents[unsafe_offset=idx] = rec
    var had_wave = (src_m.w0 & COMP_HIERARCHY) != 0 or world.wave_slot_of(idx) > 0
    if had_wave:
        var d_old = rec.depth()
        world.depth_clean()[unsafe_offset=d_old] = 0
        if (src_m.w0 & COMP_HIERARCHY) != 0 and (dst_m.w0 & COMP_HIERARCHY) == 0:
            var ws1 = world.wave_slot_of(idx)
            if ws1 > 0:
                _depth_bucket_remove(world, Int32(ws1 - 1), d_old)
                world.wave_slots()[unsafe_offset=idx] = 0
        else:
            _sync_node_self_ptr(world, idx, rec)
        world.waves_dirty = 1

    if is_remove == 0:
        _fire_observers_comp_id(world, comp_id, OBS_ON_ADD, entity_id)
        _fire_comp_lifecycle(world, comp_id, OBS_ON_ADD, entity_id)
    return True


@always_inline
def _copy_uniform_4b_prefix(
    src_slab: UInt64, src_row: Int, dst_slab: UInt64, dst_row: Int, copy_cols: Int, zero_cols: Int,
):
    var sh_p = slab_header(src_slab)
    var dh_p = slab_header(dst_slab)
    slab_col_entity_ids(dst_slab)[unsafe_offset=dst_row] = slab_col_entity_ids(src_slab)[unsafe_offset=src_row]
    var s_bp = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(src_slab) + _hdr_col0_bytes(sh_p))
    var d_bp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(dst_slab) + _hdr_col0_bytes(dh_p))
    var s_st = Int(sh_p[].col_stride_64) << 6
    var d_st = Int(dh_p[].col_stride_64) << 6
    for _ in range(copy_cols):
        d_bp.unsafe_bitcast[UInt32]()[unsafe_offset=dst_row] = s_bp.unsafe_bitcast[UInt32]()[unsafe_offset=src_row]
        s_bp = s_bp.unsafe_offset(s_st)
        d_bp = d_bp.unsafe_offset(d_st)
    for _ in range(zero_cols):
        d_bp.unsafe_bitcast[UInt32]()[unsafe_offset=dst_row] = 0
        d_bp = d_bp.unsafe_offset(d_st)


@always_inline
def _try_inline_transition(
    mut world: EcsWorld,
    idx: Int,
    mut rec: EntityRecord,
    src_arch_p: Pointer[Archetype, MutUntrackedOrigin],
    comp_id: Int,
    is_remove: UInt32,
    zero_new_cols: Bool,
) -> Int:
    """Returns -1 if slow path needed, 0 if transitioned generically, or >0 dst byte offset of appended prefix slot."""
    var dst_arch_idx = Int(src_arch_p[].find_edge(UInt32(comp_id), is_remove))
    if (
        dst_arch_idx < 0
        or (world.observer_mask | world.comp_hook_mask_lo) != 0
        or (comp_id < 64 and (UInt64(1) << UInt64(comp_id)) == COMP_RENDER)
        or (src_arch_p[].comp_mask & COMP_HIERARCHY) != 0
        or src_arch_p[].cold_blob_col_count != 0
    ):
        return -1
    if world.wave_slots_ptr != 0 and world.wave_slot_of(idx) != 0:
        return -1
    var dst_arch_p = world.archetypes().unsafe_offset(dst_arch_idx)
    var dst_slab = dst_arch_p[].tail_slab_ptr
    if dst_slab == 0 or dst_arch_p[].cold_blob_col_count != 0:
        return -1
    var dst_hdr = slab_header(dst_slab)
    var dst_row = Int(dst_hdr[].entity_count)
    var src_slab = rec.slab_ptr
    var src_tail = src_arch_p[].tail_slab_ptr
    var src_tail_hdr = slab_header(src_tail)
    var src_tail_last = Int(src_tail_hdr[].entity_count) - 1
    var is_core_fast = src_arch_p[].blob_col_count == 0 and dst_arch_p[].blob_col_count == 0
    var s_u4 = Int(src_arch_p[].uniform_4b_leaf_count)
    var d_u4 = Int(dst_arch_p[].uniform_4b_leaf_count)
    var is_planar_fast = s_u4 > 0 and d_u4 > 0 and src_arch_p[].active_col_mask == 0 and dst_arch_p[].active_col_mask == 0
    if dst_row >= Int(dst_hdr[].entity_capacity) or src_tail_last <= 0 or not (is_core_fast or is_planar_fast):
        return -1
    var src_row = Int(rec.row_in_slab)
    var need_swap = src_slab != src_tail or src_row != src_tail_last
    if need_swap and world.wave_slots_ptr != 0:
        var mv_idx = Int(entity_index(slab_col_entity_ids(src_tail)[unsafe_offset=src_tail_last]))
        if world.wave_slot_of(mv_idx) != 0:
            return -1
    dst_hdr[].entity_count = UInt16(dst_row + 1)
    var dst_col0_bytes = _hdr_col0_bytes(dst_hdr)
    var ret_off = 0
    if is_core_fast:
        slab_copy_row_shared(src_slab, src_row, dst_slab, dst_row)
        slab_mark_row_epoch(dst_slab, dst_row, world.change_epoch)
    else:
        var sb_n = Int(src_arch_p[].blob_col_count)
        var db_n = Int(dst_arch_p[].blob_col_count)
        var is_prefix = (
            (is_remove == 0 and db_n == sb_n + 1 and Int(dst_arch_p[].blob_comp_ids[sb_n]) == comp_id)
            or (is_remove != 0 and sb_n == db_n + 1 and Int(src_arch_p[].blob_comp_ids[db_n]) == comp_id)
        )
        if is_prefix:
            var c_cols = s_u4 if s_u4 < d_u4 else d_u4
            var z_cols = (d_u4 - c_cols) if zero_new_cols else 0
            _copy_uniform_4b_prefix(src_slab, src_row, dst_slab, dst_row, c_cols, z_cols)
            if not zero_new_cols and is_remove == 0:
                ret_off = dst_col0_bytes + s_u4 * (Int(dst_hdr[].col_stride_64) << 6)
        else:
            slab_copy_row_shared(
                src_slab, src_row, dst_slab, dst_row,
                src_arch_p[].blob_comp_ids, src_arch_p[].blob_elem_sizes,
                dst_arch_p[].blob_comp_ids, dst_arch_p[].blob_elem_sizes,
                src_arch_p[].blob_planar_mask, dst_arch_p[].blob_planar_mask,
                world.comp_planar_layouts_addr(),
            )
        slab_mark_row_all_slots(dst_slab, dst_row, world.change_epoch)
    dst_arch_p[].entity_count += 1
    var ents = world.entities()
    if need_swap:
        slab_copy_row_same_mask(
            src_tail, src_tail_last, src_slab, src_row,
            src_arch_p[].blob_elem_sizes, src_arch_p[].blob_planar_mask,
            src_arch_p[].blob_comp_ids, world.comp_planar_layouts_addr(), s_u4,
        )
        var moved_idx = Int(entity_index(slab_col_entity_ids(src_slab)[unsafe_offset=src_row]))
        var mrec = ents[unsafe_offset=moved_idx]
        mrec.slab_ptr = src_slab
        mrec.row_in_slab = UInt16(src_row)
        mrec.col0_block = UInt8(_hdr_col0_bytes(slab_header(src_slab)) >> 6)
        ents[unsafe_offset=moved_idx] = mrec
        slab_mark_row_epoch(src_slab, src_row, world.change_epoch)
    src_tail_hdr[].entity_count = UInt16(src_tail_last)
    src_arch_p[].entity_count -= 1
    rec.slab_ptr = dst_slab
    rec.archetype_idx = UInt16(dst_arch_idx)
    rec.row_in_slab = UInt16(dst_row)
    rec.col0_block = UInt8(dst_col0_bytes >> 6)
    ents[unsafe_offset=idx] = rec
    return ret_off


@always_inline
def ecs_insert_planar_fast[T: Copyable & Deinitable](
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    entity_id: UInt64, comp_id: Int, val: T,
) -> Bool:
    """Single-lookup planar write: in-place if present, else O(1) inline transition + direct leaf scatter."""
    var idx = Int(entity_index(entity_id))
    if idx <= 0 or idx >= Int(world.max_entities) or comp_id < 64 or comp_id >= MAX_COMPONENTS:
        return False
    var ents = world.entities()
    var rec = ents[unsafe_offset=idx]
    if not rec.is_alive() or world.generation_of(idx) != entity_generation(entity_id):
        return False
    var archs = world.archetypes()
    var src_arch_p = archs.unsafe_offset(Int(rec.archetype_idx))
    var b_slot = src_arch_p[].find_blob_slot(UInt8(comp_id))
    if b_slot >= 0:
        if ((src_arch_p[].blob_planar_mask >> UInt32(b_slot)) & 1) == 0:
            return False
        var hdr_p = slab_header(rec.slab_ptr)
        planar_write_slot_val[T](
            val, rec.slab_ptr, hdr_p, src_arch_p, b_slot, Int(hdr_p[].col_stride_64) << 6, Int(rec.col0_block) << 6, Int(rec.row_in_slab)
        )
        slab_slot_mark_row(rec.slab_ptr, b_slot, Int(rec.row_in_slab), world.change_epoch)
        if (world.observer_mask & HOOK_MASK_DYN_SENTINEL) != 0:
            _fire_observers_comp_id(world, comp_id, OBS_ON_SET, entity_id)
        if (world.comp_hook_mask_lo & HOOK_MASK_DYN_SENTINEL) != 0:
            _fire_comp_lifecycle(world, comp_id, OBS_ON_SET, entity_id)
        return True
    var rc = _try_inline_transition(world, idx, rec, src_arch_p, comp_id, 0, False)
    if rc > 0:
        var dst_hdr_p = slab_header(rec.slab_ptr)
        var dst_st = Int(dst_hdr_p[].col_stride_64) << 6
        comptime if planar_is_all_4b[T]():
            planar_scatter_uniform_4b[T](val, Int(rec.slab_ptr) + rc, dst_st, Int(rec.row_in_slab))
        else:
            planar_scatter_strided[T](val, Int(rec.slab_ptr) + rc, Int(dst_hdr_p[].entity_capacity), dst_st, Int(rec.row_in_slab))
        return True
    if rc < 0:
        if not _ecs_transition_comp_id_slow(world, alloc_fn, free_fn, entity_id, comp_id, 0):
            return False
        rec = ents[unsafe_offset=idx]
    var dst_arch_p = archs.unsafe_offset(Int(rec.archetype_idx))
    var dst_slot = dst_arch_p[].find_blob_slot(UInt8(comp_id))
    if dst_slot < 0 or ((dst_arch_p[].blob_planar_mask >> UInt32(dst_slot)) & 1) == 0:
        return False
    var dst_hdr_p = slab_header(rec.slab_ptr)
    planar_write_slot_val[T](
        val, rec.slab_ptr, dst_hdr_p, dst_arch_p, dst_slot, Int(dst_hdr_p[].col_stride_64) << 6, Int(rec.col0_block) << 6, Int(rec.row_in_slab)
    )
    if rc < 0:
        if (world.observer_mask & HOOK_MASK_DYN_SENTINEL) != 0:
            _fire_observers_comp_id(world, comp_id, OBS_ON_SET, entity_id)
        if (world.comp_hook_mask_lo & HOOK_MASK_DYN_SENTINEL) != 0:
            _fire_comp_lifecycle(world, comp_id, OBS_ON_SET, entity_id)
    return True


@always_inline
def ecs_transition_comp_id(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    entity_id: UInt64, comp_id: Int, is_remove: UInt32,
) -> Bool:
    """Zero-call inline hot path for Edge-cached O(1) archetype graph transitions (IDs 0..255)."""
    var idx = Int(entity_index(entity_id))
    if idx <= 0 or idx >= Int(world.max_entities) or comp_id < 0 or comp_id >= MAX_COMPONENTS:
        return False
    var rec = world.entities()[unsafe_offset=idx]
    if not rec.is_alive() or world.generation_of(idx) != entity_generation(entity_id):
        return False
    var src_arch_p = world.archetypes().unsafe_offset(Int(rec.archetype_idx))
    if _try_inline_transition(world, idx, rec, src_arch_p, comp_id, is_remove, True) >= 0:
        return True
    return _ecs_transition_comp_id_slow(world, alloc_fn, free_fn, entity_id, comp_id, is_remove)


@always_inline
def ecs_transition_component(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    entity_id: UInt64, comp_bit: UInt64, is_remove: UInt32,
) -> Bool:
    """Bitmask wrapper over 256-bit ecs_transition_comp_id."""
    return True if comp_bit == 0 else ecs_transition_comp_id(world, alloc_fn, free_fn, entity_id, Int(count_trailing_zeros(comp_bit)), is_remove)


# =========================================================================
# Checked Component Accessors (Zero Unchecked Column Aliasing)
# =========================================================================
@always_inline
def ecs_set_local_pos(mut world: EcsWorld, entity_id: UInt64, x: Float32, y: Float32, z: Float32):
    var idx = Int(entity_index(entity_id))
    if idx <= 0 or idx >= Int(world.max_entities):
        return
    var rec = world.entities()[unsafe_offset=idx]
    if not rec.is_alive() or world.generation_of(idx) != entity_generation(entity_id):
        return
    var hdr = slab_header(rec.slab_ptr)[]
    if (hdr.comp_mask & COMP_TRANSFORM) == 0:
        return
    var r = Int(rec.row_in_slab)
    var base = Int(rec.slab_ptr) + (Int(rec.col0_block) << 6)
    var stride = Int(hdr.col_stride_64) << 6
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base)[unsafe_offset=r] = x
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + stride)[unsafe_offset=r] = y
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + 2 * stride)[unsafe_offset=r] = z
    slab_mark_row_epoch(rec.slab_ptr, r, world.change_epoch)
    _fire_observers(world, COMP_TRANSFORM, OBS_ON_SET, entity_id)


@always_inline
def ecs_get_pos_checked(
    world: EcsWorld, entity_id: UInt64, mut out_x: Float32, mut out_y: Float32, mut out_z: Float32,
) -> Bool:
    """Checked full-component random lookup: validates alive + generation + COMP_TRANSFORM."""
    var idx = Int(entity_index(entity_id))
    if idx <= 0 or idx >= Int(world.max_entities):
        return False
    var rec = world.entities()[unsafe_offset=idx]
    if not rec.is_alive() or world.generation_of(idx) != entity_generation(entity_id):
        return False
    var hdr_p = slab_header(rec.slab_ptr)
    if (hdr_p[].comp_mask & COMP_TRANSFORM) == 0:
        return False
    var r = Int(rec.row_in_slab)
    var base = Int(rec.slab_ptr) + (Int(rec.col0_block) << 6)
    var stride = Int(hdr_p[].col_stride_64) << 6
    out_x = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=base)[unsafe_offset=r]
    out_y = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=base + stride)[unsafe_offset=r]
    out_z = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=base + 2 * stride)[unsafe_offset=r]
    return True


@always_inline
def ecs_get_local_x_fast(world: EcsWorld, entity_id: UInt64) -> Float32:
    """Checked O(1) generational lookup returning local_x (validates COMP_TRANSFORM)."""
    var x: Float32 = 0.0; var y: Float32 = 0.0; var z: Float32 = 0.0
    return x if ecs_get_pos_checked(world, entity_id, x, y, z) else Float32(0.0)


@always_inline
def ecs_mark_position_synced(mut world: EcsWorld, entity_id: UInt64):
    """Marks a velocity-bearing entity as externally synced so ECS integration skips it once."""
    if not ecs_is_alive(world, entity_id):
        return
    var idx = Int(entity_index(entity_id))
    var ents = world.entities()
    var rec = ents[unsafe_offset=idx]
    if rec.slab_ptr != 0 and (slab_header(rec.slab_ptr)[].comp_mask & COMP_VELOCITY) != 0:
        ents[unsafe_offset=idx].depth_and_alive |= ENTITY_FLAG_POSITION_SYNCED
        slab_header(rec.slab_ptr)[].slab_flags |= SLAB_FLAG_HAS_SYNCED_ENTS
