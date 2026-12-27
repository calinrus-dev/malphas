"""What the joint of an object holds on to, for the command bus and the Inspector."""

from ecs import Entity, World
from ecs.archetype import INVALID_ENTITY, make_entity_id
from ecs.world import ecs_frame, ecs_get_typed
from ecs.world_rotation import EntityFrame, _parent_of
from math.vec import Vec3f
from math.xform import Quat
from scene.scene_components import JOINT_COMP_DISTANCE, Joint, rhi_lookup_scene_comp_ids
from sim_runtime import sim_has_body, sim_set_joint

comptime JOINT_TARGET: Int = 2  # Index of `Joint.target_entity`, which commands write as the index of an entity


def joint_of(world: World, eid: UInt64) -> Optional[Joint]:
    var joint = Joint.fixed(0, Vec3f(0, 0, 0), Vec3f(0, 0, 0))
    if not ecs_get_typed[Joint](world.raw(), eid, rhi_lookup_scene_comp_ids(world).joint_cid, joint):
        return None
    return joint


def joint_holder(world: World, eid: UInt64, target: UInt64) -> UInt64:
    """The entity whose body a joint of `eid` holds on to, as Play resolves it. INVALID_ENTITY is the ground."""
    if target != 0:
        return target
    var parent = _parent_of(world.raw(), eid)
    return parent if parent != INVALID_ENTITY and sim_has_body(world, parent) else INVALID_ENTITY


def _holder_frame(world: World, eid: UInt64, target: UInt64) -> EntityFrame:
    """Where the other side of a joint stands. The ground stands at the origin, and so does an object that is gone."""
    var holder = joint_holder(world, eid, target)
    if not world.is_alive(Entity.from_raw(holder)):
        return EntityFrame.turned(Vec3f(0, 0, 0), Quat.identity())
    return ecs_frame(world.raw(), holder)


def hold_joint(mut world: World, eid: UInt64, var joint: Joint, target: UInt64) -> Bool:
    """Ties a joint to `target` where both objects stand now, so that Play does not start with a jerk. A distance joint
    keeps its length and its direction, or points up without one."""
    if target == eid or (target != 0 and not world.is_alive(Entity.from_raw(target))):
        return False
    var own = ecs_frame(world.raw(), eid)
    var at = own.at + own.turn.rotate_vec3(Vec3f(joint.anchor_bx, joint.anchor_by, joint.anchor_bz))
    if joint.kind == JOINT_COMP_DISTANCE and joint.rest_length > 0:
        var before = _holder_frame(world, eid, joint.target_entity)
        var way = before.at + before.turn.rotate_vec3(Vec3f(joint.anchor_ax, joint.anchor_ay, joint.anchor_az)) - at
        at = at + (way.normalized() if way.length() > 1e-4 else Vec3f(0, 1, 0)) * joint.rest_length
    var other = _holder_frame(world, eid, target)
    at = other.turn.conjugate().rotate_vec3(at - other.at)
    joint.target_entity = target
    joint.anchor_ax = at.x
    joint.anchor_ay = at.y
    joint.anchor_az = at.z
    return sim_set_joint(world, eid, joint)


def shift_joint(mut world: World, src: UInt64, copy: UInt64):
    """Moves the other anchor of a copied joint as far as the copy stands from `src`."""
    var found = joint_of(world, copy)
    if not found:
        return
    var joint = found.value()
    var moved = ecs_frame(world.raw(), copy).at - ecs_frame(world.raw(), src).at
    var by = _holder_frame(world, copy, joint.target_entity).turn.conjugate().rotate_vec3(moved)
    joint.anchor_ax += by.x
    joint.anchor_ay += by.y
    joint.anchor_az += by.z
    _ = sim_set_joint(world, copy, joint)


def write_joint_target(mut world: World, eid: UInt64, value: Float32) -> Bool:
    """Ties the joint of `eid` to the live entity with index `value`, or to its parent or the ground with 0."""
    var joint = joint_of(world, eid)
    var index = Int(value)
    if not joint or Float32(index) != value or index < 0 or index >= Int(world.raw().max_entities):
        return False
    var target = make_entity_id(UInt32(index), world.raw().generation_of(index)) if index != 0 else UInt64(0)
    return hold_joint(world, eid, joint.value(), target)
