"""World handle, C structure mirrors and entity and component operations behind `MecsWorld*`."""
from std.bit import count_trailing_zeros
from std.memory import OpaquePointer
from std.ffi import external_call
from std.sys import size_of

from ecs.archetype import entity_index
from ecs.registry import (
    CompNameEntry,
    CompPlanarLayout,
    CompMask256,
    MAX_COMPONENTS,
    STORAGE_SPARSE_SET,
    STORAGE_TABLE_BLOB,
    STORAGE_TABLE_PLANAR_SOA,
    STORAGE_TAG_ZERO,
)
from ecs.slab import (
    COL_DATA_0,
    COL_LOCAL_X,
    COL_VEL_X,
    COL_WORLD_X,
    align_up_64,
    slab_col_f32,
    slab_header,
    slab_mark_row_epoch,
)
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world_core import EcsWorld, ecs_is_alive
from ecs.world_storage import (
    ecs_get_sparse_component,
    ecs_query_relation_sources,
    ecs_query_relation_targets,
    ecs_register_component,
    ecs_register_component_at_id,
    ecs_remove_sparse_component,
    ecs_set_sparse_component,
)
from ecs.world_hierarchy import ecs_reparent
from ecs.world_mutate import (
    ecs_get_dynamic_blob,
    ecs_get_planar_leaf_ptr,
    ecs_set_dynamic_blob,
    ecs_set_local_pos,
    ecs_transition_comp_id,
)

comptime MECS_OK: Int32 = 0
comptime MECS_ERR_INVALID_ARGUMENT: Int32 = -1
comptime MECS_ERR_STALE_HANDLE: Int32 = -2
comptime MECS_ERR_CAPACITY: Int32 = -3
comptime MECS_ERR_OUT_OF_MEMORY: Int32 = -4
comptime MECS_ERR_MISSING_COMPONENT: Int32 = -20
comptime MECS_ERR_NOT_REGISTERED: Int32 = -21
comptime MECS_ERR_SCHEMA_MISMATCH: Int32 = -22
comptime MECS_ERR_BAD_SNAPSHOT: Int32 = -23
comptime MECS_ERR_HIERARCHY: Int32 = -24

comptime MECS_INVALID_ENTITY: UInt64 = 0xFFFFFFFFFFFFFFFF

comptime STORAGE_C_TABLE: UInt32 = 0
comptime STORAGE_C_PLANAR: UInt32 = 1
comptime STORAGE_C_SPARSE: UInt32 = 2
comptime STORAGE_C_TAG: UInt32 = 3
comptime MAX_COMPONENT_BYTES: UInt32 = 4096
comptime MAX_PLANAR_FIELDS: Int = 16

comptime ID_TRANSFORM = 0
comptime ID_VELOCITY = 1
comptime ID_WORLD = 2
comptime ID_HIERARCHY = 4
comptime ID_DATA = 7

comptime WorldArg = Optional[OpaquePointer[MutUntrackedOrigin]]
comptime FloatsIn = Optional[Pointer[Float32, ImmAnyOrigin]]
comptime FloatsOut = Optional[Pointer[Float32, MutUntrackedOrigin]]
comptime IdsOut = Optional[Pointer[UInt64, MutUntrackedOrigin]]
comptime BytesIn = Optional[OpaquePointer[MutUntrackedOrigin]]


@fieldwise_init
struct MecsFieldDescC(TrivialRegisterPassable):
    var offset: UInt32
    var size_bytes: UInt32


@fieldwise_init
struct MecsComponentDescC(TrivialRegisterPassable):
    var name: UInt64
    var fields: UInt64
    var field_count: UInt32
    var size_bytes: UInt32
    var align_bytes: UInt32
    var storage: UInt32


@fieldwise_init
struct MecsComponentInfoC(TrivialRegisterPassable):
    """48 bytes. `name0..name3` hold the 32 bytes of `char name[32]`."""
    var size_bytes: UInt32
    var align_bytes: UInt32
    var storage: UInt32
    var field_count: UInt32
    var name0: UInt64
    var name1: UInt64
    var name2: UInt64
    var name3: UInt64


struct _MecsHandle(Copyable, Movable):
    var world: EcsWorld
    var alloc_fn: AllocPagesFn
    var free_fn: FreePagesFn

    def __init__(out self, var w: EcsWorld, af: AllocPagesFn, ff: FreePagesFn):
        self.world = w^
        self.alloc_fn = af
        self.free_fn = ff


