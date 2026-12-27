"""`hud_overlay` cuts the quads of a project to the view and keeps the pixels that stay in it."""

from std.benchmark import keep
from std.math import sqrt
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_true
from hud import (
    HUD_SHAPE_ARROW, HUD_SHAPE_DIAMOND, HUD_SHAPE_DISC, HUD_SHAPE_GLYPH, HUD_SHAPE_RECT, HudDrawList, HudQuad, HudRect,
    draw_text_ascii, hud_glyph_bits,
)
from hud_overlay import hud_draw_viewport
from ui.primitive import UIPrimitive
from ui.ui import UiContext, UiRect


def quad(shape: UInt8, x: Float32, y: Float32, w: Float32, h: Float32) -> HudQuad:
    return HudQuad(x, y, w, h, 0, 0, 65535, 65535, 0xFFFFFFFF, shape, UInt8(ord("R")), 90, 90)


def draw(quad: HudQuad, view: UiRect, capacity: Int = 4096) -> List[UIPrimitive]:
    var prims = List[UIPrimitive](length=capacity, fill=UIPrimitive.panel(0.0, 0.0, 0.0, 0.0, 0, 0))
    var ctx = UiContext()
    ctx.out_prims_ptr = UInt64(Int(prims.unsafe_ptr()))
    ctx.out_cap = capacity
    hud_draw_viewport([quad], view, ctx)
    keep(prims)
    prims.shrink(ctx.prim_count)
    return prims^


def alpha(prims: List[UIPrimitive], x: Float32, y: Float32) -> Float32:
    """Opacity of the pixel with that center in `fs_ui`, which fades a rect over half a pixel on each side of its edge."""
    var sum = Float32(0.0)
    for p in prims:
        if x < p.clip_x0 or y < p.clip_y0 or x > p.clip_x1 or y > p.clip_y1:
            continue
        var dx = abs(x - 0.5 * (p.x0 + p.x1)) - 0.5 * (p.x1 - p.x0)
        var dy = abs(y - 0.5 * (p.y0 + p.y1)) - 0.5 * (p.y1 - p.y0)
        var outside = sqrt(max(dx, 0.0) * max(dx, 0.0) + max(dy, 0.0) * max(dy, 0.0))
        sum += min(max(0.5 - outside - min(max(dx, dy), 0.0), 0.0), 1.0)
    return sum


def test_a_view_shows_what_the_whole_shape_has_there() raises:
    # The right and bottom edges pass just after a pixel center, which still belongs to the view.
    var view = UiRect(100.25, 50.625, 40.375, 30.0)
    var around = UiRect(0.25, 0.625, 400.0, 400.0)
    var cases = [
        quad(HUD_SHAPE_RECT, -10.5, -8.25, 48.0, 90.0), quad(HUD_SHAPE_GLYPH, -20.5, -30.25, 60.0, 84.0),
        quad(HUD_SHAPE_DISC, -10.5, -8.25, 48.0, 64.0), quad(HUD_SHAPE_DIAMOND, 14.75, 9.5, 48.0, 48.0),
        quad(HUD_SHAPE_ARROW, -30.5, -20.75, 96.0, 80.0), quad(HUD_SHAPE_DISC, 3.5, 4.25, 20.0, 20.0),
    ]
    for cut in cases:
        var shown = draw(cut, view)
        var whole = draw(quad(cut.shape, cut.x + 100.0, cut.y + 50.0, cut.w, cut.h), around)
        var lit = 0
        for row in range(30):
            for col in range(41):
                var x = Float32(col) + 100.5
                var y = Float32(row) + 51.5
                var expected = alpha(whole, x, y)
                assert_almost_equal(alpha(shown, x, y), expected, atol=1e-4)
                lit += Int(expected > 0.5)
        assert_true(lit > 200 and lit < 30 * 41)


def test_an_oversized_shape_costs_what_the_view_shows() raises:
    # 8,000 px across, so nearly all of its rows and columns are out of the view.
    var view = UiRect(0.0, 0.0, 64.0, 48.0)
    var disc = draw(quad(HUD_SHAPE_DISC, -3968.0, -3976.0, 8000.0, 8000.0), view, capacity=64)
    assert_true(len(disc) <= 48)
    for p in disc:
        assert_true(p.x0 > -4.0 and p.x1 < 68.0)
    for row in range(48):
        for col in range(64):
            assert_almost_equal(alpha(disc, Float32(col) + 0.5, Float32(row) + 0.5), Float32(1.0), atol=1e-3)
    # The view is on a corner that the diamond leaves empty.
    assert_equal(len(draw(quad(HUD_SHAPE_DIAMOND, 0.0, 0.0, 8000.0, 8000.0), view, capacity=64)), 0)


def test_latin1_text_shows_the_cells_of_its_glyphs() raises:
    comptime PIXEL = 4
    var text = "\u00e1\u00e9\u00ed\u00f3\u00fa\u00f1\u00bf\u00a1\u00c1\u00c9\u00cd\u00d3\u00da\u00d1\u00dc\u00fc"
    var quads = List[HudQuad](length=16, fill=HudQuad.EMPTY)
    var list = HudDrawList(Span(quads), HudRect(0.0, 0.0, 400.0, 28.0))
    draw_text_ascii(list, text, 0.0, 0.0, Float32(PIXEL), 0xFFFFFFFF)
    assert_equal(list.count, 16)
    for i in range(16):
        var prims = draw(quads[i], UiRect(0.0, 0.0, 400.0, 28.0))
        var shown = UInt64(0)
        for cell in range(35):
            var x = Float32((i * 6 + cell % 5) * PIXEL) + 1.5
            var y = Float32(cell // 5 * PIXEL) + 1.5
            shown |= UInt64(alpha(prims, x, y) > 0.5) << UInt64(cell)
        assert_equal(shown, hud_glyph_bits(quads[i].glyph))
        assert_true(shown != hud_glyph_bits(UInt8(ord("?"))))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
