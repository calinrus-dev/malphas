"""PAL-backed W=8 SIMD batched character rig pool and frustum-culled bone palette evaluator."""

from std.memory import OpaquePointer
from std.sys import size_of
from math.vec import TILE_WIDTH, TileF32
from math.xform import (
    AabbTile,
    FrustumSIMD,
    Mat3x4,
    Mat3x4Tile,
    QuatTile,
    TileI32,
    frustum_test_aabb_tile,
    mat3x4_mul_tile,
    quat_nlerp_tile,
    quat_to_mat3x4_tile,
)
from .types import AnimAllocFn, AnimFreeFn


@always_inline
def _align64(n: UInt64) -> UInt64:
    return (n + 63) & ~UInt64(63)


@always_inline
def _round_4k(n: UInt64) -> UInt64:
    return (n + 4095) & ~UInt64(4095)


@always_inline
def _zero_u64_bytes(addr: UInt64, n_bytes: UInt64):
    var p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(addr))
    var words = Int(n_bytes >> 3)
    for i in range(words):
        p[unsafe_offset=i] = 0


@always_inline
def _floor_tile(x: TileF32) -> TileF32:
    var i = x.cast[DType.int32]().cast[DType.float32]()
    return i.gt(x).select(i - TileF32(1.0), i)


@fieldwise_init
struct SkeletonAsset(TrivialRegisterPassable):
    """
    PAL-backed topological skeleton hierarchy (parent_idx < bone_idx, -1 for root)
    with 64B-aligned bind-pose TRS SoA arrays. Never represented as ECS entities.
    """
    var base_ptr: UInt64
    var base_bytes: UInt64
    var parent_idx_ptr: UInt64  # Int16[bone_count]
    var bind_base_ptr: UInt64   # 10 cols: 0..2 pos, 3..6 rot(xyzw), 7..9 scale
    var bind_col_stride: UInt64
    var bone_count: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0)

    @always_inline
    def bind_col(self, col: Int) -> Pointer[Float32, MutUntrackedOrigin]:
        return Pointer[Float32, MutUntrackedOrigin](
            unsafe_from_address=Int(self.bind_base_ptr + UInt64(col) * self.bind_col_stride)
        )


def skeleton_init(
    mut skel: SkeletonAsset,
    alloc_fn: AnimAllocFn,
    bone_count: Int,
) -> Bool:
    """Allocates a PAL-backed SkeletonAsset initialized to root identity bind poses."""
    skel = SkeletonAsset.empty()
    if bone_count <= 0 or bone_count > 32767:
        return False

    var p_bytes = _align64(UInt64(bone_count * 2))
    var col_stride = _align64(UInt64(bone_count * 4))
    var total_bytes = _round_4k(p_bytes + col_stride * 10)
    var mem_opt = alloc_fn(total_bytes, 64)
    if not mem_opt:
        return False

    var base = UInt64(Int(mem_opt.value()))
    _zero_u64_bytes(base, total_bytes)

    var parents = Pointer[Int16, MutUntrackedOrigin](unsafe_from_address=Int(base))
    for b in range(bone_count):
        parents[unsafe_offset=b] = Int16(-1)

    skel = SkeletonAsset(base, total_bytes, base, base + p_bytes, col_stride, UInt32(bone_count))
    var qw = skel.bind_col(6)
    var sx = skel.bind_col(7); var sy = skel.bind_col(8); var sz = skel.bind_col(9)
    for b in range(bone_count):
        qw[unsafe_offset=b] = 1.0
        sx[unsafe_offset=b] = 1.0
        sy[unsafe_offset=b] = 1.0
        sz[unsafe_offset=b] = 1.0
    return True


def skeleton_destroy(mut skel: SkeletonAsset, free_fn: AnimFreeFn):
    if skel.base_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(skel.base_ptr)), skel.base_bytes)
    skel = SkeletonAsset.empty()


