"""Freestanding third-person gameplay module: input map and character controller."""

from std.math import atan2, sqrt
from input import (
    INPUT_KEY_DOWN, INPUT_KEY_ENTER, INPUT_KEY_LEFT, INPUT_KEY_RIGHT, INPUT_KEY_SPACE, INPUT_KEY_TAB, INPUT_KEY_UP,
    INPUT_MOD_SHIFT, INPUT_MOUSE_LEFT, INPUT_PAD_AXIS_LX, INPUT_PAD_AXIS_LY, INPUT_PAD_BTN_A,
    INPUT_PAD_BTN_DOWN, INPUT_PAD_BTN_LEFT, INPUT_PAD_BTN_RIGHT, INPUT_PAD_BTN_UP, InputActionMap,
)
from math.vec import Vec3f
from physics import ALL_LAYERS, INVALID_BODY, CharacterConfig, CharacterState, PhysicsWorld, physics_move_character

comptime GAMEPLAY_ACTION_JUMP: Int = 0
comptime GAMEPLAY_ACTION_SPRINT: Int = 1
comptime HUD_ACTION_ACCEPT: Int = 28
comptime HUD_ACTION_NEXT: Int = 29
comptime HUD_ACTION_PREVIOUS: Int = 30
comptime HUD_ACTION_PRESS: Int = 31
comptime HUD_AXIS_STICK: Int = 15


enum LocomotionState(Copyable, Movable, Equatable):
    """Third-person character locomotion state for animation & audio cues."""

    case idle
    case walk
    case run
    case jump
    case fall
    case land


def make_third_person_input_map() -> InputActionMap:
    """Builds the input map of every project, in Workbench Play and in the Player.

    Axes 0 and 1 move with WASD, the left stick or the D-pad. Space, J or gamepad A jumps, and Shift or Q sprints.
    The `HUD_*` actions and axis move through the buttons of `HudOverlay.choose`.
    """
    var m = InputActionMap.empty()
    # First and without consuming: the jump takes gamepad A from the bindings after it.
    _ = m.bind_key_action(HUD_ACTION_ACCEPT, INPUT_KEY_ENTER, consume=False)
    _ = m.bind_gamepad_action(HUD_ACTION_ACCEPT, INPUT_PAD_BTN_A, consume=False)
    _ = m.bind_key_action(HUD_ACTION_NEXT, INPUT_KEY_TAB, forbid_mods=INPUT_MOD_SHIFT, consume=False)
    _ = m.bind_key_action(HUD_ACTION_PREVIOUS, INPUT_KEY_TAB, req_mods=INPUT_MOD_SHIFT, consume=False)
    _ = m.bind_key_action(HUD_ACTION_NEXT, INPUT_KEY_DOWN, consume=False)
    _ = m.bind_key_action(HUD_ACTION_NEXT, INPUT_KEY_RIGHT, consume=False)
    _ = m.bind_key_action(HUD_ACTION_PREVIOUS, INPUT_KEY_UP, consume=False)
    _ = m.bind_key_action(HUD_ACTION_PREVIOUS, INPUT_KEY_LEFT, consume=False)
    _ = m.bind_gamepad_action(HUD_ACTION_NEXT, INPUT_PAD_BTN_DOWN, consume=False)
    _ = m.bind_gamepad_action(HUD_ACTION_NEXT, INPUT_PAD_BTN_RIGHT, consume=False)
    _ = m.bind_gamepad_action(HUD_ACTION_PREVIOUS, INPUT_PAD_BTN_UP, consume=False)
    _ = m.bind_gamepad_action(HUD_ACTION_PREVIOUS, INPUT_PAD_BTN_LEFT, consume=False)
    _ = m.bind_mouse_action(HUD_ACTION_PRESS, INPUT_MOUSE_LEFT, consume=False)
    _ = m.bind_gamepad_axis(HUD_AXIS_STICK, INPUT_PAD_AXIS_LY, deadzone=0.3)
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
    """Kinematic third-person controller with coyote jump, buffered jump and locomotion FSM."""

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

    @staticmethod
    def spawn(pos: Vec3f, grounded: Bool = True) -> Self:
        var st = CharacterState.at(pos)
        st.grounded = 1 if grounded else 0
        return Self(
            ThirdPersonConfig.default(), st, LocomotionState.idle, 0.0,
            Float32(0.12) if grounded else Float32(0.0), 0.0, 0.0, 0.0,
            0, 0, False, False, 0.0,
        )

    def step(
        mut self, physics: PhysicsWorld, cam_forward_xz: Vec3f, cam_right_xz: Vec3f,
        inp: ThirdPersonInput, dt: Float32, ignore_body: UInt64 = INVALID_BODY, mask: UInt32 = ALL_LAYERS,
    ):
        """Moves through the bodies that are in no layer of `mask`."""
        self.last_step_emitted_footstep = False
        self.last_step_emitted_landing = False
        self.last_landing_speed = 0.0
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
        physics_move_character(physics, self.cfg.char_cfg, self.body, move, ignore_body, mask)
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
