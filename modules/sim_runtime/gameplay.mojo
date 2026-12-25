"""Freestanding third-person gameplay module: camera spring-arm, character controller & Sanctum arena."""

from std.benchmark import keep
from std.math import atan2, cos, sin, sqrt
from abi.host import AllocPagesFn, FreePagesFn
from audio import (
    AUDIO_MAT_METAL, AUDIO_MAT_STONE, MalphasAudioWorld,
    audio_trigger_modal_impact, audio_world_destroy, audio_world_init,
)
from ecs.world import EcsWorld
from scene.scene_state import scene_set_camera
from input import INPUT_KEY_SPACE, INPUT_MOD_SHIFT, InputActionMap
from math.vec import Vec3f, clamp_f32
from physics import (
    BODY_FLAG_TRIGGER, INVALID_BODY, BodyDesc, CharacterConfig, CharacterState, PhysicsWorld,
    body_handle_index, physics_move_character, physics_overlap_sphere, physics_set_trigger,
    physics_spawn_body, physics_sweep_sphere, physics_world_destroy, physics_world_init,
)

comptime GAMEPLAY_ACTION_JUMP: Int = 0
comptime GAMEPLAY_ACTION_SPRINT: Int = 1
comptime GAMEPLAY_TRIGGER_TAG_SHIFT: UInt64 = 16


enum LocomotionState(Copyable, Movable, Equatable):
    """Third-person character locomotion state for animation & audio cues."""

    case idle
    case walk
    case run
    case jump
    case fall
    case land


enum GameplayTriggerKind(Copyable, Movable, Equatable):
    """Typed trigger volume classification for gameplay zones."""

    case none
    case checkpoint
    case door_open
    case audio_cue
    case goal


def locomotion_state_to_u32(state: LocomotionState) -> UInt32:
    match state:
        case LocomotionState.idle: return 0
        case LocomotionState.walk: return 1
        case LocomotionState.run: return 2
        case LocomotionState.jump: return 3
        case LocomotionState.fall: return 4
        case LocomotionState.land: return 5


def gameplay_trigger_to_u32(kind: GameplayTriggerKind) -> UInt32:
    match kind:
        case GameplayTriggerKind.none: return 0
        case GameplayTriggerKind.checkpoint: return 1
        case GameplayTriggerKind.door_open: return 2
        case GameplayTriggerKind.audio_cue: return 3
        case GameplayTriggerKind.goal: return 4


def gameplay_trigger_from_u32(raw: UInt32) -> GameplayTriggerKind:
    if raw == 1: return GameplayTriggerKind.checkpoint
    if raw == 2: return GameplayTriggerKind.door_open
    if raw == 3: return GameplayTriggerKind.audio_cue
    if raw == 4: return GameplayTriggerKind.goal
    return GameplayTriggerKind.none


def encode_trigger_entity_tag(kind: GameplayTriggerKind, zone_id: UInt32) -> UInt64:
    """Packs trigger kind (low 16 bits) and zone ID into BodyDesc.user_entity_id."""
    return UInt64(gameplay_trigger_to_u32(kind)) | (UInt64(zone_id) << GAMEPLAY_TRIGGER_TAG_SHIFT)


def make_third_person_input_map() -> InputActionMap:
    """Builds the canonical WASD + Space (Jump) + Shift/Q (Sprint) input map."""
    var m = InputActionMap.empty()
    _ = m.bind_key_axis(0, UInt32(ord("D")), UInt32(ord("A")))
    _ = m.bind_key_axis(1, UInt32(ord("W")), UInt32(ord("S")))
    _ = m.bind_key_action(GAMEPLAY_ACTION_JUMP, INPUT_KEY_SPACE)
    m.set_action_buffer_window(GAMEPLAY_ACTION_JUMP, Float32(0.12))
    _ = m.bind_key_action(GAMEPLAY_ACTION_SPRINT, UInt32(ord("Q")))
    return m^


