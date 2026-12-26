"""Damped springs advanced by the closed-form solution of `x'' = -w^2 x - 2 z w x'`.

A step has no truncation error, so one step of 1 s and 1000 steps of 1 ms differ only by rounding, and no `dt_s` makes a spring diverge.
The target is held constant during a step. Rounding stops a value about `ulp(target) / (2 w dt_s)` short of its target.
"""

from std.math import atan2, exp, sqrt
from math import PI, TILE_WIDTH, Quat, QuatTile, TileF32, Vec3Lanes, Vec3f, quat_mul_tile, quat_normalize_tile
from math import sincos_tile_fast

comptime _MAX_STEP_S: Float32 = 1e6
comptime _Vec = Vec3Lanes[1]


@always_inline
def _bounded(x: Float32, lo: Float32, hi: Float32) -> Float32:
    """Clamps `x`. NaN gives `lo`."""
    return min(x, hi) if x > lo else lo


struct Spring(TrivialRegisterPassable):
    """Stiffness as an undamped frequency, and damping as a ratio: below 1 bounces, 1 settles fastest without
    overshoot, above 1 creeps in."""

    var omega: Float32
    """Undamped angular frequency in rad/s."""
    var damping_ratio: Float32

    def __init__(out self, frequency_hz: Float32, damping_ratio: Float32 = 1.0):
        """Clamps to 0.001..1000 Hz and a ratio of 0..1000. NaN gives the lower limit."""
        self.omega = _bounded(frequency_hz, 1e-3, 1e3) * (2.0 * PI)
        self.damping_ratio = _bounded(damping_ratio, 0.0, 1e3)

    def step(self, dt_s: Float32) -> SpringStep:
        """Coefficients for a step of `dt_s`, shared by every spring with these parameters. A `dt_s` that is NaN or not
        positive leaves springs where they are."""
        var t = Float64(_bounded(dt_s, 0.0, _MAX_STEP_S))
        var w = Float64(self.omega)
        var z = Float64(self.damping_ratio)
        var decay = z * w
        var spread = (1.0 - z) * (1.0 + z)
        # `even` and `odd` are e^(-decay t) times cos and sin(r t) / r, with r^2 = w^2 spread.
        var even: Float64
        var odd: Float64
        if spread > 0.0:
            var r = w * sqrt(spread)
            var sc = sincos_tile_fast(TileF32(Float32(r * t)))
            var e = exp(-decay * t)
            even = e * Float64(sc[1][0])
            odd = e * Float64(sc[0][0]) / r
        elif spread == 0.0:
            even = exp(-decay * t)
            odd = even * t
        else:
            var root = sqrt(-spread)
            var fast = exp(-w * (z + root) * t)
            var slow = exp(-w / (z + root) * t)
            even = 0.5 * (slow + fast)
            odd = 0.5 * (slow - fast) / (w * root)
        return SpringStep(
            Float32(decay.fma(odd, even)),
            Float32(odd),
            Float32(-(w * w) * odd),
            Float32((-decay).fma(odd, even)),
        )


@fieldwise_init
struct SpringStep(TrivialRegisterPassable):
    """Transition matrix of (offset from target, velocity) over one step."""

    var offset_from_offset: Float32
    var offset_from_velocity: Float32
    var velocity_from_offset: Float32
    var velocity_from_velocity: Float32

    @always_inline
    def advance[W: SIMDLength](
        self, mut offset: SIMD[DType.float32, W], mut velocity: SIMD[DType.float32, W]
    ):
        comptime Lanes = SIMD[DType.float32, W]
        var x = offset
        offset = Lanes(self.offset_from_offset).fma(x, Lanes(self.offset_from_velocity) * velocity)
        velocity = Lanes(self.velocity_from_offset).fma(x, Lanes(self.velocity_from_velocity) * velocity)


struct SpringFloat(TrivialRegisterPassable):
    var value: Float32
    var velocity: Float32

    def __init__(out self, value: Float32, velocity: Float32 = 0.0):
        self.value = value
        self.velocity = velocity

    @always_inline
    def advance(mut self, target: Float32, step: SpringStep):
        var offset = self.value - target
        step.advance(offset, self.velocity)
        self.value = target + offset


struct SpringVec3(TrivialRegisterPassable):
    var value: Vec3f
    var velocity: Vec3f

    def __init__(out self, value: Vec3f, velocity: Vec3f = Vec3f(0.0, 0.0, 0.0)):
        self.value = value
        self.velocity = velocity

    @always_inline
    def advance(mut self, target: Vec3f, step: SpringStep):
        var offset = self.value - target
        var x = SIMD[DType.float32, 4](offset.x, offset.y, offset.z, 0.0)
        var v = SIMD[DType.float32, 4](self.velocity.x, self.velocity.y, self.velocity.z, 0.0)
        step.advance(x, v)
        self.value = target + Vec3f(x[0], x[1], x[2])
        self.velocity = Vec3f(v[0], v[1], v[2])


