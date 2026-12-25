"""Freestanding PAL-backed compiled WavePlan cache for O(runs) SIMD hierarchy propagation."""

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
from ecs.row_site import f32_column
from ecs.world_core import EcsWorld, _round_page_4k, free_pages

comptime WAVE_CHAIN: UInt32 = 0
comptime WAVE_SAME_PARENT: UInt32 = 1
comptime WAVE_FANOUT_1: UInt32 = 2
comptime WAVE_FANOUT_2: UInt32 = 3
comptime WAVE_ROOT_COPY: UInt32 = 4
comptime WAVE_ROOT_CHAIN: UInt32 = 5
comptime WAVE_FANOUT_K: UInt32 = 6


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
    var count: UInt16
    var fan: UInt16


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


# Out of line: a scan needs it once per slab pair, and inlined it takes registers from the loop over the nodes.
@no_inline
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


@always_inline
def _depth_at(world: EcsWorld, s: UInt64, row: Int) -> Int:
    if row >= Int(slab_header(s)[].entity_count):
        return 0
    return world.entities()[unsafe_offset=Int(entity_index(slab_col_entity_ids(s)[unsafe_offset=row]))].depth()


@no_inline
def _root_chain_rows(world: EcsWorld, s: UInt64, root_row: Int) -> Int:
    """Rows of the chain that a root heads, or 0 if its first child does not continue it."""
    var eids = slab_col_entity_ids(s)
    var rows = Int(slab_header(s)[].entity_count)
    var end = root_row + 1
    while end < rows and _entity_continues_parent(world, eids[unsafe_offset=end]):
        end += 1
    return end - root_row if end > root_row + 1 else 0


@always_inline
def _parent_chain_covers(world: EcsWorld, n: HierarchyNode, d: Int) -> Bool:
    """True if the chain that holds the parent of `n` runs through `n`, which continues that parent."""
    if d == 1:
        # Same test as at depth 0: a root heads a chain if it has a node and the row after its child is at depth 2.
        return (
            _depth_at(world, n.self_slab, Int(n.self_row) + 1) == 2
            and world.wave_slot_of(Int(entity_index(n.parent_entity))) != 0
        )
    return _entity_continues_parent(world, n.parent_entity)


@always_inline
def _is_child(n0: HierarchyNode, nk: HierarchyNode, parent: Int, child: Int) -> Bool:
    """True if `nk` lies `child` rows below `n0` and its parent `parent` rows below the parent of `n0`."""
    return (
        Int(nk.parent_row) == Int(n0.parent_row) + parent
        and Int(nk.self_row) == Int(n0.self_row) + child
        and nk.self_slab == n0.self_slab
        and nk.parent_slab == n0.parent_slab
    )


@fieldwise_init
struct WavePlanWriter(TrivialRegisterPassable):
    """Appends ops and batches to the plan buffer. Counts what does not fit."""

    var op_at: Int
    var batch_at: Int
    var batch_cnt: Int
    var op_cnt: Int
    var upd: Int

    @always_inline
    def batch(self) -> Pointer[WaveBatch, MutUntrackedOrigin]:
        """The batch that takes the next op. Only once it is known to fit."""
        return Pointer[WaveBatch, MutUntrackedOrigin](unsafe_from_address=self.batch_at)

    @always_inline
    def add_batch(mut self, batch: WaveBatch):
        self.batch_at -= size_of[WaveBatch]()
        self.batch_cnt += 1
        if self.op_at <= self.batch_at:
            self.batch()[] = batch

    @always_inline
    def add_op(mut self, op: WaveOp):
        if self.op_at + size_of[WaveOp]() <= self.batch_at:
            Pointer[WaveOp, MutUntrackedOrigin](unsafe_from_address=self.op_at)[] = op
            self.batch()[].op_count += 1
        self.op_at += size_of[WaveOp]()
        self.op_cnt += 1


