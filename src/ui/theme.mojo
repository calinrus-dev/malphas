from ui.primitive import rgba8, rgba8_with_alpha

comptime ACCENT_COBALT: UInt32 = 0
comptime ACCENT_STEEL: UInt32 = 1
comptime ACCENT_AMBER: UInt32 = 2
comptime ACCENT_SAGE: UInt32 = 3
comptime ACCENT_CRIMSON: UInt32 = 4
comptime ACCENT_COUNT: UInt32 = 5


@always_inline
def ui_mix_rgba8(a: UInt32, b: UInt32, t: Float32) -> UInt32:
    """Linear blend of two packed RGBA8 colors (t=0 -> a, t=1 -> b)."""
    var out: UInt32 = 0
    for sh in range(4):
        var s = UInt32(sh * 8)
        var ca = Float32((a >> s) & 0xFF); var cb = Float32((b >> s) & 0xFF)
        out |= UInt32(Int(ca + (cb - ca) * t + 0.5) & 0xFF) << s
    return out


@always_inline
def _hex_nibble(ch: UInt8) -> Int:
    if ch >= 48 and ch <= 57:
        return Int(ch - 48)
    if ch >= 65 and ch <= 70:
        return Int(ch - 55)
    if ch >= 97 and ch <= 102:
        return Int(ch - 87)
    return -1


def ui_parse_hex_color(ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int, mut out_rgba8: UInt32) -> Bool:
    """Parses '#RRGGBB' or 'RRGGBB' (optional leading/trailing spaces) into packed RGBA8."""
    var i = 0
    while i < length and ptr[unsafe_offset=i] == 32:
        i += 1
    if i < length and ptr[unsafe_offset=i] == 35:  # '#'
        i += 1
    var end = length
    while end > i and ptr[unsafe_offset=end - 1] == 32:
        end -= 1
    if end - i != 6:
        return False
    var r0 = _hex_nibble(ptr[unsafe_offset=i + 0])
    var r1 = _hex_nibble(ptr[unsafe_offset=i + 1])
    var g0 = _hex_nibble(ptr[unsafe_offset=i + 2])
    var g1 = _hex_nibble(ptr[unsafe_offset=i + 3])
    var b0 = _hex_nibble(ptr[unsafe_offset=i + 4])
    var b1 = _hex_nibble(ptr[unsafe_offset=i + 5])
    if r0 < 0 or r1 < 0 or g0 < 0 or g1 < 0 or b0 < 0 or b1 < 0:
        return False
    out_rgba8 = rgba8(UInt8(r0 * 16 + r1), UInt8(g0 * 16 + g1), UInt8(b0 * 16 + b1))
    return True


def ui_format_hex_color(color_rgba8: UInt32, out_buf: Pointer[UInt8, MutUntrackedOrigin], cap: Int) -> Int:
    """Formats packed RGBA8 color as '#RRGGBB' (7 ASCII bytes)."""
    if cap < 7:
        return 0
    out_buf[unsafe_offset=0] = 35  # '#'
    for i in range(3):
        var comp = Int((color_rgba8 >> UInt32((3 - i) * 8)) & 0xFF)
        var hi = (comp >> 4) & 0xF
        var lo = comp & 0xF
        out_buf[unsafe_offset=1 + i * 2] = UInt8(48 + hi if hi < 10 else 55 + hi)
        out_buf[unsafe_offset=2 + i * 2] = UInt8(48 + lo if lo < 10 else 55 + lo)
    if cap > 7:
        out_buf[unsafe_offset=7] = 0
    return 7


def ui_hsv_to_rgba8(h_deg: Float32, s_in: Float32, v_in: Float32) -> UInt32:
    """Converts HSV (h in [0,360), s,v in [0,1]) to packed RGBA8."""
    var h = h_deg - Float32(Int(h_deg / Float32(360.0))) * Float32(360.0)
    if h < 0.0:
        h += 360.0
    var s = min(max(s_in, Float32(0.0)), Float32(1.0))
    var v = min(max(v_in, Float32(0.0)), Float32(1.0))
    var c = v * s
    var sector = h / Float32(60.0)
    var rem = sector - Float32(Int(sector / Float32(2.0)) * 2)
    var x = c * (Float32(1.0) - abs(rem - Float32(1.0)))
    var m = v - c
    var rf: Float32 = 0.0; var gf: Float32 = 0.0; var bf: Float32 = 0.0
    if sector < 1.0:
        rf = c; gf = x
    elif sector < 2.0:
        rf = x; gf = c
    elif sector < 3.0:
        gf = c; bf = x
    elif sector < 4.0:
        gf = x; bf = c
    elif sector < 5.0:
        rf = x; bf = c
    else:
        rf = c; bf = x
    return rgba8(
        UInt8(min(max(Int((rf + m) * Float32(255.0) + 0.5), 0), 255)),
        UInt8(min(max(Int((gf + m) * Float32(255.0) + 0.5), 0), 255)),
        UInt8(min(max(Int((bf + m) * Float32(255.0) + 0.5), 0), 255)),
    )


