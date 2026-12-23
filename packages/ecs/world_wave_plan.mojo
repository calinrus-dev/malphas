"""Freestanding PAL-backed compiled WavePlan cache for O(runs) SIMD hierarchy propagation."""

from std.memory import OpaquePointer
from std.sys import size_of
from math.vec import TILE_WIDTH
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.slab import (
    COL_LOCAL_X,
    COL_WORLD_X,
    slab_header,
    slab_has_col,
    slab_col_entity_ids,
    slab_col_f32,
    slab_blob_col_addr,
    pop_next_dirty_tile,
)
from ecs.slab_ops import slab_slot_mark_row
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
    """88-byte pre-resolved planar column pointers for a (self_slab, parent_slab) pair."""

    var s_lx: UInt64
    var s_ly: UInt64
    var s_lz: UInt64
    var s_wx: UInt64
    var s_wy: UInt64
    var s_wz: UInt64
    var p_wx: UInt64
    var p_wy: UInt64
    var p_wz: UInt64
    var s_slab: UInt64
    var s_world_slot: UInt64


@fieldwise_init
struct WaveOp(TrivialRegisterPassable):
    """8-byte compiled hierarchy wave operation (fits 8 ops per 64B cache line)."""

    var self_row: UInt16
    var parent_row: UInt16
    var count_mode: UInt16
    var pair_idx: UInt16


@always_inline
def _resolve_3f_cols(world: EcsWorld, s: UInt64, cid: Int) -> Tuple[UInt64, UInt64, UInt64, UInt64]:
    """Column addresses of a core (`local` 0, `world` 2) or user 3xF32 planar component and its blob slot, or zeros if the slab lacks it."""
    var sh = slab_header(s)[]
    if cid < 64:
        var x_col = COL_LOCAL_X if cid == 0 else COL_WORLD_X
        if not slab_has_col(sh, x_col):
            return (0, 0, 0, 0)
        return (
            UInt64(Int(slab_col_f32(s, x_col))), UInt64(Int(slab_col_f32(s, x_col + 1))), UInt64(Int(slab_col_f32(s, x_col + 2))), 0
        )
    if sh.entity_count == 0:
        return (0, 0, 0, 0)
    var e0 = slab_col_entity_ids(s)[unsafe_offset=0]
    var a_idx = Int(world.entities()[unsafe_offset=Int(entity_index(e0))].archetype_idx)
    var arch_p = world.archetypes().unsafe_offset(a_idx)
    var slot = arch_p[].find_blob_slot(UInt8(cid))
    if slot < 0 or ((arch_p[].blob_planar_mask >> UInt32(slot)) & 1) == 0:
        return (0, 0, 0, 0)
    var base = slab_blob_col_addr(s, sh, slot, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask)
    var st = UInt64(Int(sh.col_stride_64) << 6)
    return (base, base + st, base + st * 2, UInt64(slot))


