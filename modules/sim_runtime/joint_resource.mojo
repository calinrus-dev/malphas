"""ECS Joint component synchronization into a per-world PhysicsJointBank."""

from std.memory import OpaquePointer, Pointer
from std.sys import size_of
from abi.host import AllocPagesFn, FreePagesFn
from ecs import World
from ecs.archetype import INVALID_ENTITY, make_entity_id
from ecs.planar_meta import schema_hash_of
from ecs.world import EcsWorld, ecs_get_typed, ecs_register_resource, ecs_register_typed, ecs_set_typed
from ecs.world_rotation import _parent_of
from ecs.world_storage import ecs_find_component_by_hash
from math.vec import Vec3f
from physics import (
    BODY_FLAG_ALIVE,
    INVALID_BODY,
    JOINT_HINGE,
    PhysicsJoint,
    PhysicsJointBank,
    PhysicsWorld,
    body_handle_make,
    physics_joint_add,
    physics_joint_bank_destroy,
    physics_joint_bank_init,
    physics_joint_set_limits,
    physics_joint_set_motor,
    physics_joint_travel,
)
from scene.gpu_slots import scene_resource
from scene.scene_components import JOINT_COMP_FLAG_ENABLED, Joint
from sim_runtime.physics_resource import sim_body_of

comptime RESOURCE_JOINT_BANK_HASH: UInt64 = 0x4D4C50484A4E5453  # "MLPHJNTS"
comptime MAX_SCENE_JOINTS: Int = 64
comptime _SLOT_FREE_KIND: UInt32 = 0xFFFFFFFF


@fieldwise_init
struct _JointBankHandle(Copyable, Movable):
    var storage: Optional[OpaquePointer[MutUntrackedOrigin]]
    var bytes: UInt64

    @staticmethod
    def empty() -> Self:
        return Self(None, 0)


struct _SimJointState:
    var bank: PhysicsJointBank
    var owners: Array[UInt64, MAX_SCENE_JOINTS]
    var seen: Array[UInt8, MAX_SCENE_JOINTS]


def _alloc_of(ecs: EcsWorld) -> AllocPagesFn:
    var addr = ecs.alloc_fn_addr
    return Pointer(to=addr).unsafe_bitcast[AllocPagesFn]()[]


def _ensure_state(mut ecs: EcsWorld) -> Optional[Pointer[_SimJointState, MutUntrackedOrigin]]:
    var handle_opt = scene_resource[_JointBankHandle](ecs, RESOURCE_JOINT_BANK_HASH)
    if not handle_opt:
        if ecs_register_resource(ecs, RESOURCE_JOINT_BANK_HASH, size_of[_JointBankHandle](), 8) < 0:
            return None
        handle_opt = scene_resource[_JointBankHandle](ecs, RESOURCE_JOINT_BANK_HASH)
        if not handle_opt:
            return None
        handle_opt.value()[] = _JointBankHandle.empty()
    ref handle = handle_opt.value()[]
    if not handle.storage:
        if ecs.alloc_fn_addr == 0:
            return None
        var alloc_fn = _alloc_of(ecs)
        var bytes = UInt64((size_of[_SimJointState]() + 63) & ~63)
        var mem = alloc_fn(bytes, 64)
        if not mem:
            return None
        var state_ptr = mem.value().unsafe_bitcast[_SimJointState]()
        if physics_joint_bank_init(state_ptr[].bank, alloc_fn, MAX_SCENE_JOINTS, 128) != 0:
            var free_addr = ecs.free_fn_addr
            if free_addr != 0:
                Pointer(to=free_addr).unsafe_bitcast[FreePagesFn]()[] (mem.value(), bytes)
            return None
        for k in range(MAX_SCENE_JOINTS):
            state_ptr[].owners[k] = 0
        handle.storage = mem
        handle.bytes = bytes
    return handle.storage.value().unsafe_bitcast[_SimJointState]()


def _state_ptr(ecs: EcsWorld) -> Optional[Pointer[_SimJointState, MutUntrackedOrigin]]:
    var handle_opt = scene_resource[_JointBankHandle](ecs, RESOURCE_JOINT_BANK_HASH)
    if not handle_opt or not handle_opt.value()[].storage:
        return None
    return handle_opt.value()[].storage.value().unsafe_bitcast[_SimJointState]()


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


def _clear_slot(mut state: _SimJointState, k: Int):
    var js = state.bank.joints()
    js[unsafe_offset=k].kind = _SLOT_FREE_KIND
    js[unsafe_offset=k].flags = 0
    js[unsafe_offset=k].body_a = INVALID_BODY
    js[unsafe_offset=k].body_b = INVALID_BODY
    state.owners[k] = 0


def _ground_body(physics: PhysicsWorld) -> UInt64:
    if physics.high_water > 0 and (physics.u32_col(physics.off_flags)[unsafe_offset=0] & BODY_FLAG_ALIVE) != 0:
        return body_handle_make(0, physics.u32_col(physics.off_gen)[unsafe_offset=0])
    return INVALID_BODY


def _resolve_body_a(ecs: EcsWorld, physics: PhysicsWorld, eid: UInt64, comp: Joint) -> UInt64:
    if comp.target_entity != 0:
        return sim_body_of(physics, comp.target_entity)
    var parent = _parent_of(ecs, eid)
    if parent != INVALID_ENTITY:
        var pb = sim_body_of(physics, parent)
        if pb != INVALID_BODY:
            return pb
    return _ground_body(physics)


