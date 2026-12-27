"""The player: WASD, sprint and jump drive a capsule through the physics world, and the camera follows it on a spring arm."""

from std.math import ceil, cos, sin, sqrt
from std.sys import size_of
from abi.host import RESOURCE_HOST_SWARM_HASH
from ecs.archetype import INVALID_ENTITY
from ecs import World
from ecs.world import ecs_get_pos_checked, ecs_register_resource, ecs_set_local_pos
from foley import FoleyKind
from gameplay import SpringArmCamera
from input import InputActionMap
from math.vec import Vec3f
from physics import PhysicsWorld
from scene.gpu_slots import scene_resource
from scene.scene_refs import ROLE_MOVE, ecs_resolve_role
from scene.scene_state import scene_capture_pointer, scene_set_camera
from sim_runtime import (
    GAMEPLAY_ACTION_JUMP, CueQueue, LocomotionState, ThirdPersonController, ThirdPersonInput, sim_cues, sim_physics,
    third_person_input_from_map,
)

from .arena import SliceArena
from .drone import tick_drone
from .effects import CHECKPOINT, FOOTSTEP, LANDING, TAKEOFF, emit_burst, emit_foley
from .readout import Readout, draw_readout
from .sound import SliceSound

comptime PLAYER_RESOURCE_HASH: UInt64 = 0x534C494345504C59  # "SLICEPLY"
comptime STEP: Float32 = 1.0 / 60.0
comptime MAX_FRAME_TIME: Float32 = 0.25  # As in the physics step: a slower frame slows the game down.
comptime ROOM_HALF: Float32 = 5.5  # Outside the walls. The ground goes on there, so the player returns to the checkpoint.
comptime LANDING_TRAUMA: Float32 = 0.1  # Per m/s of the impact.
comptime BUMP_TRAUMA: Float32 = 0.35
comptime LOUDEST_IMPACT: Float32 = 7.0  # Speed in m/s that sounds at full intensity.
comptime SPRINT_TIME: Float32 = 2.5  # Seconds from full stamina to none.
comptime RECOVERY_TIME: Float32 = 4.0
comptime SECOND_WIND: Float32 = 0.3  # Stamina that a winded player needs to run again.
comptime HIDDEN_Y: Float32 = -10.0  # Where the avatar waits while the camera is inside it, as in a corner.
comptime REPORT_ARM: Float32 = 0.15  # Print a line whenever the camera arm changes by this much.


struct SlicePlayer(Copyable, Movable):
    """What the player keeps between frames. It is a resource of the world, so a restart clears it."""

    var controller: ThirdPersonController
    var camera: SpringArmCamera
    var arena: SliceArena
    var sound: SliceSound
    var jump_held: Bool
    var blocked: Bool
    var reported_arm: Float32
    var stamina: Float32
    var winded: Bool
    var respawned: Bool
    var seconds: Float32
    var steps: UInt32  # They vary the pitch of the sounds.

    def __init__(out self, world: World, position: Vec3f):
        self.controller = ThirdPersonController.spawn(position, grounded=False)
        self.camera = SpringArmCamera(position)
        self.arena = SliceArena(world, position)
        self.sound = SliceSound()
        self.jump_held = False
        self.blocked = False
        self.reported_arm = self.camera.arm_length
        self.stamina = 1.0
        self.winded = False
        self.respawned = False
        self.seconds = 0.0
        self.steps = 0

    def step(
        mut self, physics: PhysicsWorld, inp: ThirdPersonInput, dt: Float32, swarm: UInt64, mut cues: CueQueue
    ):
        """Advances one step, with its bursts, sounds and camera shake. Prints a line when something happens to the player."""
        self.steps += 1
        var before = self.controller.body.position
        var gait = self.controller.locomotion.copy()
        self.camera.orbit(inp.orbit_yaw, inp.orbit_pitch)
        var s = sin(self.camera.yaw)
        var c = cos(self.camera.yaw)
        self.controller.step(physics, Vec3f(-s, 0.0, -c), Vec3f(c, 0.0, -s), inp, dt)
        var left_room = max(abs(self.controller.body.position.x), abs(self.controller.body.position.z)) > ROOM_HALF
        if left_room:
            var pose = self.arena.checkpoints.respawn()
            self.controller = ThirdPersonController.spawn(pose.position, grounded=False)
            self.camera.yaw = pose.yaw
            self.camera.snap_to(pose.position)
            emit_burst(swarm, CHECKPOINT, pose.position, 0.0)
            self.respawned = True

        ref body = self.controller.body
        ref shape = self.controller.cfg.char_cfg
        var feet = body.position - Vec3f(0.0, shape.radius + shape.half_height, 0.0)
        var dx = body.position.x - before.x
        var dz = body.position.z - before.z
        var speed = sqrt(body.velocity.x * body.velocity.x + body.velocity.z * body.velocity.z)
        var was_blocked = self.blocked
        self.blocked = speed > 0.5 and sqrt(dx * dx + dz * dz) < 0.25 * speed * dt
        if self.blocked and not was_blocked:
            self.camera.add_trauma(BUMP_TRAUMA)
            emit_foley(cues, FoleyKind.wall_thud, body.position, speed / LOUDEST_IMPACT, self.steps)
        var changed_gait = gait != self.controller.locomotion
        if self.controller.last_step_emitted_footstep:
            emit_burst(swarm, FOOTSTEP, feet, feet.y)
            emit_foley(cues, FoleyKind.footstep, feet, speed / LOUDEST_IMPACT, self.steps)
        elif self.controller.last_step_emitted_landing:
            self.camera.add_trauma(LANDING_TRAUMA * self.controller.last_landing_speed)
            emit_burst(swarm, LANDING, feet, feet.y)
            emit_foley(cues, FoleyKind.land, feet, self.controller.last_landing_speed / LOUDEST_IMPACT, self.steps)
        elif changed_gait and self.controller.locomotion == LocomotionState.jump:
            emit_burst(swarm, TAKEOFF, feet, feet.y)
            emit_foley(cues, FoleyKind.jump, feet, 0.6, self.steps)
        var touched = self.arena.touch(body.position, shape.radius, swarm, cues)

        var shaking = self.camera.trauma > 0.0
        self.camera.update(physics, body.position, dt)
        var settled = shaking and self.camera.trauma == 0.0
        var arm_moved = abs(self.camera.arm_length - self.reported_arm) >= REPORT_ARM
        if (
            self.controller.last_step_emitted_footstep or changed_gait or self.blocked != was_blocked
            or left_room or touched or settled or arm_moved
        ):
            self.reported_arm = self.camera.arm_length
            print(
                "PLAYER", _gait_name(self.controller.locomotion), body.position.x, body.position.y, body.position.z,
                body.grounded, Int(self.blocked), self.camera.eye.x, self.camera.eye.y, self.camera.eye.z,
                self.camera.yaw, self.camera.arm_length, self.camera.trauma, self.camera.view_yaw - self.camera.yaw,
                self.arena.beacons.score, Int(Bool(self.arena.checkpoints.active)), flush=True,
            )


