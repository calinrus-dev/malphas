"""Minimal freestanding 3D simulation example using World, App, Plugin, State, and PhysicsWorld."""

from std.ffi import external_call
from std.testing import assert_true
from ecs import (
    App,
    AppError,
    Entity,
    FixedTime,
    Mut,
    NextState,
    PagePtr,
    Plugin,
    Query,
    Read,
    Stage,
    State,
    World,
    on_enter,
    run_if_state,
)
from math import Vec3f
from physics import (
    BodyDesc,
    PhysicsWorld,
    physics_spawn_body,
    physics_step,
    physics_world_destroy,
    physics_world_init,
)
from physics.world import body_handle_index, load_vec3


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[PagePtr]:
    var a = max(UInt64(align), 64)
    var s = (size + a - 1) & ~(a - 1)
    var p = external_call["aligned_alloc", PagePtr](a, s)
    if Int(p) == 0:
        return None
    _ = external_call["memset", PagePtr](p, Int32(0), s)
    return p


def _free(ptr: PagePtr, size: UInt64) abi("C"):
    _ = size
    external_call["free", NoneType](ptr)


enum AppMode(TrivialRegisterPassable, Equatable):
    case boot
    case running


@fieldwise_init
struct Position3D(Copyable, Movable, TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct BodyLink(Copyable, Movable, TrivialRegisterPassable):
    var handle: UInt64


@fieldwise_init
struct SimState(Copyable, Movable, TrivialRegisterPassable):
    var ticks: Int
    var cube: Entity
    var body: UInt64
    var body_pos: Vec3f


def _on_boot(mut world: World):
    var body = world.resource[SimState]().value().get().body
    var pos = world.resource[SimState]().value().get().body_pos
    var cube = world.spawn(Position3D(pos.x, pos.y, pos.z), BodyLink(body))
    world.resource_mut[SimState]().value().get().cube = cube
    world.resource_mut[NextState[AppMode]]().value().get().set(AppMode.running)


def _sync_transform(mut world: World):
    var dt = Float32(world.resource[FixedTime]().value().get().step_seconds())
    _ = dt
    var at = world.resource[SimState]().value().get().body_pos
    var q = Query[Mut[Position3D], Read[BodyLink]]()
    for row in q.iter(world):
        row.set(Position3D(at.x, at.y, at.z))
    world.resource_mut[SimState]().value().get().ticks += 1


struct Minimal3DPlugin(Plugin):
    @staticmethod
    def build(mut app: App) raises AppError:
        _ = app.init_state(AppMode.boot)
        app.insert_resource(SimState(0, Entity.INVALID, 0, Vec3f(0.0, 3.0, 0.0)))
        app.add_exclusive_system[_on_boot](on_enter[AppMode.boot]())
        app.add_exclusive_system[_sync_transform](run_if_state[AppMode.running](Stage.fixed_update))


def main() raises:
    var phys = PhysicsWorld.empty()
    assert_true(physics_world_init(phys, _alloc, 32) == 0)
    _ = physics_spawn_body(phys, BodyDesc.static_plane(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 1.0, 0.0)))
    var body = physics_spawn_body(phys, BodyDesc.dynamic_box(Vec3f(0.0, 3.0, 0.0), Vec3f(0.5, 0.5, 0.5), 1.0))

    var world: World
    try:
        world = World.create(_alloc, _free, max_entities=128)
    except:
        physics_world_destroy(phys, _free)
        raise Error("World.create failed")
    var app: App
    var added: Bool
    try:
        app = App(world^)
        added = app.add_plugin[Minimal3DPlugin]()
    except:
        physics_world_destroy(phys, _free)
        raise Error("App setup failed")
    assert_true(added)
    app.world.resource_mut[SimState]().value().get().body = body

    var dt = Float32(1.0 / 60.0)
    var idx = body_handle_index(body)
    for _ in range(90):
        physics_step(phys, dt)
        app.world.resource_mut[SimState]().value().get().body_pos = load_vec3(
            phys, phys.off_px, phys.off_py, phys.off_pz, idx
        )
        app.update(Float64(dt))

    assert_true(app.world.resource[State[AppMode]]().value().get().get() == AppMode.running)
    var sim = app.world.resource[SimState]().value().get()
    assert_true(sim.ticks >= 80)
    var pos = app.world.get[Position3D](sim.cube).value()
    assert_true(pos.y > 0.45 and pos.y < 0.65)

    physics_world_destroy(phys, _free)
    print("MINIMAL_3D PASS | ticks=", sim.ticks, "cube_y=", pos.y)
