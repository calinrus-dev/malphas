from std.memory import OpaquePointer
from std.bit import count_trailing_zeros, pop_count
from std.sys import size_of
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.registry import (
    STORAGE_TABLE_BLOB,
    STORAGE_TABLE_COLD,
    STORAGE_TABLE_PLANAR_SOA,
    CompPlanarLayout,
    ComponentDesc,
)
from ecs.slab import (
    SLAB_SMALL_BYTES,
    SLAB_SMALL_2K_BYTES,
    SLAB_MEDIUM_BYTES,
    SLAB_LARGE_BYTES,
    MAX_BLOB_COLS_PER_ARCH,
    MAX_BYTES_PER_ENTITY,
    active_col_mask_for_comps,
    pack_planar_slot_meta,
    slab_bytes_for_exact_blobs,
)
from ecs.archetype import (
    MAX_ARCHETYPES,
    ARCH_HASH_SLOTS,
    ARCH_FLAG_ADAPTIVE_PLANAR,
    Archetype,
    compute_archetype_hash_256,
)
from ecs.world_core import (
    SLAB_ARENA_BLOCK_BYTES,
    MAX_ARENA_BLOCKS,
    EcsWorld,
    _alloc_raw,
    _round_page_4k,
)


# =========================================================================
# PAL SlabArena (64 KiB Super-Blocks + 1K/2K/4K/16K Freelists + Direct PAL)
# =========================================================================
@always_inline
def _arena_alloc_slab(mut world: EcsWorld, alloc_fn: AllocPagesFn, size_bytes: Int) -> UInt64:
    if size_bytes == SLAB_LARGE_BYTES and world.free_slab_16k != 0:
        var s = world.free_slab_16k
        world.free_slab_16k = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(s))[]
        return s
    if size_bytes == SLAB_MEDIUM_BYTES and world.free_slab_4k != 0:
        var s = world.free_slab_4k
        world.free_slab_4k = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(s))[]
        return s
    if size_bytes == SLAB_SMALL_2K_BYTES and world.free_slab_2k != 0:
        var s = world.free_slab_2k
        world.free_slab_2k = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(s))[]
        return s
    if size_bytes == SLAB_SMALL_BYTES and world.free_slab_1k != 0:
        var s = world.free_slab_1k
        world.free_slab_1k = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(s))[]
        return s

    var sz = UInt64(size_bytes)
    if world.arena_cur_ptr + sz <= world.arena_end_ptr:
        var res = world.arena_cur_ptr
        world.arena_cur_ptr += sz
        return res

    var n_blk = Int(world.arena_block_count)
    if n_blk >= MAX_ARENA_BLOCKS:
        return 0
    var blk = _alloc_raw(alloc_fn, SLAB_ARENA_BLOCK_BYTES)
    if blk == 0:
        return 0
    world.arena_blocks()[unsafe_offset=n_blk] = blk
    world.arena_block_count = UInt32(n_blk + 1)
    world.arena_cur_ptr = blk + sz
    world.arena_end_ptr = blk + SLAB_ARENA_BLOCK_BYTES
    return blk


@always_inline
def _arena_free_slab(mut world: EcsWorld, slab_addr: UInt64, size_bytes: Int):
    var p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(slab_addr))
    if size_bytes == SLAB_LARGE_BYTES:
        p[] = world.free_slab_16k
        world.free_slab_16k = slab_addr
    elif size_bytes == SLAB_MEDIUM_BYTES:
        p[] = world.free_slab_4k
        world.free_slab_4k = slab_addr
    elif size_bytes == SLAB_SMALL_2K_BYTES:
        p[] = world.free_slab_2k
        world.free_slab_2k = slab_addr
    elif size_bytes == SLAB_SMALL_BYTES:
        p[] = world.free_slab_1k
        world.free_slab_1k = slab_addr


