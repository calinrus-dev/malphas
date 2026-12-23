"""Typed world registration, checked get/set, and inherited (REL_ISA) component resolution."""

from std.benchmark import keep
from std.reflection import reflect
from std.sys import size_of
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.registry import (
    STORAGE_TABLE_BLOB,
    STORAGE_TABLE_COLD,
    STORAGE_TABLE_PLANAR_SOA,
    STORAGE_SPARSE_SET,
    MAX_COMPONENTS,
    MAX_FIELD_DESCS,
    FieldDesc,
    CompPlanarLayout,
    CompNameEntry,
)
from ecs.slab import align_up_64, slab_header, slab_blob_col_addr
from ecs.archetype import INVALID_ENTITY, entity_generation, entity_index
from ecs.planar_views import planar_gather_strided, planar_gather_uniform_4b, planar_is_all_4b, planar_slot_base_addr
from ecs.world_core import EcsWorld, _copy_raw_bytes, ecs_is_alive
from ecs.world_storage import (
    ecs_register_component,
    ecs_find_component_by_hash,
    ecs_set_sparse_component,
    ecs_get_sparse_component,
    _find_isa_target,
)
from ecs.world_mutate import ecs_set_dynamic_blob, ecs_get_dynamic_blob
from ecs.planar_meta import (
    MAX_SCHEMA_LEAVES,
    MAX_PLANAR_SOA_LEAVES,
    STORAGE_AUTO,
    PlanarSchema,
    assert_pod_component,
)


def _short_comp_name_entry(full_name: StringSpan) -> CompNameEntry:
    """Extracts unqualified short type name (up to 31 ASCII bytes) with zero heap allocation or debug_assert."""
    var bp = full_name.unsafe_ptr()
    var n = full_name.byte_length()
    var last_dot = -1
    var bracket_depth = 0
    for i in range(n):
        var ch = bp[unsafe_offset=i]
        if ch == UInt8(91):       # '['
            bracket_depth += 1
        elif ch == UInt8(93):     # ']'
            if bracket_depth > 0:
                bracket_depth -= 1
        elif ch == UInt8(46) and bracket_depth == 0:
            last_dot = i
    var start = last_dot + 1
    var cnt = min(n - start, 31)
    var x0: UInt64 = 0; var x1: UInt64 = 0; var x2: UInt64 = 0
    var x3: UInt64 = UInt64(cnt) << 56
    for i in range(cnt):
        var c = UInt64(bp[unsafe_offset=start + i])
        if i < 8:
            x0 |= c << UInt64(i * 8)
        elif i < 16:
            x1 |= c << UInt64((i - 8) * 8)
        elif i < 24:
            x2 |= c << UInt64((i - 16) * 8)
        else:
            x3 |= c << UInt64((i - 24) * 8)
    return CompNameEntry(x0, x1, x2, x3)


def _attach_schema_fields[T: AnyType](mut world: EcsWorld, comp_id: Int, is_cold: Bool, is_planar: Bool):
    var n_leaves = min(PlanarSchema[T].LEAF_COUNT, MAX_SCHEMA_LEAVES)
    if n_leaves <= 0:
        return
    var start = Int(world.field_desc_count)
    if start + n_leaves > MAX_FIELD_DESCS:
        return
    var dst = Pointer[FieldDesc, MutUntrackedOrigin](
        unsafe_from_address=Int(world.field_descs()) + start * size_of[FieldDesc]()
    )
    var written = PlanarSchema[T].emit_field_descs(dst, n_leaves, UInt32(comp_id), is_cold, is_planar)
    if written > 0:
        var cd = world.comp_descs()[unsafe_offset=comp_id]
        cd.field_desc_start = UInt16(start)
        cd.field_desc_count = UInt16(written)
        world.comp_descs()[unsafe_offset=comp_id] = cd
        world.field_desc_count = UInt32(start + written)