@fieldwise_init
struct ThirdPersonInput(Copyable, Movable, TrivialRegisterPassable):
    """Per-tick third-person movement, jump, sprint, and camera orbit commands."""

    var move_x: Float32
    var move_y: Float32
    var orbit_yaw: Float32
    var orbit_pitch: Float32
    var jump_pressed: Bool
    var sprint: Bool

    @staticmethod
    def idle() -> Self:
        return Self(0.0, 0.0, 0.0, 0.0, False, False)


def third_person_input_from_map(
    keys: InputActionMap, orbit_sensitivity: Float32 = Float32(0.004)
) -> ThirdPersonInput:
    """Samples movement axes, jump edge, sprint state, and pointer orbit from InputActionMap."""
    var move = keys.axis_2d(0, 1, True)
    var sprint_held = keys.action_down(GAMEPLAY_ACTION_SPRINT) or (keys.modifiers & INPUT_MOD_SHIFT) != 0
    return ThirdPersonInput(
        move[0], move[1], -keys.mouse_dx * orbit_sensitivity, keys.mouse_dy * orbit_sensitivity,
        keys.action_just_pressed(GAMEPLAY_ACTION_JUMP), sprint_held,
    )


@fieldwise_init
struct ThirdPersonCameraRig(Copyable, Movable, TrivialRegisterPassable):
    """Smooth yaw/pitch orbit rig with exact sphere-sweep spring-arm occlusion & recovery."""

    var yaw: Float32
    var pitch: Float32
    var target_yaw: Float32
    var target_pitch: Float32
    var pivot_offset: Vec3f
    var desired_dist: Float32
    var min_dist: Float32
    var current_dist: Float32
    var probe_radius: Float32
    var orbit_smooth_rate: Float32
    var recover_rate: Float32
    var min_pitch: Float32
    var max_pitch: Float32
    var pivot: Vec3f
    var camera_pos: Vec3f
    var occluded: UInt32

    @staticmethod
    def default() -> Self:
        return Self(
            0.0, Float32(0.22), 0.0, Float32(0.22), Vec3f(0.0, Float32(0.45), 0.0),
            Float32(4.2), Float32(0.65), Float32(4.2), Float32(0.22),
            Float32(16.0), Float32(6.5), Float32(-0.45), Float32(1.15),
            Vec3f(0.0, Float32(1.365), 0.0), Vec3f(0.0, Float32(2.28), Float32(4.1)), 0,
        )

    def add_orbit_input(mut self, yaw_delta: Float32, pitch_delta: Float32):
        self.target_yaw += yaw_delta
        self.target_pitch = clamp_f32(self.target_pitch + pitch_delta, self.min_pitch, self.max_pitch)

    def set_orbit_target(mut self, yaw: Float32, pitch: Float32):
        self.target_yaw = yaw
        self.target_pitch = clamp_f32(pitch, self.min_pitch, self.max_pitch)

    def forward_xz(self) -> Vec3f:
        return Vec3f(-sin(self.yaw), 0.0, -cos(self.yaw))

    def right_xz(self) -> Vec3f:
        return Vec3f(cos(self.yaw), 0.0, -sin(self.yaw))

    def update(mut self, physics: PhysicsWorld, target_pos: Vec3f, dt: Float32, ignore_body: UInt64 = INVALID_BODY):
        if dt > Float32(0.0):
            var orbit_alpha = min(Float32(1.0), self.orbit_smooth_rate * dt)
            self.yaw += (self.target_yaw - self.yaw) * orbit_alpha
            self.pitch += (self.target_pitch - self.pitch) * orbit_alpha

        var cp = cos(self.pitch)
        # Same orbit as build_orbit_camera_gpu, which draws the view from this yaw and pitch.
        var arm_dir = Vec3f(sin(self.yaw) * cp, sin(self.pitch), cos(self.yaw) * cp)
        self.pivot = target_pos + self.pivot_offset
        var ideal_pos = self.pivot + arm_dir * self.desired_dist

        var hit = physics_sweep_sphere(physics, self.pivot, ideal_pos, self.probe_radius, ignore_body)
        if hit.hit != 0:
            var safe_dist = clamp_f32(hit.toi * self.desired_dist - Float32(0.05), self.min_dist, self.desired_dist)
            if safe_dist <= self.current_dist or dt <= Float32(0.0):
                self.current_dist = safe_dist
            else:
                self.current_dist += (safe_dist - self.current_dist) * min(Float32(1.0), self.recover_rate * dt)
            self.occluded = 1
        else:
            self.occluded = 0
            if dt > Float32(0.0):
                self.current_dist += (self.desired_dist - self.current_dist) * min(Float32(1.0), self.recover_rate * dt)
            else:
                self.current_dist = self.desired_dist

        self.camera_pos = self.pivot + arm_dir * self.current_dist

    def sync_to_ecs_camera(self, mut ecs: EcsWorld):
        scene_set_camera(ecs, self.yaw, self.pitch, self.current_dist, self.pivot.x, self.pivot.y, self.pivot.z)


