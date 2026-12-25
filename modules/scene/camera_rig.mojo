"""Freestanding gameplay camera rig: first person, spring arm, orbit and free fly.

Yaw and pitch follow the orbit camera of the renderer: the arm points along
(sin yaw * cos pitch, sin pitch, cos yaw * cos pitch) and the camera looks down it,
so a positive pitch looks down on the pivot. The view is right-handed, down -Z.

Per frame:
    rig.add_look(yaw_delta, pitch_delta)
    rig.step(target_pos, dt_s)
    # Sweep a sphere of config.probe_radius from rig.pivot to rig.arm_sweep_end().
    rig.apply_arm_hit(hit_fraction)  # 1.0 when the sweep is clear
    var view_proj = rig.compute_view_proj(aspect)
"""

from std.math import atan2, exp, floor, isfinite, sqrt
from math.mat4 import Mat4f
from math.vec import PI, TileF32, Vec3f, Vec4f, clamp_f32, saturate_f32
from math.xform import FrustumSIMD, Quat, sincos_tile_fast

comptime TAU: Float32 = 6.28318530717958647692
comptime DEG_TO_RAD: Float32 = 0.01745329251994329577
comptime LN2: Float64 = 0.69314718055994530942

# 89 degrees. Past 90 the view would turn upside down.
comptime CAMERA_MAX_PITCH: Float32 = 1.55334303427495
# Float32 positions are 1 m apart here. Clamping keeps every matrix entry finite.
comptime CAMERA_MAX_COORD: Float32 = 1.0e7
comptime CAMERA_MAX_LOOK_DELTA: Float32 = 1.0e3

# Shake layers run at multiples of 1/64 of the base frequency, so the phase wraps without a jump.
comptime SHAKE_PHASE_PERIOD: Float32 = 64.0
comptime SHAKE_LAYER_RATE = SIMD[DType.float32, 4](1.0, 2.109375, 4.390625, 0.0)
comptime SHAKE_LAYER_GAIN = SIMD[DType.float32, 4](0.5714286, 0.2857143, 0.1428571, 0.0)
# Starting angle of the yaw, pitch, roll, x, y and z channels.
comptime SHAKE_CHANNEL_PHASE = TileF32(0.7, 2.9, 5.3, 1.6, 4.1, 3.4, 0.0, 0.0)


@always_inline
def _finite_or(value: Float32, fallback: Float32) -> Float32:
    return value if isfinite(value) else fallback


@always_inline
def _is_finite_vec(v: Vec3f) -> Bool:
    return isfinite(v.x) and isfinite(v.y) and isfinite(v.z)


@always_inline
def _clamp_coords(v: Vec3f) -> Vec3f:
    return Vec3f(
        clamp_f32(v.x, -CAMERA_MAX_COORD, CAMERA_MAX_COORD),
        clamp_f32(v.y, -CAMERA_MAX_COORD, CAMERA_MAX_COORD),
        clamp_f32(v.z, -CAMERA_MAX_COORD, CAMERA_MAX_COORD),
    )


@always_inline
def smoothing_alpha(dt_s: Float32, half_life_s: Float32) -> Float32:
    """Share of the remaining distance covered in `dt_s`: 1 - 2^(-dt / half_life).

    A `dt_s` that is not positive gives 0. A half-life that is not positive gives 1.
    """
    if not (dt_s > 0.0):
        return 0.0
    if not (half_life_s > 0.0):
        return 1.0
    var half_lives = Float64(dt_s) / Float64(half_life_s)
    if half_lives >= 64.0:
        return 1.0
    # In Float32 the subtraction would lose most of a short step.
    return Float32(1.0 - exp(-LN2 * half_lives))


@always_inline
def _ease(current: Float32, target: Float32, alpha: Float32) -> Float32:
    return target if alpha >= 1.0 else current + (target - current) * alpha


enum CameraRigMode(TrivialRegisterPassable, Equatable):
    """How the rig places the eye relative to its target."""

    case first_person
    """The eye sits on the target."""
    case third_person_spring
    """The pivot lags behind the target and the arm trails it."""
    case orbit_target
    """The pivot sits on the target and the arm turns around it."""
    case free_fly
    """`fly` moves the eye. The target passed to `step` is ignored."""

    @always_inline
    def has_arm(self) -> Bool:
        return self == CameraRigMode.third_person_spring or self == CameraRigMode.orbit_target


