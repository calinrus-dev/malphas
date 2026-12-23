"""SIMD bulk entity-record and AoS->SoA transpose kernels for ECS batch spawners."""

from std.benchmark import keep
from std.reflection import reflect
from std.sys import size_of
from math.vec import TILE_WIDTH
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.archetype import (
    INVALID_ENTITY, OBS_ON_ADD,
    Archetype, EntityRecord, entity_generation, entity_index, make_depth_alive,
)
from ecs.registry import CompMask256, DTYPE_F32, DTYPE_UNKNOWN
from ecs.slab import (
    SLAB_SMALL_BYTES, SLAB_LARGE_BYTES, CHUNK_TIER_0_TILES, CHUNK_TIER_1_TILES, CHUNK_TIER_2_TILES,
    SlabHeader, align_up_64, slab_blob_col_addr, slab_col0_block, slab_col_entity_ids, slab_header,
)
from ecs.slab_ops import slab_mark_all_slots
from ecs.planar_meta import MAX_PLANAR_SOA_LEAVES, PlanarSchema, leaf_dtype_code
from ecs.world_core import EcsWorld, _alloc_entity_handle, _fire_entity_callbacks, _has_callbacks, ecs_is_alive
from ecs.world_arena import _find_or_create_archetype_256
from ecs.world_chunk import _ensure_slab_capacity


@always_inline
def _write_ents_8wide(
    ents: Pointer[EntityRecord, MutUntrackedOrigin],
    eids_p: Pointer[UInt64, MutUntrackedOrigin],
    out_eids: Pointer[UInt64, MutUntrackedOrigin],
    has_out: Bool,
    slab: UInt64,
    base_eidx: Int,
    start_row: Int,
    spawned: Int,
    batch: Int,
    a16: UInt16,
    col0_blk: UInt8,
    da: UInt8,
):
    comptime assert size_of[EntityRecord]() == 16, "EntityRecord must be 16 bytes for SIMD batch store"
    var ents_u64 = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ents))
    var base_meta = UInt64(a16) | (UInt64(col0_blk) << 48) | (UInt64(da) << 56)
    var step2 = SIMD[DType.uint64, 4](0, UInt64(2) << 16, 0, UInt64(2) << 16)
    var step4 = SIMD[DType.uint64, 4](0, UInt64(4) << 16, 0, UInt64(4) << 16)
    var step8 = SIMD[DType.uint64, 4](0, UInt64(8) << 16, 0, UInt64(8) << 16)
    var rec0 = SIMD[DType.uint64, 4](
        slab, base_meta | (UInt64(start_row) << 16),
        slab, base_meta | (UInt64(start_row + 1) << 16),
    )
    var rec1 = rec0 + step2
    var rec2 = rec0 + step4
    var rec3 = rec1 + step4
    var ve0 = SIMD[DType.uint64, 4](UInt64(base_eidx)) + SIMD[DType.uint64, 4](0, 1, 2, 3)
    var ve1 = ve0 + SIMD[DType.uint64, 4](4)
    var vstep8 = SIMD[DType.uint64, 4](8)
    var ke = 0
    if has_out:
        while ke + 8 <= batch:
            eids_p.unsafe_store(start_row + ke, ve0)
            eids_p.unsafe_store(start_row + ke + 4, ve1)
            out_eids.unsafe_store(spawned + ke, ve0)
            out_eids.unsafe_store(spawned + ke + 4, ve1)
            var eu = (base_eidx + ke) << 1
            ents_u64.unsafe_store(eu, rec0)
            ents_u64.unsafe_store(eu + 4, rec1)
            ents_u64.unsafe_store(eu + 8, rec2)
            ents_u64.unsafe_store(eu + 12, rec3)
            ve0 += vstep8
            ve1 += vstep8
            rec0 += step8
            rec1 += step8
            rec2 += step8
            rec3 += step8
            ke += 8
    else:
        while ke + 8 <= batch:
            eids_p.unsafe_store(start_row + ke, ve0)
            eids_p.unsafe_store(start_row + ke + 4, ve1)
            var eu = (base_eidx + ke) << 1
            ents_u64.unsafe_store(eu, rec0)
            ents_u64.unsafe_store(eu + 4, rec1)
            ents_u64.unsafe_store(eu + 8, rec2)
            ents_u64.unsafe_store(eu + 12, rec3)
            ve0 += vstep8
            ve1 += vstep8
            rec0 += step8
            rec1 += step8
            rec2 += step8
            rec3 += step8
            ke += 8
    while ke < batch:
        var eidx = base_eidx + ke
        var row = start_row + ke
        eids_p[unsafe_offset=row] = UInt64(eidx)
        if has_out:
            out_eids[unsafe_offset=spawned + ke] = UInt64(eidx)
        ents[unsafe_offset=eidx] = EntityRecord(slab, a16, UInt16(row), 0, col0_blk, da)
        ke += 1


