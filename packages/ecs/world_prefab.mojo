"""Lazy unfragmented (IsA, Prefab) instantiation and O(1) inherited component resolution."""
from std.memory import OpaquePointer

from std.bit import count_trailing_zeros
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.registry import STORAGE_SPARSE_SET, MAX_COMPONENTS, CompMask256
from ecs.sparse_rel import relation_store_ensure_edge_cap, relation_add_pair
from ecs.slab import (
    align_up_64,
    COMP_HIERARCHY,
    COMP_PREFAB,
    COL_GPU_SLOT,
    slab_header,
    slab_col_byte_offset,
    slab_blob_col_addr,
)
from ecs.archetype import INVALID_ENTITY, REL_ISA, entity_index
from ecs.world_core import EcsWorld, _alloc_raw, _round_page_4k, _copy_raw_bytes, ecs_is_alive
from ecs.world_storage import _ensure_relations_init, _find_isa_target, ecs_get_sparse_component
from ecs.world_hierarchy import _depth_bucket_add
from ecs.world_spawn import ecs_spawn_batch_dynamic_256
from ecs.world_mutate import ecs_get_dynamic_blob


def ecs_instantiate_prefab(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    prefab_entity: UInt64,
    count: Int,
    out_entities_ptr: UInt64 = 0,
) -> Int:
    """
    Unfragmented lazy prefab instantiation:
    - Copies hot runtime columns (planar core + hot blob/planar-SoA) into a dense unfragmented
      archetype (prefab_pair == 0, COMP_PREFAB & Cold[T] stripped).
    - Links (instance, REL_ISA, prefab_entity) in RelationStore for O(1) lazy inheritance + COW override.
    """
    if count <= 0 or not ecs_is_alive(world, prefab_entity):
        return 0
    var pf_rec = world.entities()[unsafe_offset=Int(entity_index(prefab_entity))]
    var pf_arch = world.archetypes()[unsafe_offset=Int(pf_rec.archetype_idx)]
    var inst_m = CompMask256(
        pf_arch.comp_mask & ~COMP_PREFAB,
        pf_arch.comp_mask_hi,
        pf_arch.comp_mask_w2,
        pf_arch.comp_mask_w3,
    )
    for cb in range(Int(pf_arch.cold_blob_col_count)):
        inst_m = inst_m.without_bit(Int(pf_arch.cold_blob_comp_ids[cb]))

    var tmp_ptr: UInt64 = 0
    var tmp_bytes: UInt64 = 0
    var eids_buf = out_entities_ptr
    if eids_buf == 0:
        tmp_bytes = _round_page_4k(UInt64(count * 8))
        tmp_ptr = _alloc_raw(alloc_fn, tmp_bytes)
        if tmp_ptr == 0:
            return 0
        eids_buf = tmp_ptr

    var got = ecs_spawn_batch_dynamic_256(world, alloc_fn, free_fn, count, inst_m, eids_buf)
    if got <= 0:
        if tmp_ptr != 0:
            free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(tmp_ptr)), tmp_bytes)
        return 0

    # Spawning into the prefab's own archetype may promote/free its chunk: resolve the source row afterwards.
    var ents = world.entities()
    pf_rec = ents[unsafe_offset=Int(entity_index(prefab_entity))]
    var pf_slab = pf_rec.slab_ptr
    var pf_row = Int(pf_rec.row_in_slab)
    var pf_hdr = slab_header(pf_slab)[]
    var out_eids = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(eids_buf))
    var inst_arch_idx = Int(ents[unsafe_offset=Int(entity_index(out_eids[unsafe_offset=0]))].archetype_idx)
    var inst_arch = world.archetypes()[unsafe_offset=inst_arch_idx]
    var layouts = world.comp_planar_layouts()
    var has_hier = (inst_m.w0 & COMP_HIERARCHY) != 0
    var rel_ok = _ensure_relations_init(world, alloc_fn, free_fn)
    var isa_id = world.isa_rel_id if world.isa_rel_id != 0 else REL_ISA
    var pf_blobs = Int(pf_arch.blob_col_count)
    var pf_cap = Int(pf_hdr.entity_capacity)

    for k in range(got):
        var eid = out_eids[unsafe_offset=k]
        var eidx = Int(entity_index(eid))
        var irec = ents[unsafe_offset=eidx]
        var islab = irec.slab_ptr
        var irow = Int(irec.row_in_slab)
        var ihdr = slab_header(islab)[]
        var icap = Int(ihdr.entity_capacity)

        # Copy all planar core columns except COL_GPU_SLOT (each instance owns its own GPU slot)
        var cm = UInt64(pf_hdr.active_col_mask & ihdr.active_col_mask)
        while cm != 0:
            var col = Int(count_trailing_zeros(cm))
            cm &= cm - 1
            if col == COL_GPU_SLOT:
                continue
            var src_val = Pointer[UInt32, MutUntrackedOrigin](
                unsafe_from_address=Int(pf_slab) + slab_col_byte_offset(pf_hdr, col)
            )[unsafe_offset=pf_row]
            Pointer[UInt32, MutUntrackedOrigin](
                unsafe_from_address=Int(islab) + slab_col_byte_offset(ihdr, col)
            )[unsafe_offset=irow] = src_val

        # Copy hot blob and STORAGE_TABLE_PLANAR_SOA columns
        for b in range(pf_blobs):
            var s_base = slab_blob_col_addr(pf_slab, pf_hdr, b, pf_arch.blob_elem_sizes, pf_arch.blob_planar_mask)
            var d_base = slab_blob_col_addr(islab, ihdr, b, inst_arch.blob_elem_sizes, inst_arch.blob_planar_mask)
            if ((pf_arch.blob_planar_mask >> UInt32(b)) & 1) != 0:
                var lay = layouts[unsafe_offset=Int(pf_arch.blob_comp_ids[b])]
                var sb = s_base; var db = d_base
                for lk in range(Int(lay.leaf_count)):
                    var lsz = Int(lay.leaf_sizes[lk])
                    _copy_raw_bytes(db + UInt64(irow * lsz), sb + UInt64(pf_row * lsz), lsz)
                    sb += UInt64(align_up_64(pf_cap * lsz))
                    db += UInt64(align_up_64(icap * lsz))
            else:
                var eb = Int(pf_arch.blob_elem_sizes[b])
                _copy_raw_bytes(d_base + UInt64(irow * eb), s_base + UInt64(pf_row * eb), eb)

        if has_hier:
            var ws = _depth_bucket_add(world, alloc_fn, free_fn, eid, INVALID_ENTITY, islab, UInt16(irow), 0, 0, 0)
            if world.wave_slots_ptr != 0:
                world.wave_slots()[unsafe_offset=eidx] = UInt32(ws + 1) if ws >= 0 else UInt32(0)

        if rel_ok:
            if world.relations.free_edge_head < 0 and world.relations.edge_used >= world.relations.edge_cap:
                _ = relation_store_ensure_edge_cap(world.relations, alloc_fn, free_fn)
            _ = relation_add_pair(world.relations, eid, isa_id, prefab_entity)

    if tmp_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(tmp_ptr)), tmp_bytes)
    return got


def ecs_get_inherited_blob(world: EcsWorld, entity_id: UInt64, comp_id: Int) -> UInt64:
    """Checks instance first (hot/cold blob or SparsePool), then walks REL_ISA chain up to depth 8."""
    if comp_id < 64 or comp_id >= MAX_COMPONENTS:
        return 0
    var is_sparse = world.comp_descs()[unsafe_offset=comp_id].storage_kind == STORAGE_SPARSE_SET
    var cur = entity_id
    for _ in range(9):
        if not ecs_is_alive(world, cur):
            return 0
        var ptr = ecs_get_sparse_component(world, cur, comp_id) if is_sparse else ecs_get_dynamic_blob(world, cur, comp_id)
        if ptr != 0:
            return ptr
        var nxt = _find_isa_target(world, cur)
        if nxt == INVALID_ENTITY or nxt == cur:
            return 0
        cur = nxt
    return 0
