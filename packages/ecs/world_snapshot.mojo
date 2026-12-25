from std.memory import OpaquePointer
from std.bit import count_trailing_zeros, pop_count
from std.sys import size_of
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.registry import (
    STORAGE_TABLE_BLOB, STORAGE_TABLE_COLD, STORAGE_SPARSE_SET, CompMask256,
)
from ecs.sparse_rel import RelationTypeDesc, sparse_pool_set
from ecs.slab import (
    align_up_64, SLAB_HEADER_BYTES, SLAB_SMALL_BYTES, SLAB_LARGE_BYTES,
    CHUNK_TIER_0_TILES, CHUNK_TIER_1_TILES, CHUNK_TIER_2_TILES, COMP_RENDER, COMP_HIERARCHY, COL_GPU_SLOT,
    slab_header, slab_has_col, slab_col0_block, slab_col_entity_ids, slab_col_u32,
    slab_col_byte_offset, slab_blob_col_addr, cold_slab_col_addr, slab_mark_cold_all_epochs,
)
from ecs.slab_ops import slab_mark_all_slots
from ecs.archetype import ENTITY_GEN_MASK, INVALID_ENTITY, Archetype, EntityRecord, entity_generation, entity_index, make_depth_alive
from ecs.world_core import (
    EcsWorld, _alloc_raw, _round_page_4k, _zero_u64_aligned,
    _copy_raw_bytes, _fire_world_hooks_snapshot,
)
from ecs.world_arena import _find_or_create_archetype_256
from ecs.world_chunk import _ensure_cold_slab, _ensure_slab_capacity
from ecs.world_storage import (
    ecs_register_component_at_id, _ensure_relations_init, ecs_register_relation, ecs_add_relation,
)
from ecs.world_spawn import ecs_spawn_dynamic_archetype_256, ecs_spawn_batch_dynamic_256
from ecs.world_runtime import ecs_world_reset
from ecs.snapshot_ids import _snapshot_match_schemas, _snapshot_register_schemas
from ecs.world_snapshot_save import BLOB_SNAP_PLANAR_COLS, _planar_layout_packed, ecs_world_snapshot_save
from ecs.world_snapshot_val import (
    SNAP_FLAG_HAS_SPARSE, SNAP_FLAG_HAS_RELATIONS,
    SNAP_FLAG_EXACT_HANDLES, SNAP_FLAG_HAS_GENERATIONS, SNAP_FLAG_HAS_SCHEMAS, _align_up_4, _read_u64_align4,
    _read_u32, _read_u16, _read_u8,
    _snapshot_validate_pass1, _map_exact_handles, _rebuild_restored_hierarchy_buckets, _spawn_exact_handles_arch,
)

def _spawn_exact_handles_batch(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    arch_idx: Int, eids_src_addr: UInt64, n_ent: Int, sp_eids: Pointer[UInt64, MutUntrackedOrigin],
) -> Int:
    """Bulk slab-level exact-handle restore when no render columns, observers, or hooks are active."""
    var ents = world.entities()
    var gens = world.generations()
    var arch_p = world.archetypes().unsafe_offset(arch_idx)
    var init_b = SLAB_LARGE_BYTES if n_ent > 56 else SLAB_SMALL_BYTES
    var init_t = CHUNK_TIER_2_TILES if n_ent > 64 else (CHUNK_TIER_1_TILES if n_ent > 8 else CHUNK_TIER_0_TILES)
    var spawned = 0
    while spawned < n_ent:
        var slab = _ensure_slab_capacity(world, arch_idx, alloc_fn, free_fn, init_b, init_t)
        if slab == 0:
            break
        var hdr = slab_header(slab)
        var start_row = Int(hdr[].entity_count)
        var batch = min(n_ent - spawned, Int(hdr[].entity_capacity) - start_row)
        var col0_blk = UInt8((SLAB_HEADER_BYTES + Int(hdr[].epoch_col_bytes) + Int(hdr[].ent_col_bytes)) >> 6)
        var eids_p = slab_col_entity_ids(slab)
        for k in range(batch):
            var eid = _read_u64_align4(eids_src_addr + UInt64((spawned + k) * 8))
            var r = start_row + k
            eids_p[unsafe_offset=r] = eid
            sp_eids[unsafe_offset=spawned + k] = eid
            ents[unsafe_offset=Int(entity_index(eid))] = EntityRecord(
                slab, UInt16(arch_idx), UInt16(r), UInt16(0), col0_blk, make_depth_alive(0, 1)
            )
            gens[unsafe_offset=Int(entity_index(eid))] = entity_generation(eid)
        hdr[].entity_count = UInt16(start_row + batch)
        slab_mark_all_slots(slab, start_row + batch, world.change_epoch)
        arch_p[].entity_count += UInt32(batch)
        world.alive_entity_count += UInt32(batch)
        spawned += batch
    return spawned


