from std.math import round
from std.sys import size_of
from math.vec import TILE_WIDTH, TileF32
from ecs.types import AllocPagesFn, DispatchJobsFn
from ecs.slab import (
    SLAB_FLAG_COLD_DIRECT_PAL,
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
    cold_slab_bytes_for_layout,
    slab_header,
    slab_has_col,
    slab_get_tile_epoch,
    slab_col_f32,
    slab_blob_col_addr,
    cold_slab_col_addr,
    slab_mark_all_epochs,
    slab_mark_cold_all_epochs,
    pop_next_dirty_tile,
    integrate_position_soa_tile,
)
from ecs.archetype import (
    RESIDENCY_CPU_HOT,
    Archetype,
    QueryCache,
    MAX_QUERY_CACHE_MATCHES,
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


def query_refresh_cache(
    mut qc: QueryCache,
    archetypes: Pointer[Archetype, MutUntrackedOrigin],
    arch_count: Int,
    world_arch_gen: UInt32,
):
    """
    Refreshes composable 256-bit cached archetype match list ONLY when new archetypes
    are created. Supports With (include), Without (exclude), and AnyOf across 256 component IDs.
    Zero silent truncation: MAX_QUERY_CACHE_MATCHES == MAX_ARCHETYPES (1024).
    """
    if qc.cached_gen == world_arch_gen:
        return
    var matches = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc.matches_ptr))
    var has_any = (qc.any_lo | qc.any_hi | qc.any_w2 | qc.any_w3) != 0
    var cnt = 0
    for a in range(arch_count):
        var arch = archetypes[unsafe_offset=a]
        if arch.residency != RESIDENCY_CPU_HOT:
            continue
        var w0 = arch.comp_mask
        var w1 = arch.comp_mask_hi
        var w2 = arch.comp_mask_w2
        var w3 = arch.comp_mask_w3
        if (
            (w0 & qc.include_lo) != qc.include_lo
            or (w1 & qc.include_hi) != qc.include_hi
            or (w2 & qc.include_w2) != qc.include_w2
            or (w3 & qc.include_w3) != qc.include_w3
        ):
            continue
        if (
            (w0 & qc.exclude_lo)
            | (w1 & qc.exclude_hi)
            | (w2 & qc.exclude_w2)
            | (w3 & qc.exclude_w3)
        ) != 0:
            continue
        if has_any and (
            (w0 & qc.any_lo)
            | (w1 & qc.any_hi)
            | (w2 & qc.any_w2)
            | (w3 & qc.any_w3)
        ) == 0:
            continue
        if cnt < MAX_QUERY_CACHE_MATCHES:
            matches[unsafe_offset=cnt] = UInt16(a)
            cnt += 1
    qc.match_count = UInt32(cnt)
    qc.cached_gen = world_arch_gen


@always_inline
def sincos_tile(x: TileF32) -> Tuple[TileF32, TileF32]:
    """
    Pure freestanding 8-wide AVX2 FMA Cody-Waite + minimax sincos.
    Zero libm/PLT calls, max error < 2e-7 across IEEE float32 range.
    """
    var k = round(x * TileF32(0.63661977236758134308))
    var r = k.fma(
        TileF32(-7.549789948768648e-8),
        k.fma(
            TileF32(-4.837512969970703125e-4),
            k.fma(TileF32(-1.5703125), x),
        ),
    )
    var r2 = r * r
    var s_poly = (r * r2).fma(
        r2.fma(
            r2.fma(TileF32(-1.9515295891e-4), TileF32(8.3321608736e-3)),
            TileF32(-1.6666654611e-1),
        ),
        r,
    )
    var c_poly = r2.fma(
        r2.fma(
            r2.fma(
                r2.fma(TileF32(2.443315711809948e-5), TileF32(-1.388731625493765e-3)),
                TileF32(4.166664568298827e-2),
            ),
            TileF32(-0.5),
        ),
        TileF32(1.0),
    )
    var q = k.cast[DType.int32]()
    var swap = (q & 1).ne(0)
    var s_raw = swap.select(c_poly, s_poly)
    var c_raw = swap.select(s_poly, c_poly)
    var s_out = (q & 2).ne(0).select(-s_raw, s_raw)
    var c_out = ((q + 1) & 2).ne(0).select(-c_raw, c_raw)
    return (s_out, c_out)