@always_inline
def _mul_add(a: _Vec, s: Float32, b: _Vec) -> _Vec:
    return _Vec(a.x.fma(s, b.x), a.y.fma(s, b.y), a.z.fma(s, b.z))


@always_inline
def _advance_vec(step: SpringStep, mut r: _Vec, mut rate: _Vec):
    step.advance(r.x, rate.x)
    step.advance(r.y, rate.y)
    step.advance(r.z, rate.z)


struct SpringQuat(TrivialRegisterPassable):
    """Rotation spring. The offset from the target is a rotation vector on the shortest arc."""

    var value: Quat
    var velocity: Vec3f
    """Angular velocity in rad/s, in the frame of the parent."""

    def __init__(out self, value: Quat, velocity: Vec3f = Vec3f(0.0, 0.0, 0.0)):
        self.value = value
        self.velocity = velocity

    def advance(mut self, target: Quat, step: SpringStep):
        """Both rotations must be unit quaternions."""
        var goal = QuatTile(target.x, target.y, target.z, target.w)
        var turn = quat_mul_tile(
            QuatTile(self.value.x, self.value.y, self.value.z, self.value.w),
            QuatTile(-target.x, -target.y, -target.z, target.w),
        )
        # Rotation vector of the offset.
        var side: Float32 = -1.0 if turn.w[0] < 0.0 else 1.0
        var axis = _Vec(turn.x[0] * side, turn.y[0] * side, turn.z[0] * side)
        var w = turn.w[0] * side
        var n = sqrt(axis.dot(axis))
        var angle = Float32(2.0) * atan2(n, w)
        var r = axis * (angle / n if n > 1e-8 else Float32(2.0))

        # Angular velocity to the rate of that vector, by the inverse left Jacobian of SO(3).
        var omega = _Vec(self.velocity.x, self.velocity.y, self.velocity.z)
        var angle_sq = angle * angle
        var bend = angle_sq.fma(1.0 / 720.0, 1.0 / 12.0)
        if angle_sq > 1e-2:
            bend = (Float32(1.0) - Float32(0.5) * angle * w / n) / angle_sq
        var cross = r.cross(omega)
        var rate = _mul_add(r.cross(cross), bend, _mul_add(cross, -0.5, omega))

        _advance_vec(step, r, rate)

        # Back to a quaternion and an angular velocity.
        angle_sq = r.dot(r)
        angle = sqrt(angle_sq)
        var sc = sincos_tile_fast(TileF32(angle * Float32(0.5)))
        var k = sc[0][0] / angle if angle > 1e-8 else Float32(0.5)
        w = sc[1][0]
        var twist = angle_sq.fma(-1.0 / 120.0, 1.0 / 6.0)
        if angle_sq > 1e-2:
            twist = (Float32(-2.0) * k).fma(w, 1.0) / angle_sq
        cross = r.cross(rate)
        omega = _mul_add(r.cross(cross), twist, _mul_add(cross, Float32(2.0) * k * k, rate))
        self.velocity = Vec3f(omega.x, omega.y, omega.z)
        var q = quat_normalize_tile(quat_mul_tile(QuatTile(r.x * k, r.y * k, r.z * k, w), goal))
        self.value = Quat(q.x[0], q.y[0], q.z[0], q.w[0])


def springs_advance(
    values: Span[mut=True, Float32, _],
    velocities: Span[mut=True, Float32, _],
    targets: Span[Float32, _],
    step: SpringStep,
):
    """Advances one `SpringFloat` per element, 8 at a time and with the same bits. Stops at the shortest span."""
    var count = min(len(values), len(velocities), len(targets))
    var value_ptr = values.unsafe_ptr()
    var velocity_ptr = velocities.unsafe_ptr()
    var target_ptr = targets.unsafe_ptr()
    var i = 0
    while i + TILE_WIDTH <= count:
        var target = target_ptr.unsafe_load[width=TILE_WIDTH](i)
        var offset = value_ptr.unsafe_load[width=TILE_WIDTH](i) - target
        var velocity = velocity_ptr.unsafe_load[width=TILE_WIDTH](i)
        step.advance(offset, velocity)
        value_ptr.unsafe_store(i, target + offset)
        velocity_ptr.unsafe_store(i, velocity)
        i += TILE_WIDTH
    while i < count:
        var spring = SpringFloat(values[i], velocities[i])
        spring.advance(targets[i], step)
        values[i] = spring.value
        velocities[i] = spring.velocity
        i += 1
