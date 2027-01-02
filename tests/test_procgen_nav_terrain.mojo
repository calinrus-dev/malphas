"""Plays samples/procgen_nav_terrain over a fake swarm table: every voxel slot is written, every walker arrives, and the
fragments of a blast come to rest in its crater."""

from std.benchmark import keep
from std.ffi import external_call
from std.memory import OpaquePointer
from std.sys import size_of
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_true
from std.time import perf_counter_ns

from abi.host import GpuTelemetry, ParticleEmitter, ParticleTable, SwarmTable, VoxelInstance32
from audio import MalphasAudioWorld
from ecs import Entity, Read, World
from ecs.archetype import INVALID_ENTITY
from ecs.slab import COMP_DISABLED, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD
from ecs.world import ecs_propagate_waves, ecs_spawn_archetype
from input import INPUT_EVENT_KEY, INPUT_EVENT_KEY_UP, INPUT_KEY_SPACE, InputActionMap
from math import Vec3f
from physics import INVALID_BODY, PhysicsWorld, physics_get_position, physics_raycast, physics_world_destroy
from scene.scene_components import rhi_register_scene_components
from scene.scene_refs import ecs_bind_role, ecs_role_hash_bytes
from scene.scene_runtime import scene_world_init
from sim_runtime import (
    FIXED_DT, sim_bind_host_swarm_resource, sim_bind_motion_resource, sim_bind_physics_resource, sim_body_of,
    sim_build_physics, sim_set_voxel_collider, sim_step_physics_with_audio, sim_take_input, sim_world_destroy,
)
from systems import FIRST_WALKER, MAX_FRAGMENTS, SLOTS, Trek, tick
from systems.terrain import CELLS, CHUNKS, CHUNK_SIDE, LAYER, LAYERS
from systems.walkers import WALKERS, Walker

comptime DT: Float32 = 1.0 / 60.0


@fieldwise_init
struct _Host(Movable):
    var swarm: SwarmTable
    var particles: ParticleTable  # 32 bytes after the swarm table
    var configured: Int
    var bursts: Int
    var written: Array[Bool, SLOTS]
    var voxels: Array[VoxelInstance32, SLOTS]


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(max(align, UInt32(64))), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def _configure(ctx: OpaquePointer[MutUntrackedOrigin], count: UInt32, mode: UInt32) abi("C") -> Int32:
    ctx.unsafe_bitcast[_Host]()[].configured += Int(count)
    return 0


def _write(
    ctx: OpaquePointer[MutUntrackedOrigin], first: UInt32, voxels: OpaquePointer[ImmAnyOrigin], count: UInt32
) abi("C") -> Int32:
    ref host = ctx.unsafe_bitcast[_Host]()[]
    for i in range(Int(count)):
        host.written[Int(first) + i] = True
        host.voxels[Int(first) + i] = voxels.unsafe_bitcast[VoxelInstance32]()[unsafe_offset=i]
    return 0


def _emit(ctx: OpaquePointer[MutUntrackedOrigin], burst: Pointer[ParticleEmitter, ImmAnyOrigin]) abi("C") -> Int32:
    ctx.unsafe_bitcast[_Host]()[].bursts += 1
    return 0


def test_walkers_cross_the_voxel_terrain() raises:
    var pages = _alloc(UInt64(size_of[_Host]()), 64).value()
    ref host = pages.unsafe_bitcast[_Host]()[]
    host.swarm = SwarmTable(pages, _configure, _write, 1 << 20, 32)
    host.particles = ParticleTable(pages, _emit, 131072, 32)
    var gpu = GpuTelemetry.empty()
    gpu.swarm_table_ptr = UInt64(Int(pages))

    var world = World.empty()
    assert_equal(scene_world_init(world, _alloc, 1, 256, _free), Int32(0))
    var keys = InputActionMap.empty()
    var farthest = Array[Float32, WALKERS](fill=-100.0)
    for frame in range(1800):
        sim_bind_host_swarm_resource(world, UInt64(Int(Pointer(to=gpu))))
        keep(gpu)
        tick(world, keys, DT)
        for i in range(WALKERS):
            farthest[i] = max(farthest[i], host.voxels[FIRST_WALKER + i].pos_x)
        if frame == 0:
            for i in range(SLOTS):
                assert_true(host.written[i], String("slot ", i, " was never written"))
            for i in range(CELLS):
                assert_equal(host.voxels[i].scale, 1.0)
    assert_equal(host.configured, SLOTS)
    for i in range(WALKERS):
        assert_true(farthest[i] > 10.0, String("walker ", i, " stopped at x = ", farthest[i]))
    assert_true(host.bursts >= WALKERS, String("bursts ", host.bursts))
    var entities = 0
    var found = world.query[Read[Walker]]()
    for slab in found.read_slabs(world):
        entities += len(slab)
    assert_equal(entities, WALKERS)
    sim_world_destroy(world, _free)
    assert_equal(host.configured, SLOTS)
    _free(pages, 0)


def _object(mut world: World, role: StaticString, at: Vec3f, size: Vec3f, mask: UInt64) raises -> Entity:
    var made = ecs_spawn_archetype(
        world.raw_mut(), _alloc, _free, COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | mask, 0, INVALID_ENTITY,
        at.x, at.y, at.z, 0, 0, 0, size.x, size.y, size.z,
    )
    if role.byte_length() != 0:
        assert_true(ecs_bind_role(world, _alloc, _free, ecs_role_hash_bytes(role.unsafe_ptr(), role.byte_length()), made))
    return Entity.from_raw(made)