def skeleton_set_bone(
    mut skel: SkeletonAsset,
    bone_idx: Int,
    parent_idx: Int16,
    px: Float32, py: Float32, pz: Float32,
    qx: Float32, qy: Float32, qz: Float32, qw: Float32,
    sx: Float32 = 1.0, sy: Float32 = 1.0, sz: Float32 = 1.0,
) -> Bool:
    """Sets bone topological parent (-1 <= parent < bone) and bind TRS."""
    if skel.base_ptr == 0 or bone_idx < 0 or bone_idx >= Int(skel.bone_count):
        return False
    if Int(parent_idx) < -1 or Int(parent_idx) >= bone_idx:
        return False

    Pointer[Int16, MutUntrackedOrigin](unsafe_from_address=Int(skel.parent_idx_ptr))[unsafe_offset=bone_idx] = parent_idx
    skel.bind_col(0)[unsafe_offset=bone_idx] = px
    skel.bind_col(1)[unsafe_offset=bone_idx] = py
    skel.bind_col(2)[unsafe_offset=bone_idx] = pz
    skel.bind_col(3)[unsafe_offset=bone_idx] = qx
    skel.bind_col(4)[unsafe_offset=bone_idx] = qy
    skel.bind_col(5)[unsafe_offset=bone_idx] = qz
    skel.bind_col(6)[unsafe_offset=bone_idx] = qw
    skel.bind_col(7)[unsafe_offset=bone_idx] = sx
    skel.bind_col(8)[unsafe_offset=bone_idx] = sy
    skel.bind_col(9)[unsafe_offset=bone_idx] = sz
    return True


@fieldwise_init
struct AnimClipAsset(TrivialRegisterPassable):
    """
    PAL-backed multi-keyframe (default 2-keyframe) SoA animation clip.
    Channels 0..2 = pos(xyz), 3..6 = rot(xyzw), 7..9 = scale(xyz), indexed [kf * kf_stride + bone].
    """
    var base_ptr: UInt64
    var base_bytes: UInt64
    var ch_stride_bytes: UInt64
    var bone_count: UInt32
    var keyframe_count: UInt32
    var kf_stride_floats: UInt32
    var looping: UInt32
    var duration: Float32
    var inv_duration: Float32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 1, 1.0, 1.0)

    @always_inline
    def ch_ptr(self, ch: Int) -> Pointer[Float32, MutUntrackedOrigin]:
        return Pointer[Float32, MutUntrackedOrigin](
            unsafe_from_address=Int(self.base_ptr + UInt64(ch) * self.ch_stride_bytes)
        )


def anim_clip_init(
    mut clip: AnimClipAsset,
    alloc_fn: AnimAllocFn,
    bone_count: Int,
    keyframe_count: Int = 2,
    duration: Float32 = 1.0,
    looping: Bool = True,
) -> Bool:
    """Allocates a PAL-backed SoA AnimClipAsset initialized to identity keyframes."""
    clip = AnimClipAsset.empty()
    if bone_count <= 0 or keyframe_count < 2 or duration <= 0.0:
        return False

    var kf_stride = (bone_count + 15) & ~15
    var ch_bytes = _align64(UInt64(keyframe_count) * UInt64(kf_stride) * 4)
    var total_bytes = _round_4k(ch_bytes * 10)
    var mem_opt = alloc_fn(total_bytes, 64)
    if not mem_opt:
        return False

    var base = UInt64(Int(mem_opt.value()))
    _zero_u64_bytes(base, total_bytes)

    clip = AnimClipAsset(
        base, total_bytes, ch_bytes,
        UInt32(bone_count), UInt32(keyframe_count), UInt32(kf_stride),
        UInt32(1 if looping else 0), duration, Float32(1.0) / duration,
    )
    var qw = clip.ch_ptr(6)
    var sx = clip.ch_ptr(7); var sy = clip.ch_ptr(8); var sz = clip.ch_ptr(9)
    for k in range(keyframe_count):
        var kb = k * kf_stride
        for b in range(bone_count):
            var o = kb + b
            qw[unsafe_offset=o] = 1.0
            sx[unsafe_offset=o] = 1.0
            sy[unsafe_offset=o] = 1.0
            sz[unsafe_offset=o] = 1.0
    return True