@fieldwise_init
struct ThirdPersonConfig(Copyable, Movable, TrivialRegisterPassable):
    """Tuning parameters for the third-person kinematic character controller."""

    var char_cfg: CharacterConfig
    var walk_speed: Float32
    var run_speed: Float32
    var accel_ground: Float32
    var accel_air: Float32
    var gravity: Float32
    var jump_speed: Float32
    var coyote_duration: Float32
    var jump_buffer_duration: Float32
    var land_hold_duration: Float32
    var walk_step_dist: Float32
    var run_step_dist: Float32

    @staticmethod
    def default() -> Self:
        return Self(
            CharacterConfig.humanoid(), Float32(3.5), Float32(6.5), Float32(28.0), Float32(10.0),
            Float32(-22.0), Float32(7.2), Float32(0.12), Float32(0.12), Float32(0.10),
            Float32(1.15), Float32(1.65),
        )


@fieldwise_init
struct ThirdPersonController(Copyable, Movable):
    """Kinematic third-person controller with coyote jump, locomotion FSM, audio cues & triggers."""

    var cfg: ThirdPersonConfig
    var body: CharacterState
    var locomotion: LocomotionState
    var facing_yaw: Float32
    var coyote_timer: Float32
    var jump_buffer_timer: Float32
    var land_timer: Float32
    var step_distance_accum: Float32
    var footstep_count: UInt32
    var landing_count: UInt32
    var last_step_emitted_footstep: Bool
    var last_step_emitted_landing: Bool
    var last_landing_speed: Float32
    var active_trigger: GameplayTriggerKind
    var active_trigger_body: UInt64
    var entered_trigger: GameplayTriggerKind
    var trigger_enter_count: UInt32
    var goal_reached: UInt32

    @staticmethod
    def spawn(pos: Vec3f, grounded: Bool = True) -> Self:
        var st = CharacterState.at(pos)
        st.grounded = 1 if grounded else 0
        return Self(
            ThirdPersonConfig.default(), st, LocomotionState.idle, 0.0,
            Float32(0.12) if grounded else Float32(0.0), 0.0, 0.0, 0.0,
            0, 0, False, False, 0.0,
            GameplayTriggerKind.none, INVALID_BODY, GameplayTriggerKind.none, 0, 0,
        )

    def _detect_triggers(mut self, physics: PhysicsWorld):
        self.entered_trigger = GameplayTriggerKind.none
        guard physics.storage_ptr != 0 else:
            return
        var hits = Array[UInt64, 8](fill=INVALID_BODY)
        var n = physics_overlap_sphere(
            physics, self.body.position, self.cfg.char_cfg.radius + Float32(0.15),
            hits.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin](), 8,
        )
        var flags = physics.u32_col(physics.off_flags)
        var entities = physics.u64_col(physics.off_entity)
        var found_body = INVALID_BODY
        var found_kind = GameplayTriggerKind.none
        for i in range(n):
            var h = hits[i]
            var idx = body_handle_index(h)
            if idx < 0 or idx >= physics.high_water or (flags[unsafe_offset=idx] & BODY_FLAG_TRIGGER) == 0:
                continue
            var kind = gameplay_trigger_from_u32(UInt32(entities[unsafe_offset=idx] & 0xFFFF))
            if kind != GameplayTriggerKind.none:
                found_body = h
                found_kind = kind
                break
        keep(hits)

        if found_body != INVALID_BODY:
            if found_body != self.active_trigger_body:
                self.entered_trigger = found_kind
                self.trigger_enter_count += 1
                if found_kind == GameplayTriggerKind.goal:
                    self.goal_reached = 1
            self.active_trigger = found_kind
            self.active_trigger_body = found_body
        else:
            self.active_trigger = GameplayTriggerKind.none
            self.active_trigger_body = INVALID_BODY

    def step(
        mut self, physics: PhysicsWorld, cam_forward_xz: Vec3f, cam_right_xz: Vec3f,
        inp: ThirdPersonInput, dt: Float32, ignore_body: UInt64 = INVALID_BODY,
    ):
        self.last_step_emitted_footstep = False
        self.last_step_emitted_landing = False
        self.last_landing_speed = 0.0
        self.entered_trigger = GameplayTriggerKind.none
        guard dt > Float32(0.0) else:
            return

        var was_grounded = self.body.grounded != 0
        var prev_vy = self.body.velocity.y
        self.coyote_timer = self.cfg.coyote_duration if was_grounded else max(Float32(0.0), self.coyote_timer - dt)
        self.jump_buffer_timer = (
            self.cfg.jump_buffer_duration if inp.jump_pressed else max(Float32(0.0), self.jump_buffer_timer - dt)
        )
        if self.land_timer > Float32(0.0):
            self.land_timer = max(Float32(0.0), self.land_timer - dt)

        # Horizontal wish velocity projected into camera XZ basis
        var mx = inp.move_x
        var my = inp.move_y
        var m2 = mx * mx + my * my
        if m2 > Float32(1.0):
            var inv_m = Float32(1.0) / sqrt(m2)
            mx *= inv_m
            my *= inv_m
        var wish_dir = Vec3f(cam_right_xz.x * mx + cam_forward_xz.x * my, 0.0, cam_right_xz.z * mx + cam_forward_xz.z * my)
        var target_speed = self.cfg.run_speed if inp.sprint else self.cfg.walk_speed
        var dvx = wish_dir.x * target_speed - self.body.velocity.x
        var dvz = wish_dir.z * target_speed - self.body.velocity.z
        var dv_len = sqrt(dvx * dvx + dvz * dvz)
        var max_dv = (self.cfg.accel_ground if was_grounded else self.cfg.accel_air) * dt
        if dv_len > max_dv and dv_len > Float32(1e-6):
            var scale = max_dv / dv_len
            self.body.velocity.x += dvx * scale
            self.body.velocity.z += dvz * scale
        else:
            self.body.velocity.x += dvx
            self.body.velocity.z += dvz

        if wish_dir.x * wish_dir.x + wish_dir.z * wish_dir.z > Float32(1e-4):
            self.facing_yaw = atan2(-wish_dir.x, -wish_dir.z)

        # Jump with coyote time & jump buffer
        var jumped = False
        if self.jump_buffer_timer > Float32(0.0) and self.coyote_timer > Float32(0.0):
            self.body.velocity.y = self.cfg.jump_speed; self.body.grounded = 0
            self.coyote_timer = 0.0; self.jump_buffer_timer = 0.0; self.land_timer = 0.0
            jumped = True

        # Gravity
        if self.body.grounded != 0 and not jumped:
            self.body.velocity.y = Float32(-0.5)
        else:
            self.body.velocity.y = max(self.body.velocity.y + self.cfg.gravity * dt, Float32(-30.0))

        # Kinematic collide-and-slide + auto-step
        var prev_pos = self.body.position
        var move = self.body.velocity * dt
        if self.body.grounded != 0 and not jumped:
            move.y = Float32(-1.2) * self.cfg.char_cfg.skin_width  # Reach the floor every step, or the height oscillates.
        physics_move_character(physics, self.cfg.char_cfg, self.body, move, ignore_body)
        if self.body.velocity.y > Float32(0.0):
            self.body.grounded = 0  # A short step leaves a rising jump within reach of the ground probe.

        if self.body.grounded != 0 and not jumped:
            if not was_grounded and abs(prev_vy) >= Float32(1.5):
                self.last_step_emitted_landing = True; self.last_landing_speed = abs(prev_vy)
                self.landing_count += 1; self.land_timer = self.cfg.land_hold_duration; self.step_distance_accum = 0.0
            self.body.velocity.y = 0.0

        # Footstep cadence along grounded horizontal displacement
        var dx = self.body.position.x - prev_pos.x
        var dz = self.body.position.z - prev_pos.z
        var horiz_speed = sqrt(self.body.velocity.x * self.body.velocity.x + self.body.velocity.z * self.body.velocity.z)
        if self.body.grounded != 0 and horiz_speed > Float32(0.35) and not self.last_step_emitted_landing:
            self.step_distance_accum += sqrt(dx * dx + dz * dz)
            var is_running = inp.sprint and horiz_speed > self.cfg.walk_speed * Float32(1.1)
            var stride = self.cfg.run_step_dist if is_running else self.cfg.walk_step_dist
            if self.step_distance_accum >= stride:
                self.step_distance_accum -= stride
                self.footstep_count += 1
                self.last_step_emitted_footstep = True
        elif horiz_speed <= Float32(0.2):
            self.step_distance_accum = 0.0

        # Locomotion FSM transition
        if self.body.grounded == 0:
            self.locomotion = LocomotionState.jump if self.body.velocity.y > Float32(0.15) else LocomotionState.fall
        elif self.land_timer > Float32(0.0):
            self.locomotion = LocomotionState.land
        elif horiz_speed < Float32(0.25):
            self.locomotion = LocomotionState.idle
        elif inp.sprint and horiz_speed > self.cfg.walk_speed * Float32(1.15):
            self.locomotion = LocomotionState.run
        else:
            self.locomotion = LocomotionState.walk

        self._detect_triggers(physics)


