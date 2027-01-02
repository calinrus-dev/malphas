"""Blend tree nodes: 1D blendspaces, weighted multi-pose blending and masked additive layers. Nothing here allocates."""

from std.math import isfinite
from math.vec import Vec3f
from math.xform import Quat
from .blend import anim_pose_apply_additive, anim_pose_make_additive
from .types import MAX_ANIM_BONES, BoneMask, BoneTransform, PoseBuffer

comptime MAX_BLEND_SAMPLES: Int = 16
comptime MAX_BLEND_POSES: Int = 4

comptime BLEND_PARAM_LIMIT: Float32 = 1.0e6
"""Largest magnitude of a sample threshold or duration."""

comptime _WEIGHT_UNITS: Int32 = 1 << 24
"""Weights are multiples of 2^-24: Float32 holds every such value up to 1, so they add up to 1 without rounding."""


@always_inline
def _unit_sum[N: SIMDLength](w: SIMD[DType.float32, N]) -> SIMD[DType.float32, N]:
    """Scale non-negative weights with a positive sum so that they add up to exactly 1, in any order."""
    var units = (w * (Float32(_WEIGHT_UNITS) / w.reduce_add())).cast[DType.int32]()
    var largest = 0
    for i in range(1, Int(N)):
        if units[i] > units[largest]:
            largest = i
    units[largest] += _WEIGHT_UNITS - units.reduce_add()
    return units.cast[DType.float32]() * (Float32(1.0) / Float32(_WEIGHT_UNITS))


@fieldwise_init
struct BlendWeights(Copyable, Movable, TrivialRegisterPassable):
    """The samples to blend. The first `count` weights are positive and add up to 1.
    The rest are 0."""
    var indices: SIMD[DType.int32, MAX_BLEND_POSES]  # Sample index, in `add_sample` order
    var weights: SIMD[DType.float32, MAX_BLEND_POSES]
    var count: Int
    var duration_s: Float32  # Weighted mean of the sample durations

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(SIMD[DType.int32, MAX_BLEND_POSES](0), SIMD[DType.float32, MAX_BLEND_POSES](0.0), 0, 0.0)

    @staticmethod
    @always_inline
    def single(index: Int, duration_s: Float32) -> Self:
        var out = Self.empty()
        out.indices[0] = Int32(index)
        out.weights[0] = 1.0
        out.count = 1
        out.duration_s = duration_s
        return out


struct BlendSpace1D(Copyable, Movable):
    """Up to `MAX_BLEND_SAMPLES` clips along one parameter, such as idle, walk, run and sprint by speed."""
    var thresholds: Array[Float32, MAX_BLEND_SAMPLES]
    var durations: Array[Float32, MAX_BLEND_SAMPLES]
    var count: Int

    def __init__(out self):
        self.thresholds = Array[Float32, MAX_BLEND_SAMPLES](fill=0.0)
        self.durations = Array[Float32, MAX_BLEND_SAMPLES](fill=1.0)
        self.count = 0

    def add_sample(mut self, threshold: Float32, duration_s: Float32) -> Bool:
        """Append a sample. Thresholds must arrive in strictly ascending order."""
        if self.count >= MAX_BLEND_SAMPLES or not _valid_sample(threshold, duration_s):
            return False
        if self.count > 0 and threshold <= self.thresholds[self.count - 1]:
            return False
        self.thresholds[self.count] = threshold
        self.durations[self.count] = duration_s
        self.count += 1
        return True

    def evaluate(self, value: Float32) -> BlendWeights:
        """Linear weights of the two samples around `value`. Outside the range the end sample plays alone, and NaN
        plays the first one."""
        if self.count == 0:
            return BlendWeights.empty()
        if not value > self.thresholds[0]:
            return BlendWeights.single(0, self.durations[0])
        var hi = 1
        while hi < self.count and value >= self.thresholds[hi]:
            hi += 1
        var lo = hi - 1
        if hi == self.count or value == self.thresholds[lo]:
            return BlendWeights.single(lo, self.durations[lo])

        var t = (value - self.thresholds[lo]) / (self.thresholds[hi] - self.thresholds[lo])
        var w = _unit_sum(SIMD[DType.float32, 2](Float32(1.0) - t, t))
        if w[0] == 0.0 or w[1] == 0.0:
            var only = lo if w[1] == 0.0 else hi
            return BlendWeights.single(only, self.durations[only])
        return BlendWeights(
            SIMD[DType.int32, MAX_BLEND_POSES](Int32(lo), Int32(hi), 0, 0),
            SIMD[DType.float32, MAX_BLEND_POSES](w[0], w[1], 0.0, 0.0),
            2,
            self.durations[lo] * w[0] + self.durations[hi] * w[1],
        )


@always_inline
def _valid_sample(x: Float32, duration_s: Float32) -> Bool:
    # NaN fails every comparison.
    return abs(x) <= BLEND_PARAM_LIMIT and duration_s > 0.0 and duration_s <= BLEND_PARAM_LIMIT


