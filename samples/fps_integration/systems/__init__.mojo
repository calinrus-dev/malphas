"""Systems of the first-person sample: the menu first, and the game in the ticks that the menu leaves to it."""

from ecs import World
from input import InputActionMap

from .combat import loosen_corpses, stand_foes, tick_combat
from .menu import tick_menu


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    if tick_menu(world, keys):
        tick_combat(world, keys, dt)
    else:
        stand_foes(world)
    loosen_corpses(world, dt)
