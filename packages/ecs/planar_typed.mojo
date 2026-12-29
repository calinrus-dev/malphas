"""Typed world registration, checked get/set, and inherited (REL_ISA) component resolution."""

from std.benchmark import keep
from std.builtin.rebind import downcast
from std.hash import DefaultComptimeHasher, Hashable
from std.memory import OpaquePointer
from std.reflection import reflect
from std.sys import align_of, size_of
from std.traits import is_trivially_deinitable
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.registry import (
    STORAGE_TABLE_BLOB,
    STORAGE_TABLE_COLD,
    STORAGE_TABLE_PLANAR_SOA,
    STORAGE_SPARSE_SET,
    MAX_COMPONENTS,
    MAX_FIELD_DESCS, COMP_FLAG_INCOMPLETE, COMP_FLAG_PENDING, COMP_FLAG_RENAMED, COMP_FLAG_UNBOUND, DTYPE_OPAQUE_POD,
    RESOURCE_DROP,
    RESOURCE_HASH, RESOURCE_HELD, RESOURCE_PENDING, RESOURCE_SAVE, RESOURCE_SESSION,
    CompPlanarLayout,
    CompNameEntry,
    ResourceOpFn,
)
from ecs.saved_state import SavedRecord, SavedState, StateReader, StateWriter, state_name_valid
from ecs.slab import align_up_64, slab_header, slab_blob_col_addr
from ecs.archetype import INVALID_ENTITY, entity_generation, entity_index
from ecs.planar_views import planar_gather_strided, planar_gather_uniform_4b, planar_is_all_4b, planar_slot_base_addr
from ecs.world_core import EcsWorld, _copy_raw_bytes, ecs_is_alive
from ecs.world_memory import _alloc_raw, free_pages
from ecs.world_storage import (
    ecs_register_component,
    ecs_component_rows,
    ecs_find_component_by_hash,
    ecs_set_sparse_component,
    sparse_value,
    _find_isa_target,
)
from ecs.world_mutate import ecs_set_dynamic_blob, ecs_get_dynamic_blob
from ecs.planar_meta import (
    MAX_SCHEMA_LEAVES,
    MAX_PLANAR_SOA_LEAVES,
    STORAGE_AUTO,
    PlanarSchema, PersistedComponent, RenamedComponent, SessionState, StorageWrapper,
    resource_name_hash, schema_hash_of,
    assert_pod_component,
)


def _declared_name[T: AnyType]() -> StaticString:
    """`COMPONENT_NAME`, or the type name without its module. Empty for a type with parameters, whose names can collide."""
    comptime if conforms_to(T, PersistedComponent):
        return downcast[T, PersistedComponent].COMPONENT_NAME
    else:
        var b = reflect[T].name().as_bytes()
        var start = len(b)
        while start > 0 and b[start - 1] != 46 and b[len(b) - 1] != 93: start -= 1  # '.' and ']'
        return StringSpan(unsafe_from_utf8=b[start:])


def _is_component_name(name: StaticString) -> Bool:
    for ch in name.as_bytes():
        if ch < 32 or ch > 126: return False
    return 1 <= name.byte_length() <= 31


def component_name[T: AnyType]() -> CompNameEntry:
    """The name that identifies `T` in files."""
    comptime if conforms_to(T, StorageWrapper):
        return component_name[downcast[T, StorageWrapper].Value]()
    else:
        comptime assert _is_component_name(_declared_name[T]()), "A component needs a COMPONENT_NAME of 1 to 31 printable ASCII bytes"
        return CompNameEntry.from_slice(_declared_name[T]())


def _read_type[T: AnyType](mut world: EcsWorld, comp_id: Int) -> StaticString:
    """Returns `FORMER_NAMES`, and keeps the scalars of `T()`, or zeros, for a host that lacks the code of the type."""
    comptime if conforms_to(T, StorageWrapper):
        return _read_type[downcast[T, StorageWrapper].Value](world, comp_id)
    else:
        var desc = world.comp_descs()[unsafe_offset=comp_id]; var start = Int(desc.field_desc_start)
        for i in range(start, start + Int(desc.field_desc_count)): world.field_defaults()[unsafe_offset=i] = 0
        comptime if conforms_to(T, Defaultable):
            var value = downcast[T, Defaultable & Deinitable]()
            for i in range(start, start + Int(desc.field_desc_count)):
                var field = world.field_descs()[unsafe_offset=i]; var place = UInt64(Int(world.field_defaults().unsafe_offset(i)))
                if field.dtype_code != DTYPE_OPAQUE_POD:
                    _copy_raw_bytes(place, UInt64(Int(Pointer(to=value))) + UInt64(field.byte_offset), Int(field.byte_size))
            keep(value)
        comptime if conforms_to(T, RenamedComponent):
            return downcast[T, RenamedComponent].FORMER_NAMES
        else:
            return ""


