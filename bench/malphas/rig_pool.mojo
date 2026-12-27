"""PAL-backed SIMD batched character rig pool and frustum-culled bone palette evaluator."""

from std.math import floor
from std.memory import OpaquePointer, pack_bits
from std.sys import simd_width_of, size_of
from math.vec import TILE_WIDTH, TileF32
from math.xform import (
    AabbTile,
    FrustumSIMD,
    Mat3x4,
    frustum_test_aabb_tile,
)
from animation.skeleton import (
    AnimClipAsset,
    SkeletonAsset,
    _align64,
    _round_4k,
    _zero_u64_bytes,
    anim_clip_destroy,
    anim_clip_init,
    anim_clip_set_keyframe,
    skeleton_destroy,
    skeleton_init,
    skeleton_set_bone,
    transpose_lanes,
)
from animation.types import AnimAllocFn, AnimFreeFn


# Rigs evaluated together: one AVX-512 register, else a tile.
comptime RIG_LANES: Int = max(TILE_WIDTH, simd_width_of[DType.float32]())
comptime RigLanes = SIMD[DType.float32, RIG_LANES]
comptime RigLanesI32 = SIMD[DType.int32, RIG_LANES]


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
    var scratch_world_ptr: UInt64     # RigLanes[max_bones * 12] (column-major 3x4 of the current rig batch)
    var scratch_span_ptr: UInt64      # Float32[max_bones * 20] (first key and key difference of a two-key clip)
    var palette_arena_ptr: UInt64     # Mat3x4[rig_cap * max_bones] (48B/bone write-only output)

    var rig_capacity: UInt32
    var rig_count: UInt32
    var max_bones: UInt32
    var visible_count: UInt32
    var visible_words: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

    @always_inline
    def aabb_col(ref self, col: Int) -> Span[Float32, origin_of(self)]:
        """Bounds column of an initialized pool: min xyz, then max xyz."""
        var p = Pointer[Float32, origin_of(self)](
            unsafe_from_address=Int(self.rig_aabb_base_ptr + UInt64(col) * self.rig_col_stride)
        )
        return Span(unsafe_ptr=p, length=Int(self.rig_capacity))

    @always_inline
    def times(ref self) -> Span[Float32, origin_of(self)]:
        var p = Pointer[Float32, origin_of(self)](unsafe_from_address=Int(self.rig_time_ptr))
        return Span(unsafe_ptr=p, length=Int(self.rig_capacity))

    @always_inline
    def clip_ids(ref self) -> Span[UInt32, origin_of(self)]:
        var p = Pointer[UInt32, origin_of(self)](unsafe_from_address=Int(self.rig_clip_id_ptr))
        return Span(unsafe_ptr=p, length=Int(self.rig_capacity))

    @always_inline
    def visible_bits(ref self) -> Span[UInt64, origin_of(self)]:
        var p = Pointer[UInt64, origin_of(self)](unsafe_from_address=Int(self.rig_visible_bits_ptr))
        return Span(unsafe_ptr=p, length=Int(self.visible_words))

    @always_inline
    def visible_indices(ref self) -> Span[UInt32, origin_of(self)]:
        var p = Pointer[UInt32, origin_of(self)](unsafe_from_address=Int(self.visible_indices_ptr))
        return Span(unsafe_ptr=p, length=Int(self.rig_capacity))

    @always_inline
    def palette_slots(ref self) -> Span[Int32, origin_of(self)]:
        var p = Pointer[Int32, origin_of(self)](unsafe_from_address=Int(self.rig_palette_slot_ptr))
        return Span(unsafe_ptr=p, length=Int(self.rig_capacity))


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
    var scratch_off = off; off += _align64(UInt64(max_bones) * UInt64(12 * size_of[RigLanes]()))
    var span_off = off; off += _align64(UInt64(max_bones) * 20 * 4)
    var palette_off = off; off += _align64(UInt64(cap) * UInt64(max_bones) * UInt64(size_of[Mat3x4]()))

    var total_bytes = _round_4k(off)
    var mem_opt = alloc_fn(total_bytes, 64)
    if not mem_opt:
        return False

    var base = UInt64(Int(mem_opt.value()))
    _zero_u64_bytes(base, total_bytes)

    pool = AnimRigPool(
        base, total_bytes,
        base + time_off, base + aabb_off, col_stride,
        base + clip_off, base + vis_bits_off, base + vis_idx_off,
        base + pal_slot_off, base + scratch_off, base + span_off, base + palette_off,
        UInt32(cap), 0, UInt32(max_bones), 0, UInt32(vis_words),
    )
    pool.palette_slots().fill(-1)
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
    pool.times()[rig_idx] = time
    pool.clip_ids()[rig_idx] = clip_id
    pool.aabb_col(0)[rig_idx] = min_x
    pool.aabb_col(1)[rig_idx] = min_y
    pool.aabb_col(2)[rig_idx] = min_z
    pool.aabb_col(3)[rig_idx] = max_x
    pool.aabb_col(4)[rig_idx] = max_y
    pool.aabb_col(5)[rig_idx] = max_z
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
    return ((pool.visible_bits()[rig_idx >> 6] >> UInt64(rig_idx & 63)) & 1) != 0