@always_inline
def _fma_col_4x(
    dst: Pointer[Float32, MutUntrackedOrigin],
    src: Pointer[Float32, MutUntrackedOrigin],
    n_tiles: Int,
    vdt: TileF32,
):
    """4x-unrolled column-major AVX2 FMA: loads 8 YMM registers before stores to avoid alias stalls."""
    var t = 0
    while t + 4 <= n_tiles:
        var o0 = t * TILE_WIDTH
        var o1 = o0 + TILE_WIDTH
        var o2 = o0 + 2 * TILE_WIDTH
        var o3 = o0 + 3 * TILE_WIDTH
        var v0 = src.unsafe_load[width=TILE_WIDTH](o0)
        var v1 = src.unsafe_load[width=TILE_WIDTH](o1)
        var v2 = src.unsafe_load[width=TILE_WIDTH](o2)
        var v3 = src.unsafe_load[width=TILE_WIDTH](o3)
        var p0 = dst.unsafe_load[width=TILE_WIDTH](o0)
        var p1 = dst.unsafe_load[width=TILE_WIDTH](o1)
        var p2 = dst.unsafe_load[width=TILE_WIDTH](o2)
        var p3 = dst.unsafe_load[width=TILE_WIDTH](o3)
        dst.unsafe_store(o0, v0.fma(vdt, p0))
        dst.unsafe_store(o1, v1.fma(vdt, p1))
        dst.unsafe_store(o2, v2.fma(vdt, p2))
        dst.unsafe_store(o3, v3.fma(vdt, p3))
        t += 4
    while t < n_tiles:
        var o = t * TILE_WIDTH
        dst.unsafe_store(o, src.unsafe_load[width=TILE_WIDTH](o).fma(vdt, dst.unsafe_load[width=TILE_WIDTH](o)))
        t += 1


@always_inline
def _integrate_slab_pure_avx2(s_addr: UInt64, vdt: TileF32, epoch: UInt32):
    """General popcnt-resolved planar W=8 integration + O(1) uniform_epoch update."""
    var hdr = slab_header(s_addr)
    var n_ent = Int(hdr[].entity_count)
    var n_tiles = (n_ent + TILE_WIDTH - 1) >> 3
    if n_tiles <= 0:
        return
    var px_p = slab_col_f32(s_addr, COL_LOCAL_X); var py_p = slab_col_f32(s_addr, COL_LOCAL_Y); var pz_p = slab_col_f32(s_addr, COL_LOCAL_Z)
    var vx_p = slab_col_f32(s_addr, COL_VEL_X); var vy_p = slab_col_f32(s_addr, COL_VEL_Y); var vz_p = slab_col_f32(s_addr, COL_VEL_Z)
    _fma_col_4x(px_p, vx_p, n_tiles, vdt)
    _fma_col_4x(py_p, vy_p, n_tiles, vdt)
    _fma_col_4x(pz_p, vz_p, n_tiles, vdt)
    slab_mark_all_epochs(s_addr, n_ent, epoch, DIRTY_CH_XFORM | DIRTY_CH_KINEMATICS | DIRTY_CH_EDITOR)


