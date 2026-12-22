from std.sys import size_of
from std.sys.intrinsics import prefetch, PrefetchOptions
from math.vec import TILE_WIDTH, TileF32
from math.xform import sincos_tile_fast
from ecs.types import DispatchJobsFn
from ecs.slab import (
    SLAB_HEADER_BYTES,
    SLAB_FLAG_HAS_SYNCED_ENTS,
    DIRTY_CH_XFORM,
    DIRTY_CH_KINEMATICS,
    DIRTY_CH_EDITOR,
    COMP_TRANSFORM,
    COMP_VELOCITY,
    COMP_WORLD,
    COMP_RENDER,
    COMP_HIERARCHY,
    COMP_PREFAB,
    COMP_DISABLED,
    COMP_DATA,
    COL_LOCAL_X,
    COL_LOCAL_Y,
    COL_LOCAL_Z,
    COL_VEL_X,
    COL_VEL_Y,
    COL_VEL_Z,
    COL_WORLD_X,
    COL_WORLD_Y,
    COL_WORLD_Z,
    COL_YAW,
    COL_DATA_0,
    slab_header,
    slab_has_col,
    slab_planar_base,
    slab_get_tile_epoch,
    slab_col_entity_ids,
    slab_mark_row_epoch,
    slab_col_f32,
    slab_mark_all_epochs,
    pop_next_dirty_tile,
)
from ecs.archetype import (
    RESIDENCY_CPU_HOT,
    ENTITY_FLAG_POSITION_SYNCED,
    EntityRecord,
    entity_index,
    Archetype,
    QueryCache,
    query_refresh_cache,
)

# System Access Declarations (64-bit bitmasks verified at comptime — zero runtime conflict checks)
comptime SYS_INTEGRATE_READ: UInt64 = COMP_VELOCITY
comptime SYS_INTEGRATE_WRITE: UInt64 = COMP_TRANSFORM
comptime SYS_PROPAGATE_READ: UInt64 = COMP_HIERARCHY | COMP_TRANSFORM
comptime SYS_PROPAGATE_WRITE: UInt64 = COMP_WORLD
comptime SYS_GPU_FLUSH_READ: UInt64 = COMP_WORLD | COMP_RENDER
comptime SYS_GPU_FLUSH_WRITE: UInt64 = 0


@always_inline
def can_run_in_parallel[
    read_a: UInt64, write_a: UInt64, read_b: UInt64, write_b: UInt64
]() -> Bool:
    """Comptime proof of zero RAW/WAR/WAW hazards between two ECS systems."""
    return ((write_a & (read_b | write_b)) | (write_b & read_a)) == 0


@always_inline
def sincos_tile(x: TileF32) -> Tuple[TileF32, TileF32]:
    """
    Pure freestanding 8-wide SIMD FMA Cody-Waite + minimax sincos.
    Delegates directly to `math.xform.sincos_tile_fast` so ECS and math paths
    are bit-identical (< 2e-7 abs error on [-2*pi, 2*pi] and up to +-2e9 rad).
    """
    return sincos_tile_fast(x)


@always_inline
def _fma_col_4x(
    dst_in: Pointer[Float32, MutUntrackedOrigin],
    src_in: Pointer[Float32, MutUntrackedOrigin],
    n_tiles: Int,
    vdt: TileF32,
):
    """4x-unrolled base-only AVX2 FMA: pointer increments avoid indexed-addressing unlamination."""
    var dst = dst_in
    var src = src_in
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


def _integrate_unsynced_rows(s_addr: UInt64, entities_ptr: UInt64, dt: Float32, epoch: UInt32):
    """External motion can share a tile with ordinary velocity rows."""
    var hdr = slab_header(s_addr)
    hdr[].slab_flags &= ~SLAB_FLAG_HAS_SYNCED_ENTS
    var ids = slab_col_entity_ids(s_addr)
    var has_ents = entities_ptr != 0
    var entities = Pointer[EntityRecord, MutUntrackedOrigin](unsafe_from_address=Int(entities_ptr)) if has_ents else Pointer[EntityRecord, MutUntrackedOrigin](unsafe_from_address=64)
    for row in range(Int(hdr[].entity_count)):
        if has_ents:
            var idx = Int(entity_index(ids[unsafe_offset=row]))
            if (entities[unsafe_offset=idx].depth_and_alive & ENTITY_FLAG_POSITION_SYNCED) != 0:
                entities[unsafe_offset=idx].depth_and_alive &= ~ENTITY_FLAG_POSITION_SYNCED
                continue
        comptime for axis in range(3):
            var pos = slab_col_f32(s_addr, COL_LOCAL_X + axis)
            var vel = slab_col_f32(s_addr, COL_VEL_X + axis)
            pos[unsafe_offset=row] += vel[unsafe_offset=row] * dt
        slab_mark_row_epoch(s_addr, row, epoch, DIRTY_CH_XFORM | DIRTY_CH_KINEMATICS | DIRTY_CH_EDITOR)


