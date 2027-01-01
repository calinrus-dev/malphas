"""Respawn at full trauma, beacon entity slot reuse, the behavior of the drone and the sounds of samples/playable_slice."""

from std.ffi import external_call
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from audio import AUDIO_MAT_METAL
from ecs import World
from ecs.archetype import INVALID_ENTITY, entity_index
from ecs.slab import COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_WORLD
from ecs.world import ecs_get_pos_checked, ecs_is_alive, ecs_spawn_archetype
from foley import FoleyKind
from gameplay import SpringArmCamera
from math import Vec3f
from physics import (
    BodyDesc, PhysicsWorld, physics_overlap_sphere, physics_spawn_body, physics_world_destroy, physics_world_init,
)
from renderer.planner import build_orbit_camera_gpu
from scene.scene_refs import ecs_bind_role, ecs_role_hash_bytes
from scene.scene_runtime import scene_world_init
from scene.scene_state import scene_set_root
from sim_runtime import ThirdPersonController, ThirdPersonInput, sim_bind_cue_resource, sim_cues, sim_world_destroy
from systems.arena import PAD, ROLES
from systems.character import SlicePlayer
from systems.drone import CHASE, DroneMode, SliceGuard

comptime DT: Float32 = 1.0 / 60.0


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(max(align, UInt32(64))), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def _walls(boxes: List[Tuple[Vec3f, Vec3f]]) raises -> PhysicsWorld:
    var world = PhysicsWorld.empty()
    assert_equal(physics_world_init(world, _alloc, 64), Int32(0))
    for box in boxes:
        _ = physics_spawn_body(world, BodyDesc.static_box(box[0], box[1]))
    return world^


def _check_eye(world: PhysicsWorld, cam: SpringArmCamera) raises:
    var hit = Array[UInt64, 1](fill=0)
    var out = hit.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]()
    assert_equal(physics_overlap_sphere(world, cam.eye, 0.2, out, 1), 0)
    var focus, distance = cam.orbit_view()
    var gpu = build_orbit_camera_gpu(1.0, cam.view_yaw, cam.view_pitch, distance, focus.x, focus.y, focus.z)
    assert_true(Vec3f(gpu.cam_local_x, gpu.cam_local_y, gpu.cam_local_z).distance(cam.eye) < 1e-4)


def _entity(mut world: World, x: Float32) -> UInt64:
    var mask = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY | COMP_RENDER
    return ecs_spawn_archetype(world.raw_mut(), _alloc, _free, mask, 0, 1, x, 0.0, 0.0, mesh_asset_id=0)


def test_respawn_at_full_trauma_and_beacon_entity_reuse() raises:
    var world = World.empty()
    assert_equal(scene_world_init(world, _alloc, 1, 1024, _free), Int32(0))
    var root = ecs_spawn_archetype(world.raw_mut(), _alloc, _free, COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY, 0, INVALID_ENTITY, 0, 0, 0)
    scene_set_root(world, root)
    var placed = List[UInt64]()
    for i in range(PAD + 1):
        var role = materialize[ROLES]()[i]
        placed.append(_entity(world, Float32(3 * (PAD - i))))
        assert_true(ecs_bind_role(world, _alloc, _free, ecs_role_hash_bytes(role.unsafe_ptr(), role.byte_length()), placed[i]))
    var player = SlicePlayer(world, Vec3f(-3.0, 0.9, 0.0))
    sim_bind_cue_resource(world)
    assert_true(player.arena.touch(Vec3f(0.0, 0.9, 0.0), 0.35, world))
    assert_equal(sim_cues(world).value()[].count, 1)
    assert_equal(sim_cues(world).value()[].cues[0].material, AUDIO_MAT_METAL)  # The pad.

    var room = _walls([(Vec3f(0.0, -0.5, 0.0), Vec3f(9.0, 0.5, 9.0)), (Vec3f(0.0, 2.0, 1.6), Vec3f(9.0, 2.0, 0.1))])
    player.controller = ThirdPersonController.spawn(Vec3f(6.0, 0.9, 0.0))
    player.camera.add_trauma(1.0)
    for tick in range(60):
        player.step(room, ThirdPersonInput.idle(), DT, world, False)
        _check_eye(room, player.camera)
        assert_true(abs(player.controller.body.position.x) < 0.01 and player.camera.eye.distance(Vec3f(0.0, 1.4, 0.0)) < 2.0)
        assert_true(tick > 0 or player.camera.trauma > 0.9)
    assert_equal(player.camera.trauma, 0.0)

    sim_bind_cue_resource(world)
    assert_true(player.arena.touch(Vec3f(9.0, 0.0, 0.0), 0.35, world))
    assert_equal(sim_cues(world).value()[].count, 1)
    var cue = sim_cues(world).value()[].cues[0]
    assert_true(cue.material < 0 and cue.kind == FoleyKind.pickup_chime)
    assert_equal(cue.x, 9.0)
    _ = player.arena.show(world, False, DT)
    assert_true(ecs_is_alive(world.raw(), placed[0]))  # It shrinks before it goes.
    for _ in range(30):
        _ = player.arena.show(world, False, DT)
    assert_false(ecs_is_alive(world.raw(), placed[0]))
    var reused = _entity(world, 20.0)
    assert_equal(entity_index(reused), entity_index(placed[0]))
    _ = player.arena.show(world, False, DT)
    var at = Vec3f(0.0, 1.0, 0.0)
    assert_true(ecs_get_pos_checked(world.raw(), reused, at.x, at.y, at.z))
    assert_equal(at.distance(Vec3f(20.0, 0.0, 0.0)), 0.0)
    assert_true(ecs_is_alive(world.raw(), placed[1]))
    assert_equal(player.arena.beacons.score, 1)
    physics_world_destroy(room, _free)
    sim_world_destroy(world, _free)