@fieldwise_init
struct CameraRigConfig(Copyable, Movable, TrivialRegisterPassable):
    """Lens, limits and smoothing times. Angles are in radians except `fov_deg`."""

    var fov_deg: Float32
    """Vertical field of view."""
    var near_z: Float32
    var far_z: Float32
    var pitch_min: Float32
    var pitch_max: Float32
    var arm_distance: Float32
    var probe_radius: Float32
    """Radius of the sphere swept along the arm. It also bounds the shake translation."""
    var pos_half_life_s: Float32
    var rot_half_life_s: Float32
    var arm_in_half_life_s: Float32
    """Used when the wanted arm gets shorter. An arm hit does not wait for it."""
    var arm_out_half_life_s: Float32

    @staticmethod
    def default() -> Self:
        return Self(
            fov_deg=60.0, near_z=0.1, far_z=1000.0,
            pitch_min=-1.4, pitch_max=1.4,
            arm_distance=4.0, probe_radius=0.2,
            pos_half_life_s=0.08, rot_half_life_s=0.03,
            arm_in_half_life_s=0.04, arm_out_half_life_s=0.25,
        )

    def sanitized(self) -> Self:
        """Replaces non-finite fields with their defaults and clamps the rest to a usable range."""
        var d = Self.default()
        var near_z = clamp_f32(_finite_or(self.near_z, d.near_z), 1e-3, 1e4)
        var pitch_min = clamp_f32(_finite_or(self.pitch_min, d.pitch_min), -CAMERA_MAX_PITCH, CAMERA_MAX_PITCH)
        var pitch_max = clamp_f32(_finite_or(self.pitch_max, d.pitch_max), -CAMERA_MAX_PITCH, CAMERA_MAX_PITCH)
        return Self(
            fov_deg=clamp_f32(_finite_or(self.fov_deg, d.fov_deg), 1.0, 170.0),
            near_z=near_z,
            far_z=clamp_f32(_finite_or(self.far_z, d.far_z), near_z * 1.01, CAMERA_MAX_COORD),
            pitch_min=min(pitch_min, pitch_max),
            pitch_max=max(pitch_min, pitch_max),
            arm_distance=clamp_f32(_finite_or(self.arm_distance, d.arm_distance), 0.0, CAMERA_MAX_COORD),
            probe_radius=clamp_f32(_finite_or(self.probe_radius, d.probe_radius), 0.0, CAMERA_MAX_COORD),
            pos_half_life_s=max(_finite_or(self.pos_half_life_s, d.pos_half_life_s), 0.0),
            rot_half_life_s=max(_finite_or(self.rot_half_life_s, d.rot_half_life_s), 0.0),
            arm_in_half_life_s=max(_finite_or(self.arm_in_half_life_s, d.arm_in_half_life_s), 0.0),
            arm_out_half_life_s=max(_finite_or(self.arm_out_half_life_s, d.arm_out_half_life_s), 0.0),
        )


@fieldwise_init
struct CameraShake(Copyable, Movable, TrivialRegisterPassable):
    """One shake sample: angles in radians and a translation in camera axes."""

    var yaw: Float32
    var pitch: Float32
    var roll: Float32
    var offset: Vec3f


