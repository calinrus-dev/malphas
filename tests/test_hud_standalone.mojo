"""Standalone isolated verification test for `malphas_hud` (`math` only)."""

from std.math import nan
from std.memory import bitcast
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true
from hud import (
    HUD_GLYPH_CELL,
    HUD_SHAPE_ARROW,
    HUD_SHAPE_DIAMOND,
    HUD_SHAPE_DISC,
    HUD_SHAPE_GLYPH,
    HUD_SHAPE_RECT,
    HudAnchor,
    HudBarStyle,
    HudBlip,
    HudButton,
    HudCanvas,
    HudDrawList,
    HudFocus,
    HudInput,
    HudMinimap,
    HudQuad,
    HudRect,
    HudText,
    draw_bar,
    draw_button,
    draw_minimap,
    draw_text_ascii,
    draw_world_marker,
    ease_bar_fill,
    hud_glyph_advance,
    hud_glyph_bits,
    measure_text_ascii,
    mix_rgba8,
    project_world_marker,
    rgba8,
    verify_hud_layouts,
)
from math import Mat4f, Vec2f, Vec3f, Vec4f

comptime SCREEN = HudRect(0.0, 0.0, 1280.0, 720.0)
comptime WHITE: UInt32 = 0xFFFFFFFF


def storage(capacity: Int = 256) -> List[HudQuad]:
    return List[HudQuad](length=capacity, fill=HudQuad.EMPTY)


def rect_of(q: HudQuad) -> HudRect:
    return HudRect(q.x, q.y, q.w, q.h)


def assert_rect(got: HudRect, x: Float32, y: Float32, w: Float32, h: Float32) raises:
    assert_true(got == HudRect(x, y, w, h), String(t"got {got.x} {got.y} {got.w} {got.h}, expected {x} {y} {w} {h}"))


