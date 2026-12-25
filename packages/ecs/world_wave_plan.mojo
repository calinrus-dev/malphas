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
    slab_col_byte_offset,
    slab_blob_col_addr,
    pop_next_dirty_tile,
)
from ecs.slab_ops import slab_slot_mark_row
from ecs.archetype import HierarchyNode, MAX_DEPTH_LEVELS, entity_index
from ecs.world_core import EcsWorld, _round_page_4k

comptime WAVE_CHAIN: UInt32 = 0
comptime WAVE_SAME_PARENT: UInt32 = 1
comptime WAVE_FANOUT_1: UInt32 = 2
comptime WAVE_FANOUT_2: UInt32 = 3
comptime WAVE_ROOT_COPY: UInt32 = 4


@always_inline
def _pack_wave_cids(local_cid: Int, world_cid: Int) -> UInt32:
    return UInt32((local_cid & 0xFFFF) | ((world_cid & 0xFFFF) << 16))


@fieldwise_init
struct WavePlanHeader(TrivialRegisterPassable):
    """16-byte header of a compiled PAL WavePlan buffer. Ops follow it, and batches grow down from the end."""

    var batch_count: UInt32
    var op_count: UInt32
    var total_updated: UInt32
    var comp_pair_packed: UInt32

    @always_inline
    def needed_bytes(self) -> Int:
        return size_of[Self]() + Int(self.op_count) * size_of[WaveOp]() + Int(self.batch_count) * size_of[WaveBatch]()


@fieldwise_init
struct WaveBatch(TrivialRegisterPassable):
    """56-byte run of ops of one mode on a (self_slab, parent_slab) pair.

    Holds the resolved x columns. The y and z columns follow at the stride.
    """

    var s_local: UInt64
    var s_world: UInt64
    var p_world: UInt64
    var s_stride: UInt32
    var p_stride: UInt32
    var s_slab: UInt64
    var s_world_slot: UInt64
    var mode: UInt32
    var op_count: UInt32


@fieldwise_init
struct WaveOp(TrivialRegisterPassable):
    """8-byte compiled hierarchy wave operation (fits 8 ops per 64B cache line)."""

    var self_row: UInt16
    var parent_row: UInt16
    var count: UInt32


@always_inline
def _resolve_3f_cols(world: EcsWorld, s: UInt64, cid: Int) -> Tuple[UInt64, UInt64]:
    """Address of the x column of a core (`local` 0, `world` 2) or user 3xF32 planar component and its blob slot, or zeros if the slab lacks it."""
    var sh = slab_header(s)[]
    if cid < 64:
        var x_col = COL_LOCAL_X if cid == 0 else COL_WORLD_X
        if not slab_has_col(sh, x_col):
            return (0, 0)
        return (s + UInt64(slab_col_byte_offset(sh, x_col)), 0)
    if sh.entity_count == 0:
        return (0, 0)
    var e0 = slab_col_entity_ids(s)[unsafe_offset=0]
    var a_idx = Int(world.entities()[unsafe_offset=Int(entity_index(e0))].archetype_idx)
    var arch_p = world.archetypes().unsafe_offset(a_idx)
    var slot = arch_p[].find_blob_slot(UInt8(cid))
    if slot < 0 or ((arch_p[].blob_planar_mask >> UInt32(slot)) & 1) == 0:
        return (0, 0)
    return (slab_blob_col_addr(s, sh, slot, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask), UInt64(slot))


@always_inline
def _resolve_batch(world: EcsWorld, s: UInt64, ps: UInt64, local_cid: Int, world_cid: Int) -> WaveBatch:
    var lc = _resolve_3f_cols(world, s, local_cid)
    var wc = _resolve_3f_cols(world, s, world_cid)
    var stride = UInt32(slab_header(s)[].col_stride_64) << 6
    var p_world: UInt64 = 0
    var p_stride = stride
    if ps == s:
        p_world = wc[0]
    elif ps != 0:
        p_world = _resolve_3f_cols(world, ps, world_cid)[0]
        p_stride = UInt32(slab_header(ps)[].col_stride_64) << 6
    return WaveBatch(lc[0], wc[0], p_world, stride, p_stride, s, wc[1], WAVE_CHAIN, 0)


