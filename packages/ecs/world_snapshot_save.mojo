"""Binary world snapshot writer."""

from std.bit import pop_count
from ecs.registry import CompPlanarLayout
from ecs.slab import align_up_64, slab_header, slab_col_entity_ids, slab_blob_col_addr, cold_slab_col_addr
from ecs.archetype import entity_index
from ecs.world_core import SNAPSHOT_MAGIC, EcsWorld, _copy_raw_bytes, _zero_raw_bytes
from ecs.snapshot_ids import _snapshot_write_schemas, ecs_snapshot_keeps
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world_memory import _round_page_4k, free_pages
from ecs.world_snapshot_val import (
    SNAPSHOT_VERSION, SNAP_FLAG_HAS_BLOBS, SNAP_FLAG_HAS_SPARSE, SNAP_FLAG_HAS_RELATIONS,
    SNAP_FLAG_EXACT_HANDLES, SNAP_FLAG_HAS_GENERATIONS,
    _align_up_4, _write_u64_align4, _write_u32, _write_u16, _write_u8,
)

comptime BLOB_SNAP_PLANAR_COLS: UInt8 = 1


@always_inline
def _planar_layout_packed(lay: CompPlanarLayout, eb: Int) -> Bool:
    var n = Int(lay.leaf_count)
    if n <= 0:
        return False
    var total = 0
    for lk in range(n):
        total += Int(lay.leaf_sizes[lk])
    return total == eb


def _write_relation_edges(world: EcsWorld, out_addr: UInt64, edge_cnt: UInt32) -> Bool:
    """Writes each edge after the older ones of its source and target lists.

    Loading links every edge at the head of both lists, so this order rebuilds them. Slot order does not:
    a reparent reuses freed slots. Links always lead to older edges, so the walk cannot cycle.
    """
    comptime NO_PARENT: Int32 = -1
    comptime WRITTEN: Int32 = -2
    var used = Int(world.relations.edge_used)
    var walk_bytes = _round_page_4k(UInt64(used * 4))
    var walk_mem = Pointer(to=world.alloc_fn_addr).unsafe_bitcast[AllocPagesFn]()[](walk_bytes, 64)
    if not walk_mem:
        return False
    # Edge to return to once this one is written
    var walk = walk_mem.value().unsafe_bitcast[Int32]()
    for i in range(used):
        walk[unsafe_offset=i] = NO_PARENT
    var edges = world.relations.edges()
    var off = out_addr
    var end = out_addr + UInt64(edge_cnt) * 16
    for slot in range(used):
        if edges[unsafe_offset=slot].alive == 0 or walk[unsafe_offset=slot] == WRITTEN:
            continue
        var cur = Int32(slot)
        while cur >= 0 and off < end:
            var ed = edges[unsafe_offset=Int(cur)]
            var older = ed.next_src_edge
            if older < 0 or walk[unsafe_offset=Int(older)] == WRITTEN:
                older = ed.next_tgt_edge
            if older >= 0 and walk[unsafe_offset=Int(older)] != WRITTEN:
                walk[unsafe_offset=Int(older)] = cur
                cur = older
                continue
            _write_u32(off, entity_index(ed.source_entity))
            _write_u32(off + 4, entity_index(ed.target_entity))
            _write_u32(off + 8, ed.rel_id)
            _write_u32(off + 12, ed.payload_u32)
            off += 16
            var parent = walk[unsafe_offset=Int(cur)]
            walk[unsafe_offset=Int(cur)] = WRITTEN
            cur = parent
    free_pages(Pointer(to=world.free_fn_addr).unsafe_bitcast[FreePagesFn]()[], UInt64(Int(walk)), walk_bytes)
    return off == end