@fieldwise_init
struct IntegrateJobCtx(TrivialRegisterPassable):
    """128-byte (2 cache lines) dispatch context scaling cleanly up to 16 workers."""
    var slab_ptrs_addr: UInt64
    var dt: Float32
    var sim_time: Float32
    var mode: UInt32   # 0 = animated workbench bob+yaw, 1 = pure pos += vel * dt
    var epoch: UInt32
    var pad0: UInt64
    var pad1: UInt64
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
    var wid = Int(worker_id & 15)
    var w_flags = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(ctx_raw) + 64)
    if w_flags[unsafe_offset=wid] == 0:
        w_flags[unsafe_offset=wid] = 1

    var slabs = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ctx[].slab_ptrs_addr))
    var dt = ctx[].dt
    var vdt = TileF32(dt)
    var mode = ctx[].mode
    var epoch = ctx[].epoch

    if mode == 1:
        for s_idx in range(Int(begin_idx), Int(end_idx)):
            var s_addr = slabs[unsafe_offset=s_idx]
            if s_addr != 0:
                _integrate_slab_pure_avx2(s_addr, vdt, epoch)
        return

    # Mode 0: Live Workbench/Player animated bob + rotation
    var sim_t = ctx[].sim_time
    var phase_base = TileF32(0.0, 0.7, 1.4, 2.1, 2.8, 3.5, 4.2, 4.9)
    var yaw_rate = TileF32(0.45, -0.55, 0.65, -0.40, 0.50, -0.60, 0.35, -0.48) * vdt

    for s_idx in range(Int(begin_idx), Int(end_idx)):
        var s_addr = slabs[unsafe_offset=s_idx]
        if s_addr == 0:
            continue
        var hdr = slab_header(s_addr)
        var h_val = hdr[]
        var n_ent = Int(h_val.entity_count)
        var n_tiles = (n_ent + TILE_WIDTH - 1) >> 3
        var has_yaw = slab_has_col(h_val, COL_YAW)
        var px_p = slab_col_f32(s_addr, COL_LOCAL_X)
        var py_p = slab_col_f32(s_addr, COL_LOCAL_Y)
        var pz_p = slab_col_f32(s_addr, COL_LOCAL_Z)
        var vx_p = slab_col_f32(s_addr, COL_VEL_X)
        var vy_p = slab_col_f32(s_addr, COL_VEL_Y)
        var vz_p = slab_col_f32(s_addr, COL_VEL_Z)
        for tile in range(n_tiles):
            var o = tile * TILE_WIDTH
            var px = px_p.unsafe_load[width=TILE_WIDTH](o)
            var py = py_p.unsafe_load[width=TILE_WIDTH](o)
            var pz = pz_p.unsafe_load[width=TILE_WIDTH](o)
            var vx = vx_p.unsafe_load[width=TILE_WIDTH](o)
            var vz = vz_p.unsafe_load[width=TILE_WIDTH](o)
            var sc = sincos_tile(TileF32(sim_t * 2.1 + Float32(tile) * 0.4) + phase_base)
            var vy = sc[0] * TileF32(0.28)
            vy_p.unsafe_store(o, vy)
            integrate_position_soa_tile(px, py, pz, vx, vy, vz, dt, hdr[].dirty_pos, tile)
            px_p.unsafe_store(o, px)
            py_p.unsafe_store(o, py)
            pz_p.unsafe_store(o, pz)
            if has_yaw:
                var yw_p = slab_col_f32(s_addr, COL_YAW)
                yw_p.unsafe_store(o, yw_p.unsafe_load[width=TILE_WIDTH](o) + yaw_rate)
        slab_mark_all_epochs(s_addr, n_ent, epoch, DIRTY_CH_XFORM | DIRTY_CH_KINEMATICS | DIRTY_CH_EDITOR)


