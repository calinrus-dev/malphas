"""Blend tree nodes: 1D and 2D blendspaces with a shared phase clock, weighted multi-pose blending, masked additive
layers, and root motion taken out of the pose. Nothing here allocates."""

from std.math import floor, isfinite, log, sqrt
from math.vec import Vec3f
from math.xform import Quat
from .blend import _rigid_inverse, _rigid_mul, anim_pose_apply_additive, anim_pose_make_additive
from .skeleton import AnimClipAsset, anim_clip_sample_bone
from .types import MAX_ANIM_BONES, BoneMask, BoneTransform, PoseBuffer, RootMotionDelta

comptime MAX_BLEND_SAMPLES: Int = 16
comptime MAX_BLEND_POSES: Int = 4

comptime BLEND_PARAM_LIMIT: Float32 = 1.0e6
"""Largest magnitude of a sample coordinate or duration. Queries are clamped to it."""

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
    """The samples to blend, heaviest first in a 2D space. The first `count` weights are positive and add up to 1.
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

    def sync_phase(self, phase: Float32, dt_s: Float32) -> Float32:
        """Advance the normalized phase shared by all samples, in [0, 1).

        One cycle lasts `duration_s`. Sampling every clip at `phase * clip.duration` warps them to a common
        length, so clips authored with the same foot down at the same phase stay in step at any weight.
        """
        if self.count == 0:
            return phase
        var next = phase + dt_s / self.duration_s
        next -= floor(next)
        return next if next < 1.0 else Float32(0.0)  # A tiny negative phase rounds up to 1.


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
        if self.count >= MAX_BLEND_SAMPLES or not _valid_sample(threshold, 0.0, duration_s):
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


struct BlendSpace2D(Copyable, Movable):
    """
    Up to `MAX_BLEND_SAMPLES` clips at scattered points `(x, y)`, such as strafe velocities, without a triangulation.

    Gradient band interpolation (Johansen 2009) in polar coordinates. Each pair of samples (i, j) has a band across
    which the influence of i falls from 1 at i to 0 at j. The original takes the minimum of linear bands over
    (magnitude, angle), which has creases, and a jump where the angle wraps or the magnitude is 0. Here the point maps
    to `(p / rho, log(rho))` with `rho = sqrt(|p|^2 + soft_radius^2)`, smooth everywhere, and the influence is the
    product of smoothstep bands. It is C1. The sample nearest in that space is at most halfway across each of its
    bands, so the sum is never 0.
    """
    var features: Array[SIMD[DType.float32, 4], MAX_BLEND_SAMPLES]
    var durations: Array[Float32, MAX_BLEND_SAMPLES]
    var soft_radius: Float32
    var count: Int

    def __init__(out self, soft_radius: Float32 = 0.5):
        """`soft_radius` is the magnitude under which direction fades out, in the units of the samples."""
        self.features = Array[SIMD[DType.float32, 4], MAX_BLEND_SAMPLES](fill=SIMD[DType.float32, 4](0.0))
        self.durations = Array[Float32, MAX_BLEND_SAMPLES](fill=1.0)
        self.soft_radius = soft_radius if soft_radius > 1e-3 else Float32(1e-3)
        self.count = 0

    @always_inline
    def _feature(self, x: Float32, y: Float32) -> SIMD[DType.float32, 4]:
        var rho = sqrt(x * x + y * y + self.soft_radius * self.soft_radius)
        return SIMD[DType.float32, 4](x / rho, y / rho, log(rho), 0.0)

    def add_sample(mut self, x: Float32, y: Float32, duration_s: Float32) -> Bool:
        """Append a sample in any order. A point that coincides with an earlier one is rejected."""
        if self.count >= MAX_BLEND_SAMPLES or not _valid_sample(x, y, duration_s):
            return False
        var f = self._feature(x, y)
        for i in range(self.count):
            var d = f - self.features[i]
            if (d * d).reduce_add() < 1e-6:
                return False
        self.features[self.count] = f
        self.durations[self.count] = duration_s
        self.count += 1
        return True

    def sample_weights(self, x: Float32, y: Float32) -> SIMD[DType.float32, MAX_BLEND_SAMPLES]:
        """Weight of every sample. They add up to 1, and at a sample point only that sample counts. A NaN coordinate
        counts as 0."""
        var w = SIMD[DType.float32, MAX_BLEND_SAMPLES](0.0)
        if self.count == 0:
            return w
        var f = self._feature(_clamp_param(x), _clamp_param(y))
        for i in range(self.count):
            var from_i = f - self.features[i]
            var influence = Float32(1.0)
            for j in range(self.count):
                if j == i:
                    continue
                var band = self.features[j] - self.features[i]
                var t = (from_i * band).reduce_add() / (band * band).reduce_add()
                var u = min(max(Float32(1.0) - t, Float32(0.0)), Float32(1.0))
                influence *= u * u * (Float32(3.0) - Float32(2.0) * u)
            w[i] = influence
        return _unit_sum(w)

    def evaluate(self, x: Float32, y: Float32) -> BlendWeights:
        """The `MAX_BLEND_POSES` heaviest samples.

        When more are active, the fifth weight is subtracted from the four kept. A sample then enters and leaves the
        selection at weight 0 instead of popping.
        """
        if self.count == 0:
            return BlendWeights.empty()
        var rest = self.sample_weights(x, y)
        var out = BlendWeights.empty()
        for k in range(MAX_BLEND_POSES):
            var best = 0
            for i in range(1, self.count):
                if rest[i] > rest[best]:
                    best = i
            out.indices[k] = Int32(best)
            out.weights[k] = rest[best]
            rest[best] = 0.0
        var dropped = rest.reduce_max()
        if out.weights[0] > dropped:  # Equal when five or more samples tie for the lead.
            out.weights = max(out.weights - dropped, SIMD[DType.float32, MAX_BLEND_POSES](0.0))
        out.weights = _unit_sum(out.weights)
        for k in range(MAX_BLEND_POSES):
            if out.weights[k] > 0.0:
                out.count += 1
                out.duration_s += out.weights[k] * self.durations[Int(out.indices[k])]
            else:
                out.indices[k] = 0
        return out


@always_inline
def _valid_sample(x: Float32, y: Float32, duration_s: Float32) -> Bool:
    # NaN fails every comparison.
    return (
        abs(x) <= BLEND_PARAM_LIMIT and abs(y) <= BLEND_PARAM_LIMIT
        and duration_s > 0.0 and duration_s <= BLEND_PARAM_LIMIT
    )


@always_inline
def _clamp_param(v: Float32) -> Float32:
    if v != v:
        return 0.0
    return min(max(v, -BLEND_PARAM_LIMIT), BLEND_PARAM_LIMIT)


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


@always_inline
def _ground_frame(root: BoneTransform) -> BoneTransform:
    """Position and yaw of the root, without its pitch and roll: the twist of the rotation about +Y."""
    return BoneTransform(root.pos, Quat(0.0, root.rot.y, 0.0, root.rot.w).normalized(), Vec3f(1.0, 1.0, 1.0))


def extract_root_motion_delta(
    clip: AnimClipAsset,
    prev_time_s: Float32,
    curr_time_s: Float32,
    mut pose: PoseBuffer,
    root_bone: Int = 0,
) -> RootMotionDelta:
    """
    Move the translation and yaw of `root_bone` from the pose at `curr_time_s` to the entity that carries it.

    With `G(t)` the position and yaw of the root, the entity has moved by `M(t) = G(t) * inverse(G(0))` since the
    start of the clip. The result is `inverse(M(prev)) * M(curr)`, to apply as `pos += rot * delta_pos`, then
    `rot = rot * delta_rot`. The root in `pose` becomes `inverse(M(curr)) * root(curr)`: the place and heading of the
    first key, with the pitch, roll and scale of the current time. The entity and the stripped pose together give
    back the clip. `anim_extract_root_motion` returns the full rotation instead and leaves the pose alone.

    A looping clip takes unbounded times and repeats `M(end)` once per seam crossed, so a wrap does not jump back.
    With a wrapped clock, pass `phase + n * duration` as `curr_time_s`.
    """
    if (
        clip.base_ptr == 0
        or root_bone < 0
        or root_bone >= Int(clip.bone_count)
        or not isfinite(prev_time_s)
        or not isfinite(curr_time_s)
    ):
        return RootMotionDelta.zero()
    var keys = clip.copy()
    keys.looping = 0  # Keep the end of the cycle on the last key instead of wrapping it to the first.
    var u0 = prev_time_s * clip.inv_duration
    var u1 = curr_time_s * clip.inv_duration
    var cycles = 0
    if clip.looping != 0:
        if not isfinite(u0) or not isfinite(u1):
            return RootMotionDelta.zero()
        var k0 = floor(u0)
        var k1 = floor(u1)
        var dk = k1 - k0
        if not isfinite(dk) or abs(dk) > Float32(1.0e15):
            return RootMotionDelta.zero()
        u0 -= k0
        u1 -= k1
        cycles = Int(dk)

    var to_origin = _rigid_inverse(_ground_frame(anim_clip_sample_bone(keys, root_bone, 0.0)))
    var root = anim_clip_sample_bone(keys, root_bone, u1 * clip.duration)
    var from_m = _rigid_mul(_ground_frame(anim_clip_sample_bone(keys, root_bone, u0 * clip.duration)), to_origin)
    var to_m = _rigid_mul(_ground_frame(root), to_origin)

    var stripped = _rigid_mul(_rigid_inverse(to_m), root)
    stripped.scale = root.scale
    pose.set_bone(root_bone, stripped)

    if cycles != 0:
        var cycle = _rigid_mul(_ground_frame(anim_clip_sample_bone(keys, root_bone, clip.duration)), to_origin)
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