@no_inline
def _scan_depth[roots: Bool](world: EcsWorld, mut plan: WavePlanWriter, d: Int, local_cid: Int, world_cid: Int):
    """Compiles one depth bucket. Apart for the roots, so that neither loop keeps the state of the other in registers."""
    var cnt = Int(world.depth_counts()[unsafe_offset=d])
    var bd = world.depth_bucket_at(d)
    var last_s: UInt64 = 0
    var last_ps: UInt64 = 0
    var batch = WaveBatch(0, 0, 0, 0, 0, 0, 0, 0, 0)
    var new_pair = True
    var i = 0
    while i < cnt:
        var n0 = bd[unsafe_offset=i]
        var s = n0.self_slab
        if s == 0:
            i += 1
            continue
        var ps = n0.parent_slab
        var chained = not roots and _continues_parent(bd, i, cnt)
        # The chain that holds the parent already runs through this row.
        if chained and _parent_chain_covers(world, n0, d):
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
        var fan = 1
        # A parent without the world component contributes nothing, as if the child were a root.
        if roots or ps == 0 or batch.p_world == 0:
            mode = WAVE_ROOT_COPY
            pr0 = 0
            while i + run < cnt:
                var nk = bd[unsafe_offset=i + run]
                if nk.self_slab != s or nk.parent_slab != ps or Int(nk.self_row) != r0 + run:
                    break
                run += 1
            nodes = run
            comptime if roots:
                var chain = 0
                if _depth_at(world, s, r0 + run + 1) == 2:
                    chain = _root_chain_rows(world, s, r0 + run - 1)
                if chain > 0 and run > 1:
                    # The last root heads a chain: leave it for the next op.
                    run -= 1
                    nodes = run
                elif chain > 0 or (run == 1 and batch.mode == WAVE_ROOT_CHAIN and not new_pair):
                    mode = WAVE_ROOT_CHAIN
                    run = max(chain, 1)
        elif chained:
            var eids = slab_col_entity_ids(s)
            var rows = Int(slab_header(s)[].entity_count)
            while r0 + run < rows and _entity_continues_parent(world, eids[unsafe_offset=r0 + run]):
                run += 1
        else:
            while i + run < cnt and _is_child(n0, bd[unsafe_offset=i + run], 0, run):
                run += 1
            nodes = run
            if run > 1 or (batch.mode == WAVE_SAME_PARENT and not new_pair):
                mode = WAVE_SAME_PARENT
            if run <= TILE_WIDTH:
                # Whole parents that follow with as many children each.
                var parents = 1
                var end = run
                var k = 0
                while i + end < cnt and _is_child(n0, bd[unsafe_offset=i + end], parents, end):
                    end += 1
                    k += 1
                    if k == run:
                        k = 0
                        parents += 1
                if parents >= (3 if run == 1 else 2 if run == 2 else 4):
                    mode = WAVE_FANOUT_1 if run == 1 else WAVE_FANOUT_2 if run == 2 else WAVE_FANOUT_K
                    fan = run
                    run = parents
                    nodes = parents * fan
        if new_pair or mode != batch.mode:
            new_pair = False
            batch.mode = mode
            plan.add_batch(batch)
        plan.add_op(WaveOp(UInt16(r0), UInt16(pr0), UInt16(run), UInt16(fan)))
        plan.upd += max(nodes, run)
        i += nodes


def _scan_wave_plan(world: EcsWorld, buf: Int, buf_bytes: Int, local_cid: Int, world_cid: Int) -> WavePlanHeader:
    """Compiles the depth buckets into the buffer. Counts what does not fit, so the caller can size a new one."""
    var plan = WavePlanWriter(buf + size_of[WavePlanHeader](), buf + buf_bytes, 0, 0, 0)
    for d in range(MAX_DEPTH_LEVELS):
        if world.depth_counts()[unsafe_offset=d] == 0 or world.depth_level_ptrs()[unsafe_offset=d] == 0:
            continue
        if d == 0:
            _scan_depth[True](world, plan, d, local_cid, world_cid)
        else:
            _scan_depth[False](world, plan, d, local_cid, world_cid)
    return WavePlanHeader(
        UInt32(plan.batch_cnt), UInt32(plan.op_cnt), UInt32(plan.upd), _pack_wave_cids(local_cid, world_cid)
    )


@always_inline
def _plan_header(world: EcsWorld) -> Pointer[WavePlanHeader, MutUntrackedOrigin]:
    """Start of the plan buffer. Only while `wave_plan_ptr` is not 0."""
    return Pointer[WavePlanHeader, MutUntrackedOrigin](unsafe_from_address=Int(world.wave_plan_ptr))


@always_inline
def _wave_plan_matches(world: EcsWorld, local_cid: Int, world_cid: Int) -> Bool:
    if world.wave_plan_dirty != 0 or world.wave_plan_ptr == 0:
        return False
    return _plan_header(world)[].comp_pair_packed == _pack_wave_cids(local_cid, world_cid)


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
            free_pages(Pointer(to=world.free_fn_addr).unsafe_bitcast[FreePagesFn]()[], world.wave_plan_ptr, world.wave_plan_bytes)
        world.wave_plan_ptr = new_addr
        world.wave_plan_bytes = needed
        hdr = _scan_wave_plan(world, Int(new_addr), Int(needed), local_cid, world_cid)
    _plan_header(world)[] = hdr
    world.wave_plan_dirty = 0
    return True