# A multiple of the alignment, so the callback can forward to `aligned_alloc`.
comptime HANDLE_BYTES: UInt64 = UInt64((size_of[_MecsHandle]() + 63) & ~63)
comptime Handle = Pointer[_MecsHandle, MutUntrackedOrigin]


@always_inline
def open_world(world: WorldArg) -> Handle:
    return Handle(unsafe_from_address=Int(world.value()))


def default_alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var al = max(align_bytes, UInt32(64))
    var sz = (size_bytes + UInt64(al - 1)) & ~UInt64(al - 1)
    if sz == 0:
        sz = UInt64(al)
    # Left as is: the ECS initializes what it reads, because caller allocators need not zero either.
    var p = external_call["KGEN_CompilerRT_AlignedAlloc", Int](Int(al), Int(sz))
    if p == 0:
        return None
    return OpaquePointer[MutUntrackedOrigin](unsafe_from_address=p)


def default_free(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C") -> None:
    _ = size_bytes
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(ptr)).unsafe_free()


def zero_bytes(addr: UInt64, n: Int):
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(addr))
    for i in range(n):
        dst[unsafe_offset=i] = 0


def copy_bytes(dst: UInt64, src: UInt64, n: Int):
    var d = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(dst))
    var s = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(src))
    for i in range(n):
        d[unsafe_offset=i] = s[unsafe_offset=i]


@always_inline
def _copy_scalar[T: DType](dst: UInt64, src: UInt64):
    var value = Pointer[Scalar[T], ImmAnyOrigin](unsafe_from_address=Int(src))[]
    # The caller's buffer can have any alignment.
    Pointer[Scalar[T], MutUntrackedOrigin](unsafe_from_address=Int(dst)).unsafe_store[alignment=1](0, value)


@always_inline
def copy_leaf(dst: UInt64, src: UInt64, size: Int):
    """Copies one planar field of 1, 2, 4 or 8 bytes."""
    if size == 4:
        _copy_scalar[DType.uint32](dst, src)
    elif size == 8:
        _copy_scalar[DType.uint64](dst, src)
    elif size == 2:
        _copy_scalar[DType.uint16](dst, src)
    else:
        _copy_scalar[DType.uint8](dst, src)


@always_inline
def is_finite(x: Float32) -> Bool:
    return x == x and (x - x) == Float32(0.0)


@always_inline
def finite3(p: Pointer[Float32, ImmAnyOrigin]) -> Bool:
    return is_finite(p[unsafe_offset=0]) and is_finite(p[unsafe_offset=1]) and is_finite(p[unsafe_offset=2])


# =========================================================================
# Components
# =========================================================================
@always_inline
def registered(w: EcsWorld, cid: Int) -> Bool:
    return cid >= 0 and cid < MAX_COMPONENTS and w.comp_descs()[unsafe_offset=cid].name_hash != 0


@always_inline
def pop_component(mut mask: CompMask256) -> Int:
    """Clears and returns the lowest id in `mask`, or -1 when it is empty."""
    if mask.w0 != 0:
        var bit = Int(count_trailing_zeros(mask.w0))
        mask.w0 &= mask.w0 - 1
        return bit
    if mask.w1 != 0:
        var bit = Int(count_trailing_zeros(mask.w1))
        mask.w1 &= mask.w1 - 1
        return 64 + bit
    if mask.w2 != 0:
        var bit = Int(count_trailing_zeros(mask.w2))
        mask.w2 &= mask.w2 - 1
        return 128 + bit
    if mask.w3 != 0:
        var bit = Int(count_trailing_zeros(mask.w3))
        mask.w3 &= mask.w3 - 1
        return 192 + bit
    return -1


def entity_mask(w: EcsWorld, entity: UInt64) -> CompMask256:
    """Archetype mask of a live entity. Sparse components are not part of it."""
    var rec = w.entities()[unsafe_offset=Int(entity_index(entity))]
    return w.archetypes().unsafe_offset(Int(rec.archetype_idx))[].mask256()


def has_component(h: Handle, entity: UInt64, cid: Int) -> Bool:
    """True when a live entity carries registered component `cid`."""
    var d = h[].world.comp_descs()[unsafe_offset=cid]
    if d.storage_kind == STORAGE_SPARSE_SET:
        return ecs_get_sparse_component(h[].world, entity, cid) != 0
    return entity_mask(h[].world, entity).has(cid)


