"""Blendspaces, weighted and additive pose blending, and root motion of `animation.blend_tree` (zero FFI)."""

from std.collections import List
from std.math import cos, isfinite, sin
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true
from math import PI, Quat, Vec3f
from animation import (
    MAX_BLEND_SAMPLES,
    AnimClipAsset,
    BlendSpace1D,
    BlendSpace2D,
    BlendWeights,
    BoneMask,
    BoneTransform,
    PoseBuffer,
    anim_clip_init_in_buffer,
    anim_clip_required_bytes,
    anim_clip_sample_bone,
    anim_clip_sample_pose,
    anim_clip_set_keyframe,
    apply_additive_pose,
    blend_poses_weighted,
    extract_root_motion_delta,
    make_additive_pose,
)

comptime NAN = Float32(0.0) / Float32(0.0)
comptime INF = Float32(1.0) / Float32(0.0)


def _assert_rotation(a: Quat, b: Quat, atol: Float64 = 1e-5) raises:
    """Same rotation, whichever the sign of the quaternion."""
    var s: Float32 = -1.0 if a.dot(b) < 0.0 else 1.0
    assert_almost_equal(a.x, b.x * s, atol=atol)
    assert_almost_equal(a.y, b.y * s, atol=atol)
    assert_almost_equal(a.z, b.z * s, atol=atol)
    assert_almost_equal(a.w, b.w * s, atol=atol)


def _assert_vec(a: Vec3f, b: Vec3f, atol: Float64 = 1e-5) raises:
    assert_almost_equal(a.x, b.x, atol=atol)
    assert_almost_equal(a.y, b.y, atol=atol)
    assert_almost_equal(a.z, b.z, atol=atol)


def _assert_bone(a: BoneTransform, b: BoneTransform, atol: Float64 = 1e-5) raises:
    _assert_vec(a.pos, b.pos, atol)
    _assert_rotation(a.rot, b.rot, atol)
    _assert_vec(a.scale, b.scale, atol)


def _locomotion_1d() raises -> BlendSpace1D:
    var space = BlendSpace1D()
    assert_true(space.add_sample(0.0, 2.0))
    assert_true(space.add_sample(1.5, 1.2))
    assert_true(space.add_sample(4.0, 0.8))
    assert_true(space.add_sample(7.0, 0.6))
    return space^


def test_blendspace_1d_weights() raises:
    assert_equal(BlendSpace1D().evaluate(1.0).count, 0)
    var space = _locomotion_1d()
    for bad in [Float32(7.0), Float32(3.0), NAN, INF]:
        assert_false(space.add_sample(bad, 1.0))
    for bad in [Float32(0.0), Float32(-1.0), NAN, INF]:
        assert_false(space.add_sample(9.0, bad))
    assert_equal(space.count, 4)

    # (query, only sample playing): knots, clamped ends and non-finite input.
    for c in [
        (Float32(0.0), 0), (Float32(1.5), 1), (Float32(4.0), 2), (Float32(7.0), 3),
        (Float32(-5.0), 0), (Float32(100.0), 3), (-INF, 0), (INF, 3), (NAN, 0),
    ]:
        var w = space.evaluate(c[0])
        assert_equal(w.count, 1)
        assert_equal(Int(w.indices[0]), c[1])
        assert_equal(w.weights[0], Float32(1.0))
        assert_equal(w.duration_s, space.durations[c[1]])

    var mid = space.evaluate(2.125)
    assert_equal(mid.count, 2)
    assert_equal(Int(mid.indices[0]), 1)
    assert_equal(Int(mid.indices[1]), 2)
    assert_almost_equal(mid.weights[1], Float32(0.25), atol=1e-6)
    for i in range(701):
        assert_equal(space.evaluate(Float32(i) * 0.01).weights.reduce_add(), Float32(1.0))