@always_inline
def _transpose_vec3_aos_to_soa(
    src: Pointer[Float32, MutUntrackedOrigin],
    dx: Pointer[Float32, MutUntrackedOrigin],
    dy: Pointer[Float32, MutUntrackedOrigin],
    dz: Pointer[Float32, MutUntrackedOrigin],
    base_i: Int,
    start_row: Int,
    batch: Int,
):
    var k = 0
    while k + 8 <= batch:
        var s0 = base_i + k * 3
        var a0 = src.unsafe_load[width=8](s0)
        var a1 = src.unsafe_load[width=8](s0 + 8)
        var a2 = src.unsafe_load[width=8](s0 + 16)
        var r = start_row + k
        dx.unsafe_store(r, a0.shuffle[0, 3, 6, 9, 12, 15, 0, 0](a1).shuffle[0, 1, 2, 3, 4, 5, 10, 13](a2))
        dy.unsafe_store(r, a0.shuffle[1, 4, 7, 10, 13, 0, 0, 0](a1).shuffle[0, 1, 2, 3, 4, 8, 11, 14](a2))
        dz.unsafe_store(r, a0.shuffle[2, 5, 8, 11, 14, 0, 0, 0](a1).shuffle[0, 1, 2, 3, 4, 9, 12, 15](a2))
        k += 8
    while k < batch:
        var r = start_row + k
        var s3 = base_i + k * 3
        dx[unsafe_offset=r] = src[unsafe_offset=s3]
        dy[unsafe_offset=r] = src[unsafe_offset=s3 + 1]
        dz[unsafe_offset=r] = src[unsafe_offset=s3 + 2]
        k += 1