def anim_clip_destroy(mut clip: AnimClipAsset, free_fn: AnimFreeFn):
    if clip.base_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(clip.base_ptr)), clip.base_bytes)
    clip = AnimClipAsset.empty()


def anim_clip_set_keyframe(
    mut clip: AnimClipAsset,
    kf_idx: Int,
    bone_idx: Int,
    px: Float32, py: Float32, pz: Float32,
    qx: Float32, qy: Float32, qz: Float32, qw: Float32,
    sx: Float32 = 1.0, sy: Float32 = 1.0, sz: Float32 = 1.0,
) -> Bool:
    if (
        clip.base_ptr == 0
        or kf_idx < 0 or kf_idx >= Int(clip.keyframe_count)
        or bone_idx < 0 or bone_idx >= Int(clip.bone_count)
    ):
        return False
    var o = kf_idx * Int(clip.kf_stride_floats) + bone_idx
    clip.ch_ptr(0)[unsafe_offset=o] = px
    clip.ch_ptr(1)[unsafe_offset=o] = py
    clip.ch_ptr(2)[unsafe_offset=o] = pz
    clip.ch_ptr(3)[unsafe_offset=o] = qx
    clip.ch_ptr(4)[unsafe_offset=o] = qy
    clip.ch_ptr(5)[unsafe_offset=o] = qz
    clip.ch_ptr(6)[unsafe_offset=o] = qw
    clip.ch_ptr(7)[unsafe_offset=o] = sx
    clip.ch_ptr(8)[unsafe_offset=o] = sy
    clip.ch_ptr(9)[unsafe_offset=o] = sz
    return True


@fieldwise_init
struct AnimRigPool(TrivialRegisterPassable):
    """
    PAL-backed BoneStreamArena: SoA character rig pool (rig_time, rig_clip_id,
    rig_aabb_min/max, rig_visible bitmask) + L1 scratch + 64B-aligned Mat3x4 BonePaletteArena.
    """
    var base_ptr: UInt64
    var base_bytes: UInt64
    var rig_time_ptr: UInt64          # Float32[rig_cap]
    var rig_aabb_base_ptr: UInt64     # 6 cols Float32[rig_cap]: min_xyz, max_xyz
    var rig_col_stride: UInt64
    var rig_clip_id_ptr: UInt64       # UInt32[rig_cap]
    var rig_visible_bits_ptr: UInt64  # UInt64[(rig_cap + 63) // 64]
    var visible_indices_ptr: UInt64   # UInt32[rig_cap]
    var rig_palette_slot_ptr: UInt64  # Int32[rig_cap] (-1 if culled, else compacted slot)
    var scratch_world_ptr: UInt64     # Mat3x4Tile[max_bones] (L1-resident 8-rig batch scratch)
    var palette_arena_ptr: UInt64     # Mat3x4[rig_cap * max_bones] (48B/bone write-only output)

    var rig_capacity: UInt32
    var rig_count: UInt32
    var max_bones: UInt32
    var visible_count: UInt32
    var visible_words: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

    @always_inline
    def aabb_col(self, col: Int) -> Pointer[Float32, MutUntrackedOrigin]:
        return Pointer[Float32, MutUntrackedOrigin](
            unsafe_from_address=Int(self.rig_aabb_base_ptr + UInt64(col) * self.rig_col_stride)
        )


