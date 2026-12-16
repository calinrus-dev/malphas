from std.math import sqrt
from std.sys import size_of
from ecs.types import AllocPagesFn, DispatchJobsFn, FreePagesFn
from math.vec import TILE_WIDTH, TileF32
from math.xform import FrustumSIMD, Mat3x4
from ecs.registry import (
    STORAGE_SPARSE_SET,
    STORAGE_TABLE_COLD,
    STORAGE_TABLE_PLANAR_SOA,
    CompMask256,
)
from ecs.sparse_rel import REL_FLAG_ON_DELETE_REMOVE, WILDCARD_TARGET
from ecs.slab import (
    COMP_TRANSFORM,
    COMP_VELOCITY,
    COMP_WORLD,
    COMP_RENDER,
    COMP_HIERARCHY,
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
    COL_SCALE_X,
    COL_SCALE_Y,
    COL_SCALE_Z,
    COL_YAW,
    COL_PACKED_META,
    COL_GPU_SLOT,
    COL_DATA_0,
    DIRTY_CH_XFORM,
    DIRTY_CH_KINEMATICS,
    DIRTY_CH_RENDER,
    tag_bit,
    slab_header,
    slab_col_f32,
    slab_col_u32,
    slab_mark_row_epoch,
    slab_mark_all_epochs,
    pop_next_dirty_tile,
    pack_render_meta,
)
from ecs.spatial import (
    SpatialGrid,
    spatial_init,
    spatial_destroy,
    spatial_insert_batch,
    spatial_update_slot,
    spatial_query_aabb_simd,
)
from ecs.anim import (
    SkeletonAsset,
    AnimClipAsset,
    AnimRigPool,
    skeleton_init,
    skeleton_destroy,
    skeleton_set_bone,
    anim_clip_init,
    anim_clip_destroy,
    anim_clip_set_keyframe,
    anim_pool_init,
    anim_pool_destroy,
    anim_pool_set_rig,
    anim_pool_palettes,
    anim_advance_times_simd,
    anim_cull_rigs_frustum_simd,
    anim_evaluate_visible_rigs_simd,
)
from renderer.planner import (
    DirtyXformPacket,
    rhi_pack_dirty_xform_packets,
)
from ecs.archetype import (
    INVALID_ENTITY,
    CMD_ADD_COMP,
    CMD_REMOVE_COMP,
    QueryCache,
    entity_index,
)
from ecs.query import (
    query_refresh_cache,
    query_changed_since_epoch,
    query_frag_data_scale,
    query_heavy_transform_simd,
    query_integrate_pos_vel_simd,
    system_integrate_velocity_parallel,
)
from ecs.world import (
    EcsWorld,
    Cold,
    PlanarSchema,
    ecs_add_relation,
    ecs_advance_epoch,
    ecs_arch_cold_view,
    ecs_arch_planar_view,
    ecs_cmd_flush,
    ecs_cmd_push,
    ecs_despawn,
    ecs_get_local_x_fast,
    ecs_get_pos_checked,
    ecs_get_sparse_component,
    ecs_has_relation,
    ecs_is_alive,
    ecs_make_query_cache,
    ecs_make_query_cache_256,
    ecs_propagate_waves,
    ecs_query_relation_targets,
    ecs_register_component,
    ecs_register_relation,
    ecs_register_typed,
    ecs_remove_sparse_component,
    ecs_reparent,
    ecs_set_cold,
    ecs_set_local_pos,
    ecs_set_sparse_component,
    ecs_set_typed,
    ecs_spawn_archetype,
    ecs_spawn_batch_dynamic_256,
    ecs_spawn_batch_from_buffers,
    ecs_spawn_batch_pos_vel,
    ecs_spawn_dynamic_archetype,
    ecs_transition_component,
    ecs_world_destroy,
    ecs_world_init,
    ecs_world_snapshot_load,
    ecs_world_snapshot_save,
    MAX_SLAB_SCRATCH,
)


@fieldwise_init
struct BenchHost(TrivialRegisterPassable):
    var alloc_fn: AllocPagesFn
    var free_fn: FreePagesFn
    var dispatch_fn: DispatchJobsFn
    var clock_ns_fn: def() thin abi("C") -> UInt64


def _median_u64(arr: Pointer[UInt64, MutUntrackedOrigin], n: Int) -> UInt64:
    for i in range(1, n):
        var key = arr[unsafe_offset=i]
        var j = i - 1
        while j >= 0 and arr[unsafe_offset=j] > key:
            arr[unsafe_offset=j + 1] = arr[unsafe_offset=j]
            j -= 1
        arr[unsafe_offset=j + 1] = key
    return arr[unsafe_offset=n // 2]


@always_inline
def _write_out(
    out_ns_raw: UInt64,
    out_chk_raw: UInt64,
    out_bytes_raw: UInt64,
    ns: UInt64,
    chk: Float64,
    extra_bytes: UInt64 = 0,
):
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_ns_raw))[] = ns
    Pointer[Float64, MutUntrackedOrigin](unsafe_from_address=Int(out_chk_raw))[] = chk
    if out_bytes_raw != 0:
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_bytes_raw))[] = extra_bytes


def _sum_query_col_f32(
    mut qc: QueryCache,
    w: EcsWorld,
    col_id: Int,
    mut out_count: Int,
) -> Float64:
    query_refresh_cache(qc, w.archetypes(), Int(w.archetype_count), w.archetype_generation)
    var matches = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc.matches_ptr))
    var acc: Float64 = 0.0
    var cnt = 0
    for m in range(Int(qc.match_count)):
        var cur = w.archetypes()[unsafe_offset=Int(matches[unsafe_offset=m])].head_slab_ptr
        while cur != 0:
            var hdr = slab_header(cur)[]
            var n_ent = Int(hdr.entity_count)
            if n_ent > 0:
                var col = slab_col_f32(cur, col_id)
                for r in range(n_ent):
                    acc += Float64(col[unsafe_offset=r])
                cnt += n_ent
            cur = hdr.next_slab_ptr
    out_count = cnt
    return acc


@export("mb_01_simple_insert_10k")
def mb_01_simple_insert_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var s_mem = h.alloc_fn(15 * 8, 64).value()
    var samples = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(s_mem))
    var sink: UInt64 = 0
    var chk: Float64 = 0.0
    var mask = COMP_TRANSFORM | COMP_VELOCITY
    for it in range(15):
        var w = EcsWorld.empty()
        _ = ecs_world_init(w, h.alloc_fn, 0, 16384, h.free_fn)
        var t0 = h.clock_ns_fn()
        for i in range(10000):
            var fi = Float32(i)
            sink += ecs_spawn_archetype(
                w, h.alloc_fn, h.free_fn, mask, 0, INVALID_ENTITY,
                fi * 0.01, fi * 0.02, fi * 0.03, 1.0, -0.5, 0.25,
            )
        samples[unsafe_offset=it] = h.clock_ns_fn() - t0
        if it == 14:
            var qc = ecs_make_query_cache(w, 0, COMP_TRANSFORM)
            var cnt = 0
            chk = _sum_query_col_f32(qc, w, COL_LOCAL_X, cnt)
            if sink == 0 or cnt != 10000:
                chk = -1.0
        ecs_world_destroy(w, h.free_fn)
    var med = _median_u64(samples, 15)
    h.free_fn(s_mem, 15 * 8)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, med, chk)
    return 0


@export("mb_02_batch_insert_10k")
def mb_02_batch_insert_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    """Ingests real external AoS Pos[10000] + Vel[10000] RAM buffers (240 KB)."""
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var pos_mem = h.alloc_fn(10000 * 12, 64).value()
    var vel_mem = h.alloc_fn(10000 * 12, 64).value()
    var ent_mem = h.alloc_fn(10000 * 8, 64).value()
    var s_mem = h.alloc_fn(21 * 8, 64).value()
    var pos_in = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pos_mem))
    var vel_in = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(vel_mem))
    var out_ents = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ent_mem))
    var samples = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(s_mem))
    for i in range(10000):
        var fi = Float32(i)
        pos_in[unsafe_offset=i * 3] = fi * 0.01
        pos_in[unsafe_offset=i * 3 + 1] = fi * 0.02
        pos_in[unsafe_offset=i * 3 + 2] = fi * 0.03
        vel_in[unsafe_offset=i * 3] = 1.0
        vel_in[unsafe_offset=i * 3 + 1] = -0.5
        vel_in[unsafe_offset=i * 3 + 2] = 0.25

    var mask = COMP_TRANSFORM | COMP_VELOCITY
    var chk: Float64 = 0.0
    for it in range(21):
        var w = EcsWorld.empty()
        _ = ecs_world_init(w, h.alloc_fn, 0, 16384, h.free_fn)
        var t0 = h.clock_ns_fn()
        _ = ecs_spawn_batch_from_buffers(
            w, h.alloc_fn, h.free_fn, 10000, mask,
            UInt64(Int(pos_mem)), UInt64(Int(vel_mem)), UInt64(Int(ent_mem)),
        )
        samples[unsafe_offset=it] = h.clock_ns_fn() - t0
        if it == 20:
            for i in range(10000):
                chk += Float64(ecs_get_local_x_fast(w, out_ents[unsafe_offset=i]))
        ecs_world_destroy(w, h.free_fn)

    var med = _median_u64(samples, 21)
    h.free_fn(pos_mem, 10000 * 12)
    h.free_fn(vel_mem, 10000 * 12)
    h.free_fn(ent_mem, 10000 * 8)
    h.free_fn(s_mem, 21 * 8)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, med, chk)
    return 0


@export("mb_03_simple_iter_10k")
def mb_03_simple_iter_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 16384, h.free_fn)
    var first_id: UInt64 = 0
    _ = ecs_spawn_batch_pos_vel(w, h.alloc_fn, h.free_fn, 10000, COMP_TRANSFORM | COMP_VELOCITY, 1.0, -0.5, 0.25, first_id)
    var qc = ecs_make_query_cache(w, 0, COMP_TRANSFORM | COMP_VELOCITY)
    for _ in range(50):
        query_integrate_pos_vel_simd(qc, w.archetypes(), Int(w.archetype_count), w.archetype_generation, 0.016, w.change_epoch)
    comptime ITERS = 2000
    var t0 = h.clock_ns_fn()
    for _ in range(ITERS):
        query_integrate_pos_vel_simd(qc, w.archetypes(), Int(w.archetype_count), w.archetype_generation, 0.016, w.change_epoch)
    var avg = (h.clock_ns_fn() - t0) // UInt64(ITERS)
    var cnt = 0
    var chk = _sum_query_col_f32(qc, w, COL_LOCAL_X, cnt)
    ecs_world_destroy(w, h.free_fn)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, chk)
    return 0


@export("mb_04_frag_iter_26x64")
def mb_04_frag_iter_26x64(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 4096, h.free_fn)
    for t in range(26):
        var mask = COMP_DATA | tag_bit(t)
        for i in range(64):
            _ = ecs_spawn_archetype(
                w, h.alloc_fn, h.free_fn, mask, 0, INVALID_ENTITY,
                0, 0, 0, 0, 0, 0, 1, 1, 1, 0, 1, 1.0 + Float32(i) * 0.01,
            )
    var qc = ecs_make_query_cache(w, 0, COMP_DATA)
    for _ in range(50):
        _ = query_frag_data_scale[False](qc, w.archetypes(), Int(w.archetype_count), w.archetype_generation, 1.0001, w.change_epoch)
    comptime ITERS = 5000
    var t0 = h.clock_ns_fn()
    for _ in range(ITERS):
        _ = query_frag_data_scale[False](qc, w.archetypes(), Int(w.archetype_count), w.archetype_generation, 1.0001, w.change_epoch)
    var avg = (h.clock_ns_fn() - t0) // UInt64(ITERS)
    var cnt = 0
    var chk = _sum_query_col_f32(qc, w, COL_DATA_0, cnt)
    ecs_world_destroy(w, h.free_fn)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, chk)
    return 0


@export("mb_05_heavy_math_10k")
def mb_05_heavy_math_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 16384, h.free_fn)
    var first_id: UInt64 = 0
    _ = ecs_spawn_batch_pos_vel(w, h.alloc_fn, h.free_fn, 10000, COMP_TRANSFORM | COMP_VELOCITY | COMP_WORLD, 1.0, -0.5, 0.25, first_id)
    var qc = ecs_make_query_cache(w, 0, COMP_TRANSFORM | COMP_VELOCITY | COMP_WORLD)
    for _ in range(20):
        _ = query_heavy_transform_simd(qc, w.archetypes(), Int(w.archetype_count), w.archetype_generation, 0.016, w.change_epoch)
    comptime ITERS = 500
    var t0 = h.clock_ns_fn()
    for _ in range(ITERS):
        _ = query_heavy_transform_simd(qc, w.archetypes(), Int(w.archetype_count), w.archetype_generation, 0.016, w.change_epoch)
    var avg = (h.clock_ns_fn() - t0) // UInt64(ITERS)
    var cnt = 0
    var chk = _sum_query_col_f32(qc, w, COL_WORLD_X, cnt)
    ecs_world_destroy(w, h.free_fn)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, chk)
    return 0


