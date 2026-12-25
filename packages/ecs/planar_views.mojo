"""Zero-overhead slab tile and per-leaf planar SoA column views."""

from std.reflection import reflect
from std.sys import size_of
from std.sys.intrinsics import prefetch, PrefetchOptions
from math.vec import TILE_WIDTH, TileF32
from ecs.slab import (
    SlabHeader,
    align_up_64,
    slab_header,
    slab_blob_col_addr,
    cold_slab_col_addr,
)
from ecs.archetype import Archetype
from ecs.world_memory import copy_leaf


@always_inline
def _leaf_ptr[dt: DType, origin: Origin](addrs: SIMD[DType.uint64, 16], leaf: Int) -> Pointer[Scalar[dt], origin]:
    """Column of one leaf, as an offset from leaf 0: a pointer made from an address tests for null each time."""
    var base = Pointer[UInt8, origin](unsafe_from_address=Int(addrs[0]))
    return base.unsafe_offset(Int(addrs[leaf] - addrs[0])).unsafe_bitcast[Scalar[dt]]()


@fieldwise_init
struct SoATileView(TrivialRegisterPassable):
    """Zero-overhead typed/SIMD view over a 64B-aligned hot AoS or cold sibling chunk column."""
    var slab_addr: UInt64
    var col_base_addr: UInt64
    var elem_bytes: UInt32
    var entity_count: UInt32

    @always_inline
    def is_valid(self) -> Bool:
        return self.col_base_addr != 0 and self.entity_count > 0

    @always_inline
    def full_tiles(self) -> Int:
        return Int(self.entity_count) >> 3

    @always_inline
    def load_f32_tile(self, tile_idx: Int, field_byte_off: Int = 0) -> TileF32:
        return slab_load_blob_f32_tile(
            self.col_base_addr, Int(self.elem_bytes), tile_idx * TILE_WIDTH, field_byte_off
        )

    @always_inline
    def store_f32_tile(self, tile_idx: Int, v: TileF32, field_byte_off: Int = 0):
        slab_store_blob_f32_tile(
            self.col_base_addr, Int(self.elem_bytes), tile_idx * TILE_WIDTH, v, field_byte_off
        )

    @always_inline
    def load_f32(self, row: Int, field_byte_off: Int = 0) -> Float32:
        return self.ptr_at[Float32](row, field_byte_off)[]

    @always_inline
    def store_f32(self, row: Int, val: Float32, field_byte_off: Int = 0):
        self.ptr_at[Float32](row, field_byte_off)[] = val

    @always_inline
    def ptr_at[T: AnyType](self, row: Int, field_byte_off: Int = 0) -> Pointer[T, MutUntrackedOrigin]:
        return _blob_field(self.col_base_addr, Int(self.elem_bytes), row, field_byte_off).unsafe_bitcast[T]()