def anim_pool_init(
    mut pool: AnimRigPool,
    alloc_fn: AnimAllocFn,
    max_rigs: Int,
    max_bones: Int = 64,
) -> Bool:
    """Initializes AnimRigPool + BonePaletteArena with a single 64B-aligned PAL allocation."""
    pool = AnimRigPool.empty()
    if max_rigs <= 0 or max_bones <= 0:
        return False

    var cap = (max(max_rigs, TILE_WIDTH) + TILE_WIDTH - 1) & ~(TILE_WIDTH - 1)
    var vis_words = (cap + 63) >> 6
    var col_stride = _align64(UInt64(cap * 4))

    var off: UInt64 = 0
    var time_off = off; off += col_stride
    var aabb_off = off; off += col_stride * 6
    var clip_off = off; off += col_stride
    var vis_bits_off = off; off += _align64(UInt64(vis_words * 8))
    var vis_idx_off = off; off += col_stride
    var pal_slot_off = off; off += col_stride
    var scratch_off = off; off += _align64(UInt64(max_bones) * UInt64(size_of[Mat3x4Tile]()))
    var palette_off = off; off += _align64(UInt64(cap) * UInt64(max_bones) * UInt64(size_of[Mat3x4]()))

    var total_bytes = _round_4k(off)
    var mem_opt = alloc_fn(total_bytes, 64)
    if not mem_opt:
        return False

    var base = UInt64(Int(mem_opt.value()))
    _zero_u64_bytes(base, total_bytes)

    var pal_slots = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(base + pal_slot_off))
    for i in range(cap):
        pal_slots[unsafe_offset=i] = -1

    pool = AnimRigPool(
        base, total_bytes,
        base + time_off, base + aabb_off, col_stride,
        base + clip_off, base + vis_bits_off, base + vis_idx_off,
        base + pal_slot_off, base + scratch_off, base + palette_off,
        UInt32(cap), 0, UInt32(max_bones), 0, UInt32(vis_words),
    )
    return True


def anim_pool_destroy(mut pool: AnimRigPool, free_fn: AnimFreeFn):
    if pool.base_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(pool.base_ptr)), pool.base_bytes)
    pool = AnimRigPool.empty()


def anim_pool_set_rig(
    mut pool: AnimRigPool,
    rig_idx: Int,
    time: Float32,
    clip_id: UInt32,
    min_x: Float32, min_y: Float32, min_z: Float32,
    max_x: Float32, max_y: Float32, max_z: Float32,
) -> Bool:
    if pool.base_ptr == 0 or rig_idx < 0 or rig_idx >= Int(pool.rig_capacity):
        return False
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pool.rig_time_ptr))[unsafe_offset=rig_idx] = time
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(pool.rig_clip_id_ptr))[unsafe_offset=rig_idx] = clip_id
    pool.aabb_col(0)[unsafe_offset=rig_idx] = min_x
    pool.aabb_col(1)[unsafe_offset=rig_idx] = min_y
    pool.aabb_col(2)[unsafe_offset=rig_idx] = min_z
    pool.aabb_col(3)[unsafe_offset=rig_idx] = max_x
    pool.aabb_col(4)[unsafe_offset=rig_idx] = max_y
    pool.aabb_col(5)[unsafe_offset=rig_idx] = max_z
    if UInt32(rig_idx + 1) > pool.rig_count:
        pool.rig_count = UInt32(rig_idx + 1)
    return True


def anim_pool_set_rig_count(mut pool: AnimRigPool, count: Int):
    if count <= 0:
        pool.rig_count = 0
    elif UInt32(count) <= pool.rig_capacity:
        pool.rig_count = UInt32(count)


@always_inline
def anim_pool_palettes(pool: AnimRigPool) -> Pointer[Mat3x4, MutUntrackedOrigin]:
    return Pointer[Mat3x4, MutUntrackedOrigin](unsafe_from_address=Int(pool.palette_arena_ptr))


@always_inline
def anim_rig_is_visible(pool: AnimRigPool, rig_idx: Int) -> Bool:
    if pool.base_ptr == 0 or rig_idx < 0 or rig_idx >= Int(pool.rig_count):
        return False
    var bits = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(pool.rig_visible_bits_ptr))
    return ((bits[unsafe_offset=rig_idx >> 6] >> UInt64(rig_idx & 63)) & 1) != 0


@always_inline
def anim_rig_palette_slot(pool: AnimRigPool, rig_idx: Int) -> Int32:
    if pool.base_ptr == 0 or rig_idx < 0 or rig_idx >= Int(pool.rig_count):
        return -1
    return Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(pool.rig_palette_slot_ptr))[unsafe_offset=rig_idx]


