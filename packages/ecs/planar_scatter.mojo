"""AoS to planar SoA scatter kernels, specialized per component type."""

from std.sys import size_of
from ecs.planar_meta import MAX_PLANAR_SOA_LEAVES, PlanarSchema
from ecs.planar_views import _leaf_ptr
from ecs.registry import DTYPE_F32
from ecs.slab import align_up_64
from ecs.world_memory import copy_leaf


@always_inline
def _is_packed_f32_n[T: AnyType, N: Int]() -> Bool:
    comptime if size_of[T]() != N * 4 or PlanarSchema[T].LEAF_COUNT != N:
        return False
    comptime dts = PlanarSchema[T].leaf_dtypes()
    comptime offs = PlanarSchema[T].leaf_offsets()
    comptime for k in range(N):
        comptime if dts[k] != DTYPE_F32 or Int(offs[k]) != k * 4:
            return False
    return True


@always_inline
def _resolve_planar_leaves[T: AnyType](slot_base: UInt64, cap: Int, stride_4b: Int) -> SIMD[DType.uint64, 16]:
    var addrs = SIMD[DType.uint64, 16](0)
    var cur = slot_base
    comptime sizes = PlanarSchema[T].leaf_sizes()
    comptime n_leaves = min(PlanarSchema[T].LEAF_COUNT, MAX_PLANAR_SOA_LEAVES)
    comptime for k in range(n_leaves):
        addrs[k] = cur
        comptime lsz = Int(sizes[k])
        comptime if lsz == 4:
            cur += UInt64(stride_4b)
        else:
            cur += UInt64(align_up_64(cap * lsz))
    return addrs


@always_inline
def _source_row[T: AnyType](src_addr: UInt64, row: Int) -> Pointer[T, ImmAnyOrigin]:
    """One struct of the array that a caller spawns from."""
    return Pointer[T, ImmAnyOrigin](unsafe_from_address=Int(src_addr)).unsafe_offset(row)


@always_inline
def _scatter_planar_aos_row[T: TrivialRegisterPassable](
    src_addr: UInt64,
    leaf_addrs: SIMD[DType.uint64, 16],
    src_idx: Int,
    dst_row: Int,
):
    var src = _source_row[T](src_addr, src_idx).unsafe_bitcast[UInt8]()
    comptime n_leaves = min(PlanarSchema[T].LEAF_COUNT, MAX_PLANAR_SOA_LEAVES)
    comptime offs = PlanarSchema[T].leaf_offsets()
    comptime sizes = PlanarSchema[T].leaf_sizes()
    comptime for k in range(n_leaves):
        comptime sz = Int(sizes[k])
        copy_leaf[sz](
            _leaf_ptr[DType.uint8, MutUntrackedOrigin](leaf_addrs, k).unsafe_offset(dst_row * sz), src.unsafe_offset(Int(offs[k]))
        )


@always_inline
def _store_lanes(leaf_addrs: SIMD[DType.uint64, 16], leaf: Int, row: Int, v: SIMD[DType.float32, 8]):
    _leaf_ptr[DType.float32, MutUntrackedOrigin](leaf_addrs, leaf).unsafe_store(row, v)


@always_inline
def _scatter_planar_8_lanes[T: TrivialRegisterPassable](
    src_addr: UInt64,
    leaf_addrs: SIMD[DType.uint64, 16],
    src_idx: Int,
    dst_row: Int,
):
    """Comptime-specialized 8-wide AoS->Planar-SoA transpose for arbitrary user structs."""
    comptime if _is_packed_f32_n[T, 3]():
        var src = _source_row[T](src_addr, src_idx).unsafe_bitcast[Float32]()
        var a0 = src.unsafe_load[width=8](0)
        var a1 = src.unsafe_load[width=8](8)
        var a2 = src.unsafe_load[width=8](16)
        _store_lanes(leaf_addrs, 0, dst_row, a0.shuffle[0, 3, 6, 9, 12, 15, 0, 0](a1).shuffle[0, 1, 2, 3, 4, 5, 10, 13](a2))
        _store_lanes(leaf_addrs, 1, dst_row, a0.shuffle[1, 4, 7, 10, 13, 0, 0, 0](a1).shuffle[0, 1, 2, 3, 4, 8, 11, 14](a2))
        _store_lanes(leaf_addrs, 2, dst_row, a0.shuffle[2, 5, 8, 11, 14, 0, 0, 0](a1).shuffle[0, 1, 2, 3, 4, 9, 12, 15](a2))
    elif _is_packed_f32_n[T, 1]():
        var src = _source_row[T](src_addr, src_idx).unsafe_bitcast[Float32]()
        _store_lanes(leaf_addrs, 0, dst_row, src.unsafe_load[width=8](0))
    elif _is_packed_f32_n[T, 2]():
        var src = _source_row[T](src_addr, src_idx).unsafe_bitcast[Float32]()
        var a0 = src.unsafe_load[width=8](0)
        var a1 = src.unsafe_load[width=8](8)
        _store_lanes(leaf_addrs, 0, dst_row, a0.shuffle[0, 2, 4, 6, 8, 10, 12, 14](a1))
        _store_lanes(leaf_addrs, 1, dst_row, a0.shuffle[1, 3, 5, 7, 9, 11, 13, 15](a1))
    elif _is_packed_f32_n[T, 4]():
        var src = _source_row[T](src_addr, src_idx).unsafe_bitcast[Float32]()
        var a0 = src.unsafe_load[width=8](0)
        var a1 = src.unsafe_load[width=8](8)
        var a2 = src.unsafe_load[width=8](16)
        var a3 = src.unsafe_load[width=8](24)
        var xy01 = a0.shuffle[0, 4, 8, 12, 1, 5, 9, 13](a1)
        var xy23 = a2.shuffle[0, 4, 8, 12, 1, 5, 9, 13](a3)
        var zw01 = a0.shuffle[2, 6, 10, 14, 3, 7, 11, 15](a1)
        var zw23 = a2.shuffle[2, 6, 10, 14, 3, 7, 11, 15](a3)
        _store_lanes(leaf_addrs, 0, dst_row, xy01.shuffle[0, 1, 2, 3, 8, 9, 10, 11](xy23))
        _store_lanes(leaf_addrs, 1, dst_row, xy01.shuffle[4, 5, 6, 7, 12, 13, 14, 15](xy23))
        _store_lanes(leaf_addrs, 2, dst_row, zw01.shuffle[0, 1, 2, 3, 8, 9, 10, 11](zw23))
        _store_lanes(leaf_addrs, 3, dst_row, zw01.shuffle[4, 5, 6, 7, 12, 13, 14, 15](zw23))
    else:
        for j in range(8):
            _scatter_planar_aos_row[T](src_addr, leaf_addrs, src_idx + j, dst_row + j)
