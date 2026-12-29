"""The scene or the end of the game that a project system asks for, as an ECS resource. The host acts after the tick."""

from std.sys import size_of
from ecs import World
from ecs.world import ecs_register_resource
from scene.gpu_slots import scene_resource
from sim_runtime.project_manifest import _valid_ident

comptime RESOURCE_SCENE_REQUEST_HASH: UInt64 = 0x4D4C504853434E45  # "MLPHSCNE"


@fieldwise_init
struct SceneRequest(TrivialRegisterPassable):
    """Two scene names of at most 31 bytes that end in 0. An empty one is none."""

    var name: SIMD[DType.uint8, 32]
    var refused: SIMD[DType.uint8, 32]  # The last one that the host could not load in this world
    var quit: Bool


def sim_change_scene(mut world: World, name: StringSpan) -> Bool:
    """Asks for a scene in the `scenes` of `malphas.project`, also for the one that runs. The last call of a tick counts.

    The tick goes on, and then the host replaces the world. Only resources with the `SessionState` trait go over. Returns
    False for a name with other characters than in the manifest, and for one that this world has already failed to load.
    """
    var text = name.as_bytes()
    guard _valid_ident(text) else:
        return False
    var wanted = SIMD[DType.uint8, 32](0)
    for i in range(len(text)):
        wanted[i] = text[i]
    if not _request(world) and ecs_register_resource(world.raw_mut(), RESOURCE_SCENE_REQUEST_HASH, size_of[SceneRequest]()) < 0:
        return False
    ref request = _request(world).value()[]
    if request.refused.eq(wanted).reduce_and():
        return False
    request.name = wanted
    return True


def sim_request_quit(mut world: World):
    """Asks the host to end the game: the Player closes its window, and Workbench stops Play.

    The tick goes on, and no other one runs. It wins over every `sim_change_scene` of the same tick.
    """
    if not _request(world) and ecs_register_resource(world.raw_mut(), RESOURCE_SCENE_REQUEST_HASH, size_of[SceneRequest]()) < 0:
        return  # The host logs it, see `sim_state_refused`.
    _request(world).value()[].quit = True


def _request(ref world: World) -> Optional[Pointer[SceneRequest, origin_of(world)]]:
    return scene_resource[SceneRequest](world, RESOURCE_SCENE_REQUEST_HASH)


def sim_scene_requested(world: World) -> Bool:
    var request = _request(world)
    return Bool(request) and request.value()[].name[0] != 0


def sim_quit_requested(world: World) -> Bool:
    var request = _request(world)
    return Bool(request) and request.value()[].quit


def sim_take_quit_request(mut world: World) -> Bool:
    """Whether the last tick asked to quit. The host calls it before it looks for a scene, which a quit cancels."""
    if not sim_quit_requested(world):
        return False
    ref request = _request(world).value()[]
    request.quit = False
    request.name = SIMD[DType.uint8, 32](0)
    return True


def sim_take_scene_request(mut world: World) -> SIMD[DType.uint8, 32]:
    """The name to load. It counts as refused from now on, and a scene that loads brings a world without requests."""
    ref request = _request(world).value()[]
    request.refused = request.name
    request.name = SIMD[DType.uint8, 32](0)
    return request.refused