@always_inline
def _spawn_pv_fused_8wide(
    ents: Pointer[EntityRecord, MutUntrackedOrigin],
    eids_p: Pointer[UInt64, MutUntrackedOrigin],
    out_eids: Pointer[UInt64, MutUntrackedOrigin],
    pos_in: Pointer[Float32, MutUntrackedOrigin],
    vel_in: Pointer[Float32, MutUntrackedOrigin],
    slab: UInt64,
    p_base: Int,
    p_st: Int,
    base_eidx: Int,
    start_row: Int,
    spawned: Int,
    batch: Int,
    a16: UInt16,
    col0_blk: UInt8,
    da: UInt8,
):
    """Single-pass L1-resident 8-wide fused entity-record + Pos/Vel AoS->SoA transpose."""
    comptime assert size_of[EntityRecord]() == 16, "EntityRecord must be 16 bytes for SIMD batch store"
    var ents_u64 = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ents))
    var lx_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=p_base)
    var ly_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=p_base + p_st)
    var lz_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=p_base + p_st * 2)
    var vx_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=p_base + p_st * 3)
    var vy_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=p_base + p_st * 4)
    var vz_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=p_base + p_st * 5)
    var base_meta = UInt64(a16) | (UInt64(col0_blk) << 48) | (UInt64(da) << 56)
    var step2 = SIMD[DType.uint64, 4](0, UInt64(2) << 16, 0, UInt64(2) << 16)
    var step4 = SIMD[DType.uint64, 4](0, UInt64(4) << 16, 0, UInt64(4) << 16)
    var step8 = SIMD[DType.uint64, 4](0, UInt64(8) << 16, 0, UInt64(8) << 16)
    var rec0 = SIMD[DType.uint64, 4](
        slab, base_meta | (UInt64(start_row) << 16),
        slab, base_meta | (UInt64(start_row + 1) << 16),
    )
    var rec1 = rec0 + step2
    var rec2 = rec0 + step4
    var rec3 = rec1 + step4
    var ve0 = SIMD[DType.uint64, 4](UInt64(base_eidx)) + SIMD[DType.uint64, 4](0, 1, 2, 3)
    var ve1 = ve0 + SIMD[DType.uint64, 4](4)
    var vstep8 = SIMD[DType.uint64, 4](8)
    var base_i = spawned * 3
    var k = 0
    while k + 8 <= batch:
        var r = start_row + k
        eids_p.unsafe_store(r, ve0)
        eids_p.unsafe_store(r + 4, ve1)
        out_eids.unsafe_store(spawned + k, ve0)
        out_eids.unsafe_store(spawned + k + 4, ve1)
        var eu = (base_eidx + k) << 1
        ents_u64.unsafe_store(eu, rec0)
        ents_u64.unsafe_store(eu + 4, rec1)
        ents_u64.unsafe_store(eu + 8, rec2)
        ents_u64.unsafe_store(eu + 12, rec3)
        ve0 += vstep8
        ve1 += vstep8
        rec0 += step8
        rec1 += step8
        rec2 += step8
        rec3 += step8
        var s3 = base_i + k * 3
        var a0 = pos_in.unsafe_load[width=8](s3)
        var a1 = pos_in.unsafe_load[width=8](s3 + 8)
        var a2 = pos_in.unsafe_load[width=8](s3 + 16)
        lx_p.unsafe_store(r, a0.shuffle[0, 3, 6, 9, 12, 15, 0, 0](a1).shuffle[0, 1, 2, 3, 4, 5, 10, 13](a2))
        ly_p.unsafe_store(r, a0.shuffle[1, 4, 7, 10, 13, 0, 0, 0](a1).shuffle[0, 1, 2, 3, 4, 8, 11, 14](a2))
        lz_p.unsafe_store(r, a0.shuffle[2, 5, 8, 11, 14, 0, 0, 0](a1).shuffle[0, 1, 2, 3, 4, 9, 12, 15](a2))
        var b0 = vel_in.unsafe_load[width=8](s3)
        var b1 = vel_in.unsafe_load[width=8](s3 + 8)
        var b2 = vel_in.unsafe_load[width=8](s3 + 16)
        vx_p.unsafe_store(r, b0.shuffle[0, 3, 6, 9, 12, 15, 0, 0](b1).shuffle[0, 1, 2, 3, 4, 5, 10, 13](b2))
        vy_p.unsafe_store(r, b0.shuffle[1, 4, 7, 10, 13, 0, 0, 0](b1).shuffle[0, 1, 2, 3, 4, 8, 11, 14](b2))
        vz_p.unsafe_store(r, b0.shuffle[2, 5, 8, 11, 14, 0, 0, 0](b1).shuffle[0, 1, 2, 3, 4, 9, 12, 15](b2))
        k += 8
    while k < batch:
        var eidx = base_eidx + k
        var r = start_row + k
        eids_p[unsafe_offset=r] = UInt64(eidx)
        out_eids[unsafe_offset=spawned + k] = UInt64(eidx)
        ents[unsafe_offset=eidx] = EntityRecord(slab, a16, UInt16(r), 0, col0_blk, da)
        var s3 = base_i + k * 3
        lx_p[unsafe_offset=r] = pos_in[unsafe_offset=s3]
        ly_p[unsafe_offset=r] = pos_in[unsafe_offset=s3 + 1]
        lz_p[unsafe_offset=r] = pos_in[unsafe_offset=s3 + 2]
        vx_p[unsafe_offset=r] = vel_in[unsafe_offset=s3]
        vy_p[unsafe_offset=r] = vel_in[unsafe_offset=s3 + 1]
        vz_p[unsafe_offset=r] = vel_in[unsafe_offset=s3 + 2]
        k += 1


# =========================================================================
# Comptime-Generic Planar SoA Scatter & Fused 8-Wide Batch Spawn Kernels
# =========================================================================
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