def controller_emit_audio(controller: ThirdPersonController, mut audio: MalphasAudioWorld) -> UInt32:
    """Emits modal stone footsteps/landings and metallic trigger cues into MalphasAudioWorld."""
    guard audio.arena_base != 0 else:
        return 0
    var emitted = UInt32(0)
    var foot_y = controller.body.position.y - controller.cfg.char_cfg.half_height - controller.cfg.char_cfg.radius
    var foot_pos = Vec3f(controller.body.position.x, foot_y, controller.body.position.z)
    if controller.last_step_emitted_landing:
        var vel = clamp_f32(controller.last_landing_speed * Float32(0.22), Float32(0.45), Float32(1.8))
        if audio_trigger_modal_impact(audio, AUDIO_MAT_STONE, foot_pos, vel, Float32(0.85)) >= 0:
            emitted += 1
    if controller.last_step_emitted_footstep:
        var step_vel = Float32(1.05) if controller.locomotion == LocomotionState.run else Float32(0.65)
        if audio_trigger_modal_impact(audio, AUDIO_MAT_STONE, foot_pos, step_vel, Float32(1.1)) >= 0:
            emitted += 1
    if controller.entered_trigger != GameplayTriggerKind.none:
        var pitch = Float32(1.35) if controller.entered_trigger == GameplayTriggerKind.goal else Float32(1.0)
        if audio_trigger_modal_impact(audio, AUDIO_MAT_METAL, controller.body.position, Float32(1.2), pitch) >= 0:
            emitted += 1
    return emitted


