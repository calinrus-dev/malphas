"""Text in the built-in font, and a fixed-size buffer to compose it."""

from .draw_list import HUD_SHAPE_GLYPH, HudDrawList
from .layout import HudRect, snap_px
from math import Vec2f


@always_inline
def _is_continuation(byte: UInt8) -> Bool:
    return byte & 0xC0 == 0x80


def measure_text_ascii(text: StringSpan, pixel: Float32) -> Vec2f:
    """Size of the ink box of `draw_text_ascii`."""
    var columns = 0
    var widest = 0
    var lines = 1
    for byte in text.as_bytes():
        if byte == 10:
            lines += 1
            columns = 0
        elif not _is_continuation(byte):
            columns += 1
            widest = max(widest, columns)
    if widest == 0:
        return Vec2f(0.0, 0.0)
    return Vec2f(Float32(widest * 6 - 1) * pixel, Float32(lines * 9 - 2) * pixel)


def draw_text_ascii(mut list: HudDrawList, text: StringSpan, x: Float32, y: Float32, pixel: Float32, color: UInt32):
    """Draws one quad per visible character, with its top left at (x, y).

    `pixel` is the size of a font pixel; `HudCanvas.px` gives a whole number, which keeps the glyphs sharp. A newline
    starts a line. Other characters outside printable ASCII become `?`.
    """
    var left = snap_px(x)
    var pen_x = left
    var pen_y = snap_px(y)
    var advance = 6.0 * pixel
    var line = 9.0 * pixel
    var w = 5.0 * pixel
    var h = 7.0 * pixel
    for byte in text.as_bytes():
        if byte == 10:
            pen_x = left
            pen_y += line
        elif not _is_continuation(byte):
            if byte != 32:
                var code = byte if byte > 32 and byte < 127 else UInt8(63)
                list.push(HudRect(pen_x, pen_y, w, h), color, HUD_SHAPE_GLYPH, code)
            pen_x += advance


struct HudText[capacity: Int = 64](Copyable, Movable):
    """ASCII text built without the heap, for labels with numbers. Characters past `capacity` are cut.

    Any other character is stored as `?`, one byte, so a cut never splits it.
    """

    var _bytes: Array[UInt8, Self.capacity]
    var _count: Int

    def __init__(out self, text: StringSpan = ""):
        self._bytes = Array[UInt8, Self.capacity](fill=0)
        self._count = 0
        self.append(text)

    def append(mut self, text: StringSpan):
        for byte in text.as_bytes():
            if not _is_continuation(byte):
                self._append_byte(byte if byte < 128 else UInt8(63))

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
        if self._count < Self.capacity:
            self._bytes[self._count] = byte
            self._count += 1
