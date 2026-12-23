"""Standalone isolated verification test for `malphas_animation` (depends ONLY on `math`, zero FFI)."""

from std.collections import List
from std.math import cos, sin
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_true
from math import HALF_PI, Mat3x4, Quat, Vec3f
from animation import (
    CURVE_CUBIC_HERMITE,
    CURVE_LINEAR,
    WRAP_CLAMP,
    WRAP_LOOP,
    AnimClipAsset,
    AnimStateMachine,
    BoneMask,
    BoneTransform,
    PoseBuffer,
    ScalarKeyframe,
    SkeletonAsset,
    TransformKeyframe,
    anim_clip_init_in_buffer,
    anim_clip_required_bytes,
    anim_clip_sample_pose,
    anim_clip_set_keyframe,
    anim_compute_skin_palette,
    anim_extract_root_motion,
    anim_pose_apply_additive,
    anim_pose_blend,
    anim_pose_blend_masked,
    anim_pose_make_additive,
    anim_solve_look_at_ik,
    anim_solve_two_bone_ik,
    eval_scalar_curve,
    eval_transform_curve,
    skeleton_build_branch_mask,
    skeleton_compute_inv_bind_from_bind_pose,
    skeleton_init_in_buffer,
    skeleton_required_bytes,
    skeleton_set_bone,
    verify_anim_core_layouts,
    verify_curve_layouts,
)
from animation.rig_pool import verify_anim_layouts


def _angle_between(a: Quat, b: Quat) -> Float32:
    var d = a.mul(b.conjugate())
    return Float32(2.0) * Vec3f(d.x, d.y, d.z).length()


def _random(mut state: UInt64) -> Float32:
    state = state * 6364136223846793005 + 1442695040888963407
    return Float32(Int(state >> 40)) / Float32(1 << 24)


