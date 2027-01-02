"""Hash of the types that a host shares with the systems module of a project."""

from std.builtin._enum import EnumLike
from std.reflection import reflect
from std.sys import size_of
from abi.host import FileTable, HostIoTable
from anim_runtime.skin_cues import AnimCue
from ecs import World
from ecs.archetype import HierarchyNode
from ecs.planar_meta import _fnv_slice, _fnv_u64
from ecs.registry import ResourceSlot
from ecs.saved_state import SavedRecord, StateWriter
from ecs.world import ECS_WORLD_SCHEMA_HASH
from ecs.world_layout import OFF_FIELD_DEFAULTS
from hud import HUD_GLYPH_CELL, HudFocus, HudInput, HudQuad
from input import ActionBinding, AxisBinding, InputActionMap
from physics import PHYSICS_WORLD_SCHEMA_HASH, PhysicsHull, PhysicsJoint, PhysicsJointBank, PhysicsMesh
from physics.joint_bank import JointState
from physics.mesh import MeshNode, MeshTriangle
from scene.scene_state import SceneState
from .clip_resource import ClipQueue, ClipRequest
from .contact_resource import BodyContact, BodyContacts
from .crossed_cue_resource import CrossedCue, CrossedCues
from .cue_resource import CueQueue, SoundCue
from .hud_resource import HudOverlay, HudWorldAnchor
from .input_resource import InputRequest
from .joint_resource import JointBankHandle, SceneJoints
from .level_colliders import LevelColliderBank, LevelGeometry, LevelShape
from .motion_resource import BodyMotion, MotionQueue
from .ragdoll import PoseHandover, PoseHandovers
from .scene_request import SceneRequest
from .settings import SettingsLink
from .swarm_resource import SwarmLink


def _fold[T: AnyType](seed: UInt64) -> UInt64:
    """Adds the size of `T`, and the name, offset and type of each field, with the cases of an enum in order."""
    var hash = _fnv_u64(seed, UInt64(size_of[T]()))
    comptime names = reflect[T].field_names()
    comptime for i in range(reflect[T].field_count()):
        comptime name = names[i]
        comptime offset = reflect[T].field_offset[index=i]()
        hash = _fnv_u64(_fnv_slice(hash, name), UInt64(offset))
        comptime Field = reflect[T].field_types()[i]
        comptime if reflect[Field].is_struct():  # A function type has no name
            comptime type_name = reflect[Field].name()
            hash = _fnv_slice(hash, type_name)
        comptime if conforms_to(Field, EnumLike):
            comptime cases = ParameterList[Field._enum_case_names]()  # `reflect` does not list them
            comptime for c in range(len(cases)):
                comptime case_name = StringLiteral[cases[c]]()
                hash = _fnv_slice(hash, case_name)
    return hash


def _shared_types() -> UInt64:
    var hash: UInt64 = 0xCBF29CE484222325
    hash = _fnv_u64(hash, ECS_WORLD_SCHEMA_HASH)
    hash = _fnv_u64(hash, UInt64(OFF_FIELD_DEFAULTS))
    hash = _fnv_u64(hash, PHYSICS_WORLD_SCHEMA_HASH)
    hash = _fold[World](hash)
    hash = _fold[HierarchyNode](hash)
    hash = _fold[ResourceSlot](hash)
    hash = _fold[SavedRecord](hash)
    hash = _fold[StateWriter](hash)
    hash = _fold[InputActionMap](hash)
    hash = _fold[ActionBinding](hash)
    hash = _fold[AxisBinding](hash)
    hash = _fold[SceneState](hash)
    hash = _fold[CueQueue](hash)
    hash = _fold[SoundCue](hash)
    hash = _fold[CrossedCues](hash)
    hash = _fold[CrossedCue](hash)
    hash = _fold[AnimCue](hash)
    hash = _fold[BodyContacts](hash)
    hash = _fold[BodyContact](hash)
    hash = _fold[PoseHandovers](hash)
    hash = _fold[PoseHandover](hash)
    hash = _fold[ClipQueue](hash)
    hash = _fold[ClipRequest](hash)
    hash = _fold[HudOverlay](hash)
    hash = _fold[HudWorldAnchor](hash)
    hash = _fold[HudInput](hash)
    hash = _fold[HudFocus](hash)
    hash = _fold[HudQuad](hash)
    hash = _fnv_u64(hash, UInt64(HUD_GLYPH_CELL))  # The rect of a glyph, which its fields do not show
    hash = _fold[MotionQueue](hash)
    hash = _fold[BodyMotion](hash)
    hash = _fold[SceneRequest](hash)
    hash = _fold[InputRequest](hash)
    hash = _fold[SettingsLink](hash)
    hash = _fold[HostIoTable](hash)
    hash = _fold[FileTable](hash)
    hash = _fold[SwarmLink](hash)
    hash = _fold[JointBankHandle](hash)
    hash = _fold[SceneJoints](hash)
    hash = _fold[PhysicsJointBank](hash)
    hash = _fold[PhysicsJoint](hash)
    hash = _fold[JointState](hash)
    hash = _fold[LevelColliderBank](hash)
    hash = _fold[LevelGeometry](hash)
    hash = _fold[LevelShape](hash)
    hash = _fold[PhysicsHull](hash)
    hash = _fold[PhysicsMesh](hash)
    hash = _fold[MeshTriangle](hash)
    hash = _fold[MeshNode](hash)
    return hash


def project_layout_hash() -> UInt64:
    """Equal in a host and a module that can share a world. A module built from other engine sources refuses to run."""
    comptime hash = _shared_types()
    return hash