def _run_sparse_changed_bench(
    h: BenchHost,
    uniform_scatter: Bool,
    out_ns_raw: UInt64,
    out_chk_raw: UInt64,
    out_bytes_raw: UInt64,
) -> Int32:
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 16384, h.free_fn)
    var pos_mem = h.alloc_fn(10000 * 12, 64).value()
    var ent_mem = h.alloc_fn(10000 * 8, 64).value()
    var pos_in = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pos_mem))
    var ents = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ent_mem))
    for i in range(10000):
        var fi = Float32(i)
        pos_in[unsafe_offset=i * 3] = fi * 0.01
        pos_in[unsafe_offset=i * 3 + 1] = fi * 0.02
        pos_in[unsafe_offset=i * 3 + 2] = fi * 0.03
    _ = ecs_spawn_batch_from_buffers(
        w, h.alloc_fn, h.free_fn, 10000, COMP_TRANSFORM | COMP_WORLD,
        UInt64(Int(pos_mem)), 0, UInt64(Int(ent_mem)),
    )

    var qc1 = ecs_make_query_cache(w, 0, COMP_TRANSFORM | COMP_WORLD)
    var qc2 = ecs_make_query_cache(w, 1, COMP_TRANSFORM | COMP_WORLD)
    var ep1: UInt32 = 0
    var ep2: UInt32 = 0
    # Initial full sync so all 10,000 entities start with WorldPos == Pos
    _ = query_changed_since_epoch(qc1, w.archetypes(), Int(w.archetype_count), w.archetype_generation, ep1, w.change_epoch)
    _ = query_changed_since_epoch(qc2, w.archetypes(), Int(w.archetype_count), w.archetype_generation, ep2, w.change_epoch)

    comptime ITERS = 1000
    var total_ns: UInt64 = 0
    var r1_acc: Float64 = 0.0
    var r2_acc: Float64 = 0.0
    for k in range(ITERS):
        _ = ecs_advance_epoch(w)
        var val = Float32(k + 1) * 0.01
        if not uniform_scatter:
            for i in range(100):
                ecs_set_local_pos(w, ents[unsafe_offset=i], val, 1.0, 2.0)
        else:
            var idx = 0
            while idx < 10000:
                ecs_set_local_pos(w, ents[unsafe_offset=idx], val, 1.0, 2.0)
                idx += 100
        var t0 = h.clock_ns_fn()
        r1_acc += query_changed_since_epoch(qc1, w.archetypes(), Int(w.archetype_count), w.archetype_generation, ep1, w.change_epoch)
        r2_acc += query_changed_since_epoch(qc2, w.archetypes(), Int(w.archetype_count), w.archetype_generation, ep2, w.change_epoch)
        total_ns += h.clock_ns_fn() - t0

    var diff = r1_acc - r2_acc
    if diff < 0.0:
        diff = -diff
    var mag = r1_acc if r1_acc >= 0.0 else -r1_acc
    if r1_acc <= 0.0 or diff > 1e-3 + 1e-5 * mag:
        h.free_fn(pos_mem, 10000 * 12)
        h.free_fn(ent_mem, 10000 * 8)
        ecs_world_destroy(w, h.free_fn)
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, total_ns // UInt64(ITERS), -999999.0)
        return -1

    var cnt = 0
    var chk = _sum_query_col_f32(qc1, w, COL_WORLD_X, cnt)
    h.free_fn(pos_mem, 10000 * 12)
    h.free_fn(ent_mem, 10000 * 8)
    ecs_world_destroy(w, h.free_fn)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, total_ns // UInt64(ITERS), chk)
    return 0


@export("mb_06_sparse_changed_2rdrs")
def mb_06_sparse_changed_2rdrs(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    return _run_sparse_changed_bench(h, False, out_ns_raw, out_chk_raw, out_bytes_raw)


@export("mb_07_hierarchy_4lvl_10k")
def mb_07_hierarchy_4lvl_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 16384, h.free_fn)
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY
    var d0_mem = h.alloc_fn(125 * 8, 64).value()
    var d1_mem = h.alloc_fn(625 * 8, 64).value()
    var d2_mem = h.alloc_fn(3125 * 8, 64).value()
    var all_mem = h.alloc_fn(10000 * 8, 64).value()
    var d0 = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(d0_mem))
    var d1 = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(d1_mem))
    var d2 = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(d2_mem))
    var all = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(all_mem))
    var n_all = 0

    for i in range(125):
        var e = ecs_spawn_archetype(w, h.alloc_fn, h.free_fn, mask, 0, INVALID_ENTITY, 1.0, 0.5, -0.25)
        d0[unsafe_offset=i] = e
        all[unsafe_offset=n_all] = e
        n_all += 1
    var idx1 = 0
    for i in range(125):
        for c in range(5):
            var e = ecs_spawn_archetype(w, h.alloc_fn, h.free_fn, mask, 0, d0[unsafe_offset=i], 0.2 * Float32(c), 0.1, 0.3)
            d1[unsafe_offset=idx1] = e
            all[unsafe_offset=n_all] = e
            idx1 += 1
            n_all += 1
    var idx2 = 0
    for i in range(625):
        for c in range(5):
            var e = ecs_spawn_archetype(w, h.alloc_fn, h.free_fn, mask, 0, d1[unsafe_offset=i], 0.1 * Float32(c), 0.2, -0.1)
            d2[unsafe_offset=idx2] = e
            all[unsafe_offset=n_all] = e
            idx2 += 1
            n_all += 1
    var c3 = 0
    for i in range(3125):
        if c3 >= 6125:
            break
        for _ in range(2):
            if c3 >= 6125:
                break
            var e = ecs_spawn_archetype(w, h.alloc_fn, h.free_fn, mask, 0, d2[unsafe_offset=i], 0.05, 0.05, 0.05)
            all[unsafe_offset=n_all] = e
            c3 += 1
            n_all += 1

    for _ in range(10):
        _ = ecs_propagate_waves(w, True)
    comptime ITERS = 200
    var t0 = h.clock_ns_fn()
    for _ in range(ITERS):
        _ = ecs_propagate_waves(w, True)
    var avg = (h.clock_ns_fn() - t0) // UInt64(ITERS)

    var chk: Float64 = 0.0
    for i in range(n_all):
        var rec = w.entities()[unsafe_offset=Int(entity_index(all[unsafe_offset=i]))]
        chk += Float64(slab_col_f32(rec.slab_ptr, COL_WORLD_X)[unsafe_offset=Int(rec.row_in_slab)])

    h.free_fn(d0_mem, 125 * 8)
    h.free_fn(d1_mem, 625 * 8)
    h.free_fn(d2_mem, 3125 * 8)
    h.free_fn(all_mem, 10000 * 8)
    ecs_world_destroy(w, h.free_fn)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, chk)
    return 0


@export("mb_08_add_remove_10k")
def mb_08_add_remove_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 16384, h.free_fn)
    var pos_mem = h.alloc_fn(10000 * 12, 64).value()
    var ent_mem = h.alloc_fn(10000 * 8, 64).value()
    var s_mem = h.alloc_fn(21 * 8, 64).value()
    var pos_in = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pos_mem))
    var ents = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ent_mem))
    var samples = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(s_mem))
    for i in range(10000):
        pos_in[unsafe_offset=i * 3] = Float32(i) * 0.01
        pos_in[unsafe_offset=i * 3 + 1] = 0.0
        pos_in[unsafe_offset=i * 3 + 2] = 0.0
    _ = ecs_spawn_batch_from_buffers(w, h.alloc_fn, h.free_fn, 10000, COMP_TRANSFORM, UInt64(Int(pos_mem)), 0, UInt64(Int(ent_mem)))

    for _ in range(5):
        for i in range(10000):
            _ = ecs_transition_component(w, h.alloc_fn, h.free_fn, ents[unsafe_offset=i], COMP_VELOCITY, 0)
        for i in range(10000):
            _ = ecs_transition_component(w, h.alloc_fn, h.free_fn, ents[unsafe_offset=i], COMP_VELOCITY, 1)
    for it in range(21):
        var t0 = h.clock_ns_fn()
        for i in range(10000):
            _ = ecs_transition_component(w, h.alloc_fn, h.free_fn, ents[unsafe_offset=i], COMP_VELOCITY, 0)
        for i in range(10000):
            _ = ecs_transition_component(w, h.alloc_fn, h.free_fn, ents[unsafe_offset=i], COMP_VELOCITY, 1)
        samples[unsafe_offset=it] = h.clock_ns_fn() - t0

    var chk: Float64 = 0.0
    for i in range(10000):
        chk += Float64(ecs_get_local_x_fast(w, ents[unsafe_offset=i]))
    var med = _median_u64(samples, 21)
    h.free_fn(pos_mem, 10000 * 12)
    h.free_fn(ent_mem, 10000 * 8)
    h.free_fn(s_mem, 21 * 8)
    ecs_world_destroy(w, h.free_fn)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, med, chk)
    return 0


@export("mb_09_random_lookup_10k")
def mb_09_random_lookup_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 16384, h.free_fn)
    var pos_mem = h.alloc_fn(10000 * 12, 64).value()
    var ent_mem = h.alloc_fn(10000 * 8, 64).value()
    var ord_mem = h.alloc_fn(10000 * 4, 64).value()
    var pos_in = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pos_mem))
    var ents = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ent_mem))
    var ord = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(ord_mem))
    var rng: UInt32 = 0x12345678
    for i in range(10000):
        pos_in[unsafe_offset=i * 3] = Float32(i) * 0.01
        pos_in[unsafe_offset=i * 3 + 1] = 1.0
        pos_in[unsafe_offset=i * 3 + 2] = 2.0
        rng ^= rng << 13
        rng ^= rng >> 17
        rng ^= rng << 5
        ord[unsafe_offset=i] = rng % 10000
    _ = ecs_spawn_batch_from_buffers(w, h.alloc_fn, h.free_fn, 10000, COMP_TRANSFORM, UInt64(Int(pos_mem)), 0, UInt64(Int(ent_mem)))

    var x: Float32 = 0.0
    var y: Float32 = 0.0
    var z: Float32 = 0.0
    for _ in range(20):
        for i in range(10000):
            _ = ecs_get_pos_checked(w, ents[unsafe_offset=Int(ord[unsafe_offset=i])], x, y, z)
    comptime ITERS = 500
    var acc: Float64 = 0.0
    var t0 = h.clock_ns_fn()
    for _ in range(ITERS):
        for i in range(10000):
            if ecs_get_pos_checked(w, ents[unsafe_offset=Int(ord[unsafe_offset=i])], x, y, z):
                acc += Float64(x + y + z)
    var avg = (h.clock_ns_fn() - t0) // UInt64(ITERS)
    h.free_fn(pos_mem, 10000 * 12)
    h.free_fn(ent_mem, 10000 * 8)
    h.free_fn(ord_mem, 10000 * 4)
    ecs_world_destroy(w, h.free_fn)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, acc)
    return 0


def _run_parallel_bench(
    h: BenchHost,
    n_entities: Int,
    world_cap: Int,
    warmup: Int,
    iters: Int,
    out_ns_raw: UInt64,
    out_chk_raw: UInt64,
    out_bytes_raw: UInt64,
) -> Int32:
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, world_cap, h.free_fn)
    var first_id: UInt64 = 0
    _ = ecs_spawn_batch_pos_vel(
        w, h.alloc_fn, h.free_fn, n_entities, COMP_TRANSFORM | COMP_VELOCITY,
        1.0, -0.5, 0.25, first_id,
    )
    for _ in range(warmup):
        _ = system_integrate_velocity_parallel[False](
            w.archetypes(), Int(w.archetype_count), w.job_ctx(), w.slab_scratch(),
            MAX_SLAB_SCRATCH, 0.016, 0.0, 1, w.change_epoch, h.dispatch_fn, True,
        )
    var t0 = h.clock_ns_fn()
    for _ in range(iters):
        _ = system_integrate_velocity_parallel[False](
            w.archetypes(), Int(w.archetype_count), w.job_ctx(), w.slab_scratch(),
            MAX_SLAB_SCRATCH, 0.016, 0.0, 1, w.change_epoch, h.dispatch_fn, True,
        )
    var avg = (h.clock_ns_fn() - t0) // UInt64(iters)
    var qc = ecs_make_query_cache(w, 0, COMP_TRANSFORM | COMP_VELOCITY)
    var cnt = 0
    var chk = _sum_query_col_f32(qc, w, COL_LOCAL_X, cnt)
    ecs_world_destroy(w, h.free_fn)
    if cnt != n_entities:
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, -1.0)
        return -1
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, chk)
    return 0


@export("mb_10_parallel_iter_64k")
def mb_10_parallel_iter_64k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    return _run_parallel_bench(h, 65536, 70000, 20, 400, out_ns_raw, out_chk_raw, out_bytes_raw)


# =========================================================================
# Benchmark 11: Heterogeneous Dynamic Structs (4B / 12B / 32B / 64B) via
# True Per-Field SoA (STORAGE_TABLE_PLANAR_SOA + PlanarView[T])
# =========================================================================
@fieldwise_init
struct BenchBlob4(Copyable, Movable, TrivialRegisterPassable):
    var a: Float32


@fieldwise_init
struct BenchBlob12(Copyable, Movable, TrivialRegisterPassable):
    var v0: Float32
    var v1: Float32
    var v2: Float32


@fieldwise_init
struct BenchBlob32(Copyable, Movable, TrivialRegisterPassable):
    var v0: Float32
    var v1: Float32
    var v2: Float32
    var v3: Float32
    var v4: Float32
    var v5: Float32
    var v6: Float32
    var v7: Float32


@fieldwise_init
struct BenchBlob64(Copyable, Movable, TrivialRegisterPassable):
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