def anim_advance_times_simd(mut pool: AnimRigPool, dt: Float32, loop_period_s: Float32 = 0.0):
    """Advances rig_time for all active rigs 8-wide in AVX2 SIMD. Pass the looping clip's duration as
    `loop_period_s` to keep the clocks in one cycle: an unbounded Float32 clock stops advancing."""
    if pool.base_ptr == 0 or pool.rig_count == 0:
        return
    var times = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pool.rig_time_ptr))
    var n_tiles = (Int(pool.rig_count) + TILE_WIDTH - 1) >> 3
    var vdt = TileF32(dt)
    for t in range(n_tiles):
        var o = t * TILE_WIDTH
        var next = times.unsafe_load[width=TILE_WIDTH](o) + vdt
        if loop_period_s > 0.0:
            next -= _floor_tile(next / TileF32(loop_period_s)) * TileF32(loop_period_s)
        times.unsafe_store(o, next)


def anim_cull_rigs_frustum_simd(mut pool: AnimRigPool, frustum: FrustumSIMD) -> UInt32:
    """
    8-wide SIMD frustum culling over AnimRigPool SoA AABBs.
    Populates rig_visible_bits bitmask, visible_indices list, and rig_palette_slot map.
    """
    if pool.base_ptr == 0 or pool.rig_count == 0:
        pool.visible_count = 0
        return 0

    var n_rigs = Int(pool.rig_count)
    var vis_bits = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(pool.rig_visible_bits_ptr))
    var vis_idx = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(pool.visible_indices_ptr))
    var pal_slot = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(pool.rig_palette_slot_ptr))
    for w in range(Int(pool.visible_words)):
        vis_bits[unsafe_offset=w] = 0

    var c0 = pool.aabb_col(0); var c1 = pool.aabb_col(1); var c2 = pool.aabb_col(2)
    var c3 = pool.aabb_col(3); var c4 = pool.aabb_col(4); var c5 = pool.aabb_col(5)
    var vis_cnt = 0
    var base = 0
    while base < n_rigs:
        var aabb = AabbTile(
            c0.unsafe_load[width=TILE_WIDTH](base), c1.unsafe_load[width=TILE_WIDTH](base),
            c2.unsafe_load[width=TILE_WIDTH](base), c3.unsafe_load[width=TILE_WIDTH](base),
            c4.unsafe_load[width=TILE_WIDTH](base), c5.unsafe_load[width=TILE_WIDTH](base),
        )
        var mask = frustum_test_aabb_tile(frustum, aabb)
        var lim = min(TILE_WIDTH, n_rigs - base)
        var word_bits: UInt64 = 0
        for lane in range(lim):
            var r = base + lane
            if mask[lane]:
                word_bits |= UInt64(1) << UInt64(r & 63)
                vis_idx[unsafe_offset=vis_cnt] = UInt32(r)
                pal_slot[unsafe_offset=r] = Int32(vis_cnt)
                vis_cnt += 1
            else:
                pal_slot[unsafe_offset=r] = -1
        vis_bits[unsafe_offset=base >> 6] |= word_bits
        base += TILE_WIDTH

    pool.visible_count = UInt32(vis_cnt)
    return UInt32(vis_cnt)


@always_inline
def _gather_kf_8(
    ch: Pointer[Float32, MutUntrackedOrigin],
    kf_idx: TileI32,
    kf_stride: Int,
    bone: Int,
) -> TileF32:
    return TileF32(
        ch[unsafe_offset=Int(kf_idx[0]) * kf_stride + bone],
        ch[unsafe_offset=Int(kf_idx[1]) * kf_stride + bone],
        ch[unsafe_offset=Int(kf_idx[2]) * kf_stride + bone],
        ch[unsafe_offset=Int(kf_idx[3]) * kf_stride + bone],
        ch[unsafe_offset=Int(kf_idx[4]) * kf_stride + bone],
        ch[unsafe_offset=Int(kf_idx[5]) * kf_stride + bone],
        ch[unsafe_offset=Int(kf_idx[6]) * kf_stride + bone],
        ch[unsafe_offset=Int(kf_idx[7]) * kf_stride + bone],
    )


