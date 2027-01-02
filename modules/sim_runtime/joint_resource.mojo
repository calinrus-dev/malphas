"""ECS Joint component synchronization into a per-world PhysicsJointBank."""

from std.memory import OpaquePointer, Pointer
from std.sys import size_of
from ecs import World
from ecs.archetype import INVALID_ENTITY, entity_index, make_entity_id
from ecs.planar_meta import schema_hash_of
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import (
    ecs_get_typed, ecs_has_component, ecs_is_alive, ecs_register_resource, ecs_register_typed, ecs_set_typed,
)
from ecs.world_rotation import _parent_of
from ecs.world_storage import ecs_find_component_by_hash
from math.vec import Vec3f
from physics import (
    BODY_FLAG_ALIVE,
    INVALID_BODY,
    JOINT_DISTANCE,
    JOINT_HINGE,
    PhysicsJoint,
    PhysicsJointBank,
    PhysicsWorld,
    body_handle_make,
    physics_joint_add,
    physics_joint_bank_destroy,
    physics_joint_bank_grow,
    physics_joint_bank_init,
    physics_joint_remove,
    physics_joint_set_axis,
    physics_joint_set_cone,
    physics_joint_set_limits,
    physics_joint_set_motor,
    physics_joint_set_spring,
    physics_joint_travel,
)
from scene.gpu_slots import scene_resource
from scene.scene_components import JOINT_COMP_FLAG_ENABLED, Joint
from sim_runtime.physics_resource import sim_body_of

comptime RESOURCE_JOINT_BANK_HASH: UInt64 = 0x4D4C50484A4E5453  # "MLPHJNTS"
comptime FIRST_JOINTS: Int = 64  # Room of a new bank, at least. It grows with the scene


@fieldwise_init
struct JointBankHandle(Copyable, Movable):
    """The ECS resource that leads to the `SceneJoints` of a world."""

    var storage: Optional[OpaquePointer[MutUntrackedOrigin]]
    var bytes: UInt64
    var refused: Bool
    """The bank left out a joint or a part of it: a value is out of range, or there was no memory."""
    var reported: Bool
    """Whether `sim_joints_refused` has told the host."""

    @staticmethod
    def empty() -> Self:
        return Self(None, 0, False, False)


struct SceneJoints:
    """The joints of a world, and which entity each one belongs to. Its two tables follow it in memory."""

    var bank: PhysicsJointBank
    var owners: Pointer[UInt64, MutUntrackedOrigin]
    """Entity of each joint of the bank, or 0."""
    var slots: Pointer[UInt32, MutUntrackedOrigin]
    """Joint of each entity index. An old one can stay here, so only its owner tells whether it still counts."""

    def joint_of(self, entity: UInt64) -> Int32:
        """Index in the bank of the joint of a live entity, or -1."""
        var k = self.slots[unsafe_offset=Int(entity_index(entity))]
        return Int32(k) if self.owners[unsafe_offset=Int(k)] == entity else Int32(-1)

    def give(self, k: Int, entity: UInt64):
        """Makes joint `k` of the bank that of an entity."""
        self.owners[unsafe_offset=k] = entity
        self.slots[unsafe_offset=Int(entity_index(entity))] = UInt32(k)


def _alloc_of(ecs: World) -> AllocPagesFn:
    var addr = ecs.raw().alloc_fn_addr
    return Pointer(to=addr).unsafe_bitcast[AllocPagesFn]()[]


def _free_of(ecs: World) -> FreePagesFn:
    var addr = ecs.raw().free_fn_addr
    return Pointer(to=addr).unsafe_bitcast[FreePagesFn]()[]


def _ensure_joints(mut ecs: World, wanted: Int) -> Optional[Pointer[SceneJoints, MutUntrackedOrigin]]:
    """The joints of a world. The first call makes room for `wanted`, or returns None without memory."""
    var handle_opt = scene_resource[JointBankHandle](ecs, RESOURCE_JOINT_BANK_HASH)
    if not handle_opt:
        if ecs_register_resource(ecs.raw_mut(), RESOURCE_JOINT_BANK_HASH, size_of[JointBankHandle](), 8) < 0:
            return None
        handle_opt = scene_resource[JointBankHandle](ecs, RESOURCE_JOINT_BANK_HASH)
        if not handle_opt:
            return None
        handle_opt.value()[] = JointBankHandle.empty()
    ref handle = handle_opt.value()[]
    if not handle.storage:
        if ecs.raw().alloc_fn_addr == 0 or ecs.raw().free_fn_addr == 0:
            return None
        var alloc_fn = _alloc_of(ecs)
        var free_fn = _free_of(ecs)
        var entities = Int(ecs.raw().max_entities)
        var bytes = UInt64((size_of[SceneJoints]() + entities * (8 + 4) + 63) & ~63)
        var mem = alloc_fn(bytes, 64)
        if not mem:
            handle.refused = True
            return None
        var joints = mem.value().unsafe_bitcast[SceneJoints]()
        if physics_joint_bank_init(joints[].bank, alloc_fn, max(wanted, FIRST_JOINTS), 128, free_fn) != 0:
            free_fn(mem.value(), bytes)
            handle.refused = True
            return None
        joints[].owners = joints.unsafe_offset(1).unsafe_bitcast[UInt64]()
        joints[].slots = joints[].owners.unsafe_offset(entities).unsafe_bitcast[UInt32]()
        for i in range(entities):
            joints[].owners[unsafe_offset=i] = 0
            joints[].slots[unsafe_offset=i] = 0
        handle.storage = mem
        handle.bytes = bytes
    return handle.storage.value().unsafe_bitcast[SceneJoints]()