def transition(h: Handle, entity: UInt64, cid: Int, remove: Bool) -> Bool:
    return ecs_transition_comp_id(h[].world, h[].alloc_fn, h[].free_fn, entity, cid, UInt32(1) if remove else UInt32(0))


def reparent(h: Handle, child: UInt64, parent: UInt64) -> Bool:
    """`parent == 0` makes the child a root of the propagation."""
    return ecs_reparent(h[].world, h[].alloc_fn, h[].free_fn, child, parent, False)


def ensure_hierarchy(h: Handle, entity: UInt64) -> Bool:
    """Adds WORLD and HIERARCHY together: the propagation writes the world columns of every member."""
    if entity_mask(h[].world, entity).has(ID_HIERARCHY):
        return True
    if not transition(h, entity, ID_WORLD, False) or not transition(h, entity, ID_HIERARCHY, False):
        return False
    return reparent(h, entity, 0)


def add_component(h: Handle, entity: UInt64, cid: Int) -> Int32:
    if not ecs_is_alive(h[].world, entity):
        return MECS_ERR_STALE_HANDLE
    if cid < 0 or cid >= MAX_COMPONENTS:
        return MECS_ERR_INVALID_ARGUMENT
    if not registered(h[].world, cid):
        return MECS_ERR_NOT_REGISTERED
    if cid == ID_HIERARCHY:
        return MECS_OK if ensure_hierarchy(h, entity) else MECS_ERR_CAPACITY
    if has_component(h, entity, cid):
        return MECS_OK
    var d = h[].world.comp_descs()[unsafe_offset=cid]
    if d.storage_kind == STORAGE_SPARSE_SET:
        if not ecs_set_sparse_component(h[].world, h[].alloc_fn, h[].free_fn, entity, cid, 0):
            return MECS_ERR_CAPACITY
        var pool = h[].world.sparse_pools()[unsafe_offset=Int(d.sparse_pool_idx)]
        zero_bytes(ecs_get_sparse_component(h[].world, entity, cid), Int(pool.elem_bytes))
        return MECS_OK
    return MECS_OK if transition(h, entity, cid, False) else MECS_ERR_CAPACITY


def has_children(w: EcsWorld, entity: UInt64) -> Bool:
    if w.childof_rel_id == 0:
        return False
    var one = Array[UInt64, 1](fill=0)
    var out = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(one.unsafe_ptr()))
    var n = ecs_query_relation_sources(w, w.childof_rel_id, entity, out, 1)
    _ = one.unsafe_ptr()
    return n != 0


def parent_of(w: EcsWorld, child: UInt64) -> UInt64:
    """Parent of a live entity, or 0 for a root."""
    if w.childof_rel_id == 0:
        return 0
    var one = Array[UInt64, 1](fill=0)
    var out = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(one.unsafe_ptr()))
    var n = ecs_query_relation_targets(w, child, w.childof_rel_id, out, 1)
    var parent = one[0] if n > 0 else UInt64(0)
    _ = one.unsafe_ptr()
    return parent


def remove_component(h: Handle, entity: UInt64, cid: Int) -> Int32:
    if not ecs_is_alive(h[].world, entity):
        return MECS_ERR_STALE_HANDLE
    if cid <= ID_TRANSFORM or cid >= MAX_COMPONENTS:
        return MECS_ERR_INVALID_ARGUMENT
    if not registered(h[].world, cid):
        return MECS_ERR_NOT_REGISTERED
    if not has_component(h, entity, cid):
        return MECS_ERR_MISSING_COMPONENT
    if h[].world.comp_descs()[unsafe_offset=cid].storage_kind == STORAGE_SPARSE_SET:
        _ = ecs_remove_sparse_component(h[].world, entity, cid)
        return MECS_OK
    if cid == ID_WORLD and entity_mask(h[].world, entity).has(ID_HIERARCHY):
        return MECS_ERR_HIERARCHY
    if cid == ID_HIERARCHY:
        if has_children(h[].world, entity):
            return MECS_ERR_HIERARCHY
        if parent_of(h[].world, entity) != 0:
            _ = reparent(h, entity, 0)
    return MECS_OK if transition(h, entity, cid, True) else MECS_ERR_CAPACITY


@always_inline
def builtin_column(cid: Int) -> Int:
    """First planar column of a built-in component readable through the C API, or -1."""
    if cid == ID_TRANSFORM:
        return COL_LOCAL_X
    if cid == ID_VELOCITY:
        return COL_VEL_X
    if cid == ID_WORLD:
        return COL_WORLD_X
    if cid == ID_DATA:
        return COL_DATA_0
    return -1