@always_inline
def _store_ent_batch_8(
    ents_u64: Pointer[UInt64, MutUntrackedOrigin],
    eids_p: Pointer[UInt64, MutUntrackedOrigin],
    out_eids: Pointer[UInt64, MutUntrackedOrigin],
    has_out: Bool,
    base_eidx: Int,
    r: Int,
    spawn_k: Int,
    k: Int,
    mut ve0: SIMD[DType.uint64, 4],
    mut ve1: SIMD[DType.uint64, 4],
    mut rec0: SIMD[DType.uint64, 4],
    mut rec1: SIMD[DType.uint64, 4],
    mut rec2: SIMD[DType.uint64, 4],
    mut rec3: SIMD[DType.uint64, 4],
):
    var vstep8 = SIMD[DType.uint64, 4](8)
    var step8 = SIMD[DType.uint64, 4](0, UInt64(8) << 16, 0, UInt64(8) << 16)
    eids_p.unsafe_store(r, ve0)
    eids_p.unsafe_store(r + 4, ve1)
    if has_out:
        out_eids.unsafe_store(spawn_k, ve0)
        out_eids.unsafe_store(spawn_k + 4, ve1)
    var eu = (base_eidx + k) << 1
    ents_u64.unsafe_store(eu, rec0)
    ents_u64.unsafe_store(eu + 4, rec1)
    ents_u64.unsafe_store(eu + 8, rec2)
    ents_u64.unsafe_store(eu + 12, rec3)
    ve0 += vstep8; ve1 += vstep8
    rec0 += step8; rec1 += step8; rec2 += step8; rec3 += step8


@always_inline
def _spawn_planar_fused_8wide_1[T1: TrivialRegisterPassable](
    ents: Pointer[EntityRecord, MutUntrackedOrigin],
    eids_p: Pointer[UInt64, MutUntrackedOrigin],
    out_eids: Pointer[UInt64, MutUntrackedOrigin],
    has_out: Bool,
    src1_addr: UInt64,
    leaves1: SIMD[DType.uint64, 16],
    slab: UInt64,
    base_eidx: Int,
    start_row: Int,
    spawned: Int,
    batch: Int,
    a16: UInt16,
    col0_blk: UInt8,
    da: UInt8,
):
    comptime assert size_of[EntityRecord]() == 16
    var ents_u64 = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ents))
    var base_meta = UInt64(a16) | (UInt64(col0_blk) << 48) | (UInt64(da) << 56)
    var rec0 = SIMD[DType.uint64, 4](slab, base_meta | (UInt64(start_row) << 16), slab, base_meta | (UInt64(start_row + 1) << 16))
    var rec1 = rec0 + SIMD[DType.uint64, 4](0, UInt64(2) << 16, 0, UInt64(2) << 16)
    var rec2 = rec0 + SIMD[DType.uint64, 4](0, UInt64(4) << 16, 0, UInt64(4) << 16)
    var rec3 = rec1 + SIMD[DType.uint64, 4](0, UInt64(4) << 16, 0, UInt64(4) << 16)
    var ve0 = SIMD[DType.uint64, 4](UInt64(base_eidx)) + SIMD[DType.uint64, 4](0, 1, 2, 3)
    var ve1 = ve0 + SIMD[DType.uint64, 4](4)
    var k = 0
    while k + 8 <= batch:
        var r = start_row + k
        _store_ent_batch_8(ents_u64, eids_p, out_eids, has_out, base_eidx, r, spawned + k, k, ve0, ve1, rec0, rec1, rec2, rec3)
        _scatter_planar_8_lanes[T1](src1_addr, leaves1, spawned + k, r)
        k += 8
    while k < batch:
        var eidx = base_eidx + k; var r = start_row + k
        eids_p[unsafe_offset=r] = UInt64(eidx)
        if has_out:
            out_eids[unsafe_offset=spawned + k] = UInt64(eidx)
        ents[unsafe_offset=eidx] = EntityRecord(slab, a16, UInt16(r), 0, col0_blk, da)
        _scatter_planar_aos_row[T1](src1_addr, leaves1, spawned + k, r)
        k += 1