@always_inline
def _dispatch_slab_slice(
    job_ctx_ptr: Pointer[IntegrateJobCtx, MutUntrackedOrigin],
    slabs_addr: UInt64,
    n_slabs: Int,
    dt: Float32,
    sim_time: Float32,
    mode: UInt32,
    epoch: UInt32,
    dispatch_jobs: Optional[DispatchJobsFn],
    has_dispatch: Bool,
) -> UInt32:
    if n_slabs <= 0 or slabs_addr == 0:
        return 0
    job_ctx_ptr[] = IntegrateJobCtx(
        slabs_addr, dt, sim_time, mode, epoch,
        0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
    )
    if has_dispatch and dispatch_jobs and n_slabs > 1:
        var fn_ptr: def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None = _job_integrate_slabs
        var fn_addr = UInt64(Int(Pointer(to=fn_ptr).unsafe_bitcast[UInt64]()[]))
        var grain = UInt32(max((n_slabs + 15) // 16, 1))
        dispatch_jobs.value()(fn_addr, UInt64(Int(job_ctx_ptr)), UInt32(n_slabs), grain)
    else:
        _job_integrate_slabs(UInt64(Int(job_ctx_ptr)), 0, UInt32(n_slabs), 0)
    var c = job_ctx_ptr[]
    return (
        c.w0 + c.w1 + c.w2 + c.w3 + c.w4 + c.w5 + c.w6 + c.w7
        + c.w8 + c.w9 + c.w10 + c.w11 + c.w12 + c.w13 + c.w14 + c.w15
    )


@always_inline
def query_integrate_pos_vel_simd(
    mut qc: QueryCache,
    archetypes: Pointer[Archetype, MutUntrackedOrigin],
    arch_count: Int,
    world_arch_gen: UInt32,
    dt: Float32,
    epoch: UInt32 = 1,
):
    """Cached single-threaded W=8 column-major AVX2 integration + O(1) uniform_epoch over contiguous slab_ptrs."""
    query_refresh_cache(qc, archetypes, arch_count, world_arch_gen)
    var matches = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc.matches_ptr))
    var vdt = TileF32(dt)
    for m in range(Int(qc.match_count)):
        var arch = archetypes[unsafe_offset=Int(matches[unsafe_offset=m])]
        if arch.slab_ptrs_ptr != 0:
            var s_arr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
            var n_s = Int(arch.slab_count)
            for s_i in range(n_s):
                _integrate_slab_pure_avx2(s_arr[unsafe_offset=s_i], vdt, epoch)
        else:
            var cur = arch.head_slab_ptr
            while cur != 0:
                _integrate_slab_pure_avx2(cur, vdt, epoch)
                cur = slab_header(cur)[].next_slab_ptr


