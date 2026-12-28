"""Run the third-person template through the per-frame steps of the Player, into a wall and into two loose boxes."""

from std.benchmark import keep
from std.ffi import OwnedDLHandle, external_call
from std.memory import OpaquePointer
from std.sys import argv
from std.testing import assert_equal, assert_true

from abi.host import HostIoTable
from audio import MalphasAudioWorld
from ecs import World
from ecs.archetype import entity_index
from ecs.slab import (
    COL_VEL_Z, COMP_HIERARCHY, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD, slab_col_f32,
)
from ecs.world import ecs_despawn, ecs_get_telemetry, ecs_spawn_archetype
from input import INPUT_EVENT_KEY, INPUT_EVENT_KEY_UP, INPUT_MOD_SHIFT, InputActionMap
from physics import PhysicsWorld, physics_world_destroy
from scene.scene_runtime import scene_step_simulation
from scene.scene_state import scene_root, scene_state_get
from sim_runtime import (
    LogText, make_third_person_input_map, sim_bind_physics_resource, sim_build_physics, sim_load_mscene,
    sim_mark_synced_positions, sim_step_physics_with_audio, sim_tick_project_systems,
)
from vfs.scene_fmt import MsceneCamera

comptime DT: Float32 = 1.0 / 60.0
comptime AVATAR: UInt64 = 3  # The sphere of main.mscene
comptime RADIUS: Float32 = 0.65
comptime WALL_X: Float32 = 3.5  # Near face, 1.5 m from the sphere. Without a wall, 120 ticks take it past x = 8.
comptime SCRATCH_BYTES: UInt64 = 64


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(max(align, UInt32(64))), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def _read(
    path: Pointer[UInt8, ImmAnyOrigin], dst: OpaquePointer[MutUntrackedOrigin], cap: UInt64,
    out_size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    var fd = external_call["openat", Int32](Int32(0), path, Int32(0))
    var got = external_call["read", Int](fd, dst, Int(cap))
    _ = external_call["close", Int32](fd)
    out_size[] = UInt64(max(got, 0))
    return 0 if got > 0 else -1


def _write(path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin], size: UInt64, flags: UInt32) abi("C") -> Int32:
    return -1


def _frame(
    mut world: World, mut physics: PhysicsWorld, mut audio: MalphasAudioWorld, keys: InputActionMap, scratch: UInt64, tick: UInt64
) raises:
    """What the Player does with a project in a frame, in its order."""
    _ = sim_step_physics_with_audio(world, physics, audio, scratch, SCRATCH_BYTES, DT)
    sim_bind_physics_resource(world, physics)
    assert_equal(sim_tick_project_systems(world, audio, keys, DT, tick), Int32(0))
    sim_mark_synced_positions(world, physics)
    _ = scene_step_simulation(world, DT, 1, None, False)  # The body follows the new pose.


def _speed_ahead(world: World, entity: UInt64) -> Float32:
    """The Velocity component along -Z, where W leads."""
    var rec = world.raw().entities()[unsafe_offset=Int(entity_index(entity))]
    return -slab_col_f32(rec.slab_ptr, COL_VEL_Z)[unsafe_offset=Int(rec.row_in_slab)]