def test_skeleton_ibm_skinning_and_curves() raises:
    verify_anim_core_layouts()
    verify_curve_layouts()
    verify_anim_layouts()

    var skel_buf = List[UInt8](length=Int(skeleton_required_bytes(4)) + 64, fill=0)
    var skel = SkeletonAsset.empty()
    assert_true(skeleton_init_in_buffer(skel, Int(skel_buf.unsafe_ptr()), UInt64(len(skel_buf)), 4))
    assert_true(skeleton_set_bone(skel, 0, -1, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(skeleton_set_bone(skel, 1, 0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(skeleton_set_bone(skel, 2, 1, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(skeleton_set_bone(skel, 3, 2, 0.0, 0.5, 0.0, 0.0, 0.0, 0.0, 1.0))
    skeleton_compute_inv_bind_from_bind_pose(skel)

    # Bind pose skinning must produce identity skinning matrices (model * inv_bind == I)
    var pose = PoseBuffer(4)
    for b in range(4):
        pose.set_bone(b, skel.bind_transform(b))
    var model_mats = Array[Mat3x4, 4](fill=Mat3x4.identity())
    var skin_mats = Array[Mat3x4, 4](fill=Mat3x4.identity())
    anim_compute_skin_palette(
        skel,
        pose,
        Pointer[Mat3x4, MutUntrackedOrigin](unsafe_from_address=Int(model_mats.unsafe_ptr())),
        Pointer[Mat3x4, MutUntrackedOrigin](unsafe_from_address=Int(skin_mats.unsafe_ptr())),
    )
    assert_almost_equal(model_mats[3].c3y, Float32(2.5), atol=1e-4)
    assert_almost_equal(skin_mats[3].c3y, Float32(0.0), atol=1e-4)
    assert_almost_equal(skin_mats[3].c1y, Float32(1.0), atol=1e-4)

    var keys = Array[ScalarKeyframe, 2](fill=ScalarKeyframe(0.0, 0.0, 0.0, 0.0))
    keys[1] = ScalarKeyframe(1.0, 10.0, 0.0, 0.0)
    var mid_lin = eval_scalar_curve(
        Pointer[ScalarKeyframe, ImmAnyOrigin](unsafe_from_address=Int(keys.unsafe_ptr())),
        2, 0.5, CURVE_LINEAR, WRAP_LOOP,
    )
    assert_almost_equal(mid_lin, Float32(5.0), atol=1e-4)
    var mid_herm = eval_scalar_curve(
        Pointer[ScalarKeyframe, ImmAnyOrigin](unsafe_from_address=Int(keys.unsafe_ptr())),
        2, 0.5, CURVE_CUBIC_HERMITE, WRAP_LOOP,
    )
    assert_almost_equal(mid_herm, Float32(5.0), atol=1e-4)


def test_blend_masks_additive_root_motion_and_fsm() raises:
    var skel_buf = List[UInt8](length=Int(skeleton_required_bytes(4)) + 64, fill=0)
    var skel = SkeletonAsset.empty()
    assert_true(skeleton_init_in_buffer(skel, Int(skel_buf.unsafe_ptr()), UInt64(len(skel_buf)), 4))
    assert_true(skeleton_set_bone(skel, 0, -1, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(skeleton_set_bone(skel, 1, 0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(skeleton_set_bone(skel, 2, 1, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(skeleton_set_bone(skel, 3, 2, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0))

    var c0_buf = List[UInt8](length=Int(anim_clip_required_bytes(4, 2)) + 64, fill=0)
    var c1_buf = List[UInt8](length=Int(anim_clip_required_bytes(4, 2)) + 64, fill=0)
    var c0 = AnimClipAsset.empty()
    var c1 = AnimClipAsset.empty()
    assert_true(anim_clip_init_in_buffer(c0, Int(c0_buf.unsafe_ptr()), UInt64(len(c0_buf)), 4, 2, 1.0, True))
    assert_true(anim_clip_init_in_buffer(c1, Int(c1_buf.unsafe_ptr()), UInt64(len(c1_buf)), 4, 2, 1.0, True))

    # Clip 0 moves root from z=0 to z=4 over 1s; Clip 1 raises arm bone 2 to x=2
    assert_true(anim_clip_set_keyframe(c0, 0, 0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(anim_clip_set_keyframe(c0, 1, 0, 0.0, 0.0, 4.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(anim_clip_set_keyframe(c1, 0, 2, 2.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(anim_clip_set_keyframe(c1, 1, 2, 2.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0))

    # Root motion continuity across loop boundary [0.75s -> 1.25s] == +2.0m in Z
    var rm = anim_extract_root_motion(c0, 0.75, 1.25, 0)
    assert_true(rm.valid)
    assert_almost_equal(rm.delta_pos.z, Float32(2.0), atol=1e-3)

    # Partial-body BoneMask on branch starting at bone 2
    var mask = BoneMask(4, 0.0)
    skeleton_build_branch_mask(skel, 2, mask, 1.0)
    assert_almost_equal(mask.get_weight(0), Float32(0.0), atol=1e-5)
    assert_almost_equal(mask.get_weight(1), Float32(0.0), atol=1e-5)
    assert_almost_equal(mask.get_weight(2), Float32(1.0), atol=1e-5)
    assert_almost_equal(mask.get_weight(3), Float32(1.0), atol=1e-5)
    var wspan = mask.weights_span()
    assert_equal(len(wspan), 4)
    assert_almost_equal(wspan[0], Float32(0.0), atol=1e-5)
    assert_almost_equal(wspan[2], Float32(1.0), atol=1e-5)

    var p0 = PoseBuffer(4); var p1 = PoseBuffer(4); var pm = PoseBuffer(4)
    anim_clip_sample_pose(c0, 0.5, p0)
    anim_clip_sample_pose(c1, 0.5, p1)
    var bspan = p0.bones_span()
    assert_equal(len(bspan), 4)
    assert_almost_equal(bspan[0].pos.z, Float32(2.0), atol=1e-4)
    anim_pose_blend_masked(p0, p1, mask, 1.0, pm)
    assert_almost_equal(pm.get_bone(0).pos.z, Float32(2.0), atol=1e-4)
    assert_almost_equal(pm.get_bone(2).pos.x, Float32(2.0), atol=1e-4)

    # Additive round-trip
    var delta = PoseBuffer(4); var applied = PoseBuffer(4)
    anim_pose_make_additive(p1, p0, delta)
    anim_pose_apply_additive(p0, delta, 0.5, applied)
    assert_almost_equal(applied.get_bone(2).pos.x, Float32(1.0), atol=1e-4)

    # State machine crossfade transition
    var clips = Array[AnimClipAsset, 2](fill=c0)
    clips[1] = c1
    var fsm = AnimStateMachine()
    var s_walk = fsm.add_state(0, 1.0, True)
    var s_aim = fsm.add_state(1, 1.0, True)
    _ = fsm.add_transition(s_walk, s_aim, 42, 0.2)
    fsm.trigger(42)
    fsm.update(0.05, Pointer[AnimClipAsset, ImmAnyOrigin](unsafe_from_address=Int(clips.unsafe_ptr())), 2)
    fsm.update(0.10, Pointer[AnimClipAsset, ImmAnyOrigin](unsafe_from_address=Int(clips.unsafe_ptr())), 2)
    assert_equal(fsm.current_state, s_aim)
    assert_true(fsm.is_blending())
    var pfsm = PoseBuffer(4)
    fsm.sample_pose(Pointer[AnimClipAsset, ImmAnyOrigin](unsafe_from_address=Int(clips.unsafe_ptr())), 2, pfsm)
    assert_almost_equal(pfsm.get_bone(2).pos.x, Float32(1.0), atol=1e-3)


def test_state_looping_on_shared_clip() raises:
    var buf = List[UInt8](length=Int(anim_clip_required_bytes(1, 2)) + 64, fill=0)
    var pose = PoseBuffer(1)
    for clip_loops in [False, True]:
        var clip = AnimClipAsset.empty()
        assert_true(anim_clip_init_in_buffer(clip, Int(buf.unsafe_ptr()), UInt64(len(buf)), 1, 2, 1.0, clip_loops))
        assert_true(anim_clip_set_keyframe(clip, 1, 0, 0.0, 0.0, 4.0, 0.0, 0.0, 0.0, 1.0))
        var clips = Pointer[AnimClipAsset, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=clip)))
        for state_loops in [False, True]:
            var fsm = AnimStateMachine()
            _ = fsm.add_state(0, looping=state_loops)
            _ = fsm.add_state(0, looping=not state_loops)
            fsm.update(1.25, clips, 1)
            fsm.sample_pose(clips, 1, pose)
            assert_equal(pose.get_bone(0).pos.z, Float32(1.0 if state_loops else 4.0))

            fsm.current_time_s = 0.0
            fsm.force_state(1, 2.5)
            fsm.update(1.25, clips, 1)
            fsm.sample_pose(clips, 1, pose)
            assert_equal(pose.get_bone(0).pos.z, Float32(2.5))

            _ = fsm.add_transition(1, 0, exit_time_norm=0.5)
            fsm.update(0.25, clips, 1)
            assert_equal(fsm.current_state, 1 if state_loops else 0)
        anim_clip_sample_pose(clip, 1.25, pose)
        assert_equal(pose.get_bone(0).pos.z, Float32(1.0 if clip_loops else 4.0))
    _ = buf.unsafe_ptr()


def test_two_bone_and_look_at_ik() raises:
    var skel_buf = List[UInt8](length=Int(skeleton_required_bytes(3)) + 64, fill=0)
    var skel = SkeletonAsset.empty()
    assert_true(skeleton_init_in_buffer(skel, Int(skel_buf.unsafe_ptr()), UInt64(len(skel_buf)), 3))
    assert_true(skeleton_set_bone(skel, 0, -1, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(skeleton_set_bone(skel, 1, 0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(skeleton_set_bone(skel, 2, 1, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0))

    var pose = PoseBuffer(3)
    for b in range(3):
        pose.set_bone(b, skel.bind_transform(b))

    var target = Vec3f(1.0, 1.0, 0.0)
    var pole = Vec3f(0.0, 1.0, 1.0)
    assert_true(anim_solve_two_bone_ik(skel, pose, 0, 1, 2, target, pole, 1.0))

    # Forward kinematics check: end effector reaches target within 1e-3
    var w0 = pose.get_bone(0)
    var w1 = w0.mul(pose.get_bone(1))
    var w2 = w1.mul(pose.get_bone(2))
    assert_true(w2.pos.distance(target) < Float32(1e-3))

    # LookAt IK aligns bone 0 forward (+Z) toward +X within max_angle_rad
    var lpose = PoseBuffer(3)
    for b in range(3):
        lpose.set_bone(b, skel.bind_transform(b))
    assert_true(anim_solve_look_at_ik(skel, lpose, 0, Vec3f(5.0, 0.0, 0.0), Vec3f(0.0, 0.0, 1.0), HALF_PI, 1.0))
    var new_fwd = lpose.get_bone(0).rot.rotate_vec3(Vec3f(0.0, 0.0, 1.0))
    assert_almost_equal(new_fwd.x, Float32(1.0), atol=1e-3)


def test_root_motion_composes_over_splits() raises:
    """A quarter turn of radius 1 per cycle: four cycles close the circle, however the interval is cut."""
    var buf = List[UInt8](length=Int(anim_clip_required_bytes(1, 9)) + 64, fill=0)
    var clip = AnimClipAsset.empty()
    assert_true(anim_clip_init_in_buffer(clip, Int(buf.unsafe_ptr()), UInt64(len(buf)), 1, 9, 1.0, True))
    for k in range(9):
        var th = Float32(k) * HALF_PI / 8.0
        var q = Quat.from_yaw(th)
        assert_true(anim_clip_set_keyframe(clip, k, 0, 1.0 - cos(th), 0.0, sin(th), q.x, q.y, q.z, q.w))

    var rng = UInt64(11)
    var t = Float32(0.3)
    var pos = Vec3f(0.0, 0.0, 0.0)
    var rot = Quat.identity()
    while t < 9.3:
        var next = min(t + _random(rng) * 2.5, Float32(9.3))
        var step = anim_extract_root_motion(clip, t, next)
        pos = pos + rot.rotate_vec3(step.delta_pos)
        rot = rot.mul(step.delta_rot).normalized()
        t = next
    var whole = anim_extract_root_motion(clip, 0.3, 9.3)
    assert_true(pos.distance(whole.delta_pos) < 1e-4)
    assert_true(_angle_between(rot, whole.delta_rot) < 1e-4)

    var circle = anim_extract_root_motion(clip, 0.3, 4.3)
    assert_true(circle.delta_pos.length() < 1e-4)
    assert_true(_angle_between(circle.delta_rot, Quat.identity()) < 1e-4)

    # Backwards is the inverse motion.
    var back = anim_extract_root_motion(clip, 9.3, 0.3)
    assert_true((whole.delta_pos + whole.delta_rot.rotate_vec3(back.delta_pos)).length() < 1e-4)

    # Every cycle of a straight walk counts: 2.5 cycles of 1 m.
    assert_true(anim_clip_set_keyframe(clip, 0, 0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    for k in range(1, 9):
        assert_true(anim_clip_set_keyframe(clip, k, 0, 0.0, 0.0, Float32(k) / 8.0, 0.0, 0.0, 0.0, 1.0))
    assert_almost_equal(anim_extract_root_motion(clip, 0.25, 2.75).delta_pos.z, Float32(2.5), atol=1e-5)
    _ = buf.unsafe_ptr()


def _tip(skel: SkeletonAsset, pose: PoseBuffer) -> Vec3f:
    var world = pose.get_bone(0)
    for b in range(1, pose.bone_count):
        world = world.mul(pose.get_bone(b))
    return world.pos


def _bind(skel: SkeletonAsset) -> PoseBuffer:
    var pose = PoseBuffer(Int(skel.bone_count))
    for b in range(Int(skel.bone_count)):
        pose.set_bone(b, skel.bind_transform(b))
    return pose^


def test_two_bone_ik_edge_cases() raises:
    var buf = List[UInt8](length=Int(skeleton_required_bytes(4)) + 64, fill=0)
    var skel = SkeletonAsset.empty()
    assert_true(skeleton_init_in_buffer(skel, Int(buf.unsafe_ptr()), UInt64(len(buf)), 4))
    # Twist bone 1 sits between the upper bone 0 and the elbow 2.
    var q = Quat.from_axis_angle(Vec3f(0.0, 1.0, 0.0), 0.9)
    assert_true(skeleton_set_bone(skel, 0, -1, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    assert_true(skeleton_set_bone(skel, 1, 0, 0.0, -0.5, 0.0, q.x, q.y, q.z, q.w))
    assert_true(skeleton_set_bone(skel, 2, 1, 0.0, -0.5, 0.05, 0.0, 0.0, 0.0, 1.0))
    assert_true(skeleton_set_bone(skel, 3, 2, 0.0, -1.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    var pole = Vec3f(0.0, -1.0, 5.0)
    var pose = _bind(skel)
    var target = Vec3f(0.6, -1.2, 0.4)
    assert_true(anim_solve_two_bone_ik(skel, pose, 0, 2, 3, target, pole))
    assert_true(_tip(skel, pose).distance(target) < 1e-5)

    # A correction of about 1 mrad from a solved pose is applied, not dropped.
    var nudged = target + Vec3f(0.002, 0.0, 0.0)
    assert_true(anim_solve_two_bone_ik(skel, pose, 0, 2, 3, nudged, pole))
    assert_true(_tip(skel, pose).distance(nudged) < 1e-5)

    # Out of reach: the limb straightens to its full length toward the target.
    var far = Vec3f(0.0, 0.0, 9.0)
    pose = _bind(skel)
    assert_true(anim_solve_two_bone_ik(skel, pose, 0, 2, 3, far, far * 2.0))
    var reach = Vec3f(0.0, -1.0, 0.05).length() + 1.0
    assert_true(_tip(skel, pose).distance(Vec3f(0.0, 0.0, reach)) < 1e-5)

    # Broken chain and non-finite input leave the pose alone.
    pose = _bind(skel)
    assert_true(not anim_solve_two_bone_ik(skel, pose, 2, 0, 3, target, pole))
    var bad = Float32(0.0) / Float32(0.0)
    assert_true(not anim_solve_two_bone_ik(skel, pose, 0, 2, 3, Vec3f(bad, 0.0, 0.0), pole))
    assert_equal(pose.get_bone(0).rot.w, Float32(1.0))

    # Pole, limb and target on one line still bend the elbow.
    for b in range(1, 4):
        assert_true(skeleton_set_bone(
            skel, b, Int16(b - 1), 0.0, 0.0, Float32(0.0 if b == 1 else 1.0), 0.0, 0.0, 0.0, 1.0
        ))
    pose = _bind(skel)
    var near = Vec3f(0.0, 0.0, 1.2)
    assert_true(anim_solve_two_bone_ik(skel, pose, 0, 2, 3, near, near * 3.0))
    assert_true(_tip(skel, pose).distance(near) < 1e-5)

    # The look-at limit is an angle: targets beyond it turn exactly that far.
    for ang in [Float32(2.0), Float32(3.1)]:
        var look = _bind(skel)
        assert_true(anim_solve_look_at_ik(skel, look, 0, Vec3f(sin(ang), 0.0, cos(ang)), max_angle_rad=1.2))
        assert_almost_equal(_angle_between(look.get_bone(0).rot, Quat.identity()), 2.0 * sin(Float32(0.6)), atol=1e-5)
    _ = buf.unsafe_ptr()


def test_transform_curve_cubic_hermite() raises:
    """Catmull-Rom tangents reproduce a quadratic on uneven keys; a looping track keeps its velocity at the seam."""
    var times = [Float32(0.0), 0.5, 2.0, 3.0, 3.5]
    var keys = Array[TransformKeyframe, 5](fill=TransformKeyframe(0.0, 0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 0.0))
    for i in range(5):
        keys[i] = TransformKeyframe(times[i], times[i] * times[i], 0.0, 0.0, 1.0, 1.0, 1.0, 0.0)
    var ptr = Pointer[TransformKeyframe, ImmAnyOrigin](unsafe_from_address=Int(keys.unsafe_ptr()))
    for t in [Float32(0.8), 1.7, 2.4]:
        var got = eval_transform_curve(ptr, 5, t, CURVE_CUBIC_HERMITE, WRAP_CLAMP)
        assert_almost_equal(got.px, t * t, atol=1e-5)
        assert_almost_equal(got.sx, Float32(1.0), atol=1e-6)

    var h = Float32(1.0 / 512.0)
    var left = eval_transform_curve(ptr, 5, 3.5 - h, CURVE_CUBIC_HERMITE, WRAP_LOOP).px
    var right = eval_transform_curve(ptr, 5, 3.5 + h, CURVE_CUBIC_HERMITE, WRAP_LOOP).px
    var first = eval_transform_curve(ptr, 5, 0.0, CURVE_CUBIC_HERMITE, WRAP_LOOP).px
    # The sample past the seam restarts at the first key, so compare each side with its own end.
    assert_almost_equal((keys[4].px - left) / h, (right - first) / h, atol=0.1)


def test_short_pose_skins_to_bind() raises:
    var buf = List[UInt8](length=Int(skeleton_required_bytes(3)) + 64, fill=0)
    var skel = SkeletonAsset.empty()
    assert_true(skeleton_init_in_buffer(skel, Int(buf.unsafe_ptr()), UInt64(len(buf)), 3))
    for b in range(3):
        assert_true(skeleton_set_bone(skel, b, Int16(b - 1), 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    skeleton_compute_inv_bind_from_bind_pose(skel)
    var pose = _bind(skel)
    pose.bone_count = 1
    var model = Array[Mat3x4, 3](fill=Mat3x4.identity())
    var skin = Array[Mat3x4, 3](fill=Mat3x4(9.0, 9.0, 9.0, 9.0, 9.0, 9.0, 9.0, 9.0, 9.0, 9.0, 9.0, 9.0))
    anim_compute_skin_palette(
        skel, pose,
        Pointer[Mat3x4, MutUntrackedOrigin](unsafe_from_address=Int(model.unsafe_ptr())),
        Pointer[Mat3x4, MutUntrackedOrigin](unsafe_from_address=Int(skin.unsafe_ptr())),
    )
    assert_almost_equal(skin[2].c1y, Float32(1.0), atol=1e-6)
    assert_almost_equal(skin[2].c3y, Float32(0.0), atol=1e-6)
    _ = buf.unsafe_ptr()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