@always_inline
def _spawn_planar_fused_8wide_2[T1: TrivialRegisterPassable, T2: TrivialRegisterPassable](
    ents: Pointer[EntityRecord, MutUntrackedOrigin],
    eids_p: Pointer[UInt64, MutUntrackedOrigin],
    out_eids: Pointer[UInt64, MutUntrackedOrigin],
    has_out: Bool,
    src1_addr: UInt64,
    leaves1: SIMD[DType.uint64, 16],
    src2_addr: UInt64,
    leaves2: SIMD[DType.uint64, 16],
    slab: UInt64,
    base_eidx: Int,
    start_row: Int,
    spawned: Int,
    batch: Int,
    a16: UInt16,
    col0_blk: UInt8,
    da: UInt8,
):
    comptime assert size_of[EntityRecord]() == 16
    var ents_u64 = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ents))
    var base_meta = UInt64(a16) | (UInt64(col0_blk) << 48) | (UInt64(da) << 56)
    var rec0 = SIMD[DType.uint64, 4](slab, base_meta | (UInt64(start_row) << 16), slab, base_meta | (UInt64(start_row + 1) << 16))
    var rec1 = rec0 + SIMD[DType.uint64, 4](0, UInt64(2) << 16, 0, UInt64(2) << 16)
    var rec2 = rec0 + SIMD[DType.uint64, 4](0, UInt64(4) << 16, 0, UInt64(4) << 16)
    var rec3 = rec1 + SIMD[DType.uint64, 4](0, UInt64(4) << 16, 0, UInt64(4) << 16)
    var ve0 = SIMD[DType.uint64, 4](UInt64(base_eidx)) + SIMD[DType.uint64, 4](0, 1, 2, 3)
    var ve1 = ve0 + SIMD[DType.uint64, 4](4)
    var k = 0
    while k + 8 <= batch:
        var r = start_row + k
        _store_ent_batch_8(ents_u64, eids_p, out_eids, has_out, base_eidx, r, spawned + k, k, ve0, ve1, rec0, rec1, rec2, rec3)
        _scatter_planar_8_lanes[T1](src1_addr, leaves1, spawned + k, r)
        _scatter_planar_8_lanes[T2](src2_addr, leaves2, spawned + k, r)
        k += 8
    while k < batch:
        var eidx = base_eidx + k; var r = start_row + k
        eids_p[unsafe_offset=r] = UInt64(eidx)
        if has_out:
            out_eids[unsafe_offset=spawned + k] = UInt64(eidx)
        ents[unsafe_offset=eidx] = EntityRecord(slab, a16, UInt16(r), 0, col0_blk, da)
        _scatter_planar_aos_row[T1](src1_addr, leaves1, spawned + k, r)
        _scatter_planar_aos_row[T2](src2_addr, leaves2, spawned + k, r)
        k += 1


@always_inline
def _spawn_planar_fused_8wide_3[
    T1: TrivialRegisterPassable, T2: TrivialRegisterPassable, T3: TrivialRegisterPassable
](
    ents: Pointer[EntityRecord, MutUntrackedOrigin],
    eids_p: Pointer[UInt64, MutUntrackedOrigin],
    out_eids: Pointer[UInt64, MutUntrackedOrigin],
    has_out: Bool,
    src1_addr: UInt64,
    leaves1: SIMD[DType.uint64, 16],
    src2_addr: UInt64,
    leaves2: SIMD[DType.uint64, 16],
    src3_addr: UInt64,
    leaves3: SIMD[DType.uint64, 16],
    slab: UInt64,
    base_eidx: Int,
    start_row: Int,
    spawned: Int,
    batch: Int,
    a16: UInt16,
    col0_blk: UInt8,
    da: UInt8,
):
    comptime assert size_of[EntityRecord]() == 16
    var ents_u64 = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ents))
    var base_meta = UInt64(a16) | (UInt64(col0_blk) << 48) | (UInt64(da) << 56)
    var rec0 = SIMD[DType.uint64, 4](slab, base_meta | (UInt64(start_row) << 16), slab, base_meta | (UInt64(start_row + 1) << 16))
    var rec1 = rec0 + SIMD[DType.uint64, 4](0, UInt64(2) << 16, 0, UInt64(2) << 16)
    var rec2 = rec0 + SIMD[DType.uint64, 4](0, UInt64(4) << 16, 0, UInt64(4) << 16)
    var rec3 = rec1 + SIMD[DType.uint64, 4](0, UInt64(4) << 16, 0, UInt64(4) << 16)
    var ve0 = SIMD[DType.uint64, 4](UInt64(base_eidx)) + SIMD[DType.uint64, 4](0, 1, 2, 3)
    var ve1 = ve0 + SIMD[DType.uint64, 4](4)
    var k = 0
    while k + 8 <= batch:
        var r = start_row + k
        _store_ent_batch_8(ents_u64, eids_p, out_eids, has_out, base_eidx, r, spawned + k, k, ve0, ve1, rec0, rec1, rec2, rec3)
        _scatter_planar_8_lanes[T1](src1_addr, leaves1, spawned + k, r)
        _scatter_planar_8_lanes[T2](src2_addr, leaves2, spawned + k, r)
        _scatter_planar_8_lanes[T3](src3_addr, leaves3, spawned + k, r)
        k += 8
    while k < batch:
        var eidx = base_eidx + k; var r = start_row + k
        eids_p[unsafe_offset=r] = UInt64(eidx)
        if has_out:
            out_eids[unsafe_offset=spawned + k] = UInt64(eidx)
        ents[unsafe_offset=eidx] = EntityRecord(slab, a16, UInt16(r), 0, col0_blk, da)
        _scatter_planar_aos_row[T1](src1_addr, leaves1, spawned + k, r)
        _scatter_planar_aos_row[T2](src2_addr, leaves2, spawned + k, r)
        _scatter_planar_aos_row[T3](src3_addr, leaves3, spawned + k, r)
        k += 1


