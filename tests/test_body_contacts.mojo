"""What a project sets and reads of its bodies: collision layers, the contacts of a tick and the cone of a ball joint."""

from std.ffi import external_call
from std.math import cos
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true

from audio import MalphasAudioWorld
from ecs import Entity, World
from ecs.archetype import INVALID_ENTITY
from ecs.slab import COMP_DISABLED, COMP_RENDER, COMP_TRANSFORM, COMP_VELOCITY, COMP_WORLD
from ecs.world import ecs_spawn_archetype
from math import Vec3f
from physics import PhysicsWorld, physics_apply_impulse, physics_get_position, physics_world_destroy
from scene.scene_components import COLLIDER_BOX, Collider, Joint, rhi_register_scene_components
from scene.scene_runtime import scene_world_init
from sim_runtime import (
    BODY_CONTACT_CAPACITY, FIXED_DT, BodyContact, BodyContacts, CollisionLayers, sim_body_of, sim_build_physics, sim_contacts,
    sim_joints_refused, sim_step_physics_with_audio, sim_world_destroy,
)

comptime SCRATCH: UInt64 = 4096


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(max(align, UInt32(64))), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


struct Room(Movable):
    """A world over the ground plane at y = 0."""

    var world: World
    var physics: PhysicsWorld
    var audio: MalphasAudioWorld
    var scratch: OpaquePointer[MutUntrackedOrigin]

    def __init__(out self) raises:
        self.world = World.empty()
        assert_equal(scene_world_init(self.world, _alloc, 1, 256, _free), Int32(0))
        _ = rhi_register_scene_components(self.world, _alloc, _free)
        self.physics = PhysicsWorld.empty()
        self.audio = MalphasAudioWorld.empty()
        self.scratch = _alloc(SCRATCH, 64).value()
        _ = self.box(Vec3f(0.0, 0.0, 0.0), Vec3f(1.0, 1.0, 1.0), COMP_DISABLED)  # The root

    def box(mut self, at: Vec3f, size: Vec3f, mask: UInt64 = 0) raises -> Entity:
        """It does not bounce. One with COMP_VELOCITY falls."""
        var made = Entity.from_raw(ecs_spawn_archetype(
            self.world.raw_mut(), _alloc, _free, COMP_TRANSFORM | COMP_WORLD | COMP_RENDER | mask, 0, INVALID_ENTITY,
            at.x, at.y, at.z, 0, 0, 0, size.x, size.y, size.z,
        ))
        assert_true(self.world.insert(made, Collider(COLLIDER_BOX, 1, 1, 1, 0.6, 0.0, 1.0)))
        return made

    def start(mut self) raises:
        assert_true(sim_build_physics(self.physics, self.world, _alloc, _free))

    def tick(mut self, count: Int = 1):
        for _ in range(count):
            _ = sim_step_physics_with_audio(
                self.world, self.physics, self.audio, UInt64(Int(self.scratch)), SCRATCH, FIXED_DT)

    def height(self, entity: Entity) -> Float32:
        return physics_get_position(self.physics, sim_body_of(self.physics, entity)).y

    def close(deinit self):
        physics_world_destroy(self.physics, _free)
        sim_world_destroy(self.world, _free)
        _free(self.scratch, SCRATCH)


def test_layers_decide_what_a_body_falls_through() raises:
    var room = Room()
    var cube = Vec3f(0.5, 0.5, 0.5)
    var shelf = room.box(Vec3f(0.0, 2.0, 0.0), Vec3f(4.0, 0.5, 4.0))
    var plain = room.box(Vec3f(-1.0, 3.0, 0.0), cube, COMP_VELOCITY)
    var ghost = room.box(Vec3f(1.0, 3.0, 0.0), cube, COMP_VELOCITY)
    assert_true(room.world.insert(shelf, CollisionLayers(1, ~UInt32(2))))
    assert_true(room.world.insert(ghost, CollisionLayers(2, ~UInt32(0))))
    room.start()
    room.tick(120)
    assert_almost_equal(room.height(plain), Float32(2.5), atol=0.02)
    assert_almost_equal(room.height(ghost), Float32(0.25), atol=0.02)

    # A change acts in the next step and wakes what it was holding. Without the component, a body is in layer 1 again.
    assert_true(room.world.insert(shelf, CollisionLayers(1, ~UInt32(1))))
    room.tick(120)
    assert_almost_equal(room.height(plain), Float32(0.25), atol=0.02)
    assert_true(room.world.remove[CollisionLayers](shelf))
    var late = room.box(Vec3f(-1.0, 3.0, 0.0), cube, COMP_VELOCITY)
    room.tick(120)
    assert_almost_equal(room.height(late), Float32(2.5), atol=0.02)
    room^.close()