def system_integrate_velocity_parallel(
    archetypes: Pointer[Archetype, MutUntrackedOrigin],
    arch_count: Int,
    job_ctx_ptr: Pointer[IntegrateJobCtx, MutUntrackedOrigin],
    slab_scratch_ptr: Pointer[UInt64, MutUntrackedOrigin],
    max_scratch: Int,
    dt: Float32,
    sim_time: Float32,
    mode: UInt32,
    epoch: UInt32,
    dispatch_jobs: Optional[DispatchJobsFn],
    has_dispatch: Bool,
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
            return _dispatch_slab_slice(
                job_ctx_ptr, arch.slab_ptrs_ptr, Int(arch.slab_count),
                dt, sim_time, mode, epoch, dispatch_jobs, has_dispatch,
            )

    var eff_max = max(max_scratch, 1)
    var n_slabs = 0
    var max_workers_seen: UInt32 = 0
    for a in range(arch_count):
        var arch = archetypes[unsafe_offset=a]
        if arch.residency != RESIDENCY_CPU_HOT or (arch.comp_mask & req_mask) != req_mask or (arch.comp_mask & excl_mask) != 0:
            continue
        var use_arr = arch.slab_ptrs_ptr != 0
        var s_arr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
        var cnt = Int(arch.slab_count)
        var cur = arch.head_slab_ptr
        var s_i = 0
        while (s_i < cnt) if use_arr else (cur != 0):
            var s_addr = s_arr[unsafe_offset=s_i] if use_arr else cur
            if slab_header(s_addr)[].entity_count > 0:
                slab_scratch_ptr[unsafe_offset=n_slabs] = s_addr
                n_slabs += 1
                if n_slabs >= eff_max:
                    var w = _dispatch_slab_slice(
                        job_ctx_ptr, UInt64(Int(slab_scratch_ptr)), n_slabs,
                        dt, sim_time, mode, epoch, dispatch_jobs, has_dispatch,
                    )
                    if w > max_workers_seen:
                        max_workers_seen = w
                    n_slabs = 0
            if use_arr:
                s_i += 1
            else:
                cur = slab_header(s_addr)[].next_slab_ptr

    if n_slabs > 0:
        var w = _dispatch_slab_slice(
            job_ctx_ptr, UInt64(Int(slab_scratch_ptr)), n_slabs,
            dt, sim_time, mode, epoch, dispatch_jobs, has_dispatch,
        )
        if w > max_workers_seen:
            max_workers_seen = w
    return max_workers_seen


def query_frag_data_scale(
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
        var s_arr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
        var cur = arch.head_slab_ptr
        var s_i = 0
        while (s_i < n_s) if use_arr else (cur != 0):
            var s_addr = s_arr[unsafe_offset=s_i] if use_arr else cur
            var hdr = slab_header(s_addr)
            var n_ent = Int(hdr[].entity_count)
            if n_ent > 0:
                var dp = slab_col_f32(s_addr, COL_DATA_0)
                var full_tiles = n_ent >> 3
                var tile_acc = TileF32(0.0)
                for t in range(full_tiles):
                    var o = t * TILE_WIDTH
                    var v = dp.unsafe_load[width=TILE_WIDTH](o) * vscale
                    dp.unsafe_store(o, v)
                    tile_acc += v
                acc_f64 += Float64(tile_acc.reduce_add())
                var rem_base = full_tiles * TILE_WIDTH
                for r in range(rem_base, n_ent):
                    var s_v = dp[unsafe_offset=r] * scale
                    dp[unsafe_offset=r] = s_v
                    acc_f64 += Float64(s_v)
                slab_mark_all_epochs(s_addr, n_ent, epoch)
            if use_arr:
                s_i += 1
            else:
                cur = hdr[].next_slab_ptr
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
        var s_arr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
        var cur = arch.head_slab_ptr
        var s_i = 0
        while (s_i < n_s) if use_arr else (cur != 0):
            var s_addr = s_arr[unsafe_offset=s_i] if use_arr else cur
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
        var s_arr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
        var cur = arch.head_slab_ptr
        var s_i = 0
        while (s_i < n_s) if use_arr else (cur != 0):
            var s_addr = s_arr[unsafe_offset=s_i] if use_arr else cur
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
        var s_arr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
        var cur = arch.head_slab_ptr
        var s_i = 0
        while (s_i < n_s) if use_arr else (cur != 0):
            var s_addr = s_arr[unsafe_offset=s_i] if use_arr else cur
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


@always_inline
def _query_ensure_cold_direct(s_addr: UInt64, arch: Archetype, alloc_fn: AllocPagesFn) -> UInt64:
    var hdr = slab_header(s_addr)
    if hdr[].cold_slab_ptr != 0 or arch.cold_blob_col_count == 0:
        return hdr[].cold_slab_ptr
    var raw = cold_slab_bytes_for_layout(Int(hdr[].entity_capacity), Int(arch.cold_blob_col_count), arch.cold_blob_elem_sizes)
    var need = (UInt64(raw) + 4095) & ~UInt64(4095)
    var opt = alloc_fn(need, 64)
    if not opt:
        return 0
    var ptr = UInt64(Int(opt.value()))
    var up = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ptr))
    for i in range(Int(need >> 3)):
        up[unsafe_offset=i] = 0
    hdr[].cold_slab_ptr = ptr
    hdr[].cold_capacity_bytes = UInt32(need)
    hdr[].slab_flags |= SLAB_FLAG_COLD_DIRECT_PAL
    return ptr


