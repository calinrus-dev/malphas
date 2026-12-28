"""Anchored rectangles in whole pixels, with +X right and +Y down.

Mojo fuses `a * b + c` at -O3 but not at -O0. This package calls `fma` where a rounded product feeds a sum, so both levels
give the same bits as long as the caller passes sizes in whole pixels. `HudCanvas.px` returns them.
"""

from std.math import floor, fma


@always_inline
def snap_px(x: Float32) -> Float32:
    return floor(x + 0.5)


@fieldwise_init
struct HudAnchor(TrivialRegisterPassable):
    """One of nine anchor points. Each axis counts halves of the parent: 0, 1 or 2."""

    var column: Int
    var row: Int

    comptime TOP_LEFT: Self = Self(0, 0)
    comptime TOP: Self = Self(1, 0)
    comptime TOP_RIGHT: Self = Self(2, 0)
    comptime LEFT: Self = Self(0, 1)
    comptime CENTER: Self = Self(1, 1)
    comptime RIGHT: Self = Self(2, 1)
    comptime BOTTOM_LEFT: Self = Self(0, 2)
    comptime BOTTOM: Self = Self(1, 2)
    comptime BOTTOM_RIGHT: Self = Self(2, 2)


@always_inline
def _anchor_axis(start: Float32, extent: Float32, size: Float32, margin: Float32, halves: Int) -> Float32:
    var inward = -margin if halves == 2 else margin
    return snap_px(fma(extent - size, Float32(halves) * 0.5, start + inward))


@fieldwise_init
struct HudRect(Equatable, TrivialRegisterPassable):
    var x: Float32
    var y: Float32
    var w: Float32
    var h: Float32

    def place(self, anchor: HudAnchor, w: Float32, h: Float32, margin_x: Float32 = 0.0, margin_y: Float32 = 0.0) -> Self:
        """Puts a `w` by `h` rect at the same anchor point of this one.

        Margins push it inward from an edge. On a centered axis they move it right or down.
        """
        return Self(
            _anchor_axis(self.x, self.w, w, margin_x, anchor.column),
            _anchor_axis(self.y, self.h, h, margin_y, anchor.row),
            w, h,
        )

    @always_inline
    def inset(self, by: Float32) -> Self:
        return Self(self.x + by, self.y + by, self.w - by - by, self.h - by - by)

    def contains(self, x: Float32, y: Float32) -> Bool:
        """The left and top edges are inside, and the right and bottom ones are not."""
        return x >= self.x and x < self.x + self.w and y >= self.y and y < self.y + self.h

    def intersect(self, other: Self) -> Self:
        """Common area. Its size is zero when the rects are apart."""
        var x0 = max(self.x, other.x)
        var y0 = max(self.y, other.y)
        var x1 = min(self.x + self.w, other.x + other.w)
        var y1 = min(self.y + self.h, other.y + other.h)
        return Self(x0, y0, max(x1 - x0, 0.0), max(y1 - y0, 0.0))


@fieldwise_init
struct HudCanvas(TrivialRegisterPassable):
    """Pixel area of the HUD and the pixels in one design unit."""

    var area: HudRect
    var scale: Float32

    @staticmethod
    def fit(
        width_px: Float32, height_px: Float32, user_scale: Float32 = 1.0,
        design_width: Float32 = 1920.0, design_height: Float32 = 1080.0,
    ) -> Self:
        """Scales the design resolution to fit a viewport in framebuffer pixels.

        `user_scale` is the size that the player chose. Do not multiply it by `dpi_scale`: the framebuffer already has
        the pixels of the display, and the HUD would come out twice as large on a display at 200 %.
        """
        var scale = min(width_px / design_width, height_px / design_height) * user_scale
        return Self(HudRect(0.0, 0.0, width_px, height_px), scale)

    @always_inline
    def px(self, units: Float32) -> Float32:
        """Design units as whole pixels. A positive length never rounds down to nothing."""
        var pixels = floor(fma(units, self.scale, 0.5))
        return max(pixels, 1.0) if units > 0.0 else pixels

    def place(self, anchor: HudAnchor, w: Float32, h: Float32, margin_x: Float32 = 0.0, margin_y: Float32 = 0.0) -> HudRect:
        """`HudRect.place` on the whole area, in design units."""
        return self.area.place(anchor, self.px(w), self.px(h), self.px(margin_x), self.px(margin_y))
