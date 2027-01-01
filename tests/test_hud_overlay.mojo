"""`hud_overlay` cuts the quads of a project to the view and keeps the pixels that stay in it."""

from std.benchmark import keep
from std.ffi import external_call
from std.math import inf, nan, sqrt
from std.memory import OpaquePointer
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_true
from abi.host import FrameState, HostIoTable
from hud import (
    HUD_SHAPE_ARROW, HUD_SHAPE_DIAMOND, HUD_SHAPE_DISC, HUD_SHAPE_GLYPH, HUD_SHAPE_RECT, HudDrawList, HudQuad, HudRect,
    draw_text_ascii, hud_glyph_advance, hud_glyph_bits,
)
from hud_overlay import HudFont, HudFontState, hud_draw_viewport, load_font_atlas
from ui.primitive import UI_KIND_GLYPH_MTSDF, UIPrimitive, f32_to_fp16, rgba8
from ui.ui import UiContext, UiFontMetrics, UiRect


def quad(shape: UInt8, x: Float32, y: Float32, w: Float32, h: Float32) -> HudQuad:
    return HudQuad(x, y, w, h, 0, 0, 65535, 65535, 0xFFFFFFFF, shape, UInt8(ord("R")), 90, 90)


def draw(quad: HudQuad, view: UiRect, capacity: Int = 4096, atlas: Bool = False) -> List[UIPrimitive]:
    var prims = List[UIPrimitive](length=capacity, fill=UIPrimitive.panel(0.0, 0.0, 0.0, 0.0, 0, 0))
    var ctx = UiContext()
    ctx.font_metrics.centered = atlas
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
    var pen = Float32(0.0)
    for i in range(16):
        var prims = draw(quads[i], UiRect(0.0, 0.0, 400.0, 28.0))
        var shown = UInt64(0)
        var advance = hud_glyph_advance(quads[i].glyph)
        for cell in range(35):
            var x = (pen + 0.5 + (Float32(cell % 5) + 0.5) * (advance - 1.0) / 5.0) * Float32(PIXEL)
            var y = (Float32(cell // 5) + 0.5) * Float32(PIXEL)
            shown |= UInt64(alpha(prims, x, y) > 0.5) << UInt64(cell)
        assert_equal(shown, hud_glyph_bits(quads[i].glyph))
        assert_true(shown != hud_glyph_bits(UInt8(ord("?"))))
        pen += advance


def test_the_atlas_gives_one_primitive_per_letter() raises:
    var view = UiRect(5.0, 7.0, 400.0, 200.0)
    var letter = quad(HUD_SHAPE_GLYPH, 10.0, 12.0, 56.0, 56.0)
    letter.color = 0x80402010
    # The atlas has 16 cells of 32 texels in a row, and a UV stays half a texel inside of its cell.
    for code in [33, 65, 126, 161, 193, 255]:
        letter.glyph = UInt8(code)
        var cell = code - 32 if code < 127 else code
        var prims = draw(letter, view, atlas=True)
        assert_equal(len(prims), 1)
        ref p = prims[0]
        assert_equal((p.kind, p.glyph_or_tex_id, p.fg_rgba8), (UI_KIND_GLYPH_MTSDF, UInt32(cell), rgba8(0x10, 0x20, 0x40, 0x80)))
        assert_equal((p.x0, p.y0, p.x1, p.y1), (Float32(15.0), Float32(19.0), Float32(71.0), Float32(75.0)))
        var u = Float32(cell % 16 * 32)
        var v = Float32(cell // 16 * 32)
        assert_equal(p.uv0_x_fp16, f32_to_fp16((u + 0.5) / 512.0))
        assert_equal(p.uv0_y_fp16, f32_to_fp16((v + 0.5) / 512.0))
        assert_equal(p.uv1_x_fp16, f32_to_fp16((u + 31.5) / 512.0))
        assert_equal(p.uv1_y_fp16, f32_to_fp16((v + 31.5) / 512.0))
    for code in [0, 32, 127, 160]:
        letter.glyph = UInt8(code)
        assert_equal(len(draw(letter, view, atlas=True)), 0)
    assert_equal(len(draw(quad(HUD_SHAPE_RECT, 0.0, 0.0, 9.0, 9.0), view, atlas=True)), 1)

    # A cut on each side by the draw list, then by the view, moves the clip and not the letter.
    for clip in [
        HudRect(20.0, 0.0, 400.0, 200.0), HudRect(0.0, 25.0, 400.0, 200.0), HudRect(0.0, 0.0, 40.0, 200.0),
        HudRect(0.0, 0.0, 400.0, 45.0),
    ]:
        for by_view in [False, True]:
            var quads = List[HudQuad](length=1, fill=HudQuad.EMPTY)
            var x = Float32(10.0) - (clip.x if by_view else Float32(0.0))
            var y = Float32(12.0) - (clip.y if by_view else Float32(0.0))
            var list = HudDrawList(Span(quads), HudRect(-100.0, -100.0, 900.0, 900.0) if by_view else clip)
            list.push(HudRect(x, y, 56.0, 56.0), 0xFFFFFFFF, HUD_SHAPE_GLYPH, 65)
            var area = UiRect(clip.x, clip.y, clip.w, clip.h) if by_view else UiRect(0.0, 0.0, 400.0, 200.0)
            var prims = draw(quads[0], area, atlas=True)
            assert_equal(len(prims), 1)
            ref p = prims[0]
            assert_almost_equal(p.x0, Float32(10.0), atol=2e-3)
            assert_almost_equal(p.y0, Float32(12.0), atol=2e-3)
            assert_almost_equal(p.x1, Float32(66.0), atol=2e-3)
            assert_almost_equal(p.y1, Float32(68.0), atol=2e-3)
            assert_equal((p.clip_x0, p.clip_y0), (max(clip.x, 10.0), max(clip.y, 12.0)))
            assert_equal((p.clip_x1, p.clip_y1), (min(clip.x + clip.w, 66.0), min(clip.y + clip.h, 68.0)))


# What the callbacks of the host share. They take no context, so the environment holds its address.
comptime FILE_AT = 0
comptime FILE_BYTES = 1
comptime FOLDER = 2  # First letter of the only path that exists
comptime READS = 3
comptime ALLOCATED = 4
comptime FREED = 5
comptime BREAKS = 6  # 1 for a disk that gives the size of a file and then fails to read it


def shelf() -> Pointer[UInt64, MutUntrackedOrigin]:
    var name = String("MALPHAS_ATLAS_SHELF\0")
    var text = external_call["getenv", Int](name.as_bytes().unsafe_ptr())
    keep(name)
    return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=external_call["atol", Int](text))


def open_shelf(slots: List[UInt64]):
    var name = String("MALPHAS_ATLAS_SHELF\0")
    var text = String(Int(slots.unsafe_ptr())) + "\0"
    _ = external_call["setenv", Int32](name.as_bytes().unsafe_ptr(), text.as_bytes().unsafe_ptr(), Int32(1))
    keep(name)
    keep(text)


def read_shelf(
    path: Pointer[UInt8, ImmAnyOrigin], out_buf: OpaquePointer[MutUntrackedOrigin], cap: UInt64,
    out_size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    var slots = shelf()
    slots[unsafe_offset=READS] += 1
    if UInt64(path[]) != slots[unsafe_offset=FOLDER]:
        out_size[] = 0
        return -1
    var size = slots[unsafe_offset=FILE_BYTES]
    out_size[] = size
    if size > cap:
        return -2
    _ = external_call["memcpy", Int](out_buf, Int(slots[unsafe_offset=FILE_AT]), size)
    return -Int32(slots[unsafe_offset=BREAKS])


def write_nothing(
    path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin], size: UInt64, flags: UInt32
) abi("C") -> Int32:
    return -1


def alloc_counted(bytes: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    shelf()[unsafe_offset=ALLOCATED] += bytes
    return external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(64), bytes)


def free_counted(pages: OpaquePointer[MutUntrackedOrigin], bytes: UInt64) abi("C"):
    shelf()[unsafe_offset=FREED] += bytes
    external_call["free", NoneType](pages)


def atlas_file(width: Int, height: Int, r8: Bool = True, version: UInt32 = 1) -> List[UInt8]:
    """A `.mui` whose texel `i` is `i * 7`, in every channel but red, which is `i`. All advances are 0.5,
    but the one of A is NaN and those of C and D are infinite."""
    var texels = width * height
    var file = List[UInt8](length=416 + texels * (1 if r8 else 4), fill=0)
    var magic = StaticString("MUIA0001").as_bytes()
    for i in range(8):
        file[i] = magic[i]
    var words = file.unsafe_ptr().unsafe_bitcast[UInt32]()
    words[unsafe_offset=2] = version
    words[unsafe_offset=3] = UInt32(width)
    words[unsafe_offset=4] = UInt32(height)
    words[unsafe_offset=5] = 64
    words[unsafe_offset=6] = UInt32(r8)
    var advances = file.unsafe_ptr().unsafe_offset(32).unsafe_bitcast[Float32]()
    for i in range(96):
        advances[unsafe_offset=i] = 0.5
    advances[unsafe_offset=33] = nan[DType.float32]()
    advances[unsafe_offset=35] = inf[DType.float32]()
    advances[unsafe_offset=36] = -inf[DType.float32]()
    for i in range(texels):
        if r8:
            file[416 + i] = UInt8(i * 7 & 255)
        else:
            words[unsafe_offset=104 + i] = UInt32(i * 7 & 255) * 0x01010100 | UInt32(i & 255)
    return file^


def put(mut slots: List[UInt64], file: List[UInt8]):
    slots[FILE_AT] = UInt64(Int(file.unsafe_ptr()))
    slots[FILE_BYTES] = UInt64(len(file))
    keep(slots)


def test_the_loader_takes_whole_files_of_the_known_format() raises:
    var slots: List[UInt64] = [0, 0, UInt64(ord("a")), 0, 0, 0, 0]
    open_shelf(slots)
    var io = HostIoTable(read_shelf, write_nothing, 0, 0, 0)
    for r8 in [True, False]:
        for folder in ["a", "d"]:  # assets/ of a package, deps/ of a checkout
            slots[FOLDER] = UInt64(ord(folder))
            var file = atlas_file(256, 320, r8)
            put(slots, file)
            var metrics = UiFontMetrics()
            var found = load_font_atlas(io, metrics, alloc_counted, free_counted)
            assert_true(Bool(found))
            var atlas = found.value()
            assert_equal((atlas.width, atlas.height, atlas.bytes), (UInt32(256), UInt32(320), UInt64(327680)))
            var texels = atlas.pages.unsafe_bitcast[UInt32]()
            for i in [0, 1, 255, 256, 256 * 320 - 1]:
                var gray = UInt32(i * 7 & 255)
                assert_equal(texels[unsafe_offset=i], gray * 0x01010100 | (gray if r8 else UInt32(i & 255)))
            assert_true(metrics.centered)
            assert_equal(metrics.advance_norm(66), Float32(0.5))
            for code in [65, 67, 68]:
                assert_equal(metrics.advance_norm(code), Float32(0.54))
            free_counted(atlas.pages, atlas.bytes)
            keep(file)

    var damaged = atlas_file(256, 256)
    damaged[7] = UInt8(ord("2"))
    var short = atlas_file(256, 256)
    _ = short.pop()
    var short_rgba = atlas_file(256, 256, r8=False)
    _ = short_rgba.pop()
    var header = atlas_file(0, 0)
    _ = header.pop()
    var refused = [
        damaged^, short^, short_rgba^, header^, atlas_file(256, 256, version=2), atlas_file(0, 256), atlas_file(256, 0),
        atlas_file(255, 256), atlas_file(256, 255), atlas_file(2049, 256), atlas_file(256, 2049), List[UInt8](),
        atlas_file(256, 256),
    ]
    slots[FOLDER] = UInt64(ord("a"))
    for i in range(len(refused)):
        slots[BREAKS] = UInt64(i == len(refused) - 1)  # Only the read of the last file fails.
        put(slots, refused[i])
        var metrics = UiFontMetrics()
        assert_true(not load_font_atlas(io, metrics, alloc_counted, free_counted), String("file ", i))
        assert_true(not metrics.centered and metrics.advances[33] == 0.62)
    keep(refused)
    assert_true(slots[ALLOCATED] > 0)
    assert_equal(slots[ALLOCATED], slots[FREED])


def test_the_player_font_waits_for_the_host() raises:
    var slots: List[UInt64] = [0, 0, UInt64(ord("a")), 0, 0, 0, 0]
    open_shelf(slots)
    var file = atlas_file(256, 256)
    put(slots, file)
    var io = HostIoTable(read_shelf, write_nothing, 0, 0, 0)
    var frame = FrameState(
        0, 1.0 / 60.0, 0.0, 1280, 720, 1.0, 0, 0.0, 0.0, 0, 0, 0, 1, 1, 0,
        0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 16384, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0,
    )
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    for uploads in [True, False]:
        var font = HudFont()
        assert_true(font.prepare(frame, alloc_counted, free_counted))
        assert_equal(frame.ui_atlas_dirty, UInt32(256 << 16 | 256))
        assert_true(frame.ui_atlas_rgba_ptr != 0)
        var reads = slots[READS]
        var held = slots[ALLOCATED] - slots[FREED]
        assert_equal(held, UInt64(262144))
        assert_true(not font.prepare(frame, alloc_counted, free_counted))  # The host has not copied the pages.
        assert_equal(slots[ALLOCATED] - slots[FREED], held)
        if uploads:
            frame.ui_atlas_dirty = 0
            for _ in range(2):
                assert_true(font.prepare(frame, alloc_counted, free_counted))
                assert_equal(slots[ALLOCATED], slots[FREED])
                assert_equal(frame.ui_atlas_rgba_ptr, UInt64(0))
        font.release(frame, free_counted)
        assert_equal(slots[ALLOCATED], slots[FREED])
        assert_equal((frame.ui_atlas_rgba_ptr, frame.ui_atlas_dirty), (UInt64(0), UInt32(0)))
        assert_equal(slots[READS], reads)

    slots[FOLDER] = 0
    keep(slots)
    var font = HudFont()
    for _ in range(2):
        assert_true(not font.prepare(frame, alloc_counted, free_counted))
        assert_true(font.state == HudFontState.missing)
        assert_equal(frame.ui_atlas_dirty, UInt32(0))
    font.release(frame, free_counted)
    assert_equal(slots[ALLOCATED], slots[FREED])
    keep(io)
    keep(file)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