def _populate_planar_layout[T: AnyType](mut world: EcsWorld, comp_id: Int):
    var n_leaves = min(PlanarSchema[T].LEAF_COUNT, MAX_PLANAR_SOA_LEAVES)
    var sizes32 = PlanarSchema[T].leaf_sizes()
    var offs32 = PlanarSchema[T].leaf_offsets()
    var ls = SIMD[DType.uint8, 16](0)
    var lo = SIMD[DType.uint16, 16](0)
    var max_b = 0
    for k in range(n_leaves):
        var sz = Int(sizes32[k])
        ls[k] = UInt8(sz)
        lo[k] = offs32[k]
        if sz > max_b:
            max_b = sz
    world.comp_planar_layouts()[unsafe_offset=comp_id] = CompPlanarLayout(
        UInt8(n_leaves),
        UInt8(max_b),
        UInt16(PlanarSchema[T].SIZE_BYTES),
        UInt32(1) if PlanarSchema[T].IS_GPU_POD else UInt32(0),
        0, ls, lo,
    )


def ecs_register_typed[T: Copyable & Deinitable](
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: Optional[FreePagesFn] = None,
    storage_kind: UInt8 = STORAGE_AUTO,
) -> Int:
    """
    Registers typed component T using comptime PlanarSchema[T]:
    - Routes Cold[U] -> STORAGE_TABLE_COLD
    - Routes hot scalar POD structs with <= 16 leaves -> STORAGE_TABLE_PLANAR_SOA (true per-field SoA!)
    - Routes larger/opaque hot structs -> STORAGE_TABLE_BLOB
    - Records CompPlanarLayout, CompNameEntry, schema_hash_of[T](), and runtime FieldDesc table.
    """
    assert_pod_component[T]()
    var eff_kind = storage_kind
    if eff_kind == STORAGE_AUTO:
        if PlanarSchema[T].IS_COLD:
            eff_kind = STORAGE_TABLE_COLD
        elif PlanarSchema[T].IS_PLANAR_ELIGIBLE:
            eff_kind = STORAGE_TABLE_PLANAR_SOA
        else:
            eff_kind = STORAGE_TABLE_BLOB
    elif eff_kind == STORAGE_TABLE_PLANAR_SOA and not PlanarSchema[T].IS_PLANAR_ELIGIBLE:
        eff_kind = STORAGE_TABLE_BLOB

    var existing = ecs_find_component_by_hash(world, PlanarSchema[T].SCHEMA_HASH)
    if existing >= 0:
        var ecd = world.comp_descs()[unsafe_offset=existing]
        if ecd.storage_kind == eff_kind and Int(ecd.size_bytes) == PlanarSchema[T].SIZE_BYTES:
            return existing

    var cid = ecs_register_component(
        world,
        alloc_fn,
        PlanarSchema[T].SCHEMA_HASH,
        PlanarSchema[T].SIZE_BYTES,
        PlanarSchema[T].ALIGN_BYTES,
        eff_kind,
        0, 0, 0, 0, 0,
        free_fn,
    )
    if cid >= 0:
        if eff_kind == STORAGE_TABLE_PLANAR_SOA:
            _populate_planar_layout[T](world, cid)
        world.comp_names()[unsafe_offset=cid] = _short_comp_name_entry(reflect[T].name())
        _attach_schema_fields[T](world, cid, eff_kind == STORAGE_TABLE_COLD, eff_kind == STORAGE_TABLE_PLANAR_SOA)
    return cid


def ecs_register_cold[T: Copyable & Deinitable](
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: Optional[FreePagesFn] = None,
) -> Int:
    """Registers component T explicitly into STORAGE_TABLE_COLD sibling chunks with full PlanarSchema[T] metadata."""
    return ecs_register_typed[T](world, alloc_fn, free_fn, STORAGE_TABLE_COLD)