@always_inline
def anim_rig_palette_slot(pool: AnimRigPool, rig_idx: Int) -> Int32:
    if pool.base_ptr == 0 or rig_idx < 0 or rig_idx >= Int(pool.rig_count):
        return -1
    return pool.palette_slots()[rig_idx]


def anim_advance_times_simd(mut pool: AnimRigPool, dt: Float32, loop_period_s: Float32 = 0.0):
    """Advances rig_time for all active rigs 8-wide in AVX2 SIMD. Pass the looping clip's duration as
    `loop_period_s` to keep the clocks in one cycle: an unbounded Float32 clock stops advancing."""
    if pool.base_ptr == 0 or pool.rig_count == 0:
        return
    var times = pool.times().unsafe_ptr()
    var n_tiles = (Int(pool.rig_count) + TILE_WIDTH - 1) >> 3
    var vdt = TileF32(dt)
    for t in range(n_tiles):
        var o = t * TILE_WIDTH
        var next = times.unsafe_load[width=TILE_WIDTH](o) + vdt
        if loop_period_s > 0.0:
            next -= floor(next / TileF32(loop_period_s)) * TileF32(loop_period_s)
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
    var vis_bits = pool.visible_bits()
    var vis_idx = pool.visible_indices().unsafe_ptr()
    var pal_slot = pool.palette_slots().unsafe_ptr()
    vis_bits.fill(0)

    var c0 = pool.aabb_col(0).unsafe_ptr(); var c1 = pool.aabb_col(1).unsafe_ptr(); var c2 = pool.aabb_col(2).unsafe_ptr()
    var c3 = pool.aabb_col(3).unsafe_ptr(); var c4 = pool.aabb_col(4).unsafe_ptr(); var c5 = pool.aabb_col(5).unsafe_ptr()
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
        var tile_bits = Int(pack_bits(mask)) & ((1 << lim) - 1)
        for lane in range(lim):
            var r = base + lane
            var bit = (tile_bits >> lane) & 1
            # `vis_cnt <= r`, so a culled rig only writes an entry that the next visible one replaces.
            vis_idx[unsafe_offset=vis_cnt] = UInt32(r)
            pal_slot[unsafe_offset=r] = Int32(vis_cnt | (bit - 1))
            vis_cnt += bit
        vis_bits.unsafe_get(base >> 6) |= UInt64(tile_bits) << UInt64(base & 63)
        base += TILE_WIDTH

    pool.visible_count = UInt32(vis_cnt)
    return UInt32(vis_cnt)


def _build_span_table(clip: AnimClipAsset, n_bones: Int, spans: Pointer[Float32, MutUntrackedOrigin]):
    """Per bone, the 10 channels of the first key of a two-key clip and their differences to the second one, whose
    quaternion is taken on the shortest arc."""
    var stride = Int(clip.kf_stride_floats)
    for b in range(n_bones):
        var span = spans.unsafe_offset(b * 20)
        var dot: Float32 = 0.0
        comptime for ch in range(3, 7):
            var keys = clip.channel(ch).unsafe_ptr()
            dot = keys[unsafe_offset=b].fma(keys[unsafe_offset=stride + b], dot)
        comptime for ch in range(10):
            var keys = clip.channel(ch).unsafe_ptr()
            var end = keys[unsafe_offset=stride + b]
            comptime if ch >= 3 and ch < 7:
                end = -end if dot < 0.0 else end
            span[unsafe_offset=ch] = keys[unsafe_offset=b]
            span[unsafe_offset=10 + ch] = end - keys[unsafe_offset=b]


