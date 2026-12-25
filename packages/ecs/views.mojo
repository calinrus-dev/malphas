"""Origin-tracked planar SoA, AoS/cold blob, tile, and row views for Mojo 1.3.0.

All public return types carry tracked `ImmOrigin` or `MutOrigin` bounds tied to
the borrowed `World` (zero `MutUntrackedOrigin` anywhere in this module).
"""

from std.benchmark import keep
from std.reflection import reflect
from std.sys import size_of
from std.sys.intrinsics import likely
from math.vec import TILE_WIDTH, TileF32
from ecs.access import ACCESS_CHANGED, ACCESS_MUT, ACCESS_OPT_READ, ACCESS_READ, AccessMarker
from ecs.handle import Entity, is_sparse_type
from ecs.planar_meta import MAX_PLANAR_SOA_LEAVES, PlanarSchema, is_cold_type, schema_hash_of
from ecs.planar_views import _add_tiles_4x, _copy_tiles_4x, _leaf_ptr, slab_fma_col_4x, slab_scale_col_4x
from ecs.slab import COLD_UNWRITTEN, align_up_64, slab_col_entity_ids, slab_mark_cold_row_epoch
from ecs.slab_ops import slab_slot_mark_row
from ecs.world_core import world_at
from ecs.world_memory import copy_leaf
from ecs.world_storage import sparse_value


# =========================================================================
# Comptime Schema & Marker Introspection
# =========================================================================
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
def _planar_leaf_addrs[T: AnyType](base_addr: UInt64, cap: Int) -> SIMD[DType.uint64, 16]:
    var addrs = SIMD[DType.uint64, 16](0)
    # Tests for null here, once per slab, so that the compiler can drop the test in `_leaf_ptr` from the tile loops.
    _ = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(base_addr))
    comptime sizes = PlanarSchema[T].leaf_sizes()
    comptime n_leaves = min(PlanarSchema[T].LEAF_COUNT, MAX_PLANAR_SOA_LEAVES)
    var cur = base_addr
    comptime for k in range(n_leaves):
        addrs[k] = cur
        cur += UInt64(align_up_64(cap * Int(sizes[k])))
    return addrs


@always_inline
def _blob_col[T: AnyType, origin: Origin](slot_base: UInt64) -> Pointer[T, origin]:
    """The rows of a hot or cold blob slot, which holds whole `T` values."""
    return Pointer[T, origin](unsafe_from_address=Int(slot_base))


@always_inline
def _blob_span[T: AnyType, origin: Origin](base: UInt64, count: UInt32) -> Span[T, origin]:
    """Empty for a component that the archetype lacks, and for a cold one that no row has written."""
    if base <= COLD_UNWRITTEN:
        return Span[T, origin](unsafe_ptr=Pointer[T, origin].unsafe_dangling(), length=0)
    return Span[T, origin](unsafe_ptr=_blob_col[T, origin](base), length=Int(count))


@always_inline
def _entity_span[origin: ImmOrigin](slab_addr: UInt64, count: UInt32) -> ImmSpan[Entity, origin]:
    var ids = slab_col_entity_ids(slab_addr).unsafe_bitcast[Entity]().as_imm().unsafe_origin_cast[origin]()
    return ImmSpan[Entity, origin](unsafe_ptr=ids, length=Int(count))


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
        copy_leaf[lsz](dst_base.unsafe_offset(Int(offs[k])), _leaf_ptr[DType.uint8, ImmAnyOrigin](addrs, k).unsafe_offset(row * lsz))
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
        copy_leaf[lsz](_leaf_ptr[DType.uint8, MutAnyOrigin](addrs, k).unsafe_offset(row * lsz), src_base.unsafe_offset(Int(offs[k])))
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


