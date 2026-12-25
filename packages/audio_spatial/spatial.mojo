"""Listener, emitters and the distance, panning, interaural and Doppler cues between them.

`Listener3D.is_valid` and `SpatialEmitter.is_valid` reject NaN, Inf and out-of-range values
where they enter the mixer. The lanes assume valid input.
"""

from std.math import sqrt
from math import Quat, Vec3Lanes, Vec3f
from .dsp import clamp_lanes, exp2_lanes, log2_lanes

comptime SPEED_OF_SOUND: Float32 = 343.0
# Interaural delay of a source at 90 degrees, for a head radius near 8.75 cm.
comptime MAX_ITD_S: Float32 = 0.00065
comptime MAX_COORDINATE: Float32 = 1e9
# Inside this radius pan and Doppler fade out, so a source can cross the head without a jump.
comptime _NEAR_FIELD_M: Float32 = 0.25
# Below 0.5, so that a source at 90 degrees still reaches the far ear, 11 dB down.
comptime _HALF_PAN: Float32 = 0.425
comptime _OCCLUDED_LEVEL_LOSS: Float32 = 0.5


@always_inline
def _within(v: Vec3f, limit: Float32) -> Bool:
    """False also for NaN and Inf."""
    return abs(v.x) <= limit and abs(v.y) <= limit and abs(v.z) <= limit


@always_inline
def _splat[W: SIMDLength](v: Vec3f) -> Vec3Lanes[W]:
    comptime F = SIMD[DType.float32, W]
    return Vec3Lanes[W](F(v.x), F(v.y), F(v.z))


struct Listener3D(TrivialRegisterPassable):
    """Ears at `position`. `right` points out of the right ear."""
    var position: Vec3f
    var velocity: Vec3f
    var right: Vec3f

    def __init__(out self, position: Vec3f, orientation: Quat, velocity: Vec3f = Vec3f(0.0, 0.0, 0.0)):
        """An identity `orientation` faces -Z with +X to the right. It need not be normalized."""
        self.position = position
        self.velocity = velocity
        var q = orientation
        var yy_zz = q.y.fma(q.y, q.z * q.z)
        var norm_sq = q.w.fma(q.w, q.x.fma(q.x, yy_zz))
        if norm_sq > 0.0 and norm_sq <= Float32.max_finite:
            var scale = 2.0 / norm_sq
            self.right = Vec3f(
                (-scale).fma(yy_zz, 1.0),
                scale * q.x.fma(q.y, q.w * q.z),
                scale * q.x.fma(q.z, -(q.w * q.y)),
            )
            return
        if not (
            abs(q.x) <= Float32.max_finite and abs(q.y) <= Float32.max_finite
            and abs(q.z) <= Float32.max_finite and abs(q.w) <= Float32.max_finite
        ):
            var bad = Float32(0.0) / Float32(0.0)
            self.right = Vec3f(bad, bad, bad)
            return
        var qx = Float64(q.x)
        var qy = Float64(q.y)
        var qz = Float64(q.z)
        var qw = Float64(q.w)
        var yy_zz64 = qy * qy + qz * qz
        var scale64 = 2.0 / (qw * qw + qx * qx + yy_zz64)
        self.right = Vec3f(
            Float32(1.0 - scale64 * yy_zz64),
            Float32(scale64 * (qx * qy + qw * qz)),
            Float32(scale64 * (qx * qz - qw * qy)),
        )

    def is_valid(self) -> Bool:
        return _within(self.position, MAX_COORDINATE) and _within(self.velocity, MAX_COORDINATE) and _within(self.right, 2.0)


enum RolloffModel(TrivialRegisterPassable, Equatable):
    """Gain at distance `d`, clamped to [reference, max]."""

    case inverse
    """`ref / (ref + factor * (d - ref))`."""
    case linear
    """`1 - factor * (d - ref) / (max - ref)`, never below zero."""
    case exponential
    """`(d / ref) ^ -factor`."""

    @always_inline
    def to_i32(self) -> Int32:
        match self:
            case RolloffModel.inverse: return 0
            case RolloffModel.linear: return 1
            case RolloffModel.exponential: return 2


@fieldwise_init
struct DistanceRolloff(TrivialRegisterPassable):
    var model: RolloffModel
    var reference_m: Float32
    var max_m: Float32
    var factor: Float32

    def is_valid(self) -> Bool:
        return self.reference_m > 0.0 and self.max_m > self.reference_m and self.max_m <= MAX_COORDINATE and self.factor >= 0.0 and self.factor <= MAX_COORDINATE


struct SpatialEmitter(TrivialRegisterPassable):
    """A point source. `occlusion` runs from 0, in the open, to 1, behind a wall."""
    var position: Vec3f
    var velocity: Vec3f
    var gain: Float32
    var occlusion: Float32
    var rolloff: DistanceRolloff

    def __init__(
        out self,
        position: Vec3f,
        velocity: Vec3f = Vec3f(0.0, 0.0, 0.0),
        gain: Float32 = 1.0,
        occlusion: Float32 = 0.0,
        rolloff: DistanceRolloff = DistanceRolloff(RolloffModel.inverse, 1.0, 60.0, 1.0),
    ):
        self.position = position
        self.velocity = velocity
        self.gain = gain
        self.occlusion = occlusion
        self.rolloff = rolloff

    def is_valid(self) -> Bool:
        return (
            _within(self.position, MAX_COORDINATE)
            and _within(self.velocity, MAX_COORDINATE)
            and self.gain >= 0.0 and self.gain <= MAX_COORDINATE
            and self.occlusion >= 0.0 and self.occlusion <= 1.0
            and self.rolloff.is_valid()
        )