@always_inline
def _continues_parent(bucket: Pointer[HierarchyNode, MutUntrackedOrigin], i: Int, cnt: Int) -> Bool:
    """True if node `i` sits one row below its parent and starts no sibling run."""
    var n = bucket[unsafe_offset=i]
    if n.parent_slab != n.self_slab or Int(n.self_row) != Int(n.parent_row) + 1:
        return False
    if i + 1 >= cnt:
        return True
    var nk = bucket[unsafe_offset=i + 1]
    return (
        nk.self_slab != n.self_slab
        or nk.parent_slab != n.parent_slab
        or nk.parent_row != n.parent_row
        or Int(nk.self_row) != Int(n.self_row) + 1
    )


@always_inline
def _entity_continues_parent(world: EcsWorld, entity_id: UInt64) -> Bool:
    var idx = Int(entity_index(entity_id))
    var ws1 = world.wave_slot_of(idx)
    if ws1 == 0:
        return False
    var d = world.entities()[unsafe_offset=idx].depth()
    return _continues_parent(world.depth_bucket_at(d), Int(ws1) - 1, Int(world.depth_counts()[unsafe_offset=d]))


def _scan_wave_plan(world: EcsWorld, buf: Int, buf_bytes: Int, local_cid: Int, world_cid: Int) -> WavePlanHeader:
    """Compiles the depth buckets into the buffer. Counts what does not fit, so the caller can size a new one."""
    var d_cnts = world.depth_counts()
    var d_ptrs = world.depth_level_ptrs()
    var op_at = buf + size_of[WavePlanHeader]()
    var batch_at = buf + buf_bytes
    var batch_cnt = 0
    var op_cnt = 0
    var upd: UInt32 = 0

    for d in range(MAX_DEPTH_LEVELS):
        var cnt = Int(d_cnts[unsafe_offset=d])
        if cnt == 0 or d_ptrs[unsafe_offset=d] == 0:
            continue
        var last_s: UInt64 = 0
        var last_ps: UInt64 = 0
        var batch = WaveBatch(0, 0, 0, 0, 0, 0, 0, 0, 0)
        var new_pair = True
        var bd = world.depth_bucket_at(d)
        var i = 0
        while i < cnt:
            var n0 = bd[unsafe_offset=i]
            var s = n0.self_slab
            if s == 0:
                i += 1
                continue
            var ps = n0.parent_slab
            var chained = _continues_parent(bd, i, cnt)
            # The chain that holds the parent already runs through this row.
            if chained and _entity_continues_parent(world, n0.parent_entity):
                i += 1
                continue
            if s != last_s or ps != last_ps:
                batch = _resolve_batch(world, s, ps, local_cid, world_cid)
                last_s = s
                last_ps = ps
                new_pair = True
            if batch.s_local == 0 or batch.s_world == 0:
                i += 1
                continue
            var r0 = Int(n0.self_row)
            var pr0 = Int(n0.parent_row)
            var mode = WAVE_CHAIN
            var run = 1
            var nodes = 1
            var updated = 0
            # A parent without the world component contributes nothing, as if the child were a root.
            if ps == 0 or batch.p_world == 0:
                mode = WAVE_ROOT_COPY
                pr0 = 0
                while i + run < cnt:
                    var nk = bd[unsafe_offset=i + run]
                    if nk.self_slab != s or nk.parent_slab != ps or Int(nk.self_row) != r0 + run:
                        break
                    run += 1
                nodes = run
            elif chained:
                var eids = slab_col_entity_ids(s)
                var rows = Int(slab_header(s)[].entity_count)
                while r0 + run < rows and _entity_continues_parent(world, eids[unsafe_offset=r0 + run]):
                    run += 1
                updated = run
            else:
                while i + run < cnt:
                    var nk = bd[unsafe_offset=i + run]
                    if (
                        nk.self_slab != s
                        or nk.parent_slab != ps
                        or Int(nk.parent_row) != pr0
                        or Int(nk.self_row) != r0 + run
                    ):
                        break
                    run += 1
                nodes = run
                if run > 1 or (batch.mode == WAVE_SAME_PARENT and not new_pair):
                    mode = WAVE_SAME_PARENT
                if run == 2:
                    var f2 = 1
                    while i + (f2 + 1) * 2 <= cnt:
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
                        mode = WAVE_FANOUT_2
                        run = f2
                        nodes = f2 * 2
                elif run == 1:
                    var f1 = 1
                    while i + f1 < cnt:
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
                        mode = WAVE_FANOUT_1
                        run = f1
                        nodes = f1
            if new_pair or mode != batch.mode:
                new_pair = False
                batch.mode = mode
                batch_at -= size_of[WaveBatch]()
                batch_cnt += 1
                if op_at <= batch_at:
                    Pointer[WaveBatch, MutUntrackedOrigin](unsafe_from_address=batch_at)[] = batch
            if op_at + size_of[WaveOp]() <= batch_at:
                Pointer[WaveOp, MutUntrackedOrigin](unsafe_from_address=op_at)[] = WaveOp(
                    UInt16(r0), UInt16(pr0), UInt32(run)
                )
                Pointer[WaveBatch, MutUntrackedOrigin](unsafe_from_address=batch_at)[].op_count += 1
            op_at += size_of[WaveOp]()
            op_cnt += 1
            upd += UInt32(max(nodes, updated))
            i += nodes

    return WavePlanHeader(UInt32(batch_cnt), UInt32(op_cnt), upd, _pack_wave_cids(local_cid, world_cid))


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
    # The scan writes over the old plan even when the new one does not fit.
    world.wave_plan_dirty = 1
    var hdr = _scan_wave_plan(world, Int(world.wave_plan_ptr), Int(world.wave_plan_bytes), local_cid, world_cid)
    if hdr.needed_bytes() > Int(world.wave_plan_bytes):
        if world.wave_plan_ptr != 0 and world.free_fn_addr == 0:
            return False
        var needed = _round_page_4k(UInt64(hdr.needed_bytes()))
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
        hdr = _scan_wave_plan(world, Int(new_addr), Int(needed), local_cid, world_cid)
    Pointer[WavePlanHeader, MutUntrackedOrigin](unsafe_from_address=Int(world.wave_plan_ptr))[] = hdr
    world.wave_plan_dirty = 0
    return True


