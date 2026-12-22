"""Freestanding PAL-backed compiled WavePlan cache for O(runs) SIMD hierarchy propagation."""

from std.memory import OpaquePointer
from std.sys import size_of
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.slab import (
    COL_LOCAL_X,
    COL_LOCAL_Y,
    COL_LOCAL_Z,
    COL_WORLD_X,
    COL_WORLD_Y,
    COL_WORLD_Z,
    slab_header,
    slab_planar_base,
    slab_col_entity_ids,
    slab_col_f32,
    slab_blob_col_addr,
)
from ecs.archetype import MAX_DEPTH_LEVELS, entity_index
from ecs.world_core import EcsWorld, _round_page_4k

comptime WAVE_OP_SAME_PARENT: UInt16 = 0
comptime WAVE_OP_FANOUT_1: UInt16 = 1
comptime WAVE_OP_FANOUT_2: UInt16 = 2
comptime WAVE_OP_ROOT_COPY: UInt16 = 3
comptime WAVE_OP_MAX_COUNT: Int = 16383


@always_inline
def _pack_wave_cids(local_cid: Int, world_cid: Int) -> UInt32:
    return UInt32((local_cid & 0xFFFF) | ((world_cid & 0xFFFF) << 16))


@fieldwise_init
struct WavePlanHeader(TrivialRegisterPassable):
    """32-byte header at offset 0 of a compiled PAL WavePlan buffer."""

    var pairs_off: UInt32
    var ops_off: UInt32
    var pair_count: UInt32
    var op_count: UInt32
    var total_updated: UInt32
    var comp_pair_packed: UInt32
    var pad1: UInt64


@fieldwise_init
struct WaveSlabPair(TrivialRegisterPassable):
    """72-byte pre-resolved planar column pointers for a (self_slab, parent_slab) pair."""

    var s_lx: UInt64
    var s_ly: UInt64
    var s_lz: UInt64
    var s_wx: UInt64
    var s_wy: UInt64
    var s_wz: UInt64
    var p_wx: UInt64
    var p_wy: UInt64
    var p_wz: UInt64


@fieldwise_init
struct WaveOp(TrivialRegisterPassable):
    """8-byte compiled hierarchy wave operation (fits 8 ops per 64B cache line)."""

    var self_row: UInt16
    var parent_row: UInt16
    var count_mode: UInt16
    var pair_idx: UInt16


@always_inline
def _resolve_planar_3f_cols(world: EcsWorld, s: UInt64, cid: Int) -> Tuple[UInt64, UInt64, UInt64]:
    var sh = slab_header(s)[]
    if sh.entity_count == 0:
        return (64, 64, 64)
    var e0 = slab_col_entity_ids(s)[unsafe_offset=0]
    var a_idx = Int(world.entities()[unsafe_offset=Int(entity_index(e0))].archetype_idx)
    var arch_p = world.archetypes().unsafe_offset(a_idx)
    var slot = arch_p[].find_blob_slot(UInt8(cid))
    if slot < 0 or ((arch_p[].blob_planar_mask >> UInt32(slot)) & 1) == 0:
        return (64, 64, 64)
    var base = slab_blob_col_addr(s, sh, slot, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask)
    var st = UInt64(Int(sh.col_stride_64) << 6)
    return (base, base + st, base + st * 2)