@always_inline
def _column(x_col: UInt64, stride: UInt32, axis: Int) -> Pointer[Float32, MutUntrackedOrigin]:
    return f32_column(x_col, Int(stride), axis)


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
def _run_root_chains[mark: Bool](b: WaveBatch, ops: Pointer[WaveOp, MutUntrackedOrigin]) -> UInt64:
    """Chains that start at a root. With no parent columns to hold, there are registers left to store four rows at once."""
    var c = WaveColumns[mark](b)
    for i in range(Int(b.op_count)):
        var op = ops[unsafe_offset=i]
        # -0.0 is the additive identity: a root keeps the exact bits of its local position.
        var x: Float32 = -0.0
        var y: Float32 = -0.0
        var z: Float32 = -0.0
        var r = Int(op.self_row)
        var end = r + Int(op.count)
        while r + 4 <= end:
            var x0 = x + c.lx[unsafe_offset=r]
            var y0 = y + c.ly[unsafe_offset=r]
            var z0 = z + c.lz[unsafe_offset=r]
            var x1 = x0 + c.lx[unsafe_offset=r + 1]
            var y1 = y0 + c.ly[unsafe_offset=r + 1]
            var z1 = z0 + c.lz[unsafe_offset=r + 1]
            var x2 = x1 + c.lx[unsafe_offset=r + 2]
            var y2 = y1 + c.ly[unsafe_offset=r + 2]
            var z2 = z1 + c.lz[unsafe_offset=r + 2]
            x = x2 + c.lx[unsafe_offset=r + 3]
            y = y2 + c.ly[unsafe_offset=r + 3]
            z = z2 + c.lz[unsafe_offset=r + 3]
            c.store(
                r,
                SIMD[DType.float32, 4](x0, x1, x2, x),
                SIMD[DType.float32, 4](y0, y1, y2, y),
                SIMD[DType.float32, 4](z0, z1, z2, z),
            )
            r += 4
        while r < end:
            x += c.lx[unsafe_offset=r]
            y += c.ly[unsafe_offset=r]
            z += c.lz[unsafe_offset=r]
            c.store(r, x, y, z)
            r += 1
    return c.moved


@always_inline
def _add_to_run[mark: Bool](mut c: WaveColumns[mark], first: Int, end: Int, px: Float32, py: Float32, pz: Float32):
    var row = first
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


@no_inline
def _run_siblings[mark: Bool](b: WaveBatch, ops: Pointer[WaveOp, MutUntrackedOrigin]) -> UInt64:
    var c = WaveColumns[mark](b)
    var px = _column(b.p_world, b.p_stride, 0)
    var py = _column(b.p_world, b.p_stride, 1)
    var pz = _column(b.p_world, b.p_stride, 2)
    for i in range(Int(b.op_count)):
        var op = ops[unsafe_offset=i]
        var pr = Int(op.parent_row)
        var row = Int(op.self_row)
        _add_to_run(c, row, row + Int(op.count), px[unsafe_offset=pr], py[unsafe_offset=pr], pz[unsafe_offset=pr])
    return c.moved


@no_inline
def _run_fanout_k[mark: Bool](b: WaveBatch, ops: Pointer[WaveOp, MutUntrackedOrigin]) -> UInt64:
    var c = WaveColumns[mark](b)
    var px = _column(b.p_world, b.p_stride, 0)
    var py = _column(b.p_world, b.p_stride, 1)
    var pz = _column(b.p_world, b.p_stride, 2)
    for i in range(Int(b.op_count)):
        var op = ops[unsafe_offset=i]
        var fan = Int(op.fan)
        var row = Int(op.self_row)
        var pr = Int(op.parent_row)
        var end = row + Int(op.count) * fan
        # Eight rows per parent: the children of the next one overwrite the excess. `mark` would see it as a move, and
        # a column that is both local and world would add it.
        if not mark and b.s_local != b.s_world:
            while row + 8 <= end:
                c.add(
                    row,
                    SIMD[DType.float32, 8](px[unsafe_offset=pr]),
                    SIMD[DType.float32, 8](py[unsafe_offset=pr]),
                    SIMD[DType.float32, 8](pz[unsafe_offset=pr]),
                )
                row += fan
                pr += 1
        while row < end:
            _add_to_run(c, row, row + fan, px[unsafe_offset=pr], py[unsafe_offset=pr], pz[unsafe_offset=pr])
            row += fan
            pr += 1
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
    var plan = _plan_header(world)
    var hdr = plan[]
    var ops = plan.unsafe_offset(1).unsafe_bitcast[WaveOp]()
    var batch = plan.unsafe_bitcast[UInt8]().unsafe_offset(Int(world.wave_plan_bytes)).unsafe_bitcast[WaveBatch]()
    for _ in range(Int(hdr.batch_count)):
        batch = batch.unsafe_offset(-1)
        var b = batch[]
        var moved: UInt64
        if b.mode == WAVE_CHAIN:
            moved = _run_chains[mark](b, ops)
        elif b.mode == WAVE_ROOT_CHAIN:
            moved = _run_root_chains[mark](b, ops)
        elif b.mode == WAVE_SAME_PARENT:
            moved = _run_siblings[mark](b, ops)
        elif b.mode == WAVE_FANOUT_K:
            moved = _run_fanout_k[mark](b, ops)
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