def test_fragments_rest_in_the_crater_of_a_blast() raises:
    var pages = _alloc(UInt64(size_of[_Host]()), 64).value()
    ref host = pages.unsafe_bitcast[_Host]()[]
    host.swarm = SwarmTable(pages, _configure, _write, 1 << 20, 32)
    host.particles = ParticleTable(pages, _emit, 131072, 32)
    var gpu = GpuTelemetry.empty()
    gpu.swarm_table_ptr = UInt64(Int(pages))
    var world = World.empty()
    assert_equal(scene_world_init(world, _alloc, 1, 256, _free), Int32(0))
    _ = rhi_register_scene_components(world, _alloc, _free)
    _ = _object(world, "", Vec3f(0.0, 0.0, 0.0), Vec3f(1.0, 1.0, 1.0), COMP_DISABLED)  # The root
    # As build_scene.py places them.
    var names: List[StaticString] = ["ground_0", "ground_1", "ground_2", "ground_3"]
    var ground = List[Entity]()
    for i in range(CHUNKS):
        var at = Vec3f(Float32(i % 2) * 16.0 - 16.0, 0.0, Float32(i // 2) * 16.0 - 16.0)
        ground.append(_object(world, names[i], at, Vec3f(1.0, 0.5, 1.0), 0))
    var template = _object(world, "fragment", Vec3f(0.0, 1.0, 0.0), Vec3f(0.4, 0.4, 0.4), COMP_VELOCITY | COMP_DISABLED)
    var physics = PhysicsWorld.empty()
    assert_true(sim_build_physics(physics, world, _alloc, _free))
    sim_bind_motion_resource(world)
    var audio = MalphasAudioWorld.empty()
    var scratch = Array[UInt8, 64](fill=0)
    var keys = InputActionMap.empty()
    var digs = Vec3f(0.0, 0.0, 0.0)
    var before = Float32(0.0)
    for frame in range(400):
        _ = sim_step_physics_with_audio(world, physics, audio, UInt64(Int(scratch.unsafe_ptr())), 64, FIXED_DT)
        sim_bind_physics_resource(world, physics)
        sim_bind_host_swarm_resource(world, UInt64(Int(Pointer(to=gpu))))
        keep(gpu)
        keys.begin_frame(FIXED_DT, 0)
        if frame == 60:  # Walker 0 is on its way, and the ground has its bodies.
            assert_equal(host.bursts, 0)  # No dust, and no walker has arrived yet.
            digs = world.resource[Trek]().value().get().walkers.places[0]
            before = physics_raycast(physics, Vec3f(digs.x, 20.0, digs.z), Vec3f(0.0, -1.0, 0.0), 30.0).point.y
            keys.push_event(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0.0, 0.0)
        keys.evaluate(FIXED_DT)
        tick(world, keys, FIXED_DT)
        _ = sim_take_input(world, keys)
        _ = ecs_propagate_waves(world.raw_mut())
        if frame == 180:  # 2 s after the blast. A fragment can slide down a step without a hit that raises dust.
            var thrown = world.resource[Trek]().value().get().thrown
            assert_true(2 * host.bursts > thrown, String(host.bursts, " bursts for ", thrown, " fragments"))
    keep(scratch)

    ref trek = world.resource[Trek]().value().get()
    assert_equal(trek.blasts, 1)
    assert_true(10 < trek.thrown <= MAX_FRAGMENTS, String(trek.thrown, " fragments"))
    var hole = trek.terrain.on_ground(digs).y
    assert_almost_equal(before - hole, 1.5, atol=1e-4)
    assert_equal(hole % LAYER, 0.0)
    for i in range(trek.thrown):
        var body = sim_body_of(physics, trek.fragments[i])
        assert_true(body != INVALID_BODY)
        var at = physics_get_position(physics, body)
        var floor_height = trek.terrain.on_ground(at).y
        # Its center is half of its size over the ground, or more if it lies on a step or another fragment.
        assert_true(floor_height + 0.15 < at.y < before + 1.5, String("fragment ", i, " at ", at.x, " ", at.y, " ", at.z))
    assert_true(world.is_alive(template))

    var slowest = UInt64(0)
    for _ in range(10):
        for i in range(CHUNKS):
            var solid = world.resource[Trek]().value().get().terrain.chunk_voxels(i)
            var start = perf_counter_ns()
            assert_true(sim_set_voxel_collider(world, ground[i], Span(solid), CHUNK_SIDE, LAYERS, CHUNK_SIDE))
            slowest = max(slowest, UInt64(perf_counter_ns() - start))
    print("BENCH VOXEL |", slowest // 1000, "us for the slowest of 40 rebuilds of a 16 x 12 x 16 chunk")
    physics_world_destroy(physics, _free)
    sim_world_destroy(world, _free)
    _free(pages, 0)


def test_second_press_within_a_tick_blasts_again() raises:
    var world = World.empty()
    assert_equal(scene_world_init(world, _alloc, 1, 256, _free), Int32(0))
    var keys = InputActionMap.empty()
    for frame in range(3):
        keys.begin_frame(FIXED_DT, 0)
        if frame == 2: keys.push_event(INPUT_EVENT_KEY_UP, INPUT_KEY_SPACE, 0.0, 0.0)
        if frame > 0: keys.push_event(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0.0, 0.0)
        keys.evaluate(FIXED_DT)
        tick(world, keys, FIXED_DT)
        _ = sim_take_input(world, keys)
    assert_equal(world.resource[Trek]().value().get().blasts, 2)
    sim_world_destroy(world, _free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
