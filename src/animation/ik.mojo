"""Analytic Two-Bone IK (law-of-cosines + pole vector) and single-bone LookAt / Aim IK."""

from std.math import acos, sqrt
from math.vec import PI, Vec3f
from math.xform import Quat
from .skeleton import SkeletonAsset
from .types import MAX_ANIM_BONES, BoneTransform, PoseBuffer


@always_inline
def _quat_from_to(from_dir: Vec3f, to_dir: Vec3f) -> Quat:
    """Shortest-arc unit quaternion rotating unit `from_dir` onto unit `to_dir`."""
    var a = from_dir.normalized()
    var b = to_dir.normalized()
    var d = min(max(a.dot(b), Float32(-1.0)), Float32(1.0))
    if d > Float32(0.99999):
        return Quat.identity()
    if d < Float32(-0.99999):
        var ortho = Vec3f(1.0, 0.0, 0.0).cross(a)
        if ortho.length_sq() < Float32(1e-6):
            ortho = Vec3f(0.0, 1.0, 0.0).cross(a)
        return Quat.from_axis_angle(ortho.normalized(), PI)
    var c = a.cross(b)
    var s = sqrt((Float32(1.0) + d) * Float32(2.0))
    var inv_s = Float32(1.0) / s
    return Quat(c.x * inv_s, c.y * inv_s, c.z * inv_s, s * Float32(0.5)).normalized()


def _compute_world_trs(
    skel: SkeletonAsset,
    pose: PoseBuffer,
    mut world_trs: Array[BoneTransform, MAX_ANIM_BONES],
):
    var n = min(min(Int(skel.bone_count), pose.bone_count), MAX_ANIM_BONES)
    for b in range(n):
        var p = skel.parent_of(b)
        if p >= 0 and p < b:
            world_trs.unsafe_ptr()[unsafe_offset=b] = world_trs.unsafe_ptr()[unsafe_offset=p].mul(pose.bones.unsafe_ptr()[unsafe_offset=b])
        else:
            world_trs.unsafe_ptr()[unsafe_offset=b] = pose.bones.unsafe_ptr()[unsafe_offset=b]


def anim_solve_two_bone_ik(
    skel: SkeletonAsset,
    mut pose: PoseBuffer,
    root_bone: Int,
    mid_bone: Int,
    end_bone: Int,
    target_pos: Vec3f,
    pole_pos: Vec3f,
    weight: Float32 = 1.0,
) -> Bool:
    """
    Analytic Two-Bone IK solver (feet/hands) using law-of-cosines + pole-vector hinge alignment.
    Modifies `root_bone` and `mid_bone` local rotations in `pose` with smooth `weight` blending.
    """
    var n = min(min(Int(skel.bone_count), pose.bone_count), MAX_ANIM_BONES)
    var w = min(max(weight, Float32(0.0)), Float32(1.0))
    if (
        skel.base_ptr == 0 or w <= Float32(1e-5)
        or root_bone < 0 or mid_bone < 0 or end_bone < 0
        or root_bone >= n or mid_bone >= n or end_bone >= n
    ):
        return False

    var wtrs = Array[BoneTransform, MAX_ANIM_BONES](fill=BoneTransform.identity())
    _compute_world_trs(skel, pose, wtrs)

    var p_root = wtrs.unsafe_ptr()[unsafe_offset=root_bone].pos
    var p_mid = wtrs.unsafe_ptr()[unsafe_offset=mid_bone].pos
    var p_end = wtrs.unsafe_ptr()[unsafe_offset=end_bone].pos

    var ab = p_mid - p_root
    var bc = p_end - p_mid
    var l1 = ab.length()
    var l2 = bc.length()
    if l1 < Float32(1e-5) or l2 < Float32(1e-5):
        return False

    var to_tgt = target_pos - p_root
    var min_d = abs(l1 - l2) + Float32(1e-3)
    var max_d = (l1 + l2) * Float32(0.999)
    var dist = min(max(to_tgt.length(), min_d), max_d)
    var tgt_dir = to_tgt.normalized()

    # Pole-vector orthogonal bend plane (upper limb bends toward pole_pos)
    var pole_vec = pole_pos - p_root
    var bend_dir = pole_vec - tgt_dir * pole_vec.dot(tgt_dir)
    if bend_dir.length_sq() < Float32(1e-6):
        bend_dir = ab - tgt_dir * ab.dot(tgt_dir)
        if bend_dir.length_sq() < Float32(1e-6):
            bend_dir = Vec3f(0.0, 0.0, 1.0).cross(tgt_dir)
    bend_dir = bend_dir.normalized()

    # Law of cosines for root-to-mid elevation angle alpha in the bend plane
    var cos_a = min(max((l1 * l1 + dist * dist - l2 * l2) / (Float32(2.0) * l1 * dist), Float32(-1.0)), Float32(1.0))
    var sin_a = sqrt(max(Float32(1.0) - cos_a * cos_a, Float32(0.0)))
    var desired_ab = (tgt_dir * cos_a + bend_dir * sin_a).normalized()
    var desired_mid = p_root + desired_ab * l1
    var desired_bc = (p_root + tgt_dir * dist - desired_mid).normalized()

    # Rotate root bone in world space so ab -> desired_ab, then convert back to parent-local
    var dq_root = _quat_from_to(ab.normalized(), desired_ab)
    var new_root_world_q = dq_root.mul(wtrs.unsafe_ptr()[unsafe_offset=root_bone].rot).normalized()
    var root_parent = skel.parent_of(root_bone)
    var parent_q = wtrs.unsafe_ptr()[unsafe_offset=root_parent].rot if (root_parent >= 0 and root_parent < root_bone) else Quat.identity()
    var new_root_local_q = parent_q.conjugate().mul(new_root_world_q).normalized()
    pose.bones.unsafe_ptr()[unsafe_offset=root_bone].rot = pose.bones.unsafe_ptr()[unsafe_offset=root_bone].rot.nlerp(new_root_local_q, w)

    # Recompute mid world rotation after applying root rotation, then align bc -> desired_bc
    var mid_world_after_root = wtrs.unsafe_ptr()[unsafe_offset=root_bone].rot.conjugate().mul(wtrs.unsafe_ptr()[unsafe_offset=mid_bone].rot)
    var mid_world_q = (parent_q.mul(pose.bones.unsafe_ptr()[unsafe_offset=root_bone].rot)).mul(mid_world_after_root).normalized()
    var cur_bc_after_root = dq_root.rotate_vec3(bc.normalized())
    var dq_mid = _quat_from_to(cur_bc_after_root, desired_bc)
    var new_mid_world_q = dq_mid.mul(mid_world_q).normalized()
    var mid_parent_q = parent_q.mul(pose.bones.unsafe_ptr()[unsafe_offset=root_bone].rot).normalized()
    var new_mid_local_q = mid_parent_q.conjugate().mul(new_mid_world_q).normalized()
    pose.bones.unsafe_ptr()[unsafe_offset=mid_bone].rot = pose.bones.unsafe_ptr()[unsafe_offset=mid_bone].rot.nlerp(new_mid_local_q, w)
    return True