def _mask_has_hi_on_add_hook(world: EcsWorld, w1: UInt64, w2: UInt64, w3: UInt64) -> Bool:
    """Checks whether any dynamic component bit in w1..w3 (cid 64..255) has an on_add_fn lifecycle hook."""
    if (w1 | w2 | w3) == 0:
        return False
    var descs = world.comp_descs()
    var words = SIMD[DType.uint64, 4](0, w1, w2, w3)
    for wi in range(1, 4):
        var rem = words[wi]
        var base = wi * 64
        while rem != 0:
            var bit = Int(count_trailing_zeros(rem))
            rem &= rem - 1
            if descs[unsafe_offset=base + bit].on_add_fn != 0:
                return True
    return False


def ecs_world_snapshot_load(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    in_buf_addr: UInt64,
    buf_bytes: UInt64,
    migrate_add_mask: UInt64 = 0,
    replace_existing: Bool = False,
) -> Int32:
    """
    Load a snapshot, appending by default. Replacement clears the world only after validation
    and the exact-handle duplicate check. Allocation failures during pass 2 can leave a partial load.
    - Pass 1 (_snapshot_validate_pass1) validates every header, schema parity, budget, and bound with ZERO mutation.
    - Pass 2 restores planar, hot blobs, cold blobs, SparsePools, Relations, Hierarchy depth buckets, and change_epoch.
    - Exact snapshots preserve empty archetypes and validated GPU slot identities.
    - Components with a saved schema take the id that their hash has in the world.
    - Returns -6 while a query loop is alive.
    """
    if world.readers != 0:
        return -6
    var addr = in_buf_addr
    if in_buf_addr != 0 and buf_bytes >= 44 and (_read_u32(in_buf_addr + 24) & SNAP_FLAG_HAS_SCHEMAS) != 0:
        var rc = _snapshot_match_schemas(world, alloc_fn, free_fn, addr, buf_bytes)
        if rc < 0:
            return rc
    var restored = _snapshot_load_matched(world, alloc_fn, free_fn, addr, buf_bytes, migrate_add_mask, replace_existing)
    if addr != in_buf_addr:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(addr)), _round_page_4k(buf_bytes))
    return restored