@always_inline
def _bench11_planar_add_step[accumulate: Bool](
    mut qc: QueryCache,
    w: EcsWorld,
    c4: Int,
    c64: Int,
) -> Float64:
    """
    True Per-Field SoA SIMD sweep across heterogeneous 4B/12B/32B/64B archetypes:
    reads ONLY leaf 0 (v0) of BenchBlob64 via 64B-aligned PlanarView[T] (eliminating 16x AoS overfetch).
    """
    query_refresh_cache(qc, w.archetypes(), Int(w.archetype_count), w.archetype_generation)
    var matches = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc.matches_ptr))
    var acc: Float64 = 0.0
    var ep = w.change_epoch
    for m in range(Int(qc.match_count)):
        var arch = w.archetypes()[unsafe_offset=Int(matches[unsafe_offset=m])]
        var s_ptrs = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
        for s in range(Int(arch.slab_count)):
            var s_addr = s_ptrs[unsafe_offset=s]
            var n_ent = Int(slab_header(s_addr)[].entity_count)
            if n_ent <= 0:
                continue
            var pv4 = ecs_arch_planar_view[BenchBlob4](arch, s_addr, c4)
            var pv64 = ecs_arch_planar_view[BenchBlob64](arch, s_addr, c64)
            var a_col = pv4.col_f32(0)
            var b_col = pv64.col_f32(0)
            var full_t = n_ent >> 3
            comptime if accumulate:
                var acc0 = SIMD[DType.float64, TILE_WIDTH](0.0)
                var acc1 = SIMD[DType.float64, TILE_WIDTH](0.0)
                var t = 0
                while t + 2 <= full_t:
                    var o0 = t * TILE_WIDTH
                    var o1 = o0 + TILE_WIDTH
                    var n0 = a_col.unsafe_load[width=TILE_WIDTH](o0) + b_col.unsafe_load[width=TILE_WIDTH](o0)
                    var n1 = a_col.unsafe_load[width=TILE_WIDTH](o1) + b_col.unsafe_load[width=TILE_WIDTH](o1)
                    a_col.unsafe_store(o0, n0)
                    a_col.unsafe_store(o1, n1)
                    acc0 += n0.cast[DType.float64]()
                    acc1 += n1.cast[DType.float64]()
                    t += 2
                while t < full_t:
                    var o = t * TILE_WIDTH
                    var nv = a_col.unsafe_load[width=TILE_WIDTH](o) + b_col.unsafe_load[width=TILE_WIDTH](o)
                    a_col.unsafe_store(o, nv)
                    acc0 += nv.cast[DType.float64]()
                    t += 1
                acc += (acc0 + acc1).reduce_add()
                var r = full_t * TILE_WIDTH
                while r < n_ent:
                    var nv = a_col[unsafe_offset=r] + b_col[unsafe_offset=r]
                    a_col[unsafe_offset=r] = nv
                    acc += Float64(nv)
                    r += 1
            else:
                var t = 0
                while t + 4 <= full_t:
                    var o0 = t * TILE_WIDTH
                    var o1 = o0 + TILE_WIDTH
                    var o2 = o0 + 2 * TILE_WIDTH
                    var o3 = o0 + 3 * TILE_WIDTH
                    a_col.unsafe_store(o0, a_col.unsafe_load[width=TILE_WIDTH](o0) + b_col.unsafe_load[width=TILE_WIDTH](o0))
                    a_col.unsafe_store(o1, a_col.unsafe_load[width=TILE_WIDTH](o1) + b_col.unsafe_load[width=TILE_WIDTH](o1))
                    a_col.unsafe_store(o2, a_col.unsafe_load[width=TILE_WIDTH](o2) + b_col.unsafe_load[width=TILE_WIDTH](o2))
                    a_col.unsafe_store(o3, a_col.unsafe_load[width=TILE_WIDTH](o3) + b_col.unsafe_load[width=TILE_WIDTH](o3))
                    t += 4
                while t < full_t:
                    var o = t * TILE_WIDTH
                    a_col.unsafe_store(o, a_col.unsafe_load[width=TILE_WIDTH](o) + b_col.unsafe_load[width=TILE_WIDTH](o))
                    t += 1
                var r = full_t * TILE_WIDTH
                while r < n_ent:
                    a_col[unsafe_offset=r] += b_col[unsafe_offset=r]
                    r += 1
            slab_mark_all_epochs(s_addr, n_ent, ep)
    return acc


@export("mb_11_dynamic_blobs_10k")
def mb_11_dynamic_blobs_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    comptime assert size_of[BenchBlob4]() == 4 and PlanarSchema[BenchBlob4].IS_PLANAR_ELIGIBLE
    comptime assert size_of[BenchBlob12]() == 12 and PlanarSchema[BenchBlob12].IS_PLANAR_ELIGIBLE
    comptime assert size_of[BenchBlob32]() == 32 and PlanarSchema[BenchBlob32].IS_PLANAR_ELIGIBLE
    comptime assert size_of[BenchBlob64]() == 64 and PlanarSchema[BenchBlob64].IS_PLANAR_ELIGIBLE

    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 16384, h.free_fn)
    var c4 = ecs_register_typed[BenchBlob4](w, h.alloc_fn, h.free_fn)
    var c12 = ecs_register_typed[BenchBlob12](w, h.alloc_fn, h.free_fn)
    var c32 = ecs_register_typed[BenchBlob32](w, h.alloc_fn, h.free_fn)
    var c64 = ecs_register_typed[BenchBlob64](w, h.alloc_fn, h.free_fn)
    if (
        w.comp_descs()[unsafe_offset=c4].storage_kind != STORAGE_TABLE_PLANAR_SOA
        or w.comp_descs()[unsafe_offset=c12].storage_kind != STORAGE_TABLE_PLANAR_SOA
        or w.comp_descs()[unsafe_offset=c32].storage_kind != STORAGE_TABLE_PLANAR_SOA
        or w.comp_descs()[unsafe_offset=c64].storage_kind != STORAGE_TABLE_PLANAR_SOA
    ):
        ecs_world_destroy(w, h.free_fn)
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, 0, -1.0)
        return -1

    var b4 = UInt64(1) << UInt64(c4 - 64)
    var b12 = UInt64(1) << UInt64(c12 - 64)
    var b32 = UInt64(1) << UInt64(c32 - 64)
    var b64 = UInt64(1) << UInt64(c64 - 64)

    var v12 = BenchBlob12(1.0, 2.0, 3.0)
    var v32 = BenchBlob32(4.0, 4.0, 4.0, 4.0, 4.0, 4.0, 4.0, 4.0)
    var v64 = BenchBlob64(0.5, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)

    for i in range(10000):
        var mhi = b4 | b64
        var has12 = (i & 1) == 0
        var has32 = (i & 2) == 0
        if has12:
            mhi |= b12
        if has32:
            mhi |= b32
        var e = ecs_spawn_dynamic_archetype(w, h.alloc_fn, h.free_fn, 0, mhi)
        _ = ecs_set_typed[BenchBlob4](w, h.alloc_fn, h.free_fn, e, c4, BenchBlob4(1.0 + Float32(i) * 0.001))
        _ = ecs_set_typed[BenchBlob64](w, h.alloc_fn, h.free_fn, e, c64, v64)
        if has12:
            _ = ecs_set_typed[BenchBlob12](w, h.alloc_fn, h.free_fn, e, c12, v12)
        if has32:
            _ = ecs_set_typed[BenchBlob32](w, h.alloc_fn, h.free_fn, e, c32, v32)

    var qc = ecs_make_query_cache(w, 0, 0, 0, b4 | b64, 0)
    for _ in range(20):
        _ = _bench11_planar_add_step[False](qc, w, c4, c64)
    comptime ITERS = 500
    var t0 = h.clock_ns_fn()
    for _ in range(ITERS):
        _ = _bench11_planar_add_step[False](qc, w, c4, c64)
    var avg = (h.clock_ns_fn() - t0) // UInt64(ITERS)
    var chk: Float64 = 0.0
    var m11 = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc.matches_ptr))
    for mi in range(Int(qc.match_count)):
        var arch = w.archetypes()[unsafe_offset=Int(m11[unsafe_offset=mi])]
        var s_ptrs = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
        for si in range(Int(arch.slab_count)):
            var s_addr = s_ptrs[unsafe_offset=si]
            var n_ent = Int(slab_header(s_addr)[].entity_count)
            if n_ent > 0:
                var a_col = ecs_arch_planar_view[BenchBlob4](arch, s_addr, c4).col_f32(0)
                for r in range(n_ent):
                    chk += Float64(a_col[unsafe_offset=r])
    ecs_world_destroy(w, h.free_fn)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, chk)
    return 0


@export("mb_12_sparse_dontfrag_10k")
def mb_12_sparse_dontfrag_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 16384, h.free_fn)
    var sp_cid = ecs_register_component(w, h.alloc_fn, 0x201, 16, 8, STORAGE_SPARSE_SET)
    var ent_mem = h.alloc_fn(10000 * 8, 64).value()
    var ents = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ent_mem))
    var pay_mem = h.alloc_fn(64, 64).value()
    var pay = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(pay_mem))
    var s_mem = h.alloc_fn(21 * 8, 64).value()
    var samples = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(s_mem))
    _ = ecs_spawn_batch_from_buffers(w, h.alloc_fn, h.free_fn, 10000, COMP_TRANSFORM | COMP_VELOCITY | COMP_WORLD, 0, 0, UInt64(Int(ent_mem)))

    for _ in range(5):
        for i in range(10000):
            pay[unsafe_offset=0] = UInt64(i)
            pay[unsafe_offset=1] = 7
            _ = ecs_set_sparse_component(w, h.alloc_fn, h.free_fn, ents[unsafe_offset=i], sp_cid, UInt64(Int(pay_mem)))
        for i in range(10000):
            _ = ecs_remove_sparse_component(w, ents[unsafe_offset=i], sp_cid)

    var chk: UInt64 = 0
    for k in range(21):
        var t0 = h.clock_ns_fn()
        for i in range(10000):
            pay[unsafe_offset=0] = UInt64(i)
            pay[unsafe_offset=1] = UInt64(k)
            _ = ecs_set_sparse_component(w, h.alloc_fn, h.free_fn, ents[unsafe_offset=i], sp_cid, UInt64(Int(pay_mem)))
        for i in range(10000):
            var p = ecs_get_sparse_component(w, ents[unsafe_offset=i], sp_cid)
            if p != 0:
                chk += Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(p))[]
        for i in range(10000):
            _ = ecs_remove_sparse_component(w, ents[unsafe_offset=i], sp_cid)
        samples[unsafe_offset=k] = h.clock_ns_fn() - t0

    var med = _median_u64(samples, 21)
    h.free_fn(ent_mem, 10000 * 8)
    h.free_fn(pay_mem, 64)
    h.free_fn(s_mem, 21 * 8)
    ecs_world_destroy(w, h.free_fn)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, med, Float64(chk & 0xFFFF))
    return 0


@always_inline
def _add_likes(
    mut w: EcsWorld, h: BenchHost, likes: UInt32,
    srcs: Pointer[UInt64, MutUntrackedOrigin], tgts: Pointer[UInt64, MutUntrackedOrigin],
):
    for i in range(10000):
        _ = ecs_add_relation(w, h.alloc_fn, h.free_fn, srcs[unsafe_offset=i], likes, tgts[unsafe_offset=i % 2000])
        _ = ecs_add_relation(w, h.alloc_fn, h.free_fn, srcs[unsafe_offset=i], likes, tgts[unsafe_offset=(i * 7 + 3) % 2000])


def _check_likes(
    w: EcsWorld, likes: UInt32,
    srcs: Pointer[UInt64, MutUntrackedOrigin], tgts: Pointer[UInt64, MutUntrackedOrigin],
    removed: Int,
) -> Int:
    # Each source has two distinct targets. Request a third to detect extra edges.
    var buf = [UInt64(0), 0, 0]
    var targets = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var edges = 0
    var sources = 0
    for j in range(2000):
        if ecs_is_alive(w, tgts[unsafe_offset=j]) != (j >= removed):
            return -1
    for i in range(10000):
        var src = srcs[unsafe_offset=i]
        if not ecs_is_alive(w, src):
            return -1
        var a = i % 2000
        var b = (i * 7 + 3) % 2000
        var count = ecs_query_relation_targets(w, src, likes, targets, 3)
        var expected = (1 if a >= removed else 0) + (1 if b >= removed else 0)
        if count != expected:
            return -1
        if count == 2 and targets[unsafe_offset=0] == targets[unsafe_offset=1]:
            return -1
        for k in range(count):
            var t = targets[unsafe_offset=k]
            if t != tgts[unsafe_offset=a] and t != tgts[unsafe_offset=b]:
                return -1
            if not ecs_is_alive(w, t):
                return -1
        edges += count
        if count > 0:
            sources += 1
    _ = buf[0]  # Keep the owner alive through the final untracked pointer access.
    if edges != (20000 if removed == 0 else 15000):
        return -1
    return sources


@export("mb_13_mn_relations_10k")
def mb_13_mn_relations_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var s_mem = h.alloc_fn(11 * 8, 64).value()
    var samples = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(s_mem))
    var tgt_mem = h.alloc_fn(2000 * 8, 64).value()
    var src_mem = h.alloc_fn(10000 * 8, 64).value()
    var tgts = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(tgt_mem))
    var srcs = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(src_mem))
    var pre_cnt = 0
    var post_cnt = 0
    var valid = True
    # Keep the 11 timed rounds intact. Replay insertion alone once to check the
    # original graph without pausing the clock or warming the deletion path.
    for r in range(12):
        var w = EcsWorld.empty()
        _ = ecs_world_init(w, h.alloc_fn, 0, 16384, h.free_fn)
        var likes = ecs_register_relation(w, h.alloc_fn, h.free_fn, 0x301, REL_FLAG_ON_DELETE_REMOVE)
        var n_targets = ecs_spawn_batch_from_buffers(w, h.alloc_fn, h.free_fn, 2000, COMP_TRANSFORM, 0, 0, UInt64(Int(tgt_mem)))
        var n_sources = ecs_spawn_batch_from_buffers(w, h.alloc_fn, h.free_fn, 10000, COMP_TRANSFORM, 0, 0, UInt64(Int(src_mem)))
        if likes == 0 or n_targets != 2000 or n_sources != 10000:
            valid = False
        elif r == 11:
            _add_likes(w, h, likes, srcs, tgts)
            pre_cnt = _check_likes(w, likes, srcs, tgts, 0)
            valid = pre_cnt == 10000
        else:
            var r_pre: UInt64 = 0
            var t0 = h.clock_ns_fn()
            _add_likes(w, h, likes, srcs, tgts)
            for i in range(10000):
                if ecs_has_relation(w, srcs[unsafe_offset=i], likes, WILDCARD_TARGET):
                    r_pre += 1
            for i in range(500):
                _ = ecs_despawn(w, tgts[unsafe_offset=i])
            samples[unsafe_offset=r] = h.clock_ns_fn() - t0
            post_cnt = _check_likes(w, likes, srcs, tgts, 500)
            valid = r_pre == 10000 and post_cnt == 9290
        ecs_world_destroy(w, h.free_fn)
        if not valid:
            break

    h.free_fn(tgt_mem, 2000 * 8)
    h.free_fn(src_mem, 10000 * 8)
    if not valid:
        h.free_fn(s_mem, 11 * 8)
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, 0, -1.0)
        return -1
    var med = _median_u64(samples, 11)
    h.free_fn(s_mem, 11 * 8)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, med, Float64(pre_cnt + post_cnt))
    return 0


