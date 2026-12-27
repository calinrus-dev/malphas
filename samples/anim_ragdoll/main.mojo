"""Skeletal BlendSpace1D + masked additive layer + PhysicsWorld ragdoll blending sample."""

from std.ffi import external_call
from std.testing import assert_equal, assert_true
from anim_runtime.skin_anim_graph import skin_graph_apply_ragdoll
from animation import (
    AnimClipAsset,
    BlendSpace1D,
    BoneMask,
    BoneTransform,
    PoseBuffer,
    RagdollBlendConfig,
    RagdollBoneMap,
    SkeletonAsset,
    anim_clip_destroy,
    anim_clip_init,
    anim_clip_sample_pose,
    anim_clip_set_keyframe,
    apply_additive_pose,
    blend_poses_weighted,
    make_additive_pose,
    skeleton_build_branch_mask,
    skeleton_destroy,
    skeleton_init,
    skeleton_set_bone,
)
from ecs import PagePtr
from math import Quat, Vec3f
from physics import (
    BodyDesc,
    JOINT_HINGE,
    PhysicsJointBank,
    PhysicsWorld,
    physics_joint_add,
    physics_joint_bank_destroy,
    physics_joint_bank_init,
    physics_spawn_body,
    physics_step,
    physics_world_destroy,
    physics_world_init,
)
from physics.world import body_handle_index, body_quat, load_vec3


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[PagePtr]:
    var a = max(UInt64(align), 64)
    var s = (size + a - 1) & ~(a - 1)
    var p = external_call["aligned_alloc", PagePtr](a, s)
    if Int(p) == 0:
        return None
    _ = external_call["memset", PagePtr](p, Int32(0), s)
    return p


def _free(ptr: PagePtr, size: UInt64) abi("C"):
    _ = size
    external_call["free", NoneType](ptr)


def _make_clip(bob_y: Float32, arm_angle: Float32, duration: Float32) raises -> AnimClipAsset:
    var clip = AnimClipAsset.empty()
    assert_true(anim_clip_init(clip, _alloc, 4, 2, duration, True))
    for b in range(4):
        var y0 = Float32(1.0) if b == 0 else Float32(0.4)
        var y1 = y0 + (bob_y if b == 0 else Float32(0.0))
        var r1 = Quat.from_axis_angle(Vec3f(0.0, 0.0, 1.0), arm_angle if b == 3 else Float32(0.0))
        assert_true(anim_clip_set_keyframe(clip, 0, b, 0.0, y0, 0.0, 0.0, 0.0, 0.0, 1.0))
        assert_true(anim_clip_set_keyframe(clip, 1, b, 0.0, y1, 0.0, r1.x, r1.y, r1.z, r1.w))
    return clip


