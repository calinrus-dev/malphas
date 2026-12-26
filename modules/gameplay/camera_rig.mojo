"""Third-person spring-arm camera that sweeps its path against the physics world and shakes on impacts.

A rounded product that feeds a sum goes through `fma`. The compiler fuses the plain form or not depending on the
optimization level and the code around it, which moves the last bits.
"""

from std.math import exp, round, sqrt
from math.vec import PI, TileF32, Vec3f, clamp_f32, saturate_f32, smoothstep_f32
from math.xform import sincos_tile_fast
from physics import ALL_LAYERS, INVALID_BODY, PhysicsWorld, physics_sweep_sphere

comptime WALL_SKIN: Float32 = 0.02  # Gap between the probe sphere and the surface it stops at
comptime MIN_ORBIT_DISTANCE: Float32 = 0.2  # `build_orbit_camera_gpu` moves the eye back below this distance
comptime FULL_TURN: Float32 = 2.0 * PI


@fieldwise_init
struct SpringArmConfig(Copyable, Movable, TrivialRegisterPassable):
    """Lengths in meters, angles in radians and rates in 1/s."""

    var pivot_height: Float32
    var shoulder_offset: Float32  # Positive to the right of the view
    var arm_length: Float32
    var probe_radius: Float32
    var follow_rate: Float32
    var recover_rate: Float32
    var min_pitch: Float32
    var max_pitch: Float32
    var trauma_decay: Float32
    var shake_frequency: Float32
    var shake_distance: Float32
    var shake_angle: Float32
    var occluder_mask: UInt32

    @staticmethod
    def default() -> Self:
        return Self(0.45, 0.4, 4.2, 0.22, 14.0, 5.0, -0.45, 1.15, 1.4, 18.0, 0.25, 0.06, ALL_LAYERS)


@always_inline
def _along(start: Vec3f, way: Vec3f, share: Float32) -> Vec3f:
    """The point `start + way * share`."""
    return Vec3f(way.x.fma(share, start.x), way.y.fma(share, start.y), way.z.fma(share, start.z))


@no_inline
def _follow(mut x: Float32, mut v: Float32, goal: Float32, rate: Float32, dt: Float32):
    """Exact critically damped spring step, so the motion toward a fixed goal does not depend on the step size.
    Not inlined: a `goal` that is a product would fuse with the first subtraction."""
    var offset = x - goal
    var slope = offset.fma(rate, v)
    var fade = exp(-rate * dt)
    x = slope.fma(dt, offset).fma(fade, goal)
    v = (slope * rate).fma(-dt, v) * fade


@always_inline
def _arm_direction(yaw: Float32, pitch: Float32) -> Tuple[Vec3f, Vec3f]:
    """Unit vectors from the pivot to the eye, as in `build_orbit_camera_gpu`, and to the right of the view."""
    var s, c = sincos_tile_fast(TileF32(yaw, pitch, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0))
    return Vec3f(s[0] * c[1], s[1], c[0] * c[1]), Vec3f(c[0], 0.0, -s[0])


@always_inline
def _noise_at(seed: UInt32, channel: UInt32, cell: UInt32) -> Float32:
    """Hash of a noise cell in [-1, 1)."""
    var h = (seed * 0x9E3779B1) ^ (channel * 0x85EBCA77) ^ (cell * 0xC2B2AE3D)
    h = (h ^ (h >> 16)) * 0x85EBCA6B
    h = (h ^ (h >> 13)) * 0xC2B2AE35
    return Float32((h ^ (h >> 16)) >> 8) * Float32(1.1920929e-7) - Float32(1.0)