@fieldwise_init
struct GameplayStepReport(Copyable, Movable):
    """Summary of one deterministic Sanctum gameplay tick."""

    var locomotion: LocomotionState
    var entered_trigger: GameplayTriggerKind
    var active_trigger: GameplayTriggerKind
    var emitted_footstep: Bool
    var emitted_landing: Bool
    var camera_occluded: Bool
    var camera_dist: Float32
    var player_pos: Vec3f
    var audio_cues: UInt32


struct SanctumDemoArena(Copyable, Movable):
    """Deterministic Sanctum vertical-slice arena: floor, pedestal, step platform, wall & triggers."""

    var physics: PhysicsWorld
    var audio: MalphasAudioWorld
    var controller: ThirdPersonController
    var camera: ThirdPersonCameraRig
    var floor_body: UInt64
    var pedestal_body: UInt64
    var step_platform_body: UInt64
    var wall_body: UInt64
    var checkpoint_trigger_body: UInt64
    var goal_trigger_body: UInt64
    var tick_count: UInt64
    var audio_cues_emitted: UInt32
    var has_audio: UInt32

    def __init__(out self):
        self.physics = PhysicsWorld.empty(); self.audio = MalphasAudioWorld()
        self.controller = ThirdPersonController.spawn(Vec3f(0.0, Float32(0.915), 0.0), True)
        self.camera = ThirdPersonCameraRig.default()
        self.floor_body = INVALID_BODY; self.pedestal_body = INVALID_BODY
        self.step_platform_body = INVALID_BODY; self.wall_body = INVALID_BODY
        self.checkpoint_trigger_body = INVALID_BODY; self.goal_trigger_body = INVALID_BODY
        self.tick_count = 0; self.audio_cues_emitted = 0; self.has_audio = 0