@always_inline
def _resolve_slab_pair(world: EcsWorld, s: UInt64, ps: UInt64, local_cid: Int = 0, world_cid: Int = 2) -> WaveSlabPair:
    var s_lx: UInt64
    var s_ly: UInt64
    var s_lz: UInt64
    var s_wx: UInt64
    var s_wy: UInt64
    var s_wz: UInt64
    if local_cid == 0 and world_cid == 2:
        var sh = slab_header(s)[]
        if sh.active_col_mask == 0x1C7:
            var sb = UInt64(slab_planar_base(s, sh))
            var st = UInt64(Int(sh.col_stride_64) << 6)
            s_lx = sb; s_ly = sb + st; s_lz = sb + st * 2
            s_wx = sb + st * 3; s_wy = sb + st * 4; s_wz = sb + st * 5
        else:
            s_lx = UInt64(Int(slab_col_f32(s, COL_LOCAL_X)))
            s_ly = UInt64(Int(slab_col_f32(s, COL_LOCAL_Y)))
            s_lz = UInt64(Int(slab_col_f32(s, COL_LOCAL_Z)))
            s_wx = UInt64(Int(slab_col_f32(s, COL_WORLD_X)))
            s_wy = UInt64(Int(slab_col_f32(s, COL_WORLD_Y)))
            s_wz = UInt64(Int(slab_col_f32(s, COL_WORLD_Z)))
    else:
        var lc = _resolve_planar_3f_cols(world, s, local_cid)
        var wc = _resolve_planar_3f_cols(world, s, world_cid)
        s_lx = lc[0]; s_ly = lc[1]; s_lz = lc[2]
        s_wx = wc[0]; s_wy = wc[1]; s_wz = wc[2]
    var p_wx: UInt64 = 64
    var p_wy: UInt64 = 64
    var p_wz: UInt64 = 64
    if ps != 0:
        if ps == s:
            p_wx = s_wx; p_wy = s_wy; p_wz = s_wz
        elif local_cid == 0 and world_cid == 2:
            var ph = slab_header(ps)[]
            if ph.active_col_mask == 0x1C7:
                var pb = UInt64(slab_planar_base(ps, ph))
                var pst = UInt64(Int(ph.col_stride_64) << 6)
                p_wx = pb + pst * 3; p_wy = pb + pst * 4; p_wz = pb + pst * 5
            else:
                p_wx = UInt64(Int(slab_col_f32(ps, COL_WORLD_X)))
                p_wy = UInt64(Int(slab_col_f32(ps, COL_WORLD_Y)))
                p_wz = UInt64(Int(slab_col_f32(ps, COL_WORLD_Z)))
        else:
            var pwc = _resolve_planar_3f_cols(world, ps, world_cid)
            p_wx = pwc[0]; p_wy = pwc[1]; p_wz = pwc[2]
    return WaveSlabPair(s_lx, s_ly, s_lz, s_wx, s_wy, s_wz, p_wx, p_wy, p_wz)


