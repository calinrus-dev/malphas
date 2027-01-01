"""Typed particle and voxel calls of a project, and the voxels that go away with their world, over a fake swarm table.

Run it from the root of the repository: the scene is that of examples/project.
"""

from std.benchmark import keep
from std.ffi import external_call
from std.memory import OpaquePointer
from std.reflection import reflect
from std.sys import size_of
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from abi.host import (
    RESOURCE_HOST_SWARM_HASH, SWARM_MODE_EXTERNAL_VOXEL, FrameState, GpuTelemetry, HostIoTable, ParticleEmitter, ParticleTable,
    SwarmTable, VoxelInstance32,
)
from anim_runtime.skin_runtime import SkinRuntime
from audio import MalphasAudioWorld
from ecs import World
from input import InputActionMap
from physics import PhysicsWorld, physics_world_destroy
from scene.gpu_slots import scene_resource
from scene.scene_runtime import scene_world_init
from sim_runtime import (
    LogText, SimClock, SwarmLink, sim_bind_host_swarm_resource, sim_change_scene, sim_configure_voxels, sim_emit_particles,
    sim_enter_scene, sim_release_voxels, sim_restart_authored, sim_world_destroy, sim_write_voxels,
)

comptime MAX_VOXELS: Int = 1024


@fieldwise_init
struct _Host(TrivialRegisterPassable):
    """The tables of a renderer, and what it was last asked for."""
    var swarm: SwarmTable
    var particles: ParticleTable  # 32 bytes after the swarm table
    var configures: Int
    var slots: UInt32
    var mode: UInt32
    var writes: Int
    var first: UInt32
    var last_scale: Float32  # Of the last voxel written
    var burst_count: UInt32
    var refuses: Bool


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(max(align, UInt32(64))), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def _configure(ctx: OpaquePointer[MutUntrackedOrigin], count: UInt32, mode: UInt32) abi("C") -> Int32:
    ref host = ctx.unsafe_bitcast[_Host]()[]
    host.configures += 1
    host.slots = count
    host.mode = mode
    return -4 if host.refuses else 0


def _write(
    ctx: OpaquePointer[MutUntrackedOrigin], first: UInt32, voxels: OpaquePointer[ImmAnyOrigin], count: UInt32
) abi("C") -> Int32:
    ref host = ctx.unsafe_bitcast[_Host]()[]
    host.writes += 1
    host.first = first
    host.last_scale = voxels.unsafe_bitcast[VoxelInstance32]()[unsafe_offset=Int(count) - 1].scale
    return 0


def _emit(ctx: OpaquePointer[MutUntrackedOrigin], burst: Pointer[ParticleEmitter, ImmAnyOrigin]) abi("C") -> Int32:
    ref host = ctx.unsafe_bitcast[_Host]()[]
    host.burst_count = burst[].count
    return -1 if host.refuses else 0


def _read(
    path: Pointer[UInt8, ImmAnyOrigin], dst: OpaquePointer[MutUntrackedOrigin], cap: UInt64,
    out_size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    var fd = external_call["openat", Int32](Int32(-100), path, Int32(0))  # AT_FDCWD
    out_size[] = UInt64(max(external_call["lseek", Int](fd, Int(0), Int32(2)), 0))
    _ = external_call["lseek", Int](fd, Int(0), Int32(0))
    var got = external_call["read", Int](fd, dst, Int(cap)) if out_size[] <= cap else -2
    _ = external_call["close", Int32](fd)
    return 0 if got > 0 else Int32(min(got, -1))


def _no_write(path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin], size: UInt64, flags: UInt32) abi("C") -> Int32:
    return -1


def _make_host() -> Pointer[_Host, MutUntrackedOrigin]:
    var pages = _alloc(UInt64(size_of[_Host]()), 64).value()
    var host = pages.unsafe_bitcast[_Host]()
    host[] = _Host(
        SwarmTable(pages, _configure, _write, UInt32(MAX_VOXELS), 32), ParticleTable(pages, _emit, 131072, 32), 0, 0, 0, 0, 0, 0.0,
        0, False,
    )
    return host


def _bind(mut world: World, table: UInt64):
    var gpu = GpuTelemetry.empty()
    gpu.swarm_table_ptr = table
    sim_bind_host_swarm_resource(world, UInt64(Int(Pointer(to=gpu))))
    keep(gpu)


def _start() raises -> World:
    var world = World.empty()
    assert_equal(scene_world_init(world, _alloc, 1, 256, _free), Int32(0))
    return world^


def _slots(world: World) -> Int:
    return Int(scene_resource[SwarmLink](world, RESOURCE_HOST_SWARM_HASH).value()[].voxel_slots)


def _burst(count: UInt32) -> ParticleEmitter:
    return ParticleEmitter(0, 1, 0, 0.2, 0, 1, 0, 2, 1, 1, 1, 0.02, 0.5, 1, 3, 1, 0.4, 0, 0.02, count)


def test_link_layout_and_binding() raises:
    assert_equal(size_of[SwarmLink](), 16)
    assert_equal(reflect[SwarmLink].field_offset[name="table"](), 0)
    assert_equal(reflect[SwarmLink].field_offset[name="voxel_slots"](), 8)
    var host = _make_host(); var other = _make_host()
    var world = _start()
    _bind(world, UInt64(Int(host)))
    assert_equal(scene_resource[UInt64](world, RESOURCE_HOST_SWARM_HASH).value()[], UInt64(Int(host)))
    assert_true(sim_configure_voxels(world, 64))
    _bind(world, UInt64(Int(host)))
    assert_equal(_slots(world), 64)
    _bind(world, UInt64(Int(other)))  # It has no voxels of this world.
    assert_equal(_slots(world), 0)
    sim_release_voxels(world)
    assert_equal((host[].configures, other[].configures), (1, 0))
    sim_world_destroy(world, _free)
    _free(host.unsafe_bitcast[NoneType](), 0); _free(other.unsafe_bitcast[NoneType](), 0)


