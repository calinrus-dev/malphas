"""Pose blending: crossfade, masked partial-body layers, additive poses, and root motion."""

from math.vec import Vec3f
from math.xform import Quat
from .skeleton import AnimClipAsset, anim_clip_sample_bone
from .types import (
    MAX_ANIM_BONES,
    BoneMask,
    BoneTransform,
    PoseBuffer,
    RootMotionDelta,
)


def anim_pose_blend(
    a: PoseBuffer,
    b: PoseBuffer,
    alpha: Float32,
    mut out_pose: PoseBuffer,
):
    """Full-body crossfade blend between poses `a` and `b` using shortest-path NLERP."""
    var n = min(min(a.bone_count, b.bone_count), MAX_ANIM_BONES)
    var t = min(max(alpha, Float32(0.0)), Float32(1.0))
    out_pose.bone_count = n
    for i in range(n):
        out_pose.bones.unsafe_ptr()[unsafe_offset=i] = a.bones.unsafe_ptr()[unsafe_offset=i].lerp(b.bones.unsafe_ptr()[unsafe_offset=i], t)


def anim_pose_blend_masked(
    base: PoseBuffer,
    overlay: PoseBuffer,
    mask: BoneMask,
    layer_weight: Float32,
    mut out_pose: PoseBuffer,
):
    """Layered partial-body blend modulated by per-bone `BoneMask` weights."""
    var n = min(min(base.bone_count, overlay.bone_count), MAX_ANIM_BONES)
    var lw = min(max(layer_weight, Float32(0.0)), Float32(1.0))
    out_pose.bone_count = n
    for i in range(n):
        var w = min(max(mask.get_weight(i) * lw, Float32(0.0)), Float32(1.0))
        if w <= Float32(1e-5):
            out_pose.bones.unsafe_ptr()[unsafe_offset=i] = base.bones.unsafe_ptr()[unsafe_offset=i]
        elif w >= Float32(0.99999):
            out_pose.bones.unsafe_ptr()[unsafe_offset=i] = overlay.bones.unsafe_ptr()[unsafe_offset=i]
        else:
            out_pose.bones.unsafe_ptr()[unsafe_offset=i] = base.bones.unsafe_ptr()[unsafe_offset=i].lerp(overlay.bones.unsafe_ptr()[unsafe_offset=i], w)


def anim_pose_make_additive(
    pose: PoseBuffer,
    ref_pose: PoseBuffer,
    mut out_delta: PoseBuffer,
):
    """Computes additive delta pose (`delta = pose - ref_pose`, `q_delta = q_pose * conj(q_ref)`)."""
    var n = min(min(pose.bone_count, ref_pose.bone_count), MAX_ANIM_BONES)
    out_delta.bone_count = n
    for i in range(n):
        var p = pose.bones.unsafe_ptr()[unsafe_offset=i]
        var r = ref_pose.bones.unsafe_ptr()[unsafe_offset=i]
        var dp = p.pos - r.pos
        var dq = p.rot.mul(r.rot.conjugate()).normalized()
        var ds = Vec3f(
            p.scale.x / (r.scale.x if abs(r.scale.x) > Float32(1e-5) else Float32(1.0)),
            p.scale.y / (r.scale.y if abs(r.scale.y) > Float32(1e-5) else Float32(1.0)),
            p.scale.z / (r.scale.z if abs(r.scale.z) > Float32(1e-5) else Float32(1.0)),
        )
        out_delta.bones.unsafe_ptr()[unsafe_offset=i] = BoneTransform(dp, dq, ds)


def anim_pose_apply_additive(
    base: PoseBuffer,
    delta: PoseBuffer,
    weight: Float32,
    mut out_pose: PoseBuffer,
):
    """Applies weighted additive delta pose onto `base` (aim offsets, recoil, breathing)."""
    var n = min(min(base.bone_count, delta.bone_count), MAX_ANIM_BONES)
    var w = min(max(weight, Float32(0.0)), Float32(1.0))
    out_pose.bone_count = n
    var id_q = Quat.identity()
    for i in range(n):
        var b = base.bones.unsafe_ptr()[unsafe_offset=i]
        var d = delta.bones.unsafe_ptr()[unsafe_offset=i]
        var add_q = id_q.nlerp(d.rot, w)
        var add_s = Vec3f(1.0, 1.0, 1.0).lerp(d.scale, w)
        out_pose.bones.unsafe_ptr()[unsafe_offset=i] = BoneTransform(
            b.pos + d.pos * w,
            add_q.mul(b.rot).normalized(),
            Vec3f(b.scale.x * add_s.x, b.scale.y * add_s.y, b.scale.z * add_s.z),
        )


def anim_extract_root_motion(
    clip: AnimClipAsset,
    prev_time_s: Float32,
    curr_time_s: Float32,
    root_bone: Int = 0,
) -> RootMotionDelta:
    """Extracts root bone delta across `[prev_time_s, curr_time_s]` with loop-wrap continuity."""
    if clip.base_ptr == 0 or root_bone < 0 or root_bone >= Int(clip.bone_count):
        return RootMotionDelta.zero()
    var dur = max(clip.duration, Float32(1e-6))
    if clip.looping != 0 and curr_time_s >= prev_time_s:
        var prev_cyc = Int32(prev_time_s / dur)
        var curr_cyc = Int32(curr_time_s / dur)
        if curr_cyc > prev_cyc:
            var b_prev = anim_clip_sample_bone(clip, root_bone, prev_time_s)
            var b_end = anim_clip_sample_bone(clip, root_bone, dur * Float32(0.99999))
            var b_start = anim_clip_sample_bone(clip, root_bone, Float32(0.0))
            var b_curr = anim_clip_sample_bone(clip, root_bone, curr_time_s)
            var dp = (b_end.pos - b_prev.pos) + (b_curr.pos - b_start.pos)
            var dq1 = b_end.rot.mul(b_prev.rot.conjugate()).normalized()
            var dq2 = b_curr.rot.mul(b_start.rot.conjugate()).normalized()
            return RootMotionDelta(dp, dq2.mul(dq1).normalized(), True)
    var b0 = anim_clip_sample_bone(clip, root_bone, prev_time_s)
    var b1 = anim_clip_sample_bone(clip, root_bone, curr_time_s)
    return RootMotionDelta(b1.pos - b0.pos, b1.rot.mul(b0.rot.conjugate()).normalized(), True)