@fieldwise_init
struct PlanarView[T: AnyType](TrivialRegisterPassable):
    """
    Zero-overhead per-field 64B-aligned planar SoA view over a STORAGE_TABLE_PLANAR_SOA column.
    Exposes direct 64B-aligned Pointer[Scalar[dt], MutUntrackedOrigin] per leaf field for
    single-instruction AVX2 W=8 SIMD sweeps on arbitrary user structs.
    """
    var slab_addr: UInt64
    var slot_base_addr: UInt64
    var entity_capacity: UInt32
    var entity_count: UInt32
    var leaf_col_addrs: SIMD[DType.uint64, 16]

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, SIMD[DType.uint64, 16](0))

    @always_inline
    def is_valid(self) -> Bool:
        return self.slot_base_addr != 0 and self.entity_count > 0

    @always_inline
    def full_tiles(self) -> Int:
        return Int(self.entity_count) >> 3

    @always_inline
    def col_ptr[dt: DType](self, leaf_idx: Int) -> Pointer[Scalar[dt], MutUntrackedOrigin]:
        return _leaf_ptr[dt, MutUntrackedOrigin](self.leaf_col_addrs, leaf_idx)

    @always_inline
    def col_f32(self, leaf_idx: Int) -> Pointer[Float32, MutUntrackedOrigin]:
        return self.col_ptr[DType.float32](leaf_idx)

    @always_inline
    def col_u32(self, leaf_idx: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
        return self.col_ptr[DType.uint32](leaf_idx)

    @always_inline
    def col_i32(self, leaf_idx: Int) -> Pointer[Int32, MutUntrackedOrigin]:
        return self.col_ptr[DType.int32](leaf_idx)

    @always_inline
    def load_f32_tile(self, leaf_idx: Int, tile_idx: Int) -> TileF32:
        return self.col_f32(leaf_idx).unsafe_load[width=TILE_WIDTH](tile_idx * TILE_WIDTH)

    @always_inline
    def store_f32_tile(self, leaf_idx: Int, tile_idx: Int, v: TileF32):
        self.col_f32(leaf_idx).unsafe_store(tile_idx * TILE_WIDTH, v)

    @always_inline
    def load_tile[dt: DType, W: Int = TILE_WIDTH](self, leaf_idx: Int, tile_idx: Int) -> SIMD[dt, W]:
        return self.col_ptr[dt](leaf_idx).unsafe_load[width=W](tile_idx * W)

    @always_inline
    def store_tile[dt: DType, W: Int = TILE_WIDTH](self, leaf_idx: Int, tile_idx: Int, v: SIMD[dt, W]):
        self.col_ptr[dt](leaf_idx).unsafe_store(tile_idx * W, v)


@always_inline
def _blob_field(col_base_addr: UInt64, elem_bytes: Int, row: Int, field_byte_off: Int) -> Pointer[UInt8, MutUntrackedOrigin]:
    """A field in one row of a column whose values have a size known at run time."""
    return Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(col_base_addr)).unsafe_offset(row * elem_bytes + field_byte_off)


@always_inline
def slab_load_blob_f32_tile(
    col_base_addr: UInt64,
    elem_bytes: Int,
    row_start: Int,
    field_byte_off: Int = 0,
) -> TileF32:
    """Loads a W=8 Float32 SIMD tile from a 64B-aligned blob column (contiguous AVX2 when elem_bytes == 4)."""
    var first = _blob_field(col_base_addr, elem_bytes, row_start, field_byte_off)
    if elem_bytes == 4:
        return first.unsafe_bitcast[Float32]().unsafe_load[width=TILE_WIDTH](0)
    var out = TileF32(0.0)
    comptime for lane in range(TILE_WIDTH):
        out[lane] = first.unsafe_offset(lane * elem_bytes).unsafe_bitcast[Float32]()[]
    return out


@always_inline
def slab_store_blob_f32_tile(
    col_base_addr: UInt64,
    elem_bytes: Int,
    row_start: Int,
    v: TileF32,
    field_byte_off: Int = 0,
):
    """Stores a W=8 Float32 SIMD tile to a 64B-aligned blob column (contiguous AVX2 when elem_bytes == 4)."""
    var first = _blob_field(col_base_addr, elem_bytes, row_start, field_byte_off)
    if elem_bytes == 4:
        first.unsafe_bitcast[Float32]().unsafe_store(0, v)
        return
    comptime for lane in range(TILE_WIDTH):
        first.unsafe_offset(lane * elem_bytes).unsafe_bitcast[Float32]()[] = v[lane]


@always_inline
def ecs_arch_blob_view(arch: Archetype, slab_addr: UInt64, comp_id: Int) -> SoATileView:
    """Returns a zero-overhead SoATileView into hot AoS column `comp_id` of `slab_addr`."""
    var slot = arch.find_blob_slot(UInt8(comp_id))
    if slot < 0 or slab_addr == 0:
        return SoATileView(0, 0, 0, 0)
    var h = slab_header(slab_addr)[]
    var addr = slab_blob_col_addr(slab_addr, h, slot, arch.blob_elem_sizes, arch.blob_planar_mask)
    var is_planar = ((arch.blob_planar_mask >> UInt32(slot)) & 1) != 0
    var eb = UInt32(4) if is_planar else UInt32(arch.blob_elem_sizes[slot])
    return SoATileView(slab_addr, addr, eb, UInt32(h.entity_count))