@always_inline
def _prefetch_next_slab_kin(next_s_addr: UInt64, base_off: Int, vx_off: Int):
    """Exact-offset slab-boundary prefetch (zero hardcoded sizes): hides L3 latency & RFO stalls."""
    var np = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(next_s_addr))
    comptime PF_R = PrefetchOptions().for_read().high_locality().to_data_cache()
    comptime PF_W = PrefetchOptions().for_write().high_locality().to_data_cache()
    prefetch[PF_R](np)
    prefetch[PF_W](np.unsafe_offset(base_off))
    prefetch[PF_W](np.unsafe_offset(base_off + 64))
    prefetch[PF_W](np.unsafe_offset(base_off + 128))
    prefetch[PF_W](np.unsafe_offset(base_off + 192))
    prefetch[PF_R](np.unsafe_offset(vx_off))
    prefetch[PF_R](np.unsafe_offset(vx_off + 64))
    prefetch[PF_R](np.unsafe_offset(vx_off + 128))
    prefetch[PF_R](np.unsafe_offset(vx_off + 192))


@always_inline
def _integrate_slab_pure_avx2(
    s_addr: UInt64,
    vdt: TileF32,
    epoch: UInt32,
    entities_ptr: UInt64 = 0,
    next_s_addr: UInt64 = 0,
):
    """Planar W=8 column-major AVX2 integration for ordinary velocity slabs."""
    var hdr = slab_header(s_addr)
    if (hdr[].slab_flags & SLAB_FLAG_HAS_SYNCED_ENTS) != 0:
        _integrate_unsynced_rows(s_addr, entities_ptr, vdt[0], epoch)
        return
    var n_ent = Int(hdr[].entity_count)
    var n_tiles = (n_ent + TILE_WIDTH - 1) >> 3
    if n_tiles <= 0:
        return
    if (hdr[].active_col_mask & 0x3F) == 0x3F:
        var base_off = SLAB_HEADER_BYTES + Int(hdr[].epoch_col_bytes) + Int(hdr[].ent_col_bytes)
        var st = Int(hdr[].col_stride_64) << 6
        var vx_off = base_off + st * 3
        if next_s_addr != 0:
            _prefetch_next_slab_kin(next_s_addr, base_off, vx_off)
        var base = Int(s_addr) + base_off
        var px_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base)
        var vx_p = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(s_addr) + vx_off)
        if n_tiles * 32 == st:
            _fma_col_4x(px_p, vx_p, n_tiles * 3, vdt)
        else:
            _fma_col_4x(px_p, vx_p, n_tiles, vdt)
            _fma_col_4x(
                Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + st),
                Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + st * 4),
                n_tiles, vdt,
            )
            _fma_col_4x(
                Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + st * 2),
                Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + st * 5),
                n_tiles, vdt,
            )
    else:
        _fma_col_4x(slab_col_f32(s_addr, COL_LOCAL_X), slab_col_f32(s_addr, COL_VEL_X), n_tiles, vdt)
        _fma_col_4x(slab_col_f32(s_addr, COL_LOCAL_Y), slab_col_f32(s_addr, COL_VEL_Y), n_tiles, vdt)
        _fma_col_4x(slab_col_f32(s_addr, COL_LOCAL_Z), slab_col_f32(s_addr, COL_VEL_Z), n_tiles, vdt)
    slab_mark_all_epochs(s_addr, n_ent, epoch, DIRTY_CH_XFORM | DIRTY_CH_KINEMATICS | DIRTY_CH_EDITOR)


@fieldwise_init
struct IntegrateJobCtx(TrivialRegisterPassable):
    """128-byte (2 cache lines) dispatch context scaling cleanly up to 16 workers."""
    var slab_ptrs_addr: UInt64
    var dt: Float32
    var epoch: UInt32
    var pad_hdr: UInt64
    var pad0: UInt64
    var entities_ptr: UInt64
    var pad2: UInt64
    var pad3: UInt64
    var pad4: UInt64
    # Cache line 1 (+64B): 16 worker presence flags (w0..w15)
    var w0: UInt32
    var w1: UInt32
    var w2: UInt32
    var w3: UInt32
    var w4: UInt32
    var w5: UInt32
    var w6: UInt32
    var w7: UInt32
    var w8: UInt32
    var w9: UInt32
    var w10: UInt32
    var w11: UInt32
    var w12: UInt32
    var w13: UInt32
    var w14: UInt32
    var w15: UInt32