@always_inline
def _planar_slot_leaves[T: AnyType](
    slab: UInt64,
    h: SlabHeader,
    arch_p: Pointer[Archetype, MutUntrackedOrigin],
    cid: Int,
) -> SIMD[DType.uint64, 16]:
    var slot = arch_p[].find_blob_slot(UInt8(cid))
    var base = slab_blob_col_addr(slab, h, slot, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask)
    return _resolve_planar_leaves[T](base, Int(h.entity_capacity), Int(h.col_stride_64) << 6)


def _fire_batch_on_add(mut world: EcsWorld, m: CompMask256, eids_p: Pointer[UInt64, MutUntrackedOrigin], count: Int):
    """Fires on_add for the new rows of one slab. A callback may move rows, so this walks a copy of the ids."""
    var ids = Array[UInt64, CHUNK_TIER_2_TILES * TILE_WIDTH](uninitialized=True)
    for k in range(count):
        ids[k] = eids_p[unsafe_offset=k]
    for k in range(count):
        if ecs_is_alive(world, ids[k]):
            _fire_entity_callbacks(world, m, OBS_ON_ADD, ids[k])


@always_inline
def _commit_planar_batch_slab(
    mut world: EcsWorld,
    arch_p: Pointer[Archetype, MutUntrackedOrigin],
    slab: UInt64,
    eids_p: Pointer[UInt64, MutUntrackedOrigin],
    start_row: Int,
    batch: Int,
):
    slab_header(slab)[].entity_count = UInt16(start_row + batch)
    slab_mark_all_slots(slab, start_row + batch, world.change_epoch)
    arch_p[].entity_count += UInt32(batch)
    world.alive_entity_count += UInt32(batch)
    if _has_callbacks(world, arch_p[].mask256()):
        _fire_batch_on_add(world, arch_p[].mask256(), eids_p.unsafe_offset(start_row), batch)


@always_inline
def _batch_alloc_scalar_ent(
    mut world: EcsWorld,
    ents: Pointer[EntityRecord, MutUntrackedOrigin],
    eids_p: Pointer[UInt64, MutUntrackedOrigin],
    out_eids: Pointer[UInt64, MutUntrackedOrigin],
    has_out: Bool,
    slab: UInt64,
    arch_idx: Int,
    row: Int,
    out_idx: Int,
    col0_blk: UInt8,
) -> Bool:
    var eid = _alloc_entity_handle(world)
    if eid == INVALID_ENTITY:
        return False
    eids_p[unsafe_offset=row] = eid
    if has_out:
        out_eids[unsafe_offset=out_idx] = eid
    ents[unsafe_offset=Int(entity_index(eid))] = EntityRecord(
        slab, UInt16(arch_idx), UInt16(row), UInt16(0), col0_blk, make_depth_alive(0, 1)
    )
    return True


