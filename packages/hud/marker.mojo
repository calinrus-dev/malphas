"""World points projected to the screen, held at its edge when they are out of view."""

from std.math import fma, sqrt
from .draw_list import HUD_SHAPE_ARROW, HUD_SHAPE_DIAMOND, HudDrawList
from .layout import HudRect, snap_px
from math import Mat4f, Vec2f, Vec3f


@always_inline
def unit_or(x: Float32, y: Float32, fallback: Vec2f) -> Vec2f:
    """Unit vector along (x, y), or `fallback` for a zero vector."""
    var top = max(abs(x), abs(y))
    if top == 0.0:
        return fallback
    var v = Vec2f(x / top, y / top)
    var length = sqrt(fma(v.x, v.x, v.y * v.y))
    return Vec2f(v.x / length, v.y / length)


@always_inline
def edge_ratio(x: Float32, y: Float32, half_w: Float32, half_h: Float32) -> Float32:
    """How far (x, y) lies from the center of a box, as a multiple of the distance to its edge."""
    return max(abs(x) / half_w, abs(y) / half_h)


@fieldwise_init
struct HudMarker(TrivialRegisterPassable):
    var position: Vec2f
    """Pixels."""
    var direction: Vec2f
    """Unit vector from the center of the screen toward the target."""
    var depth: Float32
    """Clip-space w: the distance along the view axis of a perspective camera, negative behind it."""
    var on_screen: Bool


def project_world_marker(view_proj: Mat4f, point: Vec3f, screen: HudRect, margin: Float32 = 0.0) -> HudMarker:
    """Projects `point` with a Vulkan clip-space matrix, whose +Y points down.

    A point behind the camera or outside `screen` less `margin` moves to that edge, in the direction to turn.
    """
    var cx = fma(view_proj.c0.x, point.x, fma(view_proj.c1.x, point.y, fma(view_proj.c2.x, point.z, view_proj.c3.x)))
    var cy = fma(view_proj.c0.y, point.x, fma(view_proj.c1.y, point.y, fma(view_proj.c2.y, point.z, view_proj.c3.y)))
    var w = fma(view_proj.c0.w, point.x, fma(view_proj.c1.w, point.y, fma(view_proj.c2.w, point.z, view_proj.c3.w)))
    var half_w = screen.w * 0.5
    var half_h = screen.h * 0.5
    # Pixels from the center times w. The sign is right on both sides of the camera because w is not divided out yet.
    var dx = cx * half_w
    var dy = cy * half_h
    var limit_w = max(half_w - margin, 1.0)
    var limit_h = max(half_h - margin, 1.0)
    var ratio = edge_ratio(dx, dy, limit_w, limit_h)
    var on_screen = w > 0.0 and ratio <= w
    var direction = unit_or(dx, dy, Vec2f(0.0, 1.0))
    var offset = Vec2f(dx / w, dy / w)
    if not on_screen:
        ratio = edge_ratio(direction.x, direction.y, limit_w, limit_h)
        offset = Vec2f(direction.x / ratio, direction.y / ratio)
    var position = Vec2f(fma(screen.w, 0.5, screen.x) + offset.x, fma(screen.h, 0.5, screen.y) + offset.y)
    return HudMarker(position, direction, w, on_screen)


def draw_world_marker(mut list: HudDrawList, marker: HudMarker, size: Float32, color: UInt32, shape: UInt8 = HUD_SHAPE_DIAMOND):
    """Draws `shape` over a visible target, or an arrow toward one that is out of view."""
    var half = size * 0.5
    var rect = HudRect(snap_px(marker.position.x - half), snap_px(marker.position.y - half), size, size)
    if marker.on_screen:
        list.push(rect, color, shape)
    else:
        list.push(rect, color, HUD_SHAPE_ARROW, dir_x=marker.direction.x, dir_y=marker.direction.y)
