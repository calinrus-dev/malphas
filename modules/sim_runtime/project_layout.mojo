"""Hash of the types that a host shares with the systems module of a project."""

from std.sys import size_of
from ecs import World
from ecs.world import ECS_WORLD_SCHEMA_HASH
from hud import HudQuad
from input import InputActionMap
from physics import PHYSICS_WORLD_SCHEMA_HASH
from .cue_resource import CueQueue
from .hud_resource import HudOverlay


def project_layout_hash() -> UInt64:
    """Equal in a host and a module that can share a world. A module built from other engine sources refuses to run."""
    var words: Array[UInt64, 7] = [
        ECS_WORLD_SCHEMA_HASH, PHYSICS_WORLD_SCHEMA_HASH, UInt64(size_of[World]()),
        UInt64(size_of[InputActionMap]()), UInt64(size_of[CueQueue]()),
        UInt64(size_of[HudOverlay]()), UInt64(size_of[HudQuad]()),
    ]
    var hash: UInt64 = 0xCBF29CE484222325
    for i in range(len(words)):
        hash = (hash ^ words[i]) * 0x100000001B3
    return hash