def anim_evaluate_visible_rigs_simd(
    mut pool: AnimRigPool,
    skel: SkeletonAsset,
    clip: AnimClipAsset,
    out_palettes_ptr: Pointer[Mat3x4, MutUntrackedOrigin],
) -> UInt32:
    """
    Evaluates all frustum-visible rigs 8 at a time (W=8 SIMD across rigs) in topological
    bone order 0..bone_count-1:
      keyframe sample -> shortest-path quat_nlerp_tile + pos/scale lerp
      -> quat_to_mat3x4_tile -> mat3x4_mul_tile(parent_world, local)
      -> strictly sequential write-only Mat3x4 palette emission.
    Returns evaluated visible rig count.
    """
    var n_vis = Int(pool.visible_count)
    var n_bones = Int(skel.bone_count)
    if (
        pool.base_ptr == 0 or skel.base_ptr == 0 or clip.base_ptr == 0
        or n_vis == 0 or n_bones == 0
        or n_bones > Int(pool.max_bones) or n_bones > Int(clip.bone_count)
    ):
        return 0

    var vis_idx = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(pool.visible_indices_ptr))
    var rig_times = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pool.rig_time_ptr))
    var parents = Pointer[Int16, MutUntrackedOrigin](unsafe_from_address=Int(skel.parent_idx_ptr))
    var scratch = Pointer[Mat3x4Tile, MutUntrackedOrigin](unsafe_from_address=Int(pool.scratch_world_ptr))

    var c_px = clip.ch_ptr(0); var c_py = clip.ch_ptr(1); var c_pz = clip.ch_ptr(2)
    var c_qx = clip.ch_ptr(3); var c_qy = clip.ch_ptr(4); var c_qz = clip.ch_ptr(5); var c_qw = clip.ch_ptr(6)
    var c_sx = clip.ch_ptr(7); var c_sy = clip.ch_ptr(8); var c_sz = clip.ch_ptr(9)
    var kf_stride = Int(clip.kf_stride_floats)
    var two_kf = clip.keyframe_count == 2
    var inv_dur = TileF32(clip.inv_duration)
    var is_loop = clip.looping != 0
    var max_seg_i = Int(clip.keyframe_count) - 2
    var max_seg_f = TileF32(Float32(Int(clip.keyframe_count) - 1))

    var v = 0
    while v < n_vis:
        var batch_n = min(TILE_WIDTH, n_vis - v)
        var t0 = rig_times[unsafe_offset=Int(vis_idx[unsafe_offset=v])]
        var times = TileF32(t0)
        for lane in range(1, batch_n):
            times[lane] = rig_times[unsafe_offset=Int(vis_idx[unsafe_offset=v + lane])]

        var norm = times * inv_dur
        var u = (norm - _floor_tile(norm)) if is_loop else norm
        u = min(max(u, TileF32(0.0)), TileF32(1.0))

        if two_kf:
            var alpha = u
            var one_m_a = TileF32(1.0) - alpha
            for b in range(n_bones):
                var o1 = kf_stride + b
                var q0 = QuatTile(
                    TileF32(c_qx[unsafe_offset=b]), TileF32(c_qy[unsafe_offset=b]),
                    TileF32(c_qz[unsafe_offset=b]), TileF32(c_qw[unsafe_offset=b]),
                )
                var q1 = QuatTile(
                    TileF32(c_qx[unsafe_offset=o1]), TileF32(c_qy[unsafe_offset=o1]),
                    TileF32(c_qz[unsafe_offset=o1]), TileF32(c_qw[unsafe_offset=o1]),
                )
                var q = quat_nlerp_tile(q0, q1, alpha)
                var px = TileF32(c_px[unsafe_offset=o1]).fma(alpha, TileF32(c_px[unsafe_offset=b]) * one_m_a)
                var py = TileF32(c_py[unsafe_offset=o1]).fma(alpha, TileF32(c_py[unsafe_offset=b]) * one_m_a)
                var pz = TileF32(c_pz[unsafe_offset=o1]).fma(alpha, TileF32(c_pz[unsafe_offset=b]) * one_m_a)
                var sx = TileF32(c_sx[unsafe_offset=o1]).fma(alpha, TileF32(c_sx[unsafe_offset=b]) * one_m_a)
                var sy = TileF32(c_sy[unsafe_offset=o1]).fma(alpha, TileF32(c_sy[unsafe_offset=b]) * one_m_a)
                var sz = TileF32(c_sz[unsafe_offset=o1]).fma(alpha, TileF32(c_sz[unsafe_offset=b]) * one_m_a)

                var local_m = quat_to_mat3x4_tile(q, px, py, pz, sx, sy, sz)
                var p_idx = Int(parents[unsafe_offset=b])
                var world_m = local_m if p_idx < 0 else mat3x4_mul_tile(scratch[unsafe_offset=p_idx], local_m)
                scratch[unsafe_offset=b] = world_m
        else:
            var seg_f = u * max_seg_f
            var k0_i = min(max(_floor_tile(seg_f).cast[DType.int32](), TileI32(0)), TileI32(max_seg_i))
            var k1_i = k0_i + TileI32(1)
            var alpha = min(max(seg_f - k0_i.cast[DType.float32](), TileF32(0.0)), TileF32(1.0))
            var one_m_a = TileF32(1.0) - alpha
            for b in range(n_bones):
                var q0 = QuatTile(
                    _gather_kf_8(c_qx, k0_i, kf_stride, b), _gather_kf_8(c_qy, k0_i, kf_stride, b),
                    _gather_kf_8(c_qz, k0_i, kf_stride, b), _gather_kf_8(c_qw, k0_i, kf_stride, b),
                )
                var q1 = QuatTile(
                    _gather_kf_8(c_qx, k1_i, kf_stride, b), _gather_kf_8(c_qy, k1_i, kf_stride, b),
                    _gather_kf_8(c_qz, k1_i, kf_stride, b), _gather_kf_8(c_qw, k1_i, kf_stride, b),
                )
                var q = quat_nlerp_tile(q0, q1, alpha)
                var px = _gather_kf_8(c_px, k1_i, kf_stride, b).fma(alpha, _gather_kf_8(c_px, k0_i, kf_stride, b) * one_m_a)
                var py = _gather_kf_8(c_py, k1_i, kf_stride, b).fma(alpha, _gather_kf_8(c_py, k0_i, kf_stride, b) * one_m_a)
                var pz = _gather_kf_8(c_pz, k1_i, kf_stride, b).fma(alpha, _gather_kf_8(c_pz, k0_i, kf_stride, b) * one_m_a)
                var sx = _gather_kf_8(c_sx, k1_i, kf_stride, b).fma(alpha, _gather_kf_8(c_sx, k0_i, kf_stride, b) * one_m_a)
                var sy = _gather_kf_8(c_sy, k1_i, kf_stride, b).fma(alpha, _gather_kf_8(c_sy, k0_i, kf_stride, b) * one_m_a)
                var sz = _gather_kf_8(c_sz, k1_i, kf_stride, b).fma(alpha, _gather_kf_8(c_sz, k0_i, kf_stride, b) * one_m_a)

                var local_m = quat_to_mat3x4_tile(q, px, py, pz, sx, sy, sz)
                var p_idx = Int(parents[unsafe_offset=b])
                var world_m = local_m if p_idx < 0 else mat3x4_mul_tile(scratch[unsafe_offset=p_idx], local_m)
                scratch[unsafe_offset=b] = world_m

        # Strictly sequential write-only palette emission (UploadRing / WC-BAR safe)
        for lane in range(batch_n):
            var dst_base = (v + lane) * n_bones
            for b in range(n_bones):
                out_palettes_ptr[unsafe_offset=dst_base + b] = scratch[unsafe_offset=b].extract_lane(lane)

        v += TILE_WIDTH

    return UInt32(n_vis)


def verify_anim_layouts():
    comptime assert size_of[Mat3x4]() == 48, "Mat3x4 must be 48 bytes"
    comptime assert size_of[Mat3x4Tile]() == 384, "Mat3x4Tile must be 384 bytes"