@always_inline
def _load_transposed[o: MutOrigin](rows: Pointer[Float32, o]) -> Array[RigLanes, RIG_LANES]:
    var m = Array[RigLanes, RIG_LANES](uninitialized=True)
    comptime for i in range(RIG_LANES):
        m.unsafe_ptr()[unsafe_offset=i] = rows.unsafe_load[width=RIG_LANES](i * RIG_LANES)
    transpose_lanes(m)
    return m^


@always_inline
def _sample_bone_block[o: MutOrigin](
    clip: AnimClipAsset,
    k0: RigLanesI32,
    alpha: RigLanes,
    base: Int,
    out_trs: Pointer[Float32, o],
):
    """Interpolates bones `base..base + RIG_LANES` of every rig in the batch into `[channel][bone][rig]` lanes.
    Keyframe rows are padded to 16 bones, so the last block stays inside the clip."""
    var stride = Int(clip.kf_stride_floats)
    comptime for rig in range(RIG_LANES):
        var o0 = Int(k0[rig]) * stride + base
        var t = RigLanes(alpha[rig])
        var v = Array[RigLanes, 10](uninitialized=True)
        var w = Array[RigLanes, 10](uninitialized=True)
        comptime for ch in range(10):
            var keys = clip.channel(ch).unsafe_ptr()
            v[ch] = keys.unsafe_load[width=RIG_LANES](o0)
            w[ch] = keys.unsafe_load[width=RIG_LANES](o0 + stride)
        var dot = v[3].fma(w[3], v[4].fma(w[4], v[5].fma(w[5], v[6] * w[6])))
        var flip = dot.lt(RigLanes(0.0))
        comptime for ch in range(10):
            var end = w[ch]
            comptime if ch >= 3 and ch < 7:
                end = flip.select(-end, end)
            out_trs.unsafe_store((ch * RIG_LANES + rig) * RIG_LANES, (end - v[ch]).fma(t, v[ch]))
    comptime for ch in range(10):
        var rows = out_trs.unsafe_offset(ch * RIG_LANES * RIG_LANES)
        var m = _load_transposed(rows)
        comptime for bone in range(RIG_LANES):
            rows.unsafe_store(bone * RIG_LANES, m.unsafe_ptr()[unsafe_offset=bone])


@always_inline
def _compose_world[o: MutOrigin](
    trs: Array[RigLanes, 10],
    parent: Int,
    world: Pointer[RigLanes, o],
    bone: Int,
):
    """Writes `parent * TRS` for one bone of the batch. The quaternion need not be unit length: dividing by its
    squared norm replaces the square root of a normalization."""
    ref qx = trs[3]; ref qy = trs[4]; ref qz = trs[5]; ref qw = trs[6]
    var one = RigLanes(1.0)
    var len_sq = qx.fma(qx, qy.fma(qy, qz.fma(qz, qw * qw)))
    var k = len_sq.gt(RigLanes(1e-20)).select(RigLanes(2.0) / len_sq, RigLanes(0.0))
    var x2 = qx * k
    var y2 = qy * k
    var z2 = qz * k
    var wx = qw * x2
    var wy = qw * y2
    var wz = qw * z2
    var local = Array[RigLanes, 12](uninitialized=True)
    local[0] = (-qz).fma(z2, (-qy).fma(y2, one)) * trs[7]
    local[1] = qx.fma(y2, wz) * trs[7]
    local[2] = qx.fma(z2, -wy) * trs[7]
    local[3] = qx.fma(y2, -wz) * trs[8]
    local[4] = (-qz).fma(z2, (-qx).fma(x2, one)) * trs[8]
    local[5] = qy.fma(z2, wx) * trs[8]
    local[6] = qx.fma(z2, wy) * trs[9]
    local[7] = qy.fma(z2, -wx) * trs[9]
    local[8] = (-qy).fma(y2, (-qx).fma(x2, one)) * trs[9]
    local[9] = trs[0]
    local[10] = trs[1]
    local[11] = trs[2]

    var dst = world.unsafe_offset(bone * 12)
    if parent < 0:
        comptime for i in range(12):
            dst[unsafe_offset=i] = local[i]
        return
    var src = world.unsafe_offset(parent * 12)
    comptime for row in range(3):
        var p0 = src[unsafe_offset=row]
        var p1 = src[unsafe_offset=3 + row]
        var p2 = src[unsafe_offset=6 + row]
        comptime for col in range(3):
            dst[unsafe_offset=col * 3 + row] = p0.fma(
                local[col * 3], p1.fma(local[col * 3 + 1], p2 * local[col * 3 + 2])
            )
        dst[unsafe_offset=9 + row] = p0.fma(
            local[9], p1.fma(local[10], p2.fma(local[11], src[unsafe_offset=9 + row]))
        )


