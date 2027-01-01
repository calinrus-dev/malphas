"""Impulses and velocities that a project system gives to bodies, as an ECS resource. The next physics step applies them."""

from std.math import isfinite
from std.sys import size_of
from ecs import Entity, World
from ecs.world import ecs_has_component, ecs_register_resource
from math.vec import Vec3f
from physics import PhysicsWorld, physics_apply_impulse, physics_set_velocity
from scene.gpu_slots import scene_resource
from sim_runtime.physics_resource import sim_body_of

comptime RESOURCE_MOTIONS_HASH: UInt64 = 0x4D4C50484D4F544E  # "MLPHMOTN"
comptime MOTION_CAPACITY: Int = 128
comptime _VELOCITY_ID: Int = 1  # Component of COMP_VELOCITY


enum MotionKind(TrivialRegisterPassable, Equatable):
    case impulse   # N s, added to the momentum of the body
    case velocity  # m/s, in place of the velocity of the body


@fieldwise_init
struct BodyMotion(TrivialRegisterPassable):
    var entity: UInt64
    var x: Float32
    var y: Float32
    var z: Float32
    var kind: MotionKind


struct MotionQueue(Copyable, Movable):
    """Motions that wait for the next physics step, in order."""

    var count: Int
    var dropped: Int
    """Motions that did not fit, since the world was created."""
    var reported: Bool
    """Whether `sim_motions_overflowed` has told the host."""
    var motions: Array[BodyMotion, MOTION_CAPACITY]

    def __init__(out self):
        self.count = 0
        self.dropped = 0
        self.reported = False
        self.motions = Array[BodyMotion, MOTION_CAPACITY](fill=BodyMotion(0, 0.0, 0.0, 0.0, MotionKind.impulse))

    def push(mut self, motion: BodyMotion) -> Bool:
        """Returns False when the queue is full."""
        if self.count >= MOTION_CAPACITY:
            self.dropped += 1
            return False
        self.motions[self.count] = motion
        self.count += 1
        return True


def sim_bind_motion_resource(mut ecs: World):
    """Publishes an empty queue in a world without one. `sim_tick_project_systems` binds it before each tick."""
    if not sim_motions(ecs):
        if ecs_register_resource(ecs.raw_mut(), RESOURCE_MOTIONS_HASH, size_of[MotionQueue]()) < 0: return  # No memory
        sim_motions(ecs).value()[] = MotionQueue()


def sim_motions(ref world: World) -> Optional[Pointer[MotionQueue, origin_of(world)]]:
    """The motions queued so far. None before the first project tick."""
    return scene_resource[MotionQueue](world, RESOURCE_MOTIONS_HASH)


def sim_apply_impulse(mut world: World, entity: UInt64, impulse: Vec3f) -> Bool:
    """Pushes an object with Velocity through its center of mass, by an impulse in N s along the axes of the world.

    The next physics step applies it and wakes the body. Returns False when the queue is full, the entity has no
    Velocity or the impulse is not finite.
    """
    return _queue_motion(world, entity, impulse, MotionKind.impulse)


def sim_apply_impulse(mut world: World, entity: Entity, impulse: Vec3f) -> Bool:
    return sim_apply_impulse(world, entity.raw(), impulse)


def sim_set_velocity(mut world: World, entity: UInt64, velocity: Vec3f) -> Bool:
    """Replaces the linear velocity of an object with Velocity, in m/s. Otherwise as `sim_apply_impulse`.

    A value written to the Velocity component does not move a body that exists: each step writes the component from it.
    """
    return _queue_motion(world, entity, velocity, MotionKind.velocity)


def sim_set_velocity(mut world: World, entity: Entity, velocity: Vec3f) -> Bool:
    return sim_set_velocity(world, entity.raw(), velocity)


def _queue_motion(mut world: World, entity: UInt64, value: Vec3f, kind: MotionKind) -> Bool:
    var queue = sim_motions(world)
    guard queue and ecs_has_component(world.raw(), entity, _VELOCITY_ID) and isfinite(value.x + value.y + value.z) else:
        return False
    return queue.value()[].push(BodyMotion(entity, value.x, value.y, value.z, kind))


def sim_drain_motions(mut ecs: World, mut physics: PhysicsWorld):
    """Applies the queued motions in order and empties the queue. One whose entity has no body by now does nothing."""
    var found = sim_motions(ecs)
    if not found:
        return
    ref queue = found.value()[]
    for i in range(queue.count):
        var motion = queue.motions[i]
        var body = sim_body_of(physics, motion.entity)
        var value = Vec3f(motion.x, motion.y, motion.z)
        match motion.kind:
            case MotionKind.impulse: physics_apply_impulse(physics, body, value)
            case MotionKind.velocity: physics_set_velocity(physics, body, value)
    queue.count = 0


def sim_motions_overflowed(mut ecs: World) -> Bool:
    """Whether the queue has dropped a motion. True once per world, so that the host logs it once."""
    var found = sim_motions(ecs)
    if not found or found.value()[].dropped == 0 or found.value()[].reported:
        return False
    found.value()[].reported = True
    return True