@always_inline
def builtin_lanes(cid: Int) -> Int:
    return 1 if cid == ID_DATA else 3


@always_inline
def lane_stride(slab: UInt64) -> Int:
    """Floats between consecutive planar columns. The lanes of one built-in are adjacent columns."""
    return Int(slab_header(slab)[].col_stride_64) << 4


def set_component(h: Handle, entity: UInt64, cid: Int, data: UInt64) -> Int32:
    """Writes one component value, adding the component first when it is missing."""
    if data == 0:
        return MECS_ERR_INVALID_ARGUMENT
    if not ecs_is_alive(h[].world, entity):
        return MECS_ERR_STALE_HANDLE
    if cid < 0 or cid >= MAX_COMPONENTS:
        return MECS_ERR_INVALID_ARGUMENT
    if not registered(h[].world, cid):
        return MECS_ERR_NOT_REGISTERED
    if cid < 64:
        # WORLD is an output of the propagation, and tags have no value.
        if cid != ID_TRANSFORM and cid != ID_VELOCITY and cid != ID_DATA:
            return MECS_ERR_INVALID_ARGUMENT
        var src = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(data))
        for k in range(builtin_lanes(cid)):
            if not is_finite(src[unsafe_offset=k]):
                return MECS_ERR_INVALID_ARGUMENT
        if cid == ID_TRANSFORM:
            ecs_set_local_pos(h[].world, entity, src[unsafe_offset=0], src[unsafe_offset=1], src[unsafe_offset=2])
            return MECS_OK
        var rc = add_component(h, entity, cid)
        if rc != MECS_OK:
            return rc
        var rec = h[].world.entities()[unsafe_offset=Int(entity_index(entity))]
        var col = slab_col_f32(rec.slab_ptr, builtin_column(cid)).unsafe_offset(Int(rec.row_in_slab))
        var stride = lane_stride(rec.slab_ptr)
        for k in range(builtin_lanes(cid)):
            col[unsafe_offset=k * stride] = src[unsafe_offset=k]
        slab_mark_row_epoch(rec.slab_ptr, Int(rec.row_in_slab), h[].world.change_epoch)
        return MECS_OK
    var d = h[].world.comp_descs()[unsafe_offset=cid]
    if d.storage_kind == STORAGE_TAG_ZERO:
        return MECS_ERR_INVALID_ARGUMENT
    var ok: Bool
    if d.storage_kind == STORAGE_SPARSE_SET:
        ok = ecs_set_sparse_component(h[].world, h[].alloc_fn, h[].free_fn, entity, cid, data)
    else:
        ok = ecs_set_dynamic_blob(h[].world, h[].alloc_fn, h[].free_fn, entity, cid, data, Int(d.size_bytes))
    return MECS_OK if ok else MECS_ERR_CAPACITY


def value_bytes(w: EcsWorld, cid: Int) -> Int:
    """Size of the value `get_component` writes, or 0 for a component without one."""
    if cid < 64:
        return 4 * builtin_lanes(cid) if builtin_column(cid) >= 0 else 0
    var d = w.comp_descs()[unsafe_offset=cid]
    if d.storage_kind == STORAGE_TAG_ZERO:
        return 0
    if d.storage_kind == STORAGE_SPARSE_SET:
        return Int(w.sparse_pools()[unsafe_offset=Int(d.sparse_pool_idx)].elem_bytes)
    return Int(d.size_bytes)


