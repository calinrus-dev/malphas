"""Scene-level camera, simulation clock, and root-entity state stored as an ECS Resource."""

from std.sys import size_of
from ecs import World
from ecs.archetype import INVALID_ENTITY, WorldHookFn
from ecs.world import ecs_register_resource, ecs_register_world_hook
from ecs.world_storage import ecs_find_resource_by_hash
from scene.gpu_slots import scene_resource, world_from_hook

comptime SCENE_STATE_RESOURCE_HASH: UInt64 = 0x5343454E45535431  # "SCENEST1"
comptime CAM_DIST_MAX: Float32 = 250.0  # the far plane in renderer.planner lies beyond it


@fieldwise_init
struct SceneState(Copyable, Movable, TrivialRegisterPassable):
    """48-byte ECS Resource holding engine viewport camera, simulation clock, and scene root."""

    var root_entity_id: UInt64
    var sim_running: UInt32
    var capture_pointer: UInt32  # 1 while the project asks for the pointer, see `scene_capture_pointer`
    var sim_time: Float32
    var cam_yaw: Float32
    var cam_pitch: Float32
    var cam_dist: Float32
    var cam_target_x: Float32
    var cam_target_y: Float32
    var cam_target_z: Float32
    var orbit_leads: UInt32  # 1 once the orbit draws the game in place of the `SceneCamera`, see `scene_set_camera`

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
            0,
        )


@always_inline
def _scene_state(ref world: World) -> Optional[Pointer[SceneState, origin_of(world)]]:
    return scene_resource[SceneState](world, SCENE_STATE_RESOURCE_HASH)


def scene_state_on_reset(world_addr: UInt64, aux_addr: UInt64) abi("C"):
    """Clears scene root handle on ecs_world_reset while preserving camera and simulation clock."""
    _ = aux_addr
    if world_addr == 0:
        return
    var state = _scene_state(world_from_hook(world_addr))
    if state:
        state.value()[].root_entity_id = INVALID_ENTITY


def scene_state_bind_hooks(mut world: World):
    """Points the SceneState reset hook at this core image (idempotent)."""
    var reset_fn: WorldHookFn = scene_state_on_reset
    var reset_addr = Pointer(to=reset_fn).unsafe_bitcast[UInt64]()[]
    _ = ecs_register_world_hook(world.raw_mut(), SCENE_STATE_RESOURCE_HASH, reset_addr, 0, 0)


def _ensure_scene_state_rid(mut world: World, default_sim_running: UInt32 = 0) -> Int:
    var rid = ecs_find_resource_by_hash(world.raw(), SCENE_STATE_RESOURCE_HASH)
    if rid >= 0:
        return rid
    if world.raw().archetypes_ptr == 0:
        return -1
    rid = ecs_register_resource(world.raw_mut(), SCENE_STATE_RESOURCE_HASH, size_of[SceneState](), 8)
    if rid >= 0:
        _scene_state(world).value()[] = SceneState.default(default_sim_running)
        world.raw().resources()[unsafe_offset=rid].changed_epoch = world.epoch()
        scene_state_bind_hooks(world)
    return rid


def scene_state_init(mut world: World, sim_running: UInt32 = 0) -> Bool:
    """Idempotently registers SceneState resource on world and sets its simulation running flag."""
    if _ensure_scene_state_rid(world, sim_running) < 0:
        return False
    _scene_state(world).value()[].sim_running = sim_running
    return True


def scene_state_get(world: World) -> SceneState:
    """Returns the world's SceneState resource value, or SceneState.default() if unregistered."""
    var state = _scene_state(world)
    return state.value()[] if state else SceneState.default()


def scene_state_set(mut world: World, state: SceneState):
    """Writes SceneState into the world's ECS resource arena (auto-registering if absent)."""
    var rid = _ensure_scene_state_rid(world, state.sim_running)
    if rid < 0:
        return
    _scene_state(world).value()[] = state
    world.raw().resources()[unsafe_offset=rid].changed_epoch = world.epoch()


def scene_root(world: World) -> UInt64:
    return scene_state_get(world).root_entity_id


def scene_set_root(mut world: World, root: UInt64):
    var st = scene_state_get(world)
    st.root_entity_id = root
    scene_state_set(world, st)


def scene_sim_running(world: World) -> UInt32:
    return scene_state_get(world).sim_running


def scene_set_sim_running(mut world: World, running: UInt32):
    var st = scene_state_get(world)
    st.sim_running = running
    scene_state_set(world, st)


def scene_set_camera(
    mut world: World,
    yaw: Float32,
    pitch: Float32,
    dist: Float32,
    target_x: Float32,
    target_y: Float32,
    target_z: Float32,
):
    """Moves the orbit. In Play and in the Player it then draws the view until the restart, through the lens of the
    active `SceneCamera` if the scene has one."""
    var st = scene_state_get(world)
    st.cam_yaw = yaw
    st.cam_pitch = pitch
    st.cam_dist = dist
    st.cam_target_x = target_x
    st.cam_target_y = target_y
    st.cam_target_z = target_z
    st.orbit_leads = 1
    scene_state_set(world, st)


def scene_capture_pointer(mut world: World, capture: Bool):
    """Asks the host for the pointer, so that `mouse_dx` and `mouse_dy` go on past the edge of the window.

    A click in the game hides it. Escape, Pause and losing the focus give it back until the next click.
    """
    var st = scene_state_get(world)
    st.capture_pointer = 1 if capture else 0
    scene_state_set(world, st)


def verify_scene_state_layouts():
    comptime assert size_of[SceneState]() == 48, "SceneState must be 48 bytes"