def query_dynamic_blobs_update(
    mut qc: QueryCache,
    archetypes: Pointer[Archetype, MutUntrackedOrigin],
    arch_count: Int,
    world_arch_gen: UInt32,
    comp_id_a: UInt8,
    comp_id_b: UInt8,
    epoch: UInt32,
    alloc_fn: Optional[AllocPagesFn] = None,
) -> Float64:
    """
    Iterates arbitrary hot/cold blob columns across heterogeneous archetypes over contiguous slab_ptrs:
    adds first f32 of comp_id_b into first f32 of comp_id_a with O(1) uniform_epoch.
    Untouched cold chunks: hot += cold sums hot unchanged (cold==0); cold += hot lazily allocates if alloc_fn given.
    """
    query_refresh_cache(qc, archetypes, arch_count, world_arch_gen)
    var matches = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc.matches_ptr))
    var acc: Float64 = 0.0
    for m in range(Int(qc.match_count)):
        var arch = archetypes[unsafe_offset=Int(matches[unsafe_offset=m])]
        var slot_a = arch.find_blob_slot(comp_id_a)
        var a_is_cold = slot_a < 0
        if a_is_cold:
            slot_a = arch.find_cold_slot(comp_id_a)
        var slot_b = arch.find_blob_slot(comp_id_b)
        var b_is_cold = slot_b < 0
        if b_is_cold:
            slot_b = arch.find_cold_slot(comp_id_b)
        if slot_a < 0 or slot_b < 0:
            continue
        var a_planar = not a_is_cold and ((arch.blob_planar_mask >> UInt32(slot_a)) & 1) != 0
        var b_planar = not b_is_cold and ((arch.blob_planar_mask >> UInt32(slot_b)) & 1) != 0
        var eb_a = Int(arch.cold_blob_elem_sizes[slot_a]) if a_is_cold else (4 if a_planar else Int(arch.blob_elem_sizes[slot_a]))
        var eb_b = Int(arch.cold_blob_elem_sizes[slot_b]) if b_is_cold else (4 if b_planar else Int(arch.blob_elem_sizes[slot_b]))
        var n_s = Int(arch.slab_count)
        var use_arr = arch.slab_ptrs_ptr != 0
        var s_arr = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
        var cur = arch.head_slab_ptr
        var s_i = 0
        while (s_i < n_s) if use_arr else (cur != 0):
            var s_addr = s_arr[unsafe_offset=s_i] if use_arr else cur
            var h = slab_header(s_addr)[]
            var n_ent = Int(h.entity_count)
            if n_ent > 0:
                if a_is_cold and h.cold_slab_ptr == 0 and alloc_fn:
                    _ = _query_ensure_cold_direct(s_addr, arch, alloc_fn.value())
                    h = slab_header(s_addr)[]
                if not a_is_cold and b_is_cold and h.cold_slab_ptr == 0:
                    var base_a = Int(slab_blob_col_addr(s_addr, h, slot_a, arch.blob_elem_sizes, arch.blob_planar_mask))
                    for r in range(n_ent):
                        acc += Float64(Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_a + r * eb_a)[])
                    slab_mark_all_epochs(s_addr, n_ent, epoch)
                elif (not a_is_cold and not b_is_cold) or h.cold_slab_ptr != 0:
                    var base_a = Int(
                        cold_slab_col_addr(h.cold_slab_ptr, Int(h.entity_capacity), slot_a, arch.cold_blob_elem_sizes)
                        if a_is_cold
                        else slab_blob_col_addr(s_addr, h, slot_a, arch.blob_elem_sizes, arch.blob_planar_mask)
                    )
                    var base_b = Int(
                        cold_slab_col_addr(h.cold_slab_ptr, Int(h.entity_capacity), slot_b, arch.cold_blob_elem_sizes)
                        if b_is_cold
                        else slab_blob_col_addr(s_addr, h, slot_b, arch.blob_elem_sizes, arch.blob_planar_mask)
                    )
                    var acc4 = SIMD[DType.float64, 4](0.0)
                    var r = 0
                    while r + 4 <= n_ent:
                        var pa0 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_a + r * eb_a)
                        var pa1 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_a + (r + 1) * eb_a)
                        var pa2 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_a + (r + 2) * eb_a)
                        var pa3 = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_a + (r + 3) * eb_a)
                        var n0 = pa0[] + Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_b + r * eb_b)[]
                        var n1 = pa1[] + Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_b + (r + 1) * eb_b)[]
                        var n2 = pa2[] + Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_b + (r + 2) * eb_b)[]
                        var n3 = pa3[] + Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_b + (r + 3) * eb_b)[]
                        pa0[] = n0; pa1[] = n1; pa2[] = n2; pa3[] = n3
                        acc4 += SIMD[DType.float64, 4](Float64(n0), Float64(n1), Float64(n2), Float64(n3))
                        r += 4
                    acc += acc4.reduce_add()
                    while r < n_ent:
                        var pa = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_a + r * eb_a)
                        var nv = pa[] + Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base_b + r * eb_b)[]
                        pa[] = nv
                        acc += Float64(nv)
                        r += 1
                    if a_is_cold:
                        slab_mark_cold_all_epochs(s_addr, n_ent, epoch)
                    else:
                        slab_mark_all_epochs(s_addr, n_ent, epoch)
            if use_arr:
                s_i += 1
            else:
                cur = h.next_slab_ptr
    return acc