@always_inline
def ecs_arch_cold_view(arch: Archetype, slab_addr: UInt64, comp_id: Int) -> SoATileView:
    """Returns a zero-overhead SoATileView into cold sibling column `comp_id` of `slab_addr` (0 if untouched)."""
    var slot = arch.find_cold_slot(UInt8(comp_id))
    if slot < 0 or slab_addr == 0:
        return SoATileView(0, 0, 0, 0)
    var h = slab_header(slab_addr)[]
    if h.cold_slab_ptr == 0:
        return SoATileView(slab_addr, 0, UInt32(arch.cold_blob_elem_sizes[slot]), UInt32(h.entity_count))
    var addr = cold_slab_col_addr(h.cold_slab_ptr, Int(h.entity_capacity), slot, arch.cold_blob_elem_sizes)
    return SoATileView(slab_addr, addr, UInt32(arch.cold_blob_elem_sizes[slot]), UInt32(h.entity_count))


# =========================================================================
# Generic Planar SoA AVX2 Kernels & Slab-Boundary Prefetch (Zero COL_* Hardcoding)
# =========================================================================
@always_inline
def slab_prefetch_planar_rw(next_slab_addr: UInt64, write_off: Int, read_off: Int = -1):
    """Exact-offset slab-boundary prefetch: hides L3 latency & RFO stalls on arbitrary planar slabs."""
    if next_slab_addr == 0:
        return
    var np = slab_header(next_slab_addr).unsafe_bitcast[UInt8]()
    comptime PF_R = PrefetchOptions().for_read().high_locality().to_data_cache()
    comptime PF_W = PrefetchOptions().for_write().high_locality().to_data_cache()
    prefetch[PF_R](np)
    if write_off >= 0:
        prefetch[PF_W](np.unsafe_offset(write_off))
        prefetch[PF_W](np.unsafe_offset(write_off + 64))
        prefetch[PF_W](np.unsafe_offset(write_off + 128))
        prefetch[PF_W](np.unsafe_offset(write_off + 192))
    if read_off >= 0:
        prefetch[PF_R](np.unsafe_offset(read_off))
        prefetch[PF_R](np.unsafe_offset(read_off + 64))
        prefetch[PF_R](np.unsafe_offset(read_off + 128))
        prefetch[PF_R](np.unsafe_offset(read_off + 192))


@always_inline
def slab_fma_col_4x[do: MutOrigin, so: ImmOrigin](
    dst_in: Pointer[Float32, do], src_in: Pointer[Float32, so], n_tiles: Int, scale: Float32
):
    """4x-unrolled base-only AVX2 FMA over any 64B-aligned Float32 planar column."""
    var dst = dst_in
    var src = src_in
    var vdt = TileF32(scale)
    var rem = n_tiles
    while rem >= 4:
        var v0 = src.unsafe_load[width=TILE_WIDTH](0)
        var v1 = src.unsafe_load[width=TILE_WIDTH](TILE_WIDTH)
        var v2 = src.unsafe_load[width=TILE_WIDTH](2 * TILE_WIDTH)
        var v3 = src.unsafe_load[width=TILE_WIDTH](3 * TILE_WIDTH)
        var p0 = dst.unsafe_load[width=TILE_WIDTH](0)
        var p1 = dst.unsafe_load[width=TILE_WIDTH](TILE_WIDTH)
        var p2 = dst.unsafe_load[width=TILE_WIDTH](2 * TILE_WIDTH)
        var p3 = dst.unsafe_load[width=TILE_WIDTH](3 * TILE_WIDTH)
        dst.unsafe_store(0, v0.fma(vdt, p0))
        dst.unsafe_store(TILE_WIDTH, v1.fma(vdt, p1))
        dst.unsafe_store(2 * TILE_WIDTH, v2.fma(vdt, p2))
        dst.unsafe_store(3 * TILE_WIDTH, v3.fma(vdt, p3))
        dst = dst.unsafe_offset(4 * TILE_WIDTH)
        src = src.unsafe_offset(4 * TILE_WIDTH)
        rem -= 4
    while rem > 0:
        dst.unsafe_store(0, src.unsafe_load[width=TILE_WIDTH](0).fma(vdt, dst.unsafe_load[width=TILE_WIDTH](0)))
        dst = dst.unsafe_offset(TILE_WIDTH)
        src = src.unsafe_offset(TILE_WIDTH)
        rem -= 1