def _scan_wave_plan[emit: Bool](
    world: EcsWorld,
    pairs_p: Pointer[WaveSlabPair, MutUntrackedOrigin],
    ops_p: Pointer[WaveOp, MutUntrackedOrigin],
    local_cid: Int,
    world_cid: Int,
    mut out_pairs: Int,
    mut out_ops: Int,
    mut out_updated: UInt32,
):
    var d_cnts = world.depth_counts()
    var d_ptrs = world.depth_level_ptrs()
    var pair_cnt = 0
    var op_cnt = 0
    var upd: UInt32 = 0

    for d in range(MAX_DEPTH_LEVELS):
        var cnt = Int(d_cnts[unsafe_offset=d])
        if cnt == 0 or d_ptrs[unsafe_offset=d] == 0:
            continue
        var last_s: UInt64 = 0
        var last_ps: UInt64 = 0
        var bd = world.depth_bucket_at(d)
        var i = 0
        while i < cnt:
            var n0 = bd[unsafe_offset=i]
            var s = n0.self_slab
            if s == 0:
                i += 1
                continue
            var ps = n0.parent_slab
            if pair_cnt == 0 or s != last_s or ps != last_ps:
                comptime if emit:
                    pairs_p[unsafe_offset=pair_cnt] = _resolve_slab_pair(world, s, ps, local_cid, world_cid)
                last_s = s
                last_ps = ps
                pair_cnt += 1
            var pidx = UInt16(pair_cnt - 1)
            var r0 = Int(n0.self_row)
            if ps == 0:
                var run = 1
                while i + run < cnt and run < WAVE_OP_MAX_COUNT:
                    var nk = bd[unsafe_offset=i + run]
                    if nk.self_slab != s or nk.parent_slab != 0 or Int(nk.self_row) != r0 + run:
                        break
                    run += 1
                comptime if emit:
                    ops_p[unsafe_offset=op_cnt] = WaveOp(UInt16(r0), 0, UInt16(run) | (WAVE_OP_ROOT_COPY << 14), pidx)
                op_cnt += 1
                upd += UInt32(run)
                i += run
                continue

            var pr0 = Int(n0.parent_row)
            var sp_run = 1
            while i + sp_run < cnt and sp_run < WAVE_OP_MAX_COUNT:
                var nk = bd[unsafe_offset=i + sp_run]
                if (
                    nk.self_slab != s
                    or nk.parent_slab != ps
                    or Int(nk.parent_row) != pr0
                    or Int(nk.self_row) != r0 + sp_run
                ):
                    break
                sp_run += 1
            if sp_run == 2:
                var f2 = 1
                while i + (f2 + 1) * 2 <= cnt and f2 < WAVE_OP_MAX_COUNT:
                    var na = bd[unsafe_offset=i + f2 * 2]
                    var nb = bd[unsafe_offset=i + f2 * 2 + 1]
                    if (
                        na.self_slab != s
                        or na.parent_slab != ps
                        or nb.self_slab != s
                        or nb.parent_slab != ps
                        or Int(na.self_row) != r0 + f2 * 2
                        or Int(nb.self_row) != r0 + f2 * 2 + 1
                        or Int(na.parent_row) != pr0 + f2
                        or Int(nb.parent_row) != pr0 + f2
                    ):
                        break
                    f2 += 1
                if f2 >= 2:
                    comptime if emit:
                        ops_p[unsafe_offset=op_cnt] = WaveOp(
                            UInt16(r0), UInt16(pr0), UInt16(f2) | (WAVE_OP_FANOUT_2 << 14), pidx
                        )
                    op_cnt += 1
                    upd += UInt32(f2 * 2)
                    i += f2 * 2
                    continue
            if sp_run == 1:
                var f1 = 1
                while i + f1 < cnt and f1 < WAVE_OP_MAX_COUNT:
                    var nk = bd[unsafe_offset=i + f1]
                    if (
                        nk.self_slab != s
                        or nk.parent_slab != ps
                        or Int(nk.self_row) != r0 + f1
                        or Int(nk.parent_row) != pr0 + f1
                    ):
                        break
                    f1 += 1
                if f1 >= 3:
                    comptime if emit:
                        ops_p[unsafe_offset=op_cnt] = WaveOp(
                            UInt16(r0), UInt16(pr0), UInt16(f1) | (WAVE_OP_FANOUT_1 << 14), pidx
                        )
                    op_cnt += 1
                    upd += UInt32(f1)
                    i += f1
                    continue
            comptime if emit:
                ops_p[unsafe_offset=op_cnt] = WaveOp(UInt16(r0), UInt16(pr0), UInt16(sp_run), pidx)
            op_cnt += 1
            upd += UInt32(sp_run)
            i += sp_run

    out_pairs = pair_cnt
    out_ops = op_cnt
    out_updated = upd


@always_inline
def _wave_plan_matches(world: EcsWorld, local_cid: Int, world_cid: Int) -> Bool:
    if world.wave_plan_dirty != 0 or world.wave_plan_ptr == 0:
        return False
    var hdr = Pointer[WavePlanHeader, ImmAnyOrigin](unsafe_from_address=Int(world.wave_plan_ptr))[]
    return hdr.comp_pair_packed == _pack_wave_cids(local_cid, world_cid)


