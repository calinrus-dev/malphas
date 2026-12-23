"""Apples-to-apples 24-benchmark Malphas ECS suite using the safe Mojo 1.3 API.

Every shared CPU benchmark defines ordinary user structs (`Pos`, `Vel`, `WorldPos`,
`DataVal`, `Blob4..64`, `SparseTagData`, `RenderTransform`, etc.) and drives them
exclusively through the public `ecs` API (`World`, `Query`, `MutSlab`, `MutTile`,
`Commands`, `Cold`, `Sparse`, `OnDeletePolicy`) with automatic change detection
and zero `unsafe_*`, zero `MutUntrackedOrigin`, zero built-in `COMP_*`/`COL_*`,
and zero engine-internal benchmark kernels.
"""

from std.math import sqrt
from std.sys import size_of
from math.vec import TILE_WIDTH, TileF32
from math.xform import FrustumSIMD, Mat3x4, sincos_tile_fast
from ecs import (
    Changed,
    Cold,
    Entity,
    Mut,
    MutPlanar,
    MutSlab,
    MutTile,
    OnDeletePolicy,
    Query,
    Read,
    ReadPlanar,
    ReadSlab,
    Sparse,
    With,
    World,
)
from physics.spatial import SpatialGrid, spatial_update_slot
from animation.rig_pool import (
    AnimClipAsset,
    AnimRigPool,
    SkeletonAsset,
    anim_advance_times_simd,
    anim_clip_set_keyframe,
    anim_cull_rigs_frustum_simd,
    anim_pool_set_rig,
    skeleton_set_bone,
)
from bench_abi import (
    BenchHost,
    BenchResult,
    anim_clip_destroy_host,
    anim_clip_init_host,
    anim_eval_host,
    anim_palette_at,
    anim_pool_destroy_host,
    anim_pool_init_host,
    skeleton_destroy_host,
    skeleton_init_host,
    spatial_destroy_host,
    spatial_init_host,
    spatial_insert_batch_spans,
    spatial_query_aabb_span,
    write_bench_counts,
    write_bench_out,
)


