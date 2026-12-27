"""Read access to the stepped physics world for project systems, as an ECS resource."""

from std.benchmark import keep
from ecs import Entity, World
from ecs.world import ecs_register_resource, ecs_set_resource
from ecs.world_storage import ecs_find_resource_by_hash
from physics import PhysicsWorld, physics_body_of
from scene.gpu_slots import scene_resource

comptime RESOURCE_PHYSICS_HASH: UInt64 = 0x4D4C504850485953  # "MLPHPHYS"


def sim_bind_physics_resource(mut ecs: World, physics: PhysicsWorld):
    """Publishes the address of `physics`. The host binds it before each project tick, since a restart replaces `ecs` and its resources."""
    var rid = ecs_find_resource_by_hash(ecs.raw(), RESOURCE_PHYSICS_HASH)
    if rid < 0:
        rid = ecs_register_resource(ecs.raw_mut(), RESOURCE_PHYSICS_HASH, 8, 8)
    var addr = UInt64(Int(Pointer(to=physics))) if physics.storage_ptr != 0 else UInt64(0)
    _ = ecs_set_resource(ecs.raw_mut(), rid, UInt64(Int(Pointer(to=addr))), 8)
    keep(addr)


def sim_physics(ref world: World) -> Optional[Pointer[PhysicsWorld, ImmAnyOrigin]]:
    """The physics world to sweep and overlap against during a project tick. None while physics is off."""
    var addr = scene_resource[UInt64](world, RESOURCE_PHYSICS_HASH)
    guard addr and addr.value()[] != 0 else:
        return None
    return Pointer[PhysicsWorld, ImmAnyOrigin](unsafe_from_address=Int(addr.value()[]))


def sim_body_of(physics: PhysicsWorld, entity: UInt64) -> UInt64:
    """Returns the host body of `entity`, or INVALID_BODY. Pass it as `ignore_body` to sweeps that start at the entity."""
    return physics_body_of(physics, entity)


def sim_body_of(physics: PhysicsWorld, entity: Entity) -> UInt64:
    return physics_body_of(physics, entity.raw())