@always_inline
def _column(x_col: UInt64, stride: UInt32, axis: Int) -> Pointer[Float32, MutUntrackedOrigin]:
    return Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(x_col) + Int(stride) * axis)


struct WaveColumns[mark: Bool](TrivialRegisterPassable):
    """Local and world columns of a batch. With `mark`, collects the tiles whose world values change."""

    var lx: Pointer[Float32, MutUntrackedOrigin]
    var ly: Pointer[Float32, MutUntrackedOrigin]
    var lz: Pointer[Float32, MutUntrackedOrigin]
    var wx: Pointer[Float32, MutUntrackedOrigin]
    var wy: Pointer[Float32, MutUntrackedOrigin]
    var wz: Pointer[Float32, MutUntrackedOrigin]
    var moved: UInt64

    @always_inline
    def __init__(out self, b: WaveBatch):
        self.lx = _column(b.s_local, b.s_stride, 0)
        self.ly = _column(b.s_local, b.s_stride, 1)
        self.lz = _column(b.s_local, b.s_stride, 2)
        self.wx = _column(b.s_world, b.s_stride, 0)
        self.wy = _column(b.s_world, b.s_stride, 1)
        self.wz = _column(b.s_world, b.s_stride, 2)
        self.moved = 0

    @always_inline
    def store[width: SIMDLength, //](
        mut self, row: Int, x: SIMD[DType.float32, width], y: SIMD[DType.float32, width], z: SIMD[DType.float32, width]
    ):
        comptime if Self.mark:
            var differs = (
                self.wx.unsafe_load[width=width](row).ne(x)
                | self.wy.unsafe_load[width=width](row).ne(y)
                | self.wz.unsafe_load[width=width](row).ne(z)
            )
            if differs.reduce_or():
                self.moved |= (UInt64(1) << UInt64(row >> 3)) | (UInt64(1) << UInt64((row + Int(width) - 1) >> 3))
        self.wx.unsafe_store(row, x)
        self.wy.unsafe_store(row, y)
        self.wz.unsafe_store(row, z)

    @always_inline
    def add[width: SIMDLength, //](
        mut self, row: Int, px: SIMD[DType.float32, width], py: SIMD[DType.float32, width], pz: SIMD[DType.float32, width]
    ):
        """Stores local + parent for `width` rows from `row`."""
        self.store(
            row,
            self.lx.unsafe_load[width=width](row) + px,
            self.ly.unsafe_load[width=width](row) + py,
            self.lz.unsafe_load[width=width](row) + pz,
        )


