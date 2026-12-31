"""Text in the built-in font, and a fixed-size buffer to compose it."""

from .draw_list import HUD_SHAPE_GLYPH, HudDrawList
from .font import HUD_GLYPH_CELL, hud_glyph_advance
from .layout import HudRect, snap_px
from math import Vec2f

comptime _LINE: Float32 = 12.0  # From one line to the next in font pixels, so that no accent meets a descender
comptime _CAPITAL: Float32 = 7.0  # Height of a capital


@always_inline
def _is_continuation(byte: UInt8) -> Bool:
    return byte & 0xC0 == 0x80


def _font_code(bytes: Span[UInt8, _], at: Int) -> UInt8:
    """Code in the font of the UTF-8 character that starts at `at`, or `?` if the font lacks it."""
    var lead = bytes[at]
    if lead >= 32 and lead < 127:
        return lead
    if lead & 0xFE == 0xC2 and at + 1 < len(bytes):  # U+0080 to U+00FF, whose first 32 are control codes
        var code = (lead << 6) | (bytes[at + 1] & 0x3F)
        if code >= 160:
            return code
    return 63


def measure_text_ascii(text: StringSpan, pixel: Float32) -> Vec2f:
    """Size of the text of `draw_text_ascii`: its widest line, and from the top of the first capital to the last baseline."""
    var pen = Float32(0.0)
    var widest = Float32(0.0)
    var lines = 1
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == 10:
            lines += 1
            pen = 0.0
        elif not _is_continuation(bytes[i]):
            pen += hud_glyph_advance(_font_code(bytes, i))
            widest = max(widest, pen)
    if widest == 0.0:
        return Vec2f(0.0, 0.0)
    return Vec2f(widest * pixel, (Float32(lines - 1) * _LINE + _CAPITAL) * pixel)


def draw_text_ascii(mut list: HudDrawList, text: StringSpan, x: Float32, y: Float32, pixel: Float32, color: UInt32):
    """Draws one quad per visible character. The pen starts at `x`, and `y` is the top of the capitals of the first line.

    `pixel` is the size of a font pixel, a tenth of the em. A whole number, as `HudCanvas.px` gives, keeps the positions
    exact. A quad is the atlas cell of its glyph, so it reaches beyond the box of `measure_text_ascii`. A newline starts a
    line. Other characters outside printable ASCII and Latin-1 become `?`.
    """
    var left = snap_px(x)
    var top = snap_px(y) + (_CAPITAL - HUD_GLYPH_CELL) * 0.5 * pixel
    var side = HUD_GLYPH_CELL * pixel
    var pen = Float32(0.0)
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if bytes[i] == 10:
            pen = 0.0
            top += _LINE * pixel
        elif not _is_continuation(bytes[i]):
            var code = _font_code(bytes, i)
            var advance = hud_glyph_advance(code)
            if code != 32 and code != 160:
                var cell_x = left + (pen + (advance - HUD_GLYPH_CELL) * 0.5) * pixel
                list.push(HudRect(cell_x, top, side, side), color, HUD_SHAPE_GLYPH, code)
            pen += advance


struct HudText[capacity: Int = 64](Copyable, Movable):
    """Text built without the heap, for labels with numbers. Whatever comes after `capacity` bytes is cut.

    A Latin-1 character takes two bytes of UTF-8, and a cut never splits it. One that the font lacks is stored as `?`.
    """

    var _bytes: Array[UInt8, Self.capacity]
    var _count: Int
    var _full: Bool

    def __init__(out self, text: StringSpan = ""):
        self._bytes = Array[UInt8, Self.capacity](fill=0)
        self._count = 0
        self._full = False
        self.append(text)

    def append(mut self, text: StringSpan):
        var bytes = text.as_bytes()
        for i in range(len(bytes)):
            if bytes[i] < 128:
                self._append_byte(bytes[i])
            elif not _is_continuation(bytes[i]):
                var code = _font_code(bytes, i)
                if code < 128:
                    self._append_byte(code)
                else:
                    self._full = self._full or self._count + 2 > Self.capacity
                    self._append_byte(0xC0 | (code >> 6))
                    self._append_byte(0x80 | (code & 0x3F))

    def append_int(mut self, value: Int, min_digits: Int = 1):
        """Appends a decimal number with leading zeros up to `min_digits`."""
        if value < 0:
            self._append_byte(45)
        # Wraps to the magnitude for Int.min too.
        var rest = UInt64(-value) if value < 0 else UInt64(value)
        var digits = Array[UInt8, 20](fill=48)
        var n = 0
        while rest > 0:
            digits[n] = UInt8(48 + rest % 10)
            rest //= 10
            n += 1
        for i in reversed(range(max(n, min(min_digits, 20)))):
            self._append_byte(digits[i])

    def view(ref self) -> StringSpan[origin_of(self._bytes)]:
        return StringSpan(unsafe_from_utf8=Span(self._bytes)[0:self._count])

    @always_inline
    def _append_byte(mut self, byte: UInt8):
        if not self._full and self._count < Self.capacity:
            self._bytes[self._count] = byte
            self._count += 1