def anim_solve_look_at_ik(
    skel: SkeletonAsset,
    mut pose: PoseBuffer,
    bone_idx: Int,
    target_pos: Vec3f,
    forward_local: Vec3f = Vec3f(0.0, 0.0, 1.0),
    max_angle_rad: Float32 = 1.2,
    weight: Float32 = 1.0,
) -> Bool:
    """Single-bone LookAt / Aim IK with smooth angular clamping (heads, turrets, upper spine)."""
    var n = min(min(Int(skel.bone_count), pose.bone_count), MAX_ANIM_BONES)
    var w = min(max(weight, Float32(0.0)), Float32(1.0))
    if skel.base_ptr == 0 or w <= Float32(1e-5) or bone_idx < 0 or bone_idx >= n:
        return False

    var wtrs = Array[BoneTransform, MAX_ANIM_BONES](fill=BoneTransform.identity())
    _compute_world_trs(skel, pose, wtrs)

    var to_tgt = target_pos - wtrs.unsafe_ptr()[unsafe_offset=bone_idx].pos
    if to_tgt.length_sq() < Float32(1e-8):
        return False
    var cur_fwd = wtrs.unsafe_ptr()[unsafe_offset=bone_idx].rot.rotate_vec3(forward_local.normalized()).normalized()
    var dst_fwd = to_tgt.normalized()

    var d = min(max(cur_fwd.dot(dst_fwd), Float32(-1.0)), Float32(1.0))
    var angle = acos(d)
    var dq = _quat_from_to(cur_fwd, dst_fwd)
    if angle > max_angle_rad and angle > Float32(1e-5):
        dq = Quat.identity().nlerp(dq, max_angle_rad / angle)

    var new_world_q = dq.mul(wtrs.unsafe_ptr()[unsafe_offset=bone_idx].rot).normalized()
    var p = skel.parent_of(bone_idx)
    var parent_q = wtrs.unsafe_ptr()[unsafe_offset=p].rot if (p >= 0 and p < bone_idx) else Quat.identity()
    var new_local_q = parent_q.conjugate().mul(new_world_q).normalized()
    pose.bones.unsafe_ptr()[unsafe_offset=bone_idx].rot = pose.bones.unsafe_ptr()[unsafe_offset=bone_idx].rot.nlerp(new_local_q, w)
    return True