def get_component(h: Handle, entity: UInt64, cid: Int, out_addr: UInt64) -> Int32:
    if out_addr == 0:
        return MECS_ERR_INVALID_ARGUMENT
    if not ecs_is_alive(h[].world, entity):
        return MECS_ERR_STALE_HANDLE
    if cid < 0 or cid >= MAX_COMPONENTS:
        return MECS_ERR_INVALID_ARGUMENT
    if not registered(h[].world, cid):
        return MECS_ERR_NOT_REGISTERED
    var size = value_bytes(h[].world, cid)
    if size == 0:
        return MECS_ERR_INVALID_ARGUMENT
    if not has_component(h, entity, cid):
        return MECS_ERR_MISSING_COMPONENT
    if cid < 64:
        var rec = h[].world.entities()[unsafe_offset=Int(entity_index(entity))]
        var dst = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(out_addr))
        var col = slab_col_f32(rec.slab_ptr, builtin_column(cid)).unsafe_offset(Int(rec.row_in_slab))
        var stride = lane_stride(rec.slab_ptr)
        for k in range(builtin_lanes(cid)):
            dst[unsafe_offset=k] = col[unsafe_offset=k * stride]
        return MECS_OK
    var d = h[].world.comp_descs()[unsafe_offset=cid]
    if d.storage_kind == STORAGE_TABLE_PLANAR_SOA:
        zero_bytes(out_addr, size)
        var rec = h[].world.entities()[unsafe_offset=Int(entity_index(entity))]
        var lay = h[].world.comp_planar_layouts().unsafe_offset(cid)
        var capacity = Int(slab_header(rec.slab_ptr)[].entity_capacity)
        var leaf = ecs_get_planar_leaf_ptr(h[].world, entity, cid, 0) - UInt64(Int(rec.row_in_slab) * Int(lay[].leaf_sizes[0]))
        for k in range(Int(lay[].leaf_count)):
            var leaf_bytes = Int(lay[].leaf_sizes[k])
            copy_leaf(out_addr + UInt64(lay[].leaf_struct_offsets[k]), leaf + UInt64(Int(rec.row_in_slab) * leaf_bytes), leaf_bytes)
            leaf += UInt64(align_up_64(capacity * leaf_bytes))
        return MECS_OK
    var src_addr: UInt64
    if d.storage_kind == STORAGE_SPARSE_SET:
        src_addr = ecs_get_sparse_component(h[].world, entity, cid)
    else:
        src_addr = ecs_get_dynamic_blob(h[].world, entity, cid)
    if src_addr == 0:
        return MECS_ERR_MISSING_COMPONENT
    copy_bytes(out_addr, src_addr, size)
    return MECS_OK


# =========================================================================
# Runtime registration
# =========================================================================
def _c_string_length(addr: UInt64, limit: Int) -> Int:
    var p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(addr))
    var n = 0
    while n < limit and p[unsafe_offset=n] != 0:
        n += 1
    return n


def name_hash_of(addr: UInt64) -> UInt64:
    """FNV-1a of a 1 to 31 byte C string, or 0 when the name is missing or too long."""
    if addr == 0:
        return 0
    var n = _c_string_length(addr, 32)
    if n < 1 or n > 31:
        return 0
    var p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(addr))
    var hash: UInt64 = 0xCBF29CE484222325
    for i in range(n):
        hash = (hash ^ UInt64(p[unsafe_offset=i])) * 0x100000001B3
    return hash if hash != 0 else 1


def _name_entry(addr: UInt64) -> CompNameEntry:
    var n = _c_string_length(addr, 31)
    var p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(addr))
    var words = Array[UInt64, 4](fill=0)
    for i in range(n):
        words[i >> 3] |= UInt64(p[unsafe_offset=i]) << UInt64((i & 7) * 8)
    words[3] |= UInt64(n) << 56
    return CompNameEntry(words[0], words[1], words[2], words[3])


def _storage_to_c(kind: UInt8) -> UInt32:
    if kind == STORAGE_TABLE_PLANAR_SOA:
        return STORAGE_C_PLANAR
    if kind == STORAGE_SPARSE_SET:
        return STORAGE_C_SPARSE
    if kind == STORAGE_TAG_ZERO:
        return STORAGE_C_TAG
    return STORAGE_C_TABLE


def component_info(w: EcsWorld, cid: Int) -> MecsComponentInfoC:
    var d = w.comp_descs()[unsafe_offset=cid]
    var name = w.comp_names()[unsafe_offset=cid]
    var fields: UInt32 = 0
    if d.storage_kind == STORAGE_TABLE_PLANAR_SOA:
        fields = UInt32(w.comp_planar_layouts()[unsafe_offset=cid].leaf_count)
    return MecsComponentInfoC(
        UInt32(value_bytes(w, cid)),
        UInt32(d.align_bytes),
        _storage_to_c(d.storage_kind),
        fields,
        name.w0, name.w1, name.w2,
        name.w3 & 0x00FFFFFFFFFFFFFF,
    )


