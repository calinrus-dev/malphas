"""Play two builds of tests/project_world_probe.mojo on one world: what ticks remember, and what a reload leaves."""

from std.benchmark import keep
from std.ffi import external_call
from std.memory import OpaquePointer
from std.sys import argv
from std.testing import assert_equal, assert_true
from std.utils import StaticTuple

from abi.host import HostIoTable
from audio import MalphasAudioWorld
from ecs import Read, World
from ecs.archetype import INVALID_ENTITY
from ecs.slab import COMP_RENDER, COMP_TRANSFORM
from ecs.world import ecs_despawn, ecs_spawn_archetype
from game_systems import Health, Probe, SHOTS, Seen, Visit
from input import InputActionMap
from scene.gpu_slots import scene_gpu_slot_count
from scene.scene_runtime import scene_world_init
from sim_runtime import ProjectIo, sim_drop_closed_systems, sim_tick_project_systems

comptime DT: Float32 = 1.0 / 60.0
comptime JobFn = def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(max(align, UInt32(64))), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def _no_read(
    path: Pointer[UInt8, ImmAnyOrigin], dst: OpaquePointer[MutUntrackedOrigin], cap: UInt64,
    out_size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    return -1


def _no_write(path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin], size: UInt64, flags: UInt32) abi("C") -> Int32:
    return -1


@fieldwise_init
struct Item(TrivialRegisterPassable):
    var function: UInt64
    var context: UInt64
    var index: UInt32


def _run_item(arg: UInt64) abi("C") -> UInt64:
    var item = Pointer[Item, MutUntrackedOrigin](unsafe_from_address=Int(arg))[]
    var job = Pointer(to=item.function).unsafe_bitcast[JobFn]()[]
    job(item.context, item.index, item.index + 1, item.index)
    return 0


def _on_threads(function: UInt64, context: UInt64, items: UInt32, grain: UInt32) abi("C"):
    """A host that starts one thread per item. The rows of `Visit` fill four slabs."""
    var list = Array[Item, 16](fill=Item(function, context, 0))
    var ids = Array[UInt64, 16](fill=0)
    var run: def(UInt64) thin abi("C") -> UInt64 = _run_item
    for i in range(Int(items)):
        list[i] = Item(function, context, UInt32(i))
        _ = external_call["pthread_create", Int32](
            UInt64(Int(Pointer(to=ids[i]))), UInt64(0), Pointer(to=run).unsafe_bitcast[UInt64]()[],
            UInt64(Int(Pointer(to=list[i]))),
        )
    for i in range(Int(items)):
        _ = external_call["pthread_join", Int32](ids[i], UInt64(0))
    keep(list); keep(ids)


def _open(build: Int) raises -> Int:
    var path = String(argv()[build]) + "\0"
    var library = external_call["dlopen", Int](path.as_bytes().unsafe_ptr(), Int32(2))
    keep(path)
    assert_true(library != 0, "dlopen failed")
    return library


def _close(library: Int) raises:
    assert_equal(external_call["dlclose", Int32](library), Int32(0))


def _tick_of(library: Int) -> UInt64:
    var name = String("malphas_system_tick\0")
    var address = external_call["dlsym", Int](library, name.as_bytes().unsafe_ptr())
    keep(name)
    return UInt64(address)


def _observed_by(mut world: World) -> UInt32:
    """The build whose observer runs for a new entity, or 0."""
    var e = world.spawn(Health(1.0), Seen(0))
    return world.get[Seen](e).value().build


def main() raises:
    var world = World.empty()
    assert_equal(scene_world_init(world, _alloc, 1, 4096, _free), Int32(0))
    var engine_hooks = world.raw().world_hook_count
    var row = world.spawn(Health(1.0), Seen(0))
    for _ in range(63):
        _ = world.spawn(Health(1.0), Seen(0))
    for _ in range(2000):
        _ = world.spawn(Visit(0))
    var audio = MalphasAudioWorld()
    var keys = InputActionMap.empty()

    # `Changed[Health]` yields every row in the first tick, then the 8-row tile of the only write, then nothing.
    var library = _open(1)
    for changed in [64, 8, 0]:
        if changed == 8:
            assert_true(world.set(row, Health(2.0)))
        assert_equal(sim_tick_project_systems(world, audio, keys, DT, _tick_of(library), _on_threads), Int32(0))
        var probe = world.resource[Probe]().value().get().copy()
        assert_equal(probe.changed_rows, changed)
        # A tick reads the events of the one before, and none older. Three ticks send more than the 512 of a channel.
        assert_equal(probe.shots, 0 if changed == 64 else SHOTS)
        assert_equal(probe.old_shots, 0)
        assert_equal(probe.refused, 0)

    var threads = List[UInt64]()
    var visits = world.query[Read[Visit]]()
    for visited in visits.read_iter(world):
        var thread = visited.get[Visit]().thread
        if thread not in threads:
            threads.append(thread)
    assert_true(len(threads) > 1, "par_each_slab ran on one thread")

    # A failed build leaves build 1 open, and its observer at work.
    var service = ProjectIo(HostIoTable(_no_read, _no_write, 0, 0, 0), 0, 0, 2, -1, StaticTuple[UInt8, 80](fill=0))
    sim_drop_closed_systems(world, service, 1)
    assert_equal(_observed_by(world), UInt32(1))
    assert_equal(world.raw().world_hook_count, engine_hooks + 1)

    # A good one closes it. Nothing calls into it any more, and the hooks of the engine go on counting GPU slots.
    service.status = 0
    _close(library)
    sim_drop_closed_systems(world, service, 1)
    assert_equal(_observed_by(world), UInt32(0))
    assert_equal(world.raw().world_hook_count, engine_hooks)
    var mesh = ecs_spawn_archetype(world.raw_mut(), _alloc, _free, COMP_TRANSFORM | COMP_RENDER, 0, INVALID_ENTITY, 0, 0, 0)
    assert_equal(scene_gpu_slot_count(world), UInt32(1))
    assert_true(ecs_despawn(world.raw_mut(), mesh))
    assert_equal(scene_gpu_slot_count(world), UInt32(0))

    # Build 2 registers its observer in every tick, which leaves one, and goes on from the state of build 1.
    library = _open(2)
    for _ in range(2):
        assert_equal(sim_tick_project_systems(world, audio, keys, DT, _tick_of(library), _on_threads), Int32(0))
    assert_equal(_observed_by(world), UInt32(2))
    assert_equal(world.raw().observer_count, UInt32(1))
    assert_equal(world.resource[Probe]().value().get().tick, UInt32(5))

    world^.destroy()
    _close(library)
    print("Project world passed")