def test_anchors_and_scale() raises:
    verify_hud_layouts()
    var anchors = [
        HudAnchor.TOP_LEFT, HudAnchor.TOP, HudAnchor.TOP_RIGHT,
        HudAnchor.LEFT, HudAnchor.CENTER, HudAnchor.RIGHT,
        HudAnchor.BOTTOM_LEFT, HudAnchor.BOTTOM, HudAnchor.BOTTOM_RIGHT,
    ]
    var parent = HudRect(100.0, 50.0, 801.0, 600.0)
    # The odd width centers on a half pixel, which rounds up.
    var xs: List[Float32] = [110.0, 461.0, 791.0]
    var ys: List[Float32] = [55.0, 345.0, 625.0]
    for i in range(9):
        assert_rect(parent.place(anchors[i], 100.0, 20.0, 10.0, 5.0), xs[i % 3], ys[i // 3], 100.0, 20.0)

    var uhd = HudCanvas.fit(3840.0, 2160.0)
    assert_rect(uhd.place(HudAnchor.BOTTOM_RIGHT, 200.0, 20.0, 16.0, 8.0), 3408.0, 2104.0, 400.0, 40.0)
    # The narrow side sets the scale, and hairlines survive a small one.
    assert_equal(HudCanvas.fit(960.0, 1080.0).scale, Float32(0.5))
    assert_equal(HudCanvas.fit(1920.0, 1080.0, user_scale=1.5).px(10.0), Float32(15.0))
    assert_equal(HudCanvas.fit(480.0, 270.0).px(1.0), Float32(1.0))
    assert_equal(uhd.px(0.0), Float32(0.0))


def test_clip_and_capacity() raises:
    var quads = storage(3)
    var list = HudDrawList(Span(quads), SCREEN)
    list.clip = list.clip.intersect(HudRect(100.0, 100.0, 50.0, 2000.0))
    assert_rect(list.clip, 100.0, 100.0, 50.0, 620.0)
    list.push(HudRect(80.0, 90.0, 40.0, 40.0), WHITE)
    var q = list.view()[0]
    assert_rect(rect_of(q), 100.0, 100.0, 20.0, 30.0)
    assert_equal(q.u0, UInt16(32768))
    assert_equal(q.v0, UInt16(16384))
    assert_equal(q.u1, UInt16(65535))
    assert_equal(q.v1, UInt16(65535))
    var nan = Float32(0.0) / Float32(0.0)
    for rect in [HudRect(150.0, 100.0, 9.0, 9.0), HudRect(110.0, 110.0, 0.0, 9.0), HudRect(nan, 110.0, 9.0, 9.0)]:
        list.push(rect, WHITE)
    assert_equal(list.count, 1)
    list.clip = SCREEN
    for _ in range(4):
        list.push(HudRect(0.0, 0.0, 9.0, 9.0), WHITE)
    assert_equal(list.count, 3)
    assert_equal(list.dropped, 2)


def test_bar_fill() raises:
    var red = rgba8(200, 40, 40)
    var style = HudBarStyle(red)
    var nan = Float32(0.0) / Float32(0.0)
    var fractions: List[Float32] = [-1.0, 0.0, nan, 1e-6, 0.5, 1.0, 7.0]
    var widths: List[Float32] = [0.0, 0.0, 0.0, 1.0, 50.0, 100.0, 100.0]
    for i in range(len(fractions)):
        var quads = storage()
        var list = HudDrawList(Span(quads), SCREEN)
        draw_bar(list, HudRect(10.0, 20.0, 104.0, 14.0), fractions[i], style)
        # Four border edges and the background come first.
        assert_rect(rect_of(quads[4]), 12.0, 22.0, 100.0, 10.0)
        assert_equal(list.count, 5 if widths[i] == 0.0 else 6)
        if widths[i] > 0.0:
            assert_rect(rect_of(quads[5]), 12.0, 22.0, widths[i], 10.0)

    # At 2 Hz the pulse peaks after a quarter of a second. Above the threshold the color is steady.
    var colors = storage()
    var list = HudDrawList(Span(colors), SCREEN)
    for fraction in [Float32(0.25), 0.26]:
        for time_s in [Float32(0.0), 0.25, 0.5]:
            draw_bar(list, HudRect(0.0, 0.0, 104.0, 14.0), fraction, style, time_s)
    var expected = [red, style.low, red, red, red, red]
    for i in range(6):
        assert_equal(colors[i * 6 + 5].color, expected[i])
    assert_equal(mix_rgba8(rgba8(0, 255, 10, 0), rgba8(255, 0, 20, 255), 0.5), rgba8(128, 128, 15, 128))

    var shown = Float32(1.0)
    for _ in range(200):
        var eased = ease_bar_fill(shown, 0.2, 8.0, 0.5)
        assert_true(eased <= shown and eased >= 0.2)
        shown = eased
    assert_almost_equal(shown, Float32(0.2), atol=1e-6)


def blip_centers(minimap: HudMinimap, blips: Span[HudBlip, _]) raises -> List[Vec2f]:
    """Offsets of the drawn blips from the center of a 212 px map, and checks the arrow and the containment."""
    var rect = HudRect(1000.0, 20.0, 212.0, 212.0)
    var quads = storage()
    var list = HudDrawList(Span(quads), SCREEN)
    draw_minimap(list, rect, minimap, blips)
    var out = List[Vec2f]()
    for q in list.view():
        assert_true(rect_of(q).intersect(rect) == rect_of(q))
        if q.shape == HUD_SHAPE_DISC:
            out.append(Vec2f(q.x + 4.0 - 1106.0, q.y + 4.0 - 126.0))
    var arrow = quads[list.count - 5]
    assert_equal(arrow.shape, HUD_SHAPE_ARROW)
    assert_equal(arrow.dir_x, Int8(0) if minimap.heading_up else Int8(127))
    assert_equal(arrow.dir_y, Int8(-127) if minimap.heading_up else Int8(0))
    return out^


def test_minimap_blips() raises:
    # 100 px from the center to the limit of a blip, for 50 m. The player looks along +X.
    var center = Vec3f(10.0, 0.0, 10.0)
    var blips = [
        HudBlip(Vec3f(20.0, 9.0, 10.0), WHITE),
        HudBlip(Vec3f(10.0, 0.0, -10.0), WHITE),
        HudBlip(Vec3f(210.0, 0.0, -90.0), WHITE),
        HudBlip(Vec3f(210.0, 0.0, 10.0), WHITE, pinned=False),
    ]
    var forward = Vec3f(3.0, 1.0, 0.0)
    var north = blip_centers(HudMinimap(center, forward, 50.0), Span(blips))
    # Pinned blips keep their bearing. The last one is out of range and is not drawn.
    var expected = [Vec2f(20.0, 0.0), Vec2f(0.0, -40.0), Vec2f(100.0, -50.0)]
    var turned = [Vec2f(0.0, -20.0), Vec2f(-40.0, 0.0), Vec2f(-50.0, -100.0)]
    var heading = blip_centers(HudMinimap(center, forward, 50.0, heading_up=True), Span(blips))
    assert_equal(len(north), 3)
    assert_equal(len(heading), 3)
    for i in range(3):
        assert_equal(north[i].x, expected[i].x)
        assert_equal(north[i].y, expected[i].y)
        assert_equal(heading[i].x, turned[i].x)
        assert_equal(heading[i].y, turned[i].y)


def test_world_markers() raises:
    var eye = Vec3f(0.0, 2.0, 5.0)
    # Vertical field of view of 1 rad at 16:9, near 0.1 and far 100, with Y down in clip space.
    comptime F = Float32(1.8304877)
    var projection = Mat4f(
        Vec4f(F * 9.0 / 16.0, 0.0, 0.0, 0.0), Vec4f(0.0, -F, 0.0, 0.0),
        Vec4f(0.0, 0.0, -100.0 / 99.9, -1.0), Vec4f(0.0, 0.0, -10.0 / 99.9, 0.0),
    )
    var view_proj = projection.mul(Mat4f.look_at(eye, Vec3f(0.0, 2.0, 0.0)))
    var near = project_world_marker(view_proj, Vec3f(1.0, 3.0, 0.0), SCREEN, 20.0)
    assert_true(near.on_screen)
    # The target is 1 m right, 1 m up and 5 m ahead.
    assert_almost_equal(near.position.x, 640.0 + F * 9.0 / 16.0 / 5.0 * 640.0, atol=1e-3)
    assert_almost_equal(near.position.y, 360.0 - F / 5.0 * 360.0, atol=1e-3)
    assert_almost_equal(near.depth, Float32(5.0), atol=1e-5)

    # Off-screen targets, in front and then behind, with the edge point and the direction to turn.
    var points = [
        Vec3f(90.0, 2.0, 0.0), Vec3f(-90.0, 2.0, 0.0), Vec3f(0.0, 90.0, 0.0), Vec3f(0.0, -90.0, 0.0),
        Vec3f(1.0, 2.0, 9.0), Vec3f(-1.0, 2.0, 9.0), Vec3f(0.0, 3.0, 9.0), Vec3f(0.0, 2.0, 9.0), eye,
    ]
    var edges = [
        Vec2f(1260.0, 360.0), Vec2f(20.0, 360.0), Vec2f(640.0, 20.0), Vec2f(640.0, 700.0),
        Vec2f(1260.0, 360.0), Vec2f(20.0, 360.0), Vec2f(640.0, 20.0), Vec2f(640.0, 700.0), Vec2f(640.0, 700.0),
    ]
    for i in range(len(points)):
        var m = project_world_marker(view_proj, points[i], SCREEN, 20.0)
        assert_false(m.on_screen)
        assert_almost_equal(m.position.x, edges[i].x, atol=1e-3)
        assert_almost_equal(m.position.y, edges[i].y, atol=1e-3)
        assert_almost_equal(m.direction.dot(m.direction), Float32(1.0), atol=1e-6)

    var quads = storage()
    var list = HudDrawList(Span(quads), SCREEN)
    draw_world_marker(list, near, 16.0, WHITE)
    draw_world_marker(list, project_world_marker(view_proj, points[4], SCREEN, 20.0), 16.0, WHITE)
    assert_equal(quads[0].shape, HUD_SHAPE_DIAMOND)
    assert_rect(rect_of(quads[1]), 1252.0, 352.0, 16.0, 16.0)
    # The arrow points right: ink at the tip and none in the corners.
    assert_equal(quads[1].dir_x, Int8(127))
    assert_true(quads[1].covers(0.95, 0.5))
    assert_false(quads[1].covers(0.95, 0.1) or quads[1].covers(0.05, 0.5))


def assert_bits(glyph: HudQuad, rows: List[String]) raises:
    """The 5 by 7 cells fill the middle of the quad: the advance less a font pixel, by the height of a capital."""
    var width = (hud_glyph_advance(glyph.glyph) - 1.0) / HUD_GLYPH_CELL
    for row in range(7):
        for column in range(5):
            var u = 0.5 + (Float32(column) - 2.0) * width / 5.0
            var v = 0.5 + (Float32(row) - 3.0) / HUD_GLYPH_CELL
            assert_equal(glyph.covers(u, v), rows[row].as_bytes()[column] == 35)
    for edge in [Float32(-1.0), Float32(1.0)]:
        assert_false(glyph.covers(0.5 + edge * (width * 0.5 + 0.01), 0.5))
        assert_false(glyph.covers(0.5, 0.5 + edge * 0.26))


def test_text_quads() raises:
    var quads = storage()
    var list = HudDrawList(Span(quads), SCREEN)
    draw_text_ascii(list, "A g\n\u00e9", 10.0, 20.0, 2.0, WHITE)
    assert_equal(list.count, 3)
    # Advances of 96, 45, 89 and 91 sixteenths. The cell of 28 pixels is centered on each and on the capitals.
    assert_rect(rect_of(quads[0]), 2.0, 13.0, 28.0, 28.0)
    assert_rect(rect_of(quads[1]), 19.1875, 13.0, 28.0, 28.0)
    assert_rect(rect_of(quads[2]), 1.6875, 37.0, 28.0, 28.0)
    assert_equal(quads[2].glyph, UInt8(0xE9))
    var size = measure_text_ascii("A g\n\u00e9", 2.0)
    assert_equal(size.x, Float32(28.75))
    assert_equal(size.y, Float32(38.0))
    assert_equal(measure_text_ascii("WIDE", 1.0).x, Float32(23.875))  # 137, 50, 107 and 88 sixteenths
    assert_equal(measure_text_ascii("", 2.0).y, Float32(0.0))

    assert_bits(quads[0], [".###.", "#...#", "#...#", "#####", "#...#", "#...#", "#...#"])
    assert_equal(hud_glyph_advance(31), Float32(0.0))
    assert_equal(hud_glyph_advance(127), Float32(0.0))
    var label = HudText("FPS ")
    label.append_int(0)
    label.append(" ")
    label.append_int(-42)
    label.append(" ")
    label.append_int(7, min_digits=3)
    label.append(" ")
    label.append_int(Int.min)
    assert_equal(String(label.view()), "FPS 0 -42 007 -9223372036854775808")
    var short = HudText[4]("12345")
    assert_equal(String(short.view()), "1234")
    # Two, three and four bytes of UTF-8 that the font lacks take one `?` each, also in the last place.
    for text in ["abc\u0100", "abc\u20ac", "abc\U0001F600!", "abc\u0085"]:
        assert_equal(String(HudText[4](text).view()), "abc?")


def test_latin1_text() raises:
    for a in range(33, 256):
        if 127 <= a <= 160:
            continue
        for b in range(32, a):
            assert_true(hud_glyph_bits(UInt8(a)) != hud_glyph_bits(UInt8(b)))

    var text = "\u00e1\u00e9\u00ed\u00f3\u00fa\u00f1\u00bf\u00a1\u00c1\u00c9\u00cd\u00d3\u00da\u00d1\u00dc\u00fc"
    var codes: List[UInt8] = [
        0xE1, 0xE9, 0xED, 0xF3, 0xFA, 0xF1, 0xBF, 0xA1, 0xC1, 0xC9, 0xCD, 0xD3, 0xDA, 0xD1, 0xDC, 0xFC,
    ]
    var quads = storage()
    var list = HudDrawList(Span(quads), SCREEN)
    var label = HudText(text)
    assert_equal(String(label.view()), text)
    draw_text_ascii(list, label.view(), 10.0, 20.0, 2.0, WHITE)
    assert_equal(list.count, len(codes))
    var sixteenths = [90, 91, 47, 96, 94, 95, 78, 41, 96, 88, 50, 114, 108, 111, 108, 94]
    var pen = 0
    for i in range(len(codes)):
        assert_equal(quads[i].glyph, codes[i])
        var x = 10.0 + Float32(pen) / 8.0 + Float32(sixteenths[i]) / 16.0 - 14.0
        assert_rect(rect_of(quads[i]), x, 13.0, 28.0, 28.0)
        pen += sixteenths[i]
    assert_equal(measure_text_ascii(text, 2.0).x, Float32(175.125))
    assert_bits(quads[0], ["...#.", "..#..", ".###.", "....#", ".####", "#...#", ".####"])

    # A space that does not break advances like the other one, and the ends of the range are not `?`.
    list.count = 0
    draw_text_ascii(list, "\u00a0\u00ff\u0100\u007f", 10.0, 20.0, 2.0, WHITE)
    assert_equal(list.count, 3)
    assert_equal(quads[0].x, Float32(6.875))
    assert_equal(quads[0].glyph, UInt8(0xFF))
    assert_equal(quads[1].glyph, UInt8(ord("?")))
    assert_equal(quads[2].glyph, UInt8(ord("?")))

    # A cut drops the whole character and what follows it.
    var cut = HudText[4]("abc\u00e9d")
    cut.append_int(5)
    assert_equal(String(cut.view()), "abc")
    assert_equal(String(HudText[5]("abc\u00e9d").view()), "abc\u00e9")


def build_widgets(mut list: HudDrawList, blips: Span[HudBlip, _]):
    """2,048 widgets, a quarter of each kind, with inexact scales and some of them clipped."""
    var canvas = HudCanvas.fit(1711.0, 963.0, user_scale=1.1)
    var view_proj = Mat4f(
        Vec4f(0.91, 0.02, -0.11, -0.1), Vec4f(0.03, -1.7, 0.2, 0.19),
        Vec4f(0.1, 0.3, -1.0, -0.97), Vec4f(0.7, 3.1, 4.9, 5.0),
    )
    for i in range(512):
        var t = Float32(i) / 512.0  # Exact, so the inputs do not depend on contraction
        var x = canvas.px(Float32(i % 32) * 57.0)
        var y = canvas.px(Float32(i // 32) * 61.0)
        draw_bar(list, HudRect(x, y, canvas.px(90.0), canvas.px(12.0)), t, HudBarStyle(rgba8(200, 40, 40)), t * 9.7)
        var label = HudText("SCORE ")
        label.append_int(i * 7919)
        draw_text_ascii(list, label.view(), x, y, canvas.px(2.0), WHITE)
        var forward = Vec3f(t - 0.37, 0.0, 0.61 - t)
        draw_minimap(list, HudRect(x, y, canvas.px(120.0), canvas.px(120.0)), HudMinimap(Vec3f(t, 0.0, -t), forward, 33.3, i % 2 == 0), blips)
        var point = Vec3f(t * 31.0 - 13.0, t * 7.0 - 3.0, t * 23.0 - 11.0)
        draw_world_marker(list, project_world_marker(view_proj, point, canvas.area, 24.0), canvas.px(16.0), WHITE)


def world_blips() -> List[HudBlip]:
    return [
        HudBlip(Vec3f(3.1, 0.0, -7.7), WHITE), HudBlip(Vec3f(-41.3, 0.0, 12.9), WHITE),
        HudBlip(Vec3f(17.9, 5.0, 28.3), WHITE), HudBlip(Vec3f(0.3, 0.0, 90.1), WHITE, HUD_SHAPE_RECT, False),
    ]


def test_build_is_deterministic() raises:
    var blips = world_blips()
    var hashes = List[UInt64]()
    for _ in range(2):
        var quads = storage(16384)
        var list = HudDrawList(Span(quads), HudRect(40.0, 30.0, 1600.0, 900.0))
        build_widgets(list, Span(blips))
        assert_equal(list.dropped, 0)
        var hash = UInt64(0xCBF29CE484222325)
        for q in list.view():
            var rect = bitcast[DType.uint64, 2](SIMD[DType.float32, 4](q.x, q.y, q.w, q.h))
            var uv = bitcast[DType.uint64, 1](SIMD[DType.uint16, 4](q.u0, q.v0, q.u1, q.v1))
            var tags = bitcast[DType.uint32, 1](SIMD[DType.uint8, 4](q.shape, q.glyph, UInt8(q.dir_x), UInt8(q.dir_y)))
            for word in [rect[0], rect[1], uv[0], UInt64(q.color) << 32 | UInt64(tags[0])]:
                hash = (hash ^ word) * 0x100000001B3
        hashes.append(hash)
    assert_equal(hashes[0], hashes[1])
    assert_equal(hashes[0], 10056511410762038060)  # The same bits at -O0 and -O3



def test_clamps_glyph_bounds_and_tiny_widgets() raises:
    assert_equal(mix_rgba8(0x00000000, 0xFFFFFFFF, Float32(1.5)), UInt32(0xFFFFFFFF))
    assert_equal(mix_rgba8(0x00000000, 0xFFFFFFFF, Float32(-0.5)), UInt32(0x00000000))
    assert_equal(mix_rgba8(0x00000000, 0xFFFFFFFF, nan[DType.float32]()), UInt32(0x00000000))

    var quads = storage()
    var list = HudDrawList(Span(quads), HudRect(0.0, 0.0, 100.0, 100.0))
    list.push(HudRect(0.0, 0.0, 10.0, 10.0), WHITE, HUD_SHAPE_ARROW, 0, Float32(1.5), Float32(-1.5))
    assert_equal(quads[0].dir_x, Int8(127))
    assert_equal(quads[0].dir_y, Int8(-127))
    list.push(HudRect(0.0, 0.0, 10.0, 10.0), WHITE, HUD_SHAPE_ARROW, 0, nan[DType.float32](), Float32(0.0))
    assert_equal(quads[1].dir_x, Int8(0))

    assert_equal(hud_glyph_bits(0), UInt64(0))
    for code in range(127, 161):  # Up to the space that does not break
        assert_equal(hud_glyph_bits(UInt8(code)), UInt64(0))
    var g0 = HudQuad(0.0, 0.0, 5.0, 7.0, 0, 0, 65535, 65535, WHITE, HUD_SHAPE_GLYPH, 0, 0, 0)
    var g127 = HudQuad(0.0, 0.0, 5.0, 7.0, 0, 0, 65535, 65535, WHITE, HUD_SHAPE_GLYPH, 127, 0, 0)
    var ga = HudQuad(0.0, 0.0, 5.0, 7.0, 0, 0, 65535, 65535, WHITE, HUD_SHAPE_GLYPH, UInt8(ord("A")), 0, 0)
    assert_false(g0.covers(0.5, 0.5))
    assert_false(g127.covers(0.5, 0.5))
    assert_false(ga.covers(-0.1, 0.5) or ga.covers(1.0, 0.5) or ga.covers(0.5, -0.1) or ga.covers(0.5, 1.0))

    var bar_q = storage()
    var bar_l = HudDrawList(Span(bar_q), HudRect(0.0, 0.0, 100.0, 100.0))
    draw_bar(bar_l, HudRect(0.0, 0.0, 1.0, 10.0), Float32(0.5), HudBarStyle(rgba8(255, 0, 0), border_px=2.0))
    for i in range(bar_l.count):
        assert_true(bar_q[i].x >= 0.0 and bar_q[i].x + bar_q[i].w <= 1.0)
        assert_true(bar_q[i].color != rgba8(255, 0, 0))

    var blips: List[HudBlip] = [HudBlip(Vec3f(10.0, 0.0, 0.0), rgba8(255, 0, 0))]
    var mm_q = storage()
    var mm_l = HudDrawList(Span(mm_q), HudRect(0.0, 0.0, 100.0, 100.0))
    draw_minimap(mm_l, HudRect(0.0, 0.0, 4.0, 4.0), HudMinimap(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 0.0, -1.0), Float32(10.0)), Span(blips))
    for i in range(mm_l.count):
        assert_true(mm_q[i].color != rgba8(255, 0, 0))
    var mm0_q = storage()
    var mm0_l = HudDrawList(Span(mm0_q), HudRect(0.0, 0.0, 100.0, 100.0))
    draw_minimap(mm0_l, HudRect(0.0, 0.0, 100.0, 100.0), HudMinimap(Vec3f(0.0, 0.0, 0.0), Vec3f(0.0, 0.0, -1.0), Float32(0.0)), Span(blips))
    for i in range(mm0_l.count):
        assert_true(mm0_q[i].color != rgba8(255, 0, 0))


@fieldwise_init
struct ButtonTick(TrivialRegisterPassable):
    var input: HudInput
    var chosen: UInt32
    var focused: UInt32


def mouse(x: Float32, y: Float32, pressed: Bool = False, released: Bool = False, held: Bool = False) -> HudInput:
    return HudInput(x, y, True, True, pressed, released, held, 0, False)


def click(x: Float32, y: Float32) -> HudInput:
    return mouse(x, y, pressed=True, released=True)


def key(step: Int = 0, accept: Bool = False) -> HudInput:
    return HudInput(0.0, 0.0, False, False, False, False, False, step, accept)


def test_buttons_with_pointer_and_keys() raises:
    var buttons: List[HudButton] = [
        HudButton(1, HudRect(0.0, 0.0, 100.0, 20.0), True),
        HudButton(2, HudRect(0.0, 30.0, 100.0, 20.0), False),
        HudButton(3, HudRect(0.0, 60.0, 100.0, 20.0), True),
        HudButton(4, HudRect(50.0, 60.0, 100.0, 20.0), True),
    ]
    var rests = HudInput(10.0, 5.0, True, False, False, False, False, 1, False)  # Over button 1, without a move
    var ticks: List[ButtonTick] = [
        ButtonTick(key(accept=True), 0, 1),  # The press that opened the menu
        ButtonTick(click(0.0, 0.0), 1, 1),
        ButtonTick(click(100.0, 0.0), 0, 1),
        ButtonTick(click(99.5, 19.5), 1, 1),
        ButtonTick(click(10.0, 20.0), 0, 1),
        ButtonTick(click(60.0, 65.0), 4, 4),  # Over 3 and 4
        ButtonTick(click(10.0, 35.0), 0, 4),  # Disabled
        ButtonTick(mouse(10.0, 65.0, pressed=True, held=True), 0, 3),
        ButtonTick(mouse(12.0, 65.0, held=True), 0, 3),
        ButtonTick(mouse(12.0, 65.0, released=True), 3, 3),
        ButtonTick(mouse(10.0, 5.0, pressed=True, held=True), 0, 1),
        ButtonTick(mouse(200.0, 5.0, released=True), 0, 1),  # Released outside
        ButtonTick(mouse(200.0, 5.0, pressed=True, held=True), 0, 1),
        ButtonTick(mouse(10.0, 5.0, released=True), 0, 1),  # Pressed outside
        ButtonTick(key(1), 0, 3),
        ButtonTick(key(1), 0, 4),
        ButtonTick(key(1), 0, 1),
        ButtonTick(key(-1), 0, 4),
        ButtonTick(key(-1), 0, 3),
        ButtonTick(key(accept=True), 3, 3),
        ButtonTick(rests, 0, 4),
        ButtonTick(key(accept=True), 4, 4),
    ]
    var focus = HudFocus.NONE
    for i in range(len(ticks)):
        var chosen = focus.update(ticks[i].input, Span(buttons))
        assert_equal((chosen, focus.focused), (ticks[i].chosen, ticks[i].focused), String("tick ", i))

    _ = buttons.pop()  # The focused button goes away.
    assert_equal((focus.update(key(accept=True), Span(buttons)), focus.focused), (UInt32(0), UInt32(1)))
    buttons[0].enabled = False
    buttons[2].enabled = False
    assert_equal((focus.update(click(10.0, 5.0), Span(buttons)), focus.focused), (UInt32(0), UInt32(0)))
    buttons.clear()
    assert_equal((focus.update(key(1, True), Span(buttons)), focus.focused), (UInt32(0), UInt32(0)))


def test_button_drawing() raises:
    var button = HudButton(1, HudRect(10.0, 10.0, 100.0, 20.0), True)
    var focus = HudFocus.NONE
    var fills = List[UInt32]()  # Disabled, plain, under the pointer, pressed
    for state in range(4):
        button.enabled = state > 0
        focus.hovered = 1 if state > 1 else 0
        focus.pressed = 1 if state > 2 else 0
        focus.focused = 1 if state > 2 else 0
        var quads = storage()
        var list = HudDrawList(Span(quads), SCREEN)
        draw_button(list, button, "OK", focus, 2.0)
        assert_equal(list.count, 7 if state > 2 else 3)
        assert_true(quads[0].color not in fills)
        fills.append(quads[0].color)
        # The O of a label of 26.875 by 14 pixels, which starts at (47, 13)
        assert_rect(rect_of(quads[list.count - 2]), 40.125, 6.0, 28.0, 28.0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
