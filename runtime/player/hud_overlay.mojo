"""Draws the HUD quads of a project with the UI pass of the renderer."""

from std.bit import byte_swap
from std.math import ceil, isfinite
from abi.host import FrameState
from ecs.world import EcsWorld
from hud import HUD_SHAPE_GLYPH, HUD_SHAPE_RECT, HudQuad
from sim_runtime import HUD_OVERLAY_QUADS, sim_hud

comptime _MAX_RASTER_CELLS: Int = 4096
from ui.primitive import UIPrimitive


def player_draw_hud(ecs: EcsWorld, mut frame: FrameState):
    """Replaces the UI primitives of the frame with the project HUD."""
    frame.ui_primitive_count = 0
    var overlay = sim_hud(ecs)
    guard overlay and frame.ui_primitives_ptr != 0 else:
        return
    var room = Int(frame.ui_primitive_capacity)
    var target = Span(
        unsafe_ptr=Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(frame.ui_primitives_ptr)), length=room
    )
    var used = 0
    var count = min(max(overlay.value()[].count, 0), HUD_OVERLAY_QUADS)
    for i in range(count):
        used = _draw_quad(overlay.value()[].quads[i], target, used)
    frame.ui_primitive_count = UInt32(used)


def _draw_quad(quad: HudQuad, target: MutSpan[UIPrimitive, _], first: Int) -> Int:
    """Writes one rectangle per run of cells that the shape covers in a row, and returns the new primitive count.

    The Player uploads no font atlas, so a glyph is drawn from the 5 by 7 cells of the font and other shapes from pixels.
    """
    var used = first
    if (
        used >= len(target)
        or not isfinite(quad.x)
        or not isfinite(quad.y)
        or not isfinite(quad.w)
        or not isfinite(quad.h)
        or quad.w <= 0.0
        or quad.h <= 0.0
        or quad.u1 <= quad.u0
        or quad.v1 <= quad.v0
    ):
        return used
    # The rect before clipping, which is what the UVs refer to.
    var w = quad.w * 65535.0 / Float32(quad.u1 - quad.u0)
    var h = quad.h * 65535.0 / Float32(quad.v1 - quad.v0)
    var x = quad.x - w * Float32(quad.u0) / 65535.0
    var y = quad.y - h * Float32(quad.v0) / 65535.0
    if not isfinite(w) or not isfinite(h) or not isfinite(x) or not isfinite(y) or w <= 0.0 or h <= 0.0:
        return used
    var cols = 1
    var rows = 1
    if quad.shape == HUD_SHAPE_GLYPH:
        cols = 5
        rows = 7
    elif quad.shape != HUD_SHAPE_RECT:
        cols = min(max(Int(ceil(min(w, Float32(_MAX_RASTER_CELLS)))), 1), _MAX_RASTER_CELLS)
        rows = min(max(Int(ceil(min(h, Float32(_MAX_RASTER_CELLS)))), 1), _MAX_RASTER_CELLS)
    var cell_w = w / Float32(cols)
    var cell_h = h / Float32(rows)
    for row in range(rows):
        var top = y + Float32(row) * cell_h
        var run = 0
        for col in range(cols + 1):
            if col < cols and quad.covers((Float32(col) + 0.5) / Float32(cols), (Float32(row) + 0.5) / Float32(rows)):
                run += 1
            elif run > 0:
                if used == len(target):
                    return used
                target[used] = UIPrimitive.panel_clipped(
                    x + Float32(col - run) * cell_w, top, x + Float32(col) * cell_w, top + cell_h,
                    quad.x, quad.y, quad.x + quad.w, quad.y + quad.h,
                    byte_swap(quad.color), 0, radius_px=0, border_px=0,  # HUD colors keep red in the low byte.
                )
                used += 1
                run = 0
    return used
