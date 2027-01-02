"""Hands the bodies with a `RagdollBone` to the pose of the animated object that they belong to, in each tick."""

from std.math import atan2
from std.sys import size_of
from anim_runtime.skin_instances import skin_runtime_hand_over, skin_runtime_pose
from anim_runtime.skin_ragdoll import skin_ragdolls_drive
from anim_runtime.skin_runtime import SkinRuntime, _slots, skin_runtime_ragdolls
from ecs import Entity, World
from ecs.archetype import INVALID_ENTITY
from ecs.planar_meta import schema_hash_of
from ecs.planar_typed import ecs_get_planar_fast
from ecs.world_rotation import _parent_of, ecs_frame, ecs_has_component
from ecs.world_storage import ecs_find_component_by_hash, ecs_register_resource
from math.vec import Vec3f
from physics import BODY_FLAG_ALIVE, SHAPE_HULL, PhysicsWorld
from physics.hull_bodies import body_hull
from physics.world import body_quat, load_vec3
from scene.gpu_slots import scene_resource
from scene.scene_animation import RagdollBone
from scene.scene_components import SceneAnimator


def sim_ragdoll_pose(world: World, entity: Entity, mut at: Vec3f, mut yaw: Float32) -> Bool:
    """Reads the world position and yaw of a live `entity` for spawning a ragdoll in its place. False if dead."""
    if not world.is_alive(entity):
        return False
    var stood = ecs_frame(world.raw(), entity.raw())
    at = stood.at
    yaw = 2.0 * atan2(stood.turn.y, stood.turn.w)
    return True


comptime RESOURCE_POSE_HANDOVERS_HASH: UInt64 = 0x4D4C5048484E4456  # "MLPHHNDV"
comptime POSE_HANDOVER_CAPACITY: Int = 4


@fieldwise_init
struct PoseHandover(TrivialRegisterPassable):
    var dead: UInt64
    var heir: UInt64


struct PoseHandovers(Copyable, Movable):
    """Poses that change their object at the end of this tick."""

    var count: Int
    var pairs: Array[PoseHandover, POSE_HANDOVER_CAPACITY]

    def __init__(out self):
        self.count = 0
        self.pairs = Array[PoseHandover, POSE_HANDOVER_CAPACITY](fill=PoseHandover(INVALID_ENTITY, INVALID_ENTITY))


def _handovers(ref world: World) -> Optional[Pointer[PoseHandovers, origin_of(world)]]:
    return scene_resource[PoseHandovers](world, RESOURCE_POSE_HANDOVERS_HASH)


def sim_hand_pose(mut world: World, dead: Entity, heir: Entity) -> Bool:
    """Lets the animated object `heir`, created in this tick, go on from the pose of `dead`, which this tick removes. It then
    fades to its own clip. False when 4 of them wait already."""
    if not _handovers(world):
        if ecs_register_resource(world.raw_mut(), RESOURCE_POSE_HANDOVERS_HASH, size_of[PoseHandovers]()) < 0: return False
        _handovers(world).value()[] = PoseHandovers()
    ref queue = _handovers(world).value()[]
    if queue.count == POSE_HANDOVER_CAPACITY: return False
    queue.pairs[queue.count] = PoseHandover(dead.raw(), heir.raw())
    queue.count += 1
    return True


def sim_drain_handovers(mut world: World, mut skin: SkinRuntime):
    var found = _handovers(world)
    if not found: return
    ref queue = found.value()[]
    for i in range(queue.count): skin_runtime_hand_over(skin, queue.pairs[i].dead, queue.pairs[i].heir)
    queue.count = 0


def sim_ragdoll_owner(world: World, entity: UInt64) -> UInt64:
    """The object whose bones a `RagdollBone` on `entity` can drive: the nearest one with a `SceneAnimator`, from itself
    up, or INVALID_ENTITY."""
    var animator_cid = ecs_find_component_by_hash(world.raw(), schema_hash_of[SceneAnimator]())
    var owner = entity
    while owner != INVALID_ENTITY and not ecs_has_component(world.raw(), owner, animator_cid):
        owner = _parent_of(world.raw(), owner)
    return owner


def sim_sync_ragdolls(world: World, physics: PhysicsWorld, mut skin: SkinRuntime):
    """Takes the bodies as the last step left them. An entity that hangs from another body only shows its yaw, so its own
    transform would not do. Call it once per tick, after the animated objects have their poses."""
    if skin.block_ptr == 0: return
    var ragdolls = skin_runtime_ragdolls(skin)
    for i in range(len(ragdolls)):
        if ragdolls[i].owner != INVALID_ENTITY: ragdolls[i].begin_tick()

    ref raw = world.raw()
    var cid = ecs_find_component_by_hash(raw, schema_hash_of[RagdollBone]())
    var used = False
    for a in range(world.archetype_count()):
        ref arch = raw.archetypes()[unsafe_offset=a]
        used |= cid >= 0 and arch.entity_count != 0 and arch.mask256().has(cid)
    for b in range(physics.high_water if used and physics.storage_ptr != 0 else 0):
        if (physics.u32_col(physics.off_flags)[unsafe_offset=b] & BODY_FLAG_ALIVE) == 0: continue
        var eid = physics.u64_col(physics.off_entity)[unsafe_offset=b]
        var bone = ecs_get_planar_fast[RagdollBone](raw, eid, cid)
        if not bone or not (bone.value().weight > 0.0): continue  # NaN too
        var owner = sim_ragdoll_owner(world, eid)
        if owner == INVALID_ENTITY: continue
        var at = load_vec3(physics, physics.off_px, physics.off_py, physics.off_pz, b)
        var turn = body_quat(physics, b)
        if physics.u32_col(physics.off_shape)[unsafe_offset=b] == SHAPE_HULL:  # Its body has the axes of its inertia.
            if physics.u64_col(physics.off_hull)[unsafe_offset=b] == 0: continue  # Restored snapshot before geometry rebinds
            ref hull = body_hull(physics, b)[]
            turn = turn.mul(hull.turn.conjugate())
            at = at - turn.rotate_vec3(hull.center)
        skin_ragdolls_drive(ragdolls, owner, ecs_frame(raw, owner), bone.value(), at, turn)

    for i in range(len(ragdolls)):
        var owner = ragdolls[i].owner
        if owner == INVALID_ENTITY: continue
        var pose = skin_runtime_pose(skin, owner)
        if pose >= 0: _slots(skin)[pose].pose_dirty = 1  # Also after the last body, to show the clip again
        if not ragdolls[i].driven: ragdolls[i].owner = INVALID_ENTITY