@always_inline
def slab_scale_col_4x[do: MutOrigin](dst_in: Pointer[Float32, do], n_tiles: Int, scale: Float32):
    """4x-unrolled base-only AVX2 multiply over any 64B-aligned Float32 planar column."""
    var dst = dst_in
    var vs = TileF32(scale)
    var rem = n_tiles
    while rem >= 4:
        dst.unsafe_store(0, dst.unsafe_load[width=TILE_WIDTH](0) * vs)
        dst.unsafe_store(TILE_WIDTH, dst.unsafe_load[width=TILE_WIDTH](TILE_WIDTH) * vs)
        dst.unsafe_store(2 * TILE_WIDTH, dst.unsafe_load[width=TILE_WIDTH](2 * TILE_WIDTH) * vs)
        dst.unsafe_store(3 * TILE_WIDTH, dst.unsafe_load[width=TILE_WIDTH](3 * TILE_WIDTH) * vs)
        dst = dst.unsafe_offset(4 * TILE_WIDTH)
        rem -= 4
    while rem > 0:
        dst.unsafe_store(0, dst.unsafe_load[width=TILE_WIDTH](0) * vs)
        dst = dst.unsafe_offset(TILE_WIDTH)
        rem -= 1


# =========================================================================
# Zero-Spill Comptime Planar Row Gather & Scatter (Direct Pointer Offsets)
# =========================================================================
@always_inline
def _planar_is_scalar_leaf[T: AnyType]() -> Bool:
    comptime if not reflect[T].is_struct():
        return True
    elif reflect[T].field_count() == 1:
        comptime F0 = reflect[T].field_types()[0]
        return not reflect[F0].is_struct()
    else:
        return False


@always_inline
def planar_is_all_4b[T: AnyType]() -> Bool:
    """Compile-time check: every scalar leaf of T is exactly 4 bytes (uniform_4b fast path)."""
    comptime if _planar_is_scalar_leaf[T]():
        return size_of[T]() == 4
    else:
        comptime n = reflect[T].field_count()
        comptime if n == 0:
            return False
        comptime for i in range(n):
            comptime if not planar_is_all_4b[reflect[T].field_types()[i]]():
                return False
        return True


@always_inline
def _gather_strided_leaves[T: AnyType](
    mut dst: T, mut bp: Pointer[UInt8, ImmAnyOrigin], cap: Int, stride_4b: Int, row: Int
):
    comptime if _planar_is_scalar_leaf[T]():
        comptime sz = size_of[T]()
        copy_leaf[sz](Pointer(to=dst).unsafe_bitcast[UInt8](), bp.unsafe_offset(row * sz))
        bp = bp.unsafe_offset(stride_4b if sz == 4 else align_up_64(cap * sz))
    else:
        comptime n = reflect[T].field_count()
        comptime for i in range(n):
            _gather_strided_leaves(reflect[T].field_ref[i](dst), bp, cap, stride_4b, row)


@always_inline
def planar_gather_strided[T: Copyable & Deinitable](base_addr: Int, cap: Int, stride_4b: Int, row: Int) -> T:
    """Zero-spill comptime gather for arbitrary 1B/2B/4B/8B planar structs."""
    var slot = Array[T, 1](uninitialized=True)
    var bp = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=base_addr)
    _gather_strided_leaves(slot.unsafe_ptr()[], bp, cap, stride_4b, row)
    var out = slot.unsafe_ptr()[].copy()
    return out^


@always_inline
def planar_gather_uniform_4b[T: Copyable & Deinitable](base_addr: Int, stride_4b: Int, row: Int) -> T:
    """`planar_gather_strided` for a struct with only 4-byte leaves, where the capacity does not matter."""
    return planar_gather_strided[T](base_addr, 0, stride_4b, row)


