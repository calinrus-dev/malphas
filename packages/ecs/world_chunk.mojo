from std.memory import OpaquePointer
from std.sys import size_of
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.slab import (
    SLAB_SMALL_BYTES,
    SLAB_SMALL_2K_BYTES,
    SLAB_MEDIUM_BYTES,
    SLAB_LARGE_BYTES,
    CHUNK_TIER_0_TILES,
    CHUNK_TIER_1_TILES,
    CHUNK_TIER_2_TILES,
    SLAB_FLAG_DIRECT_PAL,
    SLAB_FLAG_COLD_DIRECT_PAL,
    SLAB_FLAG_FIXED_TILES,
    COMP_HIERARCHY,
    slab_bytes_for_layout,
    slab_bytes_for_exact_blobs,
    max_tiles_for_planar_slab,
    cold_slab_bytes_for_layout,
    next_slab_tier_bytes,
    next_fixed_tile_tier,
    slab_init,
    slab_init_tiles,
    slab_header,
    slab_col0_block,
    slab_col_entity_ids,
)
from ecs.slab_ops import (
    slab_promote_copy,
    cold_slab_promote_copy,
)
from ecs.archetype import (
    Archetype,
    entity_index,
)
from ecs.world_core import (
    EcsWorld,
    _alloc_raw,
    _record_pal_fns,
    _round_page_4k,
    _zero_u64_aligned,
    _copy_raw_bytes,
)
from ecs.world_arena import (
    _arena_alloc_slab,
    _arena_free_slab,
    _alloc_chunk_mem,
    _free_chunk_mem,
)
from ecs.world_hierarchy import _sync_node_self_ptr


def _arch_ensure_slab_ptrs_cap(
    arch_p: Pointer[Archetype, MutUntrackedOrigin],
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    need_count: Int,
) -> Bool:
    """Maintains a flat contiguous PAL-backed slab pointer array per Archetype (zero truncation)."""
    var cur_cap = Int(arch_p[].slab_ptrs_cap)
    if need_count <= cur_cap and arch_p[].slab_ptrs_ptr != 0:
        return True
    var new_cap = 64 if cur_cap == 0 else cur_cap * 2
    while new_cap < need_count:
        new_cap *= 2
    var new_bytes = _round_page_4k(UInt64(new_cap * 8))
    var new_ptr = _alloc_raw(alloc_fn, new_bytes)
    if new_ptr == 0:
        return False
    var old_ptr = arch_p[].slab_ptrs_ptr
    var cur_cnt = Int(arch_p[].slab_count)
    if old_ptr != 0:
        if cur_cnt > 0:
            _copy_raw_bytes(new_ptr, old_ptr, cur_cnt * 8)
        var old_bytes = _round_page_4k(UInt64(cur_cap * 8))
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(old_ptr)), old_bytes)
    arch_p[].slab_ptrs_ptr = new_ptr
    arch_p[].slab_ptrs_cap = UInt32(new_cap)
    return True


@always_inline
def _arch_push_slab(arch_p: Pointer[Archetype, MutUntrackedOrigin], slab_addr: UInt64):
    var idx = Int(arch_p[].slab_count)
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch_p[].slab_ptrs_ptr))[unsafe_offset=idx] = slab_addr
    slab_header(slab_addr)[].slab_array_idx = UInt32(idx)
    arch_p[].slab_count = UInt32(idx + 1)


def _ensure_cold_slab(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    hot_slab: UInt64,
    arch_p: Pointer[Archetype, MutUntrackedOrigin],
) -> UInt64:
    """Lazily allocates and zero-initializes the sibling cold chunk for hot_slab on first cold touch."""
    var hdr = slab_header(hot_slab)
    if hdr[].cold_slab_ptr != 0:
        return hdr[].cold_slab_ptr
    var c_cols = Int(arch_p[].cold_blob_col_count)
    if c_cols <= 0:
        return 0
    var need = cold_slab_bytes_for_layout(Int(hdr[].entity_capacity), c_cols, arch_p[].cold_blob_elem_sizes)
    var alloc_bytes = 0
    var is_direct = False
    var ptr = _alloc_chunk_mem(world, alloc_fn, need, alloc_bytes, is_direct)
    if ptr == 0:
        return 0
    _zero_u64_aligned(ptr, UInt64(alloc_bytes))
    hdr[].cold_slab_ptr = ptr
    hdr[].cold_capacity_bytes = UInt32(alloc_bytes)
    if is_direct:
        hdr[].slab_flags |= SLAB_FLAG_COLD_DIRECT_PAL
    else:
        hdr[].slab_flags &= ~SLAB_FLAG_COLD_DIRECT_PAL
    return ptr


