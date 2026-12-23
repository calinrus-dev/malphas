"""Pose blending: crossfade, masked partial-body layers, additive poses, and root motion."""

from std.math import floor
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


@always_inline
def _rigid_mul(a: BoneTransform, b: BoneTransform) -> BoneTransform:
    return BoneTransform(a.pos + a.rot.rotate_vec3(b.pos), a.rot.mul(b.rot).normalized(), a.scale)


@always_inline
def _rigid_inverse(a: BoneTransform) -> BoneTransform:
    var q = a.rot.conjugate()
    return BoneTransform(-q.rotate_vec3(a.pos), q, a.scale)


def anim_extract_root_motion(
    clip: AnimClipAsset,
    prev_time_s: Float32,
    curr_time_s: Float32,
    root_bone: Int = 0,
) -> RootMotionDelta:
    """
    Rigid motion of `root_bone` from `prev_time_s` to `curr_time_s`, in the root's frame at `prev_time_s`:
    apply it as `pos += rot * delta_pos`, then `rot = rot * delta_rot`. Scale is ignored.

    A looping clip takes unbounded times and repeats its whole cycle motion, turn included, once per seam
    crossed: the delta is `inverse(M(p0)) * C^n * M(p1)` with `C = M(end) * inverse(M(0))`. A backward
    interval gives the inverse motion. With a wrapped clock, pass `phase + n * duration` as `curr_time_s`.
    """
    if clip.base_ptr == 0 or root_bone < 0 or root_bone >= Int(clip.bone_count):
        return RootMotionDelta.zero()
    var keys = clip.copy()
    keys.looping = 0  # Keep the end of the cycle on the last key instead of wrapping it to the first.
    var u0 = prev_time_s * clip.inv_duration
    var u1 = curr_time_s * clip.inv_duration
    var cycles = 0
    if clip.looping != 0:
        var k0 = floor(u0)
        var k1 = floor(u1)
        u0 -= k0
        u1 -= k1
        cycles = Int(k1 - k0)
    var from_m = anim_clip_sample_bone(keys, root_bone, u0 * clip.duration)
    var to_m = anim_clip_sample_bone(keys, root_bone, u1 * clip.duration)
    if cycles != 0:
        var cycle = _rigid_mul(
            anim_clip_sample_bone(keys, root_bone, clip.duration),
            _rigid_inverse(anim_clip_sample_bone(keys, root_bone, Float32(0.0))),
        )
        if cycles < 0:
            cycle = _rigid_inverse(cycle)
        var n = abs(cycles)
        while n > 0:
            if (n & 1) != 0:
                to_m = _rigid_mul(cycle, to_m)
            cycle = _rigid_mul(cycle, cycle)
            n >>= 1
    var delta = _rigid_mul(_rigid_inverse(from_m), to_m)
    return RootMotionDelta(delta.pos, delta.rot, True)