def _job_integrate_slabs(
    ctx_raw: UInt64,
    begin_idx: UInt32,
    end_idx: UInt32,
    worker_id: UInt32,
) abi("C"):
    """
    Freestanding C-ABI worker job (<= 4 scalar args) invoked by host.dispatch_jobs.
    Streams 256-bit AVX2 W=8 FMA tiles across up to 16 workers with zero locks and zero data races.
    """
    if ctx_raw == 0:
        return
    var ctx = Pointer[IntegrateJobCtx, MutUntrackedOrigin](unsafe_from_address=Int(ctx_raw))
    var w_slots = ctx[].pad0
    if w_slots != 0:
        if w_slots != 1 and worker_id < 16:
            var wid = Int(worker_id)
            var ws = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(w_slots) + (wid << 6))
            if ws[] == 0:
                ws[] = 1
    elif worker_id < 16:
        var wid = Int(worker_id)
        var w_flags = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(ctx_raw) + 64)
        if w_flags[unsafe_offset=wid] == 0:
            w_flags[unsafe_offset=wid] = 1

    var slabs = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ctx[].slab_ptrs_addr))
    var vdt = TileF32(ctx[].dt)
    var epoch = ctx[].epoch
    var ents_ptr = ctx[].entities_ptr
    for s_idx in range(Int(begin_idx), Int(end_idx)):
        var s_addr = slabs[unsafe_offset=s_idx]
        if s_addr != 0:
            _integrate_slab_pure_avx2(s_addr, vdt, epoch, ents_ptr)


@always_inline
def _dispatch_slab_slice[track_workers: Bool = True](
    job_ctx_ptr: Pointer[IntegrateJobCtx, MutUntrackedOrigin],
    slabs_addr: UInt64,
    n_slabs: Int,
    dt: Float32,
    epoch: UInt32,
    dispatch_jobs: Optional[DispatchJobsFn],
    has_dispatch: Bool,
    worker_slots_addr: UInt64 = 0,
    entities_ptr: UInt64 = 0,
) -> UInt32:
    if n_slabs <= 0 or slabs_addr == 0:
        return 0
    var slot_cfg: UInt64 = UInt64(1)
    comptime if track_workers:
        slot_cfg = worker_slots_addr
        if worker_slots_addr != 0:
            for wi in range(16):
                Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(worker_slots_addr) + (wi << 6))[] = 0
    job_ctx_ptr[] = IntegrateJobCtx(
        slabs_addr, dt, epoch, 0,
        slot_cfg, entities_ptr, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
    )
    if has_dispatch and dispatch_jobs and n_slabs > 1:
        var fn_ptr: def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None = _job_integrate_slabs
        var fn_addr = UInt64(Int(Pointer(to=fn_ptr).unsafe_bitcast[UInt64]()[]))
        dispatch_jobs.value()(fn_addr, UInt64(Int(job_ctx_ptr)), UInt32(n_slabs), UInt32(0))
    else:
        _job_integrate_slabs(UInt64(Int(job_ctx_ptr)), 0, UInt32(n_slabs), 0)
    comptime if not track_workers:
        return 0
    if worker_slots_addr != 0:
        var seen: UInt32 = 0
        for wi in range(16):
            seen += Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(worker_slots_addr) + (wi << 6))[]
        return seen
    var c = job_ctx_ptr[]
    return c.w0 + c.w1 + c.w2 + c.w3 + c.w4 + c.w5 + c.w6 + c.w7 + c.w8 + c.w9 + c.w10 + c.w11 + c.w12 + c.w13 + c.w14 + c.w15


