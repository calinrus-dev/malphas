"""Standalone isolated verification test for `malphas_animation` (depends ONLY on `math`)."""

from std.collections import List
from std.ffi import external_call
from std.math import cos, sin
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_true
from math import HALF_PI, Mat3x4, Quat, Vec3f
from math.xform import FrustumSIMD
from animation import (
    CURVE_CUBIC_HERMITE,
    CURVE_LINEAR,
    WRAP_CLAMP,
    WRAP_LOOP,
    WRAP_PING_PONG,
    AnimClipAsset,
    AnimCue,
    AnimCueTrack,
    AnimStateMachine,
    BoneMask,
    BoneTransform,
    CueKind,
    CurveWrap,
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
    collect_cues_in_step,
    eval_scalar_curve,
    eval_transform_curve,
    skeleton_build_branch_mask,
    skeleton_compute_inv_bind_from_bind_pose,
    skeleton_init_in_buffer,
    skeleton_required_bytes,
    skeleton_set_bone,
    verify_anim_core_layouts,
    verify_cue_layouts,
    verify_curve_layouts,
)
from animation.rig_pool import (
    AnimRigPool,
    anim_cull_rigs_frustum_simd,
    anim_evaluate_visible_rigs_simd,
    anim_pool_destroy,
    anim_pool_init,
    anim_pool_palettes,
    anim_pool_set_rig,
    anim_rig_palette_slot,
    verify_anim_layouts,
)
from animation.skeleton import anim_clip_destroy, anim_clip_init, skeleton_destroy, skeleton_init


def _angle_between(a: Quat, b: Quat) -> Float32:
    var d = a.mul(b.conjugate())
    return Float32(2.0) * Vec3f(d.x, d.y, d.z).length()


