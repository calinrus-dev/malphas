"""Freestanding third-person gameplay module: character controller, trigger zones and their audio cues."""

from std.benchmark import keep
from std.math import atan2, sqrt
from audio import AUDIO_MAT_METAL, AUDIO_MAT_STONE, MalphasAudioWorld, audio_trigger_modal_impact
from input import (
    INPUT_KEY_SPACE, INPUT_MOD_SHIFT, INPUT_PAD_AXIS_LX, INPUT_PAD_AXIS_LY, INPUT_PAD_BTN_A,
    INPUT_PAD_BTN_DOWN, INPUT_PAD_BTN_LEFT, INPUT_PAD_BTN_RIGHT, INPUT_PAD_BTN_UP, InputActionMap,
)
from math.vec import Vec3f, clamp_f32
from physics import (
    BODY_FLAG_TRIGGER, INVALID_BODY, CharacterConfig, CharacterState, PhysicsWorld,
    body_handle_index, physics_move_character, physics_overlap_sphere,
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
    """Builds the input map of every project, in Workbench Play and in the Player.

    Axes 0 and 1 move with WASD, the left stick or the D-pad. Space, J or gamepad A jumps, and Shift or Q sprints.
    """
    var m = InputActionMap.empty()
    _ = m.bind_key_axis(0, UInt32(ord("D")), UInt32(ord("A")))
    _ = m.bind_key_axis(1, UInt32(ord("W")), UInt32(ord("S")))
    _ = m.bind_gamepad_axis(0, INPUT_PAD_AXIS_LX)
    _ = m.bind_gamepad_axis(1, INPUT_PAD_AXIS_LY, -1.0)
    _ = m.bind_gamepad_button_axis(0, INPUT_PAD_BTN_RIGHT, INPUT_PAD_BTN_LEFT)
    _ = m.bind_gamepad_button_axis(1, INPUT_PAD_BTN_UP, INPUT_PAD_BTN_DOWN)
    _ = m.bind_key_action(GAMEPLAY_ACTION_JUMP, INPUT_KEY_SPACE)
    _ = m.bind_key_action(GAMEPLAY_ACTION_JUMP, UInt32(ord("J")))
    _ = m.bind_gamepad_action(GAMEPLAY_ACTION_JUMP, INPUT_PAD_BTN_A)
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