# One kernel per mode, each out of line so that it keeps its columns in registers.
@no_inline
def _run_chains[mark: Bool](b: WaveBatch, ops: Pointer[WaveOp, MutUntrackedOrigin]) -> UInt64:
    var c = WaveColumns[mark](b)
    var px = _column(b.p_world, b.p_stride, 0)
    var py = _column(b.p_world, b.p_stride, 1)
    var pz = _column(b.p_world, b.p_stride, 2)
    for i in range(Int(b.op_count)):
        var op = ops[unsafe_offset=i]
        var pr = Int(op.parent_row)
        var x = px[unsafe_offset=pr]
        var y = py[unsafe_offset=pr]
        var z = pz[unsafe_offset=pr]
        var r = Int(op.self_row)
        for row in range(r, r + Int(op.count)):
            x += c.lx[unsafe_offset=row]
            y += c.ly[unsafe_offset=row]
            z += c.lz[unsafe_offset=row]
            c.store(row, x, y, z)
    return c.moved


@no_inline
def _run_siblings[mark: Bool](b: WaveBatch, ops: Pointer[WaveOp, MutUntrackedOrigin]) -> UInt64:
    var c = WaveColumns[mark](b)
    var wpx = _column(b.p_world, b.p_stride, 0)
    var wpy = _column(b.p_world, b.p_stride, 1)
    var wpz = _column(b.p_world, b.p_stride, 2)
    for i in range(Int(b.op_count)):
        var op = ops[unsafe_offset=i]
        var pr = Int(op.parent_row)
        var px = wpx[unsafe_offset=pr]
        var py = wpy[unsafe_offset=pr]
        var pz = wpz[unsafe_offset=pr]
        var row = Int(op.self_row)
        var end = row + Int(op.count)
        while row + 8 <= end:
            c.add(row, SIMD[DType.float32, 8](px), SIMD[DType.float32, 8](py), SIMD[DType.float32, 8](pz))
            row += 8
        if row + 4 <= end:
            c.add(row, SIMD[DType.float32, 4](px), SIMD[DType.float32, 4](py), SIMD[DType.float32, 4](pz))
            row += 4
        if row + 2 <= end:
            c.add(row, SIMD[DType.float32, 2](px), SIMD[DType.float32, 2](py), SIMD[DType.float32, 2](pz))
            row += 2
        if row < end:
            c.add(row, px, py, pz)
    return c.moved


@no_inline
def _run_fanout_1[mark: Bool](b: WaveBatch, ops: Pointer[WaveOp, MutUntrackedOrigin]) -> UInt64:
    var c = WaveColumns[mark](b)
    var px = _column(b.p_world, b.p_stride, 0)
    var py = _column(b.p_world, b.p_stride, 1)
    var pz = _column(b.p_world, b.p_stride, 2)
    for i in range(Int(b.op_count)):
        var op = ops[unsafe_offset=i]
        var r = Int(op.self_row)
        var pr = Int(op.parent_row)
        var n = Int(op.count)
        var k = 0
        while k + 8 <= n:
            c.add(r + k, px.unsafe_load[width=8](pr + k), py.unsafe_load[width=8](pr + k), pz.unsafe_load[width=8](pr + k))
            k += 8
        while k < n:
            c.add(r + k, px[unsafe_offset=pr + k], py[unsafe_offset=pr + k], pz[unsafe_offset=pr + k])
            k += 1
    return c.moved