def ecs_spawn_batch_planar_1[T1: TrivialRegisterPassable](
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    cid1: Int, src1_addr: UInt64, count: Int,
    out_entities_ptr: UInt64 = 0, extra_mask: CompMask256 = CompMask256.zero(),
) -> Int:
    """Fused 8-wide SIMD AoS->Planar-SoA batch spawner for 1 user struct."""
    if count <= 0:
        return 0
    var m = extra_mask.with_bit(cid1)
    var arch_idx = _find_or_create_archetype_256(world, m.w0, m.w1, m.w2, m.w3, 0)
    if arch_idx < 0:
        return 0
    var arch_p = world.archetypes().unsafe_offset(arch_idx)
    var ents = world.entities()
    var out_eids = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_entities_ptr)) if out_entities_ptr != 0 else Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=64)
    var init_b = SLAB_LARGE_BYTES if count > 56 else SLAB_SMALL_BYTES
    var init_t = CHUNK_TIER_2_TILES if count > 64 else (CHUNK_TIER_1_TILES if count > 8 else CHUNK_TIER_0_TILES)
    var spawned = 0
    while spawned < count:
        var slab = _ensure_slab_capacity(world, arch_idx, alloc_fn, free_fn, init_b, init_t)
        if slab == 0:
            break
        var h = slab_header(slab)[]; var start_row = Int(h.entity_count)
        var batch = min(count - spawned, Int(h.entity_capacity) - start_row)
        var col0_blk = slab_col0_block(h); var eids_p = slab_col_entity_ids(slab)
        var l1 = _planar_slot_leaves[T1](slab, h, arch_p, cid1)
        if world.free_count == 0:
            batch = min(batch, Int(world.max_entities) - Int(world.next_entity_index))
            if batch <= 0:
                break
            var base_eidx = Int(world.next_entity_index)
            world.next_entity_index = UInt32(base_eidx + batch)
            _spawn_planar_fused_8wide_1[T1](
                ents, eids_p, out_eids, out_entities_ptr != 0, src1_addr, l1, slab,
                base_eidx, start_row, spawned, batch, UInt16(arch_idx), col0_blk, make_depth_alive(0, 1),
            )
        else:
            for k in range(batch):
                if not _batch_alloc_scalar_ent(world, ents, eids_p, out_eids, out_entities_ptr != 0, slab, arch_idx, start_row + k, spawned + k, col0_blk):
                    batch = k; break
                _scatter_planar_aos_row[T1](src1_addr, l1, spawned + k, start_row + k)
        if batch <= 0:
            break
        _commit_planar_batch_slab(world, arch_p, slab, eids_p, start_row, batch)
        spawned += batch
    return spawned


def ecs_spawn_batch_planar_2[T1: TrivialRegisterPassable, T2: TrivialRegisterPassable](
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    cid1: Int, src1_addr: UInt64, cid2: Int, src2_addr: UInt64, count: Int,
    out_entities_ptr: UInt64 = 0, extra_mask: CompMask256 = CompMask256.zero(),
) -> Int:
    """Fused 8-wide SIMD AoS->Planar-SoA batch spawner for 2 user structs (matches 17.7 us Case 02)."""
    if count <= 0:
        return 0
    var m = extra_mask.with_bit(cid1).with_bit(cid2)
    var arch_idx = _find_or_create_archetype_256(world, m.w0, m.w1, m.w2, m.w3, 0)
    if arch_idx < 0:
        return 0
    var arch_p = world.archetypes().unsafe_offset(arch_idx)
    var ents = world.entities()
    var out_eids = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_entities_ptr)) if out_entities_ptr != 0 else Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=64)
    var init_b = SLAB_LARGE_BYTES if count > 56 else SLAB_SMALL_BYTES
    var init_t = CHUNK_TIER_2_TILES if count > 64 else (CHUNK_TIER_1_TILES if count > 8 else CHUNK_TIER_0_TILES)
    var spawned = 0
    while spawned < count:
        var slab = _ensure_slab_capacity(world, arch_idx, alloc_fn, free_fn, init_b, init_t)
        if slab == 0:
            break
        var h = slab_header(slab)[]; var start_row = Int(h.entity_count)
        var batch = min(count - spawned, Int(h.entity_capacity) - start_row)
        var col0_blk = slab_col0_block(h); var eids_p = slab_col_entity_ids(slab)
        var l1 = _planar_slot_leaves[T1](slab, h, arch_p, cid1)
        var l2 = _planar_slot_leaves[T2](slab, h, arch_p, cid2)
        if world.free_count == 0:
            batch = min(batch, Int(world.max_entities) - Int(world.next_entity_index))
            if batch <= 0:
                break
            var base_eidx = Int(world.next_entity_index)
            world.next_entity_index = UInt32(base_eidx + batch)
            _spawn_planar_fused_8wide_2[T1, T2](
                ents, eids_p, out_eids, out_entities_ptr != 0, src1_addr, l1, src2_addr, l2, slab,
                base_eidx, start_row, spawned, batch, UInt16(arch_idx), col0_blk, make_depth_alive(0, 1),
            )
        else:
            for k in range(batch):
                if not _batch_alloc_scalar_ent(world, ents, eids_p, out_eids, out_entities_ptr != 0, slab, arch_idx, start_row + k, spawned + k, col0_blk):
                    batch = k; break
                _scatter_planar_aos_row[T1](src1_addr, l1, spawned + k, start_row + k)
                _scatter_planar_aos_row[T2](src2_addr, l2, spawned + k, start_row + k)
        if batch <= 0:
            break
        _commit_planar_batch_slab(world, arch_p, slab, eids_p, start_row, batch)
        spawned += batch
    return spawned