def _spawn_trigger(
    mut physics: PhysicsWorld, pos: Vec3f, ext: Vec3f, kind: GameplayTriggerKind, zone_id: UInt32
) -> UInt64:
    var h = physics_spawn_body(physics, BodyDesc.static_box(pos, ext, user_entity_id=encode_trigger_entity_tag(kind, zone_id)))
    _ = physics_set_trigger(physics, h, True)
    return h


def sanctum_demo_init(
    mut arena: SanctumDemoArena, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, enable_audio: Bool = True
) -> Int32:
    """Constructs the deterministic Sanctum vertical-slice physics, audio & gameplay world."""
    sanctum_demo_destroy(arena, free_fn)
    guard physics_world_init(arena.physics, alloc_fn, 64) == 0 else:
        return -1

    arena.floor_body = physics_spawn_body(arena.physics, BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0), 0.1, 0.75))
    arena.step_platform_body = physics_spawn_body(arena.physics, BodyDesc.static_box(Vec3f(0.0, Float32(0.12), Float32(-8.1)), Vec3f(Float32(2.6), Float32(0.12), Float32(4.9))))
    arena.wall_body = physics_spawn_body(arena.physics, BodyDesc.static_box(Vec3f(Float32(1.85), Float32(2.0), Float32(-7.2)), Vec3f(Float32(0.30), Float32(2.0), Float32(3.2))))
    arena.pedestal_body = physics_spawn_body(arena.physics, BodyDesc.static_box(Vec3f(0.0, Float32(0.75), Float32(-11.5)), Vec3f(Float32(1.1), Float32(0.75), Float32(1.1))))
    arena.checkpoint_trigger_body = _spawn_trigger(arena.physics, Vec3f(0.0, Float32(1.1), Float32(-4.2)), Vec3f(Float32(1.8), Float32(1.1), Float32(0.5)), GameplayTriggerKind.checkpoint, 1)
    arena.goal_trigger_body = _spawn_trigger(arena.physics, Vec3f(0.0, Float32(1.2), Float32(-9.0)), Vec3f(Float32(2.2), Float32(1.4), Float32(1.2)), GameplayTriggerKind.goal, 2)

    if enable_audio:
        if audio_world_init(arena.audio, alloc_fn, free_fn) != 0:
            physics_world_destroy(arena.physics, free_fn)
            return -2
        arena.has_audio = 1

    arena.controller = ThirdPersonController.spawn(Vec3f(0.0, Float32(0.915), 0.0), True)
    arena.camera = ThirdPersonCameraRig.default()
    arena.camera.update(arena.physics, arena.controller.body.position, Float32(0.0))
    arena.tick_count = 0; arena.audio_cues_emitted = 0
    return 0


