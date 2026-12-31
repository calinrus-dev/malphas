"""Turns `HudQuad`s into primitives of the UI pass, moved to an area of the framebuffer and cut to it."""

from std.math import ceil, floor, isfinite
from abi.host import FrameState
from hud import HUD_GLYPH_CELL, HUD_SHAPE_GLYPH, HUD_SHAPE_RECT, HudQuad, hud_glyph_advance, hud_glyph_bits
from ui.atlas import ui_glyph_uv_fp16, ui_text_cell
from ui.primitive import UIPrimitive, rgba8
from ui.ui import UiContext, UiRect

comptime _MAX_RASTER_CELLS: Int = 4096


def hud_draw_frame(quads: Span[HudQuad, _], mut frame: FrameState, atlas: Bool):
    """Replaces the UI primitives of the frame with the quads, over the whole framebuffer. `atlas` is the answer of
    `HudFont.prepare`."""
    frame.ui_primitive_count = 0
    if frame.ui_primitives_ptr == 0:
        return
    var target = Span(
        unsafe_ptr=Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(frame.ui_primitives_ptr)),
        length=Int(frame.ui_primitive_capacity),
    )
    var area = UiRect(0.0, 0.0, Float32(frame.fb_width), Float32(frame.fb_height))
    frame.ui_primitive_count = UInt32(_draw(quads, area, target, 0, atlas))


def hud_draw_viewport(quads: Span[HudQuad, _], area: UiRect, mut ctx: UiContext):
    """Adds the quads to the interface that `ctx` builds. Nothing leaves `area`, where the HUD has its origin."""
    if ctx.out_prims_ptr == 0:
        return
    var target = Span(
        unsafe_ptr=Pointer[UIPrimitive, MutUntrackedOrigin](unsafe_from_address=Int(ctx.out_prims_ptr)), length=ctx.out_cap
    )
    # The embedded font of Workbench has other cells, so without the baked one the HUD looks as in the Player.
    ctx.prim_count = _draw(quads, area, target, ctx.prim_count, ctx.font_metrics.centered)


def _draw(quads: Span[HudQuad, _], area: UiRect, target: MutSpan[UIPrimitive, _], first: Int, atlas: Bool) -> Int:
    var used = first
    for quad in quads:
        used = _draw_quad(quad, area, target, used, atlas)
    return used


def _draw_quad(quad: HudQuad, area: UiRect, target: MutSpan[UIPrimitive, _], first: Int, atlas: Bool) -> Int:
    """Writes one glyph of the atlas, or one rectangle per run of cells that the shape covers in a row, and returns the
    new primitive count.

    Without the atlas a glyph is drawn from the 5 by 7 cells of its bits. Other shapes are drawn from pixels.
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
    var clip_x0 = max(area.x + quad.x, area.x)
    var clip_y0 = max(area.y + quad.y, area.y)
    var clip_x1 = min(area.x + quad.x + quad.w, area.x1())
    var clip_y1 = min(area.y + quad.y + quad.h, area.y1())
    if clip_x1 <= clip_x0 or clip_y1 <= clip_y0:
        return used
    # The rect before clipping, which is what the UVs refer to.
    var w = quad.w * 65535.0 / Float32(quad.u1 - quad.u0)
    var h = quad.h * 65535.0 / Float32(quad.v1 - quad.v0)
    var x = area.x + quad.x - w * Float32(quad.u0) / 65535.0
    var y = area.y + quad.y - h * Float32(quad.v0) / 65535.0
    if not isfinite(w) or not isfinite(h) or not isfinite(x) or not isfinite(y) or w <= 0.0 or h <= 0.0:
        return used
    var color = _ui_color(quad.color)
    var cols = 1
    var rows = 1
    # Part of the rect that the cells fill, as a UV span around its middle.
    var span_u = Float32(1.0)
    var span_v = Float32(1.0)
    if quad.shape == HUD_SHAPE_GLYPH:
        if hud_glyph_bits(quad.glyph) == 0:
            return used
        if atlas:
            var cell = ui_text_cell(Int(quad.glyph))
            var uv = ui_glyph_uv_fp16(cell)
            target[used] = UIPrimitive.glyph_uv(
                x, y, x + w, y + h, clip_x0, clip_y0, clip_x1, clip_y1, uv[0], uv[1], uv[2], uv[3], color, cell
            )
            return used + 1
        cols = 5
        rows = 7
        span_u = (hud_glyph_advance(quad.glyph) - 1.0) / HUD_GLYPH_CELL
        span_v = 7.0 / HUD_GLYPH_CELL
        x += w * (1.0 - span_u) * 0.5
        y += h * (1.0 - span_v) * 0.5
        w *= span_u
        h *= span_v
    elif quad.shape != HUD_SHAPE_RECT:
        cols = min(max(Int(ceil(min(w, Float32(_MAX_RASTER_CELLS)))), 1), _MAX_RASTER_CELLS)
        rows = min(max(Int(ceil(min(h, Float32(_MAX_RASTER_CELLS)))), 1), _MAX_RASTER_CELLS)
    var cell_w = w / Float32(cols)
    var cell_h = h / Float32(rows)
    # The cells in the clip and in the pixel around it, over which the UI shader fades the edge of a rect.
    var first_col = Int(max(floor((clip_x0 - x - 1.0) / cell_w), 0.0))
    var end_col = Int(min(ceil((clip_x1 - x + 1.0) / cell_w), Float32(cols)))
    var first_row = Int(max(floor((clip_y0 - y - 1.0) / cell_h), 0.0))
    var end_row = Int(min(ceil((clip_y1 - y + 1.0) / cell_h), Float32(rows)))
    for row in range(first_row, end_row):
        var top = y + Float32(row) * cell_h
        var v = (1.0 - span_v) * 0.5 + (Float32(row) + 0.5) / Float32(rows) * span_v
        var run = 0
        for col in range(first_col, end_col + 1):
            var u = (1.0 - span_u) * 0.5 + (Float32(col) + 0.5) / Float32(cols) * span_u
            if col < end_col and quad.covers(u, v):
                run += 1
            elif run > 0:
                if used == len(target):
                    return used
                target[used] = UIPrimitive.panel_clipped(
                    x + Float32(col - run) * cell_w, top, x + Float32(col) * cell_w, top + cell_h,
                    clip_x0, clip_y0, clip_x1, clip_y1, color, 0, radius_px=0, border_px=0,
                )
                used += 1
                run = 0
    return used


@always_inline
def _ui_color(color: UInt32) -> UInt32:
    """Repacks a color of the HUD, with red in its low byte, in the byte order of the UI."""
    return rgba8(UInt8(color & 255), UInt8((color >> 8) & 255), UInt8((color >> 16) & 255), UInt8(color >> 24))