@always_inline
def _scatter_strided_leaves[T: AnyType](
    val: T, mut bp: Pointer[UInt8, MutUntrackedOrigin], cap: Int, stride_4b: Int, row: Int
):
    comptime if _planar_is_scalar_leaf[T]():
        comptime sz = size_of[T]()
        copy_leaf[sz](bp.unsafe_offset(row * sz), Pointer(to=val).unsafe_bitcast[UInt8]())
        bp = bp.unsafe_offset(stride_4b if sz == 4 else align_up_64(cap * sz))
    else:
        comptime n = reflect[T].field_count()
        comptime for i in range(n):
            _scatter_strided_leaves(reflect[T].field_ref[i](val), bp, cap, stride_4b, row)


@always_inline
def planar_scatter_strided[T: AnyType](val: T, base_addr: Int, cap: Int, stride_4b: Int, row: Int):
    """Zero-spill comptime scatter for arbitrary 1B/2B/4B/8B planar structs."""
    var bp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=base_addr)
    _scatter_strided_leaves(val, bp, cap, stride_4b, row)


@always_inline
def planar_scatter_uniform_4b[T: AnyType](val: T, base_addr: Int, stride_4b: Int, row: Int):
    """`planar_scatter_strided` for a struct with only 4-byte leaves, where the capacity does not matter."""
    planar_scatter_strided[T](val, base_addr, 0, stride_4b, row)


@always_inline
def planar_slot_base_addr(
    slab: UInt64,
    hdr_p: Pointer[SlabHeader, MutUntrackedOrigin],
    arch_p: Pointer[Archetype, MutUntrackedOrigin],
    slot: Int,
    stride_4b: Int,
    col0_bytes: Int,
) -> Int:
    """Computes byte base of hot planar slot without copying the 128B SlabHeader."""
    if slot == 0 and hdr_p[].active_col_mask == 0:
        return Int(slab) + col0_bytes
    if arch_p[].uniform_4b_leaf_count > 0 and hdr_p[].active_col_mask == 0:
        var leaf_off = 0
        for s in range(slot):
            leaf_off += ((Int(arch_p[].blob_elem_sizes[s]) >> 12) & 0xF) + 1
        return Int(slab) + col0_bytes + leaf_off * stride_4b
    return Int(slab_blob_col_addr(slab, hdr_p[], slot, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask))


@always_inline
def planar_write_slot_val[T: AnyType](
    val: T,
    slab: UInt64,
    hdr_p: Pointer[SlabHeader, MutUntrackedOrigin],
    arch_p: Pointer[Archetype, MutUntrackedOrigin],
    slot: Int,
    stride_4b: Int,
    col0_bytes: Int,
    row: Int,
):
    """Writes one planar struct directly into hot slot `slot` at `row` using the fastest leaf stride."""
    var base = planar_slot_base_addr(slab, hdr_p, arch_p, slot, stride_4b, col0_bytes)
    comptime if planar_is_all_4b[T]():
        if arch_p[].uniform_4b_leaf_count > 0:
            planar_scatter_uniform_4b[T](val, base, stride_4b, row)
            return
    planar_scatter_strided[T](val, base, Int(hdr_p[].entity_capacity), stride_4b, row)


# =========================================================================
# 4x-Unrolled Base-Only AVX2 Column Kernels (Zero Bounds-Check Overhead)
# =========================================================================
@always_inline
def _add_tiles_4x[do: MutOrigin, so: ImmOrigin](
    dst_in: Pointer[Float32, do], src_in: Pointer[Float32, so], n_tiles: Int
):
    var dst = dst_in; var src = src_in; var rem = n_tiles
    while rem >= 4:
        dst.unsafe_store(0, dst.unsafe_load[width=TILE_WIDTH](0) + src.unsafe_load[width=TILE_WIDTH](0))
        dst.unsafe_store(TILE_WIDTH, dst.unsafe_load[width=TILE_WIDTH](TILE_WIDTH) + src.unsafe_load[width=TILE_WIDTH](TILE_WIDTH))
        dst.unsafe_store(2 * TILE_WIDTH, dst.unsafe_load[width=TILE_WIDTH](2 * TILE_WIDTH) + src.unsafe_load[width=TILE_WIDTH](2 * TILE_WIDTH))
        dst.unsafe_store(3 * TILE_WIDTH, dst.unsafe_load[width=TILE_WIDTH](3 * TILE_WIDTH) + src.unsafe_load[width=TILE_WIDTH](3 * TILE_WIDTH))
        dst = dst.unsafe_offset(4 * TILE_WIDTH); src = src.unsafe_offset(4 * TILE_WIDTH); rem -= 4
    while rem > 0:
        dst.unsafe_store(0, dst.unsafe_load[width=TILE_WIDTH](0) + src.unsafe_load[width=TILE_WIDTH](0))
        dst = dst.unsafe_offset(TILE_WIDTH); src = src.unsafe_offset(TILE_WIDTH); rem -= 1


