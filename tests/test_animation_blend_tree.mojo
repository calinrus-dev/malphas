"""Blendspaces, and weighted and additive pose blending of `animation.blend_tree` (zero FFI)."""

from std.collections import List
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true
from math import PI, Quat, Vec3f
from animation import (
    BlendSpace1D,
    BoneMask,
    BoneTransform,
    PoseBuffer,
    apply_additive_pose,
    blend_poses_weighted,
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
    assert_almost_equal(space.evaluate(2.75).duration_s, Float32(1.0), atol=1e-6)  # Halfway from 1.2 s to 0.8 s
    for i in range(701):
        assert_equal(space.evaluate(Float32(i) * 0.01).weights.reduce_add(), Float32(1.0))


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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
