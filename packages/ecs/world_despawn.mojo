"""Entity removal: compact-to-tail swap-remove and iterative despawn with relation cascades."""

from ecs.archetype import (
    Archetype, ENTITY_FLAG_QUEUED, ENTITY_GEN_MASK, INVALID_ENTITY, OBS_ON_REMOVE, entity_index,
)
from ecs.slab import (
    COMP_HIERARCHY, SLAB_FLAG_COLD_DIRECT_PAL, SLAB_FLAG_DIRECT_PAL, SLAB_FLAG_HAS_SYNCED_ENTS, SLAB_HEADER_BYTES, SlabHeader,
    slab_header, slab_tile_epoch_lane_bytes,
)
from ecs.slab_ops import cold_slab_copy_row_same_mask, slab_copy_row_same_mask
from ecs.sparse_rel import (
    REL_FLAG_ON_DELETE_CASCADE, RelationEdge, relation_type_flags, relation_unlink_edge, sparse_pool_remove,
)
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world_arena import _free_chunk_mem
from ecs.world_chunk import _ensure_cold_slab
from ecs.world_core import EcsWorld, _fire_entity_callbacks, ecs_is_alive
from ecs.world_hierarchy import _detach_hierarchy_node, _sync_node_self_ptr, ecs_reparent
from ecs.world_storage import ecs_remove_sparse_component