@always_inline
def _copy_tiles_4x[do: MutOrigin, so: ImmOrigin](
    dst_in: Pointer[Float32, do], src_in: Pointer[Float32, so], n_tiles: Int
):
    var dst = dst_in; var src = src_in; var rem = n_tiles
    while rem >= 4:
        dst.unsafe_store(0, src.unsafe_load[width=TILE_WIDTH](0))
        dst.unsafe_store(TILE_WIDTH, src.unsafe_load[width=TILE_WIDTH](TILE_WIDTH))
        dst.unsafe_store(2 * TILE_WIDTH, src.unsafe_load[width=TILE_WIDTH](2 * TILE_WIDTH))
        dst.unsafe_store(3 * TILE_WIDTH, src.unsafe_load[width=TILE_WIDTH](3 * TILE_WIDTH))
        dst = dst.unsafe_offset(4 * TILE_WIDTH); src = src.unsafe_offset(4 * TILE_WIDTH); rem -= 4
    while rem > 0:
        dst.unsafe_store(0, src.unsafe_load[width=TILE_WIDTH](0))
        dst = dst.unsafe_offset(TILE_WIDTH); src = src.unsafe_offset(TILE_WIDTH); rem -= 1


@always_inline
def fma_col_4x[do: MutOrigin, so: ImmOrigin](dst: Span[Float32, do], src: Span[Float32, so], scale: Float32):
    """Bounds-safe 4x-unrolled AVX2 FMA (`dst[i] += src[i] * scale`) over tracked Spans."""
    var n = min(len(dst), len(src)); var full = n >> 3
    if full > 0:
        slab_fma_col_4x(dst.unsafe_ptr(), src.unsafe_ptr(), full, scale)
    for i in range(full * TILE_WIDTH, n):
        dst[i] += src[i] * scale


@always_inline
def scale_col_4x[do: MutOrigin](dst: Span[Float32, do], scale: Float32):
    """Bounds-safe 4x-unrolled AVX2 multiply (`dst[i] *= scale`) over a tracked Span."""
    var n = len(dst); var full = n >> 3
    if full > 0:
        slab_scale_col_4x(dst.unsafe_ptr(), full, scale)
    for i in range(full * TILE_WIDTH, n):
        dst[i] *= scale


@always_inline
def add_col_4x[do: MutOrigin, so: ImmOrigin](dst: Span[Float32, do], src: Span[Float32, so]):
    """Bounds-safe 4x-unrolled AVX2 add (`dst[i] += src[i]`) over tracked Spans."""
    var n = min(len(dst), len(src)); var full = n >> 3
    if full > 0:
        _add_tiles_4x(dst.unsafe_ptr(), src.unsafe_ptr(), full)
    for i in range(full * TILE_WIDTH, n):
        dst[i] += src[i]


@always_inline
def copy_col_4x[do: MutOrigin, so: ImmOrigin](dst: Span[Float32, do], src: Span[Float32, so]):
    """Bounds-safe 4x-unrolled AVX2 copy (`dst[i] = src[i]`) over tracked Spans."""
    var n = min(len(dst), len(src)); var full = n >> 3
    if full > 0:
        _copy_tiles_4x(dst.unsafe_ptr(), src.unsafe_ptr(), full)
    for i in range(full * TILE_WIDTH, n):
        dst[i] = src[i]