def ecs_set_typed[T: Copyable & Deinitable](
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    entity_id: UInt64,
    comp_id: Int,
    val: T,
) -> Bool:
    """Type-safe write for any planar-SoA, hot AoS blob, cold sibling, or Non-fragmenting SparsePool component."""
    assert_pod_component[T]()
    if comp_id < 64 or comp_id >= MAX_COMPONENTS:
        return False
    var cd = world.comp_descs()[unsafe_offset=comp_id]
    if cd.name_hash == 0 or size_of[T]() != Int(cd.size_bytes):
        return False
    var sk = cd.storage_kind
    if (
        sk != STORAGE_TABLE_BLOB
        and sk != STORAGE_TABLE_COLD
        and sk != STORAGE_TABLE_PLANAR_SOA
        and sk != STORAGE_SPARSE_SET
    ):
        return False
    var addr = UInt64(Int(Pointer(to=val)))
    var ok: Bool
    if sk == STORAGE_SPARSE_SET:
        if cd.sparse_pool_idx < 0 or Int(world.sparse_pools()[unsafe_offset=Int(cd.sparse_pool_idx)].elem_bytes) != size_of[T]():
            return False
        ok = ecs_set_sparse_component(world, alloc_fn, free_fn, entity_id, comp_id, addr)
    else:
        ok = ecs_set_dynamic_blob(world, alloc_fn, free_fn, entity_id, comp_id, addr, size_of[T]())
    keep(val)
    return ok


@always_inline
def ecs_get_planar_fast[T: Copyable & Deinitable](
    world: EcsWorld,
    entity_id: UInt64,
    comp_id: Int,
) -> Optional[T]:
    """Zero-spill O(1) checked random lookup for STORAGE_TABLE_PLANAR_SOA user structs."""
    var idx = Int(entity_index(entity_id))
    if idx <= 0 or idx >= Int(world.max_entities) or comp_id < 64 or comp_id >= MAX_COMPONENTS:
        return None
    var rec = world.entities()[unsafe_offset=idx]
    if not rec.is_alive() or world.generation_of(idx) != entity_generation(entity_id):
        return None
    var arch_p = world.archetypes().unsafe_offset(Int(rec.archetype_idx))
    comptime all_4b = planar_is_all_4b[T]()
    comptime if all_4b:
        if (
            arch_p[].uniform_4b_leaf_count > 0
            and arch_p[].blob_col_count > 0
            and arch_p[].blob_comp_ids[0] == UInt8(comp_id)
        ):
            var stride_4b = Int(slab_header(rec.slab_ptr)[].col_stride_64) << 6
            var base = Int(rec.slab_ptr) + (Int(rec.col0_block) << 6)
            return planar_gather_uniform_4b[T](base, stride_4b, Int(rec.row_in_slab))
    var b_slot = arch_p[].find_blob_slot(UInt8(comp_id))
    if b_slot < 0 or ((arch_p[].blob_planar_mask >> UInt32(b_slot)) & 1) == 0:
        return None
    var hdr_p = slab_header(rec.slab_ptr)
    var stride_4b = Int(hdr_p[].col_stride_64) << 6
    var base = planar_slot_base_addr(rec.slab_ptr, hdr_p, arch_p, b_slot, stride_4b, Int(rec.col0_block) << 6)
    comptime if all_4b:
        if arch_p[].uniform_4b_leaf_count > 0:
            return planar_gather_uniform_4b[T](base, stride_4b, Int(rec.row_in_slab))
    return planar_gather_strided[T](base, Int(hdr_p[].entity_capacity), stride_4b, Int(rec.row_in_slab))


@always_inline
def ecs_get_sparse_fast[T: Copyable & Deinitable](
    world: EcsWorld,
    entity_id: UInt64,
    comp_id: Int,
) -> Optional[T]:
    """Zero-overhead checked O(1) lookup for STORAGE_SPARSE_SET user structs."""
    var src = ecs_get_sparse_component(world, entity_id, comp_id)
    if src == 0:
        return None
    return Pointer[T, ImmAnyOrigin](unsafe_from_address=Int(src))[].copy()