@export("mb_14_deep_12lvl_dfs_10k")
def mb_14_deep_12lvl_dfs_10k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 16384, h.free_fn)
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY
    var all_mem = h.alloc_fn(10000 * 8, 64).value()
    var all = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(all_mem))
    var created = 0
    for _ in range(833):
        var par = INVALID_ENTITY
        for _ in range(12):
            var e = ecs_spawn_archetype(w, h.alloc_fn, h.free_fn, mask, 0, par, 1.0, 0.25, -0.1)
            all[unsafe_offset=created] = e
            created += 1
            par = e
    while created < 10000:
        all[unsafe_offset=created] = ecs_spawn_archetype(w, h.alloc_fn, h.free_fn, mask, 0, INVALID_ENTITY, 1.0, 0.25, -0.1)
        created += 1
    for k in range(100):
        _ = ecs_reparent(w, h.alloc_fn, h.free_fn, all[unsafe_offset=k * 12 + 6], all[unsafe_offset=((k + 1) % 833) * 12 + 1])

    for _ in range(5):
        _ = ecs_propagate_waves(w, True)
    comptime ITERS = 100
    var t0 = h.clock_ns_fn()
    for _ in range(ITERS):
        _ = ecs_propagate_waves(w, True)
    var avg = (h.clock_ns_fn() - t0) // UInt64(ITERS)

    var chk: Float64 = 0.0
    for i in range(10000):
        var rec = w.entities()[unsafe_offset=Int(entity_index(all[unsafe_offset=i]))]
        chk += Float64(slab_col_f32(rec.slab_ptr, COL_WORLD_X)[unsafe_offset=Int(rec.row_in_slab)])
    h.free_fn(all_mem, 10000 * 8)
    ecs_world_destroy(w, h.free_fn)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, chk)
    return 0


@export("mb_15_scale_iter_100k")
def mb_15_scale_iter_100k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 131072, h.free_fn)
    var first_id: UInt64 = 0
    _ = ecs_spawn_batch_pos_vel(w, h.alloc_fn, h.free_fn, 100000, COMP_TRANSFORM | COMP_VELOCITY, 1.0, -0.5, 0.25, first_id)
    var qc = ecs_make_query_cache(w, 0, COMP_TRANSFORM | COMP_VELOCITY)
    for _ in range(20):
        query_integrate_pos_vel_simd(qc, w.archetypes(), Int(w.archetype_count), w.archetype_generation, 0.016, w.change_epoch)
    comptime ITERS = 300
    var t0 = h.clock_ns_fn()
    for _ in range(ITERS):
        query_integrate_pos_vel_simd(qc, w.archetypes(), Int(w.archetype_count), w.archetype_generation, 0.016, w.change_epoch)
    var avg = (h.clock_ns_fn() - t0) // UInt64(ITERS)
    var cnt = 0
    var chk = _sum_query_col_f32(qc, w, COL_LOCAL_X, cnt)
    ecs_world_destroy(w, h.free_fn)
    if cnt != 100000:
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, -1.0)
        return -1
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, chk)
    return 0


@export("mb_16_scale_parallel_250k")
def mb_16_scale_parallel_250k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    return _run_parallel_bench(h, 250000, 262144, 10, 150, out_ns_raw, out_chk_raw, out_bytes_raw)


@export("mb_17_sparse_changed_uniform_1pct")
def mb_17_sparse_changed_uniform_1pct(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    return _run_sparse_changed_bench(h, True, out_ns_raw, out_chk_raw, out_bytes_raw)


@export("mb_18_churn_spawn_despawn_50k")
def mb_18_churn_spawn_despawn_50k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    comptime N = 50000
    comptime ROUNDS = 11
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var s_mem = h.alloc_fn(ROUNDS * 8, 64).value()
    var ent_mem = h.alloc_fn(N * 8, 64).value()
    var samples = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(s_mem))
    var ents = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ent_mem))
    var mask = COMP_TRANSFORM | COMP_VELOCITY
    var chk: Float64 = 0.0

    for r in range(ROUNDS):
        var w = EcsWorld.empty()
        _ = ecs_world_init(w, h.alloc_fn, 0, 65536, h.free_fn)
        var qc = ecs_make_query_cache(w, 0, mask)
        var t0 = h.clock_ns_fn()
        for i in range(N):
            ents[unsafe_offset=i] = ecs_spawn_archetype(
                w, h.alloc_fn, h.free_fn, mask, 0, INVALID_ENTITY,
                Float32(i) * 0.01, 0.0, 0.0, 1.0, -0.5, 0.25,
            )
        var idx = 0
        while idx < N:
            _ = ecs_despawn(w, ents[unsafe_offset=idx])
            idx += 2
        for j in range(N // 2):
            ents[unsafe_offset=j * 2] = ecs_spawn_archetype(
                w, h.alloc_fn, h.free_fn, mask, 0, INVALID_ENTITY,
                Float32(N + j) * 0.01, 0.0, 0.0, 1.0, -0.5, 0.25,
            )
        var alive = 0
        var round_chk = _sum_query_col_f32(qc, w, COL_LOCAL_X, alive)
        samples[unsafe_offset=r] = h.clock_ns_fn() - t0
        ecs_world_destroy(w, h.free_fn)
        if alive != N:
            h.free_fn(s_mem, ROUNDS * 8)
            h.free_fn(ent_mem, N * 8)
            _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, 0, -1.0)
            return -1
        chk = round_chk

    var med = _median_u64(samples, ROUNDS)
    h.free_fn(s_mem, ROUNDS * 8)
    h.free_fn(ent_mem, N * 8)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, med, chk)
    return 0


@export("mb_19_mixed_frame_sim_50k")
def mb_19_mixed_frame_sim_50k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    comptime N_MOVE = 30000
    comptime N_SENS = 10000
    comptime WARMUP = 4
    comptime FRAMES = 100
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 65536, h.free_fn)

    var mv_mem = h.alloc_fn(N_MOVE * 8, 64).value()
    var moving = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(mv_mem))
    var move_mask = COMP_TRANSFORM | COMP_VELOCITY
    var move_data_mask = COMP_TRANSFORM | COMP_VELOCITY | COMP_DATA
    for i in range(N_MOVE):
        var fi = Float32(i)
        if i < 1000:
            moving[unsafe_offset=i] = ecs_spawn_archetype(
                w, h.alloc_fn, h.free_fn, move_data_mask, 0, INVALID_ENTITY,
                fi * 0.01, fi * 0.02, fi * 0.03, 1.0, -0.5, 0.25,
                1, 1, 1, 0, 1, 1.0,
            )
        else:
            moving[unsafe_offset=i] = ecs_spawn_archetype(
                w, h.alloc_fn, h.free_fn, move_mask, 0, INVALID_ENTITY,
                fi * 0.01, fi * 0.02, fi * 0.03, 1.0, -0.5, 0.25,
            )

    # Group B: 10,000 4-level hierarchical entities (125 -> 625 -> 3125 -> 6125)
    var hmask = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY
    var d0_mem = h.alloc_fn(125 * 8, 64).value()
    var d1_mem = h.alloc_fn(625 * 8, 64).value()
    var d2_mem = h.alloc_fn(3125 * 8, 64).value()
    var hall_mem = h.alloc_fn(10000 * 8, 64).value()
    var d0 = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(d0_mem))
    var d1 = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(d1_mem))
    var d2 = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(d2_mem))
    var hall = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(hall_mem))
    var n_hall = 0
    for i in range(125):
        var e = ecs_spawn_archetype(w, h.alloc_fn, h.free_fn, hmask, 0, INVALID_ENTITY, 1.0, 0.5, -0.25)
        d0[unsafe_offset=i] = e
        hall[unsafe_offset=n_hall] = e
        n_hall += 1
    var idx1 = 0
    for i in range(125):
        for c in range(5):
            var e = ecs_spawn_archetype(w, h.alloc_fn, h.free_fn, hmask, 0, d0[unsafe_offset=i], 0.2 * Float32(c), 0.1, 0.3)
            d1[unsafe_offset=idx1] = e
            hall[unsafe_offset=n_hall] = e
            idx1 += 1
            n_hall += 1
    var idx2 = 0
    for i in range(625):
        for c in range(5):
            var e = ecs_spawn_archetype(w, h.alloc_fn, h.free_fn, hmask, 0, d1[unsafe_offset=i], 0.1 * Float32(c), 0.2, -0.1)
            d2[unsafe_offset=idx2] = e
            hall[unsafe_offset=n_hall] = e
            idx2 += 1
            n_hall += 1
    var c3 = 0
    for i in range(3125):
        if c3 >= 6125:
            break
        for _ in range(2):
            if c3 >= 6125:
                break
            var e = ecs_spawn_archetype(w, h.alloc_fn, h.free_fn, hmask, 0, d2[unsafe_offset=i], 0.05, 0.05, 0.05)
            hall[unsafe_offset=n_hall] = e
            c3 += 1
            n_hall += 1

    # Group C: 10,000 sparse-monitored sensor entities
    var sens_pos_mem = h.alloc_fn(N_SENS * 12, 64).value()
    var sens_ent_mem = h.alloc_fn(N_SENS * 8, 64).value()
    var sens_pos = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(sens_pos_mem))
    var sensors = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(sens_ent_mem))
    for i in range(N_SENS):
        var fi = Float32(i)
        sens_pos[unsafe_offset=i * 3] = fi * 0.01
        sens_pos[unsafe_offset=i * 3 + 1] = fi * 0.02
        sens_pos[unsafe_offset=i * 3 + 2] = fi * 0.03
    var sens_mask = COMP_TRANSFORM | COMP_WORLD | tag_bit(0)
    _ = ecs_spawn_batch_from_buffers(
        w, h.alloc_fn, h.free_fn, N_SENS, sens_mask,
        UInt64(Int(sens_pos_mem)), 0, UInt64(Int(sens_ent_mem)),
    )

    var qc_move = ecs_make_query_cache(w, 0, COMP_TRANSFORM | COMP_VELOCITY)
    var qc_sens = ecs_make_query_cache(w, 1, sens_mask)
    var ep_sens: UInt32 = 0
    _ = query_changed_since_epoch(qc_sens, w.archetypes(), Int(w.archetype_count), w.archetype_generation, ep_sens, w.change_epoch)

    var sensor_sink: Float64 = 0.0
    var t0: UInt64 = 0
    for f in range(WARMUP + FRAMES):
        if f == WARMUP:
            t0 = h.clock_ns_fn()

        # Phase 1: Integrate 30k moving entities
        query_integrate_pos_vel_simd(qc_move, w.archetypes(), Int(w.archetype_count), w.archetype_generation, 0.016, w.change_epoch)

        # Phase 2: Propagate 4-level hierarchy (10k)
        _ = ecs_propagate_waves(w, True)

        # Phase 3: Mutate 1% rotating sensors (100 of 10k) + sparse changed read
        _ = ecs_advance_epoch(w)
        var base = (f % 100) * 100
        var val = Float32(f + 1) * 0.01
        for j in range(100):
            ecs_set_local_pos(w, sensors[unsafe_offset=base + j], val, 1.0, 2.0)
        sensor_sink += query_changed_since_epoch(qc_sens, w.archetypes(), Int(w.archetype_count), w.archetype_generation, ep_sens, w.change_epoch)

        # Phase 4: Push & flush 2,000 deferred structural commands on 2,000 distinct entities
        if (f & 1) == 0:
            for i in range(1000):
                _ = ecs_cmd_push(w, h.alloc_fn, CMD_REMOVE_COMP, moving[unsafe_offset=i], COMP_DATA)
            for i in range(1000, 2000):
                _ = ecs_cmd_push(w, h.alloc_fn, CMD_ADD_COMP, moving[unsafe_offset=i], COMP_DATA)
        else:
            for i in range(1000):
                _ = ecs_cmd_push(w, h.alloc_fn, CMD_ADD_COMP, moving[unsafe_offset=i], COMP_DATA)
            for i in range(1000, 2000):
                _ = ecs_cmd_push(w, h.alloc_fn, CMD_REMOVE_COMP, moving[unsafe_offset=i], COMP_DATA)
        _ = ecs_cmd_flush(w, h.alloc_fn, h.free_fn)

    var avg = (h.clock_ns_fn() - t0) // UInt64(FRAMES)

    var mv_cnt = 0
    var chk = _sum_query_col_f32(qc_move, w, COL_LOCAL_X, mv_cnt)
    for i in range(n_hall):
        var rec = w.entities()[unsafe_offset=Int(entity_index(hall[unsafe_offset=i]))]
        chk += Float64(slab_col_f32(rec.slab_ptr, COL_WORLD_X)[unsafe_offset=Int(rec.row_in_slab)])
    var sens_cnt = 0
    chk += _sum_query_col_f32(qc_sens, w, COL_WORLD_X, sens_cnt)
    var dv_cnt = 0
    for a in range(Int(w.archetype_count)):
        var arch = w.archetypes()[unsafe_offset=a]
        if (arch.comp_mask & COMP_DATA) != 0:
            dv_cnt += Int(arch.entity_count)
    chk += Float64(dv_cnt)

    h.free_fn(mv_mem, N_MOVE * 8)
    h.free_fn(d0_mem, 125 * 8)
    h.free_fn(d1_mem, 625 * 8)
    h.free_fn(d2_mem, 3125 * 8)
    h.free_fn(hall_mem, 10000 * 8)
    h.free_fn(sens_pos_mem, N_SENS * 12)
    h.free_fn(sens_ent_mem, N_SENS * 8)
    ecs_world_destroy(w, h.free_fn)
    if sensor_sink <= 0.0 or mv_cnt != N_MOVE or sens_cnt != N_SENS or dv_cnt != 1000:
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, -1.0)
        return -1
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, chk)
    return 0