def _compile_wave_plan(mut world: EcsWorld, local_cid: Int = 0, world_cid: Int = 2) -> Bool:
    """Compiles depth buckets 0..31 into a compact PAL-owned WavePlan (core or user 3xF32 planar)."""
    if world.alloc_fn_addr == 0:
        return False
    var dummy_p = Pointer[WaveSlabPair, MutUntrackedOrigin](unsafe_from_address=64)
    var dummy_o = Pointer[WaveOp, MutUntrackedOrigin](unsafe_from_address=64)
    var n_pairs = 0
    var n_ops = 0
    var total_upd: UInt32 = 0
    _scan_wave_plan[False](world, dummy_p, dummy_o, local_cid, world_cid, n_pairs, n_ops, total_upd)
    if n_pairs > 65535:
        return False
    var hdr_sz = size_of[WavePlanHeader]()
    var pairs_bytes = (n_pairs * size_of[WaveSlabPair]() + 63) & ~63
    var ops_off = hdr_sz + pairs_bytes
    var needed = _round_page_4k(UInt64(ops_off + n_ops * size_of[WaveOp]()))
    if world.wave_plan_ptr == 0 or world.wave_plan_bytes < needed:
        if world.wave_plan_ptr != 0 and world.free_fn_addr == 0:
            return False
        var af = Pointer(to=world.alloc_fn_addr).unsafe_bitcast[AllocPagesFn]()[]
        var np = af(needed, 64)
        if not np:
            return False
        var new_addr = UInt64(Int(np.value()))
        if world.wave_plan_ptr != 0:
            var ff = Pointer(to=world.free_fn_addr).unsafe_bitcast[FreePagesFn]()[]
            ff(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(world.wave_plan_ptr)), world.wave_plan_bytes)
        world.wave_plan_ptr = new_addr
        world.wave_plan_bytes = needed

    var pairs_p = Pointer[WaveSlabPair, MutUntrackedOrigin](unsafe_from_address=Int(world.wave_plan_ptr) + hdr_sz)
    var ops_p = Pointer[WaveOp, MutUntrackedOrigin](unsafe_from_address=Int(world.wave_plan_ptr) + ops_off)
    var p2 = 0
    var o2 = 0
    var u2: UInt32 = 0
    _scan_wave_plan[True](world, pairs_p, ops_p, local_cid, world_cid, p2, o2, u2)
    var hdr = Pointer[WavePlanHeader, MutUntrackedOrigin](unsafe_from_address=Int(world.wave_plan_ptr))
    hdr[] = WavePlanHeader(UInt32(hdr_sz), UInt32(ops_off), UInt32(p2), UInt32(o2), u2, _pack_wave_cids(local_cid, world_cid), 0)
    world.wave_plan_dirty = 0
    return True