def _promote_sync_entities(
    mut world: EcsWorld,
    arch_p: Pointer[Archetype, MutUntrackedOrigin],
    new_slab: UInt64,
):
    var new_col0 = slab_col0_block(slab_header(new_slab)[])
    var ents = world.entities()
    var eids = slab_col_entity_ids(new_slab)
    var n_ent = Int(slab_header(new_slab)[].entity_count)
    var has_waves = (arch_p[].comp_mask & COMP_HIERARCHY) != 0 or world.wave_slots_ptr != 0
    for r in range(n_ent):
        var eidx = Int(entity_index(eids[unsafe_offset=r]))
        var rec = ents[unsafe_offset=eidx]
        rec.slab_ptr = new_slab
        rec.col0_block = new_col0
        ents[unsafe_offset=eidx] = rec
        if has_waves:
            _sync_node_self_ptr(world, eidx, rec)
    if has_waves:
        world.waves_dirty = 1


@always_inline
def _init_adaptive_slab(
    slab_addr: UInt64,
    size_bytes: Int,
    arch_p: Pointer[Archetype, MutUntrackedOrigin],
):
    var b_cols = Int(arch_p[].blob_col_count)
    if b_cols > 0:
        var tiles = max_tiles_for_planar_slab(
            size_bytes, b_cols, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask, Int(arch_p[].planar_gran_tiles)
        )
        slab_init_tiles(slab_addr, size_bytes, tiles, arch_p[].comp_mask, b_cols, 0, 0)
    else:
        slab_init(slab_addr, size_bytes, arch_p[].comp_mask, 0, 0, 0, 0)


def _promote_or_chain_fixed(
    mut world: EcsWorld,
    arch_p: Pointer[Archetype, MutUntrackedOrigin],
    tail: UInt64,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> UInt64:
    var hdr = slab_header(tail)
    var b_cols = Int(arch_p[].blob_col_count)
    var c_cols = Int(arch_p[].cold_blob_col_count)
    var cur_tiles = Int(hdr[].entity_capacity) >> 3
    var nxt_tiles = next_fixed_tile_tier(cur_tiles)
    if nxt_tiles > 0 and arch_p[].slab_count == 1 and world.readers == 0:
        var need = slab_bytes_for_exact_blobs(
            nxt_tiles, Int(arch_p[].col_count), b_cols, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask
        )
        var alloc_bytes = 0
        var is_direct = False
        var new_slab = _alloc_chunk_mem(world, alloc_fn, need, alloc_bytes, is_direct)
        if new_slab == 0:
            return 0
        var s_flags = SLAB_FLAG_FIXED_TILES | (SLAB_FLAG_DIRECT_PAL if is_direct else UInt16(0))
        slab_init_tiles(new_slab, alloc_bytes, nxt_tiles, arch_p[].comp_mask, b_cols, c_cols, s_flags)
        slab_promote_copy(
            tail, new_slab, arch_p[].blob_elem_sizes,
            arch_p[].blob_planar_mask, arch_p[].blob_comp_ids, world.comp_planar_layouts_addr(),
        )
        var old_cold = hdr[].cold_slab_ptr
        if old_cold != 0:
            var new_cold = _ensure_cold_slab(world, alloc_fn, new_slab, arch_p)
            if new_cold == 0:
                _free_chunk_mem(world, new_slab, alloc_bytes, is_direct)
                return 0
            cold_slab_promote_copy(
                old_cold, Int(hdr[].entity_capacity),
                new_cold, Int(slab_header(new_slab)[].entity_capacity),
                Int(hdr[].entity_count), c_cols, arch_p[].cold_blob_elem_sizes,
            )
            _free_chunk_mem(
                world, old_cold, Int(hdr[].cold_capacity_bytes),
                (hdr[].slab_flags & SLAB_FLAG_COLD_DIRECT_PAL) != 0,
            )
        _promote_sync_entities(world, arch_p, new_slab)
        _free_chunk_mem(
            world, tail, Int(hdr[].capacity_bytes),
            (hdr[].slab_flags & SLAB_FLAG_DIRECT_PAL) != 0,
        )
        arch_p[].head_slab_ptr = new_slab
        arch_p[].tail_slab_ptr = new_slab
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch_p[].slab_ptrs_ptr))[unsafe_offset=0] = new_slab
        slab_header(new_slab)[].slab_array_idx = 0
        if UInt16(nxt_tiles) > arch_p[].preferred_tier_tiles:
            arch_p[].preferred_tier_tiles = UInt16(nxt_tiles)
        world.total_promotions += 1
        return new_slab

    if not _arch_ensure_slab_ptrs_cap(arch_p, alloc_fn, free_fn, Int(arch_p[].slab_count) + 1):
        return 0
    var need = slab_bytes_for_exact_blobs(
        CHUNK_TIER_2_TILES, Int(arch_p[].col_count), b_cols, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask
    )
    var alloc_bytes = 0
    var is_direct = False
    var chained = _alloc_chunk_mem(world, alloc_fn, need, alloc_bytes, is_direct)
    if chained == 0:
        return 0
    var s_flags = SLAB_FLAG_FIXED_TILES | (SLAB_FLAG_DIRECT_PAL if is_direct else UInt16(0))
    slab_init_tiles(chained, alloc_bytes, CHUNK_TIER_2_TILES, arch_p[].comp_mask, b_cols, c_cols, s_flags)
    slab_header(chained)[].prev_slab_ptr = tail
    hdr[].next_slab_ptr = chained
    arch_p[].tail_slab_ptr = chained
    _arch_push_slab(arch_p, chained)
    arch_p[].preferred_tier_tiles = UInt16(CHUNK_TIER_2_TILES)
    return chained


