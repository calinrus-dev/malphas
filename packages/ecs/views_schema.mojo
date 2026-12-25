"""Comptime schema and access-marker introspection, and planar leaf addressing, for the ECS views."""

from std.benchmark import keep
from std.reflection import reflect
from std.sys import size_of
from math.vec import TILE_WIDTH
from ecs.access import ACCESS_CHANGED, ACCESS_MUT, ACCESS_OPT_READ, ACCESS_READ, AccessMarker
from ecs.planar_meta import MAX_PLANAR_SOA_LEAVES, PlanarSchema, is_cold_type, schema_hash_of
from ecs.slab import align_up_64


@always_inline
def _leaf_index_of[T: AnyType, name: StringLiteral]() -> Int:
    """Resolves flat planar SoA leaf index of top-level scalar field `name` at comptime."""
    comptime target = reflect[T].field_index[name]()
    comptime types = reflect[T].field_types()
    var leaf = 0
    comptime for i in range(target):
        leaf += PlanarSchema[types[i]].LEAF_COUNT
    return leaf


@always_inline
def _check_field_dtype[T: AnyType, name: StringLiteral, dt: DType]():
    comptime idx = reflect[T].field_index[name]()
    comptime FT = reflect[T].field_types()[idx]
    comptime assert reflect[FT].name() == reflect[Scalar[dt]].name(), (
        "Planar field DType mismatch for field '" + name + "'"
    )


@always_inline
def _leaf_addr[T: AnyType, leaf: Int](base_addr: UInt64, cap: Int) -> UInt64:
    comptime if leaf == 0:
        return base_addr
    comptime sizes = PlanarSchema[T].leaf_sizes()
    var cur = base_addr
    comptime for k in range(leaf):
        cur += UInt64(align_up_64(cap * Int(sizes[k])))
    return cur


@always_inline
def _planar_leaf_addrs[T: AnyType](base_addr: UInt64, cap: Int) -> SIMD[DType.uint64, 16]:
    var addrs = SIMD[DType.uint64, 16](0)
    if base_addr == 0:
        return addrs
    comptime sizes = PlanarSchema[T].leaf_sizes()
    comptime n_leaves = min(PlanarSchema[T].LEAF_COUNT, MAX_PLANAR_SOA_LEAVES)
    var cur = base_addr
    comptime for k in range(n_leaves):
        addrs[k] = cur
        cur += UInt64(align_up_64(cap * Int(sizes[k])))
    return addrs


@always_inline
def _all_f32_leaves[T: AnyType]() -> Bool:
    comptime n = min(PlanarSchema[T].LEAF_COUNT, MAX_PLANAR_SOA_LEAVES)
    comptime dtypes = PlanarSchema[T].leaf_dtypes()
    comptime for k in range(n):
        comptime if dtypes[k] != 1:
            return False
    return n > 0


@always_inline
def _marker_index_read[T: AnyType, *Ts: AccessMarker]() -> Int:
    comptime h = schema_hash_of[T]()
    comptime for i in range(len(Ts)):
        comptime k = Ts[i].ACCESS_KIND
        comptime if (k == ACCESS_READ or k == ACCESS_MUT) and Ts[i].TARGET_HASH == h:
            return i
    return -1


@always_inline
def _marker_index_mut[T: AnyType, *Ts: AccessMarker]() -> Int:
    comptime h = schema_hash_of[T]()
    comptime for i in range(len(Ts)):
        comptime if Ts[i].ACCESS_KIND == ACCESS_MUT and Ts[i].TARGET_HASH == h:
            return i
    return -1


@always_inline
def _marker_index_opt[T: AnyType, *Ts: AccessMarker]() -> Int:
    comptime h = schema_hash_of[T]()
    comptime for i in range(len(Ts)):
        comptime k = Ts[i].ACCESS_KIND
        comptime if (k == ACCESS_OPT_READ or k == ACCESS_READ or k == ACCESS_MUT) and Ts[i].TARGET_HASH == h:
            return i
    return -1


@always_inline
def _marker_index_changed[*Ts: AccessMarker]() -> Int:
    comptime for i in range(len(Ts)):
        comptime if Ts[i].ACCESS_KIND == ACCESS_CHANGED:
            return i
    return -1


@always_inline
def _query_has_mut[*Ts: AccessMarker]() -> Bool:
    comptime for i in range(len(Ts)):
        comptime if Ts[i].ACCESS_KIND == ACCESS_MUT:
            return True
    return False


