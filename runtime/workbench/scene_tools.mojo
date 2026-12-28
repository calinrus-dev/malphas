"""Map scene inspector tools to the same attachment and choice commands as the UI."""

from ecs import World
from ecs.archetype import INVALID_ENTITY
from ecs.registry import COMP_FLAG_UNBOUND, COMP_FLAGS_REPLACED, MAX_COMPONENTS
from ecs.world import ecs_get_comp_name, ecs_get_component_field_range
from scene.scene_components import rhi_lookup_scene_comp_ids
from workbench.commands import (
    CMD_ATTACH_SCENE_COMP, CMD_REMOVE_COMPONENT, CMD_SET_FIELD_F32, CMD_SET_SCENE_CHOICE, EditorCommand,
)
from workbench.inspector_values import attachment_id, choice_count, holds_component, of_project
from workbench.mesh_sources import object_mesh
from workbench.property_names import field_named
from workbench.state_fmt import LabelText, bytes_eq


def component_named(world: World, eid: UInt64, name: LabelText[32], first: Int = 0) -> Int:
    """Id, from `first` on, of the component with a type name such as `Joint`, or -1. A project can use a name of the
    engine. The one that the object holds comes first, then that of the engine, then one that a loaded type reads."""
    var ids = rhi_lookup_scene_comp_ids(world)
    var found = -1
    var best = -1
    for cid in range(first, min(Int(world.raw().comp_count), MAX_COMPONENTS)):
        var own = LabelText[32]()
        own.length = ecs_get_comp_name(world.raw(), cid, own.buffer(), 31)
        if own.length > 0 and own == StringSpan(unsafe_from_utf8=name.span()):
            var flags = world.raw().comp_descs()[unsafe_offset=cid].flags
            var held = holds_component(world, eid, cid)
            var rank = 4 * Int(held) + 2 * Int(not of_project(ids, cid)) + Int((flags & COMP_FLAG_UNBOUND) == 0)
            if rank >= best and (held or (flags & COMP_FLAGS_REPLACED) == 0):
                best = rank
                found = cid
    return found


def component_command(world: World, target: UInt64, name: LabelText[32], remove: Bool, mut cmd: EditorCommand) -> Bool:
    """Add or remove a component by name: one that + Components offers, or one that the project registered."""
    var cid = component_named(world, target if remove else INVALID_ENTITY, name, first=64)
    var ids = rhi_lookup_scene_comp_ids(world)
    cmd.entity_id = target
    cmd.kind = CMD_REMOVE_COMPONENT if remove else CMD_ATTACH_SCENE_COMP
    cmd.arg0 = UInt32(max(cid, 0))
    for kind in range(1, 10):
        if not remove and cid >= 0 and attachment_id(world, target, ids, UInt32(kind)) == cid:
            cmd.arg0 = UInt32(kind)
    return cid >= 0


def field_command(world: World, name: LabelText[32], field: LabelText[32], mut cmd: EditorCommand) -> Bool:
    """Write `cmd.f0` to a field given by the names of its component and its own, as a choice if it is one."""
    var cid = component_named(world, cmd.entity_id, name)
    var first = 0
    var count = 0
    if cid < 0 or not ecs_get_component_field_range(world.raw(), cid, first, count):
        return False
    for i in range(count):
        var fd = world.raw().field_descs()[unsafe_offset=first + i]
        if not field_named(fd, StringSpan(unsafe_from_utf8=field.span())):
            continue
        var options = choice_count(cid, rhi_lookup_scene_comp_ids(world), fd)
        cmd.arg0 = UInt32(cid)
        cmd.arg1 = UInt32(i)
        cmd.kind = CMD_SET_FIELD_F32
        if options > 0:
            if not (cmd.f0 >= 0 and cmd.f0 < Float32(options)) or Float32(Int(cmd.f0)) != cmd.f0:
                return False
            cmd.kind = CMD_SET_SCENE_CHOICE
            cmd.flags = UInt8(cmd.f0)
        return True
    return False


def scene_attachment_command(
    world: World, target: UInt64, tool: Pointer[UInt8, ImmAnyOrigin], length: Int, mut cmd: EditorCommand,
) -> Bool:
    if bytes_eq(tool, length, "add_light"): cmd.arg0 = 1
    elif bytes_eq(tool, length, "add_material") and object_mesh(world, target) >= 0: cmd.arg0 = 2
    elif bytes_eq(tool, length, "add_camera"): cmd.arg0 = 3
    elif bytes_eq(tool, length, "add_environment"): cmd.arg0 = 4
    elif bytes_eq(tool, length, "add_animation"): cmd.arg0 = 5
    elif bytes_eq(tool, length, "add_coverage"): cmd.arg0 = 6
    elif bytes_eq(tool, length, "add_collider"): cmd.arg0 = 7
    else: return False
    cmd.kind = CMD_ATTACH_SCENE_COMP
    cmd.entity_id = target
    return True


def scene_choice_command(
    world: World, name: Pointer[UInt8, ImmAnyOrigin], length: Int, value: UInt32, mut cmd: EditorCommand,
) -> Bool:
    var ids = rhi_lookup_scene_comp_ids(world)
    var cid = ids.env_cid
    if bytes_eq(name, length, "proj_kind"): cid = ids.camera_cid
    if bytes_eq(name, length, "shape"): cid = ids.collider_cid
    var first = 0
    var count = 0
    if cid < 0 or length <= 0 or not ecs_get_component_field_range(world.raw(), cid, first, count):
        return False
    for i in range(count):
        var fd = world.raw().field_descs()[unsafe_offset=first + i]
        # Check the full argument against the inspector's options before narrowing it to cmd.flags.
        if Int(fd.name_len) != length or Int(value) >= choice_count(cid, ids, fd):
            continue
        var matches = True
        for j in range(length):
            if fd.name_byte(j) != name[unsafe_offset=j]:
                matches = False
                break
        if matches:
            cmd.kind = CMD_SET_SCENE_CHOICE
            cmd.arg0 = UInt32(cid)
            cmd.arg1 = UInt32(i)
            cmd.flags = UInt8(value)
            return True
    return False