def _planar_layout(desc: MecsComponentDescC, mut layout: CompPlanarLayout) -> Bool:
    """Fields must be aligned, inside the struct and disjoint."""
    var n = Int(desc.field_count)
    if desc.fields == 0 or n < 1 or n > MAX_PLANAR_FIELDS:
        return False
    var src = Pointer[MecsFieldDescC, ImmAnyOrigin](unsafe_from_address=Int(desc.fields))
    var widest = 0
    for i in range(n):
        var f = src[unsafe_offset=i]
        var size = Int(f.size_bytes)
        var off = Int(f.offset)
        if size != 1 and size != 2 and size != 4 and size != 8:
            return False
        if off % size != 0 or off > Int(desc.size_bytes) - size:
            return False
        for k in range(i):
            var other = src[unsafe_offset=k]
            if off < Int(other.offset) + Int(other.size_bytes) and Int(other.offset) < off + size:
                return False
        layout.leaf_sizes[i] = UInt8(size)
        layout.leaf_struct_offsets[i] = UInt16(off)
        widest = max(widest, size)
    layout.leaf_count = UInt8(n)
    layout.max_leaf_bytes = UInt8(widest)
    layout.struct_size = UInt16(desc.size_bytes)
    return True


def register_component(h: Handle, desc: MecsComponentDescC) -> Int32:
    """Returns the component id. Registering the same name and layout again returns the same id."""
    var hash = name_hash_of(desc.name)
    if hash == 0 or desc.storage > STORAGE_C_TAG:
        return MECS_ERR_INVALID_ARGUMENT
    var size = Int(desc.size_bytes)
    var align = max(Int(desc.align_bytes), 1)
    var kind = STORAGE_TABLE_BLOB
    var layout = CompPlanarLayout.empty()
    if desc.storage == STORAGE_C_TAG:
        if size != 0 or desc.field_count != 0:
            return MECS_ERR_INVALID_ARGUMENT
        kind = STORAGE_TAG_ZERO
    else:
        if size < 1 or size > Int(MAX_COMPONENT_BYTES) or align > 64 or (align & (align - 1)) != 0 or size % align != 0:
            return MECS_ERR_INVALID_ARGUMENT
        if desc.storage == STORAGE_C_PLANAR:
            if not _planar_layout(desc, layout):
                return MECS_ERR_INVALID_ARGUMENT
            kind = STORAGE_TABLE_PLANAR_SOA
        elif desc.field_count != 0:
            return MECS_ERR_INVALID_ARGUMENT
        elif desc.storage == STORAGE_C_SPARSE:
            kind = STORAGE_SPARSE_SET

    var found = find_component(h[].world, hash)
    if found >= 0:
        var d = h[].world.comp_descs()[unsafe_offset=found]
        var same = d.storage_kind == kind and value_bytes(h[].world, found) == size and Int(d.align_bytes) == align
        if same and kind == STORAGE_TABLE_PLANAR_SOA:
            var old = h[].world.comp_planar_layouts()[unsafe_offset=found]
            same = old.leaf_count == layout.leaf_count
            for i in range(Int(layout.leaf_count)):
                same = same and old.leaf_sizes[i] == layout.leaf_sizes[i] and old.leaf_struct_offsets[i] == layout.leaf_struct_offsets[i]
        return Int32(found) if same else MECS_ERR_SCHEMA_MISMATCH

    var cid = ecs_register_component(
        h[].world, h[].alloc_fn, hash, size, align, kind, 0, 0, 0, 0, 0, h[].free_fn
    )
    if cid < 0:
        return MECS_ERR_CAPACITY
    h[].world.comp_names()[unsafe_offset=cid] = _name_entry(desc.name)
    if kind == STORAGE_TABLE_PLANAR_SOA:
        h[].world.comp_planar_layouts()[unsafe_offset=cid] = layout
    return Int32(cid)


def find_component(w: EcsWorld, hash: UInt64) -> Int:
    """Id of the runtime component registered under `hash`, or -1."""
    var descs = w.comp_descs()
    for cid in range(8, MAX_COMPONENTS):
        if descs[unsafe_offset=cid].name_hash == hash:
            return cid
    return -1


def copy_registrations(w: EcsWorld, mut fresh: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    """Gives a new world the runtime components of `w`, at the same ids."""
    var descs = w.comp_descs()
    for cid in range(8, MAX_COMPONENTS):
        var d = descs[unsafe_offset=cid]
        if d.name_hash == 0:
            continue
        var got = ecs_register_component_at_id(
            fresh, alloc_fn, cid, d.name_hash, value_bytes(w, cid), Int(d.align_bytes), d.storage_kind,
            0, 0, 0, 0, 0, free_fn,
        )
        if got != cid:
            return False
        fresh.comp_names()[unsafe_offset=cid] = w.comp_names()[unsafe_offset=cid]
        fresh.comp_planar_layouts()[unsafe_offset=cid] = w.comp_planar_layouts()[unsafe_offset=cid]
    return True