def _sounds(
    mut player: SlicePlayer, room: PhysicsWorld, mut world: World, inp: ThirdPersonInput, steps: Int
) -> List[FoleyKind]:
    """What the player makes heard in `steps` steps, with a jump at the first one if `inp` asks for it."""
    var heard = List[FoleyKind]()
    var now = inp
    for _ in range(steps):
        sim_bind_cue_resource(world)
        player.step(room, now, DT, world, False)
        for i in range(sim_cues(world).value()[].count):
            heard.append(sim_cues(world).value()[].cues[i].kind)
        now.jump_pressed = False
    return heard^


def test_jump_landing_wall_and_steps_sound() raises:
    var world = World.empty()
    assert_equal(scene_world_init(world, _alloc, 1, 64, _free), Int32(0))
    var room = _walls([(Vec3f(0.0, -0.5, 0.0), Vec3f(9.0, 0.5, 9.0)), (Vec3f(4.0, 2.0, 0.0), Vec3f(0.1, 2.0, 9.0))])
    var player = SlicePlayer(world, Vec3f(0.0, 0.915, 0.0))
    _ = _sounds(player, room, world, ThirdPersonInput.idle(), 30)
    var jump = ThirdPersonInput.idle()
    jump.jump_pressed = True
    var heard = _sounds(player, room, world, jump, 90)
    assert_equal(len(heard), 2)
    assert_true(heard[0] == FoleyKind.jump and heard[1] == FoleyKind.land)
    var right = ThirdPersonInput.idle()
    right.move_x = 1.0
    heard = _sounds(player, room, world, right, 120)
    assert_true(heard[0] == FoleyKind.footstep)
    var thuds = 0
    for kind in heard:
        thuds += Int(kind == FoleyKind.wall_thud)
    assert_equal(thuds, 1)  # Pushing on makes no more noise.
    physics_world_destroy(room, _free)
    world^.destroy()


def _sentry(position: Vec3f) raises -> SliceGuard:
    try:
        return SliceGuard(position)
    except:
        raise Error("malformed tree")


def test_drone_tree_patrols_chases_evades_and_halts() raises:
    var room = _walls([(Vec3f(0.0, -0.5, 0.0), Vec3f(9.0, 0.5, 9.0))])
    var sentry = _sentry(Vec3f(0.0, 0.0, -3.0))
    var far = Vec3f(0.0, 0.0, 4.0)
    sentry.tick(room, far, DT)
    assert_true(sentry.drone.mode == DroneMode.patrol and sentry.drone.path_count > 0)
    assert_false(sentry.drone.alarmed)
    # In sight, too close, still within the safe distance of a flight, and gone. Each call lets the drone think again.
    var gaps: List[Float32] = [2.0, 0.8, 2.6]
    var modes: List[DroneMode] = [DroneMode.chase, DroneMode.evade, DroneMode.evade]
    for i in range(len(gaps)):
        sentry.drone.alarmed = False
        sentry.drone.think_in = 0.0
        sentry.tick(room, sentry.drone.position + Vec3f(0.0, 0.0, gaps[i]), DT)
        assert_true(sentry.drone.mode == modes[i])
        assert_equal(sentry.drone.alarmed, i == 0)  # Only a patrol that stops raises the alarm.
    sentry.drone.think_in = 0.0
    sentry.tick(room, far, DT)
    assert_true(sentry.drone.mode == DroneMode.patrol)
    sentry.drone.halted(0, CHASE)
    assert_equal(sentry.drone.path_count, 0)
    assert_false(sentry.drone.alarmed)
    physics_world_destroy(room, _free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