def _alloc_chunk_mem(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    needed_bytes: Int,
    mut out_alloc_bytes: Int,
    mut out_is_direct: Bool,
) -> UInt64:
    """Routes <= 16 KiB chunks to O(1) SlabArena tiers and > 16 KiB chunks directly to PAL alloc_fn."""
    if needed_bytes <= SLAB_SMALL_BYTES:
        out_alloc_bytes = SLAB_SMALL_BYTES
        out_is_direct = False
        return _arena_alloc_slab(world, alloc_fn, SLAB_SMALL_BYTES)
    if needed_bytes <= SLAB_SMALL_2K_BYTES:
        out_alloc_bytes = SLAB_SMALL_2K_BYTES
        out_is_direct = False
        return _arena_alloc_slab(world, alloc_fn, SLAB_SMALL_2K_BYTES)
    if needed_bytes <= SLAB_MEDIUM_BYTES:
        out_alloc_bytes = SLAB_MEDIUM_BYTES
        out_is_direct = False
        return _arena_alloc_slab(world, alloc_fn, SLAB_MEDIUM_BYTES)
    if needed_bytes <= SLAB_LARGE_BYTES:
        out_alloc_bytes = SLAB_LARGE_BYTES
        out_is_direct = False
        return _arena_alloc_slab(world, alloc_fn, SLAB_LARGE_BYTES)
    var page_bytes = _round_page_4k(UInt64(needed_bytes))
    var ptr = _alloc_raw(alloc_fn, page_bytes)
    out_alloc_bytes = Int(page_bytes)
    out_is_direct = True
    return ptr


def _free_chunk_mem(mut world: EcsWorld, addr: UInt64, alloc_bytes: Int, is_direct: Bool):
    """Recycles <= 16 KiB SlabArena chunks or frees > 16 KiB direct PAL chunks cleanly with zero leaks."""
    if addr == 0 or alloc_bytes <= 0:
        return
    if not is_direct:
        _arena_free_slab(world, addr, alloc_bytes)
        return
    if world.free_fn_addr != 0:
        var ff = Pointer(to=world.free_fn_addr).unsafe_bitcast[FreePagesFn]()[]
        ff(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(addr)), UInt64(alloc_bytes))
        return
    var p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(addr))
    p[unsafe_offset=0] = world.retired_direct_slabs
    p[unsafe_offset=1] = UInt64(alloc_bytes)
    world.retired_direct_slabs = addr


# =========================================================================
# Archetype Graph (256-bit CompMask256 + 32 Hot & 32 Cold Blob Columns)
# =========================================================================
def _scan_word_blobs_ptr(
    descs: Pointer[ComponentDesc, MutUntrackedOrigin],
    layouts: Pointer[CompPlanarLayout, MutUntrackedOrigin],
    word_bits: UInt64,
    base_cid: Int,
    arch_p: Pointer[Archetype, MutUntrackedOrigin],
    mut h_cnt: Int,
    mut h_bytes: Int,
    mut c_cnt: Int,
    mut c_bytes: Int,
    mut all_planar_4p: Bool,
    mut all_4b_leaves: Bool,
    mut total_4b_leaves: Int,
    mut max_gran_tiles: Int,
) -> Bool:
    var scan = word_bits
    while scan != 0:
        var bit_i = Int(count_trailing_zeros(scan))
        scan &= scan - 1
        var cid = base_cid + bit_i
        var d = descs[unsafe_offset=cid]
        if (d.storage_kind == STORAGE_TABLE_BLOB or d.storage_kind == STORAGE_TABLE_PLANAR_SOA) and d.size_bytes > 0:
            if h_cnt >= MAX_BLOB_COLS_PER_ARCH:
                return False
            arch_p[].blob_comp_ids[h_cnt] = UInt8(cid)
            if d.storage_kind == STORAGE_TABLE_PLANAR_SOA:
                var lay = layouts[unsafe_offset=cid]
                var lc = Int(lay.leaf_count)
                if lc > 0:
                    var min_lsz = 8
                    for k in range(lc):
                        var lsz = Int(lay.leaf_sizes[k])
                        if lsz < min_lsz:
                            min_lsz = lsz
                        if lsz != 4:
                            all_4b_leaves = False
                    var min_shift = 3 if min_lsz >= 8 else (2 if min_lsz >= 4 else (1 if min_lsz >= 2 else 0))
                    if min_shift < 2:
                        all_planar_4p = False
                    else:
                        var gt = (64 >> min_shift) >> 3
                        if gt > max_gran_tiles:
                            max_gran_tiles = gt
                    total_4b_leaves += lc
                    arch_p[].blob_elem_sizes[h_cnt] = pack_planar_slot_meta(lc, lay.sum_leaf_bytes(), min_shift)
                    arch_p[].blob_planar_mask |= UInt32(1) << UInt32(h_cnt)
                else:
                    all_planar_4p = False
                    all_4b_leaves = False
                    arch_p[].blob_elem_sizes[h_cnt] = d.size_bytes
            else:
                all_planar_4p = False
                all_4b_leaves = False
                arch_p[].blob_elem_sizes[h_cnt] = d.size_bytes
            h_bytes += Int(d.size_bytes)
            if h_bytes > MAX_BYTES_PER_ENTITY:
                return False
            h_cnt += 1
        elif d.storage_kind == STORAGE_TABLE_COLD and d.size_bytes > 0:
            if c_cnt >= MAX_BLOB_COLS_PER_ARCH:
                return False
            arch_p[].cold_blob_comp_ids[c_cnt] = UInt8(cid)
            arch_p[].cold_blob_elem_sizes[c_cnt] = d.size_bytes
            c_bytes += Int(d.size_bytes)
            if c_bytes > MAX_BYTES_PER_ENTITY:
                return False
            c_cnt += 1
    return True


