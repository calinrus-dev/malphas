"""AoS to planar SoA scatter kernels, specialized per component type."""

from std.benchmark import keep
from std.reflection import reflect
from std.sys import size_of
from ecs.planar_meta import MAX_PLANAR_SOA_LEAVES, PlanarSchema, leaf_dtype_code
from ecs.registry import DTYPE_F32, DTYPE_UNKNOWN
from ecs.slab import align_up_64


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
def _is_leaf_scalar_simd[T: AnyType]() -> Bool:
    comptime if leaf_dtype_code[T]() != DTYPE_UNKNOWN:
        return True
    elif not reflect[T].is_struct():
        return True
    elif reflect[T].field_count() == 1:
        comptime F0 = reflect[T].field_types()[0]
        return not reflect[F0].is_struct()
    else:
        return False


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
def _scatter_val_leaves_rec[T: AnyType](
    val: T,
    leaf_addrs: SIMD[DType.uint64, 16],
    dst_row: Int,
    mut leaf_idx: Int,
):
    comptime if _is_leaf_scalar_simd[T]():
        comptime sz = size_of[T]()
        var src_p = Pointer(to=val).unsafe_bitcast[UInt8]()
        var dst_addr = Int(leaf_addrs[leaf_idx]) + dst_row * sz
        comptime if sz == 4:
            Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=dst_addr)[] = src_p.unsafe_bitcast[UInt32]()[]
        elif sz == 8:
            Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=dst_addr)[] = src_p.unsafe_bitcast[UInt64]()[]
        elif sz == 2:
            Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=dst_addr)[] = src_p.unsafe_bitcast[UInt16]()[]
        elif sz == 1:
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst_addr)[] = src_p[]
        else:
            var dst_p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst_addr)
            for b in range(sz):
                dst_p[unsafe_offset=b] = src_p[unsafe_offset=b]
        leaf_idx += 1
    else:
        comptime n = reflect[T].field_count()
        comptime for i in range(n):
            _scatter_val_leaves_rec(reflect[T].field_ref[i](val), leaf_addrs, dst_row, leaf_idx)


@always_inline
def _scatter_planar_val_row[T: TrivialRegisterPassable](val: T, leaf_addrs: SIMD[DType.uint64, 16], dst_row: Int):
    var lv = val
    var li = 0
    _scatter_val_leaves_rec(lv, leaf_addrs, dst_row, li)
    keep(lv)


@always_inline
def _scatter_planar_aos_row[T: TrivialRegisterPassable](
    src_addr: UInt64,
    leaf_addrs: SIMD[DType.uint64, 16],
    src_idx: Int,
    dst_row: Int,
):
    var row_base = Int(src_addr) + src_idx * size_of[T]()
    comptime n_leaves = min(PlanarSchema[T].LEAF_COUNT, MAX_PLANAR_SOA_LEAVES)
    comptime offs = PlanarSchema[T].leaf_offsets()
    comptime sizes = PlanarSchema[T].leaf_sizes()
    comptime for k in range(n_leaves):
        comptime foff = Int(offs[k])
        comptime sz = Int(sizes[k])
        var dst_addr = Int(leaf_addrs[k]) + dst_row * sz
        var src_p = row_base + foff
        comptime if sz == 4:
            Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=dst_addr)[] = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=src_p)[]
        elif sz == 8:
            Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=dst_addr)[] = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=src_p)[]
        elif sz == 2:
            Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=dst_addr)[] = Pointer[UInt16, ImmAnyOrigin](unsafe_from_address=src_p)[]
        elif sz == 1:
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst_addr)[] = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=src_p)[]
        else:
            var dp = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst_addr)
            var sp = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=src_p)
            for b in range(sz):
                dp[unsafe_offset=b] = sp[unsafe_offset=b]


@always_inline
def _scatter_planar_8_lanes[T: TrivialRegisterPassable](
    src_addr: UInt64,
    leaf_addrs: SIMD[DType.uint64, 16],
    src_idx: Int,
    dst_row: Int,
):
    """Comptime-specialized 8-wide AoS->Planar-SoA transpose for arbitrary user structs."""
    comptime if _is_packed_f32_n[T, 3]():
        var src = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(src_addr))
        var s0 = src_idx * 3
        var a0 = src.unsafe_load[width=8](s0)
        var a1 = src.unsafe_load[width=8](s0 + 8)
        var a2 = src.unsafe_load[width=8](s0 + 16)
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(leaf_addrs[0])).unsafe_store(
            dst_row, a0.shuffle[0, 3, 6, 9, 12, 15, 0, 0](a1).shuffle[0, 1, 2, 3, 4, 5, 10, 13](a2)
        )
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(leaf_addrs[1])).unsafe_store(
            dst_row, a0.shuffle[1, 4, 7, 10, 13, 0, 0, 0](a1).shuffle[0, 1, 2, 3, 4, 8, 11, 14](a2)
        )
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(leaf_addrs[2])).unsafe_store(
            dst_row, a0.shuffle[2, 5, 8, 11, 14, 0, 0, 0](a1).shuffle[0, 1, 2, 3, 4, 9, 12, 15](a2)
        )
    elif _is_packed_f32_n[T, 1]():
        var src = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(src_addr))
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(leaf_addrs[0])).unsafe_store(
            dst_row, src.unsafe_load[width=8](src_idx)
        )
    elif _is_packed_f32_n[T, 2]():
        var src = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(src_addr))
        var s0 = src_idx * 2
        var a0 = src.unsafe_load[width=8](s0)
        var a1 = src.unsafe_load[width=8](s0 + 8)
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(leaf_addrs[0])).unsafe_store(
            dst_row, a0.shuffle[0, 2, 4, 6, 8, 10, 12, 14](a1)
        )
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(leaf_addrs[1])).unsafe_store(
            dst_row, a0.shuffle[1, 3, 5, 7, 9, 11, 13, 15](a1)
        )
    elif _is_packed_f32_n[T, 4]():
        var src = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(src_addr))
        var s0 = src_idx * 4
        var a0 = src.unsafe_load[width=8](s0)
        var a1 = src.unsafe_load[width=8](s0 + 8)
        var a2 = src.unsafe_load[width=8](s0 + 16)
        var a3 = src.unsafe_load[width=8](s0 + 24)
        var xy01 = a0.shuffle[0, 4, 8, 12, 1, 5, 9, 13](a1)
        var xy23 = a2.shuffle[0, 4, 8, 12, 1, 5, 9, 13](a3)
        var zw01 = a0.shuffle[2, 6, 10, 14, 3, 7, 11, 15](a1)
        var zw23 = a2.shuffle[2, 6, 10, 14, 3, 7, 11, 15](a3)
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(leaf_addrs[0])).unsafe_store(
            dst_row, xy01.shuffle[0, 1, 2, 3, 8, 9, 10, 11](xy23)
        )
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(leaf_addrs[1])).unsafe_store(
            dst_row, xy01.shuffle[4, 5, 6, 7, 12, 13, 14, 15](xy23)
        )
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(leaf_addrs[2])).unsafe_store(
            dst_row, zw01.shuffle[0, 1, 2, 3, 8, 9, 10, 11](zw23)
        )
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(leaf_addrs[3])).unsafe_store(
            dst_row, zw01.shuffle[4, 5, 6, 7, 12, 13, 14, 15](zw23)
        )
    else:
        for j in range(8):
            _scatter_planar_aos_row[T](src_addr, leaf_addrs, src_idx + j, dst_row + j)