def test_phase_sync() raises:
    var space = _locomotion_1d()
    var w = space.evaluate(2.75)  # Halfway from walk (1.2 s) to run (0.8 s).
    assert_almost_equal(w.duration_s, Float32(1.0), atol=1e-6)
    assert_almost_equal(w.sync_phase(0.5, 0.25), Float32(0.75), atol=1e-6)
    assert_almost_equal(w.sync_phase(0.9, 0.2), Float32(0.1), atol=1e-6)
    assert_almost_equal(w.sync_phase(0.1, -0.2), Float32(0.9), atol=1e-6)
    assert_equal(w.sync_phase(0.0, -1e-12), Float32(0.0))
    assert_equal(BlendWeights.empty().sync_phase(0.3, 0.1), Float32(0.3))

    # The phase stays continuous while the speed, and with it the cycle length, sweeps from idle to sprint.
    var phase: Float32 = 0.0
    var dt: Float32 = 1.0 / 60.0
    for i in range(600):
        var step = space.evaluate(Float32(i) * (7.0 / 600.0)).sync_phase(phase, dt) - phase
        phase += step
        assert_true(phase >= 0.0 and phase < 1.0)
        if step < 0.0:
            step += 1.0
        assert_true(step >= dt / 2.0 - 1e-5 and step <= dt / 0.6 + 1e-5)


def _strafe_points() -> List[Tuple[Float32, Float32]]:
    """Idle, four walks and four runs, with the diagonals and an uneven spacing left to the interpolation."""
    return [
        (Float32(0.0), Float32(0.0)),
        (Float32(0.0), Float32(1.5)), (Float32(1.2), Float32(0.0)),
        (Float32(0.0), Float32(-1.0)), (Float32(-1.2), Float32(0.0)),
        (Float32(0.0), Float32(5.0)), (Float32(3.5), Float32(0.5)),
        (Float32(0.0), Float32(-2.5)), (Float32(-3.5), Float32(0.5)),
    ]


def _strafe_space() raises -> BlendSpace2D:
    var space = BlendSpace2D()
    var points = _strafe_points()
    for i in range(len(points)):
        assert_true(space.add_sample(points[i][0], points[i][1], 1.0 + 0.1 * Float32(i)))
    return space^


def _assert_partition(space: BlendSpace2D, x: Float32, y: Float32) raises:
    var all = space.sample_weights(x, y)
    assert_true(all.reduce_min() >= 0.0)
    assert_equal(all.reduce_add(), Float32(1.0))
    var kept = space.evaluate(x, y)
    var total: Float32 = 0.0
    for k in range(kept.count):
        assert_true(kept.weights[k] > 0.0)
        assert_true(kept.indices[k] >= 0 and Int(kept.indices[k]) < space.count)
        total += kept.weights[k]
    assert_equal(total, Float32(1.0))
    assert_true(isfinite(kept.duration_s) and kept.duration_s > 0.0)


def test_blendspace_2d_samples_and_partition() raises:
    var space = _strafe_space()
    assert_false(space.add_sample(1.2, 0.0, 1.0))
    assert_false(space.add_sample(NAN, 0.0, 1.0))
    assert_false(space.add_sample(0.0, INF, 1.0))
    assert_equal(BlendSpace2D().evaluate(0.0, 0.0).count, 0)

    var points = _strafe_points()
    for i in range(len(points)):
        var all = space.sample_weights(points[i][0], points[i][1])
        for j in range(MAX_BLEND_SAMPLES):
            assert_equal(all[j], Float32(1.0 if i == j else 0.0))
        var kept = space.evaluate(points[i][0], points[i][1])
        assert_equal(kept.count, 1)
        assert_equal(Int(kept.indices[0]), i)
        assert_equal(kept.duration_s, space.durations[i])

    for iy in range(21):
        for ix in range(21):
            _assert_partition(space, Float32(ix - 10) * 0.6, Float32(iy - 10) * 0.6)
    var odd: List[Float32] = [NAN, INF, -INF, 3.0e38, -3.0e38, 1.0e-40, 0.7]
    for x in odd:
        for y in odd:
            _assert_partition(space, x, y)
    assert_equal(space.sample_weights(NAN, 0.7), space.sample_weights(0.0, 0.7))

    # Collinear points have no triangulation. A ring of 16 without a center ties at the origin.
    var line = BlendSpace2D()
    var ring = BlendSpace2D()
    for i in range(MAX_BLEND_SAMPLES):
        var angle = Float32(i) * PI / 8.0
        assert_true(line.add_sample(Float32(i) - 4.0, 0.0, 1.0))
        assert_true(ring.add_sample(cos(angle), sin(angle), 1.0))
    assert_false(ring.add_sample(9.0, 9.0, 1.0))
    for i in range(41):
        var v = Float32(i - 20) * 0.1
        _assert_partition(line, v, v)
        _assert_partition(ring, v, -v)