@always_inline
def query_integrate_pos_vel_simd(
    mut qc: QueryCache,
    archetypes: Pointer[Archetype, MutUntrackedOrigin],
    arch_count: Int,
    world_arch_gen: UInt32,
    dt: Float32,
    epoch: UInt32 = 1,
    entities_ptr: UInt64 = 0,
):
    """Cached single-threaded W=8 column-major AVX2 integration + O(1) uniform_epoch over contiguous slab_ptrs."""
    query_refresh_cache(qc, archetypes, arch_count, world_arch_gen)
    var matches = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc.matches_ptr))
    var vdt = TileF32(dt)
    for m in range(Int(qc.match_count)):
        var arch_p = archetypes.unsafe_offset(Int(matches[unsafe_offset=m]))
        var s_ptrs = arch_p[].slab_ptrs_ptr
        if s_ptrs != 0:
            var s_arr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(s_ptrs))
            var n_s = Int(arch_p[].slab_count)
            for s_i in range(n_s):
                var nxt: UInt64 = s_arr[unsafe_offset=s_i + 1] if (s_i + 1 < n_s) else 0
                _integrate_slab_pure_avx2(s_arr[unsafe_offset=s_i], vdt, epoch, entities_ptr, nxt)
        else:
            var cur = arch_p[].head_slab_ptr
            while cur != 0:
                _integrate_slab_pure_avx2(cur, vdt, epoch, entities_ptr)
                cur = slab_header(cur)[].next_slab_ptr


def system_integrate_velocity_parallel[track_workers: Bool = True](
    archetypes: Pointer[Archetype, MutUntrackedOrigin],
    arch_count: Int,
    job_ctx_ptr: Pointer[IntegrateJobCtx, MutUntrackedOrigin],
    slab_scratch_ptr: Pointer[UInt64, MutUntrackedOrigin],
    max_scratch: Int,
    dt: Float32,
    epoch: UInt32,
    dispatch_jobs: Optional[DispatchJobsFn],
    has_dispatch: Bool,
    entities_ptr: UInt64 = 0,
) -> UInt32:
    """
    Zero-truncation parallel velocity integrator over contiguous Archetype.slab_ptrs:
    - Single-archetype fast path dispatches arch.slab_ptrs_ptr directly with O(1) main-thread setup
      (handles 10,000+ chunks with zero scratch copy and zero 4096-slab truncation!).
    - Multi-archetype path batches into slab_scratch_ptr and flushes each full batch so ZERO slabs drop.
    """
    comptime assert size_of[IntegrateJobCtx]() == 128, "IntegrateJobCtx must be 128 bytes (2 cache lines)"
    var req_mask = COMP_TRANSFORM | COMP_VELOCITY
    var excl_mask = COMP_DISABLED | COMP_PREFAB
    var match_count = 0
    var single_arch_idx = -1
    for a in range(arch_count):
        var arch = archetypes[unsafe_offset=a]
        if arch.residency != RESIDENCY_CPU_HOT or (arch.comp_mask & req_mask) != req_mask or (arch.comp_mask & excl_mask) != 0:
            continue
        if arch.slab_count > 0:
            match_count += 1
            single_arch_idx = a

    if match_count == 0:
        return 0

    if match_count == 1:
        var arch = archetypes[unsafe_offset=single_arch_idx]
        if arch.slab_ptrs_ptr != 0:
            var w_slots = UInt64(Int(slab_scratch_ptr)) if max_scratch >= 128 else UInt64(0)
            return _dispatch_slab_slice[track_workers](
                job_ctx_ptr, arch.slab_ptrs_ptr, Int(arch.slab_count),
                dt, epoch, dispatch_jobs, has_dispatch, w_slots, entities_ptr,
            )

    var eff_max = max(max_scratch, 1)
    var n_slabs = 0
    var max_workers_seen: UInt32 = 0
    for a in range(arch_count):
        var arch = archetypes[unsafe_offset=a]
        if arch.residency != RESIDENCY_CPU_HOT or (arch.comp_mask & req_mask) != req_mask or (arch.comp_mask & excl_mask) != 0:
            continue
        var use_arr = arch.slab_ptrs_ptr != 0
        var cnt = Int(arch.slab_count)
        var cur = arch.head_slab_ptr
        var s_i = 0
        while (s_i < cnt) if use_arr else (cur != 0):
            var s_addr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))[unsafe_offset=s_i] if use_arr else cur
            if slab_header(s_addr)[].entity_count > 0:
                slab_scratch_ptr[unsafe_offset=n_slabs] = s_addr
                n_slabs += 1
                if n_slabs >= eff_max:
                    var w = _dispatch_slab_slice[track_workers](
                        job_ctx_ptr, UInt64(Int(slab_scratch_ptr)), n_slabs,
                        dt, epoch, dispatch_jobs, has_dispatch, 0, entities_ptr,
                    )
                    if w > max_workers_seen:
                        max_workers_seen = w
                    n_slabs = 0
            if use_arr:
                s_i += 1
            else:
                cur = slab_header(s_addr)[].next_slab_ptr

    if n_slabs > 0:
        var w = _dispatch_slab_slice[track_workers](
            job_ctx_ptr, UInt64(Int(slab_scratch_ptr)), n_slabs,
            dt, epoch, dispatch_jobs, has_dispatch, 0, entities_ptr,
        )
        if w > max_workers_seen:
            max_workers_seen = w
    return max_workers_seen


