"""Plays samples/procgen_nav_terrain over a fake swarm table: every voxel slot is written and every walker arrives."""

from std.benchmark import keep
from std.ffi import external_call
from std.memory import OpaquePointer
from std.sys import size_of
from std.testing import TestSuite, assert_equal, assert_true

from abi.host import GpuTelemetry, ParticleEmitter, ParticleTable, SwarmTable, VoxelInstance32
from ecs import Read, World
from input import InputActionMap
from scene.scene_runtime import scene_world_init
from sim_runtime import sim_bind_host_swarm_resource, sim_world_destroy
from systems import FIRST_WALKER, SLOTS, tick
from systems.terrain import CELLS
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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