def ui_rgba8_to_hsv(color_rgba8: UInt32) -> SIMD[DType.float32, 4]:
    """Converts packed RGBA8 into (h_deg, s, v, 1.0)."""
    var r = Float32((color_rgba8 >> 24) & 0xFF) / Float32(255.0)
    var g = Float32((color_rgba8 >> 16) & 0xFF) / Float32(255.0)
    var b = Float32((color_rgba8 >> 8) & 0xFF) / Float32(255.0)
    var cmax = max(r, max(g, b))
    var cmin = min(r, min(g, b))
    var delta = cmax - cmin
    var h: Float32 = 0.0
    if delta > 1e-5:
        if cmax == r:
            h = Float32(60.0) * ((g - b) / delta)
            if h < 0.0:
                h += 360.0
        elif cmax == g:
            h = Float32(60.0) * (((b - r) / delta) + Float32(2.0))
        else:
            h = Float32(60.0) * (((r - g) / delta) + Float32(4.0))
    var s = delta / cmax if cmax > 1e-5 else Float32(0.0)
    return SIMD[DType.float32, 4](h, s, cmax, 1.0)


@always_inline
def ui_accent_rgba8(accent_id: UInt32, light: Bool) -> UInt32:
    """Muted single accent; deeper tone on light surfaces for contrast."""
    if accent_id == ACCENT_STEEL:
        return rgba8(78, 108, 140) if light else rgba8(122, 152, 184)
    if accent_id == ACCENT_AMBER:
        return rgba8(166, 104, 22) if light else rgba8(212, 158, 80)
    if accent_id == ACCENT_SAGE:
        return rgba8(68, 122, 88) if light else rgba8(120, 170, 136)
    if accent_id == ACCENT_CRIMSON:
        return rgba8(178, 52, 64) if light else rgba8(214, 104, 112)
    return rgba8(0, 103, 192) if light else rgba8(76, 154, 236)