def test_blendspace_2d_directional_and_smooth() raises:
    var space = BlendSpace2D()
    assert_true(space.add_sample(0.0, 0.0, 1.0))
    for speed in [Float32(1.0), Float32(3.0)]:
        assert_true(space.add_sample(0.0, speed, 1.0))
        assert_true(space.add_sample(speed, 0.0, 1.0))
    # A diagonal walk blends the two walks evenly. Neither idle nor the runs take over.
    var w = space.sample_weights(0.70710678, 0.70710678)
    assert_almost_equal(w[1], w[2], atol=1e-5)
    assert_true(w[1] > 0.45)

    # C1: halving the step halves the change of the slope. Across a crease it would stay the same.
    var strafe = _strafe_space()
    var worst = SIMD[DType.float32, 2](0.0)
    for level in range(2):
        var h = Float32(0.04) / Float32(1 << level)
        for i in range(720):
            var angle = Float32(i) * PI / 360.0
            var center = Vec3f(2.0 * cos(angle), 2.0 * sin(angle), 0.0)
            var dir = Vec3f(-sin(angle), cos(angle), 0.0) * h
            var a = strafe.sample_weights(center.x - dir.x, center.y - dir.y)
            var b = strafe.sample_weights(center.x, center.y)
            var c = strafe.sample_weights(center.x + dir.x, center.y + dir.y)
            worst[level] = max(worst[level], abs((c - b) - (b - a)).reduce_max() / h)
    assert_true(worst[1] < worst[0] * 0.6)

    # Inside a ring of eight every sample is active. The four kept do not pop when their set changes.
    var ring = BlendSpace2D()
    for i in range(8):
        assert_true(ring.add_sample(cos(Float32(i) * PI / 4.0), sin(Float32(i) * PI / 4.0), 1.0))
    var previous = SIMD[DType.float32, MAX_BLEND_SAMPLES](0.0)
    for i in range(2001):
        var angle = Float32(i) * PI / 1000.0
        var kept = ring.evaluate(0.1 * cos(angle), 0.1 * sin(angle))
        var dense = SIMD[DType.float32, MAX_BLEND_SAMPLES](0.0)
        for k in range(kept.count):
            dense[Int(kept.indices[k])] = kept.weights[k]
        if i > 0:
            assert_true(abs(dense - previous).reduce_max() < 0.005)
        previous = dense


def _pose(seed: Float32, bones: Int = 3) -> PoseBuffer:
    var pose = PoseBuffer(bones)
    for i in range(bones):
        var k = seed + Float32(i)
        pose.set_bone(i, BoneTransform(
            Vec3f(k, -0.5 * k, 0.25),
            Quat.from_axis_angle(Vec3f(1.0, k, 0.5), 0.4 * k),
            Vec3f(1.0 + 0.1 * k, 1.0, 2.0),
        ))
    return pose^


@always_inline
def _negated(q: Quat) -> Quat:
    return Quat(-q.x, -q.y, -q.z, -q.w)


