"""Translate stable light property names to the same commands as the inspector."""

from ecs import World
from ecs.world import ecs_get_component_field_range
from scene.scene_components import LIGHT_FLAG_ENABLED, LIGHT_FLAG_CAST_SHADOWS, rhi_lookup_scene_comp_ids
from workbench.inspector_values import cone_cosine
from workbench.commands import CMD_SET_SCENE_CHOICE, CMD_SET_FIELD_F32, CMD_SET_LIGHT_FLAG, EditorCommand
from workbench.state_fmt import bytes_eq


def light_property_command(
    world: World, name: Pointer[UInt8, ImmAnyOrigin], length: Int, mut cmd: EditorCommand,
) -> Bool:
    var cid = rhi_lookup_scene_comp_ids(world.raw()).light_cid
    if cid < 0 or length <= 0:
        return False
    var shadows = bytes_eq(name, length, "shadows")
    if shadows or bytes_eq(name, length, "enabled"):
        if cmd.f0 != 0 and cmd.f0 != 1:
            return False
        cmd.kind = CMD_SET_LIGHT_FLAG
        cmd.arg0 = LIGHT_FLAG_CAST_SHADOWS if shadows else LIGHT_FLAG_ENABLED
        cmd.arg1 = UInt32(cmd.f0)
        return True
    cmd.arg0 = UInt32(cid)
    if bytes_eq(name, length, "kind"):
        if not (cmd.f0 >= 0 and cmd.f0 <= 3) or Float32(Int(cmd.f0)) != cmd.f0:
            return False
        cmd.kind = CMD_SET_SCENE_CHOICE
        cmd.flags = UInt8(cmd.f0)
        return True
    var inner = bytes_eq(name, length, "inner_deg")
    if inner or bytes_eq(name, length, "outer_deg"):
        if not (cmd.f0 >= 0 and cmd.f0 <= 90):
            return False
        cmd.kind = CMD_SET_FIELD_F32
        cmd.arg1 = 9 if inner else 10
        cmd.f0 = cone_cosine(cmd.f0)
        return True
    var first = 0
    var count = 0
    if not ecs_get_component_field_range(world.raw(), cid, first, count):
        return False
    for i in range(1, min(9, count)):
        var fd = world.raw().field_descs()[unsafe_offset=first + i]
        if Int(fd.name_len) != length:
            continue
        var matches = True
        for j in range(length):
            if fd.name_byte(j) != name[unsafe_offset=j]:
                matches = False
                break
        if matches:
            cmd.kind = CMD_SET_FIELD_F32
            cmd.arg1 = UInt32(i)
            return True
    return False
