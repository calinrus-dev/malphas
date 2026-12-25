"""Systems of the playable slice, in the order they run each frame. A new system joins as one more call in `tick`."""

from ecs.world import EcsWorld
from input import InputActionMap

from .character import tick_character


def tick(mut world: EcsWorld, keys: InputActionMap, dt: Float32):
    if dt > 0:
        tick_character(world, keys, dt)