# =========================================================================
# O(1) Compact-to-Tail Swap-Remove (Hot + Cold Sibling + Contiguous Array)
# =========================================================================
@fieldwise_init
struct RowSite(TrivialRegisterPassable):
    """One row of a chunk, with the chunk geometry read once from its header.

    Every address is an offset from `base`: `unsafe_from_address` tests for null each time, and stores to the
    chunk make the compiler reload the header.
    """
    var base: Pointer[UInt8, MutUntrackedOrigin]
    var row: Int
    var epoch_bytes: Int
    var col0_bytes: Int
    var stride: Int

    @staticmethod
    @always_inline
    def of(slab: UInt64, row: Int) -> Self:
        var hdr = slab_header(slab)
        var epoch_bytes = Int(hdr[].epoch_col_bytes)
        return Self(
            hdr.unsafe_bitcast[UInt8](), row, epoch_bytes,
            SLAB_HEADER_BYTES + epoch_bytes + Int(hdr[].ent_col_bytes), Int(hdr[].col_stride_64) << 6,
        )

    @always_inline
    def hdr(self) -> Pointer[SlabHeader, MutUntrackedOrigin]:
        return self.base.unsafe_bitcast[SlabHeader]()

    @always_inline
    def entity(self) -> Pointer[UInt64, MutUntrackedOrigin]:
        return self.base.unsafe_offset(SLAB_HEADER_BYTES + self.epoch_bytes).unsafe_bitcast[UInt64]().unsafe_offset(self.row)

    @always_inline
    def leaf(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        return self.base.unsafe_offset(self.col0_bytes).unsafe_bitcast[UInt32]().unsafe_offset(self.row)

    @always_inline
    def tile(self) -> Int:
        return (self.row >> 3) & 63

    @always_inline
    def epochs(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        return self.base.unsafe_offset(SLAB_HEADER_BYTES).unsafe_bitcast[UInt32]()

    @always_inline
    def lane(self) -> Int:
        """Step in UInt32 between the tile epochs of two slots, 0 for a chunk of one tile."""
        return slab_tile_epoch_lane_bytes(Int(self.hdr()[].entity_capacity) >> 3) >> 2

    @always_inline
    def copy_uniform_4b(self, src: Self, copy_cols: Int, zero_cols: Int = 0):
        """Copies the entity id and the first `copy_cols` leaf columns, then zeroes the next `zero_cols`."""
        self.entity()[] = src.entity()[]
        var d = self.leaf()
        var s = src.leaf()
        for _ in range(copy_cols):
            d[] = s[]
            d = d.unsafe_offset(self.stride >> 2)
            s = s.unsafe_offset(src.stride >> 2)
        for _ in range(zero_cols):
            d[] = 0
            d = d.unsafe_offset(self.stride >> 2)

    @always_inline
    def mark(self, epoch: UInt32, slots: Int):
        """Marks the row in the transform and editor channels and in the epochs of its first `slots` slots."""
        var hdr = self.hdr()
        var bit = UInt64(1) << UInt64(self.tile())
        hdr[].dirty_pos.changed_sim_mask |= bit
        hdr[].dirty_pos.changed_editor_mask |= bit
        hdr[].slab_max_epoch = max(hdr[].slab_max_epoch, epoch)
        var lane = self.lane()
        var te = self.epochs().unsafe_offset(self.tile())
        if lane != 0:
            te[] = max(te[], epoch)
        if slots <= 1:
            return
        var meta = self.epochs().unsafe_offset(slots * lane)
        for _ in range(1, slots):
            if lane != 0:
                te = te.unsafe_offset(lane)
                te[] = max(te[], epoch)
            meta[] = max(meta[], epoch)
            meta = meta.unsafe_offset(2)

    @always_inline
    def carry_epochs(self, src: Self, slots: Int):
        """The tile of this row keeps every slot epoch and dirty channel that the tile of the moved row had."""
        var sh = src.hdr()
        var dh = self.hdr()
        var to_tile = UInt64(self.tile())
        var from_tile = UInt64(src.tile())
        var masks = sh[].dirty_ch1_kinematics | sh[].dirty_ch2_render | sh[].dirty_cold_mask
        if (masks | UInt64(sh[].cold_max_epoch) | UInt64(sh[].slab_flags & SLAB_FLAG_HAS_SYNCED_ENTS)) != 0:
            dh[].slab_flags |= sh[].slab_flags & SLAB_FLAG_HAS_SYNCED_ENTS
            dh[].dirty_ch1_kinematics |= ((sh[].dirty_ch1_kinematics >> from_tile) & 1) << to_tile
            dh[].dirty_ch2_render |= ((sh[].dirty_ch2_render >> from_tile) & 1) << to_tile
            dh[].dirty_cold_mask |= ((sh[].dirty_cold_mask >> from_tile) & 1) << to_tile
            dh[].cold_max_epoch = max(dh[].cold_max_epoch, sh[].cold_max_epoch)
        if slots <= 1:
            return
        var s_lane = src.lane()
        var d_lane = self.lane()
        var s_te = src.epochs().unsafe_offset(src.tile())
        var d_te = self.epochs().unsafe_offset(self.tile())
        var s_meta = src.epochs().unsafe_offset(slots * s_lane)
        var d_meta = self.epochs().unsafe_offset(slots * d_lane)
        for _ in range(1, slots):
            s_te = s_te.unsafe_offset(s_lane)
            d_te = d_te.unsafe_offset(d_lane)
            var epoch = max(s_te[], s_meta[unsafe_offset=1]) if s_lane != 0 else s_meta[]
            var known = max(d_te[], d_meta[unsafe_offset=1]) if d_lane != 0 else d_meta[]
            if epoch > known:
                if d_lane != 0:
                    d_te[] = epoch
                d_meta[] = max(d_meta[], epoch)
            s_meta = s_meta.unsafe_offset(2)
            d_meta = d_meta.unsafe_offset(2)


@no_inline
def _copy_row_any_layout(
    world: EcsWorld, arch_p: Pointer[Archetype, MutUntrackedOrigin], src: UInt64, src_row: Int, dst: UInt64, dst_row: Int,
):
    """Out of line: its by-value layout vectors would spill in every inlined despawn and transition."""
    slab_copy_row_same_mask(
        src, src_row, dst, dst_row, arch_p[].blob_elem_sizes,
        arch_p[].blob_planar_mask, arch_p[].blob_comp_ids, world.comp_planar_layouts_addr(),
    )


@always_inline
def _backfill_row(
    mut world: EcsWorld, arch_p: Pointer[Archetype, MutUntrackedOrigin], tail: UInt64, last: Int, slab: UInt64, row: Int,
) -> Int:
    """Moves the last hot row of the archetype into the hole at `row`. Returns the index of the moved entity."""
    var hole = RowSite.of(slab, row)
    var moved = RowSite.of(tail, last)
    var slots = Int(arch_p[].blob_col_count)
    var leaves = Int(arch_p[].uniform_4b_leaf_count)
    if leaves > 0 and arch_p[].active_col_mask == 0:
        hole.copy_uniform_4b(moved, leaves)
    else:
        _copy_row_any_layout(world, arch_p, tail, last, slab, row)
    var idx = Int(entity_index(hole.entity()[]))
    var rec = world.entities().unsafe_offset(idx)
    rec[].slab_ptr = slab
    rec[].row_in_slab = UInt16(row)
    rec[].col0_block = UInt8(hole.col0_bytes >> 6)
    hole.mark(world.change_epoch, 1)
    hole.carry_epochs(moved, slots)
    return idx


def _release_tail_slab(mut world: EcsWorld, arch_p: Pointer[Archetype, MutUntrackedOrigin]):
    """Unlinks the empty tail chunk of an archetype and recycles its hot and cold memory."""
    var tail = arch_p[].tail_slab_ptr
    var tail_hdr = slab_header(tail)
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
    if tail_last < 0:
        # A spawn or transition that reserved a chunk and then failed leaves an empty tail.
        _release_tail_slab(world, arch_p)
        tail = arch_p[].tail_slab_ptr
        tail_hdr = slab_header(tail)
        tail_last = Int(tail_hdr[].entity_count) - 1
    var has_waves = (tail_hdr[].comp_mask & COMP_HIERARCHY) != 0 or world.wave_slots_ptr != 0

    if slab != tail or row != tail_last:
        var moved_idx = _backfill_row(world, arch_p, tail, tail_last, slab, row)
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
        if has_waves and world.wave_slot_of(moved_idx) > 0:
            var mrec = world.entities()[unsafe_offset=moved_idx]
            _sync_node_self_ptr(world, moved_idx, mrec)
            world.depth_clean()[unsafe_offset=mrec.depth()] = 0
            world.waves_dirty = 1

    tail_hdr[].entity_count = UInt16(tail_last)
    if arch_p[].entity_count > 0:
        arch_p[].entity_count -= 1
    if tail_last == 0:
        _release_tail_slab(world, arch_p)


# =========================================================================
# Iterative Deduplicated Despawn (M:N Cascades + Deep Subtree Despawn)
# =========================================================================
@always_inline
def _enqueue_victim_dedup(mut world: EcsWorld, victim: UInt64, q: Pointer[UInt64, MutUntrackedOrigin], mut tail: Int):
    if not ecs_is_alive(world, victim):
        return
    var vidx = Int(entity_index(victim))
    var ents = world.entities()
    var vrec = ents[unsafe_offset=vidx]
    if (vrec.depth_and_alive & ENTITY_FLAG_QUEUED) != 0:
        return
    vrec.depth_and_alive |= ENTITY_FLAG_QUEUED
    ents[unsafe_offset=vidx] = vrec
    q[unsafe_offset=tail] = victim; tail += 1


def _drop_sparse_entries(mut world: EcsWorld, entity_id: UInt64, idx: Int):
    """Removes every sparse component of a dying entity.

    An on_remove callback can add an entry to a pool already visited, so this repeats until a pass finds none.
    One pass per pool settles any chain. What is left comes from a cycle and goes without callbacks.
    """
    var with_callbacks = Int(world.sparse_pool_count)
    var found = True
    while found:
        found = False
        for sp in range(Int(world.sparse_pool_count)):
            if with_callbacks > 0:
                found = ecs_remove_sparse_component(world, entity_id, Int(world.sparse_pools()[unsafe_offset=sp].comp_id)) or found
            else:
                _ = sparse_pool_remove(world.sparse_pools()[unsafe_offset=sp], idx)
        with_callbacks -= 1


def _ecs_despawn_single(
    mut world: EcsWorld, entity_id: UInt64, q: Pointer[UInt64, MutUntrackedOrigin],
    mut q_tail: Int, has_queue: Bool, include_childof: Bool,
) -> Bool:
    """Despawns one entity and appends deduplicated cascade / ChildOf victims directly into q."""
    if not ecs_is_alive(world, entity_id):
        return False
    var idx = Int(entity_index(entity_id))
    var ents = world.entities()
    var rec = ents[unsafe_offset=idx]

    if (world.observer_mask | world.comp_hook_mask_lo | UInt64(world.sparse_pool_count)) != 0:
        # QUEUED makes a despawn of this entity from its own callback a no-op.
        ents[unsafe_offset=idx].depth_and_alive |= ENTITY_FLAG_QUEUED
        _fire_entity_callbacks(world, world.archetypes()[unsafe_offset=Int(rec.archetype_idx)].mask256(), OBS_ON_REMOVE, entity_id)
        _drop_sparse_entries(world, entity_id, idx)
        # A callback may move the entity (add or remove a component) or its row (despawn a neighbour).
        rec = ents[unsafe_offset=idx]

    _detach_hierarchy_node(world, idx)
    # Compact-to-tail swap-remove from hot+cold chunk (auto-recycles/frees emptied tail chunk)
    _slab_swap_remove_row(world, rec.slab_ptr, Int(rec.row_in_slab), Int(rec.archetype_idx))

    # Invalidate entity handle & recycle slot (31-bit non-zero generation prevents wraparound)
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

    # Clean up M:N relations, enqueue cascade / ChildOf victims, and turn the other children into roots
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
            relation_unlink_edge(world.relations, cur_in)
            if (is_cascade or is_child) and has_queue:
                _enqueue_victim_dedup(world, ce.source_entity, q, q_tail)
                world.relations.worklist_base = UInt32(q_tail)
            elif ce.rel_id == co_rel and ecs_is_alive(world, ce.source_entity):
                var af = Pointer(to=world.alloc_fn_addr).unsafe_bitcast[AllocPagesFn]()[]
                var ff = Pointer(to=world.free_fn_addr).unsafe_bitcast[FreePagesFn]()[]
                _ = ecs_reparent(world, af, ff, ce.source_entity, INVALID_ENTITY, require_core_comps=False)
            cur_in = nxt_in
    return True


def _drop_done_victims(q: Pointer[UInt64, MutUntrackedOrigin], base: Int, head: Int, tail: Int) -> Int:
    """Moves the pending victims down to `base` and returns the new tail.

    A pending victim is alive and listed once. Calling this when the done entries outnumber the pending ones
    keeps the list within its 2 * max_entities, also when callbacks spawn more victims or nest.
    Written inside the loop of `_ecs_despawn_bfs`, this copy hangs the Mojo 1.3.0 compiler.
    """
    for k in range(head, tail):
        q[unsafe_offset=base + k - head] = q[unsafe_offset=k]
    return base + tail - head


def _ecs_despawn_bfs(mut world: EcsWorld, entity_id: UInt64, include_childof: Bool) -> UInt32:
    if world.readers != 0 or not ecs_is_alive(world, entity_id):
        return 0
    if world.relations.edges_ptr == 0 or world.relations.worklist_ptr == 0:
        if (world.entities()[unsafe_offset=Int(entity_index(entity_id))].depth_and_alive & ENTITY_FLAG_QUEUED) != 0:
            return 0
        var dummy = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=64)
        var tail = 0
        return UInt32(1) if _ecs_despawn_single(world, entity_id, dummy, tail, False, False) else UInt32(0)
    var q = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.worklist_ptr))
    # Callbacks may despawn or reparent: they queue behind the victims already listed here.
    var base = Int(world.relations.worklist_base)
    var head = base; var tail = base; var killed: UInt32 = 0
    _enqueue_victim_dedup(world, entity_id, q, tail)
    while head < tail:
        if head - base > tail - head:
            tail = _drop_done_victims(q, base, head, tail)
            head = base
        world.relations.worklist_base = UInt32(tail)
        var cur = q[unsafe_offset=head]; head += 1
        if _ecs_despawn_single(world, cur, q, tail, True, include_childof):
            killed += 1
    world.relations.worklist_base = UInt32(base)
    return killed


def ecs_despawn(mut world: EcsWorld, entity_id: UInt64) -> Bool:
    """Reentrancy-safe iterative despawn with unbounded deduplicated OnDeleteTarget cascade."""
    return _ecs_despawn_bfs(world, entity_id, False) > 0


def ecs_despawn_recursive(mut world: EcsWorld, entity_id: UInt64) -> UInt32:
    """Iteratively despawns entity_id, its entire ChildOf subtree, and any OnDeleteCascade victims."""
    return _ecs_despawn_bfs(world, entity_id, True)