@always_inline
def _resolve_slab_pair(world: EcsWorld, s: UInt64, ps: UInt64, local_cid: Int, world_cid: Int) -> WaveSlabPair:
    var lc = _resolve_3f_cols(world, s, local_cid)
    var wc = _resolve_3f_cols(world, s, world_cid)
    var pwc: Tuple[UInt64, UInt64, UInt64, UInt64] = (0, 0, 0, 0)
    if ps == s:
        pwc = wc
    elif ps != 0:
        pwc = _resolve_3f_cols(world, ps, world_cid)
    return WaveSlabPair(lc[0], lc[1], lc[2], wc[0], wc[1], wc[2], pwc[0], pwc[1], pwc[2], s, wc[3])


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
        var pair = WaveSlabPair(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        var bd = world.depth_bucket_at(d)
        var i = 0
        while i < cnt:
            var n0 = bd[unsafe_offset=i]
            var s = n0.self_slab
            if s == 0:
                i += 1
                continue
            var ps = n0.parent_slab
            if s != last_s or ps != last_ps:
                pair = _resolve_slab_pair(world, s, ps, local_cid, world_cid)
                last_s = s
                last_ps = ps
                if pair.s_lx != 0 and pair.s_wx != 0:
                    comptime if emit:
                        # A root copy never reads the parent, but the executor builds its pointers.
                        var stored = pair
                        if stored.p_wx == 0:
                            stored.p_wx = pair.s_wx; stored.p_wy = pair.s_wy; stored.p_wz = pair.s_wz
                        pairs_p[unsafe_offset=pair_cnt] = stored
                    pair_cnt += 1
            if pair.s_lx == 0 or pair.s_wx == 0:
                i += 1
                continue
            var pidx = UInt16((pair_cnt - 1) & 0xFFFF)
            var r0 = Int(n0.self_row)
            # A parent without the world component contributes nothing, as if the child were a root.
            if ps == 0 or pair.p_wx == 0:
                var run = 1
                while i + run < cnt and run < WAVE_OP_MAX_COUNT:
                    var nk = bd[unsafe_offset=i + run]
                    if nk.self_slab != s or nk.parent_slab != ps or Int(nk.self_row) != r0 + run:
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


@always_inline
def _store_world[width: SIMDLength, //, mark: Bool](
    wx: Pointer[Float32, MutUntrackedOrigin], wy: Pointer[Float32, MutUntrackedOrigin], wz: Pointer[Float32, MutUntrackedOrigin],
    row: Int, x: SIMD[DType.float32, width], y: SIMD[DType.float32, width], z: SIMD[DType.float32, width], mut moved: UInt64,
):
    """Stores world positions from `row`. With `mark`, adds the tiles they touch to `moved` if any value differs."""
    comptime if mark:
        var differs = wx.unsafe_load[width=width](row).ne(x) | wy.unsafe_load[width=width](row).ne(y) | wz.unsafe_load[width=width](row).ne(z)
        if differs.reduce_or():
            moved |= (UInt64(1) << UInt64(row >> 3)) | (UInt64(1) << UInt64((row + Int(width) - 1) >> 3))
    wx.unsafe_store(row, x)
    wy.unsafe_store(row, y)
    wz.unsafe_store(row, z)


@always_inline
def _mark_moved_tiles(pair: WaveSlabPair, mut moved: UInt64, epoch: UInt32):
    while moved != 0:
        slab_slot_mark_row(pair.s_slab, Int(pair.s_world_slot), pop_next_dirty_tile(moved) * TILE_WIDTH, epoch)


def _execute_wave_plan[mark: Bool](world: EcsWorld) -> UInt32:
    """Executes the compiled WavePlan with AVX2 sibling, fanout-1, fanout-2, and root kernels.

    `mark` stamps the world column of the tiles that moved. It needs a user world component: core columns have no slot.
    """
    var base = Int(world.wave_plan_ptr)
    var hdr = Pointer[WavePlanHeader, MutUntrackedOrigin](unsafe_from_address=base)[]
    var pairs_p = Pointer[WaveSlabPair, MutUntrackedOrigin](unsafe_from_address=base + Int(hdr.pairs_off))
    var ops_p = Pointer[WaveOp, MutUntrackedOrigin](unsafe_from_address=base + Int(hdr.ops_off))
    var n_ops = Int(hdr.op_count)
    # Ops reach every pair in order, so the 16-bit index only has to tell one pair from the next.
    var cur_pair: UInt16 = 0xFFFF
    var pair_i = -1
    var pair_distinct = False
    var pr = WaveSlabPair(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
    var moved: UInt64 = 0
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
        if op.pair_idx != cur_pair:
            cur_pair = op.pair_idx
            pair_i += 1
            comptime if mark: _mark_moved_tiles(pr, moved, world.change_epoch)
            pr = pairs_p[unsafe_offset=pair_i]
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
            _store_world[mark](
                s_wx, s_wy, s_wz, r,
                p_wx[unsafe_offset=pr_row] + s_lx[unsafe_offset=r],
                p_wy[unsafe_offset=pr_row] + s_ly[unsafe_offset=r],
                p_wz[unsafe_offset=pr_row] + s_lz[unsafe_offset=r],
                moved,
            )
            idx += 1
            if pair_distinct:
                while idx + 1 < n_ops:
                    var o0 = ops_p[unsafe_offset=idx]
                    var o1 = ops_p[unsafe_offset=idx + 1]
                    if o0.pair_idx != cur_pair or o1.pair_idx != cur_pair or o0.count_mode != 1 or o1.count_mode != 1:
                        break
                    var r0 = Int(o0.self_row); var pr0 = Int(o0.parent_row)
                    var r1 = Int(o1.self_row); var pr1 = Int(o1.parent_row)
                    var ox0 = p_wx[unsafe_offset=pr0] + s_lx[unsafe_offset=r0]
                    var oy0 = p_wy[unsafe_offset=pr0] + s_ly[unsafe_offset=r0]
                    var oz0 = p_wz[unsafe_offset=pr0] + s_lz[unsafe_offset=r0]
                    var ox1 = p_wx[unsafe_offset=pr1] + s_lx[unsafe_offset=r1]
                    var oy1 = p_wy[unsafe_offset=pr1] + s_ly[unsafe_offset=r1]
                    var oz1 = p_wz[unsafe_offset=pr1] + s_lz[unsafe_offset=r1]
                    _store_world[mark](s_wx, s_wy, s_wz, r0, ox0, oy0, oz0, moved)
                    _store_world[mark](s_wx, s_wy, s_wz, r1, ox1, oy1, oz1, moved)
                    idx += 2
            else:
                while idx < n_ops:
                    var o0 = ops_p[unsafe_offset=idx]
                    if o0.pair_idx != cur_pair or o0.count_mode != 1:
                        break
                    var r0 = Int(o0.self_row); var pr0 = Int(o0.parent_row)
                    _store_world[mark](
                        s_wx, s_wy, s_wz, r0,
                        p_wx[unsafe_offset=pr0] + s_lx[unsafe_offset=r0],
                        p_wy[unsafe_offset=pr0] + s_ly[unsafe_offset=r0],
                        p_wz[unsafe_offset=pr0] + s_lz[unsafe_offset=r0],
                        moved,
                    )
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
                _store_world[mark](
                    s_wx, s_wy, s_wz, r + k,
                    s_lx.unsafe_load[width=8](r + k) + SIMD[DType.float32, 8](px),
                    s_ly.unsafe_load[width=8](r + k) + SIMD[DType.float32, 8](py),
                    s_lz.unsafe_load[width=8](r + k) + SIMD[DType.float32, 8](pz),
                    moved,
                )
                k += 8
            if k + 4 <= n:
                _store_world[mark](
                    s_wx, s_wy, s_wz, r + k,
                    s_lx.unsafe_load[width=4](r + k) + SIMD[DType.float32, 4](px),
                    s_ly.unsafe_load[width=4](r + k) + SIMD[DType.float32, 4](py),
                    s_lz.unsafe_load[width=4](r + k) + SIMD[DType.float32, 4](pz),
                    moved,
                )
                k += 4
            if k + 2 <= n:
                _store_world[mark](
                    s_wx, s_wy, s_wz, r + k,
                    s_lx.unsafe_load[width=2](r + k) + SIMD[DType.float32, 2](px),
                    s_ly.unsafe_load[width=2](r + k) + SIMD[DType.float32, 2](py),
                    s_lz.unsafe_load[width=2](r + k) + SIMD[DType.float32, 2](pz),
                    moved,
                )
                k += 2
            if k < n:
                _store_world[mark](
                    s_wx, s_wy, s_wz, r + k,
                    px + s_lx[unsafe_offset=r + k],
                    py + s_ly[unsafe_offset=r + k],
                    pz + s_lz[unsafe_offset=r + k],
                    moved,
                )
        elif mode == WAVE_OP_FANOUT_2:
            var k = 0
            while k + 4 <= n:
                var px4 = p_wx.unsafe_load[width=4](pr_row + k)
                var py4 = p_wy.unsafe_load[width=4](pr_row + k)
                var pz4 = p_wz.unsafe_load[width=4](pr_row + k)
                var cr = r + k * 2
                _store_world[mark](
                    s_wx, s_wy, s_wz, cr,
                    s_lx.unsafe_load[width=8](cr) + px4.join(px4).shuffle[0, 0, 1, 1, 2, 2, 3, 3](),
                    s_ly.unsafe_load[width=8](cr) + py4.join(py4).shuffle[0, 0, 1, 1, 2, 2, 3, 3](),
                    s_lz.unsafe_load[width=8](cr) + pz4.join(pz4).shuffle[0, 0, 1, 1, 2, 2, 3, 3](),
                    moved,
                )
                k += 4
            while k < n:
                var px = p_wx[unsafe_offset=pr_row + k]
                var py = p_wy[unsafe_offset=pr_row + k]
                var pz = p_wz[unsafe_offset=pr_row + k]
                var cr = r + k * 2
                _store_world[mark](
                    s_wx, s_wy, s_wz, cr,
                    s_lx.unsafe_load[width=2](cr) + SIMD[DType.float32, 2](px),
                    s_ly.unsafe_load[width=2](cr) + SIMD[DType.float32, 2](py),
                    s_lz.unsafe_load[width=2](cr) + SIMD[DType.float32, 2](pz),
                    moved,
                )
                k += 1
        elif mode == WAVE_OP_FANOUT_1:
            var k = 0
            while k + 8 <= n:
                _store_world[mark](
                    s_wx, s_wy, s_wz, r + k,
                    s_lx.unsafe_load[width=8](r + k) + p_wx.unsafe_load[width=8](pr_row + k),
                    s_ly.unsafe_load[width=8](r + k) + p_wy.unsafe_load[width=8](pr_row + k),
                    s_lz.unsafe_load[width=8](r + k) + p_wz.unsafe_load[width=8](pr_row + k),
                    moved,
                )
                k += 8
            while k < n:
                _store_world[mark](
                    s_wx, s_wy, s_wz, r + k,
                    s_lx[unsafe_offset=r + k] + p_wx[unsafe_offset=pr_row + k],
                    s_ly[unsafe_offset=r + k] + p_wy[unsafe_offset=pr_row + k],
                    s_lz[unsafe_offset=r + k] + p_wz[unsafe_offset=pr_row + k],
                    moved,
                )
                k += 1
        else:
            var k = 0
            while k + 8 <= n:
                _store_world[mark](
                    s_wx, s_wy, s_wz, r + k,
                    s_lx.unsafe_load[width=8](r + k),
                    s_ly.unsafe_load[width=8](r + k),
                    s_lz.unsafe_load[width=8](r + k),
                    moved,
                )
                k += 8
            while k < n:
                _store_world[mark](
                    s_wx, s_wy, s_wz, r + k,
                    s_lx[unsafe_offset=r + k],
                    s_ly[unsafe_offset=r + k],
                    s_lz[unsafe_offset=r + k],
                    moved,
                )
                k += 1
        idx += 1
    comptime if mark: _mark_moved_tiles(pr, moved, world.change_epoch)
    return hdr.total_updated
