from std.benchmark import keep
from std.sys import size_of
from math.vec import TILE_WIDTH, TileF32
from math.xform import sincos_tile_fast
from ecs.planar_views import slab_fma_col_4x, slab_prefetch_planar_rw
from ecs.row_site import RowSite
from ecs.types import DispatchJobsFn
from ecs.slab import (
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
    COL_VEL_X,
    COL_YAW,
    slab_header,
    slab_has_col,
    slab_col_entity_ids,
    slab_mark_row_epoch,
    slab_col_f32,
    slab_mark_all_epochs,
)
from ecs.archetype import (
    RESIDENCY_CPU_HOT,
    ENTITY_FLAG_POSITION_SYNCED,
    EntityRecord,
    entity_index,
    Archetype,
    slab_table,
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


def _integrate_unsynced_rows(s_addr: UInt64, entities_ptr: UInt64, dt: Float32, epoch: UInt32):
    """External motion can share a tile with ordinary velocity rows."""
    var hdr = slab_header(s_addr)
    hdr[].slab_flags &= ~SLAB_FLAG_HAS_SYNCED_ENTS
    var ids = slab_col_entity_ids(s_addr)
    var has_ents = entities_ptr != 0
    var entities = Pointer[EntityRecord, MutUntrackedOrigin].unsafe_dangling()
    if has_ents:
        entities = Pointer[EntityRecord, MutUntrackedOrigin](unsafe_from_address=Int(entities_ptr))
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
        var chunk = RowSite.of(s_addr)
        slab_prefetch_planar_rw(next_s_addr, chunk.col0_bytes, chunk.col0_bytes + chunk.stride * 3)
        if n_tiles * 32 == chunk.stride:
            slab_fma_col_4x(chunk.f32(0), chunk.f32(3), n_tiles * 3, vdt[0])
        else:
            comptime for axis in range(3):
                slab_fma_col_4x(chunk.f32(axis), chunk.f32(axis + 3), n_tiles, vdt[0])
    else:
        comptime for axis in range(3):
            slab_fma_col_4x(slab_col_f32(s_addr, COL_LOCAL_X + axis), slab_col_f32(s_addr, COL_VEL_X + axis), n_tiles, vdt[0])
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


@always_inline
def _worker_flag(slots_addr: UInt64, worker: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
    """Set by a worker that took part. Each one has a cache line of its own."""
    return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(slots_addr)).unsafe_offset(worker * 16)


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
            var flag = _worker_flag(w_slots, Int(worker_id))
            if flag[] == 0:
                flag[] = 1
    elif worker_id < 16:
        var flag = Pointer(to=ctx[].w0).unsafe_offset(Int(worker_id))
        if flag[] == 0:
            flag[] = 1

    var slabs = slab_table(ctx[].slab_ptrs_addr)
    var vdt = TileF32(ctx[].dt)
    var epoch = ctx[].epoch
    var ents_ptr = ctx[].entities_ptr
    for s_idx in range(Int(begin_idx), Int(end_idx)):
        var s_addr = slabs[unsafe_offset=s_idx]
        if s_addr != 0:
            var nxt: UInt64 = slabs[unsafe_offset=s_idx + 1] if s_idx + 1 < Int(end_idx) else 0
            _integrate_slab_pure_avx2(s_addr, vdt, epoch, ents_ptr, nxt)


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
                _worker_flag(worker_slots_addr, wi)[] = 0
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
            seen += _worker_flag(worker_slots_addr, wi)[]
        return seen
    var c = job_ctx_ptr[]
    return c.w0 + c.w1 + c.w2 + c.w3 + c.w4 + c.w5 + c.w6 + c.w7 + c.w8 + c.w9 + c.w10 + c.w11 + c.w12 + c.w13 + c.w14 + c.w15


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
            var s_addr = arch.slab_ptrs()[unsafe_offset=s_i] if use_arr else cur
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
    var slabs = slab_table(ctx.slabs_addr)
    var kfn_raw = ctx.kernel_fn_addr
    var kfn = Pointer(to=kfn_raw).unsafe_bitcast[SlabKernelFn]()[]
    var end_i = Int(end_idx)
    var n_total = Int(ctx.slab_count)
    for s_i in range(Int(begin_idx), end_i):
        var s_addr = slabs[unsafe_offset=s_i]
        if s_addr != 0:
            var nxt: UInt64 = slabs[unsafe_offset=s_i + 1] if (s_i + 1 < n_total) else 0
            kfn(ctx.arch_addr, s_addr, nxt, ctx.user_ctx)


def query_dispatch_arch_slabs(
    arch_p: Pointer[Archetype, MutUntrackedOrigin],
    kernel_fn: SlabKernelFn,
    user_ctx: UInt64,
    dispatch_jobs: Optional[DispatchJobsFn],
) -> UInt32:
    """Runs `kernel_fn` once per slab of one archetype, on the job pool if it has several, and returns the slab count."""
    comptime assert size_of[SlabDispatchCtx]() == 64
    var n_s = Int(arch_p[].slab_count)
    if n_s <= 0 or arch_p[].slab_ptrs_ptr == 0:
        return 0
    var k_local = kernel_fn
    var k_addr = Pointer(to=k_local).unsafe_bitcast[UInt64]()[]
    var ctx = SlabDispatchCtx(arch_p[].slab_ptrs_ptr, UInt64(Int(arch_p)), user_ctx, k_addr, UInt32(n_s), 0, 0, 0, 0)
    var ctx_addr = UInt64(Int(Pointer(to=ctx)))
    if dispatch_jobs and n_s > 1:
        var job_fn: def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None = _job_dispatch_planar_slabs
        dispatch_jobs.value()(Pointer(to=job_fn).unsafe_bitcast[UInt64]()[], ctx_addr, UInt32(n_s), UInt32(0))
    else:
        _job_dispatch_planar_slabs(ctx_addr, 0, UInt32(n_s), 0)
    # Keep the whole context: a use of one field lets the compiler drop the stores to the others.
    keep(ctx)
    return UInt32(n_s)
