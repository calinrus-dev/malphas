"""Systems of the project that tests/test_project_world.mojo plays. `Probe` says what the last tick saw."""

from std.ffi import external_call
from std.memory import OpaquePointer
from ecs import Changed, Entity, Mut, MutSlab, Query, Read, TriggerKind, World, WorldRef, ecs_register_world_hook
from ecs.archetype import WorldHookFn
from ecs.types import FreePagesFn
from input import InputActionMap

comptime BUILD: UInt32 = 1  # scripts/test_project_systems.py compiles a second library with a 2 here.
comptime SHOTS: Int = 300  # Sent in each tick. Two ticks fill a channel.
comptime HOOK_TAG: UInt64 = 0x50524F4245


@fieldwise_init
struct Health(TrivialRegisterPassable):
    var hp: Float32


@fieldwise_init
struct Seen(TrivialRegisterPassable):
    """The build whose observer saw the entity appear."""

    var build: UInt32


@fieldwise_init
struct Visit(TrivialRegisterPassable):
    """The thread that ran over the row."""

    var thread: UInt64


@fieldwise_init
struct Shot(TrivialRegisterPassable):
    var tick: UInt32


struct Probe(Copyable):
    """A resource, so that the query lives as long as the world."""

    var changed: Query[Read[Health], Changed[Health]]
    var tick: UInt32
    var changed_rows: Int
    var shots: Int  # Read in the tick
    var old_shots: Int  # Those of them that the tick before did not send
    var refused: Int  # Sent to a full channel, in all ticks

    def __init__(out self, var changed: Query[Read[Health], Changed[Health]]):
        self.changed = changed^
        self.tick = 0
        self.changed_rows = 0
        self.shots = 0
        self.old_shots = 0
        self.refused = 0


@fieldwise_init
struct Counts(TrivialRegisterPassable):
    """A resource of the test: the address of a table with the vaults that each build destroyed, by its number, and
    then the squads."""

    var address: UInt64


struct Vault(Movable):
    """State that owns a page. Its fields differ between the builds."""

    var free: FreePagesFn
    var page: OpaquePointer[MutUntrackedOrigin]
    var ended: Pointer[UInt64, MutUntrackedOrigin]
    var rooms: Array[UInt64, Int(BUILD)]

    def __init__(out self, world: World, counts: Counts):
        self.free = world._free
        self.page = world._alloc(4096, 64).value()
        self.ended = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(counts.address)).unsafe_offset(Int(BUILD))
        self.rooms = Array[UInt64, Int(BUILD)](fill=0)

    def __deinit__(deinit self):
        var free = self.free
        free(self.page, 4096)
        self.ended[] += 1


struct Foe(Copyable):
    var data: Array[UInt64, Int(BUILD)]

    def __init__(out self):
        self.data = Array[UInt64, Int(BUILD)](fill=0)


struct Squad(Movable):
    """State with the same fields in both builds. Only the elements of its list differ, which no schema hash shows."""

    var foes: List[Foe]
    var ended: Pointer[UInt64, MutUntrackedOrigin]

    def __init__(out self, counts: Counts):
        self.foes = [Foe(), Foe()]
        self.ended = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(counts.address)).unsafe_offset(2 + Int(BUILD))

    def __deinit__(deinit self):
        self.ended[] += 1


def _sign(mut world: WorldRef, e: Entity):
    _ = world.set(e, Seen(BUILD))


def _on_reset(world_addr: UInt64, aux_addr: UInt64) abi("C"):
    pass


def _visit[o: MutOrigin](slab: MutSlab[o, Mut[Visit]], tick: UInt32):
    var threads = slab.mut_col[Visit, "thread", DType.uint64]()
    var here = external_call["pthread_self", UInt64]()
    for i in range(len(slab)):
        threads[i] = here


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    if not world.resource[Probe]():
        var changed = world.query[Read[Health], Changed[Health]]()
        _ = world.insert_resource(Probe(changed^))
    _ = world.register[Seen]()
    _ = world.observe[Health, TriggerKind.on_add, _sign]()
    var hook: WorldHookFn = _on_reset
    _ = ecs_register_world_hook(world.raw_mut(), HOOK_TAG, Pointer(to=hook).unsafe_bitcast[UInt64]()[], 0)

    var counts = world.resource[Counts]()
    if Bool(counts) and not world.resource[Vault]():
        var vault = Vault(world, counts.value().get())
        _ = world.insert_resource(vault^)
    if Bool(counts) and not world.resource[Squad]():
        var squad = Squad(counts.value().get())
        _ = world.insert_resource(squad^)

    var probe = world.resource[Probe]().value().get().copy()
    probe.tick += 1
    probe.changed_rows = 0
    for _ in probe.changed.read_iter(world):
        probe.changed_rows += 1

    probe.shots = 0
    probe.old_shots = 0
    var reader = world.event_reader[Shot]()  # A new reader starts at the oldest event in the world.
    for shot in reader.read(world):
        probe.shots += 1
        probe.old_shots += Int(shot.tick + 1 != probe.tick)
    var writer = world.event_writer[Shot]()
    for _ in range(SHOTS):
        probe.refused += Int(not writer.send(Shot(probe.tick)))

    var visits = world.query[Mut[Visit]]()
    _ = visits.par_each_slab[UInt32, _visit](world, probe.tick)
    _ = world.insert_resource(probe^)