def _snapshot_checksum(w: EcsWorld) -> Float64:
    var acc: Float64 = 0.0
    for a in range(Int(w.archetype_count)):
        var cur = w.archetypes()[unsafe_offset=a].head_slab_ptr
        while cur != 0:
            var hdr = slab_header(cur)[]
            var n_ent = Int(hdr.entity_count)
            if n_ent > 0:
                var lx = slab_col_f32(cur, COL_LOCAL_X)
                var vx = slab_col_f32(cur, COL_VEL_X)
                var wx = slab_col_f32(cur, COL_WORLD_X)
                for r in range(n_ent):
                    acc += Float64(lx[unsafe_offset=r]) + Float64(vx[unsafe_offset=r]) + Float64(wx[unsafe_offset=r])
            cur = hdr.next_slab_ptr
    return acc


@export("mb_20_snapshot_roundtrip_50k")
def mb_20_snapshot_roundtrip_50k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    comptime N = 50000
    comptime BUF_BYTES = 4194304
    comptime WARMUP = 3
    comptime ROUNDS = 15
    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var src = EcsWorld.empty()
    _ = ecs_world_init(src, h.alloc_fn, 0, 65536, h.free_fn)
    var first_id: UInt64 = 0
    _ = ecs_spawn_batch_pos_vel(
        src, h.alloc_fn, h.free_fn, N, COMP_TRANSFORM | COMP_VELOCITY | COMP_WORLD,
        1.0, -0.5, 0.25, first_id,
    )
    var ref_chk = _snapshot_checksum(src)
    var snap_mem = h.alloc_fn(BUF_BYTES, 64).value()
    var s_mem = h.alloc_fn(ROUNDS * 8, 64).value()
    var samples = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(s_mem))

    var last_written: UInt64 = 0
    var last_chk: Float64 = 0.0
    for r in range(WARMUP + ROUNDS):
        var dst = EcsWorld.empty()
        _ = ecs_world_init(dst, h.alloc_fn, 0, 65536, h.free_fn)
        var t0 = h.clock_ns_fn()
        var written = ecs_world_snapshot_save(src, UInt64(Int(snap_mem)), BUF_BYTES)
        var restored = ecs_world_snapshot_load(dst, h.alloc_fn, h.free_fn, UInt64(Int(snap_mem)), written)
        var dt_ns = h.clock_ns_fn() - t0
        var dst_chk = _snapshot_checksum(dst)
        ecs_world_destroy(dst, h.free_fn)
        var diff = dst_chk - ref_chk
        if diff < 0.0:
            diff = -diff
        if written == 0 or Int(restored) != N or diff > 1e-6:
            h.free_fn(snap_mem, BUF_BYTES)
            h.free_fn(s_mem, ROUNDS * 8)
            ecs_world_destroy(src, h.free_fn)
            _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, 0, -1.0, 0)
            return -1
        if r >= WARMUP:
            samples[unsafe_offset=r - WARMUP] = dt_ns
        last_written = written
        last_chk = dst_chk

    var med = _median_u64(samples, ROUNDS)
    h.free_fn(snap_mem, BUF_BYTES)
    h.free_fn(s_mem, ROUNDS * 8)
    ecs_world_destroy(src, h.free_fn)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, med, last_chk, last_written)
    return 0