def _bind_component[T: AnyType](mut world: EcsWorld, comp_id: Int, kind: UInt8):
    """Gives a registered component the name and the fields of `T`. `ecs_claim_names` looks for what `T` replaces."""
    _attach_schema_fields[T](world, comp_id, kind == STORAGE_TABLE_COLD, kind == STORAGE_TABLE_PLANAR_SOA)
    var former = _read_type[T](world, comp_id); ref desc = world.comp_descs()[unsafe_offset=comp_id]
    if ecs_component_rows(world, comp_id) == 0: desc.flags |= COMP_FLAG_PENDING  # Any that it has came with the file
    if former.byte_length() != 0:
        desc.flags |= COMP_FLAG_RENAMED
        desc.hook_ctx = UInt64(Int(former.as_bytes().unsafe_ptr())) | UInt64(former.byte_length()) << 48


def _attach_schema_fields[T: AnyType](mut world: EcsWorld, comp_id: Int, is_cold: Bool, is_planar: Bool):
    """Binds a registered component to `T`, which knows its name and its fields. A file can have put those in the table."""
    world.comp_names()[unsafe_offset=comp_id] = component_name[T]()
    ref desc = world.comp_descs()[unsafe_offset=comp_id]
    desc.flags = COMP_FLAG_INCOMPLETE if PlanarSchema[T].LEAF_COUNT > MAX_SCHEMA_LEAVES else 0
    var n_leaves = min(PlanarSchema[T].LEAF_COUNT, MAX_SCHEMA_LEAVES)
    if n_leaves <= 0:
        return
    var start = Int(desc.field_desc_start) if Int(desc.field_desc_count) == n_leaves else Int(world.field_desc_count)
    if start + n_leaves > MAX_FIELD_DESCS:
        desc.flags = COMP_FLAG_INCOMPLETE
        return
    var dst = world.field_descs().unsafe_offset(start)
    var written = PlanarSchema[T].emit_field_descs(dst, n_leaves, UInt32(comp_id), is_cold, is_planar)
    if written > 0:
        var cd = world.comp_descs()[unsafe_offset=comp_id]
        cd.field_desc_start = UInt16(start)
        cd.field_desc_count = UInt16(written)
        world.comp_descs()[unsafe_offset=comp_id] = cd
        world.field_desc_count = max(world.field_desc_count, UInt32(start + written))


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


def _is_stored_as[T: AnyType](world: EcsWorld, comp_id: Int, kind: UInt8) -> Bool:
    """Whether a component that a file described has the size and the leaves of `T`, whose views take both from the type."""
    var desc = world.comp_descs()[unsafe_offset=comp_id]; var layout = world.comp_planar_layouts()[unsafe_offset=comp_id]
    var sizes = PlanarSchema[T].leaf_sizes(); var offsets = PlanarSchema[T].leaf_offsets()
    if desc.storage_kind != kind or Int(desc.size_bytes) != PlanarSchema[T].SIZE_BYTES: return False
    for k in range(MAX_PLANAR_SOA_LEAVES if kind == STORAGE_TABLE_PLANAR_SOA else 0):  # Both have zeros after the last leaf.
        if UInt16(layout.leaf_sizes[k]) != sizes[k] or layout.leaf_struct_offsets[k] != offsets[k]: return False
    return True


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
        var unbound = (ecd.flags & COMP_FLAG_UNBOUND) != 0
        if _is_stored_as[T](world, existing, eff_kind) if unbound else ecd.storage_kind == eff_kind and Int(ecd.size_bytes) == PlanarSchema[T].SIZE_BYTES:
            if unbound: _bind_component[T](world, existing, eff_kind)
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
        _bind_component[T](world, cid, eff_kind)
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
        if arch_p[].uniform_4b_leaf_count > 0 and arch_p[].blob_comp_ids[0] == UInt8(comp_id):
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
    var value = sparse_value[T, ImmAnyOrigin](world, entity_id, comp_id)
    if not value:
        return None
    return value.value()[].copy()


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

    if sk == STORAGE_SPARSE_SET:
        if cd.sparse_pool_idx < 0 or Int(world.sparse_pools()[unsafe_offset=Int(cd.sparse_pool_idx)].elem_bytes) != size_of[T]():
            return False
        var value = sparse_value[T, ImmAnyOrigin](world, entity_id, comp_id)
        if not value:
            return False
        out_val = value.value()[].copy()
        return True
    if sk != STORAGE_TABLE_BLOB and sk != STORAGE_TABLE_COLD:
        return False
    var src_addr = ecs_get_dynamic_blob(world, entity_id, comp_id)
    if src_addr != 0:
        out_val = Pointer[T, ImmAnyOrigin](unsafe_from_address=Int(src_addr))[].copy()
        return True
    if sk == STORAGE_TABLE_COLD:
        var rec = world.entities()[unsafe_offset=Int(entity_index(entity_id))]
        if world.archetypes().unsafe_offset(Int(rec.archetype_idx))[].find_cold_slot(UInt8(comp_id)) >= 0:
            var z_p = Pointer(to=out_val).unsafe_bitcast[UInt8]()
            for i in range(size_of[T]()):
                z_p[unsafe_offset=i] = 0
            return True
    return False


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