def test_blend_poses_weighted() raises:
    var poses: List[PoseBuffer] = [_pose(0.2), _pose(0.9), _pose(1.4), _pose(2.0, 2)]
    var out = PoseBuffer(0)
    assert_true(blend_poses_weighted(Span(poses), SIMD[DType.float32, 4](0.0, 0.0, 3.0, 0.0), out))
    assert_equal(out.bone_count, 2)  # The shortest pose limits the output.
    for i in range(2):
        _assert_bone(out.get_bone(i), poses[2].get_bone(i))

    # Two poses match the pairwise blend, whatever the scale of the weights and the sign of a quaternion.
    var flipped = poses[1].get_bone(1)
    flipped.rot = _negated(flipped.rot)
    poses[1].set_bone(1, flipped)
    assert_true(blend_poses_weighted(Span(poses), SIMD[DType.float32, 4](3.0, 1.0, 0.0, 0.0), out))
    for i in range(2):
        _assert_bone(out.get_bone(i), poses[0].get_bone(i).lerp(poses[1].get_bone(i), 0.25))

    # Two close rotations on either side of a half turn from an unused first pose must not cancel out.
    var same: List[PoseBuffer] = [PoseBuffer(1), PoseBuffer(1), PoseBuffer(1)]
    for k in range(1, 3):
        var bone = BoneTransform.identity()
        bone.rot = Quat.from_yaw(PI + Float32(0.1 if k == 1 else -0.1))
        same[k].set_bone(0, bone)
    assert_true(blend_poses_weighted(Span(same), SIMD[DType.float32, 4](0.0, 0.5, 0.5, 0.0), out))
    _assert_rotation(out.get_bone(0).rot, Quat.from_yaw(PI))

    var mask = BoneMask(2, 0.0)
    mask.set_weight(1, 1.0)
    assert_true(blend_poses_weighted(Span(poses), SIMD[DType.float32, 4](0.0, 0.0, 1.0, 0.0), mask, out))
    _assert_bone(out.get_bone(0), poses[0].get_bone(0))
    _assert_bone(out.get_bone(1), poses[2].get_bone(1))
    mask.set_weight(0, 0.5)
    assert_true(blend_poses_weighted(Span(poses), SIMD[DType.float32, 4](0.0, 0.0, 1.0, 0.0), mask, out))
    _assert_bone(out.get_bone(0), poses[0].get_bone(0).lerp(poses[2].get_bone(0), 0.5))

    assert_false(blend_poses_weighted(Span(poses), SIMD[DType.float32, 4](0.0, -1.0, 0.0, 0.0), out))
    assert_equal(out.bone_count, 0)


def test_additive_roundtrip() raises:
    var reference = _pose(0.3)
    var target = _pose(1.7)
    for flip in [False, True]:
        if flip:
            for i in range(3):
                var bone = target.get_bone(i)
                bone.rot = _negated(bone.rot)
                target.set_bone(i, bone)
        var delta = PoseBuffer(0)
        make_additive_pose(target, reference, delta)
        var full = PoseBuffer(0)
        var none = PoseBuffer(0)
        var half = PoseBuffer(0)
        apply_additive_pose(reference, delta, 1.0, full)
        apply_additive_pose(reference, delta, 0.0, none)
        apply_additive_pose(reference, delta, 0.5, half)
        var mask = BoneMask(3, 0.0)
        mask.set_weight(1, 0.5)
        mask.set_weight(2, 1.0)
        var masked = PoseBuffer(0)
        apply_additive_pose(reference, delta, 1.0, mask, masked)
        assert_equal(masked.bone_count, 3)
        for i in range(3):
            _assert_bone(full.get_bone(i), target.get_bone(i))
            _assert_bone(none.get_bone(i), reference.get_bone(i))
            # Half of the delta is halfway along the short arc, whatever the sign of the target.
            _assert_rotation(half.get_bone(i).rot, reference.get_bone(i).rot.nlerp(target.get_bone(i).rot, 0.5))
        _assert_bone(masked.get_bone(0), reference.get_bone(0), 0.0)
        _assert_bone(masked.get_bone(1), half.get_bone(1))
        _assert_bone(masked.get_bone(2), target.get_bone(2))