def test_contacts_tell_who_met_where_and_how_hard() raises:
    var room = Room()
    assert_equal(len(sim_contacts(room.world)), 0)
    var block = room.box(Vec3f(3.0, 1.25, 0.0), Vec3f(0.5, 0.5, 0.5), COMP_VELOCITY)
    room.start()
    var landed = -1
    for tick in range(120):
        room.tick()
        for contact in sim_contacts(room.world):
            if landed >= 0: continue
            landed = tick
            assert_true(contact.a == block or contact.b == block)
            assert_false(room.world.is_alive(contact.a) and room.world.is_alive(contact.b))  # The ground has no entity.
            assert_almost_equal(contact.point.x, Float32(3.0), atol=0.3)
            assert_almost_equal(contact.point.y, Float32(0.0), atol=0.1)
            assert_almost_equal(contact.speed, Float32(4.43), atol=0.5)  # sqrt(2 g h) after 1 m
        if tick >= 90: assert_equal(len(sim_contacts(room.world)), 0)  # It rests.
    assert_true(24 <= landed <= 30, String("landed in tick ", landed))  # 0.45 s
    room^.close()


def test_a_full_list_drops_the_weakest_contact() raises:
    var list = BodyContacts()
    for i in range(BODY_CONTACT_CAPACITY + 1):
        list.push(BodyContact(Entity.INVALID, Entity.INVALID, Vec3f(0.0, 0.0, 0.0), Float32(i)))
    list.push(BodyContact(Entity.INVALID, Entity.INVALID, Vec3f(0.0, 0.0, 0.0), 0.5))
    assert_equal(list.count, BODY_CONTACT_CAPACITY)
    var least = Float32.max
    for i in range(list.count): least = min(least, list.contacts[i].speed)
    assert_equal(least, Float32(1.0))


def test_high_limit_is_the_cone_of_a_ball_joint() raises:
    for limit in [Float32(0.6), Float32(-1.0)]:
        var room = Room()
        var post = room.box(Vec3f(0.0, 3.0, 0.0), Vec3f(0.1, 0.1, 0.1))
        var limb = room.box(Vec3f(0.0, 3.5, 0.0), Vec3f(0.1, 1.0, 0.1), COMP_VELOCITY)
        var joint = Joint.distance(post.raw(), Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, -0.5, 0.0), 0.0)
        joint.axis_y = 1.0; joint.axis_z = 0.0
        joint.high_limit = limit
        assert_true(room.world.insert(limb, joint))
        room.start()
        physics_apply_impulse(room.physics, sim_body_of(room.physics, limb), Vec3f(0.5, 0.0, 0.2))
        var lowest = Float32(4.0)
        for _ in range(300):
            room.tick()
            lowest = min(lowest, room.height(limb))
        assert_false(sim_joints_refused(room.world))
        if limit > 0.0:
            assert_almost_equal(lowest, 3.0 + 0.5 * cos(limit), atol=0.02)
        else:
            assert_true(lowest < 2.6, String("the limb hangs at ", lowest))
        room^.close()


def test_a_ball_joint_takes_another_axis_during_play() raises:
    var room = Room()
    var post = room.box(Vec3f(0.0, 3.0, 0.0), Vec3f(0.1, 0.1, 0.1))
    var limb = room.box(Vec3f(0.0, 3.5, 0.0), Vec3f(0.1, 1.0, 0.1), COMP_VELOCITY)
    var joint = Joint.distance(post.raw(), Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, -0.5, 0.0), 0.0)
    joint.axis_y = 1.0; joint.axis_z = 0.0
    joint.high_limit = 0.3
    assert_true(room.world.insert(limb, joint))
    room.start()
    physics_apply_impulse(room.physics, sim_body_of(room.physics, limb), Vec3f(0.0, 0.0, 0.3))
    room.tick(120)
    assert_true(room.height(limb) > 3.45)
    joint.axis_x = 1.0; joint.axis_y = 0.0
    assert_true(room.world.insert(limb, joint))
    var lowest = Float32(4.0)
    for _ in range(240):
        room.tick()
        lowest = min(lowest, room.height(limb))
    assert_true(lowest < 2.6, String("the limb stays at ", lowest))
    assert_false(sim_joints_refused(room.world))
    room^.close()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
