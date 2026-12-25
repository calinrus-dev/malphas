"""The player: WASD, sprint and jump drive a capsule through the physics world, and the camera follows it."""

from std.math import ceil, sqrt
from std.sys import size_of
from ecs.archetype import INVALID_ENTITY
from ecs.world import EcsWorld, ecs_get_pos_checked, ecs_register_resource, ecs_set_local_pos
from input import InputActionMap
from math.vec import Vec3f
from physics import PhysicsWorld
from scene.gpu_slots import scene_resource
from scene.scene_refs import ROLE_MOVE, ecs_resolve_role
from sim_runtime import (
    LocomotionState, ThirdPersonCameraRig, ThirdPersonController, ThirdPersonInput, sim_physics,
    third_person_input_from_map,
)

comptime PLAYER_RESOURCE_HASH: UInt64 = 0x534C494345504C59  # "SLICEPLY"
comptime KEY_JUMP: UInt32 = 74  # J. The Player and Workbench pause on Space.
comptime STEP: Float32 = 1.0 / 60.0
comptime MAX_FRAME_TIME: Float32 = 0.25  # As in the physics step: a slower frame slows the game down.


struct SlicePlayer(Copyable, Movable):
    """What the player keeps between frames. It is a resource of the world, so a restart clears it."""

    var controller: ThirdPersonController
    var camera: ThirdPersonCameraRig
    var jump_held: Bool
    var blocked: Bool

    def __init__(out self, position: Vec3f):
        self.controller = ThirdPersonController.spawn(position, grounded=False)
        self.camera = ThirdPersonCameraRig.default()
        self.jump_held = False
        self.blocked = False

    def step(mut self, physics: PhysicsWorld, inp: ThirdPersonInput, dt: Float32):
        """Advances one step and prints a line when the player lands a footstep, changes gait or meets a wall."""
        var before = self.controller.body.position
        var gait = self.controller.locomotion.copy()
        self.controller.step(physics, self.camera.forward_xz(), self.camera.right_xz(), inp, dt)
        self.camera.add_orbit_input(inp.orbit_yaw, inp.orbit_pitch)
        self.camera.update(physics, self.controller.body.position, dt)

        ref body = self.controller.body
        var dx = body.position.x - before.x
        var dz = body.position.z - before.z
        var speed = sqrt(body.velocity.x * body.velocity.x + body.velocity.z * body.velocity.z)
        var was_blocked = self.blocked
        self.blocked = speed > 0.5 and sqrt(dx * dx + dz * dz) < 0.25 * speed * dt
        if self.controller.last_step_emitted_footstep or self.blocked != was_blocked or gait != self.controller.locomotion:
            print(
                "PLAYER", _gait_name(self.controller.locomotion), body.position.x, body.position.y, body.position.z,
                body.grounded, Int(self.blocked), self.camera.pivot.x, flush=True,
            )


def _gait_name(gait: LocomotionState) -> StaticString:
    match gait:
        case LocomotionState.idle: return "idle"
        case LocomotionState.walk: return "walk"
        case LocomotionState.run: return "run"
        case LocomotionState.jump: return "jump"
        case LocomotionState.fall: return "fall"
        case LocomotionState.land: return "land"


def tick_character(mut world: EcsWorld, keys: InputActionMap, dt: Float32):
    var avatar = ecs_resolve_role(world, ROLE_MOVE)
    var physics = sim_physics(world)
    guard avatar != INVALID_ENTITY and physics else:
        return
    if not scene_resource[SlicePlayer](world, PLAYER_RESOURCE_HASH):
        var x: Float32 = 0
        var y: Float32 = 0
        var z: Float32 = 0
        _ = ecs_get_pos_checked(world, avatar, x, y, z)
        _ = ecs_register_resource(world, PLAYER_RESOURCE_HASH, size_of[SlicePlayer]())
        scene_resource[SlicePlayer](world, PLAYER_RESOURCE_HASH).value()[] = SlicePlayer(Vec3f(x, y, z))

    var player = scene_resource[SlicePlayer](world, PLAYER_RESOURCE_HASH).value()[].copy()
    var inp = third_person_input_from_map(keys)
    var jump = keys.is_key_down(KEY_JUMP)
    inp.jump_pressed = jump and not player.jump_held
    player.jump_held = jump
    var elapsed = min(dt, MAX_FRAME_TIME)
    var steps = Int(ceil(elapsed / STEP))
    for _ in range(steps):
        player.step(physics.value()[], inp, elapsed / Float32(steps))
        inp.jump_pressed = False
        inp.orbit_yaw = 0
        inp.orbit_pitch = 0

    var at = player.controller.body.position
    ecs_set_local_pos(world, avatar, at.x, at.y, at.z)
    player.camera.sync_to_ecs_camera(world)
    scene_resource[SlicePlayer](world, PLAYER_RESOURCE_HASH).value()[] = player^
