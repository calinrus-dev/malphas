from std.sys import size_of

comptime UI_KIND_RECT_SDF: UInt8 = 0
comptime UI_KIND_GLYPH_MTSDF: UInt8 = 1
comptime UI_KIND_VIEWPORT_HOLE: UInt8 = 2
comptime UI_KIND_LINE_SDF: UInt8 = 3
comptime UI_KIND_IMAGE_TEX: UInt8 = 4
comptime UI_FLAG_NONE: UInt8 = 0
comptime UI_FLAG_CLIP_ACTIVE: UInt8 = 1


@always_inline
def rgba8(r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) -> UInt32:
    return (UInt32(r) << 24) | (UInt32(g) << 16) | (UInt32(b) << 8) | UInt32(a)
@always_inline
def rgba8_with_alpha(color: UInt32, alpha: UInt8) -> UInt32: return (color & 0xFFFFFF00) | UInt32(alpha)
@always_inline
def f32_to_fp16(v: Float32) -> UInt16:
    var h = Float16(v)
    return Pointer(to=h).unsafe_bitcast[UInt16]()[]
@always_inline
def fp16_to_f32(bits: UInt16) -> Float32:
    var b = bits
    return Float32(Pointer(to=b).unsafe_bitcast[Float16]()[])
@always_inline
def pack_fp16x2(a: Float32, b: Float32) -> UInt32: return UInt32(f32_to_fp16(a)) | (UInt32(f32_to_fp16(b)) << 16)