@always_inline
def _emit_four_bones[o: MutOrigin](
    world: Pointer[RigLanes, o],
    out_rig0: Pointer[Float32, MutUntrackedOrigin],
    rig_stride: Int,
    batch_n: Int,
):
    """Transposes 48 lanes, four bones of each rig, into 192 contiguous palette bytes per rig."""
    comptime for block in range(48 // RIG_LANES):
        var m = _load_transposed(world.unsafe_offset(block * RIG_LANES).unsafe_bitcast[Float32]())
        var dst = out_rig0.unsafe_offset(block * RIG_LANES)
        comptime for rig in range(RIG_LANES):
            if rig < batch_n:
                dst.unsafe_store(rig * rig_stride, m.unsafe_ptr()[unsafe_offset=rig])


def anim_evaluate_visible_rigs_simd(
    mut pool: AnimRigPool,
    skel: SkeletonAsset,
    clip: AnimClipAsset,
    out_palettes_ptr: Pointer[Mat3x4, MutUntrackedOrigin],
) -> UInt32:
    """
    Evaluates all frustum-visible rigs `RIG_LANES` at a time in topological bone order 0..bone_count-1:
      keyframe sample -> shortest-path nlerp + pos/scale lerp -> TRS matrix -> parent_world * local
      -> write-only Mat3x4 palette emission, four bones per rig at a time.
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

    var vis_idx = pool.visible_indices().unsafe_ptr()
    var rig_times = pool.times().unsafe_ptr()
    var parents = skel.parents().unsafe_ptr()
    var world = Pointer[RigLanes, MutUntrackedOrigin](unsafe_from_address=Int(pool.scratch_world_ptr))
    var out_floats = out_palettes_ptr.unsafe_bitcast[Float32]()
    var rig_stride = n_bones * 12

    var two_kf = clip.keyframe_count == 2
    var spans = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(pool.scratch_span_ptr))
    if two_kf:
        _build_span_table(clip, n_bones, spans)
    var block = Array[RigLanes, 10 * RIG_LANES](uninitialized=True)
    var block_ptr = block.unsafe_ptr().unsafe_bitcast[Float32]()
    var max_seg_i = Int(clip.keyframe_count) - 2

    for v in range(0, n_vis, RIG_LANES):
        var batch_n = min(RIG_LANES, n_vis - v)
        var times = RigLanes(rig_times[unsafe_offset=Int(vis_idx[unsafe_offset=v])])
        for lane in range(1, batch_n):
            times[lane] = rig_times[unsafe_offset=Int(vis_idx[unsafe_offset=v + lane])]

        var u = times * clip.inv_duration
        if clip.looping != 0:
            u -= floor(u)
        var seg_f = min(max(u, RigLanes(0.0)), RigLanes(1.0)) * Float32(max_seg_i + 1)
        var k0 = min(max(seg_f.cast[DType.int32](), RigLanesI32(0)), RigLanesI32(max_seg_i))
        var alpha = seg_f - k0.cast[DType.float32]()

        var out_batch = out_floats.unsafe_offset(v * rig_stride)
        for b in range(n_bones):
            var trs = Array[RigLanes, 10](uninitialized=True)
            if two_kf:
                var span = spans.unsafe_offset(b * 20)
                comptime for ch in range(10):
                    trs[ch] = RigLanes(span[unsafe_offset=10 + ch]).fma(alpha, RigLanes(span[unsafe_offset=ch]))
            else:
                var row = b & (RIG_LANES - 1)
                if row == 0:
                    _sample_bone_block(clip, k0, alpha, b, block_ptr)
                comptime for ch in range(10):
                    trs[ch] = block.unsafe_ptr()[unsafe_offset=ch * RIG_LANES + row]
            _compose_world(trs, Int(parents[unsafe_offset=b]), world, b)
            if (b & 3) == 3:
                _emit_four_bones(world.unsafe_offset((b - 3) * 12), out_batch.unsafe_offset((b - 3) * 12), rig_stride, batch_n)

        var lanes = world.unsafe_bitcast[Float32]()
        for i in range((n_bones & ~3) * 12, rig_stride):
            for rig in range(batch_n):
                out_batch[unsafe_offset=rig * rig_stride + i] = lanes[unsafe_offset=i * RIG_LANES + rig]

    return UInt32(n_vis)


def verify_anim_layouts():
    comptime assert size_of[Mat3x4]() == 48, "Mat3x4 must be 48 bytes"