def _snapshot_load_matched(
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    in_buf_addr: UInt64, buf_bytes: UInt64, migrate_add_mask: UInt64, replace_existing: Bool,
) -> Int32:
    """Loads a snapshot whose component ids are those of the world."""
    var val = _snapshot_validate_pass1(world, in_buf_addr, buf_bytes, migrate_add_mask, replace_existing)
    if val.rc < 0:
        return val.rc

    var exact_handles = (val.section_flags & SNAP_FLAG_EXACT_HANDLES) != 0
    var has_ent_ids = exact_handles or (val.section_flags & (SNAP_FLAG_HAS_SPARSE | SNAP_FLAG_HAS_RELATIONS)) != 0
    var ent_map_ptr: UInt64 = 0
    var ent_map_bytes: UInt64 = 0
    if has_ent_ids and val.max_src_idx > 0:
        # Append a zeroed slot-to-handle permutation for exact snapshots.
        ent_map_bytes = _round_page_4k((UInt64(val.max_src_idx) + 1 + UInt64(val.render_ents)) * 8)
        ent_map_ptr = _alloc_raw(alloc_fn, ent_map_bytes)
        if ent_map_ptr == 0:
            return -4
        _zero_u64_aligned(ent_map_ptr, ent_map_bytes)

    var ent_map = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ent_map_ptr) if ent_map_ptr != 0 else 64)
    # Validate both identities before replacing a live world.
    var slot_owners = ent_map
    var has_slots = False
    if exact_handles and ent_map_ptr != 0:
        slot_owners = ent_map.unsafe_offset(Int(val.max_src_idx) + 1)
        if not _map_exact_handles(in_buf_addr, val, ent_map, slot_owners, has_slots):
            free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(ent_map_ptr)), ent_map_bytes)
            return -5

    if replace_existing:
        ecs_world_reset(world, free_fn)
    if (val.section_flags & SNAP_FLAG_HAS_SCHEMAS) != 0 and not _snapshot_register_schemas(world, alloc_fn, free_fn, in_buf_addr):
        if ent_map_ptr != 0:
            free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(ent_map_ptr)), ent_map_bytes)
        return -4
    if val.saved_epoch > world.change_epoch:
        world.change_epoch = val.saved_epoch

    var off: UInt64 = 32
    var restored: Int32 = 0
    var restored_render_ents: UInt32 = 0
    var any_hierarchy = False

    for _ in range(Int(val.arch_cnt)):
        var w0 = _read_u64_align4(in_buf_addr + off)
        var w1 = _read_u64_align4(in_buf_addr + off + 8)
        var w2 = _read_u64_align4(in_buf_addr + off + 16)
        var w3 = _read_u64_align4(in_buf_addr + off + 24)
        var pf_pair = _read_u64_align4(in_buf_addr + off + 32)
        var n_ent = Int(_read_u32(in_buf_addr + off + 40))
        var src_col_mask = _read_u16(in_buf_addr + off + 44)
        var h_blobs = Int(_read_u8(in_buf_addr + off + 46))
        var c_blobs = Int(_read_u8(in_buf_addr + off + 47))
        off += 48

        var h_desc_off = off
        var c_desc_off = off + UInt64(h_blobs * 4)
        off += UInt64((h_blobs + c_blobs) * 4)

        for b in range(h_blobs):
            var cid = Int(_read_u8(in_buf_addr + h_desc_off + UInt64(b * 4)))
            var eb = Int(_read_u16(in_buf_addr + h_desc_off + UInt64(b * 4) + 2))
            if world.comp_descs()[unsafe_offset=cid].name_hash == 0:
                _ = ecs_register_component_at_id(world, alloc_fn, cid, UInt64(cid + 0x5000), eb, 8, STORAGE_TABLE_BLOB, 0, 0, 0, 0, 0, free_fn)
        for cb in range(c_blobs):
            var cid = Int(_read_u8(in_buf_addr + c_desc_off + UInt64(cb * 4)))
            var eb = Int(_read_u16(in_buf_addr + c_desc_off + UInt64(cb * 4) + 2))
            if world.comp_descs()[unsafe_offset=cid].name_hash == 0:
                _ = ecs_register_component_at_id(world, alloc_fn, cid, UInt64(cid + 0x6000), eb, 8, STORAGE_TABLE_COLD, 0, 0, 0, 0, 0, free_fn)

        # Exact snapshots preserve even empty archetypes in their original order.
        if n_ent == 0 and not exact_handles:
            continue
        var dst_w0 = w0 | migrate_add_mask
        var arch_idx = _find_or_create_archetype_256(world, dst_w0, w1, w2, w3, pf_pair)
        if arch_idx < 0:
            if ent_map_ptr != 0:
                free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(ent_map_ptr)), ent_map_bytes)
            return -4
        if n_ent == 0:
            continue
        if (dst_w0 & COMP_HIERARCHY) != 0:
            any_hierarchy = True
        if (dst_w0 & COMP_RENDER) != 0:
            restored_render_ents += UInt32(n_ent)
        var src_eids_off = off
        if has_ent_ids:
            off += UInt64(n_ent * (8 if exact_handles else 4))

        var p_cols = Int(pop_count(src_col_mask))
        var planar_off = off
        off += UInt64(n_ent * p_cols * 4)

        var can_bulk = (
            not exact_handles
            and pf_pair == 0
            and (dst_w0 & COMP_RENDER) == 0
            and (world.observer_mask & dst_w0) == 0
            and (world.comp_hook_mask_lo & dst_w0) == 0
            and not _mask_has_hi_on_add_hook(world, w1, w2, w3)
        )
        var spawned_eids_bytes = _round_page_4k(UInt64(n_ent * 8))
        var spawned_eids_ptr = _alloc_raw(alloc_fn, spawned_eids_bytes)
        if spawned_eids_ptr == 0:
            if ent_map_ptr != 0:
                free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(ent_map_ptr)), ent_map_bytes)
            return -4
        var sp_eids = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(spawned_eids_ptr))

        var got_n = 0
        if exact_handles:
            if (dst_w0 & COMP_RENDER) == 0 and (world.observer_mask | world.comp_hook_mask_lo) == 0 and src_col_mask == 0:
                got_n = _spawn_exact_handles_batch(
                    world, alloc_fn, free_fn, arch_idx, in_buf_addr + src_eids_off, n_ent, sp_eids
                )
            else:
                got_n = _spawn_exact_handles_arch(
                    world, alloc_fn, free_fn, arch_idx, dst_w0, in_buf_addr + src_eids_off, n_ent, sp_eids
                )
        elif can_bulk:
            got_n = ecs_spawn_batch_dynamic_256(
                world, alloc_fn, free_fn, n_ent, CompMask256(dst_w0, w1, w2, w3), spawned_eids_ptr
            )
        else:
            for k in range(n_ent):
                var eid = ecs_spawn_dynamic_archetype_256(world, alloc_fn, free_fn, dst_w0, w1, w2, w3, pf_pair)
                if eid == INVALID_ENTITY:
                    break
                sp_eids[unsafe_offset=k] = eid
                got_n += 1

        if got_n != n_ent:
            free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(spawned_eids_ptr)), spawned_eids_bytes)
            if ent_map_ptr != 0:
                free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(ent_map_ptr)), ent_map_bytes)
            return -4

        if has_ent_ids and not exact_handles and ent_map_ptr != 0:
            for k in range(n_ent):
                var sidx = Int(_read_u32(in_buf_addr + src_eids_off + UInt64(k * 4)))
                ent_map[unsafe_offset=sidx] = sp_eids[unsafe_offset=k]

        var ents = world.entities()
        var arch_p = Pointer[Archetype, MutUntrackedOrigin](
            unsafe_from_address=Int(world.archetypes()) + arch_idx * size_of[Archetype]()
        )

        # Copy planar columns (column-major with contiguous run coalescing)
        var scan_c = UInt64(src_col_mask)
        for c_i in range(p_cols):
            var col = Int(count_trailing_zeros(scan_c))
            scan_c &= scan_c - 1
            var col_src = in_buf_addr + planar_off + UInt64(c_i * n_ent * 4)
            var k = 0
            while k < n_ent:
                var rec0 = ents[unsafe_offset=Int(entity_index(sp_eids[unsafe_offset=k]))]
                var s0 = rec0.slab_ptr
                var r0 = Int(rec0.row_in_slab)
                var dh = slab_header(s0)[]
                var run = 1
                while k + run < n_ent:
                    var reck = ents[unsafe_offset=Int(entity_index(sp_eids[unsafe_offset=k + run]))]
                    if reck.slab_ptr != s0 or Int(reck.row_in_slab) != r0 + run:
                        break
                    run += 1
                if slab_has_col(dh, col) and col != COL_GPU_SLOT:
                    var dst_col_addr = UInt64(Int(s0) + slab_col_byte_offset(dh, col) + r0 * 4)
                    _copy_raw_bytes(dst_col_addr, col_src + UInt64(k * 4), run * 4)
                k += run

        # Copy hot blob and STORAGE_TABLE_PLANAR_SOA columns (bulk slab-run coalescing)
        var layouts = world.comp_planar_layouts()
        for b in range(h_blobs):
            var cid = _read_u8(in_buf_addr + h_desc_off + UInt64(b * 4))
            var b_flags = _read_u8(in_buf_addr + h_desc_off + UInt64(b * 4) + 1)
            var eb = Int(_read_u16(in_buf_addr + h_desc_off + UInt64(b * 4) + 2))
            var raw_b = UInt64(n_ent * eb)
            var dst_slot = arch_p[].find_blob_slot(cid)
            var is_planar = dst_slot >= 0 and ((arch_p[].blob_planar_mask >> UInt32(dst_slot)) & 1) != 0
            var size_ok = dst_slot >= 0 and Int(world.comp_descs()[unsafe_offset=Int(cid)].size_bytes) == eb
            if dst_slot >= 0 and size_ok:
                var col_src = in_buf_addr + off
                if is_planar:
                    var lay = layouts[unsafe_offset=Int(cid)]
                    var is_col_wire = b_flags == BLOB_SNAP_PLANAR_COLS and _planar_layout_packed(lay, eb)
                    var k = 0
                    while k < n_ent:
                        var rec0 = ents[unsafe_offset=Int(entity_index(sp_eids[unsafe_offset=k]))]
                        var s0 = rec0.slab_ptr
                        var r0 = Int(rec0.row_in_slab)
                        var dh = slab_header(s0)[]
                        var cap = Int(dh.entity_capacity)
                        var run = 1
                        while k + run < n_ent:
                            var reck = ents[unsafe_offset=Int(entity_index(sp_eids[unsafe_offset=k + run]))]
                            if reck.slab_ptr != s0 or Int(reck.row_in_slab) != r0 + run:
                                break
                            run += 1
                        var lb = slab_blob_col_addr(s0, dh, dst_slot, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask)
                        if is_col_wire:
                            var leaf_prefix = 0
                            for lk in range(Int(lay.leaf_count)):
                                var lsz = Int(lay.leaf_sizes[lk])
                                var leaf_src = col_src + UInt64(leaf_prefix * n_ent + k * lsz)
                                _copy_raw_bytes(lb + UInt64(r0 * lsz), leaf_src, run * lsz)
                                lb += UInt64(align_up_64(cap * lsz))
                                leaf_prefix += lsz
                        else:
                            for lk in range(Int(lay.leaf_count)):
                                var lsz = Int(lay.leaf_sizes[lk])
                                var foff = Int(lay.leaf_struct_offsets[lk])
                                for j in range(run):
                                    _copy_raw_bytes(lb + UInt64((r0 + j) * lsz), col_src + UInt64((k + j) * eb + foff), lsz)
                                lb += UInt64(align_up_64(cap * lsz))
                        k += run
                else:
                    var k = 0
                    while k < n_ent:
                        var rec0 = ents[unsafe_offset=Int(entity_index(sp_eids[unsafe_offset=k]))]
                        var s0 = rec0.slab_ptr
                        var r0 = Int(rec0.row_in_slab)
                        var dh = slab_header(s0)[]
                        var run = 1
                        while k + run < n_ent:
                            var reck = ents[unsafe_offset=Int(entity_index(sp_eids[unsafe_offset=k + run]))]
                            if reck.slab_ptr != s0 or Int(reck.row_in_slab) != r0 + run:
                                break
                            run += 1
                        var dst_addr = slab_blob_col_addr(s0, dh, dst_slot, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask) + UInt64(r0 * eb)
                        _copy_raw_bytes(dst_addr, col_src + UInt64(k * eb), run * eb)
                        k += run
            off += _align_up_4(raw_b)

        # Copy cold sibling blob columns (lazily allocating cold_slab_ptr per touched chunk)
        for cb in range(c_blobs):
            var cid = _read_u8(in_buf_addr + c_desc_off + UInt64(cb * 4))
            var eb = Int(_read_u16(in_buf_addr + c_desc_off + UInt64(cb * 4) + 2))
            var raw_b = UInt64(n_ent * eb)
            var dst_slot = arch_p[].find_cold_slot(cid)
            if dst_slot >= 0 and Int(arch_p[].cold_blob_elem_sizes[dst_slot]) == eb:
                var col_src = in_buf_addr + off
                var k = 0
                while k < n_ent:
                    var rec0 = ents[unsafe_offset=Int(entity_index(sp_eids[unsafe_offset=k]))]
                    var s0 = rec0.slab_ptr
                    var r0 = Int(rec0.row_in_slab)
                    var run = 1
                    while k + run < n_ent:
                        var reck = ents[unsafe_offset=Int(entity_index(sp_eids[unsafe_offset=k + run]))]
                        if reck.slab_ptr != s0 or Int(reck.row_in_slab) != r0 + run:
                            break
                        run += 1
                    var cold_ptr = _ensure_cold_slab(world, alloc_fn, s0, arch_p)
                    if cold_ptr != 0:
                        var dh = slab_header(s0)[]
                        var dst_addr = cold_slab_col_addr(cold_ptr, Int(dh.entity_capacity), dst_slot, arch_p[].cold_blob_elem_sizes) + UInt64(r0 * eb)
                        _copy_raw_bytes(dst_addr, col_src + UInt64(k * eb), run * eb)
                        slab_mark_cold_all_epochs(s0, Int(dh.entity_count), world.change_epoch)
                    k += run
            off += _align_up_4(raw_b)

        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(spawned_eids_ptr)), spawned_eids_bytes)
        restored += Int32(n_ent)

    # Trailing Section Counts
    off += 12

    # Restore SparsePools (defense-in-depth elem_bytes check before sparse_pool_set)
    for _ in range(Int(val.sparse_sec_cnt)):
        var nh = _read_u64_align4(in_buf_addr + off)
        var sp_cid = Int(_read_u16(in_buf_addr + off + 8))
        var sp_eb = Int(_read_u16(in_buf_addr + off + 10))
        var sp_cnt = Int(_read_u32(in_buf_addr + off + 12))
        off += 16
        if world.comp_descs()[unsafe_offset=sp_cid].name_hash == 0:
            _ = ecs_register_component_at_id(world, alloc_fn, sp_cid, nh, sp_eb, 8, STORAGE_SPARSE_SET, 0, 0, 0, 0, 0, free_fn)
        var sp_idx = Int(world.comp_descs()[unsafe_offset=sp_cid].sparse_pool_idx)
        var aligned_eb = _align_up_4(UInt64(sp_eb))
        var pool_ok = sp_idx >= 0 and Int(world.sparse_pools()[unsafe_offset=sp_idx].elem_bytes) == sp_eb
        for _ in range(sp_cnt):
            var sidx = Int(_read_u32(in_buf_addr + off))
            var ep = _read_u32(in_buf_addr + off + 4)
            var data_ptr = in_buf_addr + off + 8
            off += 8 + aligned_eb
            if pool_ok and ent_map_ptr != 0 and sidx > 0 and sidx <= Int(val.max_src_idx):
                var dst_eid = ent_map[unsafe_offset=sidx]
                if dst_eid != INVALID_ENTITY:
                    _ = sparse_pool_set(
                        world.sparse_pools()[unsafe_offset=sp_idx],
                        alloc_fn, free_fn, dst_eid, Int(entity_index(dst_eid)), data_ptr, ep,
                    )

    # Restore RelationStore types & edges
    if val.rel_type_cnt > 0 or val.rel_edge_cnt > 0:
        if _ensure_relations_init(world, alloc_fn, free_fn):
            var rel_map = SIMD[DType.uint32, 32](0)
            var existing_t = Pointer[RelationTypeDesc, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.types_ptr))
            for _ in range(Int(val.rel_type_cnt)):
                var nh = _read_u64_align4(in_buf_addr + off)
                var fl = _read_u32(in_buf_addr + off + 8)
                var src_rid = Int(_read_u32(in_buf_addr + off + 12))
                off += 16
                var dst_rid: UInt32 = 0
                for e_t in range(Int(world.relations.type_count)):
                    if existing_t[unsafe_offset=e_t].name_hash == nh:
                        dst_rid = existing_t[unsafe_offset=e_t].rel_id
                        break
                if dst_rid == 0:
                    dst_rid = ecs_register_relation(world, alloc_fn, free_fn, nh, fl)
                if src_rid >= 1 and src_rid <= 32:
                    rel_map[src_rid - 1] = dst_rid
            for _ in range(Int(val.rel_edge_cnt)):
                var s_idx = Int(_read_u32(in_buf_addr + off))
                var t_idx = Int(_read_u32(in_buf_addr + off + 4))
                var s_rid = Int(_read_u32(in_buf_addr + off + 8))
                var pay = _read_u32(in_buf_addr + off + 12)
                off += 16
                if (
                    ent_map_ptr != 0
                    and s_idx > 0 and s_idx <= Int(val.max_src_idx)
                    and t_idx > 0 and t_idx <= Int(val.max_src_idx)
                    and s_rid >= 1 and s_rid <= 32
                ):
                    var dst_rid = rel_map[s_rid - 1]
                    var src_e = ent_map[unsafe_offset=s_idx]
                    var tgt_e = ent_map[unsafe_offset=t_idx]
                    if dst_rid != 0 and src_e != INVALID_ENTITY and tgt_e != INVALID_ENTITY:
                        _ = ecs_add_relation(world, alloc_fn, free_fn, src_e, dst_rid, tgt_e, pay)

    var has_gens = (val.section_flags & SNAP_FLAG_HAS_GENERATIONS) != 0
    if has_gens:
        var snap_next = Int(_read_u32(in_buf_addr + off))
        off += 4
        if snap_next > 1:
            _copy_raw_bytes(UInt64(Int(world.generations().unsafe_offset(1))), in_buf_addr + off, (snap_next - 1) * 4)
            off += UInt64(snap_next - 1) * 4

    if exact_handles:
        var target_next = val.max_src_idx + 1 if val.max_src_idx > 0 else UInt32(1)
        # Never step back: slots at or above next_entity_index must still have generation 0.
        world.next_entity_index = max(max(target_next, val.snap_next_idx), world.next_entity_index)
        world.free_count = 0
        var ents_fix = world.entities()
        var gens_fix = world.generations()
        var fl = world.free_list()
        # Spawning allocates slots in archetype order. Restore the validated
        # permutation once all owners exist, unless migration added renderers.
        if has_slots and restored_render_ents == val.render_ents:
            for slot in range(Int(val.render_ents)):
                var eid = slot_owners[unsafe_offset=slot]
                var rec = ents_fix[unsafe_offset=Int(entity_index(eid))]
                slab_col_u32(rec.slab_ptr, COL_GPU_SLOT)[unsafe_offset=Int(rec.row_in_slab)] = UInt32(slot)
            _fire_world_hooks_snapshot(world, alloc_fn)
        for i in range(1, Int(world.next_entity_index)):
            var er = ents_fix[unsafe_offset=i]
            if er.is_alive():
                gens_fix[unsafe_offset=i] = entity_generation(slab_col_entity_ids(er.slab_ptr)[unsafe_offset=Int(er.row_in_slab)])
            else:
                gens_fix[unsafe_offset=i] &= ENTITY_GEN_MASK
                if not has_gens and gens_fix[unsafe_offset=i] == 0:
                    gens_fix[unsafe_offset=i] = 1
                fl[unsafe_offset=Int(world.free_count)] = UInt32(i)
                world.free_count += 1

    if any_hierarchy or val.rel_edge_cnt > 0:
        _rebuild_restored_hierarchy_buckets(world, alloc_fn, free_fn)

    if ent_map_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(ent_map_ptr)), ent_map_bytes)
    return restored
