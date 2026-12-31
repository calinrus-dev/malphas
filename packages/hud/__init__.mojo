"""Standalone Malphas game HUD and 2D draw list library (`malphas_hud`).

Quick-start:
    from hud import HudAnchor, HudBarStyle, HudCanvas, HudDrawList, HudQuad, draw_bar, rgba8
    var quads = List[HudQuad](length=1024, fill=HudQuad.EMPTY)  # Once, at startup
    var canvas = HudCanvas.fit(1920.0, 1080.0)
    var list = HudDrawList(Span(quads), canvas.area)
    draw_bar(list, canvas.place(HudAnchor.BOTTOM_LEFT, 320.0, 24.0, 32.0, 32.0), health, HudBarStyle(rgba8(210, 48, 48)))
    # Upload list.view()

The library never allocates. A list writes into storage of the caller, such as a mapped upload buffer.
"""

from .button import HudButton, HudFocus, HudInput, draw_button
from .draw_list import (
    HUD_SHAPE_ARROW,
    HUD_SHAPE_DIAMOND,
    HUD_SHAPE_DISC,
    HUD_SHAPE_GLYPH,
    HUD_SHAPE_RECT,
    HudDrawList,
    HudQuad,
    mix_rgba8,
    rgba8,
    verify_hud_layouts,
)
from .font import HUD_GLYPH_CELL, hud_glyph_advance, hud_glyph_bits
from .layout import HudAnchor, HudCanvas, HudRect
from .marker import HudMarker, draw_world_marker, project_world_marker
from .text import HudText, draw_text_ascii, measure_text_ascii
from .widgets import HudBarStyle, HudBlip, HudMinimap, draw_bar, draw_frame, draw_minimap, ease_bar_fill