def _scene_joints(ecs: World) -> Optional[Pointer[SceneJoints, MutUntrackedOrigin]]:
    var handle_opt = scene_resource[JointBankHandle](ecs, RESOURCE_JOINT_BANK_HASH)
    if not handle_opt or not handle_opt.value()[].storage:
        return None
    return handle_opt.value()[].storage.value().unsafe_bitcast[SceneJoints]()


def _same_joint(j: PhysicsJoint, comp: Joint, body_a: UInt64, body_b: UInt64) -> Bool:
    var want_len = comp.rest_length if comp.rest_length > Float32(1e-6) else Float32(0.0)
    return (
        j.kind == comp.kind
        and j.body_a == body_a
        and j.body_b == body_b
        and j.anchor_ax == comp.anchor_ax
        and j.anchor_ay == comp.anchor_ay
        and j.anchor_az == comp.anchor_az
        and j.anchor_bx == comp.anchor_bx
        and j.anchor_by == comp.anchor_by
        and j.anchor_bz == comp.anchor_bz
        and j.rest_length == want_len
    )


def _drop_joint(mut physics: PhysicsWorld, mut joints: SceneJoints, k: Int):
    _ = physics_joint_remove(physics, joints.bank, Int32(k))
    joints.owners[unsafe_offset=k] = 0


def _joint_count(ecs: World, cid: Int) -> Int:
    """Number of entities with a `Joint`. The archetypes know it, so a world without joints pays nothing for its entities."""
    var count = 0
    if cid >= 0:
        for a in range(ecs.archetype_count()):
            ref arch = ecs.raw().archetypes()[unsafe_offset=a]
            if arch.mask256().has(cid):
                count += Int(arch.entity_count)
    return count


def _ground_body(physics: PhysicsWorld) -> UInt64:
    if physics.high_water > 0 and (physics.u32_col(physics.off_flags)[unsafe_offset=0] & BODY_FLAG_ALIVE) != 0:
        return body_handle_make(0, physics.u32_col(physics.off_gen)[unsafe_offset=0])
    return INVALID_BODY


def _resolve_body_a(ecs: World, physics: PhysicsWorld, eid: UInt64, comp: Joint) -> UInt64:
    if comp.target_entity != 0:
        return sim_body_of(physics, comp.target_entity)
    var parent = _parent_of(ecs.raw(), eid)
    if parent != INVALID_ENTITY:
        var pb = sim_body_of(physics, parent)
        if pb != INVALID_BODY:
            return pb
    return _ground_body(physics)


def sim_set_joint(mut ecs: World, entity: UInt64, joint: Joint) -> Bool:
    """Attaches or updates a `Joint` component on `entity`."""
    ref raw = ecs.raw_mut()
    if raw.alloc_fn_addr == 0 or raw.free_fn_addr == 0:
        return False
    var alloc_fn = _alloc_of(ecs)
    var free_fn = _free_of(ecs)
    var cid = ecs_find_component_by_hash(raw, schema_hash_of[Joint]())
    if cid < 0:
        cid = ecs_register_typed[Joint](raw, alloc_fn, free_fn)
    if cid < 0:
        return False
    return ecs_set_typed(raw, alloc_fn, free_fn, entity, cid, joint)


def sim_joint_travel(ecs: World, entity: UInt64) -> Float32:
    """Returns the current hinge angle or slider displacement for `entity`'s active joint, or 0."""
    var st = _scene_joints(ecs)
    if not st or not ecs_is_alive(ecs.raw(), entity):
        return Float32(0.0)
    return physics_joint_travel(st.value()[].bank, st.value()[].joint_of(entity))


