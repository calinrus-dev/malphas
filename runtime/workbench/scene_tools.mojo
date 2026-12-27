"""Map scene inspector tools to the same attachment and choice commands as the UI."""

from ecs import World
from ecs.world import ecs_get_component_field_range
from scene.scene_components import rhi_lookup_scene_comp_ids
from workbench.commands import CMD_ATTACH_SCENE_COMP, CMD_SET_SCENE_CHOICE, EditorCommand
from workbench.inspector_values import choice_count
from workbench.mesh_sources import object_mesh
from workbench.state_fmt import bytes_eq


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
    var ids = rhi_lookup_scene_comp_ids(world.raw())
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