struct CameraTrauma(Copyable, Movable, TrivialRegisterPassable):
    """Screen shake whose amplitude is the square of a linearly decaying trauma in [0, 1].

    The shake is a function of the calls made since the trauma was last zero, with no random state.
    """

    var trauma: Float32
    var phase: Float32
    """Cycles of the slowest layer, in [0, SHAKE_PHASE_PERIOD)."""
    var decay_per_s: Float32
    var frequency_hz: Float32
    var max_angle: Float32
    """Bound of each of yaw, pitch and roll, in radians."""
    var max_offset: Float32
    """Bound of each translation axis."""

    def __init__(
        out self,
        decay_per_s: Float32 = 1.2,
        frequency_hz: Float32 = 7.0,
        max_angle: Float32 = 0.06,
        max_offset: Float32 = 0.1,
    ):
        self.trauma = 0.0
        self.phase = 0.0
        self.decay_per_s = clamp_f32(_finite_or(decay_per_s, 1.2), 0.01, 1e3)
        self.frequency_hz = clamp_f32(_finite_or(frequency_hz, 7.0), 0.0, 1e3)
        self.max_angle = clamp_f32(_finite_or(max_angle, 0.06), 0.0, 0.5)
        self.max_offset = clamp_f32(_finite_or(max_offset, 0.1), 0.0, 1e3)

    def add_trauma(mut self, amount: Float32):
        """Adds to the trauma, up to 1. Amounts that are negative or not finite are ignored."""
        self.trauma = saturate_f32(self.trauma + max(_finite_or(amount, 0.0), 0.0))

    def step_trauma(mut self, dt_s: Float32):
        if not (dt_s > 0.0):
            return
        # Compare before multiplying: an infinite dt also ends the shake here.
        if dt_s >= self.trauma / self.decay_per_s:
            self.trauma = 0.0
            self.phase = 0.0
            return
        self.trauma = max(self.trauma - self.decay_per_s * dt_s, 0.0)
        var phase = self.phase + self.frequency_hz * dt_s
        self.phase = phase - SHAKE_PHASE_PERIOD * floor(phase / SHAKE_PHASE_PERIOD)

    def sample(self) -> CameraShake:
        if self.trauma == 0.0:
            return CameraShake(0.0, 0.0, 0.0, Vec3f(0.0, 0.0, 0.0))
        var wave = TileF32(0.0)
        comptime for layer in range(3):
            var angle = SHAKE_CHANNEL_PHASE * Float32(layer + 1) + TAU * SHAKE_LAYER_RATE[layer] * self.phase
            wave += sincos_tile_fast(angle)[0] * SHAKE_LAYER_GAIN[layer]
        var power = self.trauma * self.trauma
        var angles = wave * (power * self.max_angle)
        var shift = wave * (power * self.max_offset)
        return CameraShake(angles[0], angles[1], angles[2], Vec3f(shift[3], shift[4], shift[5]))