def _execute_wave_plan(world: EcsWorld) -> UInt32:
    """Executes the compiled WavePlan with AVX2 sibling, fanout-1, fanout-2, and root kernels."""
    var base = Int(world.wave_plan_ptr)
    var hdr = Pointer[WavePlanHeader, MutUntrackedOrigin](unsafe_from_address=base)[]
    var pairs_p = Pointer[WaveSlabPair, MutUntrackedOrigin](unsafe_from_address=base + Int(hdr.pairs_off))
    var ops_p = Pointer[WaveOp, MutUntrackedOrigin](unsafe_from_address=base + Int(hdr.ops_off))
    var n_ops = Int(hdr.op_count)
    var cur_pair: UInt32 = 0xFFFFFFFF
    var pair_distinct = False
    var s_lx = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var s_ly = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var s_lz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var s_wx = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var s_wy = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var s_wz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var p_wx = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var p_wy = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)
    var p_wz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=64)

    var idx = 0
    while idx < n_ops:
        var op = ops_p[unsafe_offset=idx]
        var pi = UInt32(op.pair_idx)
        if pi != cur_pair:
            cur_pair = pi
            var pr = pairs_p[unsafe_offset=Int(pi)]
            s_lx = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pr.s_lx))
            s_ly = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pr.s_ly))
            s_lz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pr.s_lz))
            s_wx = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pr.s_wx))
            s_wy = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pr.s_wy))
            s_wz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pr.s_wz))
            p_wx = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pr.p_wx))
            p_wy = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pr.p_wy))
            p_wz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pr.p_wz))
            pair_distinct = pr.s_wx != pr.p_wx

        if op.count_mode == 1:
            var r = Int(op.self_row)
            var pr_row = Int(op.parent_row)
            s_wx[unsafe_offset=r] = p_wx[unsafe_offset=pr_row] + s_lx[unsafe_offset=r]
            s_wy[unsafe_offset=r] = p_wy[unsafe_offset=pr_row] + s_ly[unsafe_offset=r]
            s_wz[unsafe_offset=r] = p_wz[unsafe_offset=pr_row] + s_lz[unsafe_offset=r]
            idx += 1
            if pair_distinct:
                while idx + 1 < n_ops:
                    var o0 = ops_p[unsafe_offset=idx]
                    var o1 = ops_p[unsafe_offset=idx + 1]
                    if UInt32(o0.pair_idx) != cur_pair or UInt32(o1.pair_idx) != cur_pair or o0.count_mode != 1 or o1.count_mode != 1:
                        break
                    var r0 = Int(o0.self_row); var pr0 = Int(o0.parent_row)
                    var r1 = Int(o1.self_row); var pr1 = Int(o1.parent_row)
                    var ox0 = p_wx[unsafe_offset=pr0] + s_lx[unsafe_offset=r0]
                    var oy0 = p_wy[unsafe_offset=pr0] + s_ly[unsafe_offset=r0]
                    var oz0 = p_wz[unsafe_offset=pr0] + s_lz[unsafe_offset=r0]
                    var ox1 = p_wx[unsafe_offset=pr1] + s_lx[unsafe_offset=r1]
                    var oy1 = p_wy[unsafe_offset=pr1] + s_ly[unsafe_offset=r1]
                    var oz1 = p_wz[unsafe_offset=pr1] + s_lz[unsafe_offset=r1]
                    s_wx[unsafe_offset=r0] = ox0; s_wy[unsafe_offset=r0] = oy0; s_wz[unsafe_offset=r0] = oz0
                    s_wx[unsafe_offset=r1] = ox1; s_wy[unsafe_offset=r1] = oy1; s_wz[unsafe_offset=r1] = oz1
                    idx += 2
            else:
                while idx < n_ops:
                    var o0 = ops_p[unsafe_offset=idx]
                    if UInt32(o0.pair_idx) != cur_pair or o0.count_mode != 1:
                        break
                    var r0 = Int(o0.self_row); var pr0 = Int(o0.parent_row)
                    s_wx[unsafe_offset=r0] = p_wx[unsafe_offset=pr0] + s_lx[unsafe_offset=r0]
                    s_wy[unsafe_offset=r0] = p_wy[unsafe_offset=pr0] + s_ly[unsafe_offset=r0]
                    s_wz[unsafe_offset=r0] = p_wz[unsafe_offset=pr0] + s_lz[unsafe_offset=r0]
                    idx += 1
            continue

        var mode = op.count_mode >> 14
        var n = Int(op.count_mode & 0x3FFF)
        var r = Int(op.self_row)
        var pr_row = Int(op.parent_row)
        if mode == WAVE_OP_SAME_PARENT:
            var px = p_wx[unsafe_offset=pr_row]
            var py = p_wy[unsafe_offset=pr_row]
            var pz = p_wz[unsafe_offset=pr_row]
            var k = 0
            while k + 8 <= n:
                s_wx.unsafe_store(r + k, s_lx.unsafe_load[width=8](r + k) + SIMD[DType.float32, 8](px))
                s_wy.unsafe_store(r + k, s_ly.unsafe_load[width=8](r + k) + SIMD[DType.float32, 8](py))
                s_wz.unsafe_store(r + k, s_lz.unsafe_load[width=8](r + k) + SIMD[DType.float32, 8](pz))
                k += 8
            if k + 4 <= n:
                s_wx.unsafe_store(r + k, s_lx.unsafe_load[width=4](r + k) + SIMD[DType.float32, 4](px))
                s_wy.unsafe_store(r + k, s_ly.unsafe_load[width=4](r + k) + SIMD[DType.float32, 4](py))
                s_wz.unsafe_store(r + k, s_lz.unsafe_load[width=4](r + k) + SIMD[DType.float32, 4](pz))
                k += 4
            if k + 2 <= n:
                s_wx.unsafe_store(r + k, s_lx.unsafe_load[width=2](r + k) + SIMD[DType.float32, 2](px))
                s_wy.unsafe_store(r + k, s_ly.unsafe_load[width=2](r + k) + SIMD[DType.float32, 2](py))
                s_wz.unsafe_store(r + k, s_lz.unsafe_load[width=2](r + k) + SIMD[DType.float32, 2](pz))
                k += 2
            if k < n:
                s_wx[unsafe_offset=r + k] = px + s_lx[unsafe_offset=r + k]
                s_wy[unsafe_offset=r + k] = py + s_ly[unsafe_offset=r + k]
                s_wz[unsafe_offset=r + k] = pz + s_lz[unsafe_offset=r + k]
        elif mode == WAVE_OP_FANOUT_2:
            var k = 0
            while k + 4 <= n:
                var px4 = p_wx.unsafe_load[width=4](pr_row + k)
                var py4 = p_wy.unsafe_load[width=4](pr_row + k)
                var pz4 = p_wz.unsafe_load[width=4](pr_row + k)
                var cr = r + k * 2
                s_wx.unsafe_store(cr, s_lx.unsafe_load[width=8](cr) + px4.join(px4).shuffle[0, 0, 1, 1, 2, 2, 3, 3]())
                s_wy.unsafe_store(cr, s_ly.unsafe_load[width=8](cr) + py4.join(py4).shuffle[0, 0, 1, 1, 2, 2, 3, 3]())
                s_wz.unsafe_store(cr, s_lz.unsafe_load[width=8](cr) + pz4.join(pz4).shuffle[0, 0, 1, 1, 2, 2, 3, 3]())
                k += 4
            while k < n:
                var px = p_wx[unsafe_offset=pr_row + k]
                var py = p_wy[unsafe_offset=pr_row + k]
                var pz = p_wz[unsafe_offset=pr_row + k]
                var cr = r + k * 2
                s_wx.unsafe_store(cr, s_lx.unsafe_load[width=2](cr) + SIMD[DType.float32, 2](px))
                s_wy.unsafe_store(cr, s_ly.unsafe_load[width=2](cr) + SIMD[DType.float32, 2](py))
                s_wz.unsafe_store(cr, s_lz.unsafe_load[width=2](cr) + SIMD[DType.float32, 2](pz))
                k += 1
        elif mode == WAVE_OP_FANOUT_1:
            var k = 0
            while k + 8 <= n:
                s_wx.unsafe_store(r + k, s_lx.unsafe_load[width=8](r + k) + p_wx.unsafe_load[width=8](pr_row + k))
                s_wy.unsafe_store(r + k, s_ly.unsafe_load[width=8](r + k) + p_wy.unsafe_load[width=8](pr_row + k))
                s_wz.unsafe_store(r + k, s_lz.unsafe_load[width=8](r + k) + p_wz.unsafe_load[width=8](pr_row + k))
                k += 8
            while k < n:
                s_wx[unsafe_offset=r + k] = s_lx[unsafe_offset=r + k] + p_wx[unsafe_offset=pr_row + k]
                s_wy[unsafe_offset=r + k] = s_ly[unsafe_offset=r + k] + p_wy[unsafe_offset=pr_row + k]
                s_wz[unsafe_offset=r + k] = s_lz[unsafe_offset=r + k] + p_wz[unsafe_offset=pr_row + k]
                k += 1
        else:
            var k = 0
            while k + 8 <= n:
                s_wx.unsafe_store(r + k, s_lx.unsafe_load[width=8](r + k))
                s_wy.unsafe_store(r + k, s_ly.unsafe_load[width=8](r + k))
                s_wz.unsafe_store(r + k, s_lz.unsafe_load[width=8](r + k))
                k += 8
            while k < n:
                s_wx[unsafe_offset=r + k] = s_lx[unsafe_offset=r + k]
                s_wy[unsafe_offset=r + k] = s_ly[unsafe_offset=r + k]
                s_wz[unsafe_offset=r + k] = s_lz[unsafe_offset=r + k]
                k += 1
        idx += 1
    return hdr.total_updated
