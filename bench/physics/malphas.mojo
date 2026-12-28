"""Malphas behind `backend.h`."""
from std.ffi import external_call
from std.memory import OpaquePointer
from std.sys import size_of
from math import Quat, Vec3f
from physics import (
    BODY_DYNAMIC, BODY_FLAG_CCD, BODY_STATIC, BodyDesc, DispatchJobsFn, JOINT_DISTANCE, PhysicsJointBank, PhysicsWorld,
    body_handle_make, physics_get_angular_velocity, physics_get_orientation, physics_get_position,
    physics_get_velocity, physics_joint_add, physics_joint_bank_destroy, physics_joint_bank_init,
    physics_set_angular_velocity, physics_set_orientation, physics_set_velocity, physics_spawn_body, physics_step,
    physics_world_destroy, physics_world_init,
)

comptime Address = OpaquePointer[MutUntrackedOrigin]


def _alloc(bytes: UInt64, alignment: UInt32) abi("C") -> Optional[Address]:
    var p = external_call["aligned_alloc", Int](Int(64), Int((bytes + 63) & ~63))
    if p == 0:
        return None
    return Address(unsafe_from_address=p)


def _free(ptr: Address, bytes: UInt64) abi("C") -> None:
    external_call["free", NoneType](ptr)


def _pool(function: UInt64, context: UInt64, items: UInt32, grain: UInt32) abi("C"):
    external_call["stolas_job_pool_dispatch", NoneType](function, context, items, grain)


@fieldwise_init
struct Scene(Movable):
    var world: PhysicsWorld
    var bank: PhysicsJointBank
    var step: Float32
    var threads: Int32


@fieldwise_init
struct WorldSetup(TrivialRegisterPassable):
    var bodies: Int32
    var joints: Int32
    var threads: Int32
    var effort: Int32
    var gravity: Float32
    var step: Float32


@fieldwise_init
struct BodyState(TrivialRegisterPassable):
    var position: Vec3f
    var rotation: Quat
    var velocity: Vec3f
    var spin: Vec3f


@fieldwise_init
struct BodySetup(TrivialRegisterPassable):
    var shape: Int32
    var fixed: Int32
    var fast: Int32
    var size: Vec3f
    var mass: Float32
    var friction: Float32
    var restitution: Float32
    var start: BodyState


comptime ScenePtr = Pointer[Scene, MutUntrackedOrigin]


def _body(scene: ScenePtr, index: Int32) -> UInt64:
    """Bodies take the slots of a fresh world in order."""
    return body_handle_make(UInt32(index), scene[].world.u32_col(scene[].world.off_gen)[unsafe_offset=Int(index)])


@export("phys_name")
def phys_name() abi("C") -> Int:
    comptime assert size_of[BodySetup]() == 88, "BodySetup of backend.h"
    return Int(StaticString("Malphas\0").unsafe_ptr())


@export("phys_create")
def phys_create(setup: Pointer[WorldSetup, ImmUntrackedOrigin]) abi("C") -> Optional[ScenePtr]:
    var s = setup[]
    var world = PhysicsWorld.empty()
    var bank = PhysicsJointBank.empty()
    if physics_world_init(world, _alloc, Int(s.bodies)) != 0 or physics_joint_bank_init(bank, _alloc, Int(s.joints)) != 0:
        return None
    world.gravity_y = -s.gravity
    world.sleep_delay_sec = 1e9
    if s.effort > 0:
        world.solver_substeps = Int(s.effort)
    if s.threads > 1:
        _ = external_call["stolas_job_pool_init_with_threads", Int32](UInt32(min(Int(s.threads), 16)))
    var at = ScenePtr(unsafe_from_address=external_call["aligned_alloc", Int](Int(64), Int((size_of[Scene]() + 63) & ~63)))
    at[] = Scene(world^, bank^, s.step, s.threads)
    return at


@export("phys_add_body")
def phys_add_body(scene: ScenePtr, body: Pointer[BodySetup, ImmUntrackedOrigin]) abi("C"):
    var b = body[]
    var size = Vec3f(b.size.x, b.size.x, b.size.x) if b.shape == 1 else b.size
    var shape = BodyDesc.dynamic_box(b.start.position, size)
    if b.shape == 1:
        shape = BodyDesc.dynamic_sphere(b.start.position, b.size.x)
    elif b.shape == 2:
        shape = BodyDesc.dynamic_capsule(b.start.position, b.size.x, b.size.y)
    shape.motion_type = BODY_STATIC if b.fixed != 0 else BODY_DYNAMIC
    shape.mass = b.mass
    shape.friction = b.friction
    shape.restitution = b.restitution
    shape.linear_damping = 0
    shape.angular_damping = 0
    ref world = scene[].world
    var handle = physics_spawn_body(world, shape)
    physics_set_orientation(world, handle, b.start.rotation)
    if b.fixed == 0:
        physics_set_velocity(world, handle, b.start.velocity)
        physics_set_angular_velocity(world, handle, b.start.spin)
    if b.fast != 0:
        world.u32_col(world.off_flags)[unsafe_offset=Int(handle & 0xFFFFFFFF)] |= BODY_FLAG_CCD


@export("phys_add_ball_joint")
def phys_add_ball_joint(scene: ScenePtr, a: Int32, b: Int32, anchor: Pointer[Vec3f, ImmUntrackedOrigin]) abi("C"):
    ref world = scene[].world
    var ends = [_body(scene, a), _body(scene, b)]
    var local = [Vec3f(0, 0, 0), Vec3f(0, 0, 0)]
    for i in range(2):
        var arm = anchor[] - physics_get_position(world, ends[i])
        local[i] = physics_get_orientation(world, ends[i]).conjugate().rotate_vec3(arm)
    _ = physics_joint_add(scene[].bank, JOINT_DISTANCE, ends[0], ends[1], local[0], local[1])


@export("phys_step")
def phys_step(scene: ScenePtr) abi("C"):
    var host: DispatchJobsFn = _pool
    var dispatch = Optional[DispatchJobsFn](host) if scene[].threads > 1 else Optional[DispatchJobsFn](None)
    physics_step(scene[].world, scene[].bank, scene[].step, dispatch)


@export("phys_read")
def phys_read(scene: ScenePtr, index: Int32, state: Pointer[BodyState, MutUntrackedOrigin]) abi("C"):
    var body = _body(scene, index)
    ref world = scene[].world
    state[] = BodyState(
        physics_get_position(world, body), physics_get_orientation(world, body),
        physics_get_velocity(world, body), physics_get_angular_velocity(world, body),
    )


@export("phys_destroy")
def phys_destroy(scene: ScenePtr) abi("C"):
    if scene[].threads > 1:
        external_call["stolas_job_pool_shutdown", NoneType]()
    physics_joint_bank_destroy(scene[].bank, _free)
    physics_world_destroy(scene[].world, _free)
    external_call["free", NoneType](scene)
