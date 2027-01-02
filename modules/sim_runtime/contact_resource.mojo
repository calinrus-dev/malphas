"""The collision layers of the bodies, and the pairs that began to touch in the last physics step, as an ECS resource."""

from std.sys import size_of
from ecs import Entity, World
from ecs.planar_typed import ecs_get_planar_fast
from ecs.world import ecs_register_resource
from math.vec import Vec3f
from physics import PhysicsWorld, physics_set_layers
from scene.gpu_slots import scene_resource
from scene.scene_components import CollisionLayers

comptime RESOURCE_BODY_CONTACTS_HASH: UInt64 = 0x4D4C5048434F4E54  # "MLPHCONT"
comptime BODY_CONTACT_CAPACITY: Int = 64


@fieldwise_init
struct BodyContact(TrivialRegisterPassable):
    var a: Entity  # Not alive for the ground plane, or once an earlier system of the tick has removed it
    var b: Entity
    var point: Vec3f  # Center of the points that pushed
    var speed: Float32  # Change of speed of the lighter body, in m/s


struct BodyContacts(Copyable, Movable):
    """In the order of the solver, which the same steps repeat. A full list drops the weakest contact."""

    var count: Int
    var contacts: Array[BodyContact, BODY_CONTACT_CAPACITY]

    def __init__(out self):
        self.count = 0
        self.contacts = Array[BodyContact, BODY_CONTACT_CAPACITY](
            fill=BodyContact(Entity.INVALID, Entity.INVALID, Vec3f(0.0, 0.0, 0.0), 0.0)
        )

    def push(mut self, contact: BodyContact):
        if self.count < BODY_CONTACT_CAPACITY:
            self.contacts[self.count] = contact
            self.count += 1
            return
        var weakest = 0
        for i in range(1, BODY_CONTACT_CAPACITY):
            if self.contacts[i].speed < self.contacts[weakest].speed: weakest = i
        if contact.speed > self.contacts[weakest].speed: self.contacts[weakest] = contact


def _contacts(ref world: World) -> Optional[Pointer[BodyContacts, origin_of(world)]]:
    return scene_resource[BodyContacts](world, RESOURCE_BODY_CONTACTS_HASH)


def sim_clear_contacts(mut ecs: World):
    """Empties the list, or publishes one in a world without it. Each physics step starts with this."""
    if not _contacts(ecs):
        if ecs_register_resource(ecs.raw_mut(), RESOURCE_BODY_CONTACTS_HASH, size_of[BodyContacts]()) < 0: return  # No memory
        _contacts(ecs).value()[] = BodyContacts()
    _contacts(ecs).value()[].count = 0


def sim_push_contact(mut ecs: World, contact: BodyContact):
    var found = _contacts(ecs)
    if found: found.value()[].push(contact)


def sim_contacts(world: World) -> Span[BodyContact, origin_of(world)]:
    """The pairs of bodies that began to touch in the physics step of this tick, up to 64. What rests on something at the
    start of a scene begins to touch it in the first tick. Read them before a change to the world."""
    var found = _contacts(world)
    if not found: return Span[BodyContact, origin_of(world)]()
    ref list = found.value()[]
    return Span(unsafe_ptr=list.contacts.unsafe_ptr().unsafe_origin_cast[origin_of(world)](), length=list.count)


def sim_layer_body(mut physics: PhysicsWorld, world: World, layers_cid: Int, body: UInt64, entity: UInt64):
    """Puts a body in the `CollisionLayers` of its entity. Without them it is in layer 1 and touches all."""
    var own = ecs_get_planar_fast[CollisionLayers](world.raw(), entity, layers_cid).or_else(CollisionLayers.default())
    _ = physics_set_layers(physics, body, own.layers, own.mask)