# =========================================================================
# User-Defined Benchmark Components, Tags & Relations (Parity w/ Flecs/Bevy)
# =========================================================================
@fieldwise_init
struct Pos(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct Vel(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct WorldPos(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct DataVal(TrivialRegisterPassable):
    var v: Float32


@fieldwise_init
struct T0(TrivialRegisterPassable): pass
@fieldwise_init
struct T1(TrivialRegisterPassable): pass
@fieldwise_init
struct T2(TrivialRegisterPassable): pass
@fieldwise_init
struct T3(TrivialRegisterPassable): pass
@fieldwise_init
struct T4(TrivialRegisterPassable): pass
@fieldwise_init
struct T5(TrivialRegisterPassable): pass
@fieldwise_init
struct T6(TrivialRegisterPassable): pass
@fieldwise_init
struct T7(TrivialRegisterPassable): pass
@fieldwise_init
struct T8(TrivialRegisterPassable): pass
@fieldwise_init
struct T9(TrivialRegisterPassable): pass
@fieldwise_init
struct T10(TrivialRegisterPassable): pass
@fieldwise_init
struct T11(TrivialRegisterPassable): pass
@fieldwise_init
struct T12(TrivialRegisterPassable): pass
@fieldwise_init
struct T13(TrivialRegisterPassable): pass
@fieldwise_init
struct T14(TrivialRegisterPassable): pass
@fieldwise_init
struct T15(TrivialRegisterPassable): pass
@fieldwise_init
struct T16(TrivialRegisterPassable): pass
@fieldwise_init
struct T17(TrivialRegisterPassable): pass
@fieldwise_init
struct T18(TrivialRegisterPassable): pass
@fieldwise_init
struct T19(TrivialRegisterPassable): pass
@fieldwise_init
struct T20(TrivialRegisterPassable): pass
@fieldwise_init
struct T21(TrivialRegisterPassable): pass
@fieldwise_init
struct T22(TrivialRegisterPassable): pass
@fieldwise_init
struct T23(TrivialRegisterPassable): pass
@fieldwise_init
struct T24(TrivialRegisterPassable): pass
@fieldwise_init
struct T25(TrivialRegisterPassable): pass


@fieldwise_init
struct Blob4(TrivialRegisterPassable):
    var a: Float32


@fieldwise_init
struct Blob12(TrivialRegisterPassable):
    var v0: Float32
    var v1: Float32
    var v2: Float32


@fieldwise_init
struct Blob32(TrivialRegisterPassable):
    var v0: Float32
    var v1: Float32
    var v2: Float32
    var v3: Float32
    var v4: Float32
    var v5: Float32
    var v6: Float32
    var v7: Float32


@fieldwise_init
struct Blob64(TrivialRegisterPassable):
    var v0: Float32
    var v1: Float32
    var v2: Float32
    var v3: Float32
    var v4: Float32
    var v5: Float32
    var v6: Float32
    var v7: Float32
    var v8: Float32
    var v9: Float32
    var v10: Float32
    var v11: Float32
    var v12: Float32
    var v13: Float32
    var v14: Float32
    var v15: Float32


@fieldwise_init
struct SparseTagData(TrivialRegisterPassable):
    var a: UInt64
    var b: UInt64


struct Likes:
    pass


@fieldwise_init
struct HierTag(TrivialRegisterPassable):
    pass


@fieldwise_init
struct SensorTag(TrivialRegisterPassable):
    pass


# Benchmark 21: 24-component complex entity (~416 B/entity, Hot/Medium/Cold)
@fieldwise_init
struct RotQuat(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32
    var w: Float32


@fieldwise_init
struct Scale(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct AabbExt(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct Health(TrivialRegisterPassable):
    var cur: Float32
    var max: Float32


@fieldwise_init
struct Stamina(TrivialRegisterPassable):
    var cur: Float32
    var max: Float32


@fieldwise_init
struct Cooldown(TrivialRegisterPassable):
    var cur: Float32
    var dur: Float32


@fieldwise_init
struct AiState(TrivialRegisterPassable):
    var state: UInt32
    var target: UInt32


@fieldwise_init
struct Inventory(TrivialRegisterPassable):
    var s0: SIMD[DType.float32, 4]
    var s1: SIMD[DType.float32, 4]
    var s2: SIMD[DType.float32, 4]
    var s3: SIMD[DType.float32, 4]


@fieldwise_init
struct QuestFlags(TrivialRegisterPassable):
    var b0: UInt64
    var b1: UInt64
    var b2: UInt64
    var b3: UInt64


@fieldwise_init
struct LootTable(TrivialRegisterPassable):
    var w0: SIMD[DType.float32, 4]
    var w1: SIMD[DType.float32, 4]


@fieldwise_init
struct DialogueRef(TrivialRegisterPassable):
    var a: UInt64
    var b: UInt64


@fieldwise_init
struct AudioMeta(TrivialRegisterPassable):
    var v: SIMD[DType.float32, 4]


@fieldwise_init
struct NetSync(TrivialRegisterPassable):
    var a: UInt64
    var b: UInt64


@fieldwise_init
struct DebugTag(TrivialRegisterPassable):
    var a: UInt64
    var b: UInt64


@fieldwise_init
struct Faction(TrivialRegisterPassable):
    var v: SIMD[DType.uint32, 4]


@fieldwise_init
struct Crafting(TrivialRegisterPassable):
    var v: SIMD[DType.uint32, 4]


@fieldwise_init
struct Equipment(TrivialRegisterPassable):
    var v: SIMD[DType.uint32, 4]


@fieldwise_init
struct StatusFx(TrivialRegisterPassable):
    var v: SIMD[DType.float32, 4]


@fieldwise_init
struct PathCache(TrivialRegisterPassable):
    var v: SIMD[DType.float32, 4]


@fieldwise_init
struct AnimMeta(TrivialRegisterPassable):
    var v: SIMD[DType.float32, 4]


@fieldwise_init
struct SaveMeta(TrivialRegisterPassable):
    var a: UInt64
    var b: UInt64


# Benchmark 22: Spatial broadphase components
@fieldwise_init
struct HalfExtent(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct SpatialSlot(TrivialRegisterPassable):
    var slot: UInt32


# Benchmark 24: GPU scene mirror user components & 80B staging packet
@fieldwise_init
struct RenderTransform(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32
    var yaw: Float32
    var sx: Float32
    var sy: Float32
    var sz: Float32


@fieldwise_init
struct GpuRenderMeta(TrivialRegisterPassable):
    var gpu_slot: UInt32
    var mesh_id: UInt32
    var mat_id: UInt32


@fieldwise_init
struct TransientTag(TrivialRegisterPassable):
    pass


@fieldwise_init
struct DirtyXformPacket(TrivialRegisterPassable):
    var c0x: Float32
    var c0y: Float32
    var c0z: Float32
    var c1x: Float32
    var c1y: Float32
    var c1z: Float32
    var c2x: Float32
    var c2y: Float32
    var c2z: Float32
    var c3x: Float32
    var c3y: Float32
    var c3z: Float32
    var bs_x: Float32
    var bs_y: Float32
    var bs_z: Float32
    var bs_r: Float32
    var gpu_slot: UInt32
    var mesh_asset_id: UInt32
    var material_id: UInt32
    var entity_id: UInt32

    @staticmethod
    @always_inline
    def zero() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)


# =========================================================================
# Shared Pure-Mojo Benchmark Utilities
# =========================================================================
def _median_u64(mut arr: List[UInt64]) -> UInt64:
    var n = len(arr)
    for i in range(1, n):
        var key = arr[i]
        var j = i - 1
        while j >= 0 and arr[j] > key:
            arr[j + 1] = arr[j]
            j -= 1
        arr[j + 1] = key
    return arr[n // 2]


@always_inline
def _xorshift32(mut s: UInt32) -> UInt32:
    var x = s
    x ^= x << 13
    x ^= x >> 17
    x ^= x << 5
    s = x
    return x


def _sum_pos_x(mut world: World, mut out_count: Int) -> Float64:
    var q = world.query[Read[Pos]]()
    var acc: Float64 = 0.0
    var cnt = 0
    for slab in q.read_slabs(world):
        var xs = slab.col[Pos, "x"]()
        for i in range(len(slab)):
            acc += Float64(xs[i])
        cnt += len(slab)
    out_count = cnt
    return acc


def _sum_world_x(mut world: World, mut out_count: Int) -> Float64:
    var q = world.query[Read[WorldPos]]()
    var acc: Float64 = 0.0
    var cnt = 0
    for slab in q.read_slabs(world):
        var xs = slab.col[WorldPos, "x"]()
        for i in range(len(slab)):
            acc += Float64(xs[i])
        cnt += len(slab)
    out_count = cnt
    return acc


def _make_pos_vel_buffers(n: Int) -> Tuple[List[Pos], List[Vel]]:
    var pos_in = List[Pos](capacity=n)
    var vel_in = List[Vel](capacity=n)
    for i in range(n):
        var fi = Float32(i)
        pos_in.append(Pos(fi * 0.01, fi * 0.02, fi * 0.03))
        vel_in.append(Vel(1.0, -0.5, 0.25))
    return (pos_in^, vel_in^)


# =========================================================================
# Benchmark 01: Simple 10k Insert (Pos, Vel) One-by-One
# =========================================================================
def _run_01(h: BenchHost) raises -> BenchResult:
    comptime N = 10000
    comptime ROUNDS = 15
    var samples = List[UInt64](length=ROUNDS, fill=0)
    var sink: UInt64 = 0
    var chk: Float64 = 0.0
    for it in range(ROUNDS):
        var w = h.create_world(16384)
        var sp = w.spawner[Pos, Vel]()
        var t0 = h.now_ns()
        for i in range(N):
            var fi = Float32(i)
            var e = sp.spawn(w, Pos(fi * 0.01, fi * 0.02, fi * 0.03), Vel(1.0, -0.5, 0.25))
            sink += e.raw()
        samples[it] = h.now_ns() - t0
        if it == ROUNDS - 1:
            var cnt = 0
            chk = _sum_pos_x(w, cnt)
            if sink == 0 or cnt != N:
                chk = -1.0
        w^.destroy()
    return BenchResult.ok(_median_u64(samples), chk)


@export("mb_01_simple_insert_10k")
def mb_01_simple_insert_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_01(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 02: Batch 10k Insert from External AoS RAM Buffers (240 KB)
# =========================================================================
def _run_02(h: BenchHost) raises -> BenchResult:
    comptime N = 10000
    comptime ROUNDS = 21
    var bufs = _make_pos_vel_buffers(N)
    var pos_in = bufs[0].copy()
    var vel_in = bufs[1].copy()
    var out_ents = List[Entity](length=N, fill=Entity.INVALID)
    var samples = List[UInt64](length=ROUNDS, fill=0)
    var chk: Float64 = 0.0
    for it in range(ROUNDS):
        var w = h.create_world(16384)
        var pos_cid = w.register[Pos]()
        _ = w.register[Vel]()
        var t0 = h.now_ns()
        _ = w.spawn_batch_into[Pos, Vel](Span(pos_in), Span(vel_in), Span(out_ents))
        samples[it] = h.now_ns() - t0
        if it == ROUNDS - 1:
            for i in range(N):
                var p = w.get(out_ents[i], pos_cid)
                if p:
                    chk += Float64(p.value().x)
        w^.destroy()
    return BenchResult.ok(_median_u64(samples), chk)


@export("mb_02_batch_insert_10k")
def mb_02_batch_insert_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_02(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 03 & 15: Dense Iteration (10k & 100k) Pos += Vel * dt
# =========================================================================
def _run_dense_iter(h: BenchHost, n: Int, cap: Int, warmup: Int, iters: Int) raises -> BenchResult:
    var w = h.create_world(cap)
    var bufs = _make_pos_vel_buffers(n)
    var no_ents = List[Entity]()
    _ = w.spawn_batch_into[Pos, Vel](Span(bufs[0]), Span(bufs[1]), Span(no_ents))
    var q = w.query[Mut[Pos], Read[Vel]]()
    for _ in range(warmup):
        for slab in q.slabs(w):
            slab.fma_all[Pos, Vel](Float32(0.016))
    var t0 = h.now_ns()
    for _ in range(iters):
        for slab in q.slabs(w):
            slab.fma_all[Pos, Vel](Float32(0.016))
    var avg = (h.now_ns() - t0) // UInt64(iters)
    var cnt = 0
    var chk = _sum_pos_x(w, cnt)
    w^.destroy()
    if cnt != n:
        return BenchResult.fail(-1, -1.0, avg)
    return BenchResult.ok(avg, chk)


@export("mb_03_simple_iter_10k")
def mb_03_simple_iter_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_dense_iter(BenchHost.from_raw(host_raw), 10000, 16384, 50, 2000))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 04: 26 Tag-Fragmented Archetypes x 64 Entities
# =========================================================================
def _spawn_tagged_64[Tag: TrivialRegisterPassable](mut w: World, tag: Tag):
    var sp = w.spawner[DataVal, Tag]()
    for i in range(64):
        _ = sp.spawn(w, DataVal(Float32(1.0) + Float32(i) * Float32(0.01)), tag)


def _run_04(h: BenchHost) raises -> BenchResult:
    var w = h.create_world(4096)
    _spawn_tagged_64(w, T0());  _spawn_tagged_64(w, T1());  _spawn_tagged_64(w, T2())
    _spawn_tagged_64(w, T3());  _spawn_tagged_64(w, T4());  _spawn_tagged_64(w, T5())
    _spawn_tagged_64(w, T6());  _spawn_tagged_64(w, T7());  _spawn_tagged_64(w, T8())
    _spawn_tagged_64(w, T9());  _spawn_tagged_64(w, T10()); _spawn_tagged_64(w, T11())
    _spawn_tagged_64(w, T12()); _spawn_tagged_64(w, T13()); _spawn_tagged_64(w, T14())
    _spawn_tagged_64(w, T15()); _spawn_tagged_64(w, T16()); _spawn_tagged_64(w, T17())
    _spawn_tagged_64(w, T18()); _spawn_tagged_64(w, T19()); _spawn_tagged_64(w, T20())
    _spawn_tagged_64(w, T21()); _spawn_tagged_64(w, T22()); _spawn_tagged_64(w, T23())
    _spawn_tagged_64(w, T24()); _spawn_tagged_64(w, T25())

    var q = w.query[Mut[DataVal]]()
    for _ in range(50):
        for slab in q.slabs(w):
            slab.scale_field[DataVal, "v"](Float32(1.0001))
    comptime ITERS = 5000
    var t0 = h.now_ns()
    for _ in range(ITERS):
        for slab in q.slabs(w):
            slab.scale_field[DataVal, "v"](Float32(1.0001))
    var avg = (h.now_ns() - t0) // UInt64(ITERS)

    var q_ro = w.query[Read[DataVal]]()
    var chk: Float64 = 0.0
    for slab in q_ro.read_slabs(w):
        var vs = slab.col[DataVal, "v"]()
        for i in range(len(slab)):
            chk += Float64(vs[i])
    w^.destroy()
    return BenchResult.ok(avg, chk)


@export("mb_04_frag_iter_26x64")
def mb_04_frag_iter_26x64(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_04(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 05: Heavy Math 10k (Integrate + Cody-Waite Sincos Y-Rotation)
# =========================================================================
@always_inline
def _heavy_math_step(mut q: Query[Mut[Pos], Read[Vel], Mut[WorldPos]], mut w: World):
    var vdt = TileF32(0.016)
    var c01 = TileF32(0.1)
    var c005 = TileF32(0.05)
    for slab in q.slabs(w):
        var p = slab.mut_planar[Pos]()
        var v = slab.planar[Vel]()
        var wp = slab.mut_planar[WorldPos]()
        var n_tiles = slab.tile_count()
        for t in range(n_tiles):
            var px = v.load_tile["x"](t).fma(vdt, p.load_tile["x"](t))
            var py = v.load_tile["y"](t).fma(vdt, p.load_tile["y"](t))
            var pz = v.load_tile["z"](t).fma(vdt, p.load_tile["z"](t))
            p.store_tile["x"](t, px)
            p.store_tile["y"](t, py)
            p.store_tile["z"](t, pz)
            var sc = sincos_tile_fast(px.fma(c01, py * c005))
            wp.store_tile["x"](t, px.fma(sc[1], -(pz * sc[0])))
            wp.store_tile["y"](t, py)
            wp.store_tile["z"](t, px.fma(sc[0], pz * sc[1]))


def _run_05(h: BenchHost) raises -> BenchResult:
    comptime N = 10000
    var w = h.create_world(16384)
    var bufs = _make_pos_vel_buffers(N)
    var wp_in = List[WorldPos](length=N, fill=WorldPos(0.0, 0.0, 0.0))
    var no_ents = List[Entity]()
    _ = w.spawn_batch_into[Pos, Vel, WorldPos](Span(bufs[0]), Span(bufs[1]), Span(wp_in), Span(no_ents))
    var q = w.query[Mut[Pos], Read[Vel], Mut[WorldPos]]()
    for _ in range(20):
        _heavy_math_step(q, w)
    comptime ITERS = 500
    var t0 = h.now_ns()
    for _ in range(ITERS):
        _heavy_math_step(q, w)
    var avg = (h.now_ns() - t0) // UInt64(ITERS)
    var cnt = 0
    var chk = _sum_world_x(w, cnt)
    w^.destroy()
    return BenchResult.ok(avg, chk)


@export("mb_05_heavy_math_10k")
def mb_05_heavy_math_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_05(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 06 & 17: Sparse Changed 1% (Clustered / Uniform), 2 Readers
# =========================================================================
@always_inline
def _sync_changed_pos_world(mut q: Query[Read[Pos], Mut[WorldPos], Changed[Pos]], mut w: World) -> Float64:
    var acc: Float64 = 0.0
    var v_acc = TileF32(0.0)
    for tile in q.tiles(w):
        var ti = tile.index
        var p = tile.slab.planar[Pos]()
        var wp = tile.slab.mut_planar[WorldPos]()
        var px = p.load_tile["x"](ti)
        wp.store_tile["x"](ti, px)
        wp.store_tile["y"](ti, p.load_tile["y"](ti))
        wp.store_tile["z"](ti, p.load_tile["z"](ti))
        if tile.lanes == TILE_WIDTH:
            v_acc += px
        else:
            for lane in range(tile.lanes):
                acc += Float64(px[lane])
    return acc + Float64(v_acc.reduce_add())


def _run_sparse_changed(h: BenchHost, uniform_scatter: Bool) raises -> BenchResult:
    comptime N = 10000
    comptime ITERS = 1000
    var w = h.create_world(16384)
    var pos_in = List[Pos](capacity=N)
    var wp_in = List[WorldPos](length=N, fill=WorldPos(0.0, 0.0, 0.0))
    for i in range(N):
        var fi = Float32(i)
        pos_in.append(Pos(fi * 0.01, fi * 0.02, fi * 0.03))
    var ents = List[Entity](length=N, fill=Entity.INVALID)
    _ = w.spawn_batch_into[Pos, WorldPos](Span(pos_in), Span(wp_in), Span(ents))
    var pos_cid = w.component_id[Pos]()

    var q1 = w.query[Read[Pos], Mut[WorldPos], Changed[Pos]]()
    var q2 = w.query[Read[Pos], Mut[WorldPos], Changed[Pos]]()
    _ = _sync_changed_pos_world(q1, w)
    _ = _sync_changed_pos_world(q2, w)

    var total_ns: UInt64 = 0
    var r1_acc: Float64 = 0.0
    var r2_acc: Float64 = 0.0
    for k in range(ITERS):
        _ = w.advance_epoch()
        var val = Float32(k + 1) * Float32(0.01)
        if not uniform_scatter:
            for i in range(100):
                _ = w.set(ents[i], pos_cid, Pos(val, 1.0, 2.0))
        else:
            var idx = 0
            while idx < N:
                _ = w.set(ents[idx], pos_cid, Pos(val, 1.0, 2.0))
                idx += 100
        var t0 = h.now_ns()
        r1_acc += _sync_changed_pos_world(q1, w)
        r2_acc += _sync_changed_pos_world(q2, w)
        total_ns += h.now_ns() - t0

    var diff = r1_acc - r2_acc
    if diff < 0.0:
        diff = -diff
    var mag = r1_acc if r1_acc >= 0.0 else -r1_acc
    if r1_acc <= 0.0 or diff > 1e-3 + 1e-5 * mag:
        w^.destroy()
        return BenchResult.fail(-1, -999999.0, total_ns // UInt64(ITERS))
    var cnt = 0
    var chk = _sum_world_x(w, cnt)
    w^.destroy()
    return BenchResult.ok(total_ns // UInt64(ITERS), chk)


@export("mb_06_sparse_changed_2rdrs")
def mb_06_sparse_changed_2rdrs(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_sparse_changed(BenchHost.from_raw(host_raw), False))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 07: 4-Level Scene Graph Hierarchy (10k Entities)
# =========================================================================
def _run_07(h: BenchHost) raises -> BenchResult:
    var w = h.create_world(16384)
    var d0 = List[Entity](capacity=125)
    var d1 = List[Entity](capacity=625)
    var d2 = List[Entity](capacity=3125)

    for _ in range(125):
        var e = w.spawn(Pos(1.0, 0.5, -0.25), WorldPos(0.0, 0.0, 0.0))
        d0.append(e)
    for i in range(125):
        for c in range(5):
            var e = w.spawn(Pos(Float32(0.2) * Float32(c), 0.1, 0.3), WorldPos(0.0, 0.0, 0.0))
            _ = w.reparent(e, d0[i])
            d1.append(e)
    for i in range(625):
        for c in range(5):
            var e = w.spawn(Pos(Float32(0.1) * Float32(c), 0.2, -0.1), WorldPos(0.0, 0.0, 0.0))
            _ = w.reparent(e, d1[i])
            d2.append(e)
    var c3 = 0
    for i in range(3125):
        if c3 >= 6125:
            break
        for _ in range(2):
            if c3 >= 6125:
                break
            var e = w.spawn(Pos(0.05, 0.05, 0.05), WorldPos(0.0, 0.0, 0.0))
            _ = w.reparent(e, d2[i])
            c3 += 1

    for _ in range(10):
        _ = w.propagate_hierarchy[Pos, WorldPos]()
    comptime ITERS = 200
    var t0 = h.now_ns()
    for _ in range(ITERS):
        _ = w.propagate_hierarchy[Pos, WorldPos]()
    var avg = (h.now_ns() - t0) // UInt64(ITERS)

    var cnt = 0
    var chk = _sum_world_x(w, cnt)
    w^.destroy()
    return BenchResult.ok(avg, chk)


@export("mb_07_hierarchy_4lvl_10k")
def mb_07_hierarchy_4lvl_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_07(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 08: Archetype Add/Remove Vel Roundtrip (10k Entities)
# =========================================================================
def _run_08(h: BenchHost) raises -> BenchResult:
    comptime N = 10000
    comptime ROUNDS = 21
    var w = h.create_world(16384)
    var pos_in = List[Pos](capacity=N)
    for i in range(N):
        pos_in.append(Pos(Float32(i) * 0.01, 0.0, 0.0))
    var ents = List[Entity](length=N, fill=Entity.INVALID)
    _ = w.spawn_batch_into[Pos](Span(pos_in), Span(ents))
    var pos_cid = w.component_id[Pos]()
    var vel_cid = w.register[Vel]()
    var zero_vel = Vel(0.0, 0.0, 0.0)
    var samples = List[UInt64](length=ROUNDS, fill=0)

    for _ in range(5):
        for i in range(N):
            _ = w.insert(ents[i], vel_cid, zero_vel)
        for i in range(N):
            _ = w.remove(ents[i], vel_cid)
    for it in range(ROUNDS):
        var t0 = h.now_ns()
        for i in range(N):
            _ = w.insert(ents[i], vel_cid, zero_vel)
        for i in range(N):
            _ = w.remove(ents[i], vel_cid)
        samples[it] = h.now_ns() - t0

    var chk: Float64 = 0.0
    for i in range(N):
        var p = w.get(ents[i], pos_cid)
        if p:
            chk += Float64(p.value().x)
    w^.destroy()
    return BenchResult.ok(_median_u64(samples), chk)


@export("mb_08_add_remove_10k")
def mb_08_add_remove_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_08(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 09: Checked Random Lookup (10k Entities, Xorshift32 Order)
# =========================================================================
def _run_09(h: BenchHost) raises -> BenchResult:
    comptime N = 10000
    comptime ITERS = 500
    var w = h.create_world(16384)
    var pos_in = List[Pos](capacity=N)
    var order = List[Int](capacity=N)
    var rng: UInt32 = 0x12345678
    for i in range(N):
        pos_in.append(Pos(Float32(i) * 0.01, 1.0, 2.0))
        order.append(Int(_xorshift32(rng) % UInt32(N)))
    var ents = List[Entity](length=N, fill=Entity.INVALID)
    _ = w.spawn_batch_into[Pos](Span(pos_in), Span(ents))
    var pos_cid = w.component_id[Pos]()

    var warm: Float64 = 0.0
    for _ in range(20):
        for i in range(N):
            var p = w.get(ents[order[i]], pos_cid)
            if p:
                var pv = p.value()
                warm += Float64(pv.x + pv.y + pv.z)

    var acc: Float64 = 0.0
    var t0 = h.now_ns()
    for _ in range(ITERS):
        for i in range(N):
            var p = w.get(ents[order[i]], pos_cid)
            if p:
                var pv = p.value()
                acc += Float64(pv.x + pv.y + pv.z)
    var avg = (h.now_ns() - t0) // UInt64(ITERS)
    if warm == -1e30:
        acc = -1.0
    w^.destroy()
    return BenchResult.ok(avg, acc)


@export("mb_09_random_lookup_10k")
def mb_09_random_lookup_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_09(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 10 & 16: Parallel Dense Integration (64K & 250K, 6 Threads)
# =========================================================================
def _par_integrate_kernel[o: MutOrigin](slab: MutSlab[o, Mut[Pos], Read[Vel]], dt: Float32):
    slab.fma_all[Pos, Vel](dt)


def _run_parallel(h: BenchHost, n: Int, cap: Int, warmup: Int, iters: Int) raises -> BenchResult:
    var w = h.create_world(cap, parallel=True)
    var bufs = _make_pos_vel_buffers(n)
    var no_ents = List[Entity]()
    _ = w.spawn_batch_into[Pos, Vel](Span(bufs[0]), Span(bufs[1]), Span(no_ents))
    var q = w.query[Mut[Pos], Read[Vel]]()
    for _ in range(warmup):
        _ = q.par_each_slab[Float32, _par_integrate_kernel](w, Float32(0.016))
    var t0 = h.now_ns()
    for _ in range(iters):
        _ = q.par_each_slab[Float32, _par_integrate_kernel](w, Float32(0.016))
    var avg = (h.now_ns() - t0) // UInt64(iters)
    var cnt = 0
    var chk = _sum_pos_x(w, cnt)
    w^.destroy()
    if cnt != n:
        return BenchResult.fail(-1, -1.0, avg)
    return BenchResult.ok(avg, chk)


@export("mb_10_parallel_iter_64k")
def mb_10_parallel_iter_64k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_parallel(BenchHost.from_raw(host_raw), 65536, 70000, 20, 400))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 11: Heterogeneous Dynamic Structs (4B / 12B / 32B / 64B)
# =========================================================================
def _run_11(h: BenchHost) raises -> BenchResult:
    comptime assert size_of[Blob4]() == 4
    comptime assert size_of[Blob12]() == 12
    comptime assert size_of[Blob32]() == 32
    comptime assert size_of[Blob64]() == 64

    var w = h.create_world(16384)
    var v12 = Blob12(1.0, 2.0, 3.0)
    var v32 = Blob32(4.0, 4.0, 4.0, 4.0, 4.0, 4.0, 4.0, 4.0)
    var v64 = Blob64(0.5, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
    for i in range(10000):
        var v4 = Blob4(Float32(1.0) + Float32(i) * Float32(0.001))
        var has12 = (i & 1) == 0
        var has32 = (i & 2) == 0
        if has12 and has32:
            _ = w.spawn(v4, v64, v12, v32)
        elif has12:
            _ = w.spawn(v4, v64, v12)
        elif has32:
            _ = w.spawn(v4, v64, v32)
        else:
            _ = w.spawn(v4, v64)

    var q = w.query[Mut[Blob4], Read[Blob64]]()
    for _ in range(20):
        for slab in q.slabs(w):
            slab.add_field[Blob4, "a", Blob64, "v0"]()
    comptime ITERS = 500
    var t0 = h.now_ns()
    for _ in range(ITERS):
        for slab in q.slabs(w):
            slab.add_field[Blob4, "a", Blob64, "v0"]()
    var avg = (h.now_ns() - t0) // UInt64(ITERS)

    var q_ro = w.query[Read[Blob4]]()
    var chk: Float64 = 0.0
    for slab in q_ro.read_slabs(w):
        var xs = slab.col[Blob4, "a"]()
        for i in range(len(slab)):
            chk += Float64(xs[i])
    w^.destroy()
    return BenchResult.ok(avg, chk)


@export("mb_11_dynamic_blobs_10k")
def mb_11_dynamic_blobs_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_11(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 12: Non-Fragmenting SparseSet Add + Get + Remove (10k)
# =========================================================================
def _run_12(h: BenchHost) raises -> BenchResult:
    comptime N = 10000
    comptime ROUNDS = 21
    var w = h.create_world(16384)
    var pos_in = List[Pos](capacity=N)
    var vel_in = List[Vel](length=N, fill=Vel(1.0, 2.0, 3.0))
    var wp_in = List[WorldPos](length=N, fill=WorldPos(0.0, 0.0, 0.0))
    for i in range(N):
        pos_in.append(Pos(Float32(i) * 0.01, 0.0, 0.0))
    var ents = List[Entity](length=N, fill=Entity.INVALID)
    _ = w.spawn_batch_into[Pos, Vel, WorldPos](Span(pos_in), Span(vel_in), Span(wp_in), Span(ents))
    var sp_cid = w.register[Sparse[SparseTagData]]()
    var samples = List[UInt64](length=ROUNDS, fill=0)

    for _ in range(5):
        for i in range(N):
            _ = w.set(ents[i], sp_cid, Sparse(SparseTagData(UInt64(i), 7)))
        for i in range(N):
            _ = w.remove(ents[i], sp_cid)

    var chk: UInt64 = 0
    for k in range(ROUNDS):
        var t0 = h.now_ns()
        for i in range(N):
            _ = w.set(ents[i], sp_cid, Sparse(SparseTagData(UInt64(i), UInt64(k))))
        for i in range(N):
            var sp = w.get(ents[i], sp_cid)
            if sp:
                chk += sp.value().value.a
        for i in range(N):
            _ = w.remove(ents[i], sp_cid)
        samples[k] = h.now_ns() - t0
    w^.destroy()
    return BenchResult.ok(_median_u64(samples), Float64(chk & 0xFFFF))


@export("mb_12_sparse_dontfrag_10k")
def mb_12_sparse_dontfrag_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_12(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 13: M:N Relations (20k Likes Edges + Wildcard + 500 Deletes)
# =========================================================================
@always_inline
def _add_likes(mut w: World, srcs: List[Entity], tgts: List[Entity]):
    for i in range(10000):
        _ = w.add_relation[Likes](srcs[i], tgts[i % 2000], OnDeletePolicy.remove)
        _ = w.add_relation[Likes](srcs[i], tgts[(i * 7 + 3) % 2000], OnDeletePolicy.remove)


def _check_likes(w: World, srcs: List[Entity], tgts: List[Entity], removed: Int) -> Int:
    var targets = List[Entity](length=3, fill=Entity.INVALID)
    var edges = 0
    var sources = 0
    for j in range(2000):
        if w.is_alive(tgts[j]) != (j >= removed):
            return -1
    for i in range(10000):
        var src = srcs[i]
        if not w.is_alive(src):
            return -1
        var a = i % 2000
        var b = (i * 7 + 3) % 2000
        var count = w.relation_targets[Likes](src, Span(targets))
        var expected = (1 if a >= removed else 0) + (1 if b >= removed else 0)
        if count != expected:
            return -1
        if count == 2 and targets[0] == targets[1]:
            return -1
        for k in range(count):
            var t = targets[k]
            if t != tgts[a] and t != tgts[b]:
                return -1
            if not w.is_alive(t):
                return -1
        edges += count
        if count > 0:
            sources += 1
    if edges != (20000 if removed == 0 else 15000):
        return -1
    return sources


def _run_13(h: BenchHost) raises -> BenchResult:
    comptime ROUNDS = 11
    var samples = List[UInt64](length=ROUNDS, fill=0)
    var tgts = List[Entity](length=2000, fill=Entity.INVALID)
    var srcs = List[Entity](length=10000, fill=Entity.INVALID)
    var pre_cnt = 0
    var post_cnt = 0
    var valid = True
    for r in range(ROUNDS + 1):
        var w = h.create_world(16384)
        var n_targets = w.spawn_empty_batch(2000, Span(tgts))
        var n_sources = w.spawn_empty_batch(10000, Span(srcs))
        if n_targets != 2000 or n_sources != 10000:
            valid = False
        elif r == ROUNDS:
            _add_likes(w, srcs, tgts)
            pre_cnt = _check_likes(w, srcs, tgts, 0)
            valid = pre_cnt == 10000
        else:
            var r_pre: UInt64 = 0
            var t0 = h.now_ns()
            _add_likes(w, srcs, tgts)
            for i in range(10000):
                if w.has_any_relation[Likes](srcs[i]):
                    r_pre += 1
            for i in range(500):
                _ = w.despawn(tgts[i])
            samples[r] = h.now_ns() - t0
            post_cnt = _check_likes(w, srcs, tgts, 500)
            valid = r_pre == 10000 and post_cnt == 9290
        w^.destroy()
        if not valid:
            break
    if not valid:
        return BenchResult.fail(-1)
    return BenchResult.ok(_median_u64(samples), Float64(pre_cnt + post_cnt))


@export("mb_13_mn_relations_10k")
def mb_13_mn_relations_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_13(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 14: Deep 12-Level Hierarchy (10k Entities + 100 Reparents)
# =========================================================================
def _run_14(h: BenchHost) raises -> BenchResult:
    var w = h.create_world(16384)
    var all = List[Entity](capacity=10000)
    for _ in range(833):
        var par = Entity.INVALID
        for _ in range(12):
            var e = w.spawn(Pos(1.0, 0.25, -0.1), WorldPos(0.0, 0.0, 0.0))
            if par.is_valid():
                _ = w.reparent(e, par)
            all.append(e)
            par = e
    while len(all) < 10000:
        var e = w.spawn(Pos(1.0, 0.25, -0.1), WorldPos(0.0, 0.0, 0.0))
        _ = w.reparent(e, Entity.INVALID)
        all.append(e)
    for k in range(100):
        _ = w.reparent(all[k * 12 + 6], all[((k + 1) % 833) * 12 + 1])

    for _ in range(5):
        _ = w.propagate_hierarchy[Pos, WorldPos]()
    comptime ITERS = 100
    var t0 = h.now_ns()
    for _ in range(ITERS):
        _ = w.propagate_hierarchy[Pos, WorldPos]()
    var avg = (h.now_ns() - t0) // UInt64(ITERS)

    var cnt = 0
    var chk = _sum_world_x(w, cnt)
    w^.destroy()
    return BenchResult.ok(avg, chk)


@export("mb_14_deep_12lvl_dfs_10k")
def mb_14_deep_12lvl_dfs_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_14(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmarks 15, 16, 17 Exports
# =========================================================================
@export("mb_15_scale_iter_100k")
def mb_15_scale_iter_100k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_dense_iter(BenchHost.from_raw(host_raw), 100000, 131072, 20, 300))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


@export("mb_16_scale_parallel_250k")
def mb_16_scale_parallel_250k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_parallel(BenchHost.from_raw(host_raw), 250000, 262144, 10, 150))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


@export("mb_17_sparse_changed_uniform_1pct")
def mb_17_sparse_changed_uniform_1pct(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_sparse_changed(BenchHost.from_raw(host_raw), True))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 18: Entity Churn (50k Spawn + 25k Despawn + 25k Respawn + Iter)
# =========================================================================
def _run_18(h: BenchHost) raises -> BenchResult:
    comptime N = 50000
    comptime ROUNDS = 11
    var samples = List[UInt64](length=ROUNDS, fill=0)
    var ents = List[Entity](length=N, fill=Entity.INVALID)
    var chk: Float64 = 0.0

    for r in range(ROUNDS):
        var w = h.create_world(65536)
        var sp = w.spawner[Pos, Vel]()
        var q = w.query[Read[Pos], Read[Vel]]()
        var t0 = h.now_ns()
        for i in range(N):
            ents[i] = sp.spawn(w, Pos(Float32(i) * 0.01, 0.0, 0.0), Vel(1.0, -0.5, 0.25))
        var idx = 0
        while idx < N:
            _ = w.despawn(ents[idx])
            idx += 2
        for j in range(N // 2):
            ents[j * 2] = sp.spawn(w, Pos(Float32(N + j) * 0.01, 0.0, 0.0), Vel(1.0, -0.5, 0.25))
        var alive = 0
        var round_chk: Float64 = 0.0
        for slab in q.read_slabs(w):
            var xs = slab.col[Pos, "x"]()
            for i in range(len(slab)):
                round_chk += Float64(xs[i])
            alive += len(slab)
        samples[r] = h.now_ns() - t0
        w^.destroy()
        if alive != N:
            return BenchResult.fail(-1)
        chk = round_chk
    return BenchResult.ok(_median_u64(samples), chk)


@export("mb_18_churn_spawn_despawn_50k")
def mb_18_churn_spawn_despawn_50k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_18(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 19: Mixed 50k Frame (30k Move + 10k Hier + 1% Dirty + 2k Cmds)
# =========================================================================
@always_inline
def _sync_changed_sensor(
    mut q: Query[Read[Pos], Mut[WorldPos], With[SensorTag], Changed[Pos]], mut w: World
) -> Float64:
    var acc: Float64 = 0.0
    var v_acc = TileF32(0.0)
    for tile in q.tiles(w):
        var ti = tile.index
        var p = tile.slab.planar[Pos]()
        var wp = tile.slab.mut_planar[WorldPos]()
        var px = p.load_tile["x"](ti)
        wp.store_tile["x"](ti, px)
        wp.store_tile["y"](ti, p.load_tile["y"](ti))
        wp.store_tile["z"](ti, p.load_tile["z"](ti))
        if tile.lanes == TILE_WIDTH:
            v_acc += px
        else:
            for lane in range(tile.lanes):
                acc += Float64(px[lane])
    return acc + Float64(v_acc.reduce_add())


def _run_19(h: BenchHost) raises -> BenchResult:
    comptime N_MOVE = 30000
    comptime N_SENS = 10000
    comptime WARMUP = 4
    comptime FRAMES = 100
    var w = h.create_world(65536)

    # Group A: 30,000 moving entities (first 1,000 start with DataVal(1.0))
    var moving = List[Entity](capacity=N_MOVE)
    for i in range(N_MOVE):
        var fi = Float32(i)
        var p = Pos(fi * 0.01, fi * 0.02, fi * 0.03)
        var v = Vel(1.0, -0.5, 0.25)
        if i < 1000:
            moving.append(w.spawn(p, v, DataVal(1.0)))
        else:
            moving.append(w.spawn(p, v))

    # Group B: 10,000 4-level hierarchical entities (125 -> 625 -> 3125 -> 6125)
    var d0 = List[Entity](capacity=125)
    var d1 = List[Entity](capacity=625)
    var d2 = List[Entity](capacity=3125)
    for _ in range(125):
        d0.append(w.spawn(Pos(1.0, 0.5, -0.25), WorldPos(0.0, 0.0, 0.0), HierTag()))
    for i in range(125):
        for c in range(5):
            var e = w.spawn(Pos(Float32(0.2) * Float32(c), 0.1, 0.3), WorldPos(0.0, 0.0, 0.0), HierTag())
            _ = w.reparent(e, d0[i])
            d1.append(e)
    for i in range(625):
        for c in range(5):
            var e = w.spawn(Pos(Float32(0.1) * Float32(c), 0.2, -0.1), WorldPos(0.0, 0.0, 0.0), HierTag())
            _ = w.reparent(e, d1[i])
            d2.append(e)
    var c3 = 0
    for i in range(3125):
        if c3 >= 6125:
            break
        for _ in range(2):
            if c3 >= 6125:
                break
            var e = w.spawn(Pos(0.05, 0.05, 0.05), WorldPos(0.0, 0.0, 0.0), HierTag())
            _ = w.reparent(e, d2[i])
            c3 += 1

    # Group C: 10,000 sparse-monitored sensor entities
    var sensors = List[Entity](capacity=N_SENS)
    for i in range(N_SENS):
        var fi = Float32(i)
        sensors.append(w.spawn(Pos(fi * 0.01, fi * 0.02, fi * 0.03), WorldPos(0.0, 0.0, 0.0), SensorTag()))

    var pos_cid = w.component_id[Pos]()
    var dv_cid = w.component_id[DataVal]()
    var q_move = w.query[Mut[Pos], Read[Vel]]()
    var q_sens = w.query[Read[Pos], Mut[WorldPos], With[SensorTag], Changed[Pos]]()
    _ = _sync_changed_sensor(q_sens, w)

    var sensor_sink: Float64 = 0.0
    var t0: UInt64 = 0
    for f in range(WARMUP + FRAMES):
        if f == WARMUP:
            t0 = h.now_ns()

        # Phase 1: Integrate 30k moving entities
        for slab in q_move.slabs(w):
            slab.fma_all[Pos, Vel](Float32(0.016))

        # Phase 2: Propagate 4-level hierarchy (10k)
        _ = w.propagate_hierarchy[Pos, WorldPos]()

        # Phase 3: Mutate 1% rotating sensors (100 of 10k) + sparse changed read
        _ = w.advance_epoch()
        var base = (f % 100) * 100
        var val = Float32(f + 1) * Float32(0.01)
        for j in range(100):
            _ = w.set(sensors[base + j], pos_cid, Pos(val, 1.0, 2.0))
        sensor_sink += _sync_changed_sensor(q_sens, w)

        # Phase 4: Push & flush 2,000 deferred structural commands on 2,000 distinct entities
        var cmds = w.commands()
        if (f & 1) == 0:
            for i in range(1000):
                _ = cmds.remove(moving[i], dv_cid)
            for i in range(1000, 2000):
                _ = cmds.insert(moving[i], dv_cid, DataVal(1.0))
        else:
            for i in range(1000):
                _ = cmds.insert(moving[i], dv_cid, DataVal(1.0))
            for i in range(1000, 2000):
                _ = cmds.remove(moving[i], dv_cid)
        _ = w.flush_commands()

    var avg = (h.now_ns() - t0) // UInt64(FRAMES)

    var chk: Float64 = 0.0
    var mv_cnt = 0
    var q_mv_ro = w.query[Read[Pos], Read[Vel]]()
    for slab in q_mv_ro.read_slabs(w):
        var xs = slab.col[Pos, "x"]()
        for i in range(len(slab)):
            chk += Float64(xs[i])
        mv_cnt += len(slab)

    var q_hier_ro = w.query[Read[WorldPos], With[HierTag]]()
    for slab in q_hier_ro.read_slabs(w):
        var xs = slab.col[WorldPos, "x"]()
        for i in range(len(slab)):
            chk += Float64(xs[i])

    var sens_cnt = 0
    var q_sens_ro = w.query[Read[WorldPos], With[SensorTag]]()
    for slab in q_sens_ro.read_slabs(w):
        var xs = slab.col[WorldPos, "x"]()
        for i in range(len(slab)):
            chk += Float64(xs[i])
        sens_cnt += len(slab)

    var dv_cnt = 0
    var q_dv = w.query[Read[DataVal]]()
    for slab in q_dv.read_slabs(w):
        dv_cnt += len(slab)
    chk += Float64(dv_cnt)

    w^.destroy()
    if sensor_sink <= 0.0 or mv_cnt != N_MOVE or sens_cnt != N_SENS or dv_cnt != 1000:
        return BenchResult.fail(-1, -1.0, avg)
    return BenchResult.ok(avg, chk)


@export("mb_19_mixed_frame_sim_50k")
def mb_19_mixed_frame_sim_50k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_19(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 20: Binary World Snapshot Roundtrip (50k, Malphas-Only)
# =========================================================================
def _snapshot_checksum(mut w: World) -> Float64:
    var q = w.query[Read[Pos], Read[Vel], Read[WorldPos]]()
    var acc: Float64 = 0.0
    for slab in q.read_slabs(w):
        var lx = slab.col[Pos, "x"]()
        var vx = slab.col[Vel, "x"]()
        var wx = slab.col[WorldPos, "x"]()
        for i in range(len(slab)):
            acc += Float64(lx[i]) + Float64(vx[i]) + Float64(wx[i])
    return acc


def _run_20(h: BenchHost) raises -> BenchResult:
    comptime N = 50000
    comptime BUF_BYTES = 4194304
    comptime WARMUP = 3
    comptime ROUNDS = 15
    var src = h.create_world(65536)
    var bufs = _make_pos_vel_buffers(N)
    var wp_in = List[WorldPos](capacity=N)
    for i in range(N):
        var p = bufs[0][i]
        wp_in.append(WorldPos(p.x, p.y, p.z))
    var no_ents = List[Entity]()
    _ = src.spawn_batch_into[Pos, Vel, WorldPos](Span(bufs[0]), Span(bufs[1]), Span(wp_in), Span(no_ents))
    var ref_chk = _snapshot_checksum(src)
    var snap = List[UInt8](length=BUF_BYTES, fill=0)
    var samples = List[UInt64](length=ROUNDS, fill=0)

    var last_written: UInt64 = 0
    var last_chk: Float64 = 0.0
    for r in range(WARMUP + ROUNDS):
        var dst = h.create_world(65536)
        _ = dst.register[Pos]()
        _ = dst.register[Vel]()
        _ = dst.register[WorldPos]()
        var t0 = h.now_ns()
        var written = src.save_snapshot(Span(snap), exact_handles=True)
        var restored = 0
        if written > 0:
            try:
                restored = dst.load_snapshot(Span(snap)[0:written], replace_existing=True)
            except _:
                restored = -1
        var dt_ns = h.now_ns() - t0
        var dst_chk = _snapshot_checksum(dst)
        dst^.destroy()
        var diff = dst_chk - ref_chk
        if diff < 0.0:
            diff = -diff
        if written <= 0 or restored != N or diff > 1e-6:
            src^.destroy()
            return BenchResult.fail(-1)
        if r >= WARMUP:
            samples[r - WARMUP] = dt_ns
        last_written = UInt64(written)
        last_chk = dst_chk
    src^.destroy()
    return BenchResult.ok(_median_u64(samples), last_chk, last_written)


@export("mb_20_snapshot_roundtrip_50k")
def mb_20_snapshot_roundtrip_50k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_20(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 21: 24-Component Complex Entity (~416 B/ent, Hot/Medium/Cold)
# =========================================================================
@always_inline
def _integrate_world_axis_4x[axis: StringLiteral, o: MutOrigin](
    slab: MutSlab[o, Mut[Pos], Read[Vel], Mut[WorldPos], Read[AabbExt]],
    n_tiles: Int,
    vdt: TileF32,
    vhalf: TileF32,
):
    var p = slab.mut_planar[Pos]()
    var v = slab.planar[Vel]()
    var wp = slab.mut_planar[WorldPos]()
    var ext = slab.planar[AabbExt]()
    var t = 0
    while t + 4 <= n_tiles:
        var p0 = v.load_tile[axis](t).fma(vdt, p.load_tile[axis](t))
        var p1 = v.load_tile[axis](t + 1).fma(vdt, p.load_tile[axis](t + 1))
        var p2 = v.load_tile[axis](t + 2).fma(vdt, p.load_tile[axis](t + 2))
        var p3 = v.load_tile[axis](t + 3).fma(vdt, p.load_tile[axis](t + 3))
        p.store_tile[axis](t, p0)
        p.store_tile[axis](t + 1, p1)
        p.store_tile[axis](t + 2, p2)
        p.store_tile[axis](t + 3, p3)
        wp.store_tile[axis](t, ext.load_tile[axis](t).fma(vhalf, p0))
        wp.store_tile[axis](t + 1, ext.load_tile[axis](t + 1).fma(vhalf, p1))
        wp.store_tile[axis](t + 2, ext.load_tile[axis](t + 2).fma(vhalf, p2))
        wp.store_tile[axis](t + 3, ext.load_tile[axis](t + 3).fma(vhalf, p3))
        t += 4
    while t < n_tiles:
        var np = v.load_tile[axis](t).fma(vdt, p.load_tile[axis](t))
        p.store_tile[axis](t, np)
        wp.store_tile[axis](t, ext.load_tile[axis](t).fma(vhalf, np))
        t += 1


def _run_21(h: BenchHost) raises -> BenchResult:
    comptime N = 50000
    comptime WARMUP = 10
    comptime FRAMES = 100

    comptime assert size_of[Pos]() == 12 and size_of[Vel]() == 12 and size_of[WorldPos]() == 12
    comptime assert size_of[RotQuat]() == 16 and size_of[Scale]() == 12 and size_of[AabbExt]() == 12
    comptime assert size_of[Health]() == 8 and size_of[Stamina]() == 8 and size_of[Cooldown]() == 8 and size_of[AiState]() == 8
    comptime assert size_of[Inventory]() == 64 and size_of[QuestFlags]() == 32 and size_of[LootTable]() == 32
    comptime assert size_of[DialogueRef]() == 16 and size_of[AudioMeta]() == 16 and size_of[NetSync]() == 16
    comptime assert size_of[DebugTag]() == 16 and size_of[Faction]() == 16 and size_of[Crafting]() == 16
    comptime assert size_of[Equipment]() == 16 and size_of[StatusFx]() == 16 and size_of[PathCache]() == 16
    comptime assert size_of[AnimMeta]() == 16 and size_of[SaveMeta]() == 16

    var w = h.create_world(65536)
    var no_ents = List[Entity]()
    var spawned = w.spawn_empty_batch[
        Pos, Vel, WorldPos, RotQuat, Scale, AabbExt,
        Health, Stamina, Cooldown, AiState,
        Cold[Inventory], Cold[QuestFlags], Cold[LootTable], Cold[DialogueRef],
        Cold[AudioMeta], Cold[NetSync], Cold[DebugTag], Cold[Faction],
        Cold[Crafting], Cold[Equipment], Cold[StatusFx], Cold[PathCache],
        Cold[AnimMeta], Cold[SaveMeta],
    ](N, Span(no_ents))
    if spawned != N:
        w^.destroy()
        return BenchResult.fail(-1)

    # Initialize all 24 user components identically to Flecs & Bevy (materializing physical cold RAM)
    var q_init_h = w.query[Mut[Pos], Mut[Vel], Mut[WorldPos], Mut[RotQuat], Mut[Scale], Mut[AabbExt]]()
    var gi = 0
    for slab in q_init_h.slabs(w):
        var px = slab.mut_col[Pos, "x"](); var py = slab.mut_col[Pos, "y"](); var pz = slab.mut_col[Pos, "z"]()
        var vx = slab.mut_col[Vel, "x"](); var vy = slab.mut_col[Vel, "y"](); var vz = slab.mut_col[Vel, "z"]()
        var wx = slab.mut_col[WorldPos, "x"](); var wy = slab.mut_col[WorldPos, "y"](); var wz = slab.mut_col[WorldPos, "z"]()
        var rx = slab.mut_col[RotQuat, "x"](); var ry = slab.mut_col[RotQuat, "y"](); var rz = slab.mut_col[RotQuat, "z"](); var rw = slab.mut_col[RotQuat, "w"]()
        var sx = slab.mut_col[Scale, "x"](); var sy = slab.mut_col[Scale, "y"](); var sz = slab.mut_col[Scale, "z"]()
        var ax = slab.mut_col[AabbExt, "x"](); var ay = slab.mut_col[AabbExt, "y"](); var az = slab.mut_col[AabbExt, "z"]()
        for r in range(len(slab)):
            var fi = Float32(gi)
            px[r] = fi * 0.01; py[r] = fi * 0.02; pz[r] = fi * 0.03
            vx[r] = 1.0; vy[r] = -0.5; vz[r] = 0.25
            wx[r] = 0.0; wy[r] = 0.0; wz[r] = 0.0
            rx[r] = 0.0; ry[r] = 0.0; rz[r] = 0.0; rw[r] = 1.0
            sx[r] = 1.0; sy[r] = 1.0; sz[r] = 1.0
            ax[r] = Float32(0.5) + Float32(gi & 7) * Float32(0.25); ay[r] = 1.0; az[r] = 0.5
            gi += 1

    var q_init_m = w.query[Mut[Health], Mut[Stamina], Mut[Cooldown], Mut[AiState]]()
    gi = 0
    for slab in q_init_m.slabs(w):
        var hc = slab.mut_col[Health, "cur"](); var hm = slab.mut_col[Health, "max"]()
        var sc = slab.mut_col[Stamina, "cur"](); var sm = slab.mut_col[Stamina, "max"]()
        var cc = slab.mut_col[Cooldown, "cur"](); var cd = slab.mut_col[Cooldown, "dur"]()
        var ast = slab.mut_col[AiState, "state", DType.uint32](); var atg = slab.mut_col[AiState, "target", DType.uint32]()
        for r in range(len(slab)):
            hc[r] = Float32(100.0) + Float32(gi & 31) * Float32(0.5); hm[r] = 200.0
            sc[r] = Float32(50.0) + Float32(gi & 15) * Float32(0.25); sm[r] = 100.0
            cc[r] = 0.0; cd[r] = 2.0
            ast[r] = UInt32(gi & 3); atg[r] = UInt32(gi)
            gi += 1

    var z4f = SIMD[DType.float32, 4](0.0)
    var o4f = SIMD[DType.float32, 4](1.0, 0.0, 0.0, 0.0)
    var q_init_c1 = w.query[
        Mut[Cold[Inventory]], Mut[Cold[QuestFlags]], Mut[Cold[LootTable]], Mut[Cold[DialogueRef]],
        Mut[Cold[AudioMeta]], Mut[Cold[NetSync]], Mut[Cold[DebugTag]],
    ]()
    gi = 0
    for slab in q_init_c1.slabs(w):
        var invs = slab.mut_blob[Cold[Inventory]]()
        var qfs = slab.mut_blob[Cold[QuestFlags]]()
        var lts = slab.mut_blob[Cold[LootTable]]()
        var drs = slab.mut_blob[Cold[DialogueRef]]()
        var ams = slab.mut_blob[Cold[AudioMeta]]()
        var nss = slab.mut_blob[Cold[NetSync]]()
        var dts = slab.mut_blob[Cold[DebugTag]]()
        for r in range(len(slab)):
            invs[r] = Cold(Inventory(SIMD[DType.float32, 4](Float32(gi & 63) * Float32(0.5), 0.0, 0.0, 0.0), z4f, z4f, z4f))
            qfs[r] = Cold(QuestFlags(UInt64(gi + 1), 0, 0, 0))
            lts[r] = Cold(LootTable(o4f, z4f))
            drs[r] = Cold(DialogueRef(UInt64(gi + 1), 0))
            ams[r] = Cold(AudioMeta(o4f))
            nss[r] = Cold(NetSync(UInt64(gi + 1), 0))
            dts[r] = Cold(DebugTag(UInt64(gi + 1), 0))
            gi += 1

    var q_init_c2 = w.query[
        Mut[Cold[Faction]], Mut[Cold[Crafting]], Mut[Cold[Equipment]], Mut[Cold[StatusFx]],
        Mut[Cold[PathCache]], Mut[Cold[AnimMeta]], Mut[Cold[SaveMeta]],
    ]()
    gi = 0
    for slab in q_init_c2.slabs(w):
        var facs = slab.mut_blob[Cold[Faction]]()
        var crs = slab.mut_blob[Cold[Crafting]]()
        var eqs = slab.mut_blob[Cold[Equipment]]()
        var sfxs = slab.mut_blob[Cold[StatusFx]]()
        var pcs = slab.mut_blob[Cold[PathCache]]()
        var anms = slab.mut_blob[Cold[AnimMeta]]()
        var sms = slab.mut_blob[Cold[SaveMeta]]()
        for r in range(len(slab)):
            facs[r] = Cold(Faction(SIMD[DType.uint32, 4](UInt32((gi & 7) + 1), 0, 0, 0)))
            crs[r] = Cold(Crafting(SIMD[DType.uint32, 4](UInt32((gi & 15) + 1), 0, 0, 0)))
            eqs[r] = Cold(Equipment(SIMD[DType.uint32, 4](UInt32((gi & 31) + 1), 0, 0, 0)))
            sfxs[r] = Cold(StatusFx(o4f))
            pcs[r] = Cold(PathCache(o4f))
            anms[r] = Cold(AnimMeta(o4f))
            sms[r] = Cold(SaveMeta(UInt64(gi + 1), 0))
            gi += 1

    var q_hot = w.query[Mut[Pos], Read[Vel], Mut[WorldPos], Read[AabbExt]]()
    var q_med = w.query[Mut[Health], Read[Stamina]]()
    var q_cold = w.query[Mut[Cold[Inventory]]]()

    var v_dt = TileF32(0.016)
    var v_half = TileF32(0.5)
    var t0: UInt64 = 0
    for f in range(WARMUP + FRAMES):
        if f == WARMUP:
            t0 = h.now_ns()

        # (a) 100% hot spatial/kinematic update across all 50,000 entities (auto dirty-epoch!)
        for slab in q_hot.slabs(w):
            var n_tiles = slab.tile_count()
            _integrate_world_axis_4x["x"](slab, n_tiles, v_dt, v_half)
            _integrate_world_axis_4x["y"](slab, n_tiles, v_dt, v_half)
            _integrate_world_axis_4x["z"](slab, n_tiles, v_dt, v_half)

        # (b) 10% medium gameplay update (every 10th entity, auto dirty-epoch!)
        var med_base = 0
        for slab in q_med.slabs(w):
            var hp = slab.mut_col[Health, "cur"]()
            var st = slab.col[Stamina, "cur"]()
            var n_ent = len(slab)
            var rem = med_base % 10
            var r = 0 if rem == 0 else (10 - rem)
            while r < n_ent:
                hp[r] += st[r] * Float32(0.001)
                r += 10
            med_base += n_ent

        # (c) 0.5% cold update (every 200th entity, auto cold dirty-epoch!)
        var cold_base = 0
        for slab in q_cold.slabs(w):
            var invs = slab.mut_blob[Cold[Inventory]]()
            var n_ent = len(slab)
            var rem = cold_base % 200
            var r = 0 if rem == 0 else (200 - rem)
            while r < n_ent:
                invs[r].value.s0[0] += Float32(1.0)
                r += 200
            cold_base += n_ent

    var avg = (h.now_ns() - t0) // UInt64(FRAMES)

    var chk: Float64 = 0.0
    var cnt_hot = 0
    chk += _sum_world_x(w, cnt_hot)

    var cnt_med = 0
    var q_med_ro = w.query[Read[Health]]()
    for slab in q_med_ro.read_slabs(w):
        var hc = slab.col[Health, "cur"]()
        for r in range(len(slab)):
            chk += Float64(hc[r])
        cnt_med += len(slab)

    var cnt_cold = 0
    var q_cold_ro = w.query[Read[Cold[Inventory]]]()
    for slab in q_cold_ro.read_slabs(w):
        var invs = slab.blob[Cold[Inventory]]()
        for r in range(len(slab)):
            chk += Float64(invs[r].value.s0[0])
        cnt_cold += len(slab)

    w^.destroy()
    if cnt_hot != N or cnt_med != N or cnt_cold != N:
        return BenchResult.fail(-3, -3.0, avg)
    return BenchResult.ok(avg, chk)


@export("mb_21_complex_entity_24comp_hot_cold_50k")
def mb_21_complex_entity_24comp_hot_cold_50k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_21(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 22: Incremental Spatial Broadphase + 2,000 Overlap Queries (50k)
# =========================================================================
def _run_22(h: BenchHost) raises -> BenchResult:
    comptime N = 50000
    comptime N_QUERIES = 2000
    comptime BATCH = 2500
    comptime WARMUP = 5
    comptime FRAMES = 30
    comptime MAX_OUT = 512

    var w = h.create_world(65536)
    var grid = SpatialGrid.empty()
    if not spatial_init_host(grid, h, N, Float32(4.0), Float32(0.15)):
        w^.destroy()
        return BenchResult.fail(-2, -2.0)

    var pos_in = List[Pos](capacity=N)
    var he_in = List[HalfExtent](capacity=N)
    var sl_in = List[SpatialSlot](capacity=N)
    var uids = List[UInt64](capacity=N)
    var min_x = List[Float32](capacity=N)
    var min_y = List[Float32](capacity=N)
    var min_z = List[Float32](capacity=N)
    var max_x = List[Float32](capacity=N)
    var max_y = List[Float32](capacity=N)
    var max_z = List[Float32](capacity=N)

    var rng: UInt32 = 0x5A17B221
    for i in range(N):
        var px = Float32(_xorshift32(rng) & 0xFFFFFF) * (Float32(200.0) / Float32(16777216.0))
        var py = Float32(_xorshift32(rng) & 0xFFFFFF) * (Float32(200.0) / Float32(16777216.0))
        var pz = Float32(_xorshift32(rng) & 0xFFFFFF) * (Float32(200.0) / Float32(16777216.0))
        var hx = Float32(0.5) + Float32(_xorshift32(rng) & 0xFFFF) * (Float32(1.0) / Float32(65536.0))
        var hy = Float32(0.5) + Float32(_xorshift32(rng) & 0xFFFF) * (Float32(1.0) / Float32(65536.0))
        var hz = Float32(0.5) + Float32(_xorshift32(rng) & 0xFFFF) * (Float32(1.0) / Float32(65536.0))
        pos_in.append(Pos(px, py, pz))
        he_in.append(HalfExtent(hx, hy, hz))
        sl_in.append(SpatialSlot(UInt32(i)))
        uids.append(UInt64(i + 1))
        min_x.append(px - hx); min_y.append(py - hy); min_z.append(pz - hz)
        max_x.append(px + hx); max_y.append(py + hy); max_z.append(pz + hz)

    var ents = List[Entity](length=N, fill=Entity.INVALID)
    var spawned = w.spawn_batch_into[Pos, HalfExtent, SpatialSlot](
        Span(pos_in), Span(he_in), Span(sl_in), Span(ents)
    )
    var inserted = spatial_insert_batch_spans(
        grid, Span(uids), Span(min_x), Span(min_y), Span(min_z), Span(max_x), Span(max_y), Span(max_z)
    )
    if spawned != N or Int(inserted) != N:
        spatial_destroy_host(grid, h)
        w^.destroy()
        return BenchResult.fail(-3, -3.0)

    var pos_cid = w.component_id[Pos]()
    var q_sp = w.query[Read[Pos], Read[HalfExtent], Read[SpatialSlot], Changed[Pos]]()
    # Consume initial spawn ticks non-destructively
    for _ in q_sp.read_tiles(w):
        pass

    var q_x = List[Float32](capacity=N_QUERIES)
    var q_y = List[Float32](capacity=N_QUERIES)
    var q_z = List[Float32](capacity=N_QUERIES)
    var qrng: UInt32 = 0x9E3779B9
    for _ in range(N_QUERIES):
        q_x.append(Float32(_xorshift32(qrng) & 0xFFFFFF) * (Float32(196.0) / Float32(16777216.0)))
        q_y.append(Float32(_xorshift32(qrng) & 0xFFFFFF) * (Float32(196.0) / Float32(16777216.0)))
        q_z.append(Float32(_xorshift32(qrng) & 0xFFFFFF) * (Float32(196.0) / Float32(16777216.0)))
    var out_ids = List[UInt64](length=MAX_OUT, fill=0)

    var total_overlaps: UInt64 = 0
    var id_sum: UInt64 = 0
    var xor_sum: UInt64 = 0
    var warmup_sink: UInt64 = 0
    var t0: UInt64 = 0

    for f in range(WARMUP + FRAMES):
        if f == WARMUP:
            t0 = h.now_ns()
        _ = w.advance_epoch()

        # 1. Move 5% rotating batch (2,500 entities) via checked safe get/set (auto-marks Pos tile dirty)
        var base = (f % 20) * BATCH
        for i in range(BATCH):
            var e = ents[base + i]
            var p_opt = w.get(e, pos_cid)
            if p_opt:
                var p = p_opt.value()
                _ = w.set(e, pos_cid, Pos(p.x + Float32(0.05), p.y - Float32(0.03), p.z + Float32(0.04)))

        # 2. Non-destructive Changed[Pos] dirty-tile sync into SpatialGrid (hardware CTZ skips 95% clean tiles)
        for tile in q_sp.read_tiles(w):
            var ti = tile.index
            var p = tile.slab.planar[Pos]()
            var he = tile.slab.planar[HalfExtent]()
            var slv = tile.slab.planar[SpatialSlot]()
            var px = p.load_tile["x"](ti)
            var py = p.load_tile["y"](ti)
            var pz = p.load_tile["z"](ti)
            var hx = he.load_tile["x"](ti)
            var hy = he.load_tile["y"](ti)
            var hz = he.load_tile["z"](ti)
            var sl = slv.load_tile["slot", DType.uint32](ti)
            for lane in range(tile.lanes):
                var x = px[lane]; var y = py[lane]; var z = pz[lane]
                var ex = hx[lane]; var ey = hy[lane]; var ez = hz[lane]
                _ = spatial_update_slot(grid, sl[lane], x - ex, y - ey, z - ez, x + ex, y + ey, z + ez)

        # 3. Execute 2,000 deterministic 4x4x4 AABB overlap queries
        for q in range(N_QUERIES):
            var x0 = q_x[q]; var y0 = q_y[q]; var z0 = q_z[q]
            var cnt = spatial_query_aabb_span(
                grid, x0, y0, z0, x0 + Float32(4.0), y0 + Float32(4.0), z0 + Float32(4.0), Span(out_ids)
            )
            if f >= WARMUP:
                total_overlaps += UInt64(cnt)
                var qx: UInt64 = 0
                for k in range(Int(cnt)):
                    var uid = out_ids[k]
                    id_sum += uid
                    qx ^= uid
                xor_sum += qx
            else:
                warmup_sink += UInt64(cnt)

    var avg = (h.now_ns() - t0) // UInt64(FRAMES)
    spatial_destroy_host(grid, h)
    w^.destroy()
    if warmup_sink == 0 or total_overlaps == 0:
        return BenchResult.fail(-4, -4.0, avg)
    var chk = Float64(total_overlaps) + Float64(id_sum) + Float64(xor_sum)
    return BenchResult.ok_counts(avg, chk, total_overlaps, id_sum, xor_sum)


@export("mb_22_dirty_tile_broadphase_spatial_50k")
def mb_22_dirty_tile_broadphase_spatial_50k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_22(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


@export("mb_22_dirty_tile_broadphase_spatial_50k_counts")
def mb_22_dirty_tile_broadphase_spatial_50k_counts(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_counts_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_counts(out_ns_raw, out_chk_raw, out_counts_raw, _run_22(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_counts(out_ns_raw, out_chk_raw, out_counts_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 23: Skeletal Skinning Subsystem (2,000 Rigs x 64 Bones)
# =========================================================================
def _run_23(h: BenchHost) raises -> BenchResult:
    comptime N_RIGS = 2000
    comptime N_BONES = 64
    comptime WARMUP = 5
    comptime FRAMES = 50
    comptime INV_SQRT2: Float32 = 0.7071067811865475244

    var skel = SkeletonAsset.empty()
    var clip = AnimClipAsset.empty()
    var pool = AnimRigPool.empty()
    if not skeleton_init_host(skel, h, N_BONES):
        return BenchResult.fail(-1)
    if not anim_clip_init_host(clip, h, N_BONES, 2, Float32(1.0), True):
        skeleton_destroy_host(skel, h)
        return BenchResult.fail(-2, -2.0)
    if not anim_pool_init_host(pool, h, N_RIGS, N_BONES):
        anim_clip_destroy_host(clip, h)
        skeleton_destroy_host(skel, h)
        return BenchResult.fail(-3, -3.0)

    var parent = List[Int16](length=N_BONES, fill=-1)
    var is_leaf = List[UInt8](length=N_BONES, fill=1)
    for b in range(1, 12):
        parent[b] = Int16(b - 1)
    parent[12] = 5
    for b in range(13, 16):
        parent[b] = Int16(b - 1)
    for fg in range(5):
        var base_b = 16 + fg * 2
        parent[base_b] = 15
        parent[base_b + 1] = Int16(base_b)
    parent[26] = 5
    for b in range(27, 30):
        parent[b] = Int16(b - 1)
    for fg in range(5):
        var base_b = 30 + fg * 2
        parent[base_b] = 29
        parent[base_b + 1] = Int16(base_b)
    parent[40] = 0
    for b in range(41, 48):
        parent[b] = Int16(b - 1)
    parent[48] = 0
    for b in range(49, 56):
        parent[b] = Int16(b - 1)
    parent[56] = 2
    for b in range(57, 64):
        parent[b] = Int16(b - 1)
    for b in range(1, N_BONES):
        is_leaf[Int(parent[b])] = 0

    for b in range(N_BONES):
        var p0x: Float32 = 0.0; var p0y: Float32 = 0.0; var p0z: Float32 = 0.0
        var p1x: Float32 = 0.1; var p1y: Float32 = 0.05; var p1z: Float32 = -0.05
        if b > 0:
            p0x = Float32(0.05) + Float32(b & 3) * Float32(0.02)
            p0y = Float32(0.15)
            p0z = Float32((b & 7) - 3) * Float32(0.01)
            p1x = Float32(0.06) + Float32(b & 3) * Float32(0.02)
            p1y = Float32(0.16)
            p1z = Float32((b & 7) - 3) * Float32(0.01) + Float32(0.02)

        var qx0 = Float32(0.05) * Float32((b % 5) - 2)
        var qy0 = Float32(0.07) * Float32((b % 7) - 3)
        var qz0 = Float32(0.03) * Float32((b % 3) - 1)
        var qw0 = Float32(1.0)
        var inv0 = Float32(1.0) / sqrt(qx0 * qx0 + qy0 * qy0 + qz0 * qz0 + qw0 * qw0)
        qx0 *= inv0; qy0 *= inv0; qz0 *= inv0; qw0 *= inv0

        var qx1 = Float32(0.08) * Float32(((b + 1) % 5) - 2)
        var qy1 = Float32(0.06) * Float32(((b + 2) % 7) - 3)
        var qz1 = Float32(-0.04) * Float32(((b + 1) % 3) - 1)
        var qw1 = Float32(0.95)
        var inv1 = Float32(1.0) / sqrt(qx1 * qx1 + qy1 * qy1 + qz1 * qz1 + qw1 * qw1)
        var sgn = Float32(-1.0) if (b & 1) != 0 else Float32(1.0)
        qx1 *= inv1 * sgn; qy1 *= inv1 * sgn; qz1 *= inv1 * sgn; qw1 *= inv1 * sgn

        var s1x = Float32(1.0) + Float32(b & 3) * Float32(0.01)
        var s1z = Float32(1.0) - Float32(b & 3) * Float32(0.005)
        _ = skeleton_set_bone(skel, b, parent[b], p0x, p0y, p0z, qx0, qy0, qz0, qw0, 1.0, 1.0, 1.0)
        _ = anim_clip_set_keyframe(clip, 0, b, p0x, p0y, p0z, qx0, qy0, qz0, qw0, 1.0, 1.0, 1.0)
        _ = anim_clip_set_keyframe(clip, 1, b, p1x, p1y, p1z, qx1, qy1, qz1, qw1, s1x, 1.0, s1z)

    for i in range(N_RIGS):
        var cx: Float32 = 0.0; var cy: Float32 = 0.0; var cz: Float32
        if (i % 5) < 3:
            cx = Float32(((i * 17) % 15) - 7)
            cy = Float32(((i * 13) % 9) - 4)
            cz = Float32(10.0) + Float32(i % 80)
        else:
            var mode = (i // 5) & 3
            if mode == 0:
                cz = -15.0
            elif mode == 1:
                cz = 120.0
            elif mode == 2:
                cx = -120.0; cz = 30.0
            else:
                cx = 120.0; cz = 30.0
        _ = anim_pool_set_rig(
            pool, i, Float32(i % 100) * Float32(0.01), 0,
            cx - Float32(1.0), cy - Float32(1.0), cz - Float32(1.0),
            cx + Float32(1.0), cy + Float32(1.0), cz + Float32(1.0),
        )

    var frustum = FrustumSIMD.from_planes(
        0.0, 0.0, 1.0, -1.0,
        0.0, 0.0, -1.0, 100.0,
        INV_SQRT2, 0.0, INV_SQRT2, 0.0,
        -INV_SQRT2, 0.0, INV_SQRT2, 0.0,
        0.0, INV_SQRT2, INV_SQRT2, 0.0,
        0.0, -INV_SQRT2, INV_SQRT2, 0.0,
    )

    var last_vis: UInt32 = 0
    var frame_sink: Float64 = 0.0
    var t0: UInt64 = 0
    for f in range(WARMUP + FRAMES):
        if f == WARMUP:
            t0 = h.now_ns()
        anim_advance_times_simd(pool, Float32(0.016))
        var vis = anim_cull_rigs_frustum_simd(pool, frustum)
        last_vis = anim_eval_host(pool, skel, clip)
        if vis != last_vis:
            last_vis = 0
        elif last_vis > 0:
            frame_sink += Float64(anim_palette_at(pool, Int(last_vis - 1) * N_BONES + 63).c3x)

    var avg = (h.now_ns() - t0) // UInt64(FRAMES)
    var chk: Float64 = 0.0
    for r in range(Int(last_vis)):
        var rbase = r * N_BONES
        for b in range(N_BONES):
            if is_leaf[b] != 0:
                var m = anim_palette_at(pool, rbase + b)
                chk += Float64(m.c0x) + Float64(m.c1y) + Float64(m.c2z) + Float64(m.c3x)

    anim_pool_destroy_host(pool, h)
    anim_clip_destroy_host(clip, h)
    skeleton_destroy_host(skel, h)
    if last_vis != 1200 or frame_sink == -1e30:
        return BenchResult.fail(-4, -Float64(last_vis), avg)
    return BenchResult.ok(avg, chk)


@export("mb_23_skeletal_hierarchy_skinning_2k_rigs")
def mb_23_skeletal_hierarchy_skinning_2k_rigs(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_23(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))


# =========================================================================
# Benchmark 24: ECS-to-GPU Scene Mirror (100k Renderables, Pure User ECS)
# =========================================================================
@always_inline
def _pack_dirty_xform_tiles(
    mut q: Query[Read[RenderTransform], Read[GpuRenderMeta], Changed[RenderTransform]],
    mut w: World,
    mut ring: List[DirtyXformPacket],
    ring_cap: Int,
) -> Int:
    var emitted = 0
    for tile in q.read_tiles(w):
        var ti = tile.index
        var rt = tile.slab.planar[RenderTransform]()
        var gm = tile.slab.planar[GpuRenderMeta]()
        var wx = rt.load_tile["x"](ti)
        var wy = rt.load_tile["y"](ti)
        var wz = rt.load_tile["z"](ti)
        var yw = rt.load_tile["yaw"](ti)
        var sx = rt.load_tile["sx"](ti)
        var sy = rt.load_tile["sy"](ti)
        var sz = rt.load_tile["sz"](ti)
        var gs = gm.load_tile["gpu_slot", DType.uint32](ti)
        var mid = gm.load_tile["mesh_id", DType.uint32](ti)
        var mat = gm.load_tile["mat_id", DType.uint32](ti)
        var ents = tile.entities()

        var sc = sincos_tile_fast(yw)
        var v_s = sc[0]
        var v_c = sc[1]
        var v_c0x = v_c * sx
        var v_c0z = -(v_s * sx)
        var v_c2x = v_s * sz
        var v_c2z = v_c * sz
        var v_rad = sqrt(sx * sx + sy * sy + sz * sz) * TileF32(0.5)

        for lane in range(tile.lanes):
            if emitted < ring_cap:
                ring[emitted] = DirtyXformPacket(
                    v_c0x[lane], 0.0, v_c0z[lane],
                    0.0, sy[lane], 0.0,
                    v_c2x[lane], 0.0, v_c2z[lane],
                    wx[lane], wy[lane], wz[lane],
                    wx[lane], wy[lane], wz[lane], v_rad[lane],
                    gs[lane], mid[lane], mat[lane],
                    UInt32(ents[lane].raw() & 0xFFFFFFFF),
                )
                emitted += 1
    return emitted


def _run_24(h: BenchHost) raises -> BenchResult:
    comptime N_PERSIST = 99900
    comptime N_CHURN = 100
    comptime MUT_BATCH = 2000
    comptime WARMUP = 5
    comptime FRAMES = 50
    comptime RING_CAP = 4096
    comptime assert size_of[DirtyXformPacket]() == 80

    var w = h.create_world(131072)
    var rt_in = List[RenderTransform](capacity=N_PERSIST)
    var gm_in = List[GpuRenderMeta](capacity=N_PERSIST)
    for i in range(N_PERSIST):
        rt_in.append(RenderTransform(
            Float32(i) * 0.01,
            Float32(i & 255) * 0.1,
            Float32(i >> 8) * 0.1,
            Float32(i & 1023) * 0.006,
            Float32(1.0) + Float32(i & 7) * 0.05,
            1.0,
            Float32(1.0) + Float32((i >> 3) & 7) * 0.05,
        ))
        gm_in.append(GpuRenderMeta(UInt32(i), UInt32(i & 15), UInt32(i & 63)))

    var persist = List[Entity](length=N_PERSIST, fill=Entity.INVALID)
    var spawned = w.spawn_batch_into[RenderTransform, GpuRenderMeta](Span(rt_in), Span(gm_in), Span(persist))
    if spawned != N_PERSIST:
        w^.destroy()
        return BenchResult.fail(-1)

    var sp_trans = w.spawner[RenderTransform, GpuRenderMeta, TransientTag]()
    var transient = List[Entity](length=N_CHURN, fill=Entity.INVALID)
    for j in range(N_CHURN):
        var idx = N_PERSIST + j
        transient[j] = sp_trans.spawn(
            w,
            RenderTransform(
                Float32(idx) * 0.01,
                Float32(idx & 255) * 0.1,
                Float32(idx >> 8) * 0.1,
                Float32(idx & 1023) * 0.006,
                Float32(1.0) + Float32(idx & 7) * 0.05,
                1.0,
                Float32(1.0) + Float32((idx >> 3) & 7) * 0.05,
            ),
            GpuRenderMeta(UInt32(idx), UInt32(idx & 15), UInt32(idx & 63)),
            TransientTag(),
        )

    var rt_cid = w.component_id[RenderTransform]()
    var q_dirty = w.query[Read[RenderTransform], Read[GpuRenderMeta], Changed[RenderTransform]]()
    var ring0 = List[DirtyXformPacket](length=RING_CAP, fill=DirtyXformPacket.zero())
    var ring1 = List[DirtyXformPacket](length=RING_CAP, fill=DirtyXformPacket.zero())
    # Consume initial spawn ticks non-destructively
    for _ in q_dirty.read_tiles(w):
        pass

    var count0 = 0
    var count1 = 0
    var total_emitted: UInt64 = 0
    var t0: UInt64 = 0

    for f in range(WARMUP + FRAMES):
        if f == WARMUP:
            t0 = h.now_ns()
        _ = w.advance_epoch()

        # 1. Mutate 2% persistent entities (2,000 rotating 8-aligned batch) via safe checked get/set
        var base = (f % 49) * MUT_BATCH
        for k in range(MUT_BATCH):
            var e = persist[base + k]
            var rt_opt = w.get(e, rt_cid)
            if rt_opt:
                var rt = rt_opt.value()
                _ = w.set(e, rt_cid, RenderTransform(
                    rt.x + Float32(0.05), rt.y - Float32(0.02), rt.z + Float32(0.03),
                    rt.yaw + Float32(0.015), rt.sx, rt.sy, rt.sz,
                ))

        # 2. Despawn 100 & respawn 100 transient renderables (auto-stamped at current epoch)
        for j in range(N_CHURN):
            _ = w.despawn(transient[j])
        for j in range(N_CHURN):
            var idx = N_PERSIST + j
            transient[j] = sp_trans.spawn(
                w,
                RenderTransform(
                    Float32(idx) * 0.01 + Float32(f + 1) * 0.1,
                    Float32(idx & 255) * 0.1,
                    Float32(idx >> 8) * 0.1,
                    Float32((idx + f) & 1023) * 0.006,
                    Float32(1.0) + Float32(idx & 7) * 0.05,
                    1.0,
                    Float32(1.0) + Float32((idx >> 3) & 7) * 0.05,
                ),
                GpuRenderMeta(UInt32(idx), UInt32(idx & 15), UInt32(idx & 63)),
                TransientTag(),
            )

        # 3. Extract/pack dirty & newly-spawned entities sequentially into UploadRing[f & 1]
        var emitted: Int
        if (f & 1) == 0:
            emitted = _pack_dirty_xform_tiles(q_dirty, w, ring0, RING_CAP)
            count0 = emitted
        else:
            emitted = _pack_dirty_xform_tiles(q_dirty, w, ring1, RING_CAP)
            count1 = emitted
        if f >= WARMUP:
            total_emitted += UInt64(emitted)

    var avg = (h.now_ns() - t0) // UInt64(FRAMES)
    var chk: Float64 = 0.0
    for i in range(count0):
        var p = ring0[i]
        chk += Float64(p.c0x) + Float64(p.c2z) + Float64(p.c3x)
    for i in range(count1):
        var p = ring1[i]
        chk += Float64(p.c0x) + Float64(p.c2z) + Float64(p.c3x)
    w^.destroy()

    if total_emitted != UInt64(FRAMES * 2100) or count0 != 2100 or count1 != 2100:
        return BenchResult.fail(-2, -Float64(total_emitted), avg)
    var pkts_per_frame = total_emitted // UInt64(FRAMES)
    return BenchResult.ok(avg, chk, pkts_per_frame * 80)


@export("mb_24_ecs_to_gpu_scene_mirror_100k")
def mb_24_ecs_to_gpu_scene_mirror_100k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    try:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, _run_24(BenchHost.from_raw(host_raw)))
    except _:
        return write_bench_out(out_ns_raw, out_chk_raw, out_bytes_raw, BenchResult.fail(-1))