def test_particles_and_voxels() raises:
    var host = _make_host()
    var world = _start()
    var cubes = List[VoxelInstance32](length=8, fill=VoxelInstance32.empty())
    cubes[7].scale = 0.25
    # Before the first tick, and then on a host without a GPU.
    for _ in range(2):
        assert_false(sim_emit_particles(world, _burst(10)))
        assert_false(sim_configure_voxels(world, 8))
        assert_false(sim_write_voxels(world, 0, Span(cubes)))
        sim_release_voxels(world)
        _bind(world, 0)

    _bind(world, UInt64(Int(host)))
    assert_true(sim_emit_particles(world, _burst(10)))
    assert_equal(host[].burst_count, 10)
    assert_false(sim_write_voxels(world, 0, Span(cubes)))  # The pool of `--swarm` is not of this world,
    sim_release_voxels(world)  # which does not free it either.
    for slots in [-1, 0, MAX_VOXELS + 1]:
        assert_false(sim_configure_voxels(world, slots))
    assert_equal((host[].configures, host[].writes), (0, 0))

    assert_true(sim_configure_voxels(world, 32))
    assert_equal((host[].slots, host[].mode), (UInt32(32), SWARM_MODE_EXTERNAL_VOXEL))
    assert_true(sim_write_voxels(world, 24, Span(cubes)))
    assert_equal((host[].first, host[].last_scale), (UInt32(24), Float32(0.25)))
    for first in [-1, 25, 33, 1 << 62]:
        assert_false(sim_write_voxels(world, first, Span(cubes)))
    assert_equal(host[].writes, 1)

    sim_release_voxels(world)
    sim_release_voxels(world)
    assert_equal((host[].configures, host[].slots), (2, UInt32(0)))
    assert_false(sim_write_voxels(world, 0, Span(cubes)))

    # A host that runs out of memory has already dropped the old pool.
    assert_true(sim_configure_voxels(world, 32))
    host[].refuses = True
    assert_false(sim_configure_voxels(world, 64))
    assert_equal(_slots(world), 0)
    assert_false(sim_emit_particles(world, _burst(10)))
    sim_world_destroy(world, _free)
    _free(host.unsafe_bitcast[NoneType](), 0)


def test_scene_change_and_restart_drop_the_voxels() raises:
    var host = _make_host()
    var io = HostIoTable(_read, _no_write, 0, 0, 0)
    var frame = FrameState(
        0, 0.0, 0.0, 0, 0, 1.0, 0, 0.0, 0.0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    )
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var root = StaticString("examples/project\0").unsafe_ptr()
    var world = _start()
    var physics = PhysicsWorld.empty(); var audio = MalphasAudioWorld.empty(); var skin = SkinRuntime.empty()
    var keys = InputActionMap.empty(); var clock = SimClock()
    assert_true(clock.blend.reserve(_alloc))
    _bind(world, UInt64(Int(host)))
    assert_true(sim_configure_voxels(world, 32))

    # A scene that does not load leaves the game as it was, with its voxels.
    assert_true(sim_change_scene(world, "missing"))
    var note = LogText(); var save_note = LogText()
    assert_false(Bool(sim_enter_scene(world, physics, audio, skin, keys, clock, frame, root, _alloc, _free, note, save_note)))
    assert_equal((_slots(world), host[].configures), (32, 1))

    assert_true(sim_change_scene(world, "main"))
    note = LogText()
    var entered = sim_enter_scene(world, physics, audio, skin, keys, clock, frame, root, _alloc, _free, note, save_note)
    assert_true(Bool(entered), String(note.view()))
    assert_equal((host[].configures, host[].slots), (2, UInt32(0)))

    var authored = entered.value()
    for configures in [UInt32(0), UInt32(48)]:  # Without voxels of its own, a restart leaves the pool of the host alone.
        var before = host[].configures
        _bind(world, UInt64(Int(host)))
        if configures != 0: assert_true(sim_configure_voxels(world, Int(configures)))
        assert_true(sim_restart_authored(world, physics, audio, authored.ptr, authored.len, authored.cam, _alloc, _free))
        assert_equal(host[].configures - before, 2 if configures != 0 else 0)
        assert_equal(host[].slots, 0)

    _bind(world, UInt64(Int(host)))
    assert_true(sim_configure_voxels(world, 16))
    var calls = host[].configures
    # A restart from a damaged snapshot leaves the game as it was, with its voxels.
    assert_false(sim_restart_authored(world, physics, audio, authored.ptr, authored.len // 2, authored.cam, _alloc, _free))
    assert_equal((_slots(world), host[].configures), (16, calls))

    # The renderer may be gone when the core shuts down, so the end of a world does not call it.
    sim_world_destroy(world, _free)
    assert_equal(host[].configures, calls)
    physics_world_destroy(physics, _free)
    clock.blend.release(_free)
    _free(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(authored.ptr)), authored.cap)
    _free(host.unsafe_bitcast[NoneType](), 0)
    keep(io)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
