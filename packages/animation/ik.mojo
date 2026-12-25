"""Analytic Two-Bone IK (law-of-cosines + pole vector) and single-bone LookAt / Aim IK."""

from std.math import isfinite, sqrt
from math.vec import Vec3f
from math.xform import Quat
from .skeleton import SkeletonAsset
from .types import MAX_ANIM_BONES, BoneTransform, PoseBuffer, quat_exp, quat_log


@always_inline
def _any_orthogonal(a: Vec3f) -> Vec3f:
    var axis = Vec3f(1.0, 0.0, 0.0) if abs(a.x) < Float32(0.9) else Vec3f(0.0, 1.0, 0.0)
    return a.cross(axis).normalized()


@always_inline
def _quat_from_to(from_dir: Vec3f, to_dir: Vec3f) -> Quat:
    """Shortest-arc unit quaternion rotating `from_dir` onto `to_dir`."""
    var a = from_dir.normalized()
    var half = a + to_dir.normalized()
    # |a + b|^2 / 2 is 1 + cos without its cancellation, so small and near-pi angles both stay accurate.
    var w = half.length_sq() * Float32(0.5)
    if w < Float32(1e-12):
        var o = _any_orthogonal(a)
        return Quat(o.x, o.y, o.z, 0.0)
    var c = a.cross(half)
    return Quat(c.x, c.y, c.z, w).normalized()


@always_inline
def _finite(v: Vec3f) -> Bool:
    return isfinite(v.x) and isfinite(v.y) and isfinite(v.z)


def _is_descendant(skel: SkeletonAsset, bone: Int, ancestor: Int) -> Bool:
    var b = skel.parent_of(bone)
    while b > ancestor:
        b = skel.parent_of(b)
    return b == ancestor


