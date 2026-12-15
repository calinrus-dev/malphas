from ecs.types import AllocPagesFn
from ecs.slab import (
    SLAB_FLAG_COLD_DIRECT_PAL,
    cold_slab_bytes_for_layout,
    slab_header,
    slab_blob_col_addr,
    cold_slab_col_addr,
    slab_mark_all_epochs,
    slab_mark_cold_all_epochs,
)
from ecs.archetype import (
    Archetype,
    QueryCache,
    query_refresh_cache,
)


@always_inline
def _query_ensure_cold_direct(s_addr: UInt64, arch: Archetype, alloc_fn: AllocPagesFn) -> UInt64:
    var hdr = slab_header(s_addr)
    if hdr[].cold_slab_ptr != 0 or arch.cold_blob_col_count == 0:
        return hdr[].cold_slab_ptr
    var raw = cold_slab_bytes_for_layout(Int(hdr[].entity_capacity), Int(arch.cold_blob_col_count), arch.cold_blob_elem_sizes)
    var need = (UInt64(raw) + 4095) & ~UInt64(4095)
    var opt = alloc_fn(need, 64)
    if not opt:
        return 0
    var ptr = UInt64(Int(opt.value()))
    var up = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ptr))
    for i in range(Int(need >> 3)):
        up[unsafe_offset=i] = 0
    hdr[].cold_slab_ptr = ptr
    hdr[].cold_capacity_bytes = UInt32(need)
    hdr[].slab_flags |= SLAB_FLAG_COLD_DIRECT_PAL
    return ptr


def query_dynamic_blobs_update(
    mut qc: QueryCache,
    archetypes: Pointer[Archetype, MutUntrackedOrigin],
    arch_count: Int,
    world_arch_gen: UInt32,
    comp_id_a: UInt8,
    comp_id_b: UInt8,
    epoch: UInt32,
    alloc_fn: Optional[AllocPagesFn] = None,
) -> Float64:
    """Iterates arbitrary hot/cold blob columns across heterogeneous archetypes over contiguous slab_ptrs."""
    query_refresh_cache(qc, archetypes, arch_count, world_arch_gen)
    var matches = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc.matches_ptr))
    var acc: Float64 = 0.0
    for m in range(Int(qc.match_count)):
        var arch = archetypes[unsafe_offset=Int(matches[unsafe_offset=m])]
        var slot_a = arch.find_blob_slot(comp_id_a)
        var a_is_cold = slot_a < 0
        if a_is_cold:
            slot_a = arch.find_cold_slot(comp_id_a)
        var slot_b = arch.find_blob_slot(comp_id_b)
        var b_is_cold = slot_b < 0
        if b_is_cold:
            slot_b = arch.find_cold_slot(comp_id_b)
        if slot_a < 0 or slot_b < 0:
            continue
        var a_planar = not a_is_cold and ((arch.blob_planar_mask >> UInt32(slot_a)) & 1) != 0
        var b_planar = not b_is_cold and ((arch.blob_planar_mask >> UInt32(slot_b)) & 1) != 0
        var eb_a = Int(arch.cold_blob_elem_sizes[slot_a]) if a_is_cold else (4 if a_planar else Int(arch.blob_elem_sizes[slot_a]))
        var eb_b = Int(arch.cold_blob_elem_sizes[slot_b]) if b_is_cold else (4 if b_planar else Int(arch.blob_elem_sizes[slot_b]))
        var n_s = Int(arch.slab_count)
        var use_arr = arch.slab_ptrs_ptr != 0
        var s_arr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
        var cur = arch.head_slab_ptr
        var s_i = 0
        while (s_i < n_s) if use_arr else (cur != 0):
            var s_addr = s_arr[unsafe_offset=s_i] if use_arr else cur
            var h = slab_header(s_addr)[]
            var n_ent = Int(h.entity_count)
            if n_ent > 0:
                if a_is_cold and h.cold_slab_ptr == 0 and alloc_fn:
                    _ = _query_ensure_cold_direct(s_addr, arch, alloc_fn.value())
                    h = slab_header(s_addr)[]
                if not a_is_cold and b_is_cold and h.cold_slab_ptr == 0:
                    var base_a = Int(slab_blob_col_addr(s_addr, h, slot_a, arch.blob_elem_sizes, arch.blob_planar_mask))
                    for r in range(n_ent):
                        acc += Float64(Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_a + r * eb_a)[])
                    slab_mark_all_epochs(s_addr, n_ent, epoch)
                elif (not a_is_cold and not b_is_cold) or h.cold_slab_ptr != 0:
                    var base_a = Int(
                        cold_slab_col_addr(h.cold_slab_ptr, Int(h.entity_capacity), slot_a, arch.cold_blob_elem_sizes)
                        if a_is_cold
                        else slab_blob_col_addr(s_addr, h, slot_a, arch.blob_elem_sizes, arch.blob_planar_mask)
                    )
                    var base_b = Int(
                        cold_slab_col_addr(h.cold_slab_ptr, Int(h.entity_capacity), slot_b, arch.cold_blob_elem_sizes)
                        if b_is_cold
                        else slab_blob_col_addr(s_addr, h, slot_b, arch.blob_elem_sizes, arch.blob_planar_mask)
                    )
                    var acc4 = SIMD[DType.float64, 4](0.0)
                    var r = 0
                    while r + 4 <= n_ent:
                        var pa0 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_a + r * eb_a)
                        var pa1 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_a + (r + 1) * eb_a)
                        var pa2 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_a + (r + 2) * eb_a)
                        var pa3 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_a + (r + 3) * eb_a)
                        var n0 = pa0[] + Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_b + r * eb_b)[]
                        var n1 = pa1[] + Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_b + (r + 1) * eb_b)[]
                        var n2 = pa2[] + Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_b + (r + 2) * eb_b)[]
                        var n3 = pa3[] + Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_b + (r + 3) * eb_b)[]
                        pa0[] = n0; pa1[] = n1; pa2[] = n2; pa3[] = n3
                        acc4 += SIMD[DType.float64, 4](Float64(n0), Float64(n1), Float64(n2), Float64(n3))
                        r += 4
                    acc += acc4.reduce_add()
                    while r < n_ent:
                        var pa = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_a + r * eb_a)
                        var nv = pa[] + Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_b + r * eb_b)[]
                        pa[] = nv
                        acc += Float64(nv)
                        r += 1
                    if a_is_cold:
                        slab_mark_cold_all_epochs(s_addr, n_ent, epoch)
                    else:
                        slab_mark_all_epochs(s_addr, n_ent, epoch)
            if use_arr:
                s_i += 1
            else:
                cur = h.next_slab_ptr
    return acc