struct EmitterLanes[W: SIMDLength](TrivialRegisterPassable):
    """`W` emitters in SoA form."""
    comptime F = SIMD[DType.float32, Self.W]
    var position: Vec3Lanes[Self.W]
    var velocity: Vec3Lanes[Self.W]
    var gain: Self.F
    var occlusion: Self.F
    var reference_m: Self.F
    var max_m: Self.F
    var factor: Self.F
    var model: SIMD[DType.int32, Self.W]

    def __init__(out self, e: SpatialEmitter):
        """Every lane holds `e`."""
        self.position = _splat[Self.W](e.position)
        self.velocity = _splat[Self.W](e.velocity)
        self.gain = Self.F(e.gain)
        self.occlusion = Self.F(e.occlusion)
        self.reference_m = Self.F(e.rolloff.reference_m)
        self.max_m = Self.F(e.rolloff.max_m)
        self.factor = Self.F(e.rolloff.factor)
        self.model = SIMD[DType.int32, Self.W](e.rolloff.model.to_i32())

    def set_lane(mut self, lane: Int, emitter: SpatialEmitter):
        self.position.x[lane] = emitter.position.x
        self.position.y[lane] = emitter.position.y
        self.position.z[lane] = emitter.position.z
        self.velocity.x[lane] = emitter.velocity.x
        self.velocity.y[lane] = emitter.velocity.y
        self.velocity.z[lane] = emitter.velocity.z
        self.gain[lane] = emitter.gain
        self.occlusion[lane] = emitter.occlusion
        self.reference_m[lane] = emitter.rolloff.reference_m
        self.max_m[lane] = emitter.rolloff.max_m
        self.factor[lane] = emitter.rolloff.factor
        self.model[lane] = emitter.rolloff.model.to_i32()

    @always_inline
    def attenuation(self, distance_m: Self.F) -> Self.F:
        """Distance gain in [0, 1]."""
        var d = min(max(distance_m, self.reference_m), self.max_m)
        var past_ref = d - self.reference_m
        var inverse = self.reference_m / self.factor.fma(past_ref, self.reference_m)
        var linear = max((-self.factor).fma(past_ref / (self.max_m - self.reference_m), Self.F(1.0)), Self.F(0.0))
        var exponential = exp2_lanes(-self.factor * log2_lanes(d / self.reference_m))
        return self.model.eq(0).select(inverse, self.model.eq(1).select(linear, exponential))


@fieldwise_init
struct SpatialCues[W: SIMDLength](TrivialRegisterPassable):
    """What a mixer applies to each voice."""
    var gain_left: SIMD[DType.float32, Self.W]
    var gain_right: SIMD[DType.float32, Self.W]
    var itd_s: SIMD[DType.float32, Self.W]
    """Delay of the left ear when positive, of the right ear when negative."""
    var pitch: SIMD[DType.float32, Self.W]


@always_inline
def doppler_pitch[W: SIMDLength](
    listener_approach: SIMD[DType.float32, W], source_approach: SIMD[DType.float32, W]
) -> SIMD[DType.float32, W]:
    """Pitch ratio in [0.5, 2] for closing speeds in m/s.

    Speeds clamp to half the speed of sound, which keeps the denominator positive. NaN counts as rest.
    """
    comptime LIMIT = SPEED_OF_SOUND * 0.5
    var listener = clamp_lanes(listener_approach.eq(listener_approach).select(listener_approach, 0.0), -LIMIT, LIMIT)
    var source = clamp_lanes(source_approach.eq(source_approach).select(source_approach, 0.0), -LIMIT, LIMIT)
    return clamp_lanes((SPEED_OF_SOUND + listener) / (SPEED_OF_SOUND - source), 0.5, 2.0)


@always_inline
def spatialize[W: SIMDLength](listener: Listener3D, emitters: EmitterLanes[W]) -> SpatialCues[W]:
    comptime F = SIMD[DType.float32, W]
    var offset = emitters.position - _splat[W](listener.position)
    var distance = sqrt(offset.dot(offset))
    var toward = offset * (1.0 / max(distance, F(_NEAR_FIELD_M)))

    # The sine of the azimuth, which also centers a source overhead.
    var side = _splat[W](listener.right).dot(toward)
    var open_level = (-emitters.occlusion).fma(F(_OCCLUDED_LEVEL_LOSS), F(1.0))
    var level = emitters.gain * emitters.attenuation(distance) * open_level

    var listener_approach = _splat[W](listener.velocity).dot(toward)
    var source_approach = -emitters.velocity.dot(toward)
    return SpatialCues[W](
        level * sqrt((-side).fma(F(_HALF_PAN), F(0.5))),
        level * sqrt(side.fma(F(_HALF_PAN), F(0.5))),
        side * MAX_ITD_S,
        doppler_pitch(listener_approach, source_approach),
    )