def sim_sync_joints(
    mut ecs: World, mut physics: PhysicsWorld
) -> Optional[Pointer[PhysicsJointBank, MutUntrackedOrigin]]:
    """Brings the joint bank of the world in line with its `Joint` components. The bodies of a joint that changed wake up.

    Returns None while no entity has one, without a look at any entity.
    """
    var cid = ecs_find_component_by_hash(ecs.raw(), schema_hash_of[Joint]())
    var wanted = _joint_count(ecs, cid)
    var st = _scene_joints(ecs)
    if wanted == 0 and (not st or st.value()[].bank.joint_count == 0):
        return None
    if not st:
        st = _ensure_joints(ecs, wanted)
        if not st:
            return None
    ref joints = st.value()[]
    for k in range(joints.bank.joint_count):
        if not ecs_has_component(ecs.raw(), joints.owners[unsafe_offset=k], cid):
            _drop_joint(physics, joints, k)
    if wanted == 0:
        return None
    if wanted > joints.bank.joint_cap:
        _ = physics_joint_bank_grow(joints.bank, _alloc_of(ecs), _free_of(ecs), max(wanted, 2 * joints.bank.joint_cap))
    var refused = False
    var comp = Joint.fixed(0, Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 0.0, 0.0))
    for idx in range(1, Int(ecs.raw().next_entity_index)):
        var eid = make_entity_id(UInt32(idx), ecs.raw().generation_of(idx))
        if not ecs_has_component(ecs.raw(), eid, cid) or not ecs_get_typed[Joint](ecs.raw(), eid, cid, comp):
            continue
        var body_b = sim_body_of(physics, eid)
        var body_a = _resolve_body_a(ecs, physics, eid, comp)
        var axis = Vec3f(comp.axis_x, comp.axis_y, comp.axis_z)
        var k = joints.joint_of(eid)
        if k >= 0 and not _same_joint(joints.bank.joints()[unsafe_offset=Int(k)], comp, body_a, body_b):
            _drop_joint(physics, joints, Int(k))
            k = -1
        if k < 0:
            if body_a == INVALID_BODY or body_b == INVALID_BODY or body_a == body_b:
                continue
            k = physics_joint_add(
                joints.bank,
                comp.kind,
                body_a,
                body_b,
                Vec3f(comp.anchor_ax, comp.anchor_ay, comp.anchor_az),
                Vec3f(comp.anchor_bx, comp.anchor_by, comp.anchor_bz),
                comp.rest_length,
                comp.stiffness,
                comp.damping,
                axis,
            )
            if k < 0:
                refused = True
                continue
            joints.give(Int(k), eid)
        joints.bank.joints()[unsafe_offset=Int(k)].flags = UInt32(1) if (comp.flags & JOINT_COMP_FLAG_ENABLED) != 0 else UInt32(0)
        var taken = physics_joint_set_spring(joints.bank, k, comp.stiffness, comp.damping)
        if comp.kind >= JOINT_HINGE:
            taken &= physics_joint_set_axis(joints.bank, k, axis)
            taken &= physics_joint_set_limits(joints.bank, k, comp.low_limit, comp.high_limit)
            taken &= physics_joint_set_motor(joints.bank, k, comp.motor_speed, comp.motor_force)
        elif comp.kind == JOINT_DISTANCE and joints.bank.joints()[unsafe_offset=Int(k)].rest_length == 0.0:
            taken &= physics_joint_set_axis(joints.bank, k, axis)
            taken &= physics_joint_set_cone(joints.bank, k, max(comp.high_limit, Float32(0.0)))
        refused |= not taken
    if refused:
        scene_resource[JointBankHandle](ecs, RESOURCE_JOINT_BANK_HASH).value()[].refused = True
    return Pointer(to=joints.bank).unsafe_origin_cast[MutUntrackedOrigin]()


def sim_joints_refused(mut ecs: World) -> Bool:
    """Whether a joint does not act as its component says: a value is out of range, or there was no memory for it. True
    once per world, so that the host logs it once."""
    var found = scene_resource[JointBankHandle](ecs, RESOURCE_JOINT_BANK_HASH)
    if not found or not found.value()[].refused or found.value()[].reported:
        return False
    found.value()[].reported = True
    return True


def sim_joints_destroy(mut ecs: World, free_fn: FreePagesFn):
    """Destroys the world's PhysicsJointBank and frees its backing block."""
    var handle_opt = scene_resource[JointBankHandle](ecs, RESOURCE_JOINT_BANK_HASH)
    if not handle_opt:
        return
    ref handle = handle_opt.value()[]
    if handle.storage:
        var joints = handle.storage.value().unsafe_bitcast[SceneJoints]()
        physics_joint_bank_destroy(joints[].bank, free_fn)
        free_fn(handle.storage.value(), handle.bytes)
    handle = JointBankHandle.empty()