@no_inline
def _run_fanout_2[mark: Bool](b: WaveBatch, ops: Pointer[WaveOp, MutUntrackedOrigin]) -> UInt64:
    var c = WaveColumns[mark](b)
    var px = _column(b.p_world, b.p_stride, 0)
    var py = _column(b.p_world, b.p_stride, 1)
    var pz = _column(b.p_world, b.p_stride, 2)
    for i in range(Int(b.op_count)):
        var op = ops[unsafe_offset=i]
        var r = Int(op.self_row)
        var pr = Int(op.parent_row)
        var n = Int(op.count)
        var k = 0
        while k + 4 <= n:
            var x4 = px.unsafe_load[width=4](pr + k)
            var y4 = py.unsafe_load[width=4](pr + k)
            var z4 = pz.unsafe_load[width=4](pr + k)
            c.add(
                r + k * 2,
                x4.join(x4).shuffle[0, 0, 1, 1, 2, 2, 3, 3](),
                y4.join(y4).shuffle[0, 0, 1, 1, 2, 2, 3, 3](),
                z4.join(z4).shuffle[0, 0, 1, 1, 2, 2, 3, 3](),
            )
            k += 4
        while k < n:
            c.add(
                r + k * 2,
                SIMD[DType.float32, 2](px[unsafe_offset=pr + k]),
                SIMD[DType.float32, 2](py[unsafe_offset=pr + k]),
                SIMD[DType.float32, 2](pz[unsafe_offset=pr + k]),
            )
            k += 1
    return c.moved


@no_inline
def _run_root_copies[mark: Bool](b: WaveBatch, ops: Pointer[WaveOp, MutUntrackedOrigin]) -> UInt64:
    var c = WaveColumns[mark](b)
    for i in range(Int(b.op_count)):
        var op = ops[unsafe_offset=i]
        var row = Int(op.self_row)
        var end = row + Int(op.count)
        while row + 8 <= end:
            c.store(
                row, c.lx.unsafe_load[width=8](row), c.ly.unsafe_load[width=8](row), c.lz.unsafe_load[width=8](row)
            )
            row += 8
        while row < end:
            c.store(row, c.lx[unsafe_offset=row], c.ly[unsafe_offset=row], c.lz[unsafe_offset=row])
            row += 1
    return c.moved


def _execute_wave_plan[mark: Bool](world: EcsWorld) -> UInt32:
    """Executes the compiled WavePlan batch by batch.

    `mark` stamps the world column of the tiles that moved. It needs a user world component: core columns have no slot.
    """
    var base = Int(world.wave_plan_ptr)
    var hdr = Pointer[WavePlanHeader, MutUntrackedOrigin](unsafe_from_address=base)[]
    var ops = Pointer[WaveOp, MutUntrackedOrigin](unsafe_from_address=base + size_of[WavePlanHeader]())
    var batch_at = base + Int(world.wave_plan_bytes)
    for _ in range(Int(hdr.batch_count)):
        batch_at -= size_of[WaveBatch]()
        var b = Pointer[WaveBatch, MutUntrackedOrigin](unsafe_from_address=batch_at)[]
        var moved: UInt64
        if b.mode == WAVE_CHAIN:
            moved = _run_chains[mark](b, ops)
        elif b.mode == WAVE_SAME_PARENT:
            moved = _run_siblings[mark](b, ops)
        elif b.mode == WAVE_FANOUT_1:
            moved = _run_fanout_1[mark](b, ops)
        elif b.mode == WAVE_FANOUT_2:
            moved = _run_fanout_2[mark](b, ops)
        else:
            moved = _run_root_copies[mark](b, ops)
        comptime if mark:
            while moved != 0:
                slab_slot_mark_row(
                    b.s_slab, Int(b.s_world_slot), pop_next_dirty_tile(moved) * TILE_WIDTH, world.change_epoch
                )
        ops = ops.unsafe_offset(Int(b.op_count))
    return hdr.total_updated