def sim_set_joint(mut ecs: EcsWorld, entity: UInt64, joint: Joint) -> Bool:
    """Attaches or updates a `Joint` component on `entity`."""
    if ecs.alloc_fn_addr == 0 or ecs.free_fn_addr == 0:
        return False
    var alloc_fn = _alloc_of(ecs)
    var free_addr = ecs.free_fn_addr
    var free_fn = Pointer(to=free_addr).unsafe_bitcast[FreePagesFn]()[]
    var cid = ecs_find_component_by_hash(ecs, schema_hash_of[Joint]())
    if cid < 0:
        cid = ecs_register_typed[Joint](ecs, alloc_fn, free_fn)
    if cid < 0:
        return False
    return ecs_set_typed(ecs, alloc_fn, free_fn, entity, cid, joint)


def sim_set_joint(mut world: World, entity: UInt64, joint: Joint) -> Bool:
    return sim_set_joint(world.raw_mut(), entity, joint)


def sim_joint_travel(ecs: EcsWorld, entity: UInt64) -> Float32:
    """Returns the current hinge angle or slider displacement for `entity`'s active joint, or 0."""
    var st = _state_ptr(ecs)
    if not st:
        return Float32(0.0)
    ref state = st.value()[]
    for k in range(MAX_SCENE_JOINTS):
        if state.owners[k] == entity:
            return physics_joint_travel(state.bank, Int32(k))
    return Float32(0.0)


def sim_joint_travel(world: World, entity: UInt64) -> Float32:
    return sim_joint_travel(world.raw(), entity)


def sim_sync_joints(
    mut ecs: EcsWorld, physics: PhysicsWorld
) -> Optional[Pointer[PhysicsJointBank, MutUntrackedOrigin]]:
    """Synchronizes ECS `Joint` components into the world's `PhysicsJointBank`."""
    var jcid = ecs_find_component_by_hash(ecs, schema_hash_of[Joint]())
    if jcid < 0 and not _state_ptr(ecs):
        return None
    var st = _state_ptr(ecs)
    var has_any = False
    if jcid >= 0:
        var probe = Joint.fixed(0, Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 0.0, 0.0))
        for idx in range(1, Int(ecs.next_entity_index)):
            var rec = ecs.entities()[unsafe_offset=idx]
            if not rec.is_alive() or rec.slab_ptr == 0:
                continue
            var eid = make_entity_id(UInt32(idx), ecs.generation_of(idx))
            if ecs_get_typed[Joint](ecs, eid, jcid, probe):
                has_any = True
                break
    if not has_any and not st:
        return None
    if not st:
        st = _ensure_state(ecs)
        if not st:
            return None
    ref state = st.value()[]
    for k in range(MAX_SCENE_JOINTS):
        state.seen[k] = 0
    if jcid >= 0:
        for idx in range(1, Int(ecs.next_entity_index)):
            var rec = ecs.entities()[unsafe_offset=idx]
            if not rec.is_alive() or rec.slab_ptr == 0:
                continue
            var eid = make_entity_id(UInt32(idx), ecs.generation_of(idx))
            var comp = Joint.fixed(0, Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 0.0, 0.0))
            if not ecs_get_typed[Joint](ecs, eid, jcid, comp):
                continue
            var body_b = sim_body_of(physics, eid)
            var body_a = _resolve_body_a(ecs, physics, eid, comp)
            if body_a == INVALID_BODY or body_b == INVALID_BODY or body_a == body_b:
                continue
            var slot = -1
            for k in range(MAX_SCENE_JOINTS):
                if state.owners[k] == eid:
                    slot = k
                    break
            if slot >= 0:
                var existing = state.bank.joints()[unsafe_offset=slot]
                if not _same_joint(existing, comp, body_a, body_b):
                    _clear_slot(state, slot)
                    slot = -1
            if slot < 0:
                var added = physics_joint_add(
                    state.bank,
                    comp.kind,
                    body_a,
                    body_b,
                    Vec3f(comp.anchor_ax, comp.anchor_ay, comp.anchor_az),
                    Vec3f(comp.anchor_bx, comp.anchor_by, comp.anchor_bz),
                    comp.rest_length,
                    comp.stiffness,
                    comp.damping,
                    Vec3f(comp.axis_x, comp.axis_y, comp.axis_z),
                )
                if added < 0 or Int(added) >= MAX_SCENE_JOINTS:
                    continue
                slot = Int(added)
                state.owners[slot] = eid
            state.seen[slot] = 1
            state.bank.joints()[unsafe_offset=slot].flags = UInt32(1) if (comp.flags & JOINT_COMP_FLAG_ENABLED) != 0 else UInt32(0)
            if comp.kind >= JOINT_HINGE:
                _ = physics_joint_set_limits(state.bank, Int32(slot), comp.low_limit, comp.high_limit)
                _ = physics_joint_set_motor(state.bank, Int32(slot), comp.motor_speed, comp.motor_force)
    for k in range(MAX_SCENE_JOINTS):
        if state.owners[k] != 0 and state.seen[k] == 0:
            _clear_slot(state, k)
    return Pointer(to=state.bank).unsafe_origin_cast[MutUntrackedOrigin]()


def sim_joints_destroy(mut ecs: EcsWorld, free_fn: FreePagesFn):
    """Destroys the world's PhysicsJointBank and frees its backing block."""
    var handle_opt = scene_resource[_JointBankHandle](ecs, RESOURCE_JOINT_BANK_HASH)
    if not handle_opt:
        return
    ref handle = handle_opt.value()[]
    if handle.storage:
        var state_ptr = handle.storage.value().unsafe_bitcast[_SimJointState]()
        physics_joint_bank_destroy(state_ptr[].bank, free_fn)
        free_fn(handle.storage.value(), handle.bytes)
    handle = _JointBankHandle.empty()
