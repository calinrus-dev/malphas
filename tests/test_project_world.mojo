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
from ecs.planar_meta import schema_hash_of
from ecs.slab import COMP_RENDER, COMP_TRANSFORM
from ecs.world import ecs_despawn, ecs_spawn_archetype
from ecs.world_storage import ecs_find_resource_by_hash
from game_systems import Counts, Health, Probe, SHOTS, Seen, Squad, Visit
from input import InputActionMap
from scene.gpu_slots import scene_gpu_slot_count
from scene.scene_runtime import scene_world_init
from sim_runtime import ProjectIo, sim_drop_closed_systems, sim_tick_project_systems

comptime DT: Float32 = 1.0 / 60.0
comptime JobFn = def(UInt64, UInt32, UInt32, UInt32) thin abi("C") -> None


def _blocks() -> Pointer[UInt64, MutUntrackedOrigin]:
    """The live blocks of `_alloc`, then the vaults that build 1 and build 2 destroyed, then the squads."""
    var key = String("MALPHAS_WORLD_BLOCKS\0")
    var text = external_call["getenv", Int](key.as_bytes().unsafe_ptr())
    keep(key)
    return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(external_call["strtoull", UInt64](text, Int(0), Int32(10))))


def _publish_blocks():
    var key = String("MALPHAS_WORLD_BLOCKS\0")
    var text = String(external_call["calloc", Int](5, 8)) + "\0"
    _ = external_call["setenv", Int32](key.as_bytes().unsafe_ptr(), text.as_bytes().unsafe_ptr(), Int32(1))
    keep(key); keep(text)


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(max(align, UInt32(64))), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    _blocks()[] += 1
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    _blocks()[] -= 1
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
    _publish_blocks()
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
    var first = _open(1)
    for changed in [64, 8, 0]:
        if changed == 8:
            assert_true(world.set(row, Health(2.0)))
        assert_equal(sim_tick_project_systems(world, audio, keys, DT, _tick_of(first), _on_threads), Int32(0))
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

    # A failed build leaves the observer of build 1 at work.
    var service = ProjectIo(HostIoTable(_no_read, _no_write, 0, 0, 0), 0, 0, 2, -1, StaticTuple[UInt8, 80](fill=0))
    sim_drop_closed_systems(world, service, 1)
    assert_equal(_observed_by(world), UInt32(1))
    assert_equal(world.raw().world_hook_count, engine_hooks + 1)

    # After a good one nothing calls into it any more, and the hooks of the engine go on counting GPU slots.
    service.status = 0
    sim_drop_closed_systems(world, service, 1)
    assert_equal(_observed_by(world), UInt32(0))
    assert_equal(world.raw().world_hook_count, engine_hooks)
    var mesh = ecs_spawn_archetype(world.raw_mut(), _alloc, _free, COMP_TRANSFORM | COMP_RENDER, 0, INVALID_ENTITY, 0, 0, 0)
    assert_equal(scene_gpu_slot_count(world), UInt32(1))
    assert_true(ecs_despawn(world.raw_mut(), mesh))
    assert_equal(scene_gpu_slot_count(world), UInt32(0))

    # Build 2 registers its observer in every tick, which leaves one, and goes on from the state of build 1.
    var second = _open(2)
    for _ in range(2):
        assert_equal(sim_tick_project_systems(world, audio, keys, DT, _tick_of(second), _on_threads), Int32(0))
    assert_equal(_observed_by(world), UInt32(2))
    assert_equal(world.raw().observer_count, UInt32(1))
    assert_equal(world.resource[Probe]().value().get().tick, UInt32(5))

    # Fifty reloads change the fields of `Vault`, and what the list in `Squad` holds under the same hash.
    # The build that made one destroys it, and nothing piles up.
    var ended = _blocks().unsafe_offset(1)
    assert_true(world.insert_resource(Counts(UInt64(Int(_blocks())))))
    var live = UInt64(0); var slots = UInt32(0)
    for i in range(50):
        service.generation += 1
        sim_drop_closed_systems(world, service, service.generation - 1)
        var tick = _tick_of(first if i % 2 == 0 else second)
        assert_equal(sim_tick_project_systems(world, audio, keys, DT, tick, _on_threads), Int32(0))
        if i == 0:
            live = _blocks()[]; slots = world.raw().resource_count
        assert_equal((_blocks()[], world.raw().resource_count), (live, slots))
        assert_true(ecs_find_resource_by_hash(world.raw(), schema_hash_of[Squad]()) >= 0, "the builds share the hash of Squad")
        for kind in range(2):
            var gone = (ended[unsafe_offset=2 * kind], ended[unsafe_offset=2 * kind + 1])
            assert_equal(gone, (UInt64((i + 1) // 2), UInt64(i // 2)), String("vaults, then squads: ") + String(kind))
    assert_equal(world.resource[Probe]().value().get().tick, UInt32(55))

    world^.destroy()
    assert_equal(_blocks()[], UInt64(0))
    for kind in range(4):
        assert_equal(ended[unsafe_offset=kind], UInt64(25))
    _close(first)
    _close(second)
    print("Project world passed")