@always_inline
def _blend_bone[o: Origin](
    poses: Span[PoseBuffer, o], bone: Int, weights: SIMD[DType.float32, MAX_BLEND_POSES]
) -> BoneTransform:
    """Weighted sum in the hemisphere of the heaviest rotation. Any other reference could split two close rotations
    into opposite signs."""
    var lead = 0
    for k in range(1, len(poses)):
        if weights[k] > weights[lead]:
            lead = k
    var ref_rot = poses[lead].get_bone(bone).rot
    var pos = Vec3f(0.0, 0.0, 0.0)
    var rot = Quat(0.0, 0.0, 0.0, 0.0)
    var scale = Vec3f(0.0, 0.0, 0.0)
    for k in range(len(poses)):
        var w = weights[k]
        if w <= 0.0:
            continue
        var b = poses[k].get_bone(bone)
        var s = -w if ref_rot.dot(b.rot) < 0.0 else w
        pos = pos + b.pos * w
        rot = Quat(rot.x + b.rot.x * s, rot.y + b.rot.y * s, rot.z + b.rot.z * s, rot.w + b.rot.w * s)
        scale = scale + b.scale * w
    return BoneTransform(pos, rot.normalized(), scale)


@always_inline
def _begin_blend[o: Origin](
    poses: Span[PoseBuffer, o], weights: SIMD[DType.float32, MAX_BLEND_POSES], mut out_pose: PoseBuffer
) -> Tuple[Bool, SIMD[DType.float32, MAX_BLEND_POSES]]:
    """Size the output to the shortest pose and normalize the weights of the poses given."""
    out_pose.bone_count = 0
    var w = SIMD[DType.float32, MAX_BLEND_POSES](0.0)
    if len(poses) == 0 or len(poses) > MAX_BLEND_POSES:
        return (False, w)
    var n = MAX_ANIM_BONES
    for k in range(len(poses)):
        if not isfinite(weights[k]):
            return (False, SIMD[DType.float32, MAX_BLEND_POSES](0.0))
        n = min(n, poses[k].bone_count)
        w[k] = max(weights[k], Float32(0.0))
    var total = w.reduce_add()
    if not (total > 0.0 and isfinite(total)):
        return (False, SIMD[DType.float32, MAX_BLEND_POSES](0.0))
    out_pose.bone_count = n
    return (True, w / total)


def blend_poses_weighted[o: Origin](
    poses: Span[PoseBuffer, o],
    weights: SIMD[DType.float32, MAX_BLEND_POSES],
    mut out_pose: PoseBuffer,
) -> Bool:
    """Blend 1 to `MAX_BLEND_POSES` poses, `weights[k]` for `poses[k]`. The weights need not add up to 1. Without a
    pose of positive weight the output has no bones and the result is False."""
    var plan = _begin_blend(poses, weights, out_pose)
    if not plan[0]:
        return False
    for i in range(out_pose.bone_count):
        out_pose.set_bone(i, _blend_bone(poses, i, plan[1]))
    return True


def blend_poses_weighted[o: Origin](
    poses: Span[PoseBuffer, o],
    weights: SIMD[DType.float32, MAX_BLEND_POSES],
    mask: BoneMask,
    mut out_pose: PoseBuffer,
) -> Bool:
    """Masked blend over `poses[0]`: a bone at mask 0 keeps that pose, and one at mask 1 takes the whole blend."""
    var plan = _begin_blend(poses, weights, out_pose)
    if not plan[0]:
        return False
    for i in range(out_pose.bone_count):
        var m = mask.get_weight(i)
        var w = plan[1] * m
        w[0] += Float32(1.0) - m
        out_pose.set_bone(i, _blend_bone(poses, i, w))
    return True


def make_additive_pose(target: PoseBuffer, reference: PoseBuffer, mut out_delta: PoseBuffer):
    """Delta that takes `reference` to `target`: position difference, `target.rot * conj(reference.rot)` and scale
    ratio."""
    anim_pose_make_additive(target, reference, out_delta)


def apply_additive_pose(base: PoseBuffer, delta: PoseBuffer, weight: Float32, mut out_pose: PoseBuffer):
    """Add `weight` in [0, 1] of a delta to every bone of `base`."""
    anim_pose_apply_additive(base, delta, weight, out_pose)


def apply_additive_pose(
    base: PoseBuffer, delta: PoseBuffer, weight: Float32, mask: BoneMask, mut out_pose: PoseBuffer
):
    """Add a delta to `base`, with `weight` scaled by the mask of each bone. A bone at 0 is copied."""
    var n = min(base.bone_count, delta.bone_count)
    var layer = min(max(weight, Float32(0.0)), Float32(1.0))
    out_pose.bone_count = n
    for i in range(n):
        var b = base.get_bone(i)
        var w = layer * mask.get_weight(i)
        if w > 0.0:
            var d = delta.get_bone(i)
            var s = Vec3f(1.0, 1.0, 1.0).lerp(d.scale, w)
            b = BoneTransform(
                b.pos + d.pos * w,
                Quat.identity().nlerp(d.rot, w).mul(b.rot).normalized(),
                Vec3f(b.scale.x * s.x, b.scale.y * s.y, b.scale.z * s.z),
            )
        out_pose.set_bone(i, b)