def _compute_chain_world_trs(
    skel: SkeletonAsset,
    pose: PoseBuffer,
    bone: Int,
    mut world_trs: Array[BoneTransform, MAX_ANIM_BONES],
):
    """World transforms of `bone` and its ancestors. The other entries stay unset."""
    var in_chain = Array[Bool, MAX_ANIM_BONES](fill=False)
    var link = bone
    while link >= 0:
        in_chain.unsafe_ptr()[unsafe_offset=link] = True
        var p = skel.parent_of(link)
        link = p if p < link else -1
    for b in range(bone + 1):
        if not in_chain.unsafe_ptr()[unsafe_offset=b]:
            continue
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
    `mid_bone` must descend from `root_bone` and `end_bone` from `mid_bone`. Bones between them keep their local
    rotations. Modifies `root_bone` and `mid_bone` local rotations in `pose` with smooth `weight` blending.
    An unreachable target gets the closest reachable point. Returns False and leaves `pose` untouched for a
    broken chain, a zero-length segment or a non-finite target or pole.
    """
    var n = min(min(Int(skel.bone_count), pose.bone_count), MAX_ANIM_BONES)
    var w = min(max(weight, Float32(0.0)), Float32(1.0))
    if (
        skel.base_ptr == 0 or w <= Float32(1e-5)
        or root_bone < 0 or mid_bone < 0 or end_bone < 0
        or root_bone >= n or mid_bone >= n or end_bone >= n
        or not _is_descendant(skel, mid_bone, root_bone) or not _is_descendant(skel, end_bone, mid_bone)
        or not _finite(target_pos) or not _finite(pole_pos)
    ):
        return False

    var wtrs = Array[BoneTransform, MAX_ANIM_BONES](uninitialized=True)
    _compute_chain_world_trs(skel, pose, end_bone, wtrs)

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
    var reach = to_tgt.length()
    var tgt_dir = to_tgt.normalized() if reach > Float32(1e-6) else ab.normalized()
    var dist = max(min(max(reach, abs(l1 - l2)), l1 + l2), Float32(1e-6))

    # Bend toward the pole; if it lies on the target line, keep the current bend, else take any side.
    var pole_vec = pole_pos - p_root
    var bend_dir = pole_vec - tgt_dir * pole_vec.dot(tgt_dir)
    if bend_dir.length_sq() <= pole_vec.length_sq() * Float32(1e-10):
        bend_dir = ab - tgt_dir * ab.dot(tgt_dir)
        if bend_dir.length_sq() <= l1 * l1 * Float32(1e-10):
            bend_dir = _any_orthogonal(tgt_dir)
    bend_dir = bend_dir.normalized()

    # Law of cosines for root-to-mid elevation angle alpha in the bend plane
    var cos_a = min(max((l1 * l1 + dist * dist - l2 * l2) / (Float32(2.0) * l1 * dist), Float32(-1.0)), Float32(1.0))
    var sin_a = sqrt(max(Float32(1.0) - cos_a * cos_a, Float32(0.0)))
    var desired_ab = (tgt_dir * cos_a + bend_dir * sin_a).normalized()
    var desired_bc = (tgt_dir * dist - desired_ab * l1).normalized()

    # Rotate root so ab -> desired_ab: the whole subtree follows. Then rotate mid so bc -> desired_bc.
    var dq_root = _quat_from_to(ab, desired_ab)
    var dq_mid = _quat_from_to(dq_root.rotate_vec3(bc), desired_bc)

    var root_parent = skel.parent_of(root_bone)
    var root_parent_q = wtrs.unsafe_ptr()[unsafe_offset=root_parent].rot if (root_parent >= 0 and root_parent < root_bone) else Quat.identity()
    var new_root_world_q = dq_root.mul(wtrs.unsafe_ptr()[unsafe_offset=root_bone].rot)
    var new_root_local_q = root_parent_q.conjugate().mul(new_root_world_q).normalized()

    var mid_parent_q = dq_root.mul(wtrs.unsafe_ptr()[unsafe_offset=skel.parent_of(mid_bone)].rot)
    var new_mid_world_q = dq_mid.mul(dq_root.mul(wtrs.unsafe_ptr()[unsafe_offset=mid_bone].rot))
    var new_mid_local_q = mid_parent_q.conjugate().mul(new_mid_world_q).normalized()

    pose.bones.unsafe_ptr()[unsafe_offset=root_bone].rot = pose.bones.unsafe_ptr()[unsafe_offset=root_bone].rot.nlerp(new_root_local_q, w)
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
    if skel.base_ptr == 0 or w <= Float32(1e-5) or bone_idx < 0 or bone_idx >= n or not _finite(target_pos):
        return False

    var wtrs = Array[BoneTransform, MAX_ANIM_BONES](uninitialized=True)
    _compute_chain_world_trs(skel, pose, bone_idx, wtrs)

    var to_tgt = target_pos - wtrs.unsafe_ptr()[unsafe_offset=bone_idx].pos
    if to_tgt.length_sq() < Float32(1e-8):
        return False
    var cur_fwd = wtrs.unsafe_ptr()[unsafe_offset=bone_idx].rot.rotate_vec3(forward_local.normalized()).normalized()
    var dst_fwd = to_tgt.normalized()

    var turn = quat_log(_quat_from_to(cur_fwd, dst_fwd))
    var angle = turn.length()
    if angle > max_angle_rad:
        turn = turn * (max_angle_rad / angle)
    var dq = quat_exp(turn)

    var new_world_q = dq.mul(wtrs.unsafe_ptr()[unsafe_offset=bone_idx].rot).normalized()
    var p = skel.parent_of(bone_idx)
    var parent_q = wtrs.unsafe_ptr()[unsafe_offset=p].rot if (p >= 0 and p < bone_idx) else Quat.identity()
    var new_local_q = parent_q.conjugate().mul(new_world_q).normalized()
    pose.bones.unsafe_ptr()[unsafe_offset=bone_idx].rot = pose.bones.unsafe_ptr()[unsafe_offset=bone_idx].rot.nlerp(new_local_q, w)
    return True
