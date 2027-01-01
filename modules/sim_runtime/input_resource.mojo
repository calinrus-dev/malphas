"""The input map that a project gives itself, as an ECS resource. The host takes it after the tick."""

from std.sys import size_of
from ecs import World
from ecs.world import ecs_register_resource
from input import InputActionMap
from scene.gpu_slots import scene_resource

comptime RESOURCE_INPUT_REQUEST_HASH: UInt64 = 0x4D4C5048494E5054  # "MLPHINPT"


@fieldwise_init
struct InputRequest(Movable):
    var map: InputActionMap
    var waiting: Bool  # The host has not taken `map` yet


def sim_bind_input(mut world: World, map: InputActionMap) -> Bool:
    """Replaces the bindings and contexts of `keys` from the next tick on. The last call of a tick counts.

    Keys and buttons that are down stay down, without a new press. The map goes on in the next scene and in a loaded game,
    and Stop in Workbench drops it. From the first call on, R belongs to the project. F11 and Escape stay with the host.
    False without memory.
    """
    if not _request(world) and ecs_register_resource(world.raw_mut(), RESOURCE_INPUT_REQUEST_HASH, size_of[InputRequest]()) < 0:
        return False
    _request(world).value()[] = InputRequest(map=map.copy(), waiting=True)
    return True


def sim_take_input(mut world: World, mut keys: InputActionMap) -> Bool:
    """Puts the map that the last tick asked for in the place of `keys`. False if it asked for none."""
    var request = _request(world)
    if not request or not request.value()[].waiting:
        return False
    request.value()[].waiting = False
    var map = request.value()[].map.copy()
    map.take_devices(keys)
    keys = map^
    return True


def _request(ref world: World) -> Optional[Pointer[InputRequest, origin_of(world)]]:
    return scene_resource[InputRequest](world, RESOURCE_INPUT_REQUEST_HASH)
