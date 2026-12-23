"""Scene-level camera, simulation clock, and root-entity state stored as an ECS Resource."""

from std.sys import size_of
from ecs.archetype import INVALID_ENTITY, WorldHookFn
from ecs.world import (
    EcsWorld,
    ecs_get_resource,
    ecs_register_resource,
    ecs_register_world_hook,
)

comptime SCENE_STATE_RESOURCE_HASH: UInt64 = 0x5343454E45535431  # "SCENEST1"
comptime CAM_DIST_MAX: Float32 = 250.0  # the far plane in renderer.planner lies beyond it


@fieldwise_init
struct SceneState(Copyable, Movable, TrivialRegisterPassable):
    """48-byte ECS Resource holding engine viewport camera, simulation clock, and scene root."""

    var root_entity_id: UInt64
    var sim_running: UInt32
    var pad0: UInt32
    var sim_time: Float32
    var cam_yaw: Float32
    var cam_pitch: Float32
    var cam_dist: Float32
    var cam_target_x: Float32
    var cam_target_y: Float32
    var cam_target_z: Float32
    var pad1: Float32

    @staticmethod
    @always_inline
    def default(sim_running: UInt32 = 0) -> Self:
        return Self(
            INVALID_ENTITY,
            sim_running,
            0,
            Float32(0.0),
            Float32(-0.22),
            Float32(0.17),
            Float32(6.70),
            Float32(0.08),
            Float32(1.06),
            Float32(-0.35),
            Float32(0.0),
        )


def _find_scene_state_rid(world: EcsWorld) -> Int:
    if world.archetypes_ptr == 0:
        return -1
    var slots = world.resources()
    for i in range(Int(world.resource_count)):
        var s = slots[unsafe_offset=i]
        if s.active != 0 and s.type_hash == SCENE_STATE_RESOURCE_HASH:
            return i
    return -1


def scene_state_on_reset(world_addr: UInt64, aux_addr: UInt64) abi("C"):
    """Clears scene root handle on ecs_world_reset while preserving camera and simulation clock."""
    _ = aux_addr
    if world_addr == 0:
        return
    var wp = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(world_addr))
    var rid = _find_scene_state_rid(wp[])
    if rid < 0:
        return
    var addr = ecs_get_resource(wp[], rid)
    if addr != 0:
        Pointer[SceneState, MutUntrackedOrigin](unsafe_from_address=Int(addr))[].root_entity_id = INVALID_ENTITY


def scene_state_bind_hooks(mut world: EcsWorld):
    """Points the SceneState reset hook at this core image (idempotent)."""
    var reset_fn: WorldHookFn = scene_state_on_reset
    var reset_addr = Pointer(to=reset_fn).unsafe_bitcast[UInt64]()[]
    _ = ecs_register_world_hook(world, SCENE_STATE_RESOURCE_HASH, reset_addr, 0, 0)


def _ensure_scene_state_rid(mut world: EcsWorld, default_sim_running: UInt32 = 0) -> Int:
    var rid = _find_scene_state_rid(world)
    if rid >= 0:
        return rid
    if world.archetypes_ptr == 0:
        return -1
    rid = ecs_register_resource(world, SCENE_STATE_RESOURCE_HASH, size_of[SceneState](), 8)
    if rid >= 0:
        var addr = ecs_get_resource(world, rid)
        if addr != 0:
            Pointer[SceneState, MutUntrackedOrigin](unsafe_from_address=Int(addr))[] = SceneState.default(
                default_sim_running
            )
            world.resources()[unsafe_offset=rid].changed_epoch = world.change_epoch
        scene_state_bind_hooks(world)
    return rid


def scene_state_init(mut world: EcsWorld, sim_running: UInt32 = 0) -> Bool:
    """Idempotently registers SceneState resource on world and sets its simulation running flag."""
    var rid = _ensure_scene_state_rid(world, sim_running)
    if rid < 0:
        return False
    var addr = ecs_get_resource(world, rid)
    if addr == 0:
        return False
    var ptr = Pointer[SceneState, MutUntrackedOrigin](unsafe_from_address=Int(addr))
    ptr[].sim_running = sim_running
    return True


def scene_state_get(world: EcsWorld) -> SceneState:
    """Returns the world's SceneState resource value, or SceneState.default() if unregistered."""
    var rid = _find_scene_state_rid(world)
    if rid < 0:
        return SceneState.default()
    var addr = ecs_get_resource(world, rid)
    if addr == 0:
        return SceneState.default()
    return Pointer[SceneState, ImmAnyOrigin](unsafe_from_address=Int(addr))[]


def scene_state_set(mut world: EcsWorld, state: SceneState):
    """Writes SceneState into the world's ECS resource arena (auto-registering if absent)."""
    var rid = _ensure_scene_state_rid(world, state.sim_running)
    if rid < 0:
        return
    var addr = ecs_get_resource(world, rid)
    if addr != 0:
        Pointer[SceneState, MutUntrackedOrigin](unsafe_from_address=Int(addr))[] = state
        world.resources()[unsafe_offset=rid].changed_epoch = world.change_epoch


def scene_copy_state(src: EcsWorld, mut dst: EcsWorld):
    """Copies camera, simulation clock, and root entity state from src world to dst world."""
    scene_state_set(dst, scene_state_get(src))


def scene_root(world: EcsWorld) -> UInt64:
    return scene_state_get(world).root_entity_id


def scene_set_root(mut world: EcsWorld, root: UInt64):
    var st = scene_state_get(world)
    st.root_entity_id = root
    scene_state_set(world, st)


def scene_sim_running(world: EcsWorld) -> UInt32:
    return scene_state_get(world).sim_running


def scene_set_sim_running(mut world: EcsWorld, running: UInt32):
    var st = scene_state_get(world)
    st.sim_running = running
    scene_state_set(world, st)


def scene_sim_time(world: EcsWorld) -> Float32:
    return scene_state_get(world).sim_time


def scene_set_sim_time(mut world: EcsWorld, sim_time: Float32):
    var st = scene_state_get(world)
    st.sim_time = sim_time
    scene_state_set(world, st)


def scene_set_camera(
    mut world: EcsWorld,
    yaw: Float32,
    pitch: Float32,
    dist: Float32,
    target_x: Float32,
    target_y: Float32,
    target_z: Float32,
):
    var st = scene_state_get(world)
    st.cam_yaw = yaw
    st.cam_pitch = pitch
    st.cam_dist = dist
    st.cam_target_x = target_x
    st.cam_target_y = target_y
    st.cam_target_z = target_z
    scene_state_set(world, st)


def verify_scene_state_layouts():
    comptime assert size_of[SceneState]() == 48, "SceneState must be 48 bytes"
