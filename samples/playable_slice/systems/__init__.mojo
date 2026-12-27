"""Systems of the playable slice, in the order they run each frame. A new system joins as one more call in `tick`."""

from ecs import World
from input import InputActionMap

from .character import tick_character


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    if dt > 0:
        tick_character(world, keys, dt)