# =========================================================================
# Benchmark 21: 24-Component Complex Entity (~416 B/ent, Hot/Medium/Cold)
# =========================================================================
# 3 core planar Hot (Pos 12B, Vel 12B, WorldPos 12B) + 3 typed Hot (40B) = 76B Hot
@fieldwise_init
struct BenchRotQuat(Copyable, Movable, TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32
    var w: Float32


@fieldwise_init
struct BenchScale(Copyable, Movable, TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct BenchAabbExt(Copyable, Movable, TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


# 4 Medium gameplay components (32 B)
@fieldwise_init
struct BenchHealth(Copyable, Movable, TrivialRegisterPassable):
    var cur: Float32
    var max: Float32


@fieldwise_init
struct BenchStamina(Copyable, Movable, TrivialRegisterPassable):
    var cur: Float32
    var max: Float32


@fieldwise_init
struct BenchCooldown(Copyable, Movable, TrivialRegisterPassable):
    var cur: Float32
    var dur: Float32


@fieldwise_init
struct BenchAiState(Copyable, Movable, TrivialRegisterPassable):
    var state: UInt32
    var target: UInt32


# 14 Cold components (304 B -> routed via Cold[T] to STORAGE_TABLE_COLD sibling chunks)
@fieldwise_init
struct BenchInventory(Copyable, Movable, TrivialRegisterPassable):
    var s0: SIMD[DType.float32, 4]
    var s1: SIMD[DType.float32, 4]
    var s2: SIMD[DType.float32, 4]
    var s3: SIMD[DType.float32, 4]


@fieldwise_init
struct BenchQuestFlags(Copyable, Movable, TrivialRegisterPassable):
    var b0: UInt64
    var b1: UInt64
    var b2: UInt64
    var b3: UInt64


@fieldwise_init
struct BenchLootTable(Copyable, Movable, TrivialRegisterPassable):
    var w0: SIMD[DType.float32, 4]
    var w1: SIMD[DType.float32, 4]


@fieldwise_init
struct BenchDialogueRef(Copyable, Movable, TrivialRegisterPassable):
    var a: UInt64
    var b: UInt64


@fieldwise_init
struct BenchAudioMeta(Copyable, Movable, TrivialRegisterPassable):
    var v: SIMD[DType.float32, 4]


@fieldwise_init
struct BenchNetSync(Copyable, Movable, TrivialRegisterPassable):
    var a: UInt64
    var b: UInt64


@fieldwise_init
struct BenchDebugTag(Copyable, Movable, TrivialRegisterPassable):
    var a: UInt64
    var b: UInt64


@fieldwise_init
struct BenchFaction(Copyable, Movable, TrivialRegisterPassable):
    var v: SIMD[DType.uint32, 4]


@fieldwise_init
struct BenchCrafting(Copyable, Movable, TrivialRegisterPassable):
    var v: SIMD[DType.uint32, 4]


@fieldwise_init
struct BenchEquipment(Copyable, Movable, TrivialRegisterPassable):
    var v: SIMD[DType.uint32, 4]


@fieldwise_init
struct BenchStatusFx(Copyable, Movable, TrivialRegisterPassable):
    var v: SIMD[DType.float32, 4]


@fieldwise_init
struct BenchPathCache(Copyable, Movable, TrivialRegisterPassable):
    var v: SIMD[DType.float32, 4]


@fieldwise_init
struct BenchAnimMeta(Copyable, Movable, TrivialRegisterPassable):
    var v: SIMD[DType.float32, 4]


@fieldwise_init
struct BenchSaveMeta(Copyable, Movable, TrivialRegisterPassable):
    var a: UInt64
    var b: UInt64


@always_inline
def _bench21_integrate_world_4x(
    pos: Pointer[Float32, MutUntrackedOrigin],
    vel: Pointer[Float32, MutUntrackedOrigin],
    ext: Pointer[Float32, MutUntrackedOrigin],
    wpos: Pointer[Float32, MutUntrackedOrigin],
    n_tiles: Int,
    vdt: TileF32,
    vhalf: TileF32,
):
    """Fused 4x-unrolled AVX2 W=8 pass over 64B-aligned planar core + PlanarView[BenchAabbExt] leaf columns."""
    var t = 0
    while t + 4 <= n_tiles:
        var o0 = t * TILE_WIDTH
        var o1 = o0 + TILE_WIDTH
        var o2 = o0 + 2 * TILE_WIDTH
        var o3 = o0 + 3 * TILE_WIDTH
        var p0 = vel.unsafe_load[width=TILE_WIDTH](o0).fma(vdt, pos.unsafe_load[width=TILE_WIDTH](o0))
        var p1 = vel.unsafe_load[width=TILE_WIDTH](o1).fma(vdt, pos.unsafe_load[width=TILE_WIDTH](o1))
        var p2 = vel.unsafe_load[width=TILE_WIDTH](o2).fma(vdt, pos.unsafe_load[width=TILE_WIDTH](o2))
        var p3 = vel.unsafe_load[width=TILE_WIDTH](o3).fma(vdt, pos.unsafe_load[width=TILE_WIDTH](o3))
        pos.unsafe_store(o0, p0)
        pos.unsafe_store(o1, p1)
        pos.unsafe_store(o2, p2)
        pos.unsafe_store(o3, p3)
        wpos.unsafe_store(o0, ext.unsafe_load[width=TILE_WIDTH](o0).fma(vhalf, p0))
        wpos.unsafe_store(o1, ext.unsafe_load[width=TILE_WIDTH](o1).fma(vhalf, p1))
        wpos.unsafe_store(o2, ext.unsafe_load[width=TILE_WIDTH](o2).fma(vhalf, p2))
        wpos.unsafe_store(o3, ext.unsafe_load[width=TILE_WIDTH](o3).fma(vhalf, p3))
        t += 4
    while t < n_tiles:
        var o = t * TILE_WIDTH
        var np = vel.unsafe_load[width=TILE_WIDTH](o).fma(vdt, pos.unsafe_load[width=TILE_WIDTH](o))
        pos.unsafe_store(o, np)
        wpos.unsafe_store(o, ext.unsafe_load[width=TILE_WIDTH](o).fma(vhalf, np))
        t += 1


@export("mb_21_complex_entity_24comp_hot_cold_50k")
def mb_21_complex_entity_24comp_hot_cold_50k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    comptime N = 50000
    comptime WARMUP = 10
    comptime FRAMES = 100

    # Compile-time proofs of exact component sizes, True Per-Field SoA, and Cold[T] routing
    comptime assert size_of[BenchRotQuat]() == 16 and size_of[BenchScale]() == 12 and size_of[BenchAabbExt]() == 12
    comptime assert size_of[BenchHealth]() == 8 and size_of[BenchStamina]() == 8 and size_of[BenchCooldown]() == 8 and size_of[BenchAiState]() == 8
    comptime assert size_of[BenchInventory]() == 64 and size_of[BenchQuestFlags]() == 32 and size_of[BenchLootTable]() == 32
    comptime assert size_of[BenchDialogueRef]() == 16 and size_of[BenchAudioMeta]() == 16 and size_of[BenchNetSync]() == 16
    comptime assert size_of[BenchDebugTag]() == 16 and size_of[BenchFaction]() == 16 and size_of[BenchCrafting]() == 16
    comptime assert size_of[BenchEquipment]() == 16 and size_of[BenchStatusFx]() == 16 and size_of[BenchPathCache]() == 16
    comptime assert size_of[BenchAnimMeta]() == 16 and size_of[BenchSaveMeta]() == 16
    comptime assert PlanarSchema[Cold[BenchInventory]].IS_COLD
    comptime assert not PlanarSchema[Cold[BenchInventory]].IS_PLANAR_ELIGIBLE
    comptime assert not PlanarSchema[BenchAabbExt].IS_COLD and PlanarSchema[BenchAabbExt].IS_PLANAR_ELIGIBLE
    comptime assert PlanarSchema[BenchHealth].IS_PLANAR_ELIGIBLE and PlanarSchema[BenchStamina].IS_PLANAR_ELIGIBLE

    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 65536, h.free_fn)

    # Register 3 typed Hot + 4 typed Medium (auto -> STORAGE_TABLE_PLANAR_SOA) and 14 Cold[T] (STORAGE_TABLE_COLD)
    var c_rot = ecs_register_typed[BenchRotQuat](w, h.alloc_fn, h.free_fn)
    var c_scale = ecs_register_typed[BenchScale](w, h.alloc_fn, h.free_fn)
    var c_aabb = ecs_register_typed[BenchAabbExt](w, h.alloc_fn, h.free_fn)
    var c_health = ecs_register_typed[BenchHealth](w, h.alloc_fn, h.free_fn)
    var c_stamina = ecs_register_typed[BenchStamina](w, h.alloc_fn, h.free_fn)
    var c_cd = ecs_register_typed[BenchCooldown](w, h.alloc_fn, h.free_fn)
    var c_ai = ecs_register_typed[BenchAiState](w, h.alloc_fn, h.free_fn)

    var c_inv = ecs_register_typed[Cold[BenchInventory]](w, h.alloc_fn, h.free_fn)
    var c_qf = ecs_register_typed[Cold[BenchQuestFlags]](w, h.alloc_fn, h.free_fn)
    var c_lt = ecs_register_typed[Cold[BenchLootTable]](w, h.alloc_fn, h.free_fn)
    var c_dr = ecs_register_typed[Cold[BenchDialogueRef]](w, h.alloc_fn, h.free_fn)
    var c_am = ecs_register_typed[Cold[BenchAudioMeta]](w, h.alloc_fn, h.free_fn)
    var c_ns = ecs_register_typed[Cold[BenchNetSync]](w, h.alloc_fn, h.free_fn)
    var c_dt = ecs_register_typed[Cold[BenchDebugTag]](w, h.alloc_fn, h.free_fn)
    var c_fac = ecs_register_typed[Cold[BenchFaction]](w, h.alloc_fn, h.free_fn)
    var c_cr = ecs_register_typed[Cold[BenchCrafting]](w, h.alloc_fn, h.free_fn)
    var c_eq = ecs_register_typed[Cold[BenchEquipment]](w, h.alloc_fn, h.free_fn)
    var c_sfx = ecs_register_typed[Cold[BenchStatusFx]](w, h.alloc_fn, h.free_fn)
    var c_pc = ecs_register_typed[Cold[BenchPathCache]](w, h.alloc_fn, h.free_fn)
    var c_anm = ecs_register_typed[Cold[BenchAnimMeta]](w, h.alloc_fn, h.free_fn)
    var c_sm = ecs_register_typed[Cold[BenchSaveMeta]](w, h.alloc_fn, h.free_fn)

    # Full 24-component archetype mask (3 core planar + 7 planar-SoA hot/med + 14 cold)
    var full_mask = CompMask256.zero()
    full_mask.w0 = COMP_TRANSFORM | COMP_VELOCITY | COMP_WORLD
    full_mask = full_mask.with_bit(c_rot).with_bit(c_scale).with_bit(c_aabb)
    full_mask = full_mask.with_bit(c_health).with_bit(c_stamina).with_bit(c_cd).with_bit(c_ai)
    full_mask = full_mask.with_bit(c_inv).with_bit(c_qf).with_bit(c_lt).with_bit(c_dr)
    full_mask = full_mask.with_bit(c_am).with_bit(c_ns).with_bit(c_dt).with_bit(c_fac)
    full_mask = full_mask.with_bit(c_cr).with_bit(c_eq).with_bit(c_sfx).with_bit(c_pc)
    full_mask = full_mask.with_bit(c_anm).with_bit(c_sm)

    var ent_mem = h.alloc_fn(N * 8, 64).value()
    var ents = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ent_mem))
    var spawned = ecs_spawn_batch_dynamic_256(
        w, h.alloc_fn, h.free_fn, N, full_mask, UInt64(Int(ent_mem)),
    )
    if spawned != N:
        h.free_fn(ent_mem, N * 8)
        ecs_world_destroy(w, h.free_fn)
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, 0, -1.0)
        return -1

    # Verify Hot/Cold column separation + True Per-Field SoA (all 7 hot/med slots planar)
    var arch0 = w.archetypes()[unsafe_offset=0]
    if (
        Int(arch0.blob_col_count) != 7
        or Int(arch0.cold_blob_col_count) != 14
        or arch0.blob_planar_mask != UInt32(0x7F)
    ):
        h.free_fn(ent_mem, N * 8)
        ecs_world_destroy(w, h.free_fn)
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, 0, -2.0)
        return -2

    # Initialize all 24 components identically across all 50,000 entities (touching physical cold RAM)
    var s_arr0 = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch0.slab_ptrs_ptr))
    var gi = 0
    for s in range(Int(arch0.slab_count)):
        var s_addr = s_arr0[unsafe_offset=s]
        var n_ent = Int(slab_header(s_addr)[].entity_count)
        var px = slab_col_f32(s_addr, COL_LOCAL_X)
        var py = slab_col_f32(s_addr, COL_LOCAL_Y)
        var pz = slab_col_f32(s_addr, COL_LOCAL_Z)
        var vx = slab_col_f32(s_addr, COL_VEL_X)
        var vy = slab_col_f32(s_addr, COL_VEL_Y)
        var vz = slab_col_f32(s_addr, COL_VEL_Z)
        var wx = slab_col_f32(s_addr, COL_WORLD_X)
        var wy = slab_col_f32(s_addr, COL_WORLD_Y)
        var wz = slab_col_f32(s_addr, COL_WORLD_Z)
        for r in range(n_ent):
            var fi = Float32(gi)
            px[unsafe_offset=r] = fi * 0.01
            py[unsafe_offset=r] = fi * 0.02
            pz[unsafe_offset=r] = fi * 0.03
            vx[unsafe_offset=r] = 1.0
            vy[unsafe_offset=r] = -0.5
            vz[unsafe_offset=r] = 0.25
            wx[unsafe_offset=r] = 0.0
            wy[unsafe_offset=r] = 0.0
            wz[unsafe_offset=r] = 0.0
            gi += 1

    var z4f = SIMD[DType.float32, 4](0.0)
    var o4f = SIMD[DType.float32, 4](1.0, 0.0, 0.0, 0.0)
    for i in range(N):
        var e = ents[unsafe_offset=i]
        _ = ecs_set_typed[BenchRotQuat](w, h.alloc_fn, h.free_fn, e, c_rot, BenchRotQuat(0.0, 0.0, 0.0, 1.0))
        _ = ecs_set_typed[BenchScale](w, h.alloc_fn, h.free_fn, e, c_scale, BenchScale(1.0, 1.0, 1.0))
        _ = ecs_set_typed[BenchAabbExt](
            w, h.alloc_fn, h.free_fn, e, c_aabb,
            BenchAabbExt(0.5 + Float32(i & 7) * 0.25, 1.0, 0.5),
        )
        _ = ecs_set_typed[BenchHealth](
            w, h.alloc_fn, h.free_fn, e, c_health,
            BenchHealth(100.0 + Float32(i & 31) * 0.5, 200.0),
        )
        _ = ecs_set_typed[BenchStamina](
            w, h.alloc_fn, h.free_fn, e, c_stamina,
            BenchStamina(50.0 + Float32(i & 15) * 0.25, 100.0),
        )
        _ = ecs_set_typed[BenchCooldown](w, h.alloc_fn, h.free_fn, e, c_cd, BenchCooldown(0.0, 2.0))
        _ = ecs_set_typed[BenchAiState](w, h.alloc_fn, h.free_fn, e, c_ai, BenchAiState(UInt32(i & 3), UInt32(i)))

        var inv0 = SIMD[DType.float32, 4](Float32(i & 63) * 0.5, 0.0, 0.0, 0.0)
        _ = ecs_set_cold[BenchInventory](w, h.alloc_fn, h.free_fn, e, c_inv, BenchInventory(inv0, z4f, z4f, z4f))
        _ = ecs_set_cold[BenchQuestFlags](w, h.alloc_fn, h.free_fn, e, c_qf, BenchQuestFlags(UInt64(i + 1), 0, 0, 0))
        _ = ecs_set_cold[BenchLootTable](w, h.alloc_fn, h.free_fn, e, c_lt, BenchLootTable(o4f, z4f))
        _ = ecs_set_cold[BenchDialogueRef](w, h.alloc_fn, h.free_fn, e, c_dr, BenchDialogueRef(UInt64(i + 1), 0))
        _ = ecs_set_cold[BenchAudioMeta](w, h.alloc_fn, h.free_fn, e, c_am, BenchAudioMeta(o4f))
        _ = ecs_set_cold[BenchNetSync](w, h.alloc_fn, h.free_fn, e, c_ns, BenchNetSync(UInt64(i + 1), 0))
        _ = ecs_set_cold[BenchDebugTag](w, h.alloc_fn, h.free_fn, e, c_dt, BenchDebugTag(UInt64(i + 1), 0))
        _ = ecs_set_cold[BenchFaction](w, h.alloc_fn, h.free_fn, e, c_fac, BenchFaction(SIMD[DType.uint32, 4](UInt32((i & 7) + 1), 0, 0, 0)))
        _ = ecs_set_cold[BenchCrafting](w, h.alloc_fn, h.free_fn, e, c_cr, BenchCrafting(SIMD[DType.uint32, 4](UInt32((i & 15) + 1), 0, 0, 0)))
        _ = ecs_set_cold[BenchEquipment](w, h.alloc_fn, h.free_fn, e, c_eq, BenchEquipment(SIMD[DType.uint32, 4](UInt32((i & 31) + 1), 0, 0, 0)))
        _ = ecs_set_cold[BenchStatusFx](w, h.alloc_fn, h.free_fn, e, c_sfx, BenchStatusFx(o4f))
        _ = ecs_set_cold[BenchPathCache](w, h.alloc_fn, h.free_fn, e, c_pc, BenchPathCache(o4f))
        _ = ecs_set_cold[BenchAnimMeta](w, h.alloc_fn, h.free_fn, e, c_anm, BenchAnimMeta(o4f))
        _ = ecs_set_cold[BenchSaveMeta](w, h.alloc_fn, h.free_fn, e, c_sm, BenchSaveMeta(UInt64(i + 1), 0))

    h.free_fn(ent_mem, N * 8)

    # Cached 256-bit ECS queries matching the 3 subsystems
    var m_hot = CompMask256.zero()
    m_hot.w0 = COMP_TRANSFORM | COMP_VELOCITY | COMP_WORLD
    m_hot = m_hot.with_bit(c_aabb)
    var m_med = CompMask256.zero().with_bit(c_health).with_bit(c_stamina)
    var m_cold = CompMask256.zero().with_bit(c_inv)

    var qc_hot = ecs_make_query_cache_256(w, 0, m_hot)
    var qc_med = ecs_make_query_cache_256(w, 1, m_med)
    var qc_cold = ecs_make_query_cache_256(w, 2, m_cold)

    var v_dt = TileF32(0.016)
    var v_half = TileF32(0.5)
    var t0: UInt64 = 0
    for f in range(WARMUP + FRAMES):
        if f == WARMUP:
            t0 = h.clock_ns_fn()

        # (a) 100% hot spatial/kinematic update across all 50,000 entities (zero cold reads!)
        query_refresh_cache(qc_hot, w.archetypes(), Int(w.archetype_count), w.archetype_generation)
        var hot_m = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc_hot.matches_ptr))
        for mi in range(Int(qc_hot.match_count)):
            var arch = w.archetypes()[unsafe_offset=Int(hot_m[unsafe_offset=mi])]
            var s_ptrs = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
            for s in range(Int(arch.slab_count)):
                var s_addr = s_ptrs[unsafe_offset=s]
                var n_ent = Int(slab_header(s_addr)[].entity_count)
                if n_ent <= 0:
                    continue
                var px = slab_col_f32(s_addr, COL_LOCAL_X)
                var py = slab_col_f32(s_addr, COL_LOCAL_Y)
                var pz = slab_col_f32(s_addr, COL_LOCAL_Z)
                var vx = slab_col_f32(s_addr, COL_VEL_X)
                var vy = slab_col_f32(s_addr, COL_VEL_Y)
                var vz = slab_col_f32(s_addr, COL_VEL_Z)
                var wx = slab_col_f32(s_addr, COL_WORLD_X)
                var wy = slab_col_f32(s_addr, COL_WORLD_Y)
                var wz = slab_col_f32(s_addr, COL_WORLD_Z)
                var aabb_pv = ecs_arch_planar_view[BenchAabbExt](arch, s_addr, c_aabb)
                var ax_col = aabb_pv.col_f32(0)
                var ay_col = aabb_pv.col_f32(1)
                var az_col = aabb_pv.col_f32(2)
                var full_t = n_ent >> 3
                _bench21_integrate_world_4x(px, vx, ax_col, wx, full_t, v_dt, v_half)
                _bench21_integrate_world_4x(py, vy, ay_col, wy, full_t, v_dt, v_half)
                _bench21_integrate_world_4x(pz, vz, az_col, wz, full_t, v_dt, v_half)
                var r = full_t * TILE_WIDTH
                while r < n_ent:
                    var np_x = px[unsafe_offset=r] + vx[unsafe_offset=r] * Float32(0.016)
                    var np_y = py[unsafe_offset=r] + vy[unsafe_offset=r] * Float32(0.016)
                    var np_z = pz[unsafe_offset=r] + vz[unsafe_offset=r] * Float32(0.016)
                    px[unsafe_offset=r] = np_x
                    py[unsafe_offset=r] = np_y
                    pz[unsafe_offset=r] = np_z
                    wx[unsafe_offset=r] = np_x + ax_col[unsafe_offset=r] * Float32(0.5)
                    wy[unsafe_offset=r] = np_y + ay_col[unsafe_offset=r] * Float32(0.5)
                    wz[unsafe_offset=r] = np_z + az_col[unsafe_offset=r] * Float32(0.5)
                    r += 1
                slab_mark_all_epochs(s_addr, n_ent, w.change_epoch, DIRTY_CH_XFORM | DIRTY_CH_KINEMATICS)

        # (b) 10% medium gameplay update (every 10th entity: Health.cur += Stamina.cur * 0.001)
        #     PlanarView[T] touches ONLY .cur leaf columns (zero .max cache-line pollution!)
        query_refresh_cache(qc_med, w.archetypes(), Int(w.archetype_count), w.archetype_generation)
        var med_m = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc_med.matches_ptr))
        var med_base = 0
        for mi in range(Int(qc_med.match_count)):
            var arch = w.archetypes()[unsafe_offset=Int(med_m[unsafe_offset=mi])]
            var s_ptrs = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
            for s in range(Int(arch.slab_count)):
                var s_addr = s_ptrs[unsafe_offset=s]
                var n_ent = Int(slab_header(s_addr)[].entity_count)
                if n_ent <= 0:
                    continue
                var hp_pv = ecs_arch_planar_view[BenchHealth](arch, s_addr, c_health)
                var st_pv = ecs_arch_planar_view[BenchStamina](arch, s_addr, c_stamina)
                var hp_cur = hp_pv.col_f32(0)
                var st_cur = st_pv.col_f32(0)
                var rem = med_base % 10
                var r = 0 if rem == 0 else (10 - rem)
                while r < n_ent:
                    hp_cur[unsafe_offset=r] += st_cur[unsafe_offset=r] * Float32(0.001)
                    r += 10
                med_base += n_ent

        # (c) 0.5% cold update (every 200th entity: Inventory.slots[0] += 1.0)
        query_refresh_cache(qc_cold, w.archetypes(), Int(w.archetype_count), w.archetype_generation)
        var cold_m = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc_cold.matches_ptr))
        var cold_base = 0
        for mi in range(Int(qc_cold.match_count)):
            var arch = w.archetypes()[unsafe_offset=Int(cold_m[unsafe_offset=mi])]
            var s_ptrs = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
            for s in range(Int(arch.slab_count)):
                var s_addr = s_ptrs[unsafe_offset=s]
                var n_ent = Int(slab_header(s_addr)[].entity_count)
                if n_ent <= 0:
                    continue
                var inv_v = ecs_arch_cold_view(arch, s_addr, c_inv)
                if inv_v.is_valid():
                    var rem = cold_base % 200
                    var r = 0 if rem == 0 else (200 - rem)
                    while r < n_ent:
                        inv_v.store_f32(r, inv_v.load_f32(r, 0) + Float32(1.0), 0)
                        r += 200
                cold_base += n_ent

    var avg = (h.clock_ns_fn() - t0) // UInt64(FRAMES)

    # Exact Float64 checksum: sum(WorldPos.x) + sum(Health.cur) + sum(Inventory.slots[0])
    var chk: Float64 = 0.0
    var cnt_hot = 0
    var cnt_med = 0
    var cnt_cold = 0
    chk += _sum_query_col_f32(qc_hot, w, COL_WORLD_X, cnt_hot)

    var med_m2 = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc_med.matches_ptr))
    for mi in range(Int(qc_med.match_count)):
        var arch = w.archetypes()[unsafe_offset=Int(med_m2[unsafe_offset=mi])]
        var s_ptrs = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
        for s in range(Int(arch.slab_count)):
            var s_addr = s_ptrs[unsafe_offset=s]
            var n_ent = Int(slab_header(s_addr)[].entity_count)
            if n_ent > 0:
                var hp_pv = ecs_arch_planar_view[BenchHealth](arch, s_addr, c_health)
                var hp_cur = hp_pv.col_f32(0)
                for r in range(n_ent):
                    chk += Float64(hp_cur[unsafe_offset=r])
                cnt_med += n_ent

    var cold_m2 = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc_cold.matches_ptr))
    for mi in range(Int(qc_cold.match_count)):
        var arch = w.archetypes()[unsafe_offset=Int(cold_m2[unsafe_offset=mi])]
        var s_ptrs = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
        for s in range(Int(arch.slab_count)):
            var s_addr = s_ptrs[unsafe_offset=s]
            var n_ent = Int(slab_header(s_addr)[].entity_count)
            if n_ent > 0:
                var inv_v = ecs_arch_cold_view(arch, s_addr, c_inv)
                if inv_v.is_valid():
                    for r in range(n_ent):
                        chk += Float64(inv_v.load_f32(r, 0))
                cnt_cold += n_ent

    ecs_world_destroy(w, h.free_fn)
    if cnt_hot != N or cnt_med != N or cnt_cold != N:
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, -3.0)
        return -3
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, chk)
    return 0


