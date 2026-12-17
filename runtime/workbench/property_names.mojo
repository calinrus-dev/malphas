"""Translate scene fields into inspector labels without changing schema names."""

from ecs.registry import FieldDesc
from scene.scene_components import (
    LIGHT_KIND_AREA, LIGHT_KIND_DIRECTIONAL, LIGHT_KIND_POINT, LIGHT_KIND_SPOT,
    PROJ_ORTHOGRAPHIC, PROJ_PERSPECTIVE, SKY_MODE_ATMOSPHERE, SKY_MODE_DUSK,
    SKY_MODE_STUDIO, TONEMAP_ACES, TONEMAP_AGX, TONEMAP_NEUTRAL,
)


def field_named(fd: FieldDesc, name: StringSlice) -> Bool:
    var chars = name.as_bytes()
    if Int(fd.name_len) != len(chars):
        return False
    for i in range(len(chars)):
        if fd.name_byte(i) != chars[i]:
            return False
    return True


def scene_choice(fd: FieldDesc, value: UInt32) -> String:
    if field_named(fd, "kind"):
        if value == LIGHT_KIND_DIRECTIONAL: return String("Directional")
        if value == LIGHT_KIND_POINT: return String("Point")
        if value == LIGHT_KIND_SPOT: return String("Spot")
        if value == LIGHT_KIND_AREA: return String("Area")
    elif field_named(fd, "proj_kind"):
        if value == PROJ_PERSPECTIVE: return String("Perspective")
        if value == PROJ_ORTHOGRAPHIC: return String("Orthographic")
    elif field_named(fd, "sky_mode"):
        if value == SKY_MODE_STUDIO: return String("Studio")
        if value == SKY_MODE_ATMOSPHERE: return String("Atmosphere")
        if value == SKY_MODE_DUSK: return String("Dusk")
    elif field_named(fd, "tonemap_mode"):
        if value == TONEMAP_AGX: return String("AgX")
        if value == TONEMAP_ACES: return String("ACES")
        if value == TONEMAP_NEUTRAL: return String("Neutral")
    return String("")