def ecs_get_typed[T: Copyable & Deinitable](
    world: EcsWorld,
    entity_id: UInt64,
    comp_id: Int,
    mut out_val: T,
) -> Bool:
    """Type-safe checked generational read for planar-SoA, hot AoS blob, cold sibling, or SparsePool."""
    if not ecs_is_alive(world, entity_id) or comp_id < 64 or comp_id >= MAX_COMPONENTS:
        return False
    var cd = world.comp_descs()[unsafe_offset=comp_id]
    if cd.name_hash == 0 or size_of[T]() != Int(cd.size_bytes):
        return False
    var sk = cd.storage_kind
    if sk == STORAGE_TABLE_PLANAR_SOA:
        var rec = world.entities()[unsafe_offset=Int(entity_index(entity_id))]
        var arch = world.archetypes()[unsafe_offset=Int(rec.archetype_idx)]
        var b_slot = arch.find_blob_slot(UInt8(comp_id))
        if b_slot < 0 or ((arch.blob_planar_mask >> UInt32(b_slot)) & 1) == 0:
            return False
        var hdr = slab_header(rec.slab_ptr)[]
        var cap = Int(hdr.entity_capacity)
        var row = Int(rec.row_in_slab)
        var lay = world.comp_planar_layouts()[unsafe_offset=comp_id]
        var out_p = Pointer(to=out_val).unsafe_bitcast[UInt8]()
        for i in range(size_of[T]()):
            out_p[unsafe_offset=i] = 0
        var out_base = UInt64(Int(out_p))
        var leaf_base = slab_blob_col_addr(rec.slab_ptr, hdr, b_slot, arch.blob_elem_sizes, arch.blob_planar_mask)
        for lk in range(Int(lay.leaf_count)):
            var lsz = Int(lay.leaf_sizes[lk])
            var foff = Int(lay.leaf_struct_offsets[lk])
            _copy_raw_bytes(out_base + UInt64(foff), leaf_base + UInt64(row * lsz), lsz)
            leaf_base += UInt64(align_up_64(cap * lsz))
        return True

    var src_addr: UInt64
    if sk == STORAGE_SPARSE_SET:
        if cd.sparse_pool_idx < 0 or Int(world.sparse_pools()[unsafe_offset=Int(cd.sparse_pool_idx)].elem_bytes) != size_of[T]():
            return False
        src_addr = ecs_get_sparse_component(world, entity_id, comp_id)
        if src_addr == 0:
            return False
    elif sk == STORAGE_TABLE_BLOB or sk == STORAGE_TABLE_COLD:
        src_addr = ecs_get_dynamic_blob(world, entity_id, comp_id)
        if src_addr == 0:
            if sk == STORAGE_TABLE_COLD:
                var rec = world.entities()[unsafe_offset=Int(entity_index(entity_id))]
                var arch = world.archetypes()[unsafe_offset=Int(rec.archetype_idx)]
                if arch.find_cold_slot(UInt8(comp_id)) >= 0:
                    var z_p = Pointer(to=out_val).unsafe_bitcast[UInt8]()
                    for i in range(size_of[T]()):
                        z_p[unsafe_offset=i] = 0
                    return True
            return False
    else:
        return False
    out_val = Pointer[T, MutUntrackedOrigin](unsafe_from_address=Int(src_addr))[].copy()
    return True


@always_inline
def ecs_set_cold[T: Copyable & Deinitable](
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    entity_id: UInt64,
    comp_id: Int,
    val: T,
) -> Bool:
    if comp_id < 64 or comp_id >= MAX_COMPONENTS or world.comp_descs()[unsafe_offset=comp_id].storage_kind != STORAGE_TABLE_COLD:
        return False
    return ecs_set_typed[T](world, alloc_fn, free_fn, entity_id, comp_id, val)


@always_inline
def ecs_get_cold[T: Copyable & Deinitable](
    world: EcsWorld,
    entity_id: UInt64,
    comp_id: Int,
    mut out_val: T,
) -> Bool:
    if comp_id < 64 or comp_id >= MAX_COMPONENTS or world.comp_descs()[unsafe_offset=comp_id].storage_kind != STORAGE_TABLE_COLD:
        return False
    return ecs_get_typed[T](world, entity_id, comp_id, out_val)


def ecs_get_inherited[T: Copyable & Deinitable](
    world: EcsWorld,
    entity_id: UInt64,
    comp_id: Int,
    mut out_val: T,
) -> Bool:
    """
    Lazy unfragmented prefab inheritance lookup:
    checks instance directly first (supporting COW overrides via ecs_set_typed[T]),
    then falls back O(1) up the REL_ISA chain capped at depth 8.
    """
    var cur = entity_id
    for _ in range(9):
        if not ecs_is_alive(world, cur):
            return False
        if ecs_get_typed[T](world, cur, comp_id, out_val):
            return True
        var nxt = _find_isa_target(world, cur)
        if nxt == INVALID_ENTITY or nxt == cur:
            return False
        cur = nxt
    return False