# =========================================================================
# Benchmark 22: Incremental Spatial Broadphase + 2,000 Overlap Queries (50k)
# =========================================================================
@fieldwise_init
struct BenchHalfExtent(Copyable, Movable, TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct BenchSpatialSlot(Copyable, Movable, TrivialRegisterPassable):
    var slot: UInt32


@always_inline
def _xorshift32(mut s: UInt32) -> UInt32:
    var x = s
    x ^= x << 13
    x ^= x >> 17
    x ^= x << 5
    s = x
    return x


@export("mb_22_dirty_tile_broadphase_spatial_50k")
def mb_22_dirty_tile_broadphase_spatial_50k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    return _run_spatial_bench(host_raw, out_ns_raw, out_chk_raw, out_bytes_raw, 0)


# Separate benchmark entry point so older callers can still pass a single UInt64.
@export("mb_22_dirty_tile_broadphase_spatial_50k_counts")
def mb_22_dirty_tile_broadphase_spatial_50k_counts(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_counts_raw: UInt64
) abi("C") -> Int32:
    return _run_spatial_bench(host_raw, out_ns_raw, out_chk_raw, 0, out_counts_raw)


def _run_spatial_bench(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64,
    out_bytes_raw: UInt64, out_counts_raw: UInt64,
) -> Int32:
    comptime N = 50000
    comptime N_QUERIES = 2000
    comptime BATCH = 2500
    comptime WARMUP = 5
    comptime FRAMES = 30
    comptime MAX_OUT = 512

    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 65536, h.free_fn)

    var c_he = ecs_register_typed[BenchHalfExtent](w, h.alloc_fn, h.free_fn)
    var c_sl = ecs_register_typed[BenchSpatialSlot](w, h.alloc_fn, h.free_fn)
    var sp_mask = CompMask256.zero()
    sp_mask.w0 = COMP_TRANSFORM
    sp_mask = sp_mask.with_bit(c_he).with_bit(c_sl)

    var ent_mem = h.alloc_fn(N * 8, 64).value()
    var ents = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(ent_mem))
    var spawned = ecs_spawn_batch_dynamic_256(
        w, h.alloc_fn, h.free_fn, N, sp_mask, UInt64(Int(ent_mem)),
    )
    if spawned != N:
        h.free_fn(ent_mem, N * 8)
        ecs_world_destroy(w, h.free_fn)
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, 0, -1.0)
        return -1

    var grid = SpatialGrid.empty()
    if not spatial_init(grid, h.alloc_fn, N, Float32(4.0), Float32(0.15)):
        h.free_fn(ent_mem, N * 8)
        ecs_world_destroy(w, h.free_fn)
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, 0, -2.0)
        return -2

    var uid_mem = h.alloc_fn(N * 8, 64).value()
    var aabb_mem = h.alloc_fn(N * 6 * 4, 64).value()
    var uids = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(uid_mem))
    var min_x = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(aabb_mem))
    var min_y = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(aabb_mem) + N * 4)
    var min_z = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(aabb_mem) + N * 8)
    var max_x = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(aabb_mem) + N * 12)
    var max_y = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(aabb_mem) + N * 16)
    var max_z = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(aabb_mem) + N * 20)

    var ents_tbl = w.entities()
    var rng: UInt32 = 0x5A17B221
    for i in range(N):
        var px = Float32(_xorshift32(rng) & 0xFFFFFF) * (Float32(200.0) / Float32(16777216.0))
        var py = Float32(_xorshift32(rng) & 0xFFFFFF) * (Float32(200.0) / Float32(16777216.0))
        var pz = Float32(_xorshift32(rng) & 0xFFFFFF) * (Float32(200.0) / Float32(16777216.0))
        var hx = Float32(0.5) + Float32(_xorshift32(rng) & 0xFFFF) * (Float32(1.0) / Float32(65536.0))
        var hy = Float32(0.5) + Float32(_xorshift32(rng) & 0xFFFF) * (Float32(1.0) / Float32(65536.0))
        var hz = Float32(0.5) + Float32(_xorshift32(rng) & 0xFFFF) * (Float32(1.0) / Float32(65536.0))

        var e = ents[unsafe_offset=i]
        var rec = ents_tbl[unsafe_offset=Int(entity_index(e))]
        var s = rec.slab_ptr
        var r = Int(rec.row_in_slab)
        slab_col_f32(s, COL_LOCAL_X)[unsafe_offset=r] = px
        slab_col_f32(s, COL_LOCAL_Y)[unsafe_offset=r] = py
        slab_col_f32(s, COL_LOCAL_Z)[unsafe_offset=r] = pz
        _ = ecs_set_typed[BenchHalfExtent](w, h.alloc_fn, h.free_fn, e, c_he, BenchHalfExtent(hx, hy, hz))
        _ = ecs_set_typed[BenchSpatialSlot](w, h.alloc_fn, h.free_fn, e, c_sl, BenchSpatialSlot(UInt32(i)))

        uids[unsafe_offset=i] = UInt64(i + 1)
        min_x[unsafe_offset=i] = px - hx
        min_y[unsafe_offset=i] = py - hy
        min_z[unsafe_offset=i] = pz - hz
        max_x[unsafe_offset=i] = px + hx
        max_y[unsafe_offset=i] = py + hy
        max_z[unsafe_offset=i] = pz + hz

    var inserted = spatial_insert_batch(grid, uids, min_x, min_y, min_z, max_x, max_y, max_z, N)
    h.free_fn(uid_mem, N * 8)
    h.free_fn(aabb_mem, N * 6 * 4)
    if Int(inserted) != N:
        spatial_destroy(grid, h.free_fn)
        h.free_fn(ent_mem, N * 8)
        ecs_world_destroy(w, h.free_fn)
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, 0, -3.0)
        return -3

    # Clear initial spawn dirty flags so frame 0 starts clean
    var qc_sp = ecs_make_query_cache_256(w, 0, sp_mask)
    query_refresh_cache(qc_sp, w.archetypes(), Int(w.archetype_count), w.archetype_generation)
    var sp_matches = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(qc_sp.matches_ptr))
    for mi in range(Int(qc_sp.match_count)):
        var arch = w.archetypes()[unsafe_offset=Int(sp_matches[unsafe_offset=mi])]
        var s_ptrs = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
        for si in range(Int(arch.slab_count)):
            slab_header(s_ptrs[unsafe_offset=si])[].dirty_pos.clear_sim()

    var q_mem = h.alloc_fn(N_QUERIES * 12, 64).value()
    var q_xyz = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(q_mem))
    var qrng: UInt32 = 0x9E3779B9
    for q in range(N_QUERIES):
        q_xyz[unsafe_offset=q * 3 + 0] = Float32(_xorshift32(qrng) & 0xFFFFFF) * (Float32(196.0) / Float32(16777216.0))
        q_xyz[unsafe_offset=q * 3 + 1] = Float32(_xorshift32(qrng) & 0xFFFFFF) * (Float32(196.0) / Float32(16777216.0))
        q_xyz[unsafe_offset=q * 3 + 2] = Float32(_xorshift32(qrng) & 0xFFFFFF) * (Float32(196.0) / Float32(16777216.0))

    var out_mem = h.alloc_fn(MAX_OUT * 8, 64).value()
    var out_ids = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_mem))

    var total_overlaps: UInt64 = 0
    var id_sum: UInt64 = 0
    var xor_sum: UInt64 = 0
    var warmup_sink: UInt64 = 0
    var t0: UInt64 = 0

    for f in range(WARMUP + FRAMES):
        if f == WARMUP:
            t0 = h.clock_ns_fn()
        _ = ecs_advance_epoch(w)
        var cur_ep = w.change_epoch

        # 1. Move 5% rotating batch (2,500 entities) with alive/generation check and mark 8-wide ECS tiles dirty
        var base = (f % 20) * BATCH
        for i in range(BATCH):
            var e = ents[unsafe_offset=base + i]
            if ecs_is_alive(w, e):
                var rec = ents_tbl[unsafe_offset=Int(entity_index(e))]
                var s = rec.slab_ptr
                var r = Int(rec.row_in_slab)
                slab_col_f32(s, COL_LOCAL_X)[unsafe_offset=r] += Float32(0.05)
                slab_col_f32(s, COL_LOCAL_Y)[unsafe_offset=r] -= Float32(0.03)
                slab_col_f32(s, COL_LOCAL_Z)[unsafe_offset=r] += Float32(0.04)
                slab_mark_row_epoch(s, r, cur_ep, DIRTY_CH_XFORM)

        # 2. Incremental dirty-tile sync into SpatialGrid via hardware CTZ (skips 95% clean tiles!)
        query_refresh_cache(qc_sp, w.archetypes(), Int(w.archetype_count), w.archetype_generation)
        for mi in range(Int(qc_sp.match_count)):
            var arch = w.archetypes()[unsafe_offset=Int(sp_matches[unsafe_offset=mi])]
            var s_ptrs = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))
            for si in range(Int(arch.slab_count)):
                var s_addr = s_ptrs[unsafe_offset=si]
                var hdr = slab_header(s_addr)
                var dmask = hdr[].dirty_pos.changed_sim_mask
                if dmask == 0:
                    continue
                hdr[].dirty_pos.clear_sim()
                var n_ent = Int(hdr[].entity_count)
                var lx = slab_col_f32(s_addr, COL_LOCAL_X)
                var ly = slab_col_f32(s_addr, COL_LOCAL_Y)
                var lz = slab_col_f32(s_addr, COL_LOCAL_Z)
                var he_pv = ecs_arch_planar_view[BenchHalfExtent](arch, s_addr, c_he)
                var sl_pv = ecs_arch_planar_view[BenchSpatialSlot](arch, s_addr, c_sl)
                var hex = he_pv.col_f32(0)
                var hey = he_pv.col_f32(1)
                var hez = he_pv.col_f32(2)
                var sl_col = sl_pv.col_u32(0)
                while dmask != 0:
                    var tile = pop_next_dirty_tile(dmask)
                    var start = tile * TILE_WIDTH
                    var end = min(start + TILE_WIDTH, n_ent)
                    for r in range(start, end):
                        var px = lx[unsafe_offset=r]
                        var py = ly[unsafe_offset=r]
                        var pz = lz[unsafe_offset=r]
                        var hx = hex[unsafe_offset=r]
                        var hy = hey[unsafe_offset=r]
                        var hz = hez[unsafe_offset=r]
                        var sl = sl_col[unsafe_offset=r]
                        _ = spatial_update_slot(
                            grid, sl,
                            px - hx, py - hy, pz - hz,
                            px + hx, py + hy, pz + hz,
                        )

        # 3. Execute 2,000 deterministic 4x4x4 AABB overlap queries via packed 32B Aabb32 SpatialGrid
        for q in range(N_QUERIES):
            var x0 = q_xyz[unsafe_offset=q * 3 + 0]
            var y0 = q_xyz[unsafe_offset=q * 3 + 1]
            var z0 = q_xyz[unsafe_offset=q * 3 + 2]
            var cnt = spatial_query_aabb_simd(
                grid, x0, y0, z0, x0 + Float32(4.0), y0 + Float32(4.0), z0 + Float32(4.0),
                out_ids, MAX_OUT,
            )
            if f >= WARMUP:
                total_overlaps += UInt64(cnt)
                var qx: UInt64 = 0
                for k in range(Int(cnt)):
                    var uid = out_ids[unsafe_offset=k]
                    id_sum += uid
                    qx ^= uid
                xor_sum += qx
            else:
                warmup_sink += UInt64(cnt)

    var avg = (h.clock_ns_fn() - t0) // UInt64(FRAMES)
    h.free_fn(out_mem, MAX_OUT * 8)
    h.free_fn(q_mem, N_QUERIES * 12)
    h.free_fn(ent_mem, N * 8)
    spatial_destroy(grid, h.free_fn)
    ecs_world_destroy(w, h.free_fn)

    if warmup_sink == 0 or total_overlaps == 0:
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, -4.0)
        return -4

    if out_counts_raw != 0:
        var counts = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_counts_raw))
        counts[unsafe_offset=0] = total_overlaps
        counts[unsafe_offset=1] = id_sum
        counts[unsafe_offset=2] = xor_sum
    var chk = Float64(total_overlaps) + Float64(id_sum) + Float64(xor_sum)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, chk)
    return 0