def ecs_world_snapshot_save(
    world: EcsWorld,
    out_buf_addr: UInt64,
    buf_bytes: UInt64,
    exact_handles: Bool = False,
) -> UInt64:
    """
    Complete deterministic binary World Snapshot:
    - Serializes archetypes + planar columns + hot blobs/planar-SoA + cold sibling blobs
      + SparsePool (Non-fragmenting) + RelationStore (types & M:N edges).
    - When exact_handles=True, sets SNAP_FLAG_EXACT_HANDLES and emits full 8B (index, generation) handles.
    """
    if out_buf_addr == 0 or buf_bytes < 44:
        return 0
    var arch_cnt = Int(world.archetype_count)
    var archs = world.archetypes()
    var descs = world.comp_descs()
    var layouts = world.comp_planar_layouts()

    var section_flags: UInt32 = SNAP_FLAG_EXACT_HANDLES if exact_handles else UInt32(0)
    if exact_handles and world.next_entity_index > 1 and world.alive_entity_count < world.next_entity_index - 1:
        section_flags |= SNAP_FLAG_HAS_GENERATIONS
    var saved_archs: UInt32 = 0
    for a in range(arch_cnt): saved_archs += UInt32(Int(ecs_snapshot_keeps(world, archs[unsafe_offset=a])))
    for a in range(arch_cnt):
        var arch = archs[unsafe_offset=a]
        if arch.blob_col_count > 0 or arch.cold_blob_col_count > 0:
            section_flags |= SNAP_FLAG_HAS_BLOBS
            break

    var sparse_active_cnt: UInt32 = 0
    var pools = world.sparse_pools()
    for sp in range(Int(world.sparse_pool_count)):
        if pools[unsafe_offset=sp].active != 0 and pools[unsafe_offset=sp].count > 0:
            sparse_active_cnt += 1
    if sparse_active_cnt > 0:
        section_flags |= SNAP_FLAG_HAS_SPARSE

    var rel_type_cnt: UInt32 = 0
    var rel_edge_cnt: UInt32 = 0
    if world.relations.edges_ptr != 0 and (world.relations.type_count > 0 or world.relations.active_edge_count > 0):
        rel_type_cnt = world.relations.type_count
        rel_edge_cnt = world.relations.active_edge_count
        if rel_type_cnt > 0 or rel_edge_cnt > 0:
            section_flags |= SNAP_FLAG_HAS_RELATIONS

    var emit_ent_ids = exact_handles or (section_flags & (SNAP_FLAG_HAS_SPARSE | SNAP_FLAG_HAS_RELATIONS)) != 0

    # 32B File Header
    _write_u64_align4(out_buf_addr, SNAPSHOT_MAGIC)
    _write_u32(out_buf_addr + 8, SNAPSHOT_VERSION)
    _write_u32(out_buf_addr + 12, saved_archs)
    _write_u32(out_buf_addr + 16, world.alive_entity_count)
    _write_u32(out_buf_addr + 20, world.change_epoch)
    _write_u32(out_buf_addr + 24, section_flags)
    _write_u32(out_buf_addr + 28, 0)
    var off: UInt64 = 32

    # Section 1: Archetypes (48B header + descriptors + optional entity indices + column-major planar/hot/cold)
    for a in range(arch_cnt):
        var arch = archs[unsafe_offset=a]
        if not ecs_snapshot_keeps(world, arch): continue
        var h_blobs = Int(arch.blob_col_count)
        var c_blobs = Int(arch.cold_blob_col_count)
        var hdr_need = UInt64(48 + (h_blobs + c_blobs) * 4)
        if hdr_need > buf_bytes - off:
            return 0
        _write_u64_align4(out_buf_addr + off, arch.comp_mask)
        _write_u64_align4(out_buf_addr + off + 8, arch.comp_mask_hi)
        _write_u64_align4(out_buf_addr + off + 16, arch.comp_mask_w2)
        _write_u64_align4(out_buf_addr + off + 24, arch.comp_mask_w3)
        _write_u64_align4(out_buf_addr + off + 32, arch.prefab_pair)
        _write_u32(out_buf_addr + off + 40, arch.entity_count)
        _write_u16(out_buf_addr + off + 44, arch.active_col_mask)
        _write_u8(out_buf_addr + off + 46, UInt8(h_blobs))
        _write_u8(out_buf_addr + off + 47, UInt8(c_blobs))
        off += 48

        for b in range(h_blobs):
            var cid = Int(arch.blob_comp_ids[b])
            var is_pl = ((arch.blob_planar_mask >> UInt32(b)) & 1) != 0
            var eb_u16 = descs[unsafe_offset=cid].size_bytes if is_pl else arch.blob_elem_sizes[b]
            var b_flags = BLOB_SNAP_PLANAR_COLS if (is_pl and arch.entity_count >= 64 and _planar_layout_packed(layouts[unsafe_offset=cid], Int(eb_u16))) else UInt8(0)
            _write_u8(out_buf_addr + off, UInt8(cid))
            _write_u8(out_buf_addr + off + 1, b_flags)
            _write_u16(out_buf_addr + off + 2, eb_u16)
            off += 4
        for cb in range(c_blobs):
            _write_u8(out_buf_addr + off, arch.cold_blob_comp_ids[cb])
            _write_u8(out_buf_addr + off + 1, 0)
            _write_u16(out_buf_addr + off + 2, arch.cold_blob_elem_sizes[cb])
            off += 4

        var n_ent_arch = UInt64(arch.entity_count)
        if n_ent_arch == 0:
            continue

        if emit_ent_ids:
            var eid_bytes = n_ent_arch * (UInt64(8) if exact_handles else UInt64(4))
            if eid_bytes > buf_bytes - off:
                return 0
            var cur = arch.head_slab_ptr
            while cur != 0:
                var sh = slab_header(cur)[]
                var n_e = Int(sh.entity_count)
                var eids = slab_col_entity_ids(cur)
                for r in range(n_e):
                    if exact_handles:
                        _write_u64_align4(out_buf_addr + off, eids[unsafe_offset=r])
                        off += 8
                    else:
                        _write_u32(out_buf_addr + off, entity_index(eids[unsafe_offset=r]))
                        off += 4
                cur = sh.next_slab_ptr

        var p_cols = Int(pop_count(arch.active_col_mask))
        if p_cols > 0:
            var p_bytes = n_ent_arch * UInt64(p_cols) * 4
            if p_bytes > buf_bytes - off:
                return 0
            for c in range(p_cols):
                var cur = arch.head_slab_ptr
                while cur != 0:
                    var sh = slab_header(cur)[]
                    var n_e = Int(sh.entity_count)
                    if n_e > 0:
                        var stride = Int(sh.col_stride_64) << 6
                        var p_base = UInt64(Int(cur) + 128 + Int(sh.epoch_col_bytes) + Int(sh.ent_col_bytes) + c * stride)
                        var nb = n_e * 4
                        _copy_raw_bytes(out_buf_addr + off, p_base, nb)
                        off += UInt64(nb)
                    cur = sh.next_slab_ptr

        for b in range(h_blobs):
            var cid = Int(arch.blob_comp_ids[b])
            var is_planar = ((arch.blob_planar_mask >> UInt32(b)) & 1) != 0
            var eb = Int(descs[unsafe_offset=cid].size_bytes) if is_planar else Int(arch.blob_elem_sizes[b])
            var raw_b = n_ent_arch * UInt64(eb)
            var aligned_b = _align_up_4(raw_b)
            if aligned_b > buf_bytes - off:
                return 0
            if is_planar and arch.entity_count >= 64 and _planar_layout_packed(layouts[unsafe_offset=cid], eb):
                var lay = layouts[unsafe_offset=cid]
                for lk in range(Int(lay.leaf_count)):
                    var lsz = Int(lay.leaf_sizes[lk])
                    var cur = arch.head_slab_ptr
                    while cur != 0:
                        var sh = slab_header(cur)[]
                        var n_e = Int(sh.entity_count)
                        if n_e > 0:
                            var cap = Int(sh.entity_capacity)
                            var lb = slab_blob_col_addr(cur, sh, b, arch.blob_elem_sizes, arch.blob_planar_mask)
                            for pk in range(lk):
                                lb += UInt64(align_up_64(cap * Int(lay.leaf_sizes[pk])))
                            var nb = n_e * lsz
                            _copy_raw_bytes(out_buf_addr + off, lb, nb)
                            off += UInt64(nb)
                        cur = sh.next_slab_ptr
            else:
                var cur = arch.head_slab_ptr
                while cur != 0:
                    var sh = slab_header(cur)[]
                    var n_e = Int(sh.entity_count)
                    if n_e > 0:
                        var src_addr = slab_blob_col_addr(cur, sh, b, arch.blob_elem_sizes, arch.blob_planar_mask)
                        var nb = n_e * eb
                        if is_planar:
                            var lay = layouts[unsafe_offset=cid]
                            var cap = Int(sh.entity_capacity)
                            _zero_raw_bytes(out_buf_addr + off, nb)
                            var lb = src_addr
                            for lk in range(Int(lay.leaf_count)):
                                var lsz = Int(lay.leaf_sizes[lk])
                                var foff = Int(lay.leaf_struct_offsets[lk])
                                for r in range(n_e):
                                    _copy_raw_bytes(out_buf_addr + off + UInt64(r * eb + foff), lb + UInt64(r * lsz), lsz)
                                lb += UInt64(align_up_64(cap * lsz))
                        else:
                            _copy_raw_bytes(out_buf_addr + off, src_addr, nb)
                        off += UInt64(nb)
                    cur = sh.next_slab_ptr
            var pad = Int(aligned_b - raw_b)
            if pad > 0:
                _zero_raw_bytes(out_buf_addr + off, pad)
                off += UInt64(pad)

        for cb in range(c_blobs):
            var eb = Int(arch.cold_blob_elem_sizes[cb])
            var raw_b = n_ent_arch * UInt64(eb)
            var aligned_b = _align_up_4(raw_b)
            if aligned_b > buf_bytes - off:
                return 0
            var cur = arch.head_slab_ptr
            while cur != 0:
                var sh = slab_header(cur)[]
                var n_e = Int(sh.entity_count)
                if n_e > 0:
                    var nb = n_e * eb
                    if sh.cold_slab_ptr != 0:
                        var src_addr = cold_slab_col_addr(sh.cold_slab_ptr, Int(sh.entity_capacity), cb, arch.cold_blob_elem_sizes)
                        _copy_raw_bytes(out_buf_addr + off, src_addr, nb)
                    else:
                        _zero_raw_bytes(out_buf_addr + off, nb)
                    off += UInt64(nb)
                cur = sh.next_slab_ptr
            var pad = Int(aligned_b - raw_b)
            if pad > 0:
                _zero_raw_bytes(out_buf_addr + off, pad)
                off += UInt64(pad)

    # Trailing Section Counts (12 B)
    if UInt64(12) > buf_bytes - off:
        return 0
    _write_u32(out_buf_addr + off, sparse_active_cnt)
    _write_u32(out_buf_addr + off + 4, rel_type_cnt)
    _write_u32(out_buf_addr + off + 8, rel_edge_cnt)
    off += 12

    # Section 2: SparsePool (Non-fragmenting)
    if sparse_active_cnt > 0:
        for sp in range(Int(world.sparse_pool_count)):
            var pool = pools[unsafe_offset=sp]
            if pool.active == 0 or pool.count == 0:
                continue
            var eb = Int(pool.elem_bytes)
            var entry_bytes = 8 + _align_up_4(UInt64(eb))
            var sec_need = 16 + UInt64(pool.count) * entry_bytes
            if sec_need > buf_bytes - off:
                return 0
            var nh = descs[unsafe_offset=Int(pool.comp_id)].name_hash
            _write_u64_align4(out_buf_addr + off, nh)
            _write_u16(out_buf_addr + off + 8, pool.comp_id)
            _write_u16(out_buf_addr + off + 10, pool.elem_bytes)
            _write_u32(out_buf_addr + off + 12, pool.count)
            off += 16
            var dents = pool.entities()
            var deps = pool.epochs()
            var pad = Int(_align_up_4(UInt64(eb)) - UInt64(eb))
            for k in range(Int(pool.count)):
                _write_u32(out_buf_addr + off, entity_index(dents[unsafe_offset=k]))
                _write_u32(out_buf_addr + off + 4, deps[unsafe_offset=k])
                off += 8
                _copy_raw_bytes(out_buf_addr + off, pool.data_at(k), eb)
                off += UInt64(eb)
                if pad > 0:
                    _zero_raw_bytes(out_buf_addr + off, pad)
                    off += UInt64(pad)

    # Section 3: RelationStore (types + active M:N edges)
    if rel_type_cnt > 0 or rel_edge_cnt > 0:
        var rel_need = UInt64(rel_type_cnt) * 16 + UInt64(rel_edge_cnt) * 16
        if rel_need > buf_bytes - off:
            return 0
        var t_arr = world.relations.types()
        for t in range(Int(rel_type_cnt)):
            var rt = t_arr[unsafe_offset=t]
            _write_u64_align4(out_buf_addr + off, rt.name_hash)
            _write_u32(out_buf_addr + off + 8, rt.flags)
            _write_u32(out_buf_addr + off + 12, rt.rel_id)
            off += 16
        if rel_edge_cnt > 0 and not _write_relation_edges(world, out_buf_addr + off, rel_edge_cnt):
            return 0
        off += UInt64(rel_edge_cnt) * 16

    # Section 4: Full 31-bit entity generation table (preserves dead-slot generations against resurrection)
    if (section_flags & SNAP_FLAG_HAS_GENERATIONS) != 0:
        var gen_cnt = Int(world.next_entity_index) - 1
        var gen_need = UInt64(4) + UInt64(gen_cnt) * 4
        if gen_need > buf_bytes - off:
            return 0
        _write_u32(out_buf_addr + off, world.next_entity_index)
        off += 4
        if gen_cnt > 0:
            _copy_raw_bytes(out_buf_addr + off, UInt64(Int(world.generations().unsafe_offset(1))), gen_cnt * 4)
            off += UInt64(gen_cnt) * 4

    # Section 5: Schemas of the runtime components in use
    if not _snapshot_write_schemas(world, out_buf_addr, buf_bytes, off):
        return 0
    return off