def _walk_clip(mut buf: List[UInt8], turn: Float32, looping: Bool = True) raises -> AnimClipAsset:
    """Two bones, five keys, 2 s. The hip starts away from the origin, bobs, tilts and advances 4 m along +Z."""
    buf = List[UInt8](length=Int(anim_clip_required_bytes(2, 5)) + 64, fill=0)
    var clip = AnimClipAsset.empty()
    assert_true(anim_clip_init_in_buffer(
        clip, Int(buf.unsafe_ptr()), UInt64(len(buf)), 2, 5, duration=2.0, looping=looping
    ))
    for k in range(5):
        var u = Float32(k) / 4.0
        var bob = sin(u * 2.0 * PI)
        var q = Quat.from_yaw(0.3 + turn * u).mul(Quat.from_axis_angle(Vec3f(1.0, 0.0, 0.0), 0.2 + 0.1 * bob))
        assert_true(anim_clip_set_keyframe(clip, k, 0, 0.5, 0.9 + 0.05 * bob, 4.0 * u, q.x, q.y, q.z, q.w))
        assert_true(anim_clip_set_keyframe(clip, k, 1, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0))
    return clip


def test_root_motion_straight_cycle() raises:
    var buf = List[UInt8]()
    var clip = _walk_clip(buf, 0.0)
    var pose = PoseBuffer(0)
    var sum = Vec3f(0.0, 0.0, 0.0)
    var dt: Float32 = 2.0 / 32.0
    # One cycle from the middle of the clip, so that a step in it crosses the seam.
    for i in range(32):
        var t = Float32(1.03) + Float32(i) * dt
        anim_clip_sample_pose(clip, t + dt, pose)
        var d = extract_root_motion_delta(clip, t, t + dt, pose)
        assert_true(d.valid)
        assert_almost_equal(d.delta_pos.z, Float32(0.125), atol=1e-5)
        _assert_rotation(d.delta_rot, Quat.identity())
        sum = sum + d.delta_pos
        # The hip keeps its place and heading at the first key.
        _assert_vec(pose.get_bone(0).pos, Vec3f(0.5, 0.9, 0.0))
        _assert_rotation(
            Quat(0.0, pose.get_bone(0).rot.y, 0.0, pose.get_bone(0).rot.w).normalized(), Quat.from_yaw(0.3)
        )
        _assert_vec(pose.get_bone(1).pos, Vec3f(0.0, 1.0, 0.0))
    _assert_vec(sum, Vec3f(0.0, 0.0, 4.0), 1e-4)
    var whole = extract_root_motion_delta(clip, 0.0, 2.0, pose)
    _assert_vec(whole.delta_pos, Vec3f(0.0, 0.0, 4.0))
    _ = buf.unsafe_ptr()