# =========================================================================
# Benchmark 23: Skeletal Hierarchy Skinning (2,000 Rigs x 64 Bones + Frustum)
# =========================================================================
@export("mb_23_skeletal_hierarchy_skinning_2k_rigs")
def mb_23_skeletal_hierarchy_skinning_2k_rigs(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    comptime N_RIGS = 2000
    comptime N_BONES = 64
    comptime WARMUP = 5
    comptime FRAMES = 50
    comptime INV_SQRT2: Float32 = 0.7071067811865475244

    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var skel = SkeletonAsset.empty()
    var clip = AnimClipAsset.empty()
    var pool = AnimRigPool.empty()
    if not skeleton_init(skel, h.alloc_fn, N_BONES):
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, 0, -1.0)
        return -1
    if not anim_clip_init(clip, h.alloc_fn, N_BONES, 2, Float32(1.0), True):
        skeleton_destroy(skel, h.free_fn)
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, 0, -2.0)
        return -2
    if not anim_pool_init(pool, h.alloc_fn, N_RIGS, N_BONES):
        anim_clip_destroy(clip, h.free_fn)
        skeleton_destroy(skel, h.free_fn)
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, 0, -3.0)
        return -3

    # Build identical 64-bone topological skeleton (depth 8..11) + leaf map
    var par_mem = h.alloc_fn(N_BONES * 2, 64).value()
    var leaf_mem = h.alloc_fn(N_BONES, 64).value()
    var parent = Pointer[Int16, MutUntrackedOrigin](unsafe_from_address=Int(par_mem))
    var is_leaf = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(leaf_mem))

    parent[unsafe_offset=0] = -1
    for b in range(1, 12):
        parent[unsafe_offset=b] = Int16(b - 1)
    parent[unsafe_offset=12] = 5
    for b in range(13, 16):
        parent[unsafe_offset=b] = Int16(b - 1)
    for fg in range(5):
        var base_b = 16 + fg * 2
        parent[unsafe_offset=base_b] = 15
        parent[unsafe_offset=base_b + 1] = Int16(base_b)
    parent[unsafe_offset=26] = 5
    for b in range(27, 30):
        parent[unsafe_offset=b] = Int16(b - 1)
    for fg in range(5):
        var base_b = 30 + fg * 2
        parent[unsafe_offset=base_b] = 29
        parent[unsafe_offset=base_b + 1] = Int16(base_b)
    parent[unsafe_offset=40] = 0
    for b in range(41, 48):
        parent[unsafe_offset=b] = Int16(b - 1)
    parent[unsafe_offset=48] = 0
    for b in range(49, 56):
        parent[unsafe_offset=b] = Int16(b - 1)
    parent[unsafe_offset=56] = 2
    for b in range(57, 64):
        parent[unsafe_offset=b] = Int16(b - 1)

    for b in range(N_BONES):
        is_leaf[unsafe_offset=b] = 1
    for b in range(1, N_BONES):
        is_leaf[unsafe_offset=Int(parent[unsafe_offset=b])] = 0

    for b in range(N_BONES):
        var p0x: Float32 = 0.0
        var p0y: Float32 = 0.0
        var p0z: Float32 = 0.0
        var p1x: Float32 = 0.1
        var p1y: Float32 = 0.05
        var p1z: Float32 = -0.05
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
        var s1y = Float32(1.0)
        var s1z = Float32(1.0) - Float32(b & 3) * Float32(0.005)

        _ = skeleton_set_bone(skel, b, parent[unsafe_offset=b], p0x, p0y, p0z, qx0, qy0, qz0, qw0, 1.0, 1.0, 1.0)
        _ = anim_clip_set_keyframe(clip, 0, b, p0x, p0y, p0z, qx0, qy0, qz0, qw0, 1.0, 1.0, 1.0)
        _ = anim_clip_set_keyframe(clip, 1, b, p1x, p1y, p1z, qx1, qy1, qz1, qw1, s1x, s1y, s1z)

    for i in range(N_RIGS):
        var cx: Float32 = 0.0
        var cy: Float32 = 0.0
        var cz: Float32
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

    var palettes = anim_pool_palettes(pool)
    var last_vis: UInt32 = 0
    var frame_sink: Float64 = 0.0
    var t0: UInt64 = 0
    for f in range(WARMUP + FRAMES):
        if f == WARMUP:
            t0 = h.clock_ns_fn()
        anim_advance_times_simd(pool, Float32(0.016))
        var vis = anim_cull_rigs_frustum_simd(pool, frustum)
        last_vis = anim_evaluate_visible_rigs_simd(pool, skel, clip, palettes)
        if vis != last_vis:
            last_vis = 0
        elif last_vis > 0:
            frame_sink += Float64(palettes[unsafe_offset=Int(last_vis - 1) * N_BONES + 63].c3x)

    var avg = (h.clock_ns_fn() - t0) // UInt64(FRAMES)

    var chk: Float64 = 0.0
    for r in range(Int(last_vis)):
        var rbase = r * N_BONES
        for b in range(N_BONES):
            if is_leaf[unsafe_offset=b] != 0:
                var m = palettes[unsafe_offset=rbase + b]
                chk += Float64(m.c0x) + Float64(m.c1y) + Float64(m.c2z) + Float64(m.c3x)

    h.free_fn(par_mem, N_BONES * 2)
    h.free_fn(leaf_mem, N_BONES)
    anim_pool_destroy(pool, h.free_fn)
    anim_clip_destroy(clip, h.free_fn)
    skeleton_destroy(skel, h.free_fn)

    if last_vis != 1200 or frame_sink == -1e30:
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, -Float64(last_vis))
        return -4

    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, chk)
    return 0


# =========================================================================
# Benchmark 24: ECS-to-GPU Scene Mirror (100k Renderables, 2% Move + 200 Churn)
# =========================================================================
@export("mb_24_ecs_to_gpu_scene_mirror_100k")
def mb_24_ecs_to_gpu_scene_mirror_100k(
    host_raw: UInt64, out_ns_raw: UInt64, out_chk_raw: UInt64, out_bytes_raw: UInt64
) abi("C") -> Int32:
    comptime N_PERSIST = 99900
    comptime N_CHURN = 100
    comptime MUT_BATCH = 2000
    comptime WARMUP = 5
    comptime FRAMES = 50
    comptime RING_CAP = 4096
    comptime assert size_of[DirtyXformPacket]() == 80

    var h = Pointer[BenchHost, MutUntrackedOrigin](unsafe_from_address=Int(host_raw))[]
    var w = EcsWorld.empty()
    _ = ecs_world_init(w, h.alloc_fn, 0, 131072, h.free_fn)

    var persist_mask = COMP_WORLD | COMP_RENDER
    var transient_mask = COMP_WORLD | COMP_RENDER | tag_bit(0)

    var p_ent_mem = h.alloc_fn(N_PERSIST * 8, 64).value()
    var t_ent_mem = h.alloc_fn(N_CHURN * 8, 64).value()
    var persist = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(p_ent_mem))
    var transient = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(t_ent_mem))

    var spawned = ecs_spawn_batch_from_buffers(
        w, h.alloc_fn, h.free_fn, N_PERSIST, persist_mask, 0, 0, UInt64(Int(p_ent_mem)),
    )
    if spawned != N_PERSIST:
        h.free_fn(p_ent_mem, N_PERSIST * 8)
        h.free_fn(t_ent_mem, N_CHURN * 8)
        ecs_world_destroy(w, h.free_fn)
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, 0, -1.0)
        return -1

    # Initialize persistent renderable columns identically to Flecs & Bevy
    var ents_tbl = w.entities()
    for i in range(N_PERSIST):
        var rec = ents_tbl[unsafe_offset=Int(entity_index(persist[unsafe_offset=i]))]
        var s = rec.slab_ptr
        var r = Int(rec.row_in_slab)
        slab_col_f32(s, COL_WORLD_X)[unsafe_offset=r] = Float32(i) * 0.01
        slab_col_f32(s, COL_WORLD_Y)[unsafe_offset=r] = Float32(i & 255) * 0.1
        slab_col_f32(s, COL_WORLD_Z)[unsafe_offset=r] = Float32(i >> 8) * 0.1
        slab_col_f32(s, COL_YAW)[unsafe_offset=r] = Float32(i & 1023) * 0.006
        slab_col_f32(s, COL_SCALE_X)[unsafe_offset=r] = 1.0 + Float32(i & 7) * 0.05
        slab_col_f32(s, COL_SCALE_Y)[unsafe_offset=r] = 1.0
        slab_col_f32(s, COL_SCALE_Z)[unsafe_offset=r] = 1.0 + Float32((i >> 3) & 7) * 0.05
        slab_col_u32(s, COL_PACKED_META)[unsafe_offset=r] = pack_render_meta(UInt32(i & 63), UInt32(i & 15))

    # Spawn 100 transient renderables (allocates 32-bit gpu_slots 99900..99999 > 65535!)
    for j in range(N_CHURN):
        var idx = N_PERSIST + j
        var e = ecs_spawn_archetype(
            w, h.alloc_fn, h.free_fn, transient_mask, 0, INVALID_ENTITY,
            Float32(idx) * 0.01, Float32(idx & 255) * 0.1, Float32(idx >> 8) * 0.1,
            0.0, 0.0, 0.0,
            1.0 + Float32(idx & 7) * 0.05, 1.0, 1.0 + Float32((idx >> 3) & 7) * 0.05,
            Float32(idx & 1023) * 0.006, UInt32(idx & 63),
        )
        var rec = ents_tbl[unsafe_offset=Int(entity_index(e))]
        slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)] = pack_render_meta(
            UInt32(idx & 63), UInt32(idx & 15),
        )
        transient[unsafe_offset=j] = e

    # Double-buffered UploadRing[2] (FRAMES_IN_FLIGHT = 2, 4096 * 80B = 320 KiB each)
    var ring_bytes = RING_CAP * size_of[DirtyXformPacket]()
    var ring0_mem = h.alloc_fn(UInt64(ring_bytes), 64).value()
    var ring1_mem = h.alloc_fn(UInt64(ring_bytes), 64).value()
    var ring0 = Pointer[DirtyXformPacket, MutUntrackedOrigin](unsafe_from_address=Int(ring0_mem))
    var ring1 = Pointer[DirtyXformPacket, MutUntrackedOrigin](unsafe_from_address=Int(ring1_mem))

    # Initial full flush so all 100,000 renderables start clean
    while rhi_pack_dirty_xform_packets(w.archetypes(), Int(w.archetype_count), ring0, RING_CAP, w.max_entities) > 0:
        pass

    var count0: UInt32 = 0
    var count1: UInt32 = 0
    var total_emitted: UInt64 = 0
    var t0: UInt64 = 0

    for f in range(WARMUP + FRAMES):
        if f == WARMUP:
            t0 = h.clock_ns_fn()
        _ = ecs_advance_epoch(w)
        var cur_ep = w.change_epoch

        # 1. Mutate 2% persistent entities (2,000 rotating 8-aligned batch) with alive/generation check
        var base = (f % 49) * MUT_BATCH
        for k in range(MUT_BATCH):
            var e = persist[unsafe_offset=base + k]
            if ecs_is_alive(w, e):
                var rec = ents_tbl[unsafe_offset=Int(entity_index(e))]
                var s = rec.slab_ptr
                var r = Int(rec.row_in_slab)
                var wx = slab_col_f32(s, COL_WORLD_X)
                var wy = slab_col_f32(s, COL_WORLD_Y)
                var wz = slab_col_f32(s, COL_WORLD_Z)
                var yw = slab_col_f32(s, COL_YAW)
                wx[unsafe_offset=r] += Float32(0.05)
                wy[unsafe_offset=r] -= Float32(0.02)
                wz[unsafe_offset=r] += Float32(0.03)
                yw[unsafe_offset=r] += Float32(0.015)
                slab_mark_row_epoch(s, r, cur_ep, DIRTY_CH_XFORM)

        # 2. Despawn 100 & respawn 100 transient renderables (32-bit gpu_slot churn)
        for j in range(N_CHURN):
            _ = ecs_despawn(w, transient[unsafe_offset=j])
        for j in range(N_CHURN):
            var idx = N_PERSIST + j
            var e = ecs_spawn_archetype(
                w, h.alloc_fn, h.free_fn, transient_mask, 0, INVALID_ENTITY,
                Float32(idx) * 0.01 + Float32(f + 1) * 0.1,
                Float32(idx & 255) * 0.1,
                Float32(idx >> 8) * 0.1,
                0.0, 0.0, 0.0,
                1.0 + Float32(idx & 7) * 0.05, 1.0, 1.0 + Float32((idx >> 3) & 7) * 0.05,
                Float32((idx + f) & 1023) * 0.006, UInt32(idx & 63),
            )
            var rec = ents_tbl[unsafe_offset=Int(entity_index(e))]
            slab_col_u32(rec.slab_ptr, COL_PACKED_META)[unsafe_offset=Int(rec.row_in_slab)] = pack_render_meta(
                UInt32(idx & 63), UInt32(idx & 15),
            )
            transient[unsafe_offset=j] = e

        # 3. Extract/pack all dirty renderables sequentially write-only into UploadRing[f & 1]
        var dst = ring0 if (f & 1) == 0 else ring1
        var emitted = rhi_pack_dirty_xform_packets(
            w.archetypes(), Int(w.archetype_count), dst, RING_CAP, w.max_entities,
        )
        if (f & 1) == 0:
            count0 = emitted
        else:
            count1 = emitted
        if f >= WARMUP:
            total_emitted += UInt64(emitted)

    var avg = (h.clock_ns_fn() - t0) // UInt64(FRAMES)

    var chk: Float64 = 0.0
    for i in range(Int(count0)):
        var p = ring0[unsafe_offset=i]
        chk += Float64(p.c0x) + Float64(p.c2z) + Float64(p.c3x)
    for i in range(Int(count1)):
        var p = ring1[unsafe_offset=i]
        chk += Float64(p.c0x) + Float64(p.c2z) + Float64(p.c3x)

    h.free_fn(ring0_mem, UInt64(ring_bytes))
    h.free_fn(ring1_mem, UInt64(ring_bytes))
    h.free_fn(p_ent_mem, N_PERSIST * 8)
    h.free_fn(t_ent_mem, N_CHURN * 8)
    ecs_world_destroy(w, h.free_fn)

    if total_emitted != UInt64(FRAMES * 2100) or count0 != 2100 or count1 != 2100:
        _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, -Float64(total_emitted), 0)
        return -2

    var pkts_per_frame = total_emitted // UInt64(FRAMES)
    _write_out(out_ns_raw, out_chk_raw, out_bytes_raw, avg, chk, pkts_per_frame * 80)
    return 0