def _promote_or_chain_adaptive(
    mut world: EcsWorld,
    arch_p: Pointer[Archetype, MutUntrackedOrigin],
    tail: UInt64,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> UInt64:
    var hdr = slab_header(tail)
    var next_bytes = next_slab_tier_bytes(Int(hdr[].capacity_bytes))
    if next_bytes > 0 and arch_p[].slab_count == 1 and world.readers == 0:
        var new_slab = _arena_alloc_slab(world, alloc_fn, next_bytes)
        if new_slab == 0:
            return 0
        _init_adaptive_slab(new_slab, next_bytes, arch_p)
        slab_promote_copy(
            tail, new_slab, arch_p[].blob_elem_sizes,
            arch_p[].blob_planar_mask, arch_p[].blob_comp_ids,
            world.comp_planar_layouts_addr(), Int(arch_p[].uniform_4b_leaf_count),
        )
        _promote_sync_entities(world, arch_p, new_slab)
        _arena_free_slab(world, tail, Int(hdr[].capacity_bytes))
        arch_p[].head_slab_ptr = new_slab
        arch_p[].tail_slab_ptr = new_slab
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch_p[].slab_ptrs_ptr))[unsafe_offset=0] = new_slab
        slab_header(new_slab)[].slab_array_idx = 0
        var new_kib = UInt16(next_bytes >> 10)
        if new_kib > arch_p[].preferred_tier_kib:
            arch_p[].preferred_tier_kib = new_kib
        world.total_promotions += 1
        return new_slab

    if not _arch_ensure_slab_ptrs_cap(arch_p, alloc_fn, free_fn, Int(arch_p[].slab_count) + 1):
        return 0
    var chained = _arena_alloc_slab(world, alloc_fn, SLAB_LARGE_BYTES)
    if chained == 0:
        return 0
    var b_cols = Int(arch_p[].blob_col_count)
    if b_cols > 0 and Int(hdr[].capacity_bytes) == SLAB_LARGE_BYTES:
        slab_init_tiles(chained, SLAB_LARGE_BYTES, Int(hdr[].entity_capacity) >> 3, arch_p[].comp_mask, b_cols, 0, 0)
    else:
        _init_adaptive_slab(chained, SLAB_LARGE_BYTES, arch_p)
    slab_header(chained)[].prev_slab_ptr = tail
    hdr[].next_slab_ptr = chained
    arch_p[].tail_slab_ptr = chained
    _arch_push_slab(arch_p, chained)
    arch_p[].preferred_tier_kib = 16
    return chained