struct CameraRigState(Copyable, Movable, TrivialRegisterPassable):
    """Smoothed camera pose. Every easing depends on elapsed time, not on the number of steps."""

    var config: CameraRigConfig
    """Replace it through `set_config`, which validates the values."""
    var mode: CameraRigMode
    var target: Vec3f
    var pivot: Vec3f
    var target_yaw: Float32
    var target_pitch: Float32
    var yaw: Float32
    var pitch: Float32
    var arm_length: Float32
    var arm_limit: Float32
    """Longest arm allowed by the last sweep."""
    var trauma: CameraTrauma

    def __init__(
        out self,
        mode: CameraRigMode,
        config: CameraRigConfig = CameraRigConfig.default(),
        position: Vec3f = Vec3f(0.0, 0.0, 0.0),
    ):
        self.config = config.sanitized()
        self.mode = mode
        self.target = _clamp_coords(position) if _is_finite_vec(position) else Vec3f(0.0, 0.0, 0.0)
        self.pivot = self.target
        self.target_yaw = 0.0
        self.target_pitch = clamp_f32(0.0, self.config.pitch_min, self.config.pitch_max)
        self.yaw = 0.0
        self.pitch = self.target_pitch
        self.arm_length = self.config.arm_distance if mode.has_arm() else Float32(0.0)
        self.arm_limit = CAMERA_MAX_COORD
        self.trauma = CameraTrauma()

    def set_config(mut self, config: CameraRigConfig):
        self.config = config.sanitized()
        self.target_pitch = clamp_f32(self.target_pitch, self.config.pitch_min, self.config.pitch_max)

    def set_mode(mut self, mode: CameraRigMode):
        """Changes the mode. The arm eases to its new length, and free fly starts from the current eye."""
        if mode == CameraRigMode.free_fly and self.mode != mode:
            self.pivot = _clamp_coords(self.pivot + self.arm_direction() * self.arm_length)
            self.target = self.pivot
            self.arm_length = 0.0
        self.mode = mode

    def add_look(mut self, yaw_delta: Float32, pitch_delta: Float32):
        """Turns the wanted view by angles in radians. Deltas that are not finite are ignored."""
        var turn = clamp_f32(_finite_or(yaw_delta, 0.0), -CAMERA_MAX_LOOK_DELTA, CAMERA_MAX_LOOK_DELTA)
        var tilt = clamp_f32(_finite_or(pitch_delta, 0.0), -CAMERA_MAX_LOOK_DELTA, CAMERA_MAX_LOOK_DELTA)
        self._set_target_yaw(self.target_yaw + turn)
        self.target_pitch = clamp_f32(self.target_pitch + tilt, self.config.pitch_min, self.config.pitch_max)

    def look_at(mut self, point: Vec3f):
        """Turns the wanted view from the pivot toward `point` the short way round.

        A point on the pivot, or one that is not finite, leaves the view alone. A point straight
        above or below keeps the yaw.
        """
        if not _is_finite_vec(point):
            return
        var to_eye = self.pivot - _clamp_coords(point)
        var flat = sqrt(to_eye.x * to_eye.x + to_eye.z * to_eye.z)
        if flat <= 1e-6 and abs(to_eye.y) <= 1e-6:
            return
        if flat > 1e-6:
            var turn = atan2(to_eye.x, to_eye.z) - self.yaw
            self._set_target_yaw(self.yaw + turn - TAU * floor(turn / TAU + 0.5))
        self.target_pitch = clamp_f32(atan2(to_eye.y, flat), self.config.pitch_min, self.config.pitch_max)

    def fly(mut self, local_delta: Vec3f):
        """Moves the free-fly target along the camera axes: +X right, +Y up, -Z forward."""
        if _is_finite_vec(local_delta):
            var world_delta = self.rotation().rotate_vec3(_clamp_coords(local_delta))
            self.target = _clamp_coords(self.target + world_delta)

    def step(mut self, target_pos: Vec3f, dt_s: Float32):
        """Advances the smoothing and the shake. A target that is not finite keeps the last one.

        With a `dt_s` that is zero, negative or NaN only a rigid pivot moves.
        """
        var follows = self.mode != CameraRigMode.free_fly
        if follows and _is_finite_vec(target_pos):
            self.target = _clamp_coords(target_pos)

        var rigid = self.mode == CameraRigMode.first_person or self.mode == CameraRigMode.orbit_target
        var pos_alpha = Float32(1.0) if rigid else smoothing_alpha(dt_s, self.config.pos_half_life_s)
        self.pivot = Vec3f(
            _ease(self.pivot.x, self.target.x, pos_alpha),
            _ease(self.pivot.y, self.target.y, pos_alpha),
            _ease(self.pivot.z, self.target.z, pos_alpha),
        )
        var rot_alpha = smoothing_alpha(dt_s, self.config.rot_half_life_s)
        self.yaw = _ease(self.yaw, self.target_yaw, rot_alpha)
        self.pitch = _ease(self.pitch, self.target_pitch, rot_alpha)

        var wanted = min(self._wanted_arm(), self.arm_limit)
        var half_life = self.config.arm_in_half_life_s
        if wanted > self.arm_length:
            half_life = self.config.arm_out_half_life_s
        self.arm_length = _ease(self.arm_length, wanted, smoothing_alpha(dt_s, half_life))
        self.trauma.step_trauma(dt_s)

    def snap(mut self):
        """Ends all easing at once, for a teleport or a cut. The arm still respects the last sweep."""
        self.pivot = self.target
        self.yaw = self.target_yaw
        self.pitch = self.target_pitch
        self.arm_length = min(self._wanted_arm(), self.arm_limit)

    def arm_sweep_end(self) -> Vec3f:
        """End of the collision sweep that starts at `pivot`, for the arm at its full length."""
        return self.pivot + self.arm_direction() * self._arm_reach()

    def apply_arm_hit(mut self, hit_fraction: Float32):
        """Takes the result of the sweep to `arm_sweep_end`: the clear share of it, or 1 without a hit.

        A longer arm is cut to the hit at once. `step` eases it back out when the limit grows.
        NaN keeps the last limit.
        """
        if hit_fraction >= 1.0:
            self.arm_limit = CAMERA_MAX_COORD
        elif hit_fraction < 1.0:
            self.arm_limit = max(hit_fraction, 0.0) * self._arm_reach()
            self.arm_length = min(self.arm_length, self.arm_limit)

    def arm_direction(self) -> Vec3f:
        """Unit vector from the pivot to the eye, without shake."""
        return Quat.from_angles(-self.pitch, self.yaw, 0.0).rotate_vec3(Vec3f(0.0, 0.0, 1.0))

    def rotation(self) -> Quat:
        """Camera-to-world rotation, shake included."""
        var shake = self.trauma.sample()
        var pitch = clamp_f32(self.pitch + shake.pitch, -CAMERA_MAX_PITCH, CAMERA_MAX_PITCH)
        return Quat.from_angles(-pitch, self.yaw + shake.yaw, shake.roll)

    def eye_position(self) -> Vec3f:
        """World position of the eye. The shake keeps it inside the swept sphere."""
        var offset = self.trauma.sample().offset
        var length = offset.length()
        if length > self.config.probe_radius:
            offset = offset * (self.config.probe_radius / length)
        var eye = self.pivot + self.arm_direction() * self.arm_length
        return eye + self.rotation().rotate_vec3(offset)

    def compute_view(self) -> Mat4f:
        # Mat4f.look_at would lose the direction far from the origin, where eye + forward rounds to eye.
        var rot = self.rotation()
        var eye = self.eye_position()
        var r = rot.rotate_vec3(Vec3f(1.0, 0.0, 0.0))
        var u = rot.rotate_vec3(Vec3f(0.0, 1.0, 0.0))
        var b = rot.rotate_vec3(Vec3f(0.0, 0.0, 1.0))
        return Mat4f(
            Vec4f(r.x, u.x, b.x, 0.0),
            Vec4f(r.y, u.y, b.y, 0.0),
            Vec4f(r.z, u.z, b.z, 0.0),
            Vec4f(-r.dot(eye), -u.dot(eye), -b.dot(eye), 1.0),
        )

    def compute_view_proj(self, aspect: Float32) -> Mat4f:
        """Vulkan clip-space matrix (Y flipped, Z in [0, 1]).

        `aspect` is width over height. A value that is not finite and positive counts as 1.
        """
        var ratio = aspect if isfinite(aspect) and aspect > 0.0 else Float32(1.0)
        var projection = Mat4f.perspective_vk(
            self.config.fov_deg * DEG_TO_RAD, clamp_f32(ratio, 1e-3, 1e3), self.config.near_z, self.config.far_z
        )
        return projection.mul(self.compute_view())

    def extract_frustum_planes(self, aspect: Float32) -> FrustumSIMD:
        """Six unit planes facing inward, in the lane order of `FrustumSIMD.from_view_proj`.

        Clip space has Y flipped, so lane 2 bounds the top of the view and lane 3 the bottom.
        """
        var m = self.compute_view_proj(aspect)
        var frustum = FrustumSIMD.from_view_proj(
            m.c0.x, m.c0.y, m.c0.z, m.c0.w,
            m.c1.x, m.c1.y, m.c1.z, m.c1.w,
            m.c2.x, m.c2.y, m.c2.z, m.c2.w,
            m.c3.x, m.c3.y, m.c3.z, m.c3.w,
        )
        # The far row is w - z, which cancels to about near / far and keeps few correct digits.
        var back = self.rotation().rotate_vec3(Vec3f(0.0, 0.0, 1.0))
        frustum.nx[5] = back.x
        frustum.ny[5] = back.y
        frustum.nz[5] = back.z
        frustum.d[5] = self.config.far_z - back.dot(self.eye_position())
        return frustum

    @always_inline
    def _wanted_arm(self) -> Float32:
        return self.config.arm_distance if self.mode.has_arm() else Float32(0.0)

    @always_inline
    def _arm_reach(self) -> Float32:
        # An arm that is still easing in is longer than the wanted one.
        return max(self._wanted_arm(), self.arm_length)

    @always_inline
    def _set_target_yaw(mut self, yaw: Float32):
        # Both angles move by the same whole turns, so the remaining turn does not change.
        var turns = TAU * floor(yaw / TAU + 0.5)
        self.target_yaw = yaw - turns
        self.yaw -= turns


def frustum_contains_sphere(frustum: FrustumSIMD, center: Vec3f, radius: Float32) -> Bool:
    """True unless the sphere lies wholly outside one plane. Touching a plane counts as inside."""
    var distance = frustum.nx * center.x + frustum.ny * center.y + frustum.nz * center.z + frustum.d
    return distance.ge(TileF32(-radius)).reduce_and()


def frustum_contains_aabb(frustum: FrustumSIMD, box_min: Vec3f, box_max: Vec3f) -> Bool:
    """True unless the box lies wholly outside one plane. Touching a plane counts as inside.

    A box near a frustum edge can pass while outside, as in `frustum_test_aabb_tile`.
    """
    var zero = TileF32(0.0)
    var x = frustum.nx.ge(zero).select(TileF32(box_max.x), TileF32(box_min.x))
    var y = frustum.ny.ge(zero).select(TileF32(box_max.y), TileF32(box_min.y))
    var z = frustum.nz.ge(zero).select(TileF32(box_max.z), TileF32(box_min.z))
    var distance = frustum.nx * x + frustum.ny * y + frustum.nz * z + frustum.d
    return distance.ge(zero).reduce_and()
