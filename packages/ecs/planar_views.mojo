"""Column kernels, and gather and scatter of rows, for planar SoA slabs."""

from std.reflection import reflect
from std.sys import size_of
from std.sys.intrinsics import prefetch, PrefetchOptions
from math.vec import TILE_WIDTH, TileF32
from ecs.slab import (
    SlabHeader,
    align_up_64,
    slab_header,
    slab_blob_col_addr,
)
from ecs.archetype import Archetype
from ecs.world_memory import copy_leaf


@always_inline
def _leaf_ptr[dt: DType, origin: Origin](addrs: SIMD[DType.uint64, 16], leaf: Int) -> Pointer[Scalar[dt], origin]:
    """Column of one leaf, as an offset from leaf 0: a pointer made from an address tests for null each time."""
    var base = Pointer[UInt8, origin](unsafe_from_address=Int(addrs[0]))
    return base.unsafe_offset(Int(addrs[leaf] - addrs[0])).unsafe_bitcast[Scalar[dt]]()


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