struct SpringArmCamera(Copyable, Movable):
    """Orbit camera on a spring arm. Call `orbit` with pointer input, then `update` once per tick after the actor moves."""

    var cfg: SpringArmConfig
    var yaw: Float32
    var pitch: Float32
    var anchor: Vec3f
    var anchor_velocity: Vec3f
    var arm_length: Float32
    var arm_velocity: Float32
    var occluded: Bool
    var trauma: Float32
    var shake_phase: Float32
    var shake_seed: UInt32
    var eye: Vec3f
    var view_yaw: Float32
    var view_pitch: Float32

    def __init__(out self, target: Vec3f, cfg: SpringArmConfig = SpringArmConfig.default()):
        self.cfg = cfg
        self.yaw = 0.0
        self.pitch = clamp_f32(0.22, cfg.min_pitch, cfg.max_pitch)
        self.anchor = target + Vec3f(0.0, cfg.pivot_height, 0.0)
        self.anchor_velocity = Vec3f(0.0, 0.0, 0.0)
        self.arm_length = cfg.arm_length
        self.arm_velocity = 0.0
        self.occluded = False
        self.trauma = 0.0
        self.shake_phase = 0.0
        self.shake_seed = 0
        self.eye = self.anchor
        self.view_yaw = self.yaw
        self.view_pitch = self.pitch

    def snap_to(mut self, target: Vec3f):
        """Drops the follow lag after a teleport or a respawn."""
        self.anchor = target + Vec3f(0.0, self.cfg.pivot_height, 0.0)
        self.anchor_velocity = Vec3f(0.0, 0.0, 0.0)
        self.arm_length = self.cfg.arm_length
        self.arm_velocity = 0.0

    def orbit(mut self, yaw_delta: Float32, pitch_delta: Float32):
        var yaw = self.yaw + yaw_delta
        self.yaw = round(yaw / FULL_TURN).fma(-FULL_TURN, yaw)
        self.pitch = clamp_f32(self.pitch + pitch_delta, self.cfg.min_pitch, self.cfg.max_pitch)

    def add_trauma(mut self, amount: Float32):
        """Adds shake energy, held in [0, 1]. The shake grows with its square."""
        if amount > 0.0 and amount <= Float32.max_finite:
            self.trauma = saturate_f32(self.trauma + amount)

    def update(mut self, world: PhysicsWorld, target: Vec3f, dt: Float32, ignore_body: UInt64 = INVALID_BODY):
        """Follows `target`. The path from `target` to the eye stays clear of solid bodies other than `ignore_body`."""
        if not (dt > 0.0 and dt <= Float32.max_finite):
            return
        var head = target + Vec3f(0.0, self.cfg.pivot_height, 0.0)
        _follow(self.anchor.x, self.anchor_velocity.x, head.x, self.cfg.follow_rate, dt)
        _follow(self.anchor.y, self.anchor_velocity.y, head.y, self.cfg.follow_rate, dt)
        _follow(self.anchor.z, self.anchor_velocity.z, head.z, self.cfg.follow_rate, dt)

        # The anchor trails the target and can lag behind a corner, so the sweeps start at the target itself.
        var out, right = _arm_direction(self.yaw, self.pitch)
        var shoulder = _along(self.anchor, right, self.cfg.shoulder_offset)
        var pivot = _along(head, shoulder - head, self._clear_share(world, head, shoulder, ignore_body))
        var share = self._clear_share(world, pivot, _along(pivot, out, self.cfg.arm_length), ignore_body)
        var clear = self.cfg.arm_length * share
        self.occluded = share < 1.0
        _follow(self.arm_length, self.arm_velocity, clear, self.cfg.recover_rate, dt)
        if self.arm_length >= clear:
            self.arm_length = clear
            self.arm_velocity = 0.0
        self.eye = _along(pivot, out, self.arm_length)

        var shake = self.trauma * self.trauma
        self.view_yaw = (self._noise(0) * shake).fma(self.cfg.shake_angle, self.yaw)
        self.view_pitch = (self._noise(1) * shake).fma(self.cfg.shake_angle, self.pitch)
        if shake > 0.0:
            var push = Vec3f(self._noise(2), self._noise(3), self._noise(4))
            var reach = shake * self.cfg.shake_distance
            reach *= self._clear_share(world, self.eye, _along(self.eye, push, reach), ignore_body)
            self.eye = _along(self.eye, push, reach)
            self.shake_phase = self.cfg.shake_frequency.fma(dt, self.shake_phase)
            self.trauma = max(self.cfg.trauma_decay.fma(-dt, self.trauma), Float32(0.0))
            if self.trauma == 0.0:
                self.shake_phase = 0.0
                self.shake_seed += 1

    def orbit_view(self) -> Tuple[Vec3f, Float32]:
        """Focus point and distance that make `scene_set_camera` place the eye at `eye` with `view_yaw` and `view_pitch`."""
        var distance = max(self.arm_length, MIN_ORBIT_DISTANCE)
        var out, _ = _arm_direction(self.view_yaw, self.view_pitch)
        return _along(self.eye, out, -distance), distance

    def _clear_share(self, world: PhysicsWorld, start: Vec3f, end: Vec3f, ignore_body: UInt64) -> Float32:
        """Share of the way from `start` to `end` that the probe sphere covers before it meets a solid body."""
        var hit = physics_sweep_sphere(world, start, end, self.cfg.probe_radius, ignore_body, self.cfg.occluder_mask)
        if hit.hit == 0:
            return 1.0
        var way = end - start
        return max(hit.toi - WALL_SKIN / sqrt(way.x.fma(way.x, way.y.fma(way.y, way.z * way.z))), Float32(0.0))

    def _noise(self, channel: UInt32) -> Float32:
        var phase = self.shake_phase if (self.shake_phase >= 0.0 and self.shake_phase < Float32(4294967040.0)) else Float32(0.0)
        var cell = UInt32(phase)
        var a = _noise_at(self.shake_seed, channel, cell)
        var b = _noise_at(self.shake_seed, channel, cell + 1)
        return smoothstep_f32(0.0, 1.0, phase - Float32(cell)).fma(b - a, a)