def _gait_name(gait: LocomotionState) -> StaticString:
    match gait:
        case LocomotionState.idle: return "idle"
        case LocomotionState.walk: return "walk"
        case LocomotionState.run: return "run"
        case LocomotionState.jump: return "jump"
        case LocomotionState.fall: return "fall"
        case LocomotionState.land: return "land"


def tick_character(mut world: World, keys: InputActionMap, dt: Float32):
    var physics = sim_physics(world)
    guard physics and sim_cues(world) else:
        return
    var avatar = ecs_resolve_role(world, ROLE_MOVE)
    guard avatar != INVALID_ENTITY else:
        return
    if not scene_resource[SlicePlayer](world, PLAYER_RESOURCE_HASH):
        var x: Float32 = 0
        var y: Float32 = 0
        var z: Float32 = 0
        _ = ecs_get_pos_checked(world.raw(), avatar, x, y, z)
        _ = ecs_register_resource(world.raw_mut(), PLAYER_RESOURCE_HASH, size_of[SlicePlayer]())
        scene_resource[SlicePlayer](world, PLAYER_RESOURCE_HASH).value()[] = SlicePlayer(world, Vec3f(x, y, z))
        scene_capture_pointer(world, True)

    var player = scene_resource[SlicePlayer](world, PLAYER_RESOURCE_HASH).value()[].copy()
    var inp = third_person_input_from_map(keys)
    inp.jump_pressed = inp.jump_pressed and not player.jump_held  # X11 repeats a held key as a release and a press.
    player.jump_held = keys.action_down(GAMEPLAY_ACTION_JUMP)
    var table = scene_resource[UInt64](world, RESOURCE_HOST_SWARM_HASH)
    var swarm = table.value()[] if table else UInt64(0)
    var elapsed = min(dt, MAX_FRAME_TIME)
    var steps = Int(ceil(elapsed / STEP))
    inp.sprint = inp.sprint and not player.winded
    var running = inp.sprint and (inp.move_x != 0.0 or inp.move_y != 0.0)
    var change = -elapsed / SPRINT_TIME if running else elapsed / RECOVERY_TIME
    player.stamina = min(max(player.stamina + change, 0.0), 1.0)
    player.winded = player.stamina == 0.0 or (player.winded and player.stamina < SECOND_WIND)
    player.seconds += elapsed
    player.respawned = False
    for _ in range(steps):
        player.step(physics.value()[], inp, elapsed / Float32(steps), swarm, sim_cues(world).value()[])
        inp.jump_pressed = False
        inp.orbit_yaw = 0
        inp.orbit_pitch = 0

    var at = player.controller.body.position
    var eye = player.camera.eye - at
    # The avatar is an ellipsoid 0.7 m wide and 1.8 m high. The margin covers the near plane.
    var inside = (eye.x * eye.x + eye.z * eye.z) / (0.35 * 0.35) + eye.y * eye.y / (0.9 * 0.9) < 1.3
    ecs_set_local_pos(world.raw_mut(), avatar, at.x, HIDDEN_Y if inside else at.y, at.z)
    var flashes = player.arena.show(world, player.respawned, elapsed)
    var chased = tick_drone(world, physics.value()[], at, elapsed)
    player.sound.tick(world, keys, chased)
    draw_readout(world, Readout(
        player.arena.beacons.collected_count(), player.arena.beacons.total_count(), player.stamina,
        Bool(player.arena.checkpoints.active), flashes[0], flashes[1], player.seconds,
    ))
    var focus, distance = player.camera.orbit_view()
    scene_set_camera(world, player.camera.view_yaw, player.camera.view_pitch, distance, focus.x, focus.y, focus.z)
    scene_resource[SlicePlayer](world, PLAYER_RESOURCE_HASH).value()[] = player^