# =========================================================================
# Tracked-Origin Planar SoA Column Views (`ReadPlanar` / `MutPlanar`)
# =========================================================================
struct ReadPlanar[T: AnyType, origin: ImmOrigin](TrivialRegisterPassable, Sized):
    """Immutable 64B-aligned per-field planar SoA view bound to `origin`."""

    var _addrs: SIMD[DType.uint64, 16]; var _count: UInt32; var _cap: UInt32

    @always_inline
    def __init__(out self, addrs: SIMD[DType.uint64, 16], count: UInt32, cap: UInt32):
        self._addrs = addrs; self._count = count; self._cap = cap

    @always_inline
    def __len__(self) -> Int: return Int(self._count)
    @always_inline
    def full_tiles(self) -> Int: return Int(self._count) >> 3
    @always_inline
    def tile_count(self) -> Int: return (Int(self._count) + TILE_WIDTH - 1) >> 3
    @always_inline
    def is_valid(self) -> Bool: return self._addrs[0] != 0 and self._count > 0

    @always_inline
    def col[name: StringLiteral, dt: DType = DType.float32](self) -> Span[Scalar[dt], Self.origin]:
        _check_field_dtype[Self.T, name, dt]()
        var p = _leaf_ptr[dt, Self.origin](self._addrs, _leaf_index_of[Self.T, name]())
        return Span[Scalar[dt], Self.origin](unsafe_ptr=p, length=Int(self._count))

    @always_inline
    def load_tile[name: StringLiteral, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        """Zeros for a tile that starts past the last row or does not fit in the column."""
        if likely(_tile_in_column[W, size_of[Scalar[dt]]()](tile, self._count, self._cap)):
            return self.unsafe_load_tile[name, dt, W](tile)
        return SIMD[dt, W]()

    @always_inline
    def unsafe_load_tile[name: StringLiteral, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        """`load_tile` without the range check: the `W` lanes at `tile * W` must lie inside the column."""
        _check_field_dtype[Self.T, name, dt]()
        return _leaf_ptr[dt, Self.origin](self._addrs, _leaf_index_of[Self.T, name]()).unsafe_load[width=W](tile * W)

    @always_inline
    def load_tile_idx[leaf_idx: Int, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        comptime assert _leaf_holds[Self.T, leaf_idx, dt](), "no leaf of that index and size"
        if likely(_tile_in_column[W, size_of[Scalar[dt]]()](tile, self._count, self._cap)):
            return self.unsafe_load_tile_idx[leaf_idx, dt, W](tile)
        return SIMD[dt, W]()

    @always_inline
    def unsafe_load_tile_idx[leaf_idx: Int, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        return _leaf_ptr[dt, Self.origin](self._addrs, leaf_idx).unsafe_load[width=W](tile * W)


struct MutPlanar[T: AnyType, origin: MutOrigin](TrivialRegisterPassable, Sized):
    """Mutable 64B-aligned per-field planar SoA view bound to `origin`."""

    var _addrs: SIMD[DType.uint64, 16]; var _count: UInt32; var _cap: UInt32

    @always_inline
    def __init__(out self, addrs: SIMD[DType.uint64, 16], count: UInt32, cap: UInt32):
        self._addrs = addrs; self._count = count; self._cap = cap

    @always_inline
    def __len__(self) -> Int: return Int(self._count)
    @always_inline
    def full_tiles(self) -> Int: return Int(self._count) >> 3
    @always_inline
    def tile_count(self) -> Int: return (Int(self._count) + TILE_WIDTH - 1) >> 3
    @always_inline
    def is_valid(self) -> Bool: return self._addrs[0] != 0 and self._count > 0

    @always_inline
    def col[name: StringLiteral, dt: DType = DType.float32](self) -> Span[Scalar[dt], Self.origin]:
        _check_field_dtype[Self.T, name, dt]()
        var p = _leaf_ptr[dt, Self.origin](self._addrs, _leaf_index_of[Self.T, name]())
        return Span[Scalar[dt], Self.origin](unsafe_ptr=p, length=Int(self._count))

    @always_inline
    def load_tile[name: StringLiteral, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        """Zeros for a tile that starts past the last row or does not fit in the column."""
        if likely(_tile_in_column[W, size_of[Scalar[dt]]()](tile, self._count, self._cap)):
            return self.unsafe_load_tile[name, dt, W](tile)
        return SIMD[dt, W]()

    @always_inline
    def unsafe_load_tile[name: StringLiteral, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        """`load_tile` without the range check: the `W` lanes at `tile * W` must lie inside the column."""
        _check_field_dtype[Self.T, name, dt]()
        return _leaf_ptr[dt, Self.origin](self._addrs, _leaf_index_of[Self.T, name]()).unsafe_load[width=W](tile * W)

    @always_inline
    def store_tile[name: StringLiteral, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int, val: SIMD[dt, W]):
        """Does nothing for a tile that starts past the last row or does not fit in the column."""
        if likely(_tile_in_column[W, size_of[Scalar[dt]]()](tile, self._count, self._cap)):
            self.unsafe_store_tile[name, dt, W](tile, val)

    @always_inline
    def unsafe_store_tile[name: StringLiteral, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int, val: SIMD[dt, W]):
        _check_field_dtype[Self.T, name, dt]()
        _leaf_ptr[dt, Self.origin](self._addrs, _leaf_index_of[Self.T, name]()).unsafe_store(tile * W, val)

    @always_inline
    def load_tile_idx[leaf_idx: Int, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        comptime assert _leaf_holds[Self.T, leaf_idx, dt](), "no leaf of that index and size"
        if likely(_tile_in_column[W, size_of[Scalar[dt]]()](tile, self._count, self._cap)):
            return self.unsafe_load_tile_idx[leaf_idx, dt, W](tile)
        return SIMD[dt, W]()

    @always_inline
    def unsafe_load_tile_idx[leaf_idx: Int, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        return _leaf_ptr[dt, Self.origin](self._addrs, leaf_idx).unsafe_load[width=W](tile * W)

    @always_inline
    def store_tile_idx[leaf_idx: Int, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int, val: SIMD[dt, W]):
        comptime assert _leaf_holds[Self.T, leaf_idx, dt](), "no leaf of that index and size"
        if likely(_tile_in_column[W, size_of[Scalar[dt]]()](tile, self._count, self._cap)):
            self.unsafe_store_tile_idx[leaf_idx, dt, W](tile, val)

    @always_inline
    def unsafe_store_tile_idx[leaf_idx: Int, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int, val: SIMD[dt, W]):
        _leaf_ptr[dt, Self.origin](self._addrs, leaf_idx).unsafe_store(tile * W, val)

    @always_inline
    def fma_field[name: StringLiteral, U: AnyType, u_name: StringLiteral, so: ImmOrigin](self, src: ReadPlanar[U, so], scale: Float32):
        _check_field_dtype[Self.T, name, DType.float32](); _check_field_dtype[U, u_name, DType.float32]()
        var n_tiles = self.tile_count()
        if n_tiles > 0:
            slab_fma_col_4x(_leaf_ptr[DType.float32, Self.origin](self._addrs, _leaf_index_of[Self.T, name]()), _leaf_ptr[DType.float32, so](src._addrs, _leaf_index_of[U, u_name]()), n_tiles, scale)

    @always_inline
    def fma_all[U: AnyType, so: ImmOrigin](self, src: ReadPlanar[U, so], scale: Float32):
        """Coalesced 4x-unrolled AVX2 FMA across all matching Float32 leaves of `Self.T` and `U`."""
        comptime n_leaves = min(PlanarSchema[Self.T].LEAF_COUNT, MAX_PLANAR_SOA_LEAVES)
        comptime assert n_leaves == min(PlanarSchema[U].LEAF_COUNT, MAX_PLANAR_SOA_LEAVES), "fma_all leaf mismatch"
        comptime assert _all_f32_leaves[Self.T]() and _all_f32_leaves[U](), "fma_all requires Float32 planar structs"
        var n_tiles = self.tile_count()
        if n_tiles <= 0:
            return
        var st = align_up_64(Int(self._cap) * 4)
        if n_tiles * 32 == st and n_leaves > 1:
            slab_fma_col_4x(_leaf_ptr[DType.float32, Self.origin](self._addrs, 0), _leaf_ptr[DType.float32, so](src._addrs, 0), n_tiles * n_leaves, scale); return
        comptime for k in range(n_leaves):
            slab_fma_col_4x(_leaf_ptr[DType.float32, Self.origin](self._addrs, k), _leaf_ptr[DType.float32, so](src._addrs, k), n_tiles, scale)

    @always_inline
    def scale_field[name: StringLiteral](self, scale: Float32):
        _check_field_dtype[Self.T, name, DType.float32]()
        var n_tiles = self.tile_count()
        if n_tiles > 0:
            slab_scale_col_4x(_leaf_ptr[DType.float32, Self.origin](self._addrs, _leaf_index_of[Self.T, name]()), n_tiles, scale)

    @always_inline
    def add_field[name: StringLiteral, U: AnyType, u_name: StringLiteral, so: ImmOrigin](self, src: ReadPlanar[U, so]):
        _check_field_dtype[Self.T, name, DType.float32](); _check_field_dtype[U, u_name, DType.float32]()
        var n_tiles = self.tile_count()
        if n_tiles > 0:
            _add_tiles_4x(_leaf_ptr[DType.float32, Self.origin](self._addrs, _leaf_index_of[Self.T, name]()), _leaf_ptr[DType.float32, so](src._addrs, _leaf_index_of[U, u_name]()), n_tiles)

    @always_inline
    def copy_field[name: StringLiteral, U: AnyType, u_name: StringLiteral, so: ImmOrigin](self, src: ReadPlanar[U, so]):
        _check_field_dtype[Self.T, name, DType.float32](); _check_field_dtype[U, u_name, DType.float32]()
        var n_tiles = self.tile_count()
        if n_tiles > 0:
            _copy_tiles_4x(_leaf_ptr[DType.float32, Self.origin](self._addrs, _leaf_index_of[Self.T, name]()), _leaf_ptr[DType.float32, so](src._addrs, _leaf_index_of[U, u_name]()), n_tiles)


# =========================================================================
# Query Slab, Tile, and Row Views (3 Zero-Unsafe Consumption Tiers)
# =========================================================================
struct ReadSlab[origin: ImmOrigin, *Ts: AccessMarker](Copyable, Movable, Sized):
    """Immutable per-slab view yielded by read-only `Query` sweeps."""

    var _slab_addr: UInt64
    var _slot_bases: Array[UInt64, len(Self.Ts)]
    var _count: UInt32
    var _cap: UInt32

    @always_inline
    def __init__(out self, slab_addr: UInt64, var slot_bases: Array[UInt64, len(Self.Ts)], count: UInt32, cap: UInt32):
        self._slab_addr = slab_addr; self._slot_bases = slot_bases^
        self._count = count; self._cap = cap

    @always_inline
    def __len__(self) -> Int:
        return Int(self._count)

    @always_inline
    def full_tiles(self) -> Int:
        return Int(self._count) >> 3

    @always_inline
    def tile_count(self) -> Int:
        return (Int(self._count) + TILE_WIDTH - 1) >> 3

    @always_inline
    def entities(self) -> ImmSpan[Entity, Self.origin]:
        return _entity_span[Self.origin](self._slab_addr, self._count)

    @always_inline
    def planar[T: AnyType](self) -> ReadPlanar[T, Self.origin]:
        comptime m_idx = _marker_index_read[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared as Read[T] or Mut[T] in Query"
        return ReadPlanar[T, Self.origin](_planar_leaf_addrs[T](self._slot_bases[m_idx], Int(self._cap)), self._count, self._cap)

    @always_inline
    def col[T: AnyType, name: StringLiteral, dt: DType = DType.float32](self) -> Span[Scalar[dt], Self.origin]:
        return self.planar[T]().col[name, dt]()

    @always_inline
    def opt_planar[T: AnyType](self) -> Optional[ReadPlanar[T, Self.origin]]:
        comptime m_idx = _marker_index_opt[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        var base = self._slot_bases[m_idx]
        if base == 0:
            return None
        return ReadPlanar[T, Self.origin](_planar_leaf_addrs[T](base, Int(self._cap)), self._count, self._cap)

    @always_inline
    def blob[T: AnyType](self) -> ImmSpan[T, Self.origin]:
        comptime m_idx = _marker_index_read[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        return _blob_span[T, Self.origin](self._slot_bases[m_idx], self._count)


struct MutSlab[origin: MutOrigin, *Ts: AccessMarker](Copyable, Movable, Sized):
    """Mutable per-slab view yielded by `Query` sweeps (auto-marks `Mut[T]` epochs)."""

    var _slab_addr: UInt64
    var _slot_bases: Array[UInt64, len(Self.Ts)]
    var _count: UInt32
    var _cap: UInt32

    @always_inline
    def __init__(out self, slab_addr: UInt64, var slot_bases: Array[UInt64, len(Self.Ts)], count: UInt32, cap: UInt32):
        self._slab_addr = slab_addr; self._slot_bases = slot_bases^
        self._count = count; self._cap = cap

    @always_inline
    def __len__(self) -> Int:
        return Int(self._count)

    @always_inline
    def full_tiles(self) -> Int:
        return Int(self._count) >> 3

    @always_inline
    def tile_count(self) -> Int:
        return (Int(self._count) + TILE_WIDTH - 1) >> 3

    @always_inline
    def entities(self) -> ImmSpan[Entity, origin_of(Self.origin)]:
        return _entity_span[origin_of(Self.origin)](self._slab_addr, self._count)

    @always_inline
    def planar[T: AnyType](self) -> ReadPlanar[T, origin_of(Self.origin)]:
        comptime m_idx = _marker_index_read[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared as Read[T] or Mut[T] in Query"
        return ReadPlanar[T, origin_of(Self.origin)](_planar_leaf_addrs[T](self._slot_bases[m_idx], Int(self._cap)), self._count, self._cap)

    @always_inline
    def mut_planar[T: AnyType](self) -> MutPlanar[T, Self.origin]:
        comptime m_idx = _marker_index_mut[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared as Mut[T] in Query"
        return MutPlanar[T, Self.origin](_planar_leaf_addrs[T](self._slot_bases[m_idx], Int(self._cap)), self._count, self._cap)

    @always_inline
    def col[T: AnyType, name: StringLiteral, dt: DType = DType.float32](self) -> ImmSpan[Scalar[dt], origin_of(Self.origin)]:
        return self.planar[T]().col[name, dt]()

    @always_inline
    def mut_col[T: AnyType, name: StringLiteral, dt: DType = DType.float32](self) -> Span[Scalar[dt], Self.origin]:
        return self.mut_planar[T]().col[name, dt]()

    @always_inline
    def opt_planar[T: AnyType](self) -> Optional[ReadPlanar[T, origin_of(Self.origin)]]:
        comptime m_idx = _marker_index_opt[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        var base = self._slot_bases[m_idx]
        if base == 0:
            return None
        return ReadPlanar[T, origin_of(Self.origin)](_planar_leaf_addrs[T](base, Int(self._cap)), self._count, self._cap)

    @always_inline
    def blob[T: AnyType](self) -> ImmSpan[T, origin_of(Self.origin)]:
        comptime m_idx = _marker_index_read[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        return _blob_span[T, origin_of(Self.origin)](self._slot_bases[m_idx], self._count)

    @always_inline
    def mut_blob[T: AnyType](self) -> Span[T, Self.origin]:
        comptime m_idx = _marker_index_mut[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared as Mut[T] in Query"
        return _blob_span[T, Self.origin](self._slot_bases[m_idx], self._count)

    @always_inline
    def _source_of[DstT: AnyType, SrcT: AnyType](self) -> ReadPlanar[SrcT, ImmAnyOrigin]:
        """The columns that a kernel over `DstT` reads. They share its origin, and the markers prove them disjoint."""
        comptime dm = _marker_index_mut[DstT, *Self.Ts](); comptime sm = _marker_index_read[SrcT, *Self.Ts]()
        comptime assert dm >= 0 and sm >= 0 and dm != sm, "column kernels require distinct Mut[DstT] and Read[SrcT]"
        return ReadPlanar[SrcT, ImmAnyOrigin](_planar_leaf_addrs[SrcT](self._slot_bases[sm], Int(self._cap)), self._count, self._cap)

    @always_inline
    def fma_all[DstT: AnyType, SrcT: AnyType](self, scale: Float32):
        """Disjoint-verified 4x-unrolled AVX2 FMA (`DstT += SrcT * scale`) across all Float32 leaves."""
        self.mut_planar[DstT]().fma_all(self._source_of[DstT, SrcT](), scale)

    @always_inline
    def fma_field[DstT: AnyType, d_name: StringLiteral, SrcT: AnyType, s_name: StringLiteral](self, scale: Float32):
        self.mut_planar[DstT]().fma_field[d_name, SrcT, s_name](self._source_of[DstT, SrcT](), scale)

    @always_inline
    def scale_field[DstT: AnyType, d_name: StringLiteral](self, scale: Float32):
        self.mut_planar[DstT]().scale_field[d_name](scale)

    @always_inline
    def add_field[DstT: AnyType, d_name: StringLiteral, SrcT: AnyType, s_name: StringLiteral](self):
        self.mut_planar[DstT]().add_field[d_name, SrcT, s_name](self._source_of[DstT, SrcT]())

    @always_inline
    def copy_field[DstT: AnyType, d_name: StringLiteral, SrcT: AnyType, s_name: StringLiteral](self):
        self.mut_planar[DstT]().copy_field[d_name, SrcT, s_name](self._source_of[DstT, SrcT]())


struct ReadTile[origin: ImmOrigin, *Ts: AccessMarker](Copyable, Movable):
    """W=8 SIMD tile view yielded by immutable `Query.read_tiles`."""

    var slab: ReadSlab[Self.origin, *Self.Ts]
    var index: Int
    var lanes: Int

    @always_inline
    def __init__(out self, slab: ReadSlab[Self.origin, *Self.Ts], index: Int, lanes: Int):
        self.slab = slab.copy(); self.index = index; self.lanes = lanes

    @always_inline
    def load[T: AnyType, name: StringLiteral, dt: DType = DType.float32](self) -> SIMD[dt, TILE_WIDTH]:
        return self.slab.planar[T]().unsafe_load_tile[name, dt](self.index)

    @always_inline
    def entities(self) -> ImmSpan[Entity, Self.origin]:
        var all_e = self.slab.entities()
        return ImmSpan[Entity, Self.origin](unsafe_ptr=all_e.unsafe_ptr().unsafe_offset(self.index * TILE_WIDTH), length=self.lanes)


struct MutTile[origin: MutOrigin, *Ts: AccessMarker](Copyable, Movable):
    """W=8 SIMD tile view yielded by `Query.tiles` / `Query.each_tiles`."""

    var slab: MutSlab[Self.origin, *Self.Ts]
    var index: Int
    var lanes: Int

    @always_inline
    def __init__(out self, slab: MutSlab[Self.origin, *Self.Ts], index: Int, lanes: Int):
        self.slab = slab.copy(); self.index = index; self.lanes = lanes

    @always_inline
    def load[T: AnyType, name: StringLiteral, dt: DType = DType.float32](self) -> SIMD[dt, TILE_WIDTH]:
        return self.slab.planar[T]().unsafe_load_tile[name, dt](self.index)

    @always_inline
    def store[T: AnyType, name: StringLiteral, dt: DType = DType.float32](self, val: SIMD[dt, TILE_WIDTH]):
        self.slab.mut_planar[T]().unsafe_store_tile[name, dt](self.index, val)

    @always_inline
    def entities(self) -> ImmSpan[Entity, origin_of(Self.origin)]:
        var all_e = self.slab.entities()
        return ImmSpan[Entity, origin_of(Self.origin)](unsafe_ptr=all_e.unsafe_ptr().unsafe_offset(self.index * TILE_WIDTH), length=self.lanes)


@always_inline
def _row_read[T: Copyable & Deinitable](
    base: UInt64, cap: Int, row: Int, world_addr: UInt64, entity: Entity, cid: Int
) -> T:
    comptime if is_sparse_type[T]():
        return sparse_value[T, ImmAnyOrigin](world_at[ImmAnyOrigin](world_addr)[], entity.raw(), cid).value()[].copy()
    elif PlanarSchema[T].IS_PLANAR_ELIGIBLE:
        return _gather_planar[T](_planar_leaf_addrs[T](base, cap), row)
    else:
        comptime if is_cold_type[T]():
            if base == COLD_UNWRITTEN:
                var zero = Array[UInt64, (size_of[T]() + 7) // 8](fill=0)
                return Pointer(to=zero).unsafe_bitcast[T]()[].copy()
        return _blob_col[T, ImmAnyOrigin](base)[unsafe_offset=row].copy()


@always_inline
def _row_read_opt[T: Copyable & Deinitable](
    base: UInt64, cap: Int, row: Int, world_addr: UInt64, entity: Entity, cid: Int
) -> Optional[T]:
    comptime if is_sparse_type[T]():
        if not sparse_value[T, ImmAnyOrigin](world_at[ImmAnyOrigin](world_addr)[], entity.raw(), cid):
            return None
    else:
        if base == 0:
            return None
    return _row_read[T](base, cap, row, world_addr, entity, cid)


struct ReadRow[origin: ImmOrigin, *Ts: AccessMarker](Copyable, Movable):
    """Row-level read view yielded by Tier 1 `Query.read_iter`."""

    var _slab: ReadSlab[Self.origin, *Self.Ts]
    var _row: Int
    var _world_addr: UInt64
    var _comp_ids: Array[Int16, len(Self.Ts)]

    @always_inline
    def __init__(out self, slab: ReadSlab[Self.origin, *Self.Ts], row: Int, world_addr: UInt64, comp_ids: Array[Int16, len(Self.Ts)]):
        self._slab = slab.copy(); self._row = row
        self._world_addr = world_addr; self._comp_ids = comp_ids.copy()

    @always_inline
    def entity(self) -> Entity:
        return self._slab.entities()[self._row]

    @always_inline
    def get[T: Copyable & Deinitable](self) -> T:
        comptime m_idx = _marker_index_read[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        return _row_read[T](self._slab._slot_bases[m_idx], Int(self._slab._cap), self._row, self._world_addr, self.entity(), Int(self._comp_ids[m_idx]))

    @always_inline
    def opt[T: Copyable & Deinitable](self) -> Optional[T]:
        comptime m_idx = _marker_index_opt[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        return _row_read_opt[T](self._slab._slot_bases[m_idx], Int(self._slab._cap), self._row, self._world_addr, self.entity(), Int(self._comp_ids[m_idx]))


struct MutRow[origin: MutOrigin, *Ts: AccessMarker](Copyable, Movable):
    """Row-level read/write view yielded by Tier 1 `Query.iter` (auto-marks row epoch on `set`)."""

    var _slab: MutSlab[Self.origin, *Self.Ts]
    var _row: Int
    var _world_addr: UInt64
    var _comp_ids: Array[Int16, len(Self.Ts)]
    var _blob_slots: Array[Int8, len(Self.Ts)]
    var _epoch: UInt32

    @always_inline
    def __init__(
        out self, slab: MutSlab[Self.origin, *Self.Ts], row: Int, world_addr: UInt64,
        comp_ids: Array[Int16, len(Self.Ts)], blob_slots: Array[Int8, len(Self.Ts)], epoch: UInt32,
    ):
        self._slab = slab.copy(); self._row = row; self._world_addr = world_addr
        self._comp_ids = comp_ids.copy(); self._blob_slots = blob_slots.copy(); self._epoch = epoch

    @always_inline
    def entity(self) -> Entity:
        return self._slab.entities()[self._row]

    @always_inline
    def get[T: Copyable & Deinitable](self) -> T:
        comptime m_idx = _marker_index_read[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        return _row_read[T](self._slab._slot_bases[m_idx], Int(self._slab._cap), self._row, self._world_addr, self.entity(), Int(self._comp_ids[m_idx]))

    @always_inline
    def opt[T: Copyable & Deinitable](self) -> Optional[T]:
        comptime m_idx = _marker_index_opt[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        return _row_read_opt[T](self._slab._slot_bases[m_idx], Int(self._slab._cap), self._row, self._world_addr, self.entity(), Int(self._comp_ids[m_idx]))

    @always_inline
    def set[T: Copyable & Deinitable](self, val: T):
        comptime m_idx = _marker_index_mut[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared as Mut[T] in Query"
        var base = self._slab._slot_bases[m_idx]
        comptime if PlanarSchema[T].IS_PLANAR_ELIGIBLE and not is_sparse_type[T]():
            _scatter_planar[T](_planar_leaf_addrs[T](base, Int(self._slab._cap)), self._row, val)
            var slot = Int(self._blob_slots[m_idx])
            if slot >= 0:
                slab_slot_mark_row(self._slab._slab_addr, slot, self._row, self._epoch)
        elif is_sparse_type[T]():
            var value = sparse_value[T, MutAnyOrigin](world_at[ImmAnyOrigin](self._world_addr)[], self.entity().raw(), Int(self._comp_ids[m_idx]))
            if value:
                value.value()[] = val.copy()
        else:
            if base <= COLD_UNWRITTEN:
                return
            _blob_col[T, MutAnyOrigin](base)[unsafe_offset=self._row] = val.copy()
            comptime if is_cold_type[T]():
                slab_mark_cold_row_epoch(self._slab._slab_addr, self._row, self._epoch)
            else:
                slab_slot_mark_row(self._slab._slab_addr, max(Int(self._blob_slots[m_idx]), 0), self._row, self._epoch)
