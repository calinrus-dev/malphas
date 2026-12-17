"""sRGB color controls for linear RGB triplets in the scene."""

from std.math import exp2, log2
from ecs.world import EcsWorld, ecs_get_planar_leaf_ptr
from scene.scene_components import SceneCompIds
from workbench.inspector_values import finite_value, mark_field_dirty

comptime COLOR_ALBEDO: UInt32 = 0
comptime COLOR_EMISSION: UInt32 = 1
comptime COLOR_LIGHT: UInt32 = 2


def srgb_byte(value: Float32) -> UInt8:
    if not finite_value(value) or value <= 0:
        return 0
    if value >= 1:
        return 255
    var encoded = value * 12.92 if value <= 0.0031308 else 1.055 * exp2(log2(value) / 2.4) - 0.055
    return UInt8(Int(encoded * 255 + 0.5))


def linear_channel(channel: UInt8) -> Float32:
    var s = Float32(channel) / 255
    if s <= 0.04045:
        return s / 12.92
    return exp2(log2((s + 0.055) / 1.055) * 2.4)


def _rgb_location(ids: SceneCompIds, target: UInt32) -> Tuple[Int, Int]:
    if target == COLOR_LIGHT:
        return (ids.light_cid, 1)
    return (ids.material_cid, 6 if target == COLOR_EMISSION else 0)


def color_byte(color: UInt32, i: Int) -> UInt8:
    return UInt8((color >> UInt32(24 - 8 * i)) & 255)


def preview_linear(
    world: EcsWorld, eid: UInt64, ids: SceneCompIds, target: UInt32,
    previous: UInt32, draft: UInt32, i: Int,
) -> Float32:
    """A no-op keeps the original linear component, including any HDR value."""
    if draft == previous:
        var triplet = _rgb_location(ids, target)
        var addr = ecs_get_planar_leaf_ptr(world, eid, triplet[0], triplet[1] + i)
        if addr != 0:
            return Pointer[Float32, ImmutAnyOrigin](unsafe_from_address=Int(addr))[]
    return linear_channel(color_byte(draft, i))


def scene_color(
    world: EcsWorld, eid: UInt64, ids: SceneCompIds, target: UInt32,
) -> UInt32:
    """Zero means unavailable. A valid color always has opaque alpha."""
    if target > COLOR_LIGHT:
        return 0
    var triplet = _rgb_location(ids, target)
    var color: UInt32 = 255
    for i in range(3):
        var addr = ecs_get_planar_leaf_ptr(world, eid, triplet[0], triplet[1] + i)
        if addr == 0:
            return 0
        var value = Pointer[Float32, ImmutAnyOrigin](unsafe_from_address=Int(addr))[]
        color |= UInt32(srgb_byte(value)) << UInt32(24 - 8 * i)
    return color


def write_scene_color(
    mut world: EcsWorld, eid: UInt64, ids: SceneCompIds, target: UInt32, color: UInt32,
) -> Bool:
    """Validate all leaves before writing. Preserve sub-byte precision on a no-op."""
    var current = scene_color(world, eid, ids, target)
    if current == 0 or current == color or (color & 255) != 255:
        return False
    var triplet = _rgb_location(ids, target)
    for i in range(3):
        var addr = ecs_get_planar_leaf_ptr(world, eid, triplet[0], triplet[1] + i)
        var channel = color_byte(color, i)
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(addr))[] = linear_channel(channel)
    mark_field_dirty(world, eid, triplet[0])
    return True