def _rotvec(a: Quat, b: Quat) -> Vec3f:
    """Small rotation taking `b` to `a`, as a vector."""
    var d = a.mul(b.conjugate())
    var s: Float32 = -2.0 if d.w < 0.0 else 2.0
    return Vec3f(d.x, d.y, d.z) * s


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
    assert_equal(len(skel.parents()), 4)
    assert_equal(skel.parents()[3], Int16(2))
    assert_almost_equal(skel.inv_binds()[3].c3y, Float32(-2.5), atol=1e-4)
    skel.bind_col(1)[3] = 0.75
    assert_almost_equal(skel.bind_transform(3).pos.y, Float32(0.75), atol=1e-6)
    skel.bind_col(1)[3] = 0.5

    # Bind pose skinning must produce identity skinning matrices (model * inv_bind == I)
    var pose = PoseBuffer(4)
    for b in range(4):
        pose.set_bone(b, skel.bind_transform(b))
    var model_mats = Array[Mat3x4, 4](fill=Mat3x4.identity())
    var skin_mats = Array[Mat3x4, 4](fill=Mat3x4.identity())
    anim_compute_skin_palette(
        skel,
        pose,
        Span(model_mats),
        Span(skin_mats),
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

            # Only the target plays. The offset left at 0.5 s is 2 m with equal velocities, and half of it
            # remains at half the fade.
            fsm.current_time_s = 0.5
            fsm.force_state(1, 2.5)
            fsm.update(1.25, clips, 1)
            fsm.sample_pose(clips, 1, pose)
            assert_almost_equal(pose.get_bone(0).pos.z, Float32(5.0 if state_loops else 2.0), atol=1e-4)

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


def test_interrupted_transitions_stay_continuous() raises:
    """Seeded random interruptions: the shown pose keeps its value and velocity, then equals the target."""
    var rng = UInt64(7)
    var span = Int(anim_clip_required_bytes(3, 2)) + 64
    var buffers = List[UInt8](length=4 * span, fill=0)
    var clips = List[AnimClipAsset]()
    var fsm = AnimStateMachine()
    for c in range(4):
        var clip = AnimClipAsset.empty()
        assert_true(anim_clip_init_in_buffer(
            clip, Int(buffers.unsafe_ptr()) + c * span, UInt64(span), 3, 2, 64.0, False
        ))
        for b in range(3):
            var axis = Vec3f(_random(rng) - 0.5, _random(rng) - 0.5, _random(rng) - 0.5)
            var q0 = Quat.from_axis_angle(axis, _random(rng) * 2.0)
            var turn = Vec3f(_random(rng) - 0.5, _random(rng) - 0.5, _random(rng) - 0.5)
            var q1 = Quat.from_axis_angle(turn, 2.0).mul(q0)
            for k in range(2):
                var q = q0 if k == 0 else q1
                assert_true(anim_clip_set_keyframe(
                    clip, k, b, _random(rng), Float32(k * 64) * (_random(rng) - 0.5), _random(rng),
                    q.x, q.y, q.z, q.w, 1.0 + _random(rng), 1.0, 1.0,
                ))
        clips.append(clip)
        _ = fsm.add_state(c, 1.0 + Float32(c) * 0.25, False)
    var cp = Pointer[AnimClipAsset, ImmAnyOrigin](unsafe_from_address=Int(clips.unsafe_ptr()))
    var e = Float32(1.0 / 1024.0)
    var shown = [PoseBuffer(3), PoseBuffer(3), PoseBuffer(3), PoseBuffer(3), PoseBuffer(3)]

    fsm.update(0.5, cp, 4)
    for interruption in range(40):
        # Land anywhere in the running fade, then take samples 2e and e before the request.
        fsm.update(e + _random(rng) * 0.3, cp, 4)
        fsm.sample_pose(cp, 4, shown[0])
        fsm.update(e, cp, 4)
        fsm.sample_pose(cp, 4, shown[1])
        fsm.update(e, cp, 4)
        fsm.sample_pose(cp, 4, shown[2])
        # Every third request is replaced before any update.
        for _ in range(2 if interruption % 3 == 0 else 1):
            var next = (fsm.current_state + 1 + Int(_random(rng) * 3.0)) % 4
            fsm.force_state(next, 0.25 + _random(rng) * 0.25)
        fsm.sample_pose(cp, 4, shown[3])
        for b in range(3):
            assert_true(shown[3].get_bone(b).pos.distance(shown[2].get_bone(b).pos) < 1e-6)
        fsm.update(e, cp, 4)
        fsm.sample_pose(cp, 4, shown[3])
        fsm.update(e, cp, 4)
        fsm.sample_pose(cp, 4, shown[4])
        for b in range(3):
            var a2 = shown[0].get_bone(b); var a1 = shown[1].get_bone(b); var at = shown[2].get_bone(b)
            var c1 = shown[3].get_bone(b); var c2 = shown[4].get_bone(b)
            # Second-order one-sided differences on both sides of the request.
            var before = (at.pos * 3.0 - a1.pos * 4.0 + a2.pos) * (0.5 / e)
            var after = (c1.pos * 4.0 - at.pos * 3.0 - c2.pos) * (0.5 / e)
            assert_true(before.distance(after) < 0.05)
            var spin_before = (_rotvec(at.rot, a1.rot) * 4.0 - _rotvec(at.rot, a2.rot)) * (0.5 / e)
            var spin_after = (_rotvec(c1.rot, at.rot) * 4.0 - _rotvec(c2.rot, at.rot)) * (0.5 / e)
            assert_true(spin_before.distance(spin_after) < 0.05)
            var grow_before = (at.scale * 3.0 - a1.scale * 4.0 + a2.scale) * (0.5 / e)
            var grow_after = (c1.scale * 4.0 - at.scale * 3.0 - c2.scale) * (0.5 / e)
            assert_true(grow_before.distance(grow_after) < 0.05)

    fsm.update(0.5, cp, 4)
    assert_true(not fsm.is_blending())
    var expected = PoseBuffer(3)
    anim_clip_sample_pose(clips[fsm.current_state], fsm.current_time_s, expected)
    fsm.sample_pose(cp, 4, shown[0])
    for b in range(3):
        assert_equal(shown[0].get_bone(b).pos.y, expected.get_bone(b).pos.y)
        assert_equal(shown[0].get_bone(b).rot.w, expected.get_bone(b).rot.w)
    _ = buffers^
    _ = clips^


def test_transition_velocity_from_a_one_shot_end() raises:
    """A one-shot that holds an end leaves it at rest. The step that has just arrived keeps its velocity."""
    var span = Int(anim_clip_required_bytes(1, 2)) + 64
    var buf = List[UInt8](length=2 * span, fill=0)
    var ramp = AnimClipAsset.empty()
    var rest = AnimClipAsset.empty()
    assert_true(anim_clip_init_in_buffer(ramp, Int(buf.unsafe_ptr()), UInt64(span), 1, 2, 1.0, False))
    assert_true(anim_clip_init_in_buffer(rest, Int(buf.unsafe_ptr()) + span, UInt64(span), 1, 2, 1.0, False))
    assert_true(anim_clip_set_keyframe(ramp, 1, 0, 10.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    var clips = [ramp, rest]
    var cp = Pointer[AnimClipAsset, ImmAnyOrigin](unsafe_from_address=Int(clips.unsafe_ptr()))
    var pose = PoseBuffer(1)
    # Ramp speed, steps taken before leaving it, pose it then shows, velocity expected there.
    var speeds = [Float32(1.0), 1.0, -1.0, -1.0]
    var steps = [3, 2, 1, 0]
    var shows = [Float32(10.0), 10.0, 0.0, 0.0]
    var rates = [Float32(0.0), 10.0, 0.0, 0.0]
    for i in range(4):
        var fsm = AnimStateMachine()
        _ = fsm.add_state(0, speeds[i], False)
        _ = fsm.add_state(1, 1.0, False)
        for _ in range(steps[i]):
            fsm.update(0.5, cp, 2)
        fsm.force_state(1, 0.25)
        var e = Float32(1.0 / 8192.0)
        fsm.update(e, cp, 2)
        fsm.sample_pose(cp, 2, pose)
        assert_almost_equal((pose.get_bone(0).pos.x - shows[i]) / e, rates[i], atol=0.05)
        if rates[i] == 0.0:
            # The offset starts at rest, so it only shrinks: no step outside [0, 10].
            for _ in range(32):
                fsm.update(1.0 / 128.0, cp, 2)
                fsm.sample_pose(cp, 2, pose)
                assert_true(pose.get_bone(0).pos.x >= -1e-5 and pose.get_bone(0).pos.x <= shows[i] + 1e-5)
    _ = buf.unsafe_ptr()
    _ = clips^


def test_looping_clock_keeps_time_after_nine_hours() raises:
    var buf = List[UInt8](length=Int(anim_clip_required_bytes(1, 2)) + 64, fill=0)
    var clip = AnimClipAsset.empty()
    assert_true(anim_clip_init_in_buffer(clip, Int(buf.unsafe_ptr()), UInt64(len(buf)), 1, 2, 3.0, True))
    assert_true(anim_clip_set_keyframe(clip, 1, 0, 0.0, 0.0, 3.0, 0.0, 0.0, 0.0, 1.0))
    var clips = Pointer[AnimClipAsset, ImmAnyOrigin](unsafe_from_address=Int(Pointer(to=clip)))
    var fsm = AnimStateMachine()
    _ = fsm.add_state(0)
    fsm.update(32766.0, clips, 1)
    for _ in range(600):
        fsm.update(1.0 / 60.0, clips, 1)
    var pose = PoseBuffer(1)
    fsm.sample_pose(clips, 1, pose)
    # (32766 + 10) mod 3 = 1.
    assert_almost_equal(pose.get_bone(0).pos.z, Float32(1.0), atol=1e-3)
    assert_true(fsm.current_time_s < 3.0)
    _ = buf.unsafe_ptr()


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
        Span(model),
        Span(skin),
    )
    assert_almost_equal(skin[2].c1y, Float32(1.0), atol=1e-6)
    assert_almost_equal(skin[2].c3y, Float32(0.0), atol=1e-6)
    _ = buf.unsafe_ptr()


def _cue(tag: Int, time_s: Float32) -> AnimCue:
    return AnimCue(UInt64(tag), time_s, CueKind.audio.to_u32(), UInt32(tag), time_s)


def _fired(times: List[Float32], wrap: CurveWrap) raises -> String:
    """Tags fired by the steps between consecutive `times` on a 1 s clip, with `|` after each step."""
    var storage = Array[AnimCue, 5](fill=_cue(0, 0.0))
    var track = AnimCueTrack(Span(storage))
    # Out of order: 1 at the start, 2 and 3 together, 4 at the end, 5 past it.
    for cue in [_cue(4, 1.0), _cue(2, 0.5), _cue(5, 1.5), _cue(1, 0.0), _cue(3, 0.5)]:
        assert_true(track.insert(cue))
    var hits = Array[AnimCue, 32](fill=_cue(0, 0.0))
    var text = String()
    for i in range(1, len(times)):
        var n = collect_cues_in_step(track, times[i - 1], times[i], 1.0, wrap, Span(hits))
        for h in range(n):
            text += String(hits[h].tag_hash)
        text += "|"
    return text


def test_cue_track_insertion() raises:
    verify_cue_layouts()
    for kind in [CueKind.audio, CueKind.vfx, CueKind.gameplay, CueKind.custom]:
        assert_true(CueKind.from_u32(kind.to_u32()) == kind)
    assert_true(CueKind.from_u32(77) == CueKind.custom)

    var storage = Array[AnimCue, 4](fill=_cue(0, 0.0))
    var track = AnimCueTrack(Span(storage))
    var inf = Float32(1e38) * Float32(10.0)
    for bad in [Float32(-0.1), inf, inf - inf]:
        assert_true(not track.insert(_cue(9, bad)))
    for cue in [_cue(3, 0.75), _cue(1, 0.25), _cue(4, 0.75), _cue(2, 0.5)]:
        assert_true(track.insert(cue))
    assert_true(not track.insert(_cue(9, 0.1)))
    for i in range(4):
        assert_equal(track.storage[i].tag_hash, UInt64(i + 1))


def test_cue_steps_by_wrap_mode() raises:
    # Clamp: both ends fire once, also when the clock stops at the end or runs past it.
    assert_equal(_fired([0.25, 0.75], WRAP_CLAMP), "23|")
    assert_equal(_fired([0.0, 0.0, 0.5, 0.75, 1.0, 1.0, 1.25], WRAP_CLAMP), "|1|23|4|||")
    assert_equal(_fired([-0.5, 0.0, 1.25, 2.0], WRAP_CLAMP), "|1234||")
    assert_equal(_fired([1.0, 0.5, 0.0, -1.0], WRAP_CLAMP), "4|321||")

    # Loop: the end of a cycle fires before the start of the next one.
    assert_equal(_fired([0.75, 1.25], WRAP_LOOP), "41|")
    assert_equal(_fired([0.75, 1.0, 1.25], WRAP_LOOP), "4|1|")
    assert_equal(_fired([0.25, 3.25], WRAP_LOOP), "234123412341|")
    assert_equal(_fired([1.25, 1.0, 0.75], WRAP_LOOP), "1|4|")
    assert_equal(_fired([-0.25, 0.25], WRAP_LOOP), "41|")

    # Ping-pong: each turn fires once and the way back runs in reverse order.
    assert_equal(_fired([0.25, 1.75], WRAP_PING_PONG), "23432|")
    assert_equal(_fired([0.75, 1.0, 1.25, 2.0, 2.25], WRAP_PING_PONG), "|4|32|1|")
    assert_equal(_fired([0.0, 4.0], WRAP_PING_PONG), "123432123432|")
    assert_equal(_fired([2.25, 1.75, 0.75], WRAP_PING_PONG), "1|234|")


def test_cue_steps_split_without_loss() raises:
    """Any split of a playback range fires the same cues as one step over it."""
    var seed: UInt64 = 7
    for wrap in [WRAP_CLAMP, WRAP_LOOP, WRAP_PING_PONG]:
        for start in [Float32(-2.0), 0.0, 1000.0]:
            for direction in [Float32(1.0), -1.0]:
                var times: List[Float32] = [start]
                var now = start
                while abs(now - start) < 4.0:
                    # Quarter steps land on the cues and on the seams, zero ones repeat a time.
                    now += direction * Float32(Int(_random(seed) * 4.0)) * 0.25
                    times.append(now)
                var whole = _fired([start, now], wrap)
                assert_equal(_fired(times, wrap).replace("|", ""), whole.replace("|", ""))


def test_cue_output_and_time_bounds() raises:
    var storage = Array[AnimCue, 2](fill=_cue(0, 0.0))
    var track = AnimCueTrack(Span(storage))
    var hits = Array[AnimCue, 4](fill=_cue(9, 0.0))
    assert_equal(collect_cues_in_step(track, 0.0, 1e30, 1.0, WRAP_LOOP, Span(hits)), 0)
    assert_true(track.insert(_cue(2, 1.0)))
    var inf = Float32(1e38) * Float32(10.0)
    # Only cues past the clip: a long step has nothing to fire.
    assert_equal(collect_cues_in_step(track, 0.0, 1e30, 0.5, WRAP_LOOP, Span(hits)), 0)
    for bad in [inf, inf - inf]:
        assert_equal(collect_cues_in_step(track, 0.0, bad, 1.0, WRAP_LOOP, Span(hits)), 0)
    assert_equal(collect_cues_in_step(track, 0.0, 1.0, 0.0, WRAP_CLAMP, Span(hits)), 0)
    assert_equal(collect_cues_in_step(track, 0.0, 1e30, 1.0, WRAP_PING_PONG, Span(hits)), 4)

    assert_true(track.insert(_cue(1, 0.0)))
    hits[3] = _cue(9, 0.0)
    assert_equal(collect_cues_in_step(track, 0.0, 9.0, 1.0, WRAP_LOOP, Span(hits)[:3]), 3)
    # The earliest cues are kept and nothing is written past the span.
    assert_equal(hits[0].tag_hash, 1)
    assert_equal(hits[1].tag_hash, 2)
    assert_equal(hits[2].tag_hash, 1)
    assert_equal(hits[3].tag_hash, 9)
    assert_equal(collect_cues_in_step(track, 0.0, 9.0, 1.0, WRAP_LOOP, Span(hits)[:0]), 0)


def _alloc(size_bytes: UInt64, align_bytes: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    return OpaquePointer[MutUntrackedOrigin](
        unsafe_from_address=external_call["aligned_alloc", Int](UInt64(align_bytes), size_bytes)
    )


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size_bytes: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def _check_rig_pool(n_bones: Int, n_keys: Int, n_rigs: Int, looping: Bool) raises:
    """The batched pool against one `anim_clip_sample_pose` and FK pass per rig."""
    var rng: UInt64 = 7
    var skel = SkeletonAsset.empty()
    assert_true(skeleton_init(skel, _alloc, n_bones))
    var clip = AnimClipAsset.empty()
    assert_true(anim_clip_init(clip, _alloc, n_bones, n_keys, 1.5, looping))
    for b in range(n_bones):
        var parent = -1 if b % 9 == 0 else b - 1 - b % 2
        assert_true(skeleton_set_bone(skel, b, Int16(parent), 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 1.0))
        for k in range(n_keys):
            var q = Quat(_random(rng) - 0.5, _random(rng) - 0.5, _random(rng) - 0.5, _random(rng) - 0.5).normalized()
            assert_true(anim_clip_set_keyframe(
                clip, k, b, _random(rng), _random(rng), _random(rng), q.x, q.y, q.z, q.w,
                0.9 + _random(rng) * 0.2, 0.9 + _random(rng) * 0.2, 0.9 + _random(rng) * 0.2,
            ))
    var pool = AnimRigPool.empty()
    assert_true(anim_pool_init(pool, _alloc, n_rigs, n_bones))
    var times = List[Float32]()
    for r in range(n_rigs):
        times.append(_random(rng) * 4.0 - 1.0)
        var x = Float32(100.0 if r % 3 == 1 else 0.0)
        assert_true(anim_pool_set_rig(pool, r, times[r], 0, x - 1.0, -1.0, -1.0, x + 1.0, 1.0, 1.0))
    var box = FrustumSIMD.from_planes(
        1.0, 0.0, 0.0, 9.0, -1.0, 0.0, 0.0, 9.0, 0.0, 1.0, 0.0, 9.0,
        0.0, -1.0, 0.0, 9.0, 0.0, 0.0, 1.0, 9.0, 0.0, 0.0, -1.0, 9.0,
    )
    var visible = anim_cull_rigs_frustum_simd(pool, box)
    assert_equal(Int(visible), n_rigs - (n_rigs + 1) // 3)
    assert_equal(anim_evaluate_visible_rigs_simd(pool, skel, clip, anim_pool_palettes(pool)), visible)

    var pose = PoseBuffer(0)
    var model = List[Mat3x4](length=n_bones, fill=Mat3x4.identity())
    var skin = List[Mat3x4](length=n_bones, fill=Mat3x4.identity())
    var got = anim_pool_palettes(pool).unsafe_bitcast[Float32]()
    var next_slot = 0
    for r in range(n_rigs):
        if r % 3 == 1:
            assert_equal(anim_rig_palette_slot(pool, r), -1)
            continue
        assert_equal(anim_rig_palette_slot(pool, r), Int32(next_slot))
        anim_clip_sample_pose(clip, times[r], pose)
        anim_compute_skin_palette(skel, pose, Span(model), Span(skin))
        var want = model.unsafe_ptr().unsafe_bitcast[Float32]()
        for i in range(n_bones * 12):
            assert_almost_equal(got[unsafe_offset=next_slot * n_bones * 12 + i], want[unsafe_offset=i], atol=2e-5)
        next_slot += 1
    anim_pool_destroy(pool, _free)
    anim_clip_destroy(clip, _free)
    skeleton_destroy(skel, _free)


def test_rig_pool_matches_single_rig_path() raises:
    # Bone counts around the four-bone emission and 16-bone sampling blocks, rig counts with a partial last batch.
    for n_bones in [1, 3, 4, 17, 64]:
        _check_rig_pool(n_bones, 2, 50, True)
        _check_rig_pool(n_bones, 5, 29, False)


def test_one_shot_clock_stops_at_the_last_exit_of_its_state() raises:
    var fsm = AnimStateMachine()
    for _ in range(3):
        _ = fsm.add_state(0, 1.0, False)
    _ = fsm.add_transition(0, 1, trigger_id=1, exit_time_norm=3.0)
    _ = fsm.add_transition(1, 2, trigger_id=2, exit_time_norm=5.0)
    for _ in range(10):
        assert_true(not fsm.step(1.0, 1.0, 1.0, False))
    assert_almost_equal(fsm.current_time_s, Float32(3.0))
    _ = fsm.add_transition(-1, 2, trigger_id=3, exit_time_norm=4.0)
    assert_true(not fsm.step(0.5, 1.0, 1.0, False))
    assert_true(not fsm.step(0.5, 1.0, 1.0, False))
    assert_almost_equal(fsm.current_time_s, Float32(4.0))
    fsm.trigger(3)
    assert_true(fsm.step(0.5, 1.0, 1.0, False))
    assert_equal(fsm.current_state, 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
