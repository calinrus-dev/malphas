"""Thin C-ABI driver trampoline and Span adapters for `bench_malphas_lib.mojo`.

Isolates all C-ABI raw address casts from the benchmark suite so every benchmark
workload in `bench_malphas_lib.mojo` compiles with zero `unsafe_*` and zero
`MutUntrackedOrigin`. Contains zero ECS benchmark logic.
"""

from ecs.api import World
from ecs.types import AllocPagesFn, DispatchJobsFn, FreePagesFn
from math.xform import Mat3x4
from physics.spatial import (
    SpatialGrid,
    spatial_destroy,
    spatial_init,
    spatial_insert_batch,
    spatial_query_aabb_simd,
)
from animation.rig_pool import (
    AnimClipAsset,
    AnimRigPool,
    SkeletonAsset,
    anim_clip_destroy,
    anim_clip_init,
    anim_evaluate_visible_rigs_simd,
    anim_pool_destroy,
    anim_pool_init,
    anim_pool_palettes,
    skeleton_destroy,
    skeleton_init,
)


@fieldwise_init
struct BenchHost(TrivialRegisterPassable):
    """C-ABI host callback table passed by `bench_malphas_driver.c`."""

    var alloc_fn: AllocPagesFn
    var free_fn: FreePagesFn
    var dispatch_fn: DispatchJobsFn
    var clock_ns_fn: def() thin abi("C") -> UInt64

    @staticmethod
    @always_inline
    def from_raw(raw: UInt64) -> Self:
        return Pointer[Self, ImmAnyOrigin](unsafe_from_address=Int(raw))[]

    @always_inline
    def now_ns(self) -> UInt64:
        return self.clock_ns_fn()

    def create_world(self, max_entities: Int = 16384, parallel: Bool = False) raises -> World:
        var disp: Optional[DispatchJobsFn] = self.dispatch_fn if parallel else None
        try:
            return World.create(self.alloc_fn, self.free_fn, max_entities=max_entities, dispatch_jobs=disp)
        except _:
            raise Error("World.create failed")


@fieldwise_init
struct BenchResult(TrivialRegisterPassable):
    """Structured timing, checksum, and optional exact-counter return payload."""

    var ns: UInt64
    var chk: Float64
    var extra: UInt64
    var c0: UInt64
    var c1: UInt64
    var c2: UInt64
    var rc: Int32

    @staticmethod
    @always_inline
    def ok(ns: UInt64, chk: Float64, extra: UInt64 = 0) -> Self:
        return Self(ns, chk, extra, 0, 0, 0, 0)

    @staticmethod
    @always_inline
    def ok_counts(ns: UInt64, chk: Float64, c0: UInt64, c1: UInt64, c2: UInt64) -> Self:
        return Self(ns, chk, 0, c0, c1, c2, 0)

    @staticmethod
    @always_inline
    def fail(rc: Int32, chk: Float64 = -1.0, ns: UInt64 = 0) -> Self:
        return Self(ns, chk, 0, 0, 0, 0, rc)


@always_inline
def write_bench_out(
    out_ns_raw: UInt64,
    out_chk_raw: UInt64,
    out_bytes_raw: UInt64,
    res: BenchResult,
) -> Int32:
    Pointer[UInt64, MutAnyOrigin](unsafe_from_address=Int(out_ns_raw))[] = res.ns
    Pointer[Float64, MutAnyOrigin](unsafe_from_address=Int(out_chk_raw))[] = res.chk
    if out_bytes_raw != 0:
        Pointer[UInt64, MutAnyOrigin](unsafe_from_address=Int(out_bytes_raw))[] = res.extra
    return res.rc


