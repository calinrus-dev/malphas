"""Systems of the playable slice, in the order they run each frame. A new system joins as one more call in `tick`."""

from ecs import World
from input import InputActionMap

from .character import tick_character
from .menu import tick_menu


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    if dt > 0:
        var respawn = tick_menu(world, keys)
        if respawn:
            tick_character(world, keys, dt, respawn.value())