@fieldwise_init
struct UIPrimitive(TrivialRegisterPassable):
    """64-byte GPU-agnostic instanced SDF/MTSDF primitive for any graphics backend."""
    var x0: Float32
    var y0: Float32
    var x1: Float32
    var y1: Float32
    var clip_x0: Float32
    var clip_y0: Float32
    var clip_x1: Float32
    var clip_y1: Float32
    var uv0_x_fp16: UInt16
    var uv0_y_fp16: UInt16
    var uv1_x_fp16: UInt16
    var uv1_y_fp16: UInt16
    var radius_tl: UInt8
    var radius_tr: UInt8
    var radius_br: UInt8
    var radius_bl: UInt8
    var border_px: UInt8
    var shadow_blur_px: UInt8
    var kind: UInt8
    var flags: UInt8
    var bg_rgba8: UInt32
    var fg_rgba8: UInt32
    var border_rgba8: UInt32
    var glyph_or_tex_id: UInt32

    @staticmethod
    @always_inline
    def panel(
        x0: Float32, y0: Float32, x1: Float32, y1: Float32,
        bg_rgba8: UInt32, border_rgba8: UInt32, radius_px: UInt8 = 6, border_px: UInt8 = 1,
    ) -> Self:
        return Self(
            x0, y0, x1, y1, x0, y0, x1, y1, 0, 0, 0, 0,
            radius_px, radius_px, radius_px, radius_px,
            border_px, 0, UI_KIND_RECT_SDF, UI_FLAG_NONE, bg_rgba8, 0xFFFFFFFF, border_rgba8, 0,
        )

    @staticmethod
    @always_inline
    def panel_clipped(
        x0: Float32, y0: Float32, x1: Float32, y1: Float32,
        cx0: Float32, cy0: Float32, cx1: Float32, cy1: Float32,
        bg_rgba8: UInt32, border_rgba8: UInt32,
        radius_px: UInt8 = 6, border_px: UInt8 = 1, shadow_blur_px: UInt8 = 0,
    ) -> Self:
        return Self(
            x0, y0, x1, y1, cx0, cy0, cx1, cy1, 0, 0, 0, 0,
            radius_px, radius_px, radius_px, radius_px,
            border_px, shadow_blur_px, UI_KIND_RECT_SDF, UI_FLAG_CLIP_ACTIVE, bg_rgba8, 0xFFFFFFFF, border_rgba8, 0,
        )

    @staticmethod
    @always_inline
    def panel_radii(
        x0: Float32, y0: Float32, x1: Float32, y1: Float32,
        cx0: Float32, cy0: Float32, cx1: Float32, cy1: Float32,
        bg_rgba8: UInt32, border_rgba8: UInt32,
        rtl: UInt8, rtr: UInt8, rbr: UInt8, rbl: UInt8, border_px: UInt8 = 1, shadow_blur_px: UInt8 = 0,
    ) -> Self:
        return Self(
            x0, y0, x1, y1, cx0, cy0, cx1, cy1, 0, 0, 0, 0,
            rtl, rtr, rbr, rbl, border_px, shadow_blur_px, UI_KIND_RECT_SDF, UI_FLAG_CLIP_ACTIVE,
            bg_rgba8, 0xFFFFFFFF, border_rgba8, 0,
        )

    @staticmethod
    @always_inline
    def glyph(
        x: Float32, y: Float32, w: Float32, h: Float32, ascii_code: UInt32, fg_rgba8: UInt32,
        clip_x0: Float32, clip_y0: Float32, clip_x1: Float32, clip_y1: Float32,
    ) -> Self:
        return Self(
            x, y, x + w, y + h, clip_x0, clip_y0, clip_x1, clip_y1,
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, UI_KIND_GLYPH_MTSDF, UI_FLAG_CLIP_ACTIVE, 0, fg_rgba8, 0, ascii_code,
        )

    @staticmethod
    @always_inline
    def glyph_uv(
        x0: Float32, y0: Float32, x1: Float32, y1: Float32,
        cx0: Float32, cy0: Float32, cx1: Float32, cy1: Float32,
        u0_fp16: UInt16, v0_fp16: UInt16, u1_fp16: UInt16, v1_fp16: UInt16,
        fg_rgba8: UInt32, glyph_id: UInt32,
    ) -> Self:
        return Self(
            x0, y0, x1, y1, cx0, cy0, cx1, cy1, u0_fp16, v0_fp16, u1_fp16, v1_fp16,
            0, 0, 0, 0, 0, 0, UI_KIND_GLYPH_MTSDF, UI_FLAG_CLIP_ACTIVE, 0, fg_rgba8, 0, glyph_id,
        )

    @staticmethod
    @always_inline
    def viewport_hole(x0: Float32, y0: Float32, x1: Float32, y1: Float32, border_rgba8: UInt32, border_px: UInt8 = 1) -> Self:
        return Self(
            x0, y0, x1, y1, x0, y0, x1, y1, 0, 0, 0, 0,
            0, 0, 0, 0, border_px, 0, UI_KIND_VIEWPORT_HOLE, UI_FLAG_NONE, 0, 0, border_rgba8, 0,
        )

    @staticmethod
    @always_inline
    def line(
        x0: Float32, y0: Float32, x1: Float32, y1: Float32,
        cx0: Float32, cy0: Float32, cx1: Float32, cy1: Float32, thickness_px: UInt8, color_rgba8: UInt32,
    ) -> Self:
        var th = thickness_px if thickness_px > 0 else UInt8(1)
        return Self(
            x0, y0, x1, y1, cx0, cy0, cx1, cy1, 0, 0, 0, 0,
            th, 0, 0, 0, 0, 0, UI_KIND_LINE_SDF, UI_FLAG_CLIP_ACTIVE, color_rgba8, color_rgba8, 0, 0,
        )

    @staticmethod
    @always_inline
    def image(
        x0: Float32, y0: Float32, x1: Float32, y1: Float32,
        cx0: Float32, cy0: Float32, cx1: Float32, cy1: Float32,
        u0_fp16: UInt16, v0_fp16: UInt16, u1_fp16: UInt16, v1_fp16: UInt16,
        tint_rgba8: UInt32, tex_id: UInt32 = 0,
    ) -> Self:
        return Self(
            x0, y0, x1, y1, cx0, cy0, cx1, cy1, u0_fp16, v0_fp16, u1_fp16, v1_fp16,
            0, 0, 0, 0, 0, 0, UI_KIND_IMAGE_TEX, UI_FLAG_CLIP_ACTIVE, tint_rgba8, tint_rgba8, 0, tex_id,
        )


def verify_ui_layouts():
    comptime assert size_of[UIPrimitive]() == 64, "UIPrimitive must be 64 bytes"