def _find_or_create_archetype_256(
    mut world: EcsWorld,
    w0: UInt64,
    w1: UInt64,
    w2: UInt64,
    w3: UInt64,
    prefab_pair: UInt64,
) -> Int:
    """1-slot hot cache + O(1) open-addressing hash lookup across 1024 256-bit archetypes."""
    if (
        world.last_arch_idx >= 0
        and world.last_arch_mask_lo == w0
        and world.last_arch_mask_hi == w1
        and world.last_arch_mask_w2 == w2
        and world.last_arch_mask_w3 == w3
        and world.last_arch_prefab == prefab_pair
    ):
        return Int(world.last_arch_idx)

    var h = compute_archetype_hash_256(w0, w1, w2, w3, prefab_pair)
    var ah = world.arch_hash()
    var archs = world.archetypes()
    var mask = ARCH_HASH_SLOTS - 1
    var slot = Int(h) & mask
    for _ in range(ARCH_HASH_SLOTS):
        var entry = Int(ah[unsafe_offset=slot])
        if entry < 0:
            var n = Int(world.archetype_count)
            if n >= MAX_ARCHETYPES:
                return -1
            # Initialize directly in-place inside world.archetypes()[n] (zero 512B stack copy!)
            var arch_p = archs.unsafe_offset(n)
            arch_p[] = Archetype.empty()
            var col_m = active_col_mask_for_comps(w0)
            arch_p[].archetype_hash = h
            arch_p[].comp_mask = w0
            arch_p[].comp_mask_hi = w1
            arch_p[].comp_mask_w2 = w2
            arch_p[].comp_mask_w3 = w3
            arch_p[].prefab_pair = prefab_pair
            arch_p[].active_col_mask = col_m
            arch_p[].col_count = UInt16(pop_count(col_m))

            var h_cnt = 0
            var h_bytes = 0
            var c_cnt = 0
            var c_bytes = 0
            var all_planar_4p = True
            var all_4b_leaves = True
            var total_4b_leaves = 0
            var max_gran_tiles = 1
            var descs = world.comp_descs()
            var layouts = world.comp_planar_layouts()
            if not _scan_word_blobs_ptr(descs, layouts, w1, 64, arch_p, h_cnt, h_bytes, c_cnt, c_bytes, all_planar_4p, all_4b_leaves, total_4b_leaves, max_gran_tiles):
                return -1
            if not _scan_word_blobs_ptr(descs, layouts, w2, 128, arch_p, h_cnt, h_bytes, c_cnt, c_bytes, all_planar_4p, all_4b_leaves, total_4b_leaves, max_gran_tiles):
                return -1
            if not _scan_word_blobs_ptr(descs, layouts, w3, 192, arch_p, h_cnt, h_bytes, c_cnt, c_bytes, all_planar_4p, all_4b_leaves, total_4b_leaves, max_gran_tiles):
                return -1
            arch_p[].blob_col_count = UInt16(h_cnt)
            arch_p[].blob_bytes_per_ent = UInt16(h_bytes)
            arch_p[].cold_blob_col_count = UInt16(c_cnt)
            arch_p[].cold_blob_bytes_per_ent = UInt16(c_bytes)
            if (
                arch_p[].col_count == 0
                and c_cnt == 0
                and h_cnt > 0
                and all_planar_4p
                and slab_bytes_for_exact_blobs(8, 0, h_cnt, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask) <= SLAB_LARGE_BYTES
            ):
                arch_p[].arch_flags = ARCH_FLAG_ADAPTIVE_PLANAR
                arch_p[].planar_gran_tiles = UInt8(max_gran_tiles)
                if all_4b_leaves and total_4b_leaves > 0 and total_4b_leaves <= 255:
                    arch_p[].uniform_4b_leaf_count = UInt8(total_4b_leaves)

            ah[unsafe_offset=slot] = Int16(n)
            world.archetype_count = UInt32(n + 1)
            world.archetype_generation += 1
            world.last_arch_mask_lo = w0
            world.last_arch_mask_hi = w1
            world.last_arch_mask_w2 = w2
            world.last_arch_mask_w3 = w3
            world.last_arch_prefab = prefab_pair
            world.last_arch_idx = Int32(n)
            return n
        var ex_p = archs.unsafe_offset(entry)
        if (
            ex_p[].comp_mask == w0
            and ex_p[].comp_mask_hi == w1
            and ex_p[].comp_mask_w2 == w2
            and ex_p[].comp_mask_w3 == w3
            and ex_p[].prefab_pair == prefab_pair
        ):
            world.last_arch_mask_lo = w0
            world.last_arch_mask_hi = w1
            world.last_arch_mask_w2 = w2
            world.last_arch_mask_w3 = w3
            world.last_arch_prefab = prefab_pair
            world.last_arch_idx = Int32(entry)
            return entry
        slot = (slot + 1) & mask
    return -1