def test_root_motion_turning_rebuilds_clip() raises:
    var buf = List[UInt8]()
    var clip = _walk_clip(buf, 1.1)
    var pose = PoseBuffer(0)
    var pos = Vec3f(0.0, 0.0, 0.0)
    var rot = Quat.identity()
    var step: Float32 = 0.07
    for i in range(100):  # 7 s: three seams.
        var t = Float32(i) * step
        anim_clip_sample_pose(clip, t + step, pose)
        var d = extract_root_motion_delta(clip, t, t + step, pose)
        assert_true(d.delta_pos.length() < 0.25)
        var back = extract_root_motion_delta(clip, t + step, t, pose)
        _assert_vec(d.delta_pos + d.delta_rot.rotate_vec3(back.delta_pos), Vec3f(0.0, 0.0, 0.0))
        pos = pos + rot.rotate_vec3(d.delta_pos)
        rot = rot.mul(d.delta_rot).normalized()
        if t + step < 2.0:
            # Within the first cycle the entity and the stripped root give back the authored root.
            _ = extract_root_motion_delta(clip, t, t + step, pose)
            var root = pose.get_bone(0)
            var authored = anim_clip_sample_bone(clip, 0, t + step)
            _assert_vec(pos + rot.rotate_vec3(root.pos), authored.pos, 1e-4)
            _assert_rotation(rot.mul(root.rot), authored.rot, 1e-4)
    var direct = extract_root_motion_delta(clip, 0.0, 7.0, pose)
    _assert_vec(pos, direct.delta_pos, 1e-3)
    _assert_rotation(rot, direct.delta_rot, 1e-4)
    _ = buf.unsafe_ptr()


def test_root_motion_one_shot_and_invalid() raises:
    var buf = List[UInt8]()
    var clip = _walk_clip(buf, 0.0, looping=False)
    var pose = PoseBuffer(2)
    var d = extract_root_motion_delta(clip, 1.5, 9.0, pose)
    _assert_vec(d.delta_pos, Vec3f(0.0, 0.05, 1.0))
    _assert_vec(pose.get_bone(0).pos, Vec3f(0.5, 0.9, 0.0))
    assert_false(extract_root_motion_delta(clip, 0.0, 1.0, pose, root_bone=2).valid)
    assert_false(extract_root_motion_delta(AnimClipAsset.empty(), 0.0, 1.0, pose).valid)
    _ = buf.unsafe_ptr()



def test_blend_poses_weighted_nonfinite_and_overflow() raises:
    var poses: List[PoseBuffer] = [_pose(0.2, 2), _pose(1.1, 2)]
    var sentinel = _pose(2.5, 2)
    var out = sentinel.copy()
    var mask = BoneMask(2, 0.5)
    var bad_weights: List[SIMD[DType.float32, 4]] = [
        SIMD[DType.float32, 4](INF, 1.0, 0.0, 0.0),
        SIMD[DType.float32, 4](INF, INF, 0.0, 0.0),
        SIMD[DType.float32, 4](-INF, 1.0, 0.0, 0.0),
        SIMD[DType.float32, 4](NAN, 1.0, 0.0, 0.0),
        SIMD[DType.float32, 4](NAN, NAN, 0.0, 0.0),
        SIMD[DType.float32, 4](NAN, INF, 0.0, 0.0),
        SIMD[DType.float32, 4](Float32(3.0e38), Float32(3.0e38), 0.0, 0.0),
    ]
    for w in bad_weights:
        out = sentinel.copy()
        assert_false(blend_poses_weighted(Span(poses), w, out))
        assert_equal(out.bone_count, 0)
        out = sentinel.copy()
        assert_false(blend_poses_weighted(Span(poses), w, mask, out))
        assert_equal(out.bone_count, 0)

    # Non-finite values in unused slots beyond len(poses) must not affect valid poses.
    var with_unused = SIMD[DType.float32, 4](0.0, 2.0, NAN, INF)
    assert_true(blend_poses_weighted(Span(poses), with_unused, out))
    assert_equal(out.bone_count, 2)
    for i in range(2):
        _assert_bone(out.get_bone(i), poses[1].get_bone(i))

    # Subnormal positive weights still normalize cleanly without NaN.
    var tiny = SIMD[DType.float32, 4](Float32(1.0e-40), Float32(1.0e-40), 0.0, 0.0)
    assert_true(blend_poses_weighted(Span(poses), tiny, out))
    assert_equal(out.bone_count, 2)
    for i in range(2):
        _assert_bone(out.get_bone(i), poses[0].get_bone(i).lerp(poses[1].get_bone(i), 0.5))


