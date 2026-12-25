"""Origin-tracked planar SoA column views (`ReadPlanar` / `MutPlanar`)."""

from std.sys import size_of
from math.vec import TILE_WIDTH
from ecs.planar_meta import MAX_PLANAR_SOA_LEAVES, PlanarSchema
from ecs.planar_views import _add_tiles_4x, _copy_tiles_4x, slab_fma_col_4x, slab_scale_col_4x
from ecs.slab import align_up_64
from ecs.views_schema import _leaf_index_of, _check_field_dtype, _all_f32_leaves, _tile_in_column, _leaf_holds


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
        var p = Pointer[Scalar[dt], Self.origin](unsafe_from_address=Int(self._addrs[_leaf_index_of[Self.T, name]()]))
        return Span[Scalar[dt], Self.origin](unsafe_ptr=p, length=Int(self._count))

    @always_inline
    def load_tile[name: StringLiteral, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        """Zeros for a tile that starts past the last row or does not fit in the column."""
        if not _tile_in_column[W, size_of[Scalar[dt]]()](tile, self._count, self._cap):
            return SIMD[dt, W]()
        return self.unsafe_load_tile[name, dt, W](tile)

    @always_inline
    def unsafe_load_tile[name: StringLiteral, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        """`load_tile` without the range check: the `W` lanes at `tile * W` must lie inside the column."""
        _check_field_dtype[Self.T, name, dt]()
        return Pointer[Scalar[dt], Self.origin](unsafe_from_address=Int(self._addrs[_leaf_index_of[Self.T, name]()])).unsafe_load[width=W](tile * W)

    @always_inline
    def load_tile_idx[leaf_idx: Int, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        comptime assert _leaf_holds[Self.T, leaf_idx, dt](), "no leaf of that index and size"
        if not _tile_in_column[W, size_of[Scalar[dt]]()](tile, self._count, self._cap):
            return SIMD[dt, W]()
        return self.unsafe_load_tile_idx[leaf_idx, dt, W](tile)

    @always_inline
    def unsafe_load_tile_idx[leaf_idx: Int, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        return Pointer[Scalar[dt], Self.origin](unsafe_from_address=Int(self._addrs[leaf_idx])).unsafe_load[width=W](tile * W)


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
        var p = Pointer[Scalar[dt], Self.origin](unsafe_from_address=Int(self._addrs[_leaf_index_of[Self.T, name]()]))
        return Span[Scalar[dt], Self.origin](unsafe_ptr=p, length=Int(self._count))

    @always_inline
    def load_tile[name: StringLiteral, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        """Zeros for a tile that starts past the last row or does not fit in the column."""
        if not _tile_in_column[W, size_of[Scalar[dt]]()](tile, self._count, self._cap):
            return SIMD[dt, W]()
        return self.unsafe_load_tile[name, dt, W](tile)

    @always_inline
    def unsafe_load_tile[name: StringLiteral, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        """`load_tile` without the range check: the `W` lanes at `tile * W` must lie inside the column."""
        _check_field_dtype[Self.T, name, dt]()
        return Pointer[Scalar[dt], Self.origin](unsafe_from_address=Int(self._addrs[_leaf_index_of[Self.T, name]()])).unsafe_load[width=W](tile * W)

    @always_inline
    def store_tile[name: StringLiteral, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int, val: SIMD[dt, W]):
        """Does nothing for a tile that starts past the last row or does not fit in the column."""
        if _tile_in_column[W, size_of[Scalar[dt]]()](tile, self._count, self._cap):
            self.unsafe_store_tile[name, dt, W](tile, val)

    @always_inline
    def unsafe_store_tile[name: StringLiteral, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int, val: SIMD[dt, W]):
        _check_field_dtype[Self.T, name, dt]()
        Pointer[Scalar[dt], Self.origin](unsafe_from_address=Int(self._addrs[_leaf_index_of[Self.T, name]()])).unsafe_store(tile * W, val)

    @always_inline
    def load_tile_idx[leaf_idx: Int, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        comptime assert _leaf_holds[Self.T, leaf_idx, dt](), "no leaf of that index and size"
        if not _tile_in_column[W, size_of[Scalar[dt]]()](tile, self._count, self._cap):
            return SIMD[dt, W]()
        return self.unsafe_load_tile_idx[leaf_idx, dt, W](tile)

    @always_inline
    def unsafe_load_tile_idx[leaf_idx: Int, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int) -> SIMD[dt, W]:
        return Pointer[Scalar[dt], Self.origin](unsafe_from_address=Int(self._addrs[leaf_idx])).unsafe_load[width=W](tile * W)

    @always_inline
    def store_tile_idx[leaf_idx: Int, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int, val: SIMD[dt, W]):
        comptime assert _leaf_holds[Self.T, leaf_idx, dt](), "no leaf of that index and size"
        if _tile_in_column[W, size_of[Scalar[dt]]()](tile, self._count, self._cap):
            self.unsafe_store_tile_idx[leaf_idx, dt, W](tile, val)

    @always_inline
    def unsafe_store_tile_idx[leaf_idx: Int, dt: DType = DType.float32, W: Int = TILE_WIDTH](self, tile: Int, val: SIMD[dt, W]):
        Pointer[Scalar[dt], Self.origin](unsafe_from_address=Int(self._addrs[leaf_idx])).unsafe_store(tile * W, val)

    @always_inline
    def fma_field[name: StringLiteral, U: AnyType, u_name: StringLiteral, so: ImmOrigin](self, src: ReadPlanar[U, so], scale: Float32):
        _check_field_dtype[Self.T, name, DType.float32](); _check_field_dtype[U, u_name, DType.float32]()
        var n_tiles = self.tile_count()
        if n_tiles > 0:
            slab_fma_col_4x(self._addrs[_leaf_index_of[Self.T, name]()], src._addrs[_leaf_index_of[U, u_name]()], n_tiles, scale)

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
            slab_fma_col_4x(self._addrs[0], src._addrs[0], n_tiles * n_leaves, scale); return
        comptime for k in range(n_leaves):
            slab_fma_col_4x(self._addrs[k], src._addrs[k], n_tiles, scale)

    @always_inline
    def scale_field[name: StringLiteral](self, scale: Float32):
        _check_field_dtype[Self.T, name, DType.float32]()
        var n_tiles = self.tile_count()
        if n_tiles > 0:
            slab_scale_col_4x(self._addrs[_leaf_index_of[Self.T, name]()], n_tiles, scale)

    @always_inline
    def add_field[name: StringLiteral, U: AnyType, u_name: StringLiteral, so: ImmOrigin](self, src: ReadPlanar[U, so]):
        _check_field_dtype[Self.T, name, DType.float32](); _check_field_dtype[U, u_name, DType.float32]()
        var n_tiles = self.tile_count()
        if n_tiles > 0:
            _add_tiles_4x(Pointer[Float32, Self.origin](unsafe_from_address=Int(self._addrs[_leaf_index_of[Self.T, name]()])), Pointer[Float32, so](unsafe_from_address=Int(src._addrs[_leaf_index_of[U, u_name]()])), n_tiles)

    @always_inline
    def copy_field[name: StringLiteral, U: AnyType, u_name: StringLiteral, so: ImmOrigin](self, src: ReadPlanar[U, so]):
        _check_field_dtype[Self.T, name, DType.float32](); _check_field_dtype[U, u_name, DType.float32]()
        var n_tiles = self.tile_count()
        if n_tiles > 0:
            _copy_tiles_4x(Pointer[Float32, Self.origin](unsafe_from_address=Int(self._addrs[_leaf_index_of[Self.T, name]()])), Pointer[Float32, so](unsafe_from_address=Int(src._addrs[_leaf_index_of[U, u_name]()])), n_tiles)