def query_frag_data_scale[accumulate: Bool = True](
    mut qc: QueryCache,
    archetypes: Pointer[Archetype, MutUntrackedOrigin],
    arch_count: Int,
    world_arch_gen: UInt32,
    scale: Float32,
    epoch: UInt32 = 1,
) -> Float64:
    """Cached multi-archetype W=8 SIMD sweep over COMP_DATA + O(1) uniform_epoch."""
    query_refresh_cache(qc, archetypes, arch_count, world_arch_gen)
    var matches = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc.matches_ptr))
    var vscale = TileF32(scale)
    var acc_f64: Float64 = 0.0
    for m in range(Int(qc.match_count)):
        var arch = archetypes[unsafe_offset=Int(matches[unsafe_offset=m])]
        var n_s = Int(arch.slab_count)
        var use_arr = arch.slab_ptrs_ptr != 0
        var cur = arch.head_slab_ptr
        var s_i = 0
        while (s_i < n_s) if use_arr else (cur != 0):
            var s_addr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))[unsafe_offset=s_i] if use_arr else cur
            var h = slab_header(s_addr)[]
            var n_ent = Int(h.entity_count)
            if n_ent > 0:
                var dp = (
                    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=slab_planar_base(s_addr, h))
                    if h.active_col_mask == UInt16(1 << COL_DATA_0)
                    else slab_col_f32(s_addr, COL_DATA_0)
                )
                var full_tiles = n_ent >> 3
                comptime if accumulate:
                    var tile_acc = TileF32(0.0)
                    for t in range(full_tiles):
                        var o = t * TILE_WIDTH
                        var v = dp.unsafe_load[width=TILE_WIDTH](o) * vscale
                        dp.unsafe_store(o, v)
                        tile_acc += v
                    acc_f64 += Float64(tile_acc.reduce_add())
                    for r in range(full_tiles * TILE_WIDTH, n_ent):
                        var s_v = dp[unsafe_offset=r] * scale
                        dp[unsafe_offset=r] = s_v
                        acc_f64 += Float64(s_v)
                else:
                    var t = 0
                    while t + 4 <= full_tiles:
                        var o0 = t * TILE_WIDTH; var o1 = o0 + TILE_WIDTH; var o2 = o0 + 2 * TILE_WIDTH; var o3 = o0 + 3 * TILE_WIDTH
                        dp.unsafe_store(o0, dp.unsafe_load[width=TILE_WIDTH](o0) * vscale)
                        dp.unsafe_store(o1, dp.unsafe_load[width=TILE_WIDTH](o1) * vscale)
                        dp.unsafe_store(o2, dp.unsafe_load[width=TILE_WIDTH](o2) * vscale)
                        dp.unsafe_store(o3, dp.unsafe_load[width=TILE_WIDTH](o3) * vscale)
                        t += 4
                    while t < full_tiles:
                        var o = t * TILE_WIDTH
                        dp.unsafe_store(o, dp.unsafe_load[width=TILE_WIDTH](o) * vscale)
                        t += 1
                    for r in range(full_tiles * TILE_WIDTH, n_ent):
                        dp[unsafe_offset=r] *= scale
                slab_mark_all_epochs(s_addr, n_ent, epoch)
            if use_arr:
                s_i += 1
            else:
                cur = h.next_slab_ptr
    return acc_f64