def main() raises:
    var module = OwnedDLHandle(argv()[1])
    var tick = module.get_symbol[UInt8]("malphas_system_tick").value()

    var world = World.empty()
    var io = HostIoTable(_read, _write, 0, 0, 0)
    var scene = String(argv()[2]) + "\0"
    var camera = MsceneCamera(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)
    var flags: UInt32 = 0
    var snapshot: UInt64 = 0
    var capacity: UInt64 = 0
    var length: UInt64 = 0
    var note = LogText()
    assert_equal(sim_load_mscene(
        world, UInt64(Int(Pointer(to=io))),
        Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(scene.as_bytes().unsafe_ptr())), _alloc, _free,
        camera, flags, snapshot, capacity, length, note,
    ), Int32(0))
    keep(io); keep(scene)
    var solid = COMP_TRANSFORM | COMP_WORLD | COMP_HIERARCHY | COMP_RENDER
    _ = ecs_spawn_archetype(world.raw_mut(), _alloc, _free, solid, 0, scene_root(world), WALL_X + 0.2, 1.5, 0.0, sx=0.4, sy=3.0, sz=9.0)
    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, world, _alloc, _free))
    var audio = MalphasAudioWorld()
    var scratch = _alloc(SCRATCH_BYTES, 64).value()

    var keys = make_third_person_input_map()
    var start = ecs_get_telemetry(world.raw(), AVATAR)
    var farthest = start.local_x
    var highest = start.local_y
    for frame in range(150):
        keys.begin_frame(DT, 0)
        if frame == 0:
            keys.push_event(INPUT_EVENT_KEY, UInt32(ord("D")), 0, 0)
        elif frame == 120:
            keys.push_event(INPUT_EVENT_KEY_UP, UInt32(ord("D")), 0, 0)
            keys.push_event(INPUT_EVENT_KEY, UInt32(ord("J")), 0, 0)
        keys.evaluate(DT)
        _frame(world, physics, audio, keys, UInt64(Int(scratch)), UInt64(Int(tick)))
        var at = ecs_get_telemetry(world.raw(), AVATAR)
        farthest = max(farthest, at.local_x)
        if frame < 120:
            assert_true(abs(at.local_y - start.local_y) < 0.1, "The character left the floor without a jump")
        highest = max(highest, at.local_y)

    assert_true(farthest <= WALL_X - RADIUS, String("The character entered the wall: x = ", farthest))
    assert_true(farthest > WALL_X - RADIUS - 0.05, String("The character did not reach the wall: x = ", farthest))
    assert_true(highest > start.local_y + 0.5, String("J did not jump: y = ", highest))
    var view = scene_state_get(world)
    assert_true(abs(view.cam_target_x - farthest) < 0.5, String("The camera stayed behind: x = ", view.cam_target_x))
    assert_true(view.cam_dist > 4.0, String("The camera arm collapsed in the open: ", view.cam_dist))

    # Along the wall it walks at 3.5 m/s into a box, which slides ahead of it, and runs at 6.5 m/s into the next one,
    # which flies off. The floor takes 0.1 m/s in each step.
    for modifiers in [UInt32(0), INPUT_MOD_SHIFT]:
        var at = ecs_get_telemetry(world.raw(), AVATAR)
        var box_z = at.local_z - 3.0
        var box = ecs_spawn_archetype(
            world.raw_mut(), _alloc, _free, solid | COMP_VELOCITY, 0, scene_root(world), at.local_x, 0.5, box_z
        )
        var fastest = Float32(0.0)
        for frame in range(70):
            keys.begin_frame(DT, modifiers)
            if frame == 0 and modifiers == 0:
                keys.push_event(INPUT_EVENT_KEY, UInt32(ord("W")), 0, 0)
            keys.evaluate(DT)
            _frame(world, physics, audio, keys, UInt64(Int(scratch)), UInt64(Int(tick)))
            fastest = max(fastest, _speed_ahead(world, box))
        if modifiers == 0:
            assert_true(3.2 < fastest and fastest < 3.6, String("The box does not slide at walking speed: ", fastest))
        else:
            assert_true(fastest > 8.0, String("The kick is too weak: ", fastest))
        var slid = box_z - ecs_get_telemetry(world.raw(), box).world_z
        assert_true(slid > 1.0, String("The box stayed behind: ", slid))
        assert_true(ecs_despawn(world.raw_mut(), box))

    physics_world_destroy(physics, _free)
    _free(scratch, SCRATCH_BYTES)
    _free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(snapshot)), capacity)
    world^.destroy()
    print("Third-person project passed")