@always_inline
def write_bench_counts(
    out_ns_raw: UInt64,
    out_chk_raw: UInt64,
    out_counts_raw: UInt64,
    res: BenchResult,
) -> Int32:
    Pointer[UInt64, MutAnyOrigin](unsafe_from_address=Int(out_ns_raw))[] = res.ns
    Pointer[Float64, MutAnyOrigin](unsafe_from_address=Int(out_chk_raw))[] = res.chk
    if out_counts_raw != 0 and res.rc == 0:
        var counts = Pointer[UInt64, MutAnyOrigin](unsafe_from_address=Int(out_counts_raw))
        counts[unsafe_offset=0] = res.c0
        counts[unsafe_offset=1] = res.c1
        counts[unsafe_offset=2] = res.c2
    return res.rc


# =========================================================================
# Safe Span / Host Bridges for Decoupled Physics Spatial & Animation RigPool
# =========================================================================
@always_inline
def spatial_init_host(mut grid: SpatialGrid, h: BenchHost, cap: Int, cell_size: Float32, fat_margin: Float32) -> Bool:
    return spatial_init(grid, h.alloc_fn, cap, cell_size, fat_margin)


@always_inline
def spatial_destroy_host(mut grid: SpatialGrid, h: BenchHost):
    spatial_destroy(grid, h.free_fn)


def spatial_insert_batch_spans(
    mut grid: SpatialGrid,
    uids: ImmSpan[UInt64, _],
    min_x: ImmSpan[Float32, _],
    min_y: ImmSpan[Float32, _],
    min_z: ImmSpan[Float32, _],
    max_x: ImmSpan[Float32, _],
    max_y: ImmSpan[Float32, _],
    max_z: ImmSpan[Float32, _],
) -> UInt32:
    return spatial_insert_batch(
        grid,
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(uids.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(min_x.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(min_y.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(min_z.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(max_x.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(max_y.unsafe_ptr())),
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(max_z.unsafe_ptr())),
        len(uids),
    )


@always_inline
def spatial_query_aabb_span(
    mut grid: SpatialGrid,
    min_x: Float32,
    min_y: Float32,
    min_z: Float32,
    max_x: Float32,
    max_y: Float32,
    max_z: Float32,
    out_ids: Span[UInt64, _],
) -> UInt32:
    return spatial_query_aabb_simd(
        grid, min_x, min_y, min_z, max_x, max_y, max_z,
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_ids.unsafe_ptr())),
        len(out_ids),
    )


@always_inline
def skeleton_init_host(mut skel: SkeletonAsset, h: BenchHost, n_bones: Int) -> Bool:
    return skeleton_init(skel, h.alloc_fn, n_bones)


@always_inline
def skeleton_destroy_host(mut skel: SkeletonAsset, h: BenchHost):
    skeleton_destroy(skel, h.free_fn)


@always_inline
def anim_clip_init_host(
    mut clip: AnimClipAsset, h: BenchHost, n_bones: Int, n_kf: Int, dur: Float32, looping: Bool
) -> Bool:
    return anim_clip_init(clip, h.alloc_fn, n_bones, n_kf, dur, looping)


@always_inline
def anim_clip_destroy_host(mut clip: AnimClipAsset, h: BenchHost):
    anim_clip_destroy(clip, h.free_fn)


@always_inline
def anim_pool_init_host(mut pool: AnimRigPool, h: BenchHost, n_rigs: Int, n_bones: Int) -> Bool:
    return anim_pool_init(pool, h.alloc_fn, n_rigs, n_bones)


@always_inline
def anim_pool_destroy_host(mut pool: AnimRigPool, h: BenchHost):
    anim_pool_destroy(pool, h.free_fn)


@always_inline
def anim_eval_host(mut pool: AnimRigPool, skel: SkeletonAsset, clip: AnimClipAsset) -> UInt32:
    return anim_evaluate_visible_rigs_simd(pool, skel, clip, anim_pool_palettes(pool))


@always_inline
def anim_palette_at(pool: AnimRigPool, idx: Int) -> Mat3x4:
    return anim_pool_palettes(pool)[unsafe_offset=idx]