def sanctum_demo_destroy(mut arena: SanctumDemoArena, free_fn: FreePagesFn):
    """Releases all PAL allocations held by SanctumDemoArena."""
    if arena.has_audio != 0:
        audio_world_destroy(arena.audio, free_fn)
    physics_world_destroy(arena.physics, free_fn)
    arena = SanctumDemoArena()


def sanctum_demo_step(mut arena: SanctumDemoArena, inp: ThirdPersonInput, dt: Float32) -> GameplayStepReport:
    """Advances the Sanctum vertical-slice arena by one deterministic fixed tick."""
    arena.camera.add_orbit_input(inp.orbit_yaw, inp.orbit_pitch)
    arena.controller.step(arena.physics, arena.camera.forward_xz(), arena.camera.right_xz(), inp, dt)
    arena.camera.update(arena.physics, arena.controller.body.position, dt)
    var cues = controller_emit_audio(arena.controller, arena.audio) if arena.has_audio != 0 else UInt32(0)
    arena.audio_cues_emitted += cues
    if dt > Float32(0.0):
        arena.tick_count += 1
    return GameplayStepReport(
        arena.controller.locomotion.copy(), arena.controller.entered_trigger.copy(),
        arena.controller.active_trigger.copy(), arena.controller.last_step_emitted_footstep,
        arena.controller.last_step_emitted_landing, arena.camera.occluded != 0,
        arena.camera.current_dist, arena.controller.body.position, cues,
    )


def _fnv_mix_u32(h: UInt64, v: UInt32) -> UInt64:
    return (h ^ UInt64(v)) * UInt64(1099511628211)


def _fnv_mix_f32(h: UInt64, v: Float32) -> UInt64:
    var x = Float32(0.0) if v == Float32(0.0) else v
    return _fnv_mix_u32(h, Pointer(to=x).unsafe_bitcast[UInt32]()[])


def _fnv_mix_vec3(h: UInt64, v: Vec3f) -> UInt64:
    return _fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(h, v.x), v.y), v.z)


def sanctum_demo_state_hash(arena: SanctumDemoArena) -> UInt64:
    """Exact bit-level FNV-1a digest of controller, camera, triggers & audio cue counters."""
    var h = UInt64(14695981039346656037)
    h = _fnv_mix_vec3(_fnv_mix_vec3(h, arena.controller.body.position), arena.controller.body.velocity)
    h = _fnv_mix_u32(_fnv_mix_f32(h, arena.controller.facing_yaw), arena.controller.body.grounded)
    h = _fnv_mix_u32(_fnv_mix_u32(h, locomotion_state_to_u32(arena.controller.locomotion)), arena.controller.footstep_count)
    h = _fnv_mix_u32(_fnv_mix_u32(h, arena.controller.landing_count), arena.controller.trigger_enter_count)
    h = _fnv_mix_u32(_fnv_mix_u32(h, arena.controller.goal_reached), gameplay_trigger_to_u32(arena.controller.active_trigger))
    h = _fnv_mix_f32(_fnv_mix_f32(_fnv_mix_f32(h, arena.camera.yaw), arena.camera.pitch), arena.camera.current_dist)
    h = _fnv_mix_u32(_fnv_mix_vec3(h, arena.camera.camera_pos), arena.camera.occluded)
    return _fnv_mix_u32(_fnv_mix_u32(h, arena.audio_cues_emitted), UInt32(arena.tick_count & 0xFFFFFFFF))