@always_inline
def _heavy_transform_tile(
    lx: Pointer[Float32, MutUntrackedOrigin],
    ly: Pointer[Float32, MutUntrackedOrigin],
    lz: Pointer[Float32, MutUntrackedOrigin],
    vx: Pointer[Float32, MutUntrackedOrigin],
    vy: Pointer[Float32, MutUntrackedOrigin],
    vz: Pointer[Float32, MutUntrackedOrigin],
    wx: Pointer[Float32, MutUntrackedOrigin],
    wy: Pointer[Float32, MutUntrackedOrigin],
    wz: Pointer[Float32, MutUntrackedOrigin],
    o: Int,
    vdt: TileF32,
    c01: TileF32,
    c005: TileF32,
) -> TileF32:
    var px = vx.unsafe_load[width=TILE_WIDTH](o).fma(vdt, lx.unsafe_load[width=TILE_WIDTH](o))
    var py = vy.unsafe_load[width=TILE_WIDTH](o).fma(vdt, ly.unsafe_load[width=TILE_WIDTH](o))
    var pz = vz.unsafe_load[width=TILE_WIDTH](o).fma(vdt, lz.unsafe_load[width=TILE_WIDTH](o))
    lx.unsafe_store(o, px); ly.unsafe_store(o, py); lz.unsafe_store(o, pz)
    var sc = sincos_tile(px.fma(c01, py * c005))
    var rx = px.fma(sc[1], -(pz * sc[0]))
    wx.unsafe_store(o, rx); wy.unsafe_store(o, py); wz.unsafe_store(o, px.fma(sc[0], pz * sc[1]))
    return rx


def query_heavy_transform_simd(
    mut qc: QueryCache,
    archetypes: Pointer[Archetype, MutUntrackedOrigin],
    arch_count: Int,
    world_arch_gen: UInt32,
    dt: Float32,
    epoch: UInt32 = 1,
) -> Float64:
    """General SIMD W=8 heavy transform workload (pos integration + 3D Y-rotation into world_pos)."""
    query_refresh_cache(qc, archetypes, arch_count, world_arch_gen)
    var matches = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc.matches_ptr))
    var vdt = TileF32(dt)
    var c01 = TileF32(0.1)
    var c005 = TileF32(0.05)
    var total_f64: Float64 = 0.0
    for m in range(Int(qc.match_count)):
        var arch = archetypes[unsafe_offset=Int(matches[unsafe_offset=m])]
        var n_s = Int(arch.slab_count)
        var use_arr = arch.slab_ptrs_ptr != 0
        var cur = arch.head_slab_ptr
        var s_i = 0
        while (s_i < n_s) if use_arr else (cur != 0):
            var s_addr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))[unsafe_offset=s_i] if use_arr else cur
            var hdr = slab_header(s_addr)
            var n_ent = Int(hdr[].entity_count)
            var full_tiles = n_ent >> 3
            if n_ent > 0:
                var lx = slab_col_f32(s_addr, COL_LOCAL_X); var ly = slab_col_f32(s_addr, COL_LOCAL_Y); var lz = slab_col_f32(s_addr, COL_LOCAL_Z)
                var vx = slab_col_f32(s_addr, COL_VEL_X); var vy = slab_col_f32(s_addr, COL_VEL_Y); var vz = slab_col_f32(s_addr, COL_VEL_Z)
                var wx = slab_col_f32(s_addr, COL_WORLD_X); var wy = slab_col_f32(s_addr, COL_WORLD_Y); var wz = slab_col_f32(s_addr, COL_WORLD_Z)
                var slab_acc = TileF32(0.0)
                for t in range(full_tiles):
                    slab_acc += _heavy_transform_tile(lx, ly, lz, vx, vy, vz, wx, wy, wz, t * TILE_WIDTH, vdt, c01, c005)
                total_f64 += Float64(slab_acc.reduce_add())
                var rem_base = full_tiles * TILE_WIDTH
                if rem_base < n_ent:
                    var rx = _heavy_transform_tile(lx, ly, lz, vx, vy, vz, wx, wy, wz, rem_base, vdt, c01, c005)
                    for r in range(n_ent - rem_base):
                        total_f64 += Float64(rx[r])
                slab_mark_all_epochs(s_addr, n_ent, epoch, DIRTY_CH_XFORM | DIRTY_CH_KINEMATICS | DIRTY_CH_EDITOR)
            if use_arr:
                s_i += 1
            else:
                cur = hdr[].next_slab_ptr
    return total_f64


@always_inline
def _copy_local_to_world_tile(
    lx: Pointer[Float32, MutUntrackedOrigin],
    ly: Pointer[Float32, MutUntrackedOrigin],
    lz: Pointer[Float32, MutUntrackedOrigin],
    wx: Pointer[Float32, MutUntrackedOrigin],
    wy: Pointer[Float32, MutUntrackedOrigin],
    wz: Pointer[Float32, MutUntrackedOrigin],
    o: Int,
    n_ent: Int,
    mut slab_acc: TileF32,
    mut total_f64: Float64,
):
    var px = lx.unsafe_load[width=TILE_WIDTH](o)
    wx.unsafe_store(o, px)
    wy.unsafe_store(o, ly.unsafe_load[width=TILE_WIDTH](o))
    wz.unsafe_store(o, lz.unsafe_load[width=TILE_WIDTH](o))
    var rem = n_ent - o
    if rem >= TILE_WIDTH:
        slab_acc += px
    else:
        for r in range(rem):
            total_f64 += Float64(px[r])


