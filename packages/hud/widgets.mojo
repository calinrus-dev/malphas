"""Bars and a minimap."""

from std.math import floor, fma
from .draw_list import HUD_SHAPE_ARROW, HUD_SHAPE_DISC, HudDrawList, mix_rgba8, rgba8
from .layout import HudRect, snap_px
from .marker import edge_ratio, unit_or
from math import Vec2f, Vec3f, saturate_f32


def draw_frame(mut list: HudDrawList, rect: HudRect, thickness: Float32, color: UInt32):
    """Draws four edges inside `rect` that do not overlap, so a translucent color stays even."""
    if not (thickness > 0.0 and rect.w > 0.0 and rect.h > 0.0):
        return
    var t = min(thickness, min(rect.w, rect.h) * 0.5)
    var inner = rect.inset(t)
    list.push(HudRect(rect.x, rect.y, rect.w, t), color)
    list.push(HudRect(rect.x, inner.y + inner.h, rect.w, t), color)
    list.push(HudRect(rect.x, inner.y, t, inner.h), color)
    list.push(HudRect(inner.x + inner.w, inner.y, t, inner.h), color)


@fieldwise_init
struct HudBarStyle(TrivialRegisterPassable):
    var fill: UInt32
    var low: UInt32
    """Color that the fill pulses to at or below `low_threshold`."""
    var background: UInt32
    var border: UInt32
    var border_px: Float32
    var low_threshold: Float32
    """Set it below zero for a bar that never pulses."""
    var pulse_hz: Float32

    def __init__(out self, fill: UInt32, border_px: Float32 = 2.0, low_threshold: Float32 = 0.25):
        self = Self(fill, rgba8(255, 236, 160), rgba8(12, 14, 20, 176), rgba8(0, 0, 0, 220), border_px, low_threshold, 2.0)


def ease_bar_fill(shown: Float32, target: Float32, rate: Float32, dt_s: Float32) -> Float32:
    """Moves the shown fraction toward the real one without overshoot. `rate` is the inverse of the time constant."""
    var step = rate * dt_s
    return fma(target - shown, step / fma(rate, dt_s, 1.0), shown)


def draw_bar(mut list: HudDrawList, rect: HudRect, fraction: Float32, style: HudBarStyle, time_s: Float32 = 0.0):
    """Draws a border, a background and a fill from the left. `fraction` is clamped to 0..1."""
    var inner = rect.inset(style.border_px)
    draw_frame(list, rect, style.border_px, style.border)
    if not (inner.w > 0.0 and inner.h > 0.0):
        return
    list.push(inner, style.background)
    if not (fraction > 0.0):
        return
    var filled = saturate_f32(fraction)
    var color = style.fill
    if filled <= style.low_threshold:
        var turns = time_s * style.pulse_hz
        var phase = saturate_f32(fma(time_s, style.pulse_hz, -floor(turns)))
        color = mix_rgba8(style.fill, style.low, 1.0 - abs(fma(phase, 2.0, -1.0)))
    # Any health left shows at least one pixel.
    list.push(HudRect(inner.x, inner.y, max(floor(fma(inner.w, filled, 0.5)), 1.0), inner.h), color)


struct HudBlip(TrivialRegisterPassable):
    var position: Vec3f
    var color: UInt32
    var shape: UInt8
    var pinned: Bool
    """Whether the blip stays on the rim when it is out of range, instead of disappearing."""

    def __init__(out self, position: Vec3f, color: UInt32, shape: UInt8 = HUD_SHAPE_DISC, pinned: Bool = True):
        self.position = position
        self.color = color
        self.shape = shape
        self.pinned = pinned


@fieldwise_init
struct HudMinimap(TrivialRegisterPassable):
    """What a minimap shows. World -Z is up on the map unless `heading_up` turns it with the player."""

    var center: Vec3f
    var forward: Vec3f
    """Facing direction of the player. Only X and Z count, in any length."""
    var range_m: Float32
    """Distance from the center to the nearest edge. It must be positive."""
    var heading_up: Bool
    var blip_px: Float32
    var border_px: Float32
    var background: UInt32
    var border: UInt32
    var player: UInt32

    def __init__(out self, center: Vec3f, forward: Vec3f, range_m: Float32, heading_up: Bool = False):
        self = Self(
            center, forward, range_m, heading_up, 8.0, 2.0,
            rgba8(12, 14, 20, 176), rgba8(200, 208, 220, 220), rgba8(255, 255, 255),
        )


def draw_minimap(mut list: HudDrawList, rect: HudRect, minimap: HudMinimap, blips: Span[HudBlip, _]):
    """Draws the background, the blips in order, the player arrow and the frame."""
    var inner = rect.inset(minimap.border_px)
    list.push(inner, minimap.background)
    var mid_x = fma(rect.w, 0.5, rect.x)
    var mid_y = fma(rect.h, 0.5, rect.y)
    var half = minimap.blip_px * 0.5
    var limit_w = fma(inner.w, 0.5, -half)
    var limit_h = fma(inner.h, 0.5, -half)
    var heading = unit_or(minimap.forward.x, minimap.forward.z, Vec2f(0.0, -1.0))
    if limit_w > 0.0 and limit_h > 0.0 and minimap.range_m > 0.0:
        var px_per_m = min(limit_w, limit_h) / minimap.range_m
        var up = heading if minimap.heading_up else Vec2f(0.0, -1.0)
        for blip in blips:
            var east = (blip.position.x - minimap.center.x) * px_per_m
            var south = (blip.position.z - minimap.center.z) * px_per_m
            # The right axis of the map is (-up.y, up.x).
            var dx = fma(south, up.x, -(east * up.y))
            var dy = -fma(east, up.x, south * up.y)
            var ratio = edge_ratio(dx, dy, limit_w, limit_h)
            if ratio > 1.0:
                if not blip.pinned:
                    continue
                dx /= ratio
                dy /= ratio
            var at = HudRect(snap_px(mid_x + dx - half), snap_px(mid_y + dy - half), minimap.blip_px, minimap.blip_px)
            list.push(at, blip.color, blip.shape)
    var arrow = Vec2f(0.0, -1.0) if minimap.heading_up else heading
    var size = minimap.blip_px * 1.5
    var player = HudRect(snap_px(fma(size, -0.5, mid_x)), snap_px(fma(size, -0.5, mid_y)), size, size)
    list.push(player, minimap.player, HUD_SHAPE_ARROW, dir_x=arrow.x, dir_y=arrow.y)
    draw_frame(list, rect, minimap.border_px, minimap.border)