def main() raises:
    # 1. Build a 4-bone humanoid chain (0=pelvis -> 1=torso -> 2=head, 1=torso -> 3=arm).
    var skel = SkeletonAsset.empty()
    assert_true(skeleton_init(skel, _alloc, 4))
    assert_true(skeleton_set_bone(skel, 0, -1, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(skeleton_set_bone(skel, 1, 0, 0.0, 0.4, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(skeleton_set_bone(skel, 2, 1, 0.0, 0.4, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(skeleton_set_bone(skel, 3, 1, 0.35, 0.3, 0.0, 0.0, 0.0, 0.0, 1.0))

    var c_idle = _make_clip(0.02, 0.05, 1.2)
    var c_walk = _make_clip(0.10, 0.45, 0.8)
    var c_run = _make_clip(0.22, 0.95, 0.5)

    # 2. Evaluate BlendSpace1D across idle / walk / run and blend weighted poses + masked additive recoil.
    var bs = BlendSpace1D()
    assert_true(bs.add_sample(0.0, 1.2))
    assert_true(bs.add_sample(1.5, 0.8))
    assert_true(bs.add_sample(4.5, 0.5))
    var bw = bs.evaluate(3.0)
    assert_equal(bw.count, 2)
    var phase = bw.sync_phase(0.25, 0.1)

    var p_lo = PoseBuffer(0)
    var p_hi = PoseBuffer(0)
    anim_clip_sample_pose(c_walk, phase * c_walk.duration, p_lo)
    anim_clip_sample_pose(c_run, phase * c_run.duration, p_hi)
    var poses: List[PoseBuffer] = [p_lo^, p_hi^]
    var blended = PoseBuffer(0)
    assert_true(blend_poses_weighted(Span(poses), bw.weights, blended))
    assert_equal(blended.bone_count, 4)

    var arm_ref = PoseBuffer(0)
    var arm_hit = PoseBuffer(0)
    anim_clip_sample_pose(c_idle, 0.0, arm_ref)
    anim_clip_sample_pose(c_run, 0.25, arm_hit)
    var delta = PoseBuffer(0)
    make_additive_pose(arm_hit, arm_ref, delta)
    var arm_mask = BoneMask(4)
    skeleton_build_branch_mask(skel, 3, arm_mask)
    var animated = PoseBuffer(0)
    apply_additive_pose(blended, delta, 0.6, arm_mask, animated)

    # 3. Simulate a 4-body articulated ragdoll in PhysicsWorld and blend into the skeletal pose.
    var phys = PhysicsWorld.empty()
    assert_equal(physics_world_init(phys, _alloc, 32), Int32(0))
    var joints = PhysicsJointBank.empty()
    assert_equal(physics_joint_bank_init(joints, _alloc, 16, 32), Int32(0))
    _ = physics_spawn_body(phys, BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0)))
    var b0 = physics_spawn_body(phys, BodyDesc.dynamic_box(Vec3f(0.0, 2.0, 0.0), Vec3f(0.2, 0.2, 0.15), 8.0))
    var b1 = physics_spawn_body(phys, BodyDesc.dynamic_box(Vec3f(0.0, 2.45, 0.0), Vec3f(0.22, 0.25, 0.15), 10.0))
    var b2 = physics_spawn_body(phys, BodyDesc.dynamic_box(Vec3f(0.0, 2.9, 0.0), Vec3f(0.14, 0.14, 0.14), 3.0))
    var b3 = physics_spawn_body(phys, BodyDesc.dynamic_box(Vec3f(0.4, 2.6, 0.0), Vec3f(0.18, 0.08, 0.08), 2.0))
    assert_true(physics_joint_add(joints, JOINT_HINGE, b0, b1, Vec3f(0.0, 0.2, 0.0), Vec3f(0.0, -0.25, 0.0)) >= 0)
    assert_true(physics_joint_add(joints, JOINT_HINGE, b1, b2, Vec3f(0.0, 0.25, 0.0), Vec3f(0.0, -0.14, 0.0)) >= 0)
    assert_true(physics_joint_add(joints, JOINT_HINGE, b1, b3, Vec3f(0.22, 0.15, 0.0), Vec3f(-0.18, 0.0, 0.0)) >= 0)

    for _ in range(45):
        physics_step(phys, joints, 1.0 / 60.0)

    var handles = [b0, b1, b2, b3]
    var body_pos = List[Vec3f](length=4, fill=Vec3f(0.0, 0.0, 0.0))
    var body_rot = List[Quat](length=4, fill=Quat.identity())
    var bone_map = RagdollBoneMap()
    for i in range(4):
        var idx = body_handle_index(handles[i])
        body_pos[i] = load_vec3(phys, phys.off_px, phys.off_py, phys.off_pz, idx)
        body_rot[i] = body_quat(phys, idx)
        assert_true(bone_map.bind(i, i))

    var full_mask = BoneMask(4)
    for i in range(4):
        full_mask.set_weight(i, 1.0)
    var rag_pose = animated.copy()
    var cfg = RagdollBlendConfig(0.75, BoneTransform(Vec3f(0.0, 0.0, 0.0), Quat.identity(), Vec3f(1.0, 1.0, 1.0)))
    var driven = skin_graph_apply_ragdoll(skel, rag_pose, bone_map, Span(body_pos), Span(body_rot), full_mask, cfg)
    assert_equal(driven, 4)
    assert_true(rag_pose.get_bone(0).pos.distance(animated.get_bone(0).pos) > 0.05)

    physics_joint_bank_destroy(joints, _free)
    physics_world_destroy(phys, _free)
    anim_clip_destroy(c_run, _free)
    anim_clip_destroy(c_walk, _free)
    anim_clip_destroy(c_idle, _free)
    skeleton_destroy(skel, _free)
    print("ANIM_RAGDOLL PASS | driven=", driven, "pelvis_y=", rag_pose.get_bone(0).pos.y)
