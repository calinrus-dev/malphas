"""Minimal freestanding 3D simulation: a `World` whose cube follows a body of a `PhysicsWorld`."""

from std.ffi import external_call
from std.testing import assert_true
from ecs import Mut, PagePtr, Read, World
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


@fieldwise_init
struct Position3D(TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var z: Float32


@fieldwise_init
struct BodyLink(TrivialRegisterPassable):
    var handle: UInt64


def _sync_transforms(mut world: World, phys: PhysicsWorld):
    """Gives each entity the position of its body."""
    var linked = world.query[Mut[Position3D], Read[BodyLink]]()
    for row in linked.iter(world):
        var at = load_vec3(phys, phys.off_px, phys.off_py, phys.off_pz, body_handle_index(row.get[BodyLink]().handle))
        row.set(Position3D(at.x, at.y, at.z))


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
    var cube = world.spawn(Position3D(0.0, 3.0, 0.0), BodyLink(body))

    for _ in range(90):
        physics_step(phys, Float32(1.0 / 60.0))
        _sync_transforms(world, phys)

    var pos = world.get[Position3D](cube).value()
    assert_true(pos.y > 0.45 and pos.y < 0.65)

    physics_world_destroy(phys, _free)
    print("MINIMAL_3D PASS | cube_y=", pos.y)
