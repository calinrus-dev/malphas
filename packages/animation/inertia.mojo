"""Inertialization (Bollo, GDC 2018): after a transition only the target clip plays, and the offset to the pose
that was on screen decays to zero in value, velocity and acceleration."""

from std.math import cos, sin
from math.vec import Vec3f
from .types import MAX_ANIM_BONES, BoneTransform, PoseBuffer, quat_exp, quat_log

comptime ANIM_VELOCITY_STEP_S: Float32 = 1.0 / 1024.0
"""Spacing of the two samples that give a clip's velocity."""


@always_inline
def _rotvec_rate(r: Vec3f, omega: Vec3f) -> Vec3f:
    """`dr/dt` of `exp(r)` spinning at `omega`: the inverse left Jacobian of SO(3) applied to `omega`."""
    var angle = r.length()
    var c = Float32(1.0 / 12.0)
    if angle > Float32(1e-2):
        var half = angle * Float32(0.5)
        c = (Float32(1.0) - half * cos(half) / sin(half)) / (angle * angle)
    var cross = r.cross(omega)
    return omega - cross * Float32(0.5) + r.cross(cross) * c


@always_inline
def anim_velocity_sample(
    time_s: Float32, speed: Float32, duration_s: Float32, looping: Bool, dt_s: Float32
) -> Tuple[Float32, Float32]:
    """Clip time `dt_s` real seconds away from `time_s`, and that step. The step flips to the other side when
    the sample would cross a loop seam or start before the clip."""
    var other = time_s + dt_s * speed
    if (other < 0.0 and (looping or speed > 0.0)) or (looping and other > duration_s):
        return (time_s - dt_s * speed, -dt_s)
    return (other, dt_s)


@fieldwise_init
struct _BoneOffset(Copyable, Movable, TrivialRegisterPassable):
    """72-byte offset and rate per channel at the transition. Rotations are rotation vectors."""
    var pos: Vec3f
    var pos_rate: Vec3f
    var rot: Vec3f
    var rot_rate: Vec3f
    var scale: Vec3f
    var scale_rate: Vec3f

    @staticmethod
    @always_inline
    def zero() -> Self:
        var z = Vec3f(0.0, 0.0, 0.0)
        return Self(z, z, z, z, z, z)


struct PoseInertializer(Copyable, Movable):
    """Fixed-capacity decaying offset between the shown pose and the clip that is playing."""
    var bones: Array[_BoneOffset, MAX_ANIM_BONES]
    var bone_count: Int
    var elapsed_s: Float32
    var duration_s: Float32

    def __init__(out self):
        self.bones = Array[_BoneOffset, MAX_ANIM_BONES](fill=_BoneOffset.zero())
        self.bone_count = 0
        self.elapsed_s = 0.0
        self.duration_s = 0.0

    def reset(mut self):
        self.bone_count = 0
        self.elapsed_s = 0.0
        self.duration_s = 0.0

    def advance(mut self, dt_s: Float32):
        self.elapsed_s += dt_s
        if self.elapsed_s >= self.duration_s:
            self.reset()

    def apply(self, mut pose: PoseBuffer):
        """Add the remaining offset to a pose sampled from the playing clip."""
        var n = min(self.bone_count, pose.bone_count)
        if n <= 0:
            return
        var k = self._weights()
        for i in range(n):
            var o = self.bones.unsafe_ptr()[unsafe_offset=i]
            var b = pose.bones.unsafe_ptr()[unsafe_offset=i]
            b.pos = b.pos + o.pos * k[0] + o.pos_rate * k[1]
            b.rot = quat_exp(o.rot * k[0] + o.rot_rate * k[1]).mul(b.rot).normalized()
            b.scale = b.scale + o.scale * k[0] + o.scale_rate * k[1]
            pose.bones.unsafe_ptr()[unsafe_offset=i] = b

    @always_inline
    def _weights(self) -> SIMD[DType.float32, 4]:
        """Weights of the initial offset and rate, then their time derivatives. With `s = t / T` the offset is
        `x0 (1-s)^3 (1+3s+6s^2) + v0 T s (1-s)^4`."""
        var s = self.elapsed_s / self.duration_s
        var u = Float32(1.0) - s
        var u3 = u * u * u
        return SIMD[DType.float32, 4](
            u3 * (Float32(1.0) + s * (Float32(3.0) + s * Float32(6.0))),
            self.duration_s * s * u3 * u,
            Float32(-30.0) * s * s * u * u / self.duration_s,
            u3 * (Float32(1.0) - Float32(5.0) * s),
        )

    def begin(
        mut self,
        source: PoseBuffer,
        source_other: PoseBuffer,
        source_dt_s: Float32,
        target: PoseBuffer,
        target_other: PoseBuffer,
        target_dt_s: Float32,
        duration_s: Float32,
    ):
        """Start a decay from the shown pose to `target`. Each `*_other` sample lies `*_dt_s` real seconds from
        its pose (negative: before it). The offset still decaying on `source` is part of the shown pose."""
        var n = min(source.bone_count, target.bone_count)
        var active = min(self.bone_count, n)
        var k = self._weights() if active > 0 else SIMD[DType.float32, 4](0.0)
        var e = ANIM_VELOCITY_STEP_S
        var inv_src = Float32(1.0) / source_dt_s
        var inv_dst = Float32(1.0) / target_dt_s
        for i in range(n):
            var a = source.bones.unsafe_ptr()[unsafe_offset=i]
            var a1 = source_other.bones.unsafe_ptr()[unsafe_offset=i]
            var t = target.bones.unsafe_ptr()[unsafe_offset=i]
            var t1 = target_other.bones.unsafe_ptr()[unsafe_offset=i]
            var pos = a.pos
            var rot = a.rot
            var scale = a.scale
            var vel = (a1.pos - a.pos) * inv_src
            var omega = quat_log(a1.rot.mul(a.rot.conjugate())) * inv_src
            var svel = (a1.scale - a.scale) * inv_src
            if i < active:
                var o = self.bones.unsafe_ptr()[unsafe_offset=i]
                var r = o.rot * k[0] + o.rot_rate * k[1]
                var dr = o.rot * k[2] + o.rot_rate * k[3]
                var q = quat_exp(r)
                var spin = quat_log(quat_exp(r + dr * e).mul(quat_exp(r - dr * e).conjugate())) * (Float32(0.5) / e)
                pos = pos + o.pos * k[0] + o.pos_rate * k[1]
                rot = q.mul(rot).normalized()
                scale = scale + o.scale * k[0] + o.scale_rate * k[1]
                vel = vel + o.pos * k[2] + o.pos_rate * k[3]
                omega = spin + q.rotate_vec3(omega)
                svel = svel + o.scale * k[2] + o.scale_rate * k[3]
            var err = rot.mul(t.rot.conjugate()).normalized()
            var r0 = quat_log(err)
            var target_omega = quat_log(t1.rot.mul(t.rot.conjugate())) * inv_dst
            self.bones.unsafe_ptr()[unsafe_offset=i] = _BoneOffset(
                pos - t.pos,
                vel - (t1.pos - t.pos) * inv_dst,
                r0,
                _rotvec_rate(r0, omega - err.rotate_vec3(target_omega)),
                scale - t.scale,
                svel - (t1.scale - t.scale) * inv_dst,
            )
        self.bone_count = n
        self.elapsed_s = 0.0
        self.duration_s = duration_s