def query_changed_since_epoch(
    mut qc: QueryCache,
    archetypes: Pointer[Archetype, MutUntrackedOrigin],
    arch_count: Int,
    world_arch_gen: UInt32,
    mut reader_last_epoch: UInt32,
    current_epoch: UInt32,
) -> Float64:
    """
    Non-Destructive Multi-Consumer Tile-Epoch Change Detection:
    O(1) clean chunk skip via slab_max_epoch, O(1) full-chunk stream via uniform_epoch,
    and exact per-tile granularity via max(uniform_epoch, tile_epochs[t]).
    """
    query_refresh_cache(qc, archetypes, arch_count, world_arch_gen)
    var matches = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc.matches_ptr))
    var last_ep = reader_last_epoch
    var total_f64: Float64 = 0.0
    for m in range(Int(qc.match_count)):
        var arch = archetypes[unsafe_offset=Int(matches[unsafe_offset=m])]
        var n_s = Int(arch.slab_count)
        var use_arr = arch.slab_ptrs_ptr != 0
        var cur = arch.head_slab_ptr
        var s_i = 0
        while (s_i < n_s) if use_arr else (cur != 0):
            var s_addr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))[unsafe_offset=s_i] if use_arr else cur
            var h = slab_header(s_addr)[]
            if h.slab_max_epoch > last_ep:
                var n_ent = Int(h.entity_count)
                var n_tiles = (n_ent + TILE_WIDTH - 1) >> 3
                var lx = slab_col_f32(s_addr, COL_LOCAL_X); var ly = slab_col_f32(s_addr, COL_LOCAL_Y); var lz = slab_col_f32(s_addr, COL_LOCAL_Z)
                var wx = slab_col_f32(s_addr, COL_WORLD_X); var wy = slab_col_f32(s_addr, COL_WORLD_Y); var wz = slab_col_f32(s_addr, COL_WORLD_Z)
                var slab_acc = TileF32(0.0)
                if h.uniform_epoch > last_ep:
                    for t in range(n_tiles):
                        _copy_local_to_world_tile(lx, ly, lz, wx, wy, wz, t * TILE_WIDTH, n_ent, slab_acc, total_f64)
                else:
                    for t in range(n_tiles):
                        if slab_get_tile_epoch(s_addr, h, t) > last_ep:
                            _copy_local_to_world_tile(lx, ly, lz, wx, wy, wz, t * TILE_WIDTH, n_ent, slab_acc, total_f64)
                total_f64 += Float64(slab_acc.reduce_add())
            if use_arr:
                s_i += 1
            else:
                cur = h.next_slab_ptr
    reader_last_epoch = current_epoch
    return total_f64


def query_sparse_changed_sweep(
    mut qc: QueryCache,
    archetypes: Pointer[Archetype, MutUntrackedOrigin],
    arch_count: Int,
    world_arch_gen: UInt32,
) -> Float64:
    """Single-consumer hardware CTZ sparse sweep over changed_sim_mask (GPU/render consumer)."""
    query_refresh_cache(qc, archetypes, arch_count, world_arch_gen)
    var matches = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc.matches_ptr))
    var total_f64: Float64 = 0.0
    for m in range(Int(qc.match_count)):
        var arch = archetypes[unsafe_offset=Int(matches[unsafe_offset=m])]
        var n_s = Int(arch.slab_count)
        var use_arr = arch.slab_ptrs_ptr != 0
        var cur = arch.head_slab_ptr
        var s_i = 0
        while (s_i < n_s) if use_arr else (cur != 0):
            var s_addr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))[unsafe_offset=s_i] if use_arr else cur
            var hdr = slab_header(s_addr)
            var mask = hdr[].dirty_pos.changed_sim_mask
            if mask != 0:
                var n_ent = Int(hdr[].entity_count)
                var lx = slab_col_f32(s_addr, COL_LOCAL_X); var ly = slab_col_f32(s_addr, COL_LOCAL_Y); var lz = slab_col_f32(s_addr, COL_LOCAL_Z)
                var wx = slab_col_f32(s_addr, COL_WORLD_X); var wy = slab_col_f32(s_addr, COL_WORLD_Y); var wz = slab_col_f32(s_addr, COL_WORLD_Z)
                var slab_acc = TileF32(0.0)
                while mask != 0:
                    var tile = pop_next_dirty_tile(mask)
                    _copy_local_to_world_tile(lx, ly, lz, wx, wy, wz, tile * TILE_WIDTH, n_ent, slab_acc, total_f64)
                total_f64 += Float64(slab_acc.reduce_add())
                hdr[].dirty_pos.clear_sim()
            if use_arr:
                s_i += 1
            else:
                cur = hdr[].next_slab_ptr
    return total_f64