def test_root_motion_extreme_times_and_unsampled_pose() raises:
    var buf_loop = List[UInt8]()
    var clip_loop = _walk_clip(buf_loop, 1.1, looping=True)
    var buf_once = List[UInt8]()
    var clip_once = _walk_clip(buf_once, 1.1, looping=False)

    var sentinel = BoneTransform(Vec3f(9.0, 8.0, 7.0), Quat.from_yaw(0.4), Vec3f(2.0, 2.0, 2.0))
    var invalid_times: List[Tuple[Float32, Float32]] = [
        (NAN, Float32(1.0)),
        (Float32(0.0), NAN),
        (INF, Float32(1.0)),
        (Float32(0.0), INF),
        (Float32(0.0), -INF),
        (-INF, INF),
    ]
    for tc in invalid_times:
        var p_loop = PoseBuffer(2)
        p_loop.set_bone(0, sentinel)
        assert_false(extract_root_motion_delta(clip_loop, tc[0], tc[1], p_loop).valid)
        _assert_bone(p_loop.get_bone(0), sentinel, 0.0)
        var p_once = PoseBuffer(2)
        p_once.set_bone(0, sentinel)
        assert_false(extract_root_motion_delta(clip_once, tc[0], tc[1], p_once).valid)
        _assert_bone(p_once.get_bone(0), sentinel, 0.0)

    # Finite looping times whose cycle count exceeds the safe integer cap must fail cleanly.
    for tc in [
        (Float32(0.0), Float32(1.0e20)),
        (Float32(0.0), Float32.max_finite),
        (-Float32.max_finite, Float32.max_finite),
    ]:
        var p_over = PoseBuffer(2)
        p_over.set_bone(0, sentinel)
        assert_false(extract_root_motion_delta(clip_loop, tc[0], tc[1], p_over).valid)
        _assert_bone(p_over.get_bone(0), sentinel, 0.0)

    # Huge finite one-shot times clamp cleanly to the clip endpoints.
    var p_clamp = PoseBuffer(2)
    var d_clamp = extract_root_motion_delta(clip_once, -Float32.max_finite, Float32.max_finite, p_clamp)
    var d_end = extract_root_motion_delta(clip_once, 0.0, 2.0, p_clamp)
    assert_true(d_clamp.valid)
    _assert_vec(d_clamp.delta_pos, d_end.delta_pos)
    _assert_rotation(d_clamp.delta_rot, d_end.delta_rot)

    # Large valid looping span on a turning clip stays finite with unit rotation.
    var p_big = PoseBuffer(2)
    var d_big = extract_root_motion_delta(clip_loop, Float32(-1.0e6), Float32(1.0e6), p_big)
    assert_true(d_big.valid)
    assert_true(isfinite(d_big.delta_pos.x) and isfinite(d_big.delta_pos.y) and isfinite(d_big.delta_pos.z))
    assert_almost_equal(d_big.delta_rot.dot(d_big.delta_rot), Float32(1.0), atol=1e-4)

    # Unsampled PoseBuffer(0) and PoseBuffer(1) with root_bone=1 never write out of bounds.
    var p_empty = PoseBuffer(0)
    var d_empty = extract_root_motion_delta(clip_loop, 0.5, 1.5, p_empty)
    assert_true(d_empty.valid)
    assert_equal(p_empty.bone_count, 0)
    assert_true(isfinite(d_empty.delta_pos.z))
    var p_short = PoseBuffer(1)
    p_short.set_bone(0, sentinel)
    var d_short = extract_root_motion_delta(clip_loop, 0.5, 1.5, p_short, root_bone=1)
    assert_true(d_short.valid)
    assert_equal(p_short.bone_count, 1)
    _assert_bone(p_short.get_bone(0), sentinel, 0.0)
    _ = buf_loop.unsafe_ptr()
    _ = buf_once.unsafe_ptr()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