@always_inline
def _query_writes_cold[*Ts: AccessMarker]() -> Bool:
    comptime for i in range(len(Ts)):
        comptime if Ts[i].ACCESS_KIND == ACCESS_MUT:
            comptime if is_cold_type[Ts[i].Target]():
                return True
    return False


@always_inline
def _query_has_changed[*Ts: AccessMarker]() -> Bool:
    return _marker_index_changed[*Ts]() >= 0


@always_inline
def _gather_planar[T: Copyable & Deinitable](addrs: SIMD[DType.uint64, 16], row: Int) -> T:
    comptime n_u64 = max((size_of[T]() + 7) >> 3, 1)
    var buf = Array[UInt64, n_u64](fill=0)
    var dst_base = buf.unsafe_ptr().unsafe_bitcast[UInt8]()
    comptime n_leaves = min(PlanarSchema[T].LEAF_COUNT, MAX_PLANAR_SOA_LEAVES)
    comptime sizes = PlanarSchema[T].leaf_sizes()
    comptime offs = PlanarSchema[T].leaf_offsets()
    comptime for k in range(n_leaves):
        comptime lsz = Int(sizes[k])
        comptime foff = Int(offs[k])
        comptime if lsz == 4:
            dst_base.unsafe_offset(foff).unsafe_bitcast[UInt32]()[] = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=Int(addrs[k]))[unsafe_offset=row]
        elif lsz == 8:
            dst_base.unsafe_offset(foff).unsafe_bitcast[UInt64]()[] = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(addrs[k]))[unsafe_offset=row]
        elif lsz == 2:
            dst_base.unsafe_offset(foff).unsafe_bitcast[UInt16]()[] = Pointer[UInt16, ImmAnyOrigin](unsafe_from_address=Int(addrs[k]))[unsafe_offset=row]
        elif lsz == 1:
            dst_base.unsafe_offset(foff)[] = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(addrs[k]))[unsafe_offset=row]
    var out = buf.unsafe_ptr().unsafe_bitcast[T]()[].copy()
    keep(buf)
    return out^


@always_inline
def _scatter_planar[T: Copyable & Deinitable](addrs: SIMD[DType.uint64, 16], row: Int, val: T):
    var local_v = val.copy()
    var src_base = Pointer(to=local_v).unsafe_bitcast[UInt8]()
    comptime n_leaves = min(PlanarSchema[T].LEAF_COUNT, MAX_PLANAR_SOA_LEAVES)
    comptime sizes = PlanarSchema[T].leaf_sizes()
    comptime offs = PlanarSchema[T].leaf_offsets()
    comptime for k in range(n_leaves):
        comptime lsz = Int(sizes[k])
        comptime foff = Int(offs[k])
        comptime if lsz == 4:
            Pointer[UInt32, MutAnyOrigin](unsafe_from_address=Int(addrs[k]))[unsafe_offset=row] = src_base.unsafe_offset(foff).unsafe_bitcast[UInt32]()[]
        elif lsz == 8:
            Pointer[UInt64, MutAnyOrigin](unsafe_from_address=Int(addrs[k]))[unsafe_offset=row] = src_base.unsafe_offset(foff).unsafe_bitcast[UInt64]()[]
        elif lsz == 2:
            Pointer[UInt16, MutAnyOrigin](unsafe_from_address=Int(addrs[k]))[unsafe_offset=row] = src_base.unsafe_offset(foff).unsafe_bitcast[UInt16]()[]
        elif lsz == 1:
            Pointer[UInt8, MutAnyOrigin](unsafe_from_address=Int(addrs[k]))[unsafe_offset=row] = src_base.unsafe_offset(foff)[]
    keep(local_v)


@always_inline
def _tile_in_column[W: Int, size: Int](tile: Int, count: UInt32, cap: UInt32) -> Bool:
    """True if `W` lanes at `tile * W` start on a live row and end inside the column. Rejects `tile < 0`."""
    var inside = UInt(tile) < UInt((Int(count) + W - 1) // W)
    comptime if TILE_WIDTH % W == 0:
        return inside       # the capacity is a multiple of the tile width
    else:
        return inside and (tile + 1) * W * size <= align_up_64(Int(cap) * size)


@always_inline
def _leaf_holds[T: AnyType, leaf_idx: Int, dt: DType]() -> Bool:
    comptime sizes = PlanarSchema[T].leaf_sizes()
    return leaf_idx < PlanarSchema[T].LEAF_COUNT and size_of[Scalar[dt]]() == Int(sizes[leaf_idx])