from ecs.query_blobs import query_dynamic_blobs_update


# =========================================================================
# Generic Freestanding Parallel Slab Dispatcher (Zero COMP_* Hardcoding)
# =========================================================================
comptime SlabKernelFn = def(UInt64, UInt64, UInt64, UInt64) thin abi("C") -> None


@fieldwise_init
struct SlabDispatchCtx(TrivialRegisterPassable):
    """64-byte freestanding parallel slab dispatch context (<= 4 scalar C-ABI args)."""
    var slabs_addr: UInt64
    var arch_addr: UInt64
    var user_ctx: UInt64
    var kernel_fn_addr: UInt64
    var slab_count: UInt32
    var pad0: UInt32
    var pad1: UInt64
    var pad2: UInt64
    var pad3: UInt64


def _job_dispatch_planar_slabs(
    ctx_raw: UInt64,
    begin_idx: UInt32,
    end_idx: UInt32,
    worker_id: UInt32,
) abi("C"):
    if ctx_raw == 0:
        return
    var ctx = Pointer[SlabDispatchCtx, ImmAnyOrigin](unsafe_from_address=Int(ctx_raw))[]
    var slabs = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(ctx.slabs_addr))
    var kfn_raw = ctx.kernel_fn_addr
    var kfn = Pointer(to=kfn_raw).unsafe_bitcast[SlabKernelFn]()[]
    var end_i = Int(end_idx)
    var n_total = Int(ctx.slab_count)
    for s_i in range(Int(begin_idx), end_i):
        var s_addr = slabs[unsafe_offset=s_i]
        if s_addr != 0:
            var nxt: UInt64 = slabs[unsafe_offset=s_i + 1] if (s_i + 1 < n_total) else 0
            kfn(ctx.arch_addr, s_addr, nxt, ctx.user_ctx)


def query_dispatch_slabs_parallel(
    mut qc: QueryCache,
    archetypes: Pointer[Archetype, MutUntrackedOrigin],
    arch_count: Int,
    world_arch_gen: UInt32,
    kernel_fn: SlabKernelFn,
    user_ctx: UInt64,
    dispatch_jobs: Optional[DispatchJobsFn],
    has_dispatch: Bool,
) -> UInt32:
    """Dispatches any cached 256-bit QueryCache across contiguous arch.slab_ptrs with O(1) setup."""
    comptime assert size_of[SlabDispatchCtx]() == 64
    query_refresh_cache(qc, archetypes, arch_count, world_arch_gen)
    var matches = Pointer[UInt16, ImmAnyOrigin](unsafe_from_address=Int(qc.matches_ptr))
    var k_local = kernel_fn
    var k_addr = Pointer(to=k_local).unsafe_bitcast[UInt64]()[]
    var job_fn: def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None = _job_dispatch_planar_slabs
    var job_addr = Pointer(to=job_fn).unsafe_bitcast[UInt64]()[]
    var dispatched: UInt32 = 0
    for m in range(Int(qc.match_count)):
        var arch_p = archetypes.unsafe_offset(Int(matches[unsafe_offset=m]))
        var n_s = Int(arch_p[].slab_count)
        if n_s <= 0 or arch_p[].slab_ptrs_ptr == 0:
            continue
        var ctx = SlabDispatchCtx(
            arch_p[].slab_ptrs_ptr, UInt64(Int(arch_p)), user_ctx, k_addr, UInt32(n_s), 0, 0, 0, 0
        )
        var ctx_addr = UInt64(Int(Pointer(to=ctx)))
        if has_dispatch and dispatch_jobs and n_s > 1:
            dispatch_jobs.value()(job_addr, ctx_addr, UInt32(n_s), UInt32(0))
        else:
            _job_dispatch_planar_slabs(ctx_addr, 0, UInt32(n_s), 0)
        _ = ctx.slab_count
        dispatched += UInt32(n_s)
    return dispatched
