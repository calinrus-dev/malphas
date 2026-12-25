"""Translate stable light property names to the same commands as the inspector."""

from ecs.world import EcsWorld, ecs_get_component_field_range
from scene.scene_components import LIGHT_FLAG_ENABLED, LIGHT_FLAG_CAST_SHADOWS, rhi_lookup_scene_comp_ids
from workbench.inspector_values import cone_cosine
from workbench.commands import CMD_SET_SCENE_CHOICE, CMD_SET_FIELD_F32, CMD_SET_LIGHT_FLAG, EditorCommand
from workbench.state_fmt import bytes_eq


# Fields of `SceneLight` that hold the cone cosines.
comptime INNER_COS_FIELD: UInt32 = 9
comptime OUTER_COS_FIELD: UInt32 = 10


enum LightProperty(TrivialRegisterPassable, Equatable):
    case enabled
    case shadows
    case kind
    case inner_angle
    case outer_angle
    case field

    @staticmethod
    def from_name(name: Pointer[UInt8, ImmAnyOrigin], length: Int) -> Self:
        """A name without its own rule is taken as a `SceneLight` field."""
        if bytes_eq(name, length, "enabled"): return LightProperty.enabled
        if bytes_eq(name, length, "shadows"): return LightProperty.shadows
        if bytes_eq(name, length, "kind"): return LightProperty.kind
        if bytes_eq(name, length, "inner_deg"): return LightProperty.inner_angle
        if bytes_eq(name, length, "outer_deg"): return LightProperty.outer_angle
        return LightProperty.field


def _light_field_index(world: EcsWorld, cid: Int, name: Pointer[UInt8, ImmAnyOrigin], length: Int) -> Optional[UInt32]:
    var first = 0
    var count = 0
    if not ecs_get_component_field_range(world, cid, first, count):
        return None
    for i in range(1, min(Int(INNER_COS_FIELD), count)):
        var fd = world.field_descs()[unsafe_offset=first + i]
        if Int(fd.name_len) != length:
            continue
        var matches = True
        for j in range(length):
            if fd.name_byte(j) != name[unsafe_offset=j]:
                matches = False
                break
        if matches:
            return UInt32(i)
    return None


def light_property_command(
    world: EcsWorld, name: Pointer[UInt8, ImmAnyOrigin], length: Int, mut cmd: EditorCommand,
) -> Bool:
    var cid = rhi_lookup_scene_comp_ids(world).light_cid
    if cid < 0 or length <= 0:
        return False
    var property = LightProperty.from_name(name, length)
    match property:
        case LightProperty.enabled | LightProperty.shadows:
            if cmd.f0 != 0 and cmd.f0 != 1:
                return False
            cmd.kind = CMD_SET_LIGHT_FLAG
            cmd.arg0 = LIGHT_FLAG_CAST_SHADOWS if property == LightProperty.shadows else LIGHT_FLAG_ENABLED
            cmd.arg1 = UInt32(cmd.f0)
            return True
        case LightProperty.kind:
            if not (cmd.f0 >= 0 and cmd.f0 <= 3) or Float32(Int(cmd.f0)) != cmd.f0:
                return False
            cmd.kind = CMD_SET_SCENE_CHOICE
            cmd.flags = UInt8(cmd.f0)
        case LightProperty.inner_angle | LightProperty.outer_angle:
            if not (cmd.f0 >= 0 and cmd.f0 <= 90):
                return False
            cmd.kind = CMD_SET_FIELD_F32
            cmd.arg1 = INNER_COS_FIELD if property == LightProperty.inner_angle else OUTER_COS_FIELD
            cmd.f0 = cone_cosine(cmd.f0)
        case LightProperty.field:
            var index = _light_field_index(world, cid, name, length)
            if not index:
                return False
            cmd.kind = CMD_SET_FIELD_F32
            cmd.arg1 = index.value()
    cmd.arg0 = UInt32(cid)
    return True
