"""Skeleton hierarchy (bind pose + inverse bind matrices), SoA animation clips, and FK skinning."""
from std.math import sqrt
from std.memory import OpaquePointer

from math.vec import TILE_WIDTH, TileF32, Vec3f
from math.xform import Mat3x4, Quat
from .types import (
    MAX_ANIM_BONES,
    AnimAllocFn,
    AnimFreeFn,
    BoneMask,
    BoneTransform,
    PoseBuffer,
)


@always_inline
def _align64(n: UInt64) -> UInt64:
    return (n + 63) & ~UInt64(63)


@always_inline
def _round_4k(n: UInt64) -> UInt64:
    return (n + 4095) & ~UInt64(4095)


@always_inline
def _zero_u64_bytes(addr: UInt64, n_bytes: UInt64):
    var p = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(addr))
    for i in range(Int(n_bytes >> 3)):
        p[unsafe_offset=i] = 0


@always_inline
def _zip_mask[W: Int, run: Int, half: Int]() -> Array[SIMDLength, W]:
    """Interleaves runs of `run` floats from one half of each 128-bit lane of two vectors."""
    var m = Array[SIMDLength, W](fill=0)
    for i in range(W):
        var k = i & 3
        var from_b = (k // run) & 1
        var pos = k // 2 if run == 1 else k % 2
        m[i] = SIMDLength((i & ~3) + half * 2 + pos + from_b * W)
    return m^


@always_inline
def _lane_mask[W: Int, odd: Int]() -> Array[SIMDLength, W]:
    """Concatenates the even or the odd 128-bit lanes of two vectors."""
    var m = Array[SIMDLength, W](fill=0)
    for i in range(W):
        m[i] = SIMDLength(((i // 4) * 2 + odd) * 4 + (i & 3))
    return m^


@always_inline
def transpose_lanes[W: Int](mut m: Array[SIMD[DType.float32, W], W]):
    """In-place transpose of 8x8 or 16x16 floats."""
    comptime assert W == 8 or W == 16
    var p = m.unsafe_ptr()
    comptime for g in range(0, W, 4):
        var a = p[unsafe_offset=g]
        var b = p[unsafe_offset=g + 1]
        var c = p[unsafe_offset=g + 2]
        var d = p[unsafe_offset=g + 3]
        var ab0 = a.shuffle[mask=_zip_mask[W, 1, 0]()](b)
        var ab1 = a.shuffle[mask=_zip_mask[W, 1, 1]()](b)
        var cd0 = c.shuffle[mask=_zip_mask[W, 1, 0]()](d)
        var cd1 = c.shuffle[mask=_zip_mask[W, 1, 1]()](d)
        p[unsafe_offset=g] = ab0.shuffle[mask=_zip_mask[W, 2, 0]()](cd0)
        p[unsafe_offset=g + 1] = ab0.shuffle[mask=_zip_mask[W, 2, 1]()](cd0)
        p[unsafe_offset=g + 2] = ab1.shuffle[mask=_zip_mask[W, 2, 0]()](cd1)
        p[unsafe_offset=g + 3] = ab1.shuffle[mask=_zip_mask[W, 2, 1]()](cd1)
    comptime for k in range(4):
        comptime if W == 8:
            var a = p[unsafe_offset=k]
            var b = p[unsafe_offset=4 + k]
            p[unsafe_offset=k] = a.shuffle[mask=_lane_mask[W, 0]()](b)
            p[unsafe_offset=4 + k] = a.shuffle[mask=_lane_mask[W, 1]()](b)
        else:
            var even0 = p[unsafe_offset=k].shuffle[mask=_lane_mask[W, 0]()](p[unsafe_offset=4 + k])
            var odd0 = p[unsafe_offset=k].shuffle[mask=_lane_mask[W, 1]()](p[unsafe_offset=4 + k])
            var even1 = p[unsafe_offset=8 + k].shuffle[mask=_lane_mask[W, 0]()](p[unsafe_offset=12 + k])
            var odd1 = p[unsafe_offset=8 + k].shuffle[mask=_lane_mask[W, 1]()](p[unsafe_offset=12 + k])
            p[unsafe_offset=k] = even0.shuffle[mask=_lane_mask[W, 0]()](even1)
            p[unsafe_offset=4 + k] = odd0.shuffle[mask=_lane_mask[W, 0]()](odd1)
            p[unsafe_offset=8 + k] = even0.shuffle[mask=_lane_mask[W, 1]()](even1)
            p[unsafe_offset=12 + k] = odd0.shuffle[mask=_lane_mask[W, 1]()](odd1)


@fieldwise_init
struct SkeletonAsset(Copyable, Movable, TrivialRegisterPassable):
    """
    Topological skeleton hierarchy (parent_idx < bone_idx, -1 for root) with
    64B-aligned bind-pose TRS SoA arrays and Mat3x4 inverse bind matrices.
    Supports both PAL allocators and caller-owned buffers (`List[UInt8]`, zero FFI).
    """
    var base_ptr: UInt64
    var base_bytes: UInt64
    var parent_idx_ptr: UInt64   # Int16[bone_count]
    var bind_base_ptr: UInt64    # 10 cols Float32: 0..2 pos, 3..6 rot(xyzw), 7..9 scale
    var inv_bind_ptr: UInt64     # Mat3x4[bone_count]
    var bind_col_stride: UInt64
    var bone_count: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0)

    @always_inline
    def bind_col(ref self, col: Int) -> Span[Float32, origin_of(self)]:
        """Bind-pose column of an initialized skeleton, one value per bone."""
        var p = Pointer[Float32, origin_of(self)](
            unsafe_from_address=Int(self.bind_base_ptr + UInt64(col) * self.bind_col_stride)
        )
        return Span(unsafe_ptr=p, length=Int(self.bone_count))

    @always_inline
    def parents(ref self) -> Span[Int16, origin_of(self)]:
        var p = Pointer[Int16, origin_of(self)](unsafe_from_address=Int(self.parent_idx_ptr))
        return Span(unsafe_ptr=p, length=Int(self.bone_count))

    @always_inline
    def parent_of(self, bone_idx: Int) -> Int:
        if self.base_ptr == 0 or bone_idx < 0 or bone_idx >= Int(self.bone_count):
            return -1
        return Int(self.parents().unsafe_get(bone_idx))

    @always_inline
    def inv_binds(ref self) -> Span[Mat3x4, origin_of(self)]:
        var p = Pointer[Mat3x4, origin_of(self)](unsafe_from_address=Int(self.inv_bind_ptr))
        return Span(unsafe_ptr=p, length=Int(self.bone_count))

    def bind_transform(self, bone_idx: Int) -> BoneTransform:
        if self.base_ptr == 0 or bone_idx < 0 or bone_idx >= Int(self.bone_count):
            return BoneTransform.identity()
        return BoneTransform(
            Vec3f(self.bind_col(0).unsafe_get(bone_idx), self.bind_col(1).unsafe_get(bone_idx), self.bind_col(2).unsafe_get(bone_idx)),
            Quat(self.bind_col(3).unsafe_get(bone_idx), self.bind_col(4).unsafe_get(bone_idx), self.bind_col(5).unsafe_get(bone_idx), self.bind_col(6).unsafe_get(bone_idx)),
            Vec3f(self.bind_col(7).unsafe_get(bone_idx), self.bind_col(8).unsafe_get(bone_idx), self.bind_col(9).unsafe_get(bone_idx)),
        )


def skeleton_required_bytes(bone_count: Int) -> UInt64:
    if bone_count <= 0:
        return 0
    var p_bytes = _align64(UInt64(bone_count * 2))
    var col_stride = _align64(UInt64(bone_count * 4))
    var ibm_bytes = _align64(UInt64(bone_count * 48))
    return _round_4k(p_bytes + col_stride * 10 + ibm_bytes)


def skeleton_init_in_buffer(
    mut skel: SkeletonAsset,
    base_addr: Int,
    byte_len: UInt64,
    bone_count: Int,
) -> Bool:
    """Initializes a SkeletonAsset inside a caller-owned buffer (zero FFI)."""
    skel = SkeletonAsset.empty()
    if bone_count <= 0 or bone_count > 32767 or base_addr == 0:
        return False
    var req = skeleton_required_bytes(bone_count)
    if byte_len < req + 64:
        return False
    var base = UInt64((base_addr + 63) & ~63)
    var p_bytes = _align64(UInt64(bone_count * 2))
    var col_stride = _align64(UInt64(bone_count * 4))
    _zero_u64_bytes(base, req)

    var bind_base = base + p_bytes
    var ibm_base = bind_base + col_stride * 10
    skel = SkeletonAsset(base, req, base, bind_base, ibm_base, col_stride, UInt32(bone_count))
    var qw = skel.bind_col(6)
    var sx = skel.bind_col(7); var sy = skel.bind_col(8); var sz = skel.bind_col(9)
    var parents = skel.parents()
    var ibms = skel.inv_binds()
    for b in range(bone_count):
        parents[b] = -1
        qw[b] = 1.0
        sx[b] = 1.0
        sy[b] = 1.0
        sz[b] = 1.0
        ibms[b] = Mat3x4.identity()
    return True


def skeleton_init(
    mut skel: SkeletonAsset,
    alloc_fn: AnimAllocFn,
    bone_count: Int,
) -> Bool:
    skel = SkeletonAsset.empty()
    if bone_count <= 0 or bone_count > 32767:
        return False
    var req = skeleton_required_bytes(bone_count)
    var mem = alloc_fn(req, 64)
    if not mem:
        return False
    var ok = skeleton_init_in_buffer(skel, Int(mem.value()), req + 64, bone_count)
    skel.base_ptr = UInt64(Int(mem.value()))
    skel.base_bytes = req
    return ok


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
    if skel.base_ptr == 0 or bone_idx < 0 or bone_idx >= Int(skel.bone_count):
        return False
    if Int(parent_idx) < -1 or Int(parent_idx) >= bone_idx:
        return False
    skel.parents()[bone_idx] = parent_idx
    skel.bind_col(0)[bone_idx] = px
    skel.bind_col(1)[bone_idx] = py
    skel.bind_col(2)[bone_idx] = pz
    skel.bind_col(3)[bone_idx] = qx
    skel.bind_col(4)[bone_idx] = qy
    skel.bind_col(5)[bone_idx] = qz
    skel.bind_col(6)[bone_idx] = qw
    skel.bind_col(7)[bone_idx] = sx
    skel.bind_col(8)[bone_idx] = sy
    skel.bind_col(9)[bone_idx] = sz
    return True


def skeleton_set_inv_bind(mut skel: SkeletonAsset, bone_idx: Int, ibm: Mat3x4) -> Bool:
    if skel.base_ptr == 0 or bone_idx < 0 or bone_idx >= Int(skel.bone_count):
        return False
    skel.inv_binds()[bone_idx] = ibm
    return True


def skeleton_compute_inv_bind_from_bind_pose(mut skel: SkeletonAsset):
    """Computes hierarchical Mat3x4 inverse bind matrices from the skeleton's current bind pose."""
    var n = min(Int(skel.bone_count), MAX_ANIM_BONES)
    if skel.base_ptr == 0 or n <= 0:
        return
    var model = Array[Mat3x4, MAX_ANIM_BONES](fill=Mat3x4.identity())
    var ibms = skel.inv_binds()
    for b in range(n):
        var bind = skel.bind_transform(b)
        var local_m = bind.rot.to_mat3x4(bind.pos, bind.scale)
        var p = skel.parent_of(b)
        var m = model.unsafe_ptr()[unsafe_offset=p].mul(local_m) if (p >= 0 and p < b) else local_m
        model.unsafe_ptr()[unsafe_offset=b] = m
        ibms[b] = m.inverse_affine()


def skeleton_build_branch_mask(
    skel: SkeletonAsset,
    root_bone: Int,
    mut out_mask: BoneMask,
    weight: Float32 = 1.0,
):
    """Marks `root_bone` and all its descendants with `weight` in `out_mask`."""
    var n = min(Int(skel.bone_count), MAX_ANIM_BONES)
    out_mask.bone_count = n
    for b in range(n):
        if b == root_bone:
            out_mask.set_weight(b, weight)
        else:
            var p = skel.parent_of(b)
            if p >= 0 and p < b and out_mask.get_weight(p) > Float32(0.0):
                out_mask.set_weight(b, weight)
            else:
                out_mask.set_weight(b, Float32(0.0))


@fieldwise_init
struct AnimClipAsset(Copyable, Movable, TrivialRegisterPassable):
    """
    64B-aligned SoA multi-keyframe animation clip.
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
    def channel(ref self, ch: Int) -> Span[Float32, origin_of(self)]:
        """Channel `ch` of an initialized clip, `kf_stride_floats` values per keyframe."""
        var p = Pointer[Float32, origin_of(self)](
            unsafe_from_address=Int(self.base_ptr + UInt64(ch) * self.ch_stride_bytes)
        )
        return Span(unsafe_ptr=p, length=Int(self.keyframe_count) * Int(self.kf_stride_floats))


def anim_clip_required_bytes(bone_count: Int, keyframe_count: Int = 2) -> UInt64:
    if bone_count <= 0 or keyframe_count < 2:
        return 0
    var kf_stride = (bone_count + 15) & ~15
    var ch_bytes = _align64(UInt64(keyframe_count) * UInt64(kf_stride) * 4)
    return _round_4k(ch_bytes * 10)


def anim_clip_init_in_buffer(
    mut clip: AnimClipAsset,
    base_addr: Int,
    byte_len: UInt64,
    bone_count: Int,
    keyframe_count: Int = 2,
    duration: Float32 = 1.0,
    looping: Bool = True,
) -> Bool:
    clip = AnimClipAsset.empty()
    if bone_count <= 0 or keyframe_count < 2 or duration <= 0.0 or base_addr == 0:
        return False
    var req = anim_clip_required_bytes(bone_count, keyframe_count)
    if byte_len < req + 64:
        return False
    var base = UInt64((base_addr + 63) & ~63)
    var kf_stride = (bone_count + 15) & ~15
    var ch_bytes = _align64(UInt64(keyframe_count) * UInt64(kf_stride) * 4)
    _zero_u64_bytes(base, req)

    clip = AnimClipAsset(
        base, req, ch_bytes,
        UInt32(bone_count), UInt32(keyframe_count), UInt32(kf_stride),
        UInt32(1 if looping else 0), duration, Float32(1.0) / duration,
    )
    var qw = clip.channel(6)
    var sx = clip.channel(7); var sy = clip.channel(8); var sz = clip.channel(9)
    for k in range(keyframe_count):
        var kb = k * kf_stride
        for b in range(bone_count):
            var o = kb + b
            qw[o] = 1.0
            sx[o] = 1.0
            sy[o] = 1.0
            sz[o] = 1.0
    return True


def anim_clip_init(
    mut clip: AnimClipAsset,
    alloc_fn: AnimAllocFn,
    bone_count: Int,
    keyframe_count: Int = 2,
    duration: Float32 = 1.0,
    looping: Bool = True,
) -> Bool:
    clip = AnimClipAsset.empty()
    var req = anim_clip_required_bytes(bone_count, keyframe_count)
    if req == 0 or duration <= 0.0:
        return False
    var mem = alloc_fn(req, 64)
    if not mem:
        return False
    var ok = anim_clip_init_in_buffer(clip, Int(mem.value()), req + 64, bone_count, keyframe_count, duration, looping)
    clip.base_ptr = UInt64(Int(mem.value()))
    clip.base_bytes = req
    return ok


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
    clip.channel(0)[o] = px
    clip.channel(1)[o] = py
    clip.channel(2)[o] = pz
    clip.channel(3)[o] = qx
    clip.channel(4)[o] = qy
    clip.channel(5)[o] = qz
    clip.channel(6)[o] = qw
    clip.channel(7)[o] = sx
    clip.channel(8)[o] = sy
    clip.channel(9)[o] = sz
    return True


@always_inline
def _clip_segment(clip: AnimClipAsset, time_s: Float32) -> Tuple[Int, Float32]:
    """Keyframe before `time_s` and the fraction of the way to the next one."""
    var u = time_s * clip.inv_duration
    if clip.looping != 0:
        var fl = Float32(Int32(u) - Int32(1 if Float32(Int32(u)) > u else 0))
        u = min(max(u - fl, Float32(0.0)), Float32(1.0))
    else:
        u = min(max(u, Float32(0.0)), Float32(1.0))

    var max_seg = Int(clip.keyframe_count) - 1
    var seg_f = u * Float32(max_seg)
    var k0 = min(max(Int(seg_f), 0), max_seg - 1)
    return (k0, min(max(seg_f - Float32(k0), Float32(0.0)), Float32(1.0)))


def anim_clip_sample_bone(clip: AnimClipAsset, bone_idx: Int, time_s: Float32) -> BoneTransform:
    """Samples a single bone from `clip` at `time_s` with shortest-path NLERP."""
    if clip.base_ptr == 0 or bone_idx < 0 or bone_idx >= Int(clip.bone_count):
        return BoneTransform.identity()
    var seg = _clip_segment(clip, time_s)
    var stride = Int(clip.kf_stride_floats)
    var o0 = seg[0] * stride + bone_idx
    var o1 = o0 + stride

    var t0 = BoneTransform(
        Vec3f(clip.channel(0).unsafe_get(o0), clip.channel(1).unsafe_get(o0), clip.channel(2).unsafe_get(o0)),
        Quat(clip.channel(3).unsafe_get(o0), clip.channel(4).unsafe_get(o0), clip.channel(5).unsafe_get(o0), clip.channel(6).unsafe_get(o0)),
        Vec3f(clip.channel(7).unsafe_get(o0), clip.channel(8).unsafe_get(o0), clip.channel(9).unsafe_get(o0)),
    )
    var t1 = BoneTransform(
        Vec3f(clip.channel(0).unsafe_get(o1), clip.channel(1).unsafe_get(o1), clip.channel(2).unsafe_get(o1)),
        Quat(clip.channel(3).unsafe_get(o1), clip.channel(4).unsafe_get(o1), clip.channel(5).unsafe_get(o1), clip.channel(6).unsafe_get(o1)),
        Vec3f(clip.channel(7).unsafe_get(o1), clip.channel(8).unsafe_get(o1), clip.channel(9).unsafe_get(o1)),
    )
    return t0.lerp(t1, seg[1])


def anim_clip_sample_pose(clip: AnimClipAsset, time_s: Float32, mut out_pose: PoseBuffer):
    """Direct sampling uses `clip.looping`. The state machine uses each state's looping flag."""
    var n = min(Int(clip.bone_count), MAX_ANIM_BONES)
    out_pose.bone_count = n
    var seg = _clip_segment(clip, time_s)
    var t = TileF32(seg[1])
    var om = TileF32(1.0) - t
    var stride = Int(clip.kf_stride_floats)
    # Keyframe rows are padded to 16 bones, so the last tile reads zeros past `n`.
    for base in range(0, n, TILE_WIDTH):
        var o0 = seg[0] * stride + base
        var v = Array[TileF32, 10](fill=TileF32(0.0))
        var w = Array[TileF32, 10](fill=TileF32(0.0))
        comptime for ch in range(10):
            var keys = clip.channel(ch).unsafe_ptr()
            v[ch] = keys.unsafe_load[width=TILE_WIDTH](o0)
            w[ch] = keys.unsafe_load[width=TILE_WIDTH](o0 + stride)
        var d = v[3] * w[3] + v[4] * w[4] + v[5] * w[5] + v[6] * w[6]
        var s = d.lt(TileF32(0.0)).select(TileF32(-1.0), TileF32(1.0))
        comptime for ch in range(10):
            comptime if ch >= 3 and ch < 7:
                v[ch] = v[ch] * om + (w[ch] * s) * t
            else:
                v[ch] = v[ch] + (w[ch] - v[ch]) * t
        var l2 = v[3] * v[3] + v[4] * v[4] + v[5] * v[5] + v[6] * v[6]
        var degenerate = l2.le(TileF32(1e-20))
        var inv = TileF32(1.0) / sqrt(l2)
        comptime for ch in range(3, 7):
            v[ch] = degenerate.select(TileF32(1.0 if ch == 6 else 0.0), v[ch] * inv)
        # `BoneTransform` holds the ten channels in order.
        var rows = Array[TileF32, TILE_WIDTH](uninitialized=True)
        comptime for ch in range(TILE_WIDTH):
            rows[ch] = v[ch]
        transpose_lanes[TILE_WIDTH](rows)
        var scale_yz = v[8].interleave(v[9])
        var dst = out_pose.bones.unsafe_ptr().unsafe_offset(base).unsafe_bitcast[Float32]()
        comptime for lane in range(TILE_WIDTH):
            if lane < n - base:
                dst.unsafe_store(lane * 10, rows.unsafe_ptr()[unsafe_offset=lane])
                dst.unsafe_store(lane * 10 + 8, scale_yz.slice[2, offset=lane * 2]())


@fieldwise_init
struct _MatLanes(TrivialRegisterPassable):
    """Mat3x4 with one column per 128-bit lane. The fourth element of each lane is unused."""
    var m: SIMD[DType.float32, 16]

    @staticmethod
    @always_inline
    def load[o: ImmOrigin](m: Pointer[Mat3x4, o]) -> Self:
        var p = m.unsafe_bitcast[Float32]()
        var hi = p.unsafe_load[width=4](8)
        return Self(
            p.unsafe_load[width=8]().join(hi.join(hi)).shuffle[0, 1, 2, 2, 3, 4, 5, 5, 6, 7, 8, 8, 9, 10, 11, 11]()
        )

    @always_inline
    def store[o: MutOrigin](self, m: Pointer[Mat3x4, o]):
        var p = m.unsafe_bitcast[Float32]()
        var packed = self.m.shuffle[0, 1, 2, 4, 5, 6, 8, 9, 10, 12, 13, 14, 10, 12, 13, 14]()
        p.unsafe_store(packed.slice[8]())
        p.unsafe_store(8, packed.slice[4, offset=8]())

    @staticmethod
    @always_inline
    def from_bone[o: ImmOrigin](bone: Pointer[BoneTransform, o]) -> Self:
        """The products of `Quat.to_mat3x4`, one column per lane."""
        var p = bone.unsafe_bitcast[Float32]()
        var q = p.unsafe_load[width=4](3)
        var qq = q.join(q).join(q.join(q))
        var t0 = (
            qq.shuffle[1, 0, 0, 3, 4, 4, 5, 7, 8, 9, 8, 11, 12, 13, 14, 15]()
            * qq.shuffle[1, 1, 2, 3, 5, 4, 6, 7, 10, 10, 8, 11, 12, 13, 14, 15]()
        )
        var t1 = (
            qq.shuffle[2, 3, 3, 3, 7, 6, 7, 7, 11, 11, 9, 11, 12, 13, 14, 15]()
            * qq.shuffle[2, 2, 1, 3, 6, 6, 4, 7, 9, 8, 9, 11, 12, 13, 14, 15]()
        )
        comptime K0 = SIMD[DType.float32, 16](-2.0, 2.0, 2.0, 0.0, 2.0, -2.0, 2.0, 0.0, 2.0, 2.0, -2.0, 0.0, 0.0, 0.0, 0.0, 0.0)
        comptime K1 = SIMD[DType.float32, 16](-2.0, 2.0, -2.0, 0.0, -2.0, -2.0, 2.0, 0.0, 2.0, -2.0, -2.0, 0.0, 0.0, 0.0, 0.0, 0.0)
        comptime DIAG = SIMD[DType.float32, 16](1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 0.0)
        var scale = p.unsafe_load[width=4](6)
        var ss = scale.join(scale).join(scale.join(scale))
        var rot = t1.fma(K1, t0.fma(K0, DIAG)) * ss.shuffle[1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 3, 3, 3, 3]()
        var pos = p.unsafe_load[width=4]()
        var pp = pos.join(pos)
        return Self(rot.shuffle[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 28, 29, 30, 31](pp.join(pp)))

    @always_inline
    def mul(self, b: Self) -> Self:
        var a0 = self.m.shuffle[0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3, 0, 1, 2, 3]()
        var a1 = self.m.shuffle[4, 5, 6, 7, 4, 5, 6, 7, 4, 5, 6, 7, 4, 5, 6, 7]()
        var a2 = self.m.shuffle[8, 9, 10, 11, 8, 9, 10, 11, 8, 9, 10, 11, 8, 9, 10, 11]()
        var a3 = SIMD[DType.float32, 16](0.0).shuffle[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 28, 29, 30, 31](self.m)
        # Starting from the translation keeps the parent to child dependency at three FMAs.
        var m = a0.fma(b.m.shuffle[0, 0, 0, 0, 4, 4, 4, 4, 8, 8, 8, 8, 12, 12, 12, 12](), a3)
        m = a1.fma(b.m.shuffle[1, 1, 1, 1, 5, 5, 5, 5, 9, 9, 9, 9, 13, 13, 13, 13](), m)
        return Self(a2.fma(b.m.shuffle[2, 2, 2, 2, 6, 6, 6, 6, 10, 10, 10, 10, 14, 14, 14, 14](), m))


def anim_compute_skin_palette[mo: MutOrigin, so: MutOrigin](
    skel: SkeletonAsset,
    local_pose: PoseBuffer,
    out_model_mats: Span[Mat3x4, mo],
    out_skin_mats: Span[Mat3x4, so],
):
    """Evaluates topological FK model matrices and GPU skinning palette (`model * inv_bind`).
    Bones the pose does not cover take their bind transform."""
    var n = min(Int(skel.bone_count), MAX_ANIM_BONES)
    if skel.base_ptr == 0 or n <= 0:
        return
    var ibms = skel.inv_binds()
    var parents = skel.parents()
    # Parents stay in lane form: reading them back from `out_model_mats` lengthens the dependency chain.
    var models = Array[_MatLanes, MAX_ANIM_BONES](uninitialized=True)
    for b in range(n):
        var model: _MatLanes
        if b < local_pose.bone_count:
            model = _MatLanes.from_bone(local_pose.bones.unsafe_ptr().unsafe_offset(b))
        else:
            var bind = skel.bind_transform(b)
            model = _MatLanes.from_bone(Pointer(to=bind))
        var p = Int(parents.unsafe_get(b))
        if p >= 0 and p < b:
            model = models.unsafe_ptr()[unsafe_offset=p].mul(model)
        models.unsafe_ptr()[unsafe_offset=b] = model
        model.store(Pointer(to=out_model_mats[b]))
        model.mul(_MatLanes.load(Pointer(to=ibms[b]))).store(Pointer(to=out_skin_mats[b]))
