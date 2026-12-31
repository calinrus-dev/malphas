"""Bounded list of clipped 32-byte quads, drawn in order with alpha blending."""

from std.math import fma
from std.sys import size_of
from .font import HUD_GLYPH_CELL, hud_glyph_advance, hud_glyph_bits
from .layout import HudRect

comptime HUD_SHAPE_RECT: UInt8 = 0
comptime HUD_SHAPE_GLYPH: UInt8 = 1
comptime HUD_SHAPE_DISC: UInt8 = 2
comptime HUD_SHAPE_DIAMOND: UInt8 = 3
comptime HUD_SHAPE_ARROW: UInt8 = 4


@always_inline
def rgba8(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) -> UInt32:
    """Packs a color with red in the low byte, as `VK_FORMAT_R8G8B8A8_UNORM` reads it."""
    return UInt32(r) | (UInt32(g) << 8) | (UInt32(b) << 16) | (UInt32(a) << 24)


def mix_rgba8(a: UInt32, b: UInt32, t: Float32) -> UInt32:
    """Blends the four channels from `a` at 0 to `b` at 1, in steps of 1/256."""
    var u = min(t, Float32(1.0)) if t > 0.0 else Float32(0.0)
    var k = UInt32(fma(u, 256.0, 0.5))
    var mixed = UInt32(0)
    for shift in range(0, 32, 8):
        var from_a = ((a >> UInt32(shift)) & 255) * (256 - k)
        var from_b = ((b >> UInt32(shift)) & 255) * k
        mixed |= ((from_a + from_b + 128) >> 8) << UInt32(shift)
    return mixed


@fieldwise_init
struct HudQuad(TrivialRegisterPassable):
    """GPU instance: pixel rect, unorm16 UV corners, color, and the shape to cut out of it.

    The rect of a glyph is its cell of the font atlas, `HUD_GLYPH_CELL` font pixels wide and high.
    """

    var x: Float32
    var y: Float32
    var w: Float32
    var h: Float32
    var u0: UInt16
    var v0: UInt16
    var u1: UInt16
    var v1: UInt16
    var color: UInt32
    var shape: UInt8
    var glyph: UInt8
    """ASCII or Latin-1 code when `shape` is `HUD_SHAPE_GLYPH`."""
    var dir_x: Int8
    """Unit direction of an arrow in snorm8, with +Y down."""
    var dir_y: Int8

    comptime EMPTY: Self = Self(0.0, 0.0, 0.0, 0.0, 0, 0, 0, 0, 0, 0, 0, 0, 0)

    def covers(self, u: Float32, v: Float32) -> Bool:
        """Whether the shape contains a UV in [0, 1). It defines the shapes for a shader or a software rasterizer.

        The UV of a glyph spans its cell of the font atlas. Without the atlas, the 5x7 bits fill a box in the middle of the
        cell, as wide as the advance less one font pixel and as high as a capital.
        """
        if self.shape == HUD_SHAPE_GLYPH:
            var column = fma((u - 0.5) * HUD_GLYPH_CELL / (hud_glyph_advance(self.glyph) - 1.0), 5.0, 2.5)
            var row = fma(v - 0.5, HUD_GLYPH_CELL, 3.5)
            if not (column >= 0.0 and column < 5.0 and row >= 0.0 and row < 7.0):
                return False
            return (hud_glyph_bits(self.glyph) >> UInt64(Int(row) * 5 + Int(column))) & 1 == 1
        var px = fma(u, 2.0, -1.0)
        var py = fma(v, 2.0, -1.0)
        if self.shape == HUD_SHAPE_DISC:
            return fma(px, px, py * py) <= 1.0
        if self.shape == HUD_SHAPE_DIAMOND:
            return abs(px) + abs(py) <= 1.0
        if self.shape == HUD_SHAPE_ARROW:
            var dx = Float32(self.dir_x) / 127.0
            var dy = Float32(self.dir_y) / 127.0
            var along = fma(px, dx, py * dy)
            var across = fma(py, dx, -(px * dy))
            return along >= -0.6 and abs(across) <= (1.0 - along) * 0.5
        return True


def verify_hud_layouts():
    comptime assert size_of[HudQuad]() == 32, "HudQuad must be 32 bytes"


struct HudDrawList[origin: MutOrigin](Movable):
    """Quads of one frame in caller-owned storage.

    Quads outside `clip` are skipped. When the storage is full, later quads are counted in `dropped` and not written.
    """

    var storage: Span[HudQuad, Self.origin]
    var count: Int
    var dropped: Int
    var clip: HudRect

    def __init__(out self, storage: Span[HudQuad, Self.origin], clip: HudRect):
        self.storage = storage
        self.count = 0
        self.dropped = 0
        self.clip = clip

    def view(self) -> Span[HudQuad, Self.origin]:
        return self.storage[0:self.count]

    def push(
        mut self, rect: HudRect, color: UInt32, shape: UInt8 = HUD_SHAPE_RECT,
        glyph: UInt8 = 0, dir_x: Float32 = 0.0, dir_y: Float32 = 0.0,
    ):
        var x1 = rect.x + rect.w
        var y1 = rect.y + rect.h
        var clip_x1 = self.clip.x + self.clip.w
        var clip_y1 = self.clip.y + self.clip.h
        # False for a NaN position too.
        if not (rect.w > 0.0 and rect.h > 0.0 and rect.x < clip_x1 and rect.y < clip_y1 and x1 > self.clip.x and y1 > self.clip.y):
            return
        if self.count == len(self.storage):
            self.dropped += 1
            return
        var cut = rect
        var u0 = UInt16(0)
        var v0 = UInt16(0)
        var u1 = UInt16(65535)
        var v1 = UInt16(65535)
        if rect.x < self.clip.x or rect.y < self.clip.y or x1 > clip_x1 or y1 > clip_y1:
            cut = rect.intersect(self.clip)
            u0 = _unorm16(cut.x - rect.x, rect.w)
            v0 = _unorm16(cut.y - rect.y, rect.h)
            u1 = _unorm16(cut.x + cut.w - rect.x, rect.w)
            v1 = _unorm16(cut.y + cut.h - rect.y, rect.h)
        self.storage[self.count] = HudQuad(
            cut.x, cut.y, cut.w, cut.h, u0, v0, u1, v1, color, shape, glyph, _snorm8(dir_x), _snorm8(dir_y)
        )
        self.count += 1


@always_inline
def _unorm16(offset: Float32, size: Float32) -> UInt16:
    return UInt16(fma(min(offset / size, 1.0), 65535.0, 0.5))


@always_inline
def _snorm8(x: Float32) -> Int8:
    var c = min(max(x, Float32(-1.0)), Float32(1.0)) if x == x else Float32(0.0)
    return Int8(fma(c, 127.0, Float32(0.5) if c >= 0.0 else Float32(-0.5)))