def _alloc_first_slab(
    mut world: EcsWorld,
    arch_p: Pointer[Archetype, MutUntrackedOrigin],
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    initial_bytes: Int,
    initial_tiles: Int,
) -> UInt64:
    if not _arch_ensure_slab_ptrs_cap(arch_p, alloc_fn, free_fn, 1):
        return 0
    var b_cols = Int(arch_p[].blob_col_count)
    var c_cols = Int(arch_p[].cold_blob_col_count)
    if arch_p[].is_fixed_tile_mode():
        var req_tiles = initial_tiles if initial_tiles > 0 else Int(arch_p[].preferred_tier_tiles)
        if req_tiles <= CHUNK_TIER_0_TILES:
            req_tiles = CHUNK_TIER_0_TILES
        elif req_tiles <= CHUNK_TIER_1_TILES:
            req_tiles = CHUNK_TIER_1_TILES
        else:
            req_tiles = CHUNK_TIER_2_TILES
        var need = slab_bytes_for_exact_blobs(
            req_tiles, Int(arch_p[].col_count), b_cols, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask
        )
        var alloc_bytes = 0
        var is_direct = False
        var s = _alloc_chunk_mem(world, alloc_fn, need, alloc_bytes, is_direct)
        if s == 0:
            return 0
        var s_flags = SLAB_FLAG_FIXED_TILES | (SLAB_FLAG_DIRECT_PAL if is_direct else UInt16(0))
        slab_init_tiles(s, alloc_bytes, req_tiles, arch_p[].comp_mask, b_cols, c_cols, s_flags)
        arch_p[].head_slab_ptr = s
        arch_p[].tail_slab_ptr = s
        _arch_push_slab(arch_p, s)
        return s

    var req_bytes = initial_bytes if initial_bytes > 0 else (Int(arch_p[].preferred_tier_kib) << 10)
    if req_bytes < SLAB_SMALL_BYTES:
        req_bytes = SLAB_SMALL_BYTES
    var p_cols = Int(arch_p[].col_count)
    var min_needed = (
        slab_bytes_for_exact_blobs(1, 0, b_cols, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask)
        if b_cols > 0
        else slab_bytes_for_layout(1, p_cols, 0, 0)
    )
    if min_needed > req_bytes:
        if min_needed <= SLAB_SMALL_2K_BYTES:
            req_bytes = SLAB_SMALL_2K_BYTES
        elif min_needed <= SLAB_MEDIUM_BYTES:
            req_bytes = SLAB_MEDIUM_BYTES
        elif min_needed <= SLAB_LARGE_BYTES:
            req_bytes = SLAB_LARGE_BYTES
        else:
            return 0
    var s = _arena_alloc_slab(world, alloc_fn, req_bytes)
    if s == 0:
        return 0
    _init_adaptive_slab(s, req_bytes, arch_p)
    arch_p[].head_slab_ptr = s
    arch_p[].tail_slab_ptr = s
    _arch_push_slab(arch_p, s)
    return s


def _ensure_slab_capacity(
    mut world: EcsWorld,
    arch_idx: Int,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    initial_bytes: Int = 0,
    initial_tiles: Int = 0,
) -> UInt64:
    """
    Hybrid Chunk Allocator:
    - Complex/cold/mixed-blob archetypes: fixed-tile chunks (8 -> 64 -> 512 entities) via SlabArena or direct PAL.
    - Lightweight core or pure 4B/8B planar user archetypes: L1-packed adaptive 1K/2K -> 4K -> 16K SlabArena chunks.
    """
    _record_pal_fns(world, alloc_fn, free_fn)
    var arch_p = world.archetypes().unsafe_offset(arch_idx)
    var tail = arch_p[].tail_slab_ptr
    if tail != 0:
        var hdr = slab_header(tail)
        if hdr[].entity_count < hdr[].entity_capacity:
            return tail
        if arch_p[].is_fixed_tile_mode():
            return _promote_or_chain_fixed(world, arch_p, tail, alloc_fn, free_fn)
        return _promote_or_chain_adaptive(world, arch_p, tail, alloc_fn, free_fn)
    return _alloc_first_slab(world, arch_p, alloc_fn, free_fn, initial_bytes, initial_tiles)