@fieldwise_init
struct UiTheme(TrivialRegisterPassable):
    """Fluent-style layered neutral palette with one accent, axis colors, and DPI-scaled metrics."""
    # Surface palette (elevation: chrome < panel < header < card; input is a recessed well)
    var bg_chrome: UInt32
    var bg_panel: UInt32
    var bg_header: UInt32
    var bg_card: UInt32
    var bg_input: UInt32
    var bg_hover: UInt32
    var bg_active: UInt32
    var bg_selected: UInt32
    var bg_overlay: UInt32

    # Borders & chrome
    var border: UInt32
    var border_subtle: UInt32
    var border_focus: UInt32
    var splitter_idle: UInt32
    var splitter_hover: UInt32

    # Semantic & axis colors
    var accent: UInt32
    var accent_hover: UInt32
    var accent_soft: UInt32
    var success: UInt32
    var warning: UInt32
    var danger: UInt32
    var sirius_gold: UInt32
    var axis_x: UInt32
    var axis_y: UInt32
    var axis_z: UInt32

    # Typography colors
    var text_primary: UInt32
    var text_secondary: UInt32
    var text_muted: UInt32
    var text_on_accent: UInt32

    # DPI-scaled metrics
    var dpi_scale: Float32
    var font_sm: Float32
    var font_md: Float32
    var font_lg: Float32
    var row_height: Float32
    var topbar_height: Float32
    var header_height: Float32
    var pad_xs: Float32
    var pad_sm: Float32
    var pad_md: Float32
    var gap: Float32
    var scrollbar_w: Float32
    var splitter_w: Float32
    var tree_indent: Float32
    var radius_sm: UInt8
    var radius_md: UInt8
    var radius_lg: UInt8
    var border_px: UInt8
    var shadow_px: UInt8

    # Mode
    var is_light: Bool
    var accent_id: UInt32
    var custom_accent: UInt32

    @staticmethod
    def make(dpi_scale: Float32, light: Bool, accent_id: UInt32, custom_accent_rgba: UInt32 = 0) -> Self:
        var s = max(dpi_scale, Float32(0.5))
        var acc_id = accent_id % ACCENT_COUNT
        var acc = custom_accent_rgba if custom_accent_rgba != 0 else ui_accent_rgba8(acc_id, light)
        # Neutral ramps: (chrome, panel, header, card, input, hover, active, border, border_subtle)
        var chrome = rgba8(238, 238, 240) if light else rgba8(28, 28, 31)
        var panel = rgba8(248, 248, 249) if light else rgba8(36, 36, 39)
        var header = rgba8(242, 242, 244) if light else rgba8(41, 41, 45)
        var card = rgba8(255, 255, 255) if light else rgba8(46, 46, 50)
        var input = rgba8(255, 255, 255) if light else rgba8(30, 30, 33)
        var hover = rgba8(230, 230, 233) if light else rgba8(54, 54, 59)
        var active = rgba8(220, 220, 224) if light else rgba8(62, 62, 68)
        var border = rgba8(212, 212, 217) if light else rgba8(60, 60, 66)
        var border_subtle = rgba8(228, 228, 232) if light else rgba8(47, 47, 52)
        var black = rgba8(0, 0, 0); var white = rgba8(255, 255, 255)
        return Self(
            chrome, panel, header, card, input, hover, active,
            ui_mix_rgba8(panel, acc, Float32(0.14) if light else Float32(0.24)),  # bg_selected
            rgba8_with_alpha(rgba8(252, 252, 253) if light else rgba8(44, 44, 48), 236),  # bg_overlay (mica)
            border, border_subtle,
            acc,  # border_focus
            border_subtle,  # splitter_idle
            acc,  # splitter_hover
            acc,
            ui_mix_rgba8(acc, black if light else white, 0.14),  # accent_hover
            rgba8_with_alpha(acc, UInt8(40) if light else UInt8(56)),  # accent_soft
            rgba8(46, 125, 72) if light else rgba8(108, 176, 124),  # success
            rgba8(164, 112, 20) if light else rgba8(206, 162, 84),  # warning (muted amber)
            rgba8(184, 52, 58) if light else rgba8(210, 104, 104),  # danger (muted crimson)
            rgba8(150, 110, 30) if light else rgba8(214, 180, 104),  # sirius_gold
            rgba8(200, 64, 64) if light else rgba8(222, 98, 98),  # axis_x (R)
            rgba8(62, 142, 72) if light else rgba8(118, 184, 108),  # axis_y (G)
            rgba8(46, 102, 196) if light else rgba8(96, 146, 226),  # axis_z (B)
            rgba8(26, 26, 28) if light else rgba8(238, 238, 241),  # text_primary
            rgba8(70, 70, 76) if light else rgba8(196, 196, 202),  # text_secondary
            rgba8(116, 116, 124) if light else rgba8(142, 142, 150),  # text_muted
            white,  # text_on_accent
            s,
            Float32(12.0) * s,    # font_sm
            Float32(13.0) * s,    # font_md
            Float32(15.0) * s,    # font_lg
            Float32(26.0) * s,    # row_height
            Float32(40.0) * s,    # topbar_height
            Float32(28.0) * s,    # header_height
            Float32(4.0) * s,     # pad_xs
            Float32(8.0) * s,     # pad_sm
            Float32(12.0) * s,    # pad_md
            Float32(6.0) * s,     # gap
            Float32(8.0) * s,     # scrollbar_w
            Float32(5.0) * s,     # splitter_w
            Float32(14.0) * s,    # tree_indent
            UInt8(min(max(Int(Float32(4.0) * s + 0.5), 1), 24)),
            UInt8(min(max(Int(Float32(6.0) * s + 0.5), 2), 32)),
            UInt8(min(max(Int(Float32(8.0) * s + 0.5), 3), 40)),
            UInt8(min(max(Int(Float32(1.0) * s + 0.5), 1), 4)),
            UInt8(min(max(Int(Float32(8.0) * s + 0.5), 2), 32)),
            light,
            acc_id,
            custom_accent_rgba,
        )

    @staticmethod
    def dark(dpi_scale: Float32 = 1.0, accent_id: UInt32 = ACCENT_COBALT) -> Self:
        return Self.make(dpi_scale, False, accent_id)

    @staticmethod
    def light(dpi_scale: Float32 = 1.0, accent_id: UInt32 = ACCENT_COBALT) -> Self:
        return Self.make(dpi_scale, True, accent_id)

    @always_inline
    def scaled(self, px: Float32) -> Float32:
        return px * self.dpi_scale