@always_inline
def _find_or_create_archetype_128(
    mut world: EcsWorld,
    comp_mask_lo: UInt64,
    comp_mask_hi: UInt64,
    prefab_pair: UInt64,
) -> Int:
    return _find_or_create_archetype_256(world, comp_mask_lo, comp_mask_hi, 0, 0, prefab_pair)


@always_inline
def _find_or_create_archetype(mut world: EcsWorld, comp_mask: UInt64, prefab_pair: UInt64) -> Int:
    return _find_or_create_archetype_256(world, comp_mask, 0, 0, 0, prefab_pair)


def _find_archetype_256(
    world: EcsWorld,
    w0: UInt64,
    w1: UInt64,
    w2: UInt64,
    w3: UInt64,
    prefab_pair: UInt64,
) -> Int:
    """Read-only O(1) 256-bit archetype hash probe (zero mutation; used by atomic snapshot pre-checks)."""
    var h = compute_archetype_hash_256(w0, w1, w2, w3, prefab_pair)
    var ah = world.arch_hash()
    var archs = world.archetypes()
    var mask = ARCH_HASH_SLOTS - 1
    var slot = Int(h) & mask
    for _ in range(ARCH_HASH_SLOTS):
        var entry = Int(ah[unsafe_offset=slot])
        if entry < 0:
            return -1
        var ex_p = archs.unsafe_offset(entry)
        if (
            ex_p[].comp_mask == w0
            and ex_p[].comp_mask_hi == w1
            and ex_p[].comp_mask_w2 == w2
            and ex_p[].comp_mask_w3 == w3
            and ex_p[].prefab_pair == prefab_pair
        ):
            return entry
        slot = (slot + 1) & mask
    return -1


@always_inline
def _find_archetype_128(
    world: EcsWorld,
    comp_mask_lo: UInt64,
    comp_mask_hi: UInt64,
    prefab_pair: UInt64,
) -> Int:
    return _find_archetype_256(world, comp_mask_lo, comp_mask_hi, 0, 0, prefab_pair)
