"""Skeleton hierarchy (bind pose + inverse bind matrices), SoA animation clips, and FK skinning."""
from std.memory import OpaquePointer

from math.vec import Vec3f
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


def _invert_mat3x4_affine(m: Mat3x4) -> Mat3x4:
    """Inverts a general 3x4 affine matrix (supports rotation, uniform/non-uniform scale, translation)."""
    var a00 = m.c0x; var a01 = m.c1x; var a02 = m.c2x
    var a10 = m.c0y; var a11 = m.c1y; var a12 = m.c2y
    var a20 = m.c0z; var a21 = m.c1z; var a22 = m.c2z

    var c00 = a11 * a22 - a12 * a21
    var c01 = -(a10 * a22 - a12 * a20)
    var c02 = a10 * a21 - a11 * a20
    var det = a00 * c00 + a01 * c01 + a02 * c02
    if abs(det) < Float32(1e-10):
        return Mat3x4.identity()
    var inv_d = Float32(1.0) / det

    var i00 = c00 * inv_d
    var i01 = -(a01 * a22 - a02 * a21) * inv_d
    var i02 = (a01 * a12 - a02 * a11) * inv_d
    var i10 = c01 * inv_d
    var i11 = (a00 * a22 - a02 * a20) * inv_d
    var i12 = -(a00 * a12 - a02 * a10) * inv_d
    var i20 = c02 * inv_d
    var i21 = -(a00 * a21 - a01 * a20) * inv_d
    var i22 = (a00 * a11 - a01 * a10) * inv_d

    var tx = -(i00 * m.c3x + i01 * m.c3y + i02 * m.c3z)
    var ty = -(i10 * m.c3x + i11 * m.c3y + i12 * m.c3z)
    var tz = -(i20 * m.c3x + i21 * m.c3y + i22 * m.c3z)
    return Mat3x4(i00, i10, i20, i01, i11, i21, i02, i12, i22, tx, ty, tz)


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
    def bind_col(self, col: Int) -> Pointer[Float32, MutUntrackedOrigin]:
        return Pointer[Float32, MutUntrackedOrigin](
            unsafe_from_address=Int(self.bind_base_ptr + UInt64(col) * self.bind_col_stride)
        )

    @always_inline
    def parent_of(self, bone_idx: Int) -> Int:
        if self.base_ptr == 0 or bone_idx < 0 or bone_idx >= Int(self.bone_count):
            return -1
        return Int(Pointer[Int16, ImmAnyOrigin](unsafe_from_address=Int(self.parent_idx_ptr))[unsafe_offset=bone_idx])

    @always_inline
    def inv_bind_ptr_typed(self) -> Pointer[Mat3x4, MutUntrackedOrigin]:
        return Pointer[Mat3x4, MutUntrackedOrigin](unsafe_from_address=Int(self.inv_bind_ptr))

    def bind_transform(self, bone_idx: Int) -> BoneTransform:
        if self.base_ptr == 0 or bone_idx < 0 or bone_idx >= Int(self.bone_count):
            return BoneTransform.identity()
        return BoneTransform(
            Vec3f(self.bind_col(0)[unsafe_offset=bone_idx], self.bind_col(1)[unsafe_offset=bone_idx], self.bind_col(2)[unsafe_offset=bone_idx]),
            Quat(self.bind_col(3)[unsafe_offset=bone_idx], self.bind_col(4)[unsafe_offset=bone_idx], self.bind_col(5)[unsafe_offset=bone_idx], self.bind_col(6)[unsafe_offset=bone_idx]),
            Vec3f(self.bind_col(7)[unsafe_offset=bone_idx], self.bind_col(8)[unsafe_offset=bone_idx], self.bind_col(9)[unsafe_offset=bone_idx]),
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

    var parents = Pointer[Int16, MutUntrackedOrigin](unsafe_from_address=Int(base))
    for b in range(bone_count):
        parents[unsafe_offset=b] = Int16(-1)

    var bind_base = base + p_bytes
    var ibm_base = bind_base + col_stride * 10
    skel = SkeletonAsset(base, req, base, bind_base, ibm_base, col_stride, UInt32(bone_count))
    var qw = skel.bind_col(6)
    var sx = skel.bind_col(7); var sy = skel.bind_col(8); var sz = skel.bind_col(9)
    var ibms = skel.inv_bind_ptr_typed()
    for b in range(bone_count):
        qw[unsafe_offset=b] = 1.0
        sx[unsafe_offset=b] = 1.0
        sy[unsafe_offset=b] = 1.0
        sz[unsafe_offset=b] = 1.0
        ibms[unsafe_offset=b] = Mat3x4.identity()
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


def skeleton_set_inv_bind(mut skel: SkeletonAsset, bone_idx: Int, ibm: Mat3x4) -> Bool:
    if skel.base_ptr == 0 or bone_idx < 0 or bone_idx >= Int(skel.bone_count):
        return False
    skel.inv_bind_ptr_typed()[unsafe_offset=bone_idx] = ibm
    return True


def skeleton_compute_inv_bind_from_bind_pose(mut skel: SkeletonAsset):
    """Computes hierarchical Mat3x4 inverse bind matrices from the skeleton's current bind pose."""
    var n = min(Int(skel.bone_count), MAX_ANIM_BONES)
    if skel.base_ptr == 0 or n <= 0:
        return
    var model = Array[Mat3x4, MAX_ANIM_BONES](fill=Mat3x4.identity())
    var ibms = skel.inv_bind_ptr_typed()
    for b in range(n):
        var local_m = skel.bind_transform(b).to_mat3x4()
        var p = skel.parent_of(b)
        var m = model.unsafe_ptr()[unsafe_offset=p].mul(local_m) if (p >= 0 and p < b) else local_m
        model.unsafe_ptr()[unsafe_offset=b] = m
        ibms[unsafe_offset=b] = _invert_mat3x4_affine(m)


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
    def ch_ptr(self, ch: Int) -> Pointer[Float32, MutUntrackedOrigin]:
        return Pointer[Float32, MutUntrackedOrigin](
            unsafe_from_address=Int(self.base_ptr + UInt64(ch) * self.ch_stride_bytes)
        )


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


def anim_clip_sample_bone(clip: AnimClipAsset, bone_idx: Int, time_s: Float32) -> BoneTransform:
    """Samples a single bone from `clip` at `time_s` with shortest-path NLERP."""
    if clip.base_ptr == 0 or bone_idx < 0 or bone_idx >= Int(clip.bone_count):
        return BoneTransform.identity()
    var u = time_s * clip.inv_duration
    if clip.looping != 0:
        var fl = Float32(Int32(u) - Int32(1 if Float32(Int32(u)) > u else 0))
        u = min(max(u - fl, Float32(0.0)), Float32(1.0))
    else:
        u = min(max(u, Float32(0.0)), Float32(1.0))

    var max_seg = Int(clip.keyframe_count) - 1
    var seg_f = u * Float32(max_seg)
    var k0 = min(max(Int(seg_f), 0), max_seg - 1)
    var k1 = k0 + 1
    var alpha = min(max(seg_f - Float32(k0), Float32(0.0)), Float32(1.0))
    var stride = Int(clip.kf_stride_floats)
    var o0 = k0 * stride + bone_idx
    var o1 = k1 * stride + bone_idx

    var t0 = BoneTransform(
        Vec3f(clip.ch_ptr(0)[unsafe_offset=o0], clip.ch_ptr(1)[unsafe_offset=o0], clip.ch_ptr(2)[unsafe_offset=o0]),
        Quat(clip.ch_ptr(3)[unsafe_offset=o0], clip.ch_ptr(4)[unsafe_offset=o0], clip.ch_ptr(5)[unsafe_offset=o0], clip.ch_ptr(6)[unsafe_offset=o0]),
        Vec3f(clip.ch_ptr(7)[unsafe_offset=o0], clip.ch_ptr(8)[unsafe_offset=o0], clip.ch_ptr(9)[unsafe_offset=o0]),
    )
    var t1 = BoneTransform(
        Vec3f(clip.ch_ptr(0)[unsafe_offset=o1], clip.ch_ptr(1)[unsafe_offset=o1], clip.ch_ptr(2)[unsafe_offset=o1]),
        Quat(clip.ch_ptr(3)[unsafe_offset=o1], clip.ch_ptr(4)[unsafe_offset=o1], clip.ch_ptr(5)[unsafe_offset=o1], clip.ch_ptr(6)[unsafe_offset=o1]),
        Vec3f(clip.ch_ptr(7)[unsafe_offset=o1], clip.ch_ptr(8)[unsafe_offset=o1], clip.ch_ptr(9)[unsafe_offset=o1]),
    )
    return t0.lerp(t1, alpha)


def anim_clip_sample_pose(clip: AnimClipAsset, time_s: Float32, mut out_pose: PoseBuffer):
    """Direct sampling uses `clip.looping`. The state machine uses each state's looping flag."""
    var n = min(Int(clip.bone_count), MAX_ANIM_BONES)
    out_pose.bone_count = n
    for b in range(n):
        out_pose.bones.unsafe_ptr()[unsafe_offset=b] = anim_clip_sample_bone(clip, b, time_s)


def anim_compute_skin_palette(
    skel: SkeletonAsset,
    local_pose: PoseBuffer,
    out_model_mats: Pointer[Mat3x4, MutUntrackedOrigin],
    out_skin_mats: Pointer[Mat3x4, MutUntrackedOrigin],
):
    """Evaluates topological FK model matrices and GPU skinning palette (`model * inv_bind`)."""
    var n = min(min(Int(skel.bone_count), local_pose.bone_count), MAX_ANIM_BONES)
    if skel.base_ptr == 0 or n <= 0:
        return
    var ibms = skel.inv_bind_ptr_typed()
    for b in range(n):
        var local_m = local_pose.bones.unsafe_ptr()[unsafe_offset=b].to_mat3x4()
        var p = skel.parent_of(b)
        var model_m = out_model_mats[unsafe_offset=p].mul(local_m) if (p >= 0 and p < b) else local_m
        out_model_mats[unsafe_offset=b] = model_m
        out_skin_mats[unsafe_offset=b] = model_m.mul(ibms[unsafe_offset=b])