def ecs_spawn_batch_planar_3[
    T1: TrivialRegisterPassable, T2: TrivialRegisterPassable, T3: TrivialRegisterPassable
](
    mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn,
    cid1: Int, src1_addr: UInt64, cid2: Int, src2_addr: UInt64, cid3: Int, src3_addr: UInt64,
    count: Int, out_entities_ptr: UInt64 = 0, extra_mask: CompMask256 = CompMask256.zero(),
) -> Int:
    """Fused 8-wide SIMD AoS->Planar-SoA batch spawner for 3 user structs."""
    if count <= 0:
        return 0
    var m = extra_mask.with_bit(cid1).with_bit(cid2).with_bit(cid3)
    var arch_idx = _find_or_create_archetype_256(world, m.w0, m.w1, m.w2, m.w3, 0)
    if arch_idx < 0:
        return 0
    var arch_p = world.archetypes().unsafe_offset(arch_idx)
    var ents = world.entities()
    var out_eids = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_entities_ptr)) if out_entities_ptr != 0 else Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=64)
    var init_b = SLAB_LARGE_BYTES if count > 56 else SLAB_SMALL_BYTES
    var init_t = CHUNK_TIER_2_TILES if count > 64 else (CHUNK_TIER_1_TILES if count > 8 else CHUNK_TIER_0_TILES)
    var spawned = 0
    while spawned < count:
        var slab = _ensure_slab_capacity(world, arch_idx, alloc_fn, free_fn, init_b, init_t)
        if slab == 0:
            break
        var h = slab_header(slab)[]; var start_row = Int(h.entity_count)
        var batch = min(count - spawned, Int(h.entity_capacity) - start_row)
        var col0_blk = slab_col0_block(h); var eids_p = slab_col_entity_ids(slab)
        var l1 = _planar_slot_leaves[T1](slab, h, arch_p, cid1)
        var l2 = _planar_slot_leaves[T2](slab, h, arch_p, cid2)
        var l3 = _planar_slot_leaves[T3](slab, h, arch_p, cid3)
        if world.free_count == 0:
            batch = min(batch, Int(world.max_entities) - Int(world.next_entity_index))
            if batch <= 0:
                break
            var base_eidx = Int(world.next_entity_index)
            world.next_entity_index = UInt32(base_eidx + batch)
            _spawn_planar_fused_8wide_3[T1, T2, T3](
                ents, eids_p, out_eids, out_entities_ptr != 0, src1_addr, l1, src2_addr, l2, src3_addr, l3, slab,
                base_eidx, start_row, spawned, batch, UInt16(arch_idx), col0_blk, make_depth_alive(0, 1),
            )
        else:
            for k in range(batch):
                if not _batch_alloc_scalar_ent(world, ents, eids_p, out_eids, out_entities_ptr != 0, slab, arch_idx, start_row + k, spawned + k, col0_blk):
                    batch = k; break
                _scatter_planar_aos_row[T1](src1_addr, l1, spawned + k, start_row + k)
                _scatter_planar_aos_row[T2](src2_addr, l2, spawned + k, start_row + k)
                _scatter_planar_aos_row[T3](src3_addr, l3, spawned + k, start_row + k)
        if batch <= 0:
            break
        _commit_planar_batch_slab(world, arch_p, slab, eids_p, start_row, batch)
        spawned += batch
    return spawned