def _resource_op[T: Movable & Deinitable](value: OpaquePointer[MutUntrackedOrigin], op: UInt64, arg: UInt64) abi("C") -> UInt64:
    """What the world can ask of a value when only the code of a project knows its type. An operation without an answer is 0."""
    var place = value.unsafe_bitcast[T]()
    if op == RESOURCE_DROP:
        place.unsafe_deinit_pointee()
    elif op == RESOURCE_HASH:
        comptime if conforms_to(T, Hashable):
            var hasher = DefaultComptimeHasher()
            arg.__hash__(hasher)
            place[].__hash__(hasher)
            return hasher.finish()
    elif op == RESOURCE_SAVE:
        comptime if conforms_to(T, SavedState):
            comptime NAME = downcast[T, SavedState].STATE_NAME
            comptime assert state_name_valid(NAME), "STATE_NAME takes 1 to 31 bytes of printable ASCII and not malphas.*"
            ref data = Pointer(to=arg).unsafe_bitcast[Pointer[StateWriter, MutUntrackedOrigin]]()[][]
            var start = data.size
            data.write_bytes(NAME.as_bytes())
            while data.size < start + 36: data.write(UInt8(0))
            data.write(UInt32(1 if conforms_to(T, SessionState) else 0))
            place[].save(data)
            var size = UInt32(data.size - start - size_of[SavedRecord]())
            data.pad(8)
            if data.size <= data.capacity: data.place.unsafe_offset(start).unsafe_bitcast[SavedRecord]()[].size = size
            return 1
    return 0


def _resource_op_of[T: Movable & Deinitable]() -> UInt64:
    """0 for a type that needs no code to be destroyed and is not `Hashable`."""
    comptime if is_trivially_deinitable[T] and not conforms_to(T, Hashable):
        return 0
    else:
        var op: ResourceOpFn = _resource_op[T]
        return Pointer(to=op).unsafe_bitcast[UInt64]()[]


def ecs_wake_resource[T: Movable & Deinitable](world: EcsWorld) -> Int:
    """Makes a value of the bytes that a saved game left for a `SavedState`, and returns its slot, or -1. Bytes that do not
    fit the type are dropped."""
    comptime if conforms_to(T, SavedState):
        for rid in range(Int(world.resource_count)):
            ref slot = world.resources()[unsafe_offset=rid]
            if (slot.flags & RESOURCE_PENDING) == 0 or slot.name_hash != resource_name_hash[T](): continue
            comptime ALIGN = max(align_of[T](), 64)
            comptime BYTES = (max(size_of[T](), 1) + ALIGN - 1) & ~(ALIGN - 1)
            var address = _alloc_raw(Pointer(to=world.alloc_fn_addr).unsafe_bitcast[AllocPagesFn]()[], UInt64(BYTES), UInt32(ALIGN))
            var old = slot; slot.misread = 1
            if address == 0: return -1
            slot.address = address; slot.flags = 0; slot.size_bytes = UInt32(BYTES)
            ref record = old.block[SavedRecord, MutUntrackedOrigin]()[]
            var data = StateReader(Pointer(to=record).unsafe_offset(1).unsafe_bitcast[UInt8](), Int(record.size), True)
            var place = slot.block[T, MutUntrackedOrigin]()
            place.unsafe_write(T(data))
            var fits = data.ok and data.remaining == 0
            free_pages(Pointer(to=world.free_fn_addr).unsafe_bitcast[FreePagesFn]()[], old.address, UInt64(old.size_bytes))
            if not fits: place.unsafe_deinit_pointee(); return -1
            slot.type_hash = schema_hash_of[T](); slot.op_fn = _resource_op_of[T](); slot.misread = old.misread
            slot.flags = RESOURCE_HELD | (RESOURCE_SESSION if conforms_to(T, SessionState) else 0)
            return rid
    return -1
