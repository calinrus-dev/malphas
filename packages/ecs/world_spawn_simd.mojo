"""SIMD bulk entity-record and AoS->SoA transpose kernels for ECS batch spawners."""

from std.sys import size_of
from ecs.archetype import EntityRecord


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
