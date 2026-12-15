from std.math import sqrt
from std.utils import StaticTuple
from ui.primitive import UIPrimitive, f32_to_fp16

# Embedded 512x512 high-resolution SDF font (96 ASCII 32..126) & 48 single-stroke 32x32 technical icons.
# Zero FreeType deps; writes RGBA8 (R=G=B=A=sdf_u8) for median(r,g,b) shaders.
comptime UI_ATLAS_W: Int = 512
comptime UI_ATLAS_H: Int = 512
comptime UI_ATLAS_CELL: Int = 32
comptime UI_ATLAS_COLS: Int = 16
comptime UI_ATLAS_ROWS: Int = 16
comptime UI_ATLAS_BYTES: Int = UI_ATLAS_W * UI_ATLAS_H * 4
comptime SDF_SPREAD_PX: Float32 = 2.0

comptime ICON_PLAY: UInt32 = 96
comptime ICON_PAUSE: UInt32 = 97
comptime ICON_STEP: UInt32 = 98
comptime ICON_UNDO: UInt32 = 99
comptime ICON_REDO: UInt32 = 100
comptime ICON_SAVE: UInt32 = 101
comptime ICON_LOAD: UInt32 = 102
comptime ICON_PLUS: UInt32 = 103
comptime ICON_TRASH: UInt32 = 104
comptime ICON_CARET_RIGHT: UInt32 = 105
comptime ICON_CARET_DOWN: UInt32 = 106
comptime ICON_SIRIUS: UInt32 = 107
comptime ICON_EYE: UInt32 = 108
comptime ICON_CUBE: UInt32 = 109
comptime ICON_GIZMO_MOVE: UInt32 = 110
comptime ICON_SEARCH: UInt32 = 111
comptime ICON_SOLID: UInt32 = 112
comptime ICON_CHECK: UInt32 = 113
comptime ICON_GIZMO_ROTATE: UInt32 = 114
comptime ICON_GIZMO_SCALE: UInt32 = 115
comptime ICON_EYE_OFF: UInt32 = 116
comptime ICON_THEME_MOON: UInt32 = 117
comptime ICON_THEME_SUN: UInt32 = 118
comptime ICON_ACCENT_DOT: UInt32 = 119
comptime ICON_CONSOLE: UInt32 = 120
comptime ICON_DUP: UInt32 = 121
comptime ICON_CHILD: UInt32 = 122
comptime ICON_STOP: UInt32 = 123
comptime ICON_GRID: UInt32 = 124
comptime ICON_AI_SPARK: UInt32 = 125
comptime ICON_SEND: UInt32 = 126
comptime ICON_QUEUE: UInt32 = 127
comptime ICON_STEER: UInt32 = 128
comptime ICON_SETTINGS: UInt32 = 129
comptime ICON_MAXIMIZE: UInt32 = 130
comptime ICON_RESTORE: UInt32 = 131
comptime ICON_PANEL_LEFT: UInt32 = 132
comptime ICON_PANEL_RIGHT: UInt32 = 133
comptime ICON_VIEW_3D: UInt32 = 134
comptime ICON_VIEW_2D: UInt32 = 135
comptime ICON_COLOR_PICK: UInt32 = 136
comptime ICON_KEYS: UInt32 = 137
comptime ICON_CODE: UInt32 = 138
comptime ICON_SPHERE: UInt32 = 139
comptime ICON_CAMERA: UInt32 = 140
comptime ICON_LIGHT: UInt32 = 141
comptime ICON_CLOSE: UInt32 = 142
comptime ICON_MALPHAS: UInt32 = 143
comptime ICON_TRANSFORM: UInt32 = 144
comptime ICON_VELOCITY: UInt32 = 145
comptime ICON_WORLD: UInt32 = 146
comptime ICON_RENDER: UInt32 = 147
comptime ICON_MATERIAL: UInt32 = 148
comptime ICON_PROFILER: UInt32 = 149
comptime ICON_ASSETS: UInt32 = 150
comptime ICON_GPU_SLOT: UInt32 = 151
comptime ICON_YAW: UInt32 = 152
comptime ICON_OPEN: UInt32 = ICON_LOAD
comptime ICON_LAST: UInt32 = ICON_YAW
comptime UI_BAKED_QUAD_SCALE: Float32 = 1.40


struct UiFontMetrics(Copyable, Movable):
    """Per-glyph normalized advances (ASCII 32..126) for embedded or baked `.mui` SDF fonts."""
    var advances: StaticTuple[Float32, 96]
    var quad_scale_w: Float32
    var quad_scale_h: Float32
    var centered: Bool

    def __init__(out self):
        self.advances = StaticTuple[Float32, 96](fill=Float32(0.62))
        self.quad_scale_w = Float32(0.78)
        self.quad_scale_h = Float32(1.0)
        self.centered = False

    def load_baked(mut self, adv_ptr: Pointer[Float32, ImmutAnyOrigin]):
        var dst = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=self.advances)))
        for i in range(96):
            var v = adv_ptr[unsafe_offset=i]
            dst[unsafe_offset=i] = v if (v > 0.15 and v < 1.5) else Float32(0.54)
        self.quad_scale_w = UI_BAKED_QUAD_SCALE
        self.quad_scale_h = UI_BAKED_QUAD_SCALE
        self.centered = True

    @always_inline
    def advance_norm(self, ch: Int) -> Float32:
        if not self.centered:
            return Float32(0.62)
        var idx = ch - 32
        if idx < 0 or idx >= 96:
            return Float32(0.54)
        var src = Pointer[Float32, ImmutAnyOrigin](unsafe_from_address=Int(Pointer(to=self.advances)))
        return src[unsafe_offset=idx]


@fieldwise_init
struct GlyphMetric(TrivialRegisterPassable):
    var u0: Float32
    var v0: Float32
    var u1: Float32
    var v1: Float32
    var advance_norm: Float32
    var width_norm: Float32
    var height_norm: Float32
    var bearing_x_norm: Float32


@always_inline
def _pk(r0: Int, r1: Int, r2: Int, r3: Int, r4: Int, r5: Int, r6: Int) -> UInt64:
    return (UInt64(r0) << 30) | (UInt64(r1) << 25) | (UInt64(r2) << 20) | (UInt64(r3) << 15) | (UInt64(r4) << 10) | (UInt64(r5) << 5) | UInt64(r6)


def _ascii_bitmap_5x7(code: Int) -> UInt64:
    if code == 32: return 0
    if code == 33: return _pk(4, 4, 4, 4, 4, 0, 4)
    if code == 34: return _pk(10, 10, 0, 0, 0, 0, 0)
    if code == 35: return _pk(10, 10, 31, 10, 31, 10, 10)
    if code == 36: return _pk(4, 15, 20, 14, 5, 30, 4)
    if code == 37: return _pk(25, 26, 2, 4, 8, 11, 19)
    if code == 38: return _pk(12, 18, 20, 8, 21, 18, 13)
    if code == 39: return _pk(4, 4, 8, 0, 0, 0, 0)
    if code == 40: return _pk(2, 4, 8, 8, 8, 4, 2)
    if code == 41: return _pk(8, 4, 2, 2, 2, 4, 8)
    if code == 42: return _pk(0, 4, 21, 14, 21, 4, 0)
    if code == 43: return _pk(0, 4, 4, 31, 4, 4, 0)
    if code == 44: return _pk(0, 0, 0, 0, 4, 4, 8)
    if code == 45: return _pk(0, 0, 0, 31, 0, 0, 0)
    if code == 46: return _pk(0, 0, 0, 0, 0, 12, 12)
    if code == 47: return _pk(1, 2, 2, 4, 8, 8, 16)
    if code == 48: return _pk(14, 17, 19, 21, 25, 17, 14)
    if code == 49: return _pk(4, 12, 4, 4, 4, 4, 14)
    if code == 50: return _pk(14, 17, 1, 6, 8, 16, 31)
    if code == 51: return _pk(30, 1, 1, 14, 1, 1, 30)
    if code == 52: return _pk(2, 6, 10, 18, 31, 2, 2)
    if code == 53: return _pk(31, 16, 30, 1, 1, 17, 14)
    if code == 54: return _pk(14, 16, 30, 17, 17, 17, 14)
    if code == 55: return _pk(31, 1, 2, 4, 8, 8, 8)
    if code == 56: return _pk(14, 17, 17, 14, 17, 17, 14)
    if code == 57: return _pk(14, 17, 17, 15, 1, 2, 12)
    if code == 58: return _pk(0, 12, 12, 0, 12, 12, 0)
    if code == 59: return _pk(0, 4, 4, 0, 4, 4, 8)
    if code == 60: return _pk(2, 4, 8, 16, 8, 4, 2)
    if code == 61: return _pk(0, 0, 31, 0, 31, 0, 0)
    if code == 62: return _pk(8, 4, 2, 1, 2, 4, 8)
    if code == 63: return _pk(14, 17, 1, 6, 4, 0, 4)
    if code == 64: return _pk(14, 17, 23, 21, 23, 16, 14)
    if code == 65: return _pk(14, 17, 17, 31, 17, 17, 17)
    if code == 66: return _pk(30, 17, 17, 30, 17, 17, 30)
    if code == 67: return _pk(14, 17, 16, 16, 16, 17, 14)
    if code == 68: return _pk(30, 17, 17, 17, 17, 17, 30)
    if code == 69: return _pk(31, 16, 16, 30, 16, 16, 31)
    if code == 70: return _pk(31, 16, 16, 30, 16, 16, 16)
    if code == 71: return _pk(14, 17, 16, 23, 17, 17, 15)
    if code == 72: return _pk(17, 17, 17, 31, 17, 17, 17)
    if code == 73: return _pk(14, 4, 4, 4, 4, 4, 14)
    if code == 74: return _pk(7, 2, 2, 2, 18, 18, 12)
    if code == 75: return _pk(17, 18, 20, 24, 20, 18, 17)
    if code == 76: return _pk(16, 16, 16, 16, 16, 16, 31)
    if code == 77: return _pk(17, 27, 21, 21, 17, 17, 17)
    if code == 78: return _pk(17, 25, 21, 19, 17, 17, 17)
    if code == 79: return _pk(14, 17, 17, 17, 17, 17, 14)
    if code == 80: return _pk(30, 17, 17, 30, 16, 16, 16)
    if code == 81: return _pk(14, 17, 17, 17, 21, 18, 13)
    if code == 82: return _pk(30, 17, 17, 30, 20, 18, 17)
    if code == 83: return _pk(15, 16, 16, 14, 1, 1, 30)
    if code == 84: return _pk(31, 4, 4, 4, 4, 4, 4)
    if code == 85: return _pk(17, 17, 17, 17, 17, 17, 14)
    if code == 86: return _pk(17, 17, 17, 17, 17, 10, 4)
    if code == 87: return _pk(17, 17, 17, 21, 21, 27, 17)
    if code == 88: return _pk(17, 17, 10, 4, 10, 17, 17)
    if code == 89: return _pk(17, 17, 10, 4, 4, 4, 4)
    if code == 90: return _pk(31, 1, 2, 4, 8, 16, 31)
    if code == 91: return _pk(14, 8, 8, 8, 8, 8, 14)
    if code == 92: return _pk(16, 8, 8, 4, 2, 2, 1)
    if code == 93: return _pk(14, 2, 2, 2, 2, 2, 14)
    if code == 94: return _pk(4, 10, 17, 0, 0, 0, 0)
    if code == 95: return _pk(0, 0, 0, 0, 0, 0, 31)
    if code == 96: return _pk(8, 4, 2, 0, 0, 0, 0)
    if code == 97: return _pk(0, 0, 14, 1, 15, 17, 15)
    if code == 98: return _pk(16, 16, 30, 17, 17, 17, 30)
    if code == 99: return _pk(0, 0, 14, 16, 16, 17, 14)
    if code == 100: return _pk(1, 1, 15, 17, 17, 17, 15)
    if code == 101: return _pk(0, 0, 14, 17, 31, 16, 14)
    if code == 102: return _pk(6, 8, 30, 8, 8, 8, 8)
    if code == 103: return _pk(0, 0, 15, 17, 15, 1, 14)
    if code == 104: return _pk(16, 16, 30, 17, 17, 17, 17)
    if code == 105: return _pk(4, 0, 12, 4, 4, 4, 14)
    if code == 106: return _pk(2, 0, 6, 2, 2, 18, 12)
    if code == 107: return _pk(16, 16, 18, 20, 24, 20, 18)
    if code == 108: return _pk(12, 4, 4, 4, 4, 4, 14)
    if code == 109: return _pk(0, 0, 26, 21, 21, 21, 17)
    if code == 110: return _pk(0, 0, 30, 17, 17, 17, 17)
    if code == 111: return _pk(0, 0, 14, 17, 17, 17, 14)
    if code == 112: return _pk(0, 0, 30, 17, 30, 16, 16)
    if code == 113: return _pk(0, 0, 15, 17, 15, 1, 1)
    if code == 114: return _pk(0, 0, 22, 25, 16, 16, 16)
    if code == 115: return _pk(0, 0, 15, 16, 14, 1, 30)
    if code == 116: return _pk(8, 8, 30, 8, 8, 9, 6)
    if code == 117: return _pk(0, 0, 17, 17, 17, 19, 13)
    if code == 118: return _pk(0, 0, 17, 17, 17, 10, 4)
    if code == 119: return _pk(0, 0, 17, 17, 21, 21, 10)
    if code == 120: return _pk(0, 0, 17, 10, 4, 10, 17)
    if code == 121: return _pk(0, 0, 17, 17, 15, 1, 14)
    if code == 122: return _pk(0, 0, 31, 2, 4, 8, 31)
    if code == 123: return _pk(6, 8, 8, 24, 8, 8, 6)
    if code == 124: return _pk(4, 4, 4, 4, 4, 4, 4)
    if code == 125: return _pk(12, 2, 2, 3, 2, 2, 12)
    if code == 126: return _pk(0, 0, 8, 21, 2, 0, 0)
    return _pk(31, 17, 17, 17, 17, 17, 31)


@always_inline
def _sd_seg(px: Float32, py: Float32, ax: Float32, ay: Float32, bx: Float32, by: Float32) -> Float32:
    var pax = px - ax; var pay = py - ay; var bax = bx - ax; var bay = by - ay
    var denom = bax * bax + bay * bay
    var h = min(max((pax * bax + pay * bay) / denom, Float32(0.0)), Float32(1.0)) if denom > 1e-6 else Float32(0.0)
    var dx = pax - bax * h; var dy = pay - bay * h
    return sqrt(dx * dx + dy * dy)

@always_inline
def _sd_circle(px: Float32, py: Float32, cx: Float32, cy: Float32, r: Float32) -> Float32:
    var dx = px - cx; var dy = py - cy
    return sqrt(dx * dx + dy * dy) - r

@always_inline
def _sd_box(px: Float32, py: Float32, cx: Float32, cy: Float32, hx: Float32, hy: Float32, r: Float32 = 0.0) -> Float32:
    var qx = abs(px - cx) - hx + r; var qy = abs(py - cy) - hy + r
    var ox = max(qx, Float32(0.0)); var oy = max(qy, Float32(0.0))
    return sqrt(ox * ox + oy * oy) + min(max(qx, qy), Float32(0.0)) - r

@always_inline
def _sd_tri(px: Float32, py: Float32, x0: Float32, y0: Float32, x1: Float32, y1: Float32, x2: Float32, y2: Float32) -> Float32:
    var d = min(_sd_seg(px, py, x0, y0, x1, y1), min(_sd_seg(px, py, x1, y1, x2, y2), _sd_seg(px, py, x2, y2, x0, y0)))
    var c0 = (x1 - x0) * (py - y0) - (y1 - y0) * (px - x0)
    var c1 = (x2 - x1) * (py - y1) - (y2 - y1) * (px - x1)
    var c2 = (x0 - x2) * (py - y2) - (y0 - y2) * (px - x2)
    var inside = (c0 >= 0.0 and c1 >= 0.0 and c2 >= 0.0) or (c0 <= 0.0 and c1 <= 0.0 and c2 <= 0.0)
    return -d if inside else d

@always_inline
def _bit_on(mask: UInt64, col: Int, row: Int) -> Bool:
    if col < 0 or col >= 5 or row < 0 or row >= 7:
        return False
    return ((mask >> UInt64((6 - row) * 5 + (4 - col))) & 1) != 0

@always_inline
def _sdf_to_u8(dist: Float32) -> UInt8:
    var norm = min(max(Float32(0.5) - dist / (Float32(2.0) * SDF_SPREAD_PX), Float32(0.0)), Float32(1.0))
    return UInt8(Int(norm * Float32(255.0) + Float32(0.5)))

@always_inline
def _write_cell_px(out_rgba: Pointer[UInt8, MutUntrackedOrigin], atlas_w: Int, cx: Int, cy: Int, lx: Int, ly: Int, val: UInt8):
    var off = ((cy * UI_ATLAS_CELL + ly) * atlas_w + (cx * UI_ATLAS_CELL + lx)) * 4
    out_rgba[unsafe_offset=off] = val; out_rgba[unsafe_offset=off + 1] = val
    out_rgba[unsafe_offset=off + 2] = val; out_rgba[unsafe_offset=off + 3] = val


def _rasterize_ascii_sdf_cell(out_rgba: Pointer[UInt8, MutUntrackedOrigin], atlas_w: Int, cell_idx: Int, mask: UInt64):
    var cx = cell_idx & 15; var cy = cell_idx >> 4
    if mask == 0:
        for ly in range(UI_ATLAS_CELL):
            for lx in range(UI_ATLAS_CELL):
                _write_cell_px(out_rgba, atlas_w, cx, cy, lx, ly, 0)
        return
    var seg_ax = StaticTuple[Float32, 64](fill=0.0); var seg_ay = StaticTuple[Float32, 64](fill=0.0)
    var seg_bx = StaticTuple[Float32, 64](fill=0.0); var seg_by = StaticTuple[Float32, 64](fill=0.0)
    var dot_x = StaticTuple[Float32, 35](fill=0.0); var dot_y = StaticTuple[Float32, 35](fill=0.0)
    var n_seg = 0; var n_dot = 0
    for r in range(7):
        for c in range(5):
            if not _bit_on(mask, c, r):
                continue
            var x0 = Float32(3.5) + Float32(c) * Float32(2.25); var y0 = Float32(2.6) + Float32(r) * Float32(1.8)
            var linked = False
            if _bit_on(mask, c + 1, r) and n_seg < 64:
                seg_ax[n_seg] = x0; seg_ay[n_seg] = y0; seg_bx[n_seg] = x0 + 2.25; seg_by[n_seg] = y0; n_seg += 1; linked = True
            if _bit_on(mask, c, r + 1) and n_seg < 64:
                seg_ax[n_seg] = x0; seg_ay[n_seg] = y0; seg_bx[n_seg] = x0; seg_by[n_seg] = y0 + 1.8; n_seg += 1; linked = True
            if _bit_on(mask, c + 1, r + 1) and not (_bit_on(mask, c + 1, r) and _bit_on(mask, c, r + 1)) and n_seg < 64:
                seg_ax[n_seg] = x0; seg_ay[n_seg] = y0; seg_bx[n_seg] = x0 + 2.25; seg_by[n_seg] = y0 + 1.8; n_seg += 1; linked = True
            if _bit_on(mask, c - 1, r + 1) and not (_bit_on(mask, c - 1, r) and _bit_on(mask, c, r + 1)) and n_seg < 64:
                seg_ax[n_seg] = x0; seg_ay[n_seg] = y0; seg_bx[n_seg] = x0 - 2.25; seg_by[n_seg] = y0 + 1.8; n_seg += 1; linked = True
            if not linked and n_dot < 35:
                dot_x[n_dot] = x0; dot_y[n_dot] = y0; n_dot += 1
    for ly in range(UI_ATLAS_CELL):
        var py = (Float32(ly) + 0.5) * Float32(0.5)
        for lx in range(UI_ATLAS_CELL):
            var px = (Float32(lx) + 0.5) * Float32(0.5)
            var d: Float32 = 32.0
            for s in range(n_seg):
                d = min(d, _sd_seg(px, py, seg_ax[s], seg_ay[s], seg_bx[s], seg_by[s]))
            for k in range(n_dot):
                var dx = px - dot_x[k]; var dy = py - dot_y[k]
                d = min(d, sqrt(dx * dx + dy * dy))
            _write_cell_px(out_rgba, atlas_w, cx, cy, lx, ly, _sdf_to_u8(d - Float32(0.80)))


# Single-stroke icon kit on a 16px grid: uniform 1.5px pen, round caps/joins.
comptime ICON_PEN: Float32 = 0.75

@always_inline
def _ln(px: Float32, py: Float32, ax: Float32, ay: Float32, bx: Float32, by: Float32) -> Float32:
    return _sd_seg(px, py, ax, ay, bx, by) - ICON_PEN

@always_inline
def _ln3(px: Float32, py: Float32, ax: Float32, ay: Float32, bx: Float32, by: Float32, cx: Float32, cy: Float32) -> Float32:
    return min(_ln(px, py, ax, ay, bx, by), _ln(px, py, bx, by, cx, cy))

@always_inline
def _ring(d: Float32) -> Float32:
    return abs(d) - ICON_PEN


def _eval_icon_sdf(icon_id: UInt32, px: Float32, py: Float32) -> Float32:
    if icon_id == ICON_PLAY: return _ring(_sd_tri(px, py, 5.0, 3.4, 12.4, 8.0, 5.0, 12.6))
    if icon_id == ICON_PAUSE: return min(_ln(px, py, 5.8, 3.8, 5.8, 12.2), _ln(px, py, 10.2, 3.8, 10.2, 12.2))
    if icon_id == ICON_STEP: return min(_ring(_sd_tri(px, py, 3.8, 3.8, 9.6, 8.0, 3.8, 12.2)), _ln(px, py, 12.0, 3.8, 12.0, 12.2))
    if icon_id == ICON_STOP: return _ring(_sd_box(px, py, 8.0, 8.0, 4.0, 4.0, 1.0))
    if icon_id == ICON_UNDO:
        var arc = max(_ring(_sd_circle(px, py, 9.6, 9.0, 3.0)), Float32(9.6) - px)
        var path = min(_ln(px, py, 4.4, 6.0, 9.6, 6.0), _ln(px, py, 9.6, 12.0, 6.6, 12.0))
        return min(min(arc, path), _ln3(px, py, 6.8, 3.6, 4.4, 6.0, 6.8, 8.4))
    if icon_id == ICON_REDO: return _eval_icon_sdf(ICON_UNDO, Float32(16.0) - px, py)
    if icon_id == ICON_SAVE:
        var body = _ring(_sd_box(px, py, 8.0, 8.0, 4.6, 4.6, 1.0))
        return min(body, min(_ln3(px, py, 5.8, 3.6, 5.8, 6.4, 10.2, 6.4), _ln(px, py, 5.6, 9.8, 10.4, 9.8)))
    if icon_id == ICON_LOAD:
        var top = min(_ln3(px, py, 2.8, 12.2, 2.8, 4.4, 6.4, 4.4), _ln(px, py, 6.4, 4.4, 7.8, 5.8))
        return min(top, min(_ln3(px, py, 7.8, 5.8, 13.2, 5.8, 13.2, 12.2), _ln(px, py, 13.2, 12.2, 2.8, 12.2)))
    if icon_id == ICON_PLUS: return min(_ln(px, py, 3.6, 8.0, 12.4, 8.0), _ln(px, py, 8.0, 3.6, 8.0, 12.4))
    if icon_id == ICON_TRASH:
        var lid = min(_ln(px, py, 3.4, 4.6, 12.6, 4.6), _ln(px, py, 6.4, 2.8, 9.6, 2.8))
        var bin = min(_ln3(px, py, 4.8, 4.6, 5.4, 13.0, 10.6, 13.0), _ln(px, py, 10.6, 13.0, 11.2, 4.6))
        return min(lid, min(bin, min(_ln(px, py, 7.0, 7.0, 7.0, 10.6), _ln(px, py, 9.0, 7.0, 9.0, 10.6))))
    if icon_id == ICON_CARET_RIGHT: return _ln3(px, py, 6.4, 4.4, 10.0, 8.0, 6.4, 11.6)
    if icon_id == ICON_CARET_DOWN: return _ln3(px, py, 4.4, 6.4, 8.0, 10.0, 11.6, 6.4)
    if icon_id == ICON_SIRIUS:
        var e0 = min(_ln(px, py, 8.0, 2.2, 9.3, 6.7), _ln(px, py, 9.3, 6.7, 13.8, 8.0))
        var e1 = min(_ln(px, py, 13.8, 8.0, 9.3, 9.3), _ln(px, py, 9.3, 9.3, 8.0, 13.8))
        var e2 = min(_ln(px, py, 8.0, 13.8, 6.7, 9.3), _ln(px, py, 6.7, 9.3, 2.2, 8.0))
        var e3 = min(_ln(px, py, 2.2, 8.0, 6.7, 6.7), _ln(px, py, 6.7, 6.7, 8.0, 2.2))
        return min(min(e0, e1), min(e2, e3))
    if icon_id == ICON_EYE or icon_id == ICON_EYE_OFF:
        var up = max(_ring(_sd_circle(px, py, 8.0, 13.2, 7.2)), py - 8.0)
        var lo = max(_ring(_sd_circle(px, py, 8.0, 2.8, 7.2)), Float32(8.0) - py)
        var eye = min(min(up, lo), _sd_circle(px, py, 8.0, 8.0, 1.8))
        if icon_id == ICON_EYE_OFF:
            return min(max(eye, -(_sd_seg(px, py, 3.0, 3.0, 13.0, 13.0) - 1.6)), _ln(px, py, 3.0, 3.0, 13.0, 13.0))
        return eye
    if icon_id == ICON_CUBE:
        var e0 = min(_ln(px, py, 8.0, 2.8, 12.6, 5.4), _ln(px, py, 12.6, 5.4, 12.6, 10.6))
        var e1 = min(_ln(px, py, 12.6, 10.6, 8.0, 13.2), _ln(px, py, 8.0, 13.2, 3.4, 10.6))
        var e2 = min(_ln(px, py, 3.4, 10.6, 3.4, 5.4), _ln(px, py, 3.4, 5.4, 8.0, 2.8))
        var inn = min(_ln(px, py, 8.0, 8.0, 8.0, 13.2), min(_ln(px, py, 8.0, 8.0, 3.4, 5.4), _ln(px, py, 8.0, 8.0, 12.6, 5.4)))
        return min(min(e0, e1), min(e2, inn))
    if icon_id == ICON_GIZMO_MOVE:
        var axes = min(_ln(px, py, 2.6, 8.0, 13.4, 8.0), _ln(px, py, 8.0, 2.6, 8.0, 13.4))
        var h0 = min(_ln3(px, py, 6.2, 4.4, 8.0, 2.6, 9.8, 4.4), _ln3(px, py, 6.2, 11.6, 8.0, 13.4, 9.8, 11.6))
        var h1 = min(_ln3(px, py, 4.4, 6.2, 2.6, 8.0, 4.4, 9.8), _ln3(px, py, 11.6, 6.2, 13.4, 8.0, 11.6, 9.8))
        return min(axes, min(h0, h1))
    if icon_id == ICON_GIZMO_ROTATE:
        var arc = max(_ring(_sd_circle(px, py, 8.0, 8.6, 4.8)), min(px - 8.0, Float32(8.6) - py))
        return min(arc, min(_ln(px, py, 8.0, 3.8, 9.8, 3.8), _ln3(px, py, 8.0, 2.0, 9.8, 3.8, 8.0, 5.6)))
    if icon_id == ICON_GIZMO_SCALE:
        var box = _ring(_sd_box(px, py, 6.2, 9.8, 3.4, 3.4, 0.6))
        return min(box, min(_ln(px, py, 8.4, 7.6, 13.0, 3.0), _ln3(px, py, 9.6, 3.0, 13.0, 3.0, 13.0, 6.4)))
    if icon_id == ICON_THEME_MOON:
        return _ring(max(_sd_circle(px, py, 8.0, 8.2, 5.0), -_sd_circle(px, py, 10.6, 5.8, 4.0)))
    if icon_id == ICON_THEME_SUN:
        var d = _ring(_sd_circle(px, py, 8.0, 8.0, 2.6))
        d = min(d, min(_ln(px, py, 8.0, 1.8, 8.0, 3.4), _ln(px, py, 8.0, 12.6, 8.0, 14.2)))
        d = min(d, min(_ln(px, py, 1.8, 8.0, 3.4, 8.0), _ln(px, py, 12.6, 8.0, 14.2, 8.0)))
        d = min(d, min(_ln(px, py, 3.6, 3.6, 4.7, 4.7), _ln(px, py, 11.3, 11.3, 12.4, 12.4)))
        return min(d, min(_ln(px, py, 12.4, 3.6, 11.3, 4.7), _ln(px, py, 4.7, 11.3, 3.6, 12.4)))
    if icon_id == ICON_ACCENT_DOT: return _sd_circle(px, py, 8.0, 8.0, 4.4)
    if icon_id == ICON_CONSOLE: return min(_ln3(px, py, 3.4, 4.6, 7.0, 8.0, 3.4, 11.4), _ln(px, py, 8.6, 11.6, 12.8, 11.6))
    if icon_id == ICON_DUP:
        var front = _sd_box(px, py, 6.4, 9.6, 3.4, 3.4, 0.8)
        var back = max(_ring(_sd_box(px, py, 9.6, 6.4, 3.4, 3.4, 0.8)), -(front - 1.6))
        return min(_ring(front), back)
    if icon_id == ICON_CHILD:
        var br = min(_ln(px, py, 4.4, 2.8, 4.4, 10.4), _ln(px, py, 4.4, 10.4, 8.4, 10.4))
        return min(min(br, _ln(px, py, 4.4, 5.4, 8.4, 5.4)), min(_ring(_sd_circle(px, py, 11.0, 10.4, 2.2)), _ring(_sd_circle(px, py, 11.0, 5.4, 2.2))))
    if icon_id == ICON_GRID:
        var outer = _ring(_sd_box(px, py, 8.0, 8.0, 5.0, 5.0, 1.0))
        return min(outer, min(_ln(px, py, 8.0, 3.0, 8.0, 13.0), _ln(px, py, 3.0, 8.0, 13.0, 8.0)))
    if icon_id == ICON_SEARCH: return min(_ring(_sd_circle(px, py, 6.8, 6.8, 3.6)), _ln(px, py, 9.6, 9.6, 12.8, 12.8))
    if icon_id == ICON_SOLID: return Float32(-10.0)
    if icon_id == ICON_CHECK: return _ln3(px, py, 3.6, 8.4, 6.6, 11.4, 12.4, 4.6)
    if icon_id == ICON_AI_SPARK:
        var s0 = min(_ln(px, py, 7.2, 2.2, 8.2, 6.2), _ln(px, py, 8.2, 6.2, 12.2, 7.2))
        var s1 = min(_ln(px, py, 12.2, 7.2, 8.2, 8.2), _ln(px, py, 8.2, 8.2, 7.2, 12.2))
        var s2 = min(_ln(px, py, 7.2, 12.2, 6.2, 8.2), _ln(px, py, 6.2, 8.2, 2.2, 7.2))
        var s3 = min(_ln(px, py, 2.2, 7.2, 6.2, 6.2), _ln(px, py, 6.2, 6.2, 7.2, 2.2))
        var mini = min(_ln(px, py, 12.4, 10.2, 12.4, 13.8), _ln(px, py, 10.6, 12.0, 14.2, 12.0))
        return min(min(min(s0, s1), min(s2, s3)), mini)
    if icon_id == ICON_SEND:
        var body = min(_ln(px, py, 2.6, 8.0, 13.4, 8.0), _ln3(px, py, 8.8, 3.6, 13.4, 8.0, 8.8, 12.4))
        return body
    if icon_id == ICON_QUEUE:
        var bars = min(_ln(px, py, 2.8, 4.2, 11.0, 4.2), min(_ln(px, py, 2.8, 8.0, 9.0, 8.0), _ln(px, py, 2.8, 11.8, 7.6, 11.8)))
        var pl = min(_ln(px, py, 11.6, 9.2, 11.6, 13.6), _ln(px, py, 9.4, 11.4, 13.8, 11.4))
        return min(bars, pl)
    if icon_id == ICON_STEER:
        var bolt = min(_ln3(px, py, 9.4, 2.2, 4.4, 8.4, 8.6, 8.4), _ln(px, py, 8.6, 8.4, 6.6, 13.8))
        return min(bolt, _ln(px, py, 6.6, 13.8, 11.6, 7.6))
    if icon_id == ICON_SETTINGS:
        var hub = _ring(_sd_circle(px, py, 8.0, 8.0, 2.4))
        var rim = _ring(_sd_circle(px, py, 8.0, 8.0, 5.0))
        var t0 = min(_ln(px, py, 8.0, 1.8, 8.0, 3.2), _ln(px, py, 8.0, 12.8, 8.0, 14.2))
        var t1 = min(_ln(px, py, 1.8, 8.0, 3.2, 8.0), _ln(px, py, 12.8, 8.0, 14.2, 8.0))
        return min(min(hub, rim), min(t0, t1))
    if icon_id == ICON_MAXIMIZE:
        var c0 = _ln3(px, py, 3.0, 6.2, 3.0, 3.0, 6.2, 3.0)
        var c1 = _ln3(px, py, 9.8, 3.0, 13.0, 3.0, 13.0, 6.2)
        var c2 = _ln3(px, py, 13.0, 9.8, 13.0, 13.0, 9.8, 13.0)
        var c3 = _ln3(px, py, 6.2, 13.0, 3.0, 13.0, 3.0, 9.8)
        return min(min(c0, c1), min(c2, c3))
    if icon_id == ICON_RESTORE:
        var c0 = _ln3(px, py, 6.2, 3.0, 6.2, 6.2, 3.0, 6.2)
        var c1 = _ln3(px, py, 9.8, 3.0, 9.8, 6.2, 13.0, 6.2)
        var c2 = _ln3(px, py, 13.0, 9.8, 9.8, 9.8, 9.8, 13.0)
        var c3 = _ln3(px, py, 3.0, 9.8, 6.2, 9.8, 6.2, 13.0)
        return min(min(c0, c1), min(c2, c3))
    if icon_id == ICON_PANEL_LEFT:
        return min(_ring(_sd_box(px, py, 8.0, 8.0, 5.2, 4.6, 1.0)), _ln(px, py, 6.2, 3.6, 6.2, 12.4))
    if icon_id == ICON_PANEL_RIGHT:
        return min(_ring(_sd_box(px, py, 8.0, 8.0, 5.2, 4.6, 1.0)), _ln(px, py, 9.8, 3.6, 9.8, 12.4))
    if icon_id == ICON_VIEW_3D:
        var axes = min(_ln(px, py, 8.0, 8.6, 8.0, 2.6), min(_ln(px, py, 8.0, 8.6, 3.0, 12.0), _ln(px, py, 8.0, 8.6, 13.0, 12.0)))
        return min(axes, _sd_circle(px, py, 8.0, 8.6, 1.1))
    if icon_id == ICON_VIEW_2D:
        var axes = min(_ln(px, py, 3.4, 3.0, 3.4, 12.6), _ln(px, py, 3.4, 12.6, 13.0, 12.6))
        return min(axes, _ring(_sd_box(px, py, 9.2, 7.2, 2.6, 2.6, 0.4)))
    if icon_id == ICON_COLOR_PICK:
        return min(_ring(_sd_circle(px, py, 8.0, 9.6, 3.6)), min(_ln(px, py, 5.0, 7.6, 8.0, 2.6), _ln(px, py, 11.0, 7.6, 8.0, 2.6)))
    if icon_id == ICON_KEYS:
        var frame = _ring(_sd_box(px, py, 8.0, 8.0, 5.4, 3.8, 1.0))
        var row0 = min(_ln(px, py, 4.6, 6.6, 5.6, 6.6), min(_ln(px, py, 7.5, 6.6, 8.5, 6.6), _ln(px, py, 10.4, 6.6, 11.4, 6.6)))
        return min(frame, min(row0, _ln(px, py, 5.4, 9.6, 10.6, 9.6)))
    if icon_id == ICON_CODE:
        return min(_ln3(px, py, 5.6, 4.4, 2.6, 8.0, 5.6, 11.6), min(_ln3(px, py, 10.4, 4.4, 13.4, 8.0, 10.4, 11.6), _ln(px, py, 9.0, 3.8, 7.0, 12.2)))
    if icon_id == ICON_SPHERE:
        var c = _ring(_sd_circle(px, py, 8.0, 8.0, 5.0))
        var eq = _ln(px, py, 3.2, 8.0, 12.8, 8.0)
        var mer = _ln(px, py, 8.0, 3.2, 8.0, 12.8)
        return min(c, min(eq, mer))
    if icon_id == ICON_CAMERA:
        var body = _ring(_sd_box(px, py, 6.6, 8.0, 3.8, 3.2, 0.8))
        return min(body, _ln3(px, py, 10.6, 7.0, 13.4, 5.0, 13.4, 11.0))
    if icon_id == ICON_LIGHT:
        var bulb = _ring(_sd_circle(px, py, 8.0, 6.8, 3.2))
        return min(bulb, min(_ln(px, py, 6.2, 11.6, 9.8, 11.6), _ln(px, py, 6.8, 13.4, 9.2, 13.4)))
    if icon_id == ICON_CLOSE:
        return min(_ln(px, py, 4.2, 4.2, 11.8, 11.8), _ln(px, py, 11.8, 4.2, 4.2, 11.8))
    if icon_id == ICON_MALPHAS:
        var left_col = _sd_box(px, py, 3.4, 9.6, 1.0, 2.6, 0.1)
        var right_col = _sd_box(px, py, 12.6, 9.6, 1.0, 2.6, 0.1)
        var spine = _sd_box(px, py, 8.0, 11.6, 1.0, 2.0, 0.1)
        var brow = min(_ln(px, py, 2.8, 4.8, 8.0, 7.6), _ln(px, py, 13.2, 4.8, 8.0, 7.6))
        var beak = _ln(px, py, 8.2, 6.6, 11.2, 9.0)
        return min(min(left_col, right_col), min(spine, min(brow, beak)))
    if icon_id == ICON_TRANSFORM:
        var ax = min(_ln(px, py, 5.0, 11.0, 5.0, 3.2), min(_ln(px, py, 5.0, 11.0, 12.8, 11.0), _ln(px, py, 5.0, 11.0, 2.8, 13.2)))
        return min(ax, min(_ln3(px, py, 3.6, 4.8, 5.0, 3.2, 6.4, 4.8), _ln3(px, py, 11.2, 9.6, 12.8, 11.0, 11.2, 12.4)))
    if icon_id == ICON_VELOCITY:
        var arr = min(_ln(px, py, 6.0, 8.0, 13.2, 8.0), _ln3(px, py, 9.8, 4.8, 13.2, 8.0, 9.8, 11.2))
        return min(arr, min(_ln(px, py, 2.6, 5.2, 6.8, 5.2), min(_ln(px, py, 2.0, 8.0, 4.2, 8.0), _ln(px, py, 2.6, 10.8, 6.8, 10.8))))
    if icon_id == ICON_WORLD:
        return min(_ring(_sd_circle(px, py, 8.0, 8.0, 5.2)), min(_ln(px, py, 2.8, 8.0, 13.2, 8.0), _ring(_sd_box(px, py, 8.0, 8.0, 2.2, 5.1, 2.1))))
    if icon_id == ICON_RENDER:
        var top = min(_ln3(px, py, 8.0, 2.6, 13.2, 5.8, 8.0, 9.0), _ln3(px, py, 8.0, 9.0, 2.8, 5.8, 8.0, 2.6))
        return min(top, min(_ln3(px, py, 2.8, 8.8, 8.0, 12.0, 13.2, 8.8), _ln3(px, py, 2.8, 11.4, 8.0, 14.4, 13.2, 11.4)))
    if icon_id == ICON_MATERIAL:
        return min(_ring(_sd_circle(px, py, 8.0, 8.0, 5.0)), min(_ln(px, py, 4.6, 11.4, 11.4, 4.6), _sd_circle(px, py, 6.4, 6.2, 1.35)))
    if icon_id == ICON_PROFILER:
        var b0 = _sd_box(px, py, 4.6, 10.4, 0.9, 2.2, 0.2)
        var b1 = _sd_box(px, py, 8.0, 7.6, 0.9, 5.0, 0.2)
        var b2 = _sd_box(px, py, 11.4, 9.2, 0.9, 3.4, 0.2)
        return min(_ln(px, py, 2.6, 12.8, 13.4, 12.8), min(b0, min(b1, b2)))
    if icon_id == ICON_ASSETS:
        return min(_ring(_sd_box(px, py, 8.0, 8.6, 5.0, 4.2, 0.9)), min(_ln(px, py, 3.0, 6.2, 13.0, 6.2), _ln(px, py, 6.2, 9.2, 9.8, 9.2)))
    if icon_id == ICON_GPU_SLOT:
        var core = _ring(_sd_box(px, py, 8.0, 8.0, 3.4, 3.4, 0.6))
        var p0 = min(_ln(px, py, 6.4, 2.6, 6.4, 4.4), _ln(px, py, 9.6, 2.6, 9.6, 4.4))
        var p1 = min(_ln(px, py, 6.4, 11.6, 6.4, 13.4), _ln(px, py, 9.6, 11.6, 9.6, 13.4))
        var p2 = min(_ln(px, py, 2.6, 6.4, 4.4, 6.4), _ln(px, py, 2.6, 9.6, 4.4, 9.6))
        var p3 = min(_ln(px, py, 11.6, 6.4, 13.4, 6.4), _ln(px, py, 11.6, 9.6, 13.4, 9.6))
        return min(core, min(min(p0, p1), min(p2, p3)))
    if icon_id == ICON_YAW:
        var arc = _ring(_sd_circle(px, py, 3.4, 12.2, 6.4))
        if px < 3.4 or py > 12.2:
            arc = Float32(10.0)
        return min(min(_ln(px, py, 3.4, 12.2, 12.6, 12.2), _ln(px, py, 3.4, 12.2, 11.2, 4.4)), arc)
    return Float32(10.0)


def ui_build_embedded_sdf_atlas(out_rgba_ptr: Pointer[UInt8, MutUntrackedOrigin], atlas_w: Int = UI_ATLAS_W, atlas_h: Int = UI_ATLAS_H) -> Int32:
    if Int(out_rgba_ptr) == 0 or atlas_w != UI_ATLAS_W or atlas_h != UI_ATLAS_H:
        return -1
    for i in range(96):
        _rasterize_ascii_sdf_cell(out_rgba_ptr, atlas_w, i, _ascii_bitmap_5x7(32 + i))
    for cell in range(96, 160):
        var cx = cell & 15; var cy = cell >> 4; var cid = UInt32(cell)
        for ly in range(UI_ATLAS_CELL):
            var py = (Float32(ly) + 0.5) * Float32(0.5)
            for lx in range(UI_ATLAS_CELL):
                _write_cell_px(out_rgba_ptr, atlas_w, cx, cy, lx, ly, _sdf_to_u8(_eval_icon_sdf(cid, (Float32(lx) + 0.5) * Float32(0.5), py)))
    return 0


@always_inline
def ui_glyph_metric(cell_id: UInt32) -> GlyphMetric:
    var c = Int(cell_id) if cell_id < 256 else 95
    var cx = Float32(c & 15); var cy = Float32(c >> 4)
    var inv_w = Float32(1.0) / Float32(UI_ATLAS_W); var inv_h = Float32(1.0) / Float32(UI_ATLAS_H)
    return GlyphMetric(
        (cx * Float32(UI_ATLAS_CELL) + 0.5) * inv_w, (cy * Float32(UI_ATLAS_CELL) + 0.5) * inv_h,
        ((cx + 1.0) * Float32(UI_ATLAS_CELL) - 0.5) * inv_w, ((cy + 1.0) * Float32(UI_ATLAS_CELL) - 0.5) * inv_h,
        Float32(0.62) if c < 96 else Float32(1.0), Float32(0.78) if c < 96 else Float32(1.0), Float32(1.0), Float32(0.0),
    )

@always_inline
def ui_glyph_uv_fp16(cell_id: UInt32) -> SIMD[DType.uint16, 4]:
    var m = ui_glyph_metric(cell_id)
    return SIMD[DType.uint16, 4](f32_to_fp16(m.u0), f32_to_fp16(m.v0), f32_to_fp16(m.u1), f32_to_fp16(m.v1))

@always_inline
def ui_measure_bytes_px(ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int, font_size_px: Float32) -> Float32:
    return Float32(length) * font_size_px * Float32(0.62) if length > 0 else Float32(0.0)

@always_inline
def ui_measure_text_px(text: String, font_size_px: Float32) -> Float32:
    return Float32(len(text.as_bytes())) * font_size_px * Float32(0.62)


def ui_measure_bytes_px_ex(ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int, font_size_px: Float32, metrics: UiFontMetrics) -> Float32:
    if length <= 0 or Int(ptr) == 0:
        return Float32(0.0)
    if not metrics.centered:
        return Float32(length) * font_size_px * Float32(0.62)
    var total: Float32 = 0.0
    for i in range(length):
        total += metrics.advance_norm(Int(ptr[unsafe_offset=i]))
    return total * font_size_px


def ui_measure_text_px_ex(text: String, font_size_px: Float32, metrics: UiFontMetrics) -> Float32:
    var span = text.as_bytes()
    if len(span) == 0:
        return Float32(0.0)
    var w = ui_measure_bytes_px_ex(
        Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(span.unsafe_ptr())),
        len(span), font_size_px, metrics,
    )
    _ = span[0]
    return w


def ui_emit_text_bytes_ex(
    out_prims: Pointer[UIPrimitive, MutUntrackedOrigin], mut prim_count: Int, max_prims: Int,
    x: Float32, y: Float32, bytes_ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int,
    font_size_px: Float32, fg_rgba8: UInt32,
    clip_x0: Float32, clip_y0: Float32, clip_x1: Float32, clip_y1: Float32,
    metrics: UiFontMetrics,
) -> Int:
    if length <= 0 or Int(bytes_ptr) == 0 or clip_x1 <= clip_x0 or clip_y1 <= clip_y0:
        return 0
    var qw = font_size_px * metrics.quad_scale_w
    var qh = font_size_px * metrics.quad_scale_h
    var gy0 = y + (font_size_px - qh) * Float32(0.5) if metrics.centered else y
    if gy0 + qh <= clip_y0 or gy0 >= clip_y1:
        return 0
    var cur_x = x; var emitted = 0
    for i in range(length):
        if prim_count >= max_prims:
            break
        var ch = Int(bytes_ptr[unsafe_offset=i])
        var adv = font_size_px * metrics.advance_norm(ch)
        var gx0 = cur_x + (adv - qw) * Float32(0.5) if metrics.centered else cur_x
        if ch > 32 and gx0 + qw > clip_x0 and gx0 < clip_x1:
            var cell = UInt32(ch - 32) if ch <= 126 else UInt32(95)
            var uv = ui_glyph_uv_fp16(cell)
            out_prims[unsafe_offset=prim_count] = UIPrimitive.glyph_uv(
                gx0, gy0, gx0 + qw, gy0 + qh, clip_x0, clip_y0, clip_x1, clip_y1,
                uv[0], uv[1], uv[2], uv[3], fg_rgba8, cell,
            )
            prim_count += 1; emitted += 1
        cur_x += adv
    return emitted


def ui_emit_text_ex(
    out_prims: Pointer[UIPrimitive, MutUntrackedOrigin], mut prim_count: Int, max_prims: Int,
    x: Float32, y: Float32, text: String, font_size_px: Float32, fg_rgba8: UInt32,
    clip_x0: Float32, clip_y0: Float32, clip_x1: Float32, clip_y1: Float32,
    metrics: UiFontMetrics,
) -> Int:
    var span = text.as_bytes()
    if len(span) == 0:
        return 0
    var emitted = ui_emit_text_bytes_ex(
        out_prims, prim_count, max_prims, x, y,
        Pointer[UInt8, ImmutAnyOrigin](unsafe_from_address=Int(span.unsafe_ptr())),
        len(span), font_size_px, fg_rgba8, clip_x0, clip_y0, clip_x1, clip_y1, metrics,
    )
    _ = span[0]
    return emitted


def ui_emit_text_bytes(
    out_prims: Pointer[UIPrimitive, MutUntrackedOrigin], mut prim_count: Int, max_prims: Int,
    x: Float32, y: Float32, bytes_ptr: Pointer[UInt8, ImmutAnyOrigin], length: Int,
    font_size_px: Float32, fg_rgba8: UInt32,
    clip_x0: Float32, clip_y0: Float32, clip_x1: Float32, clip_y1: Float32,
) -> Int:
    var m = UiFontMetrics()
    return ui_emit_text_bytes_ex(
        out_prims, prim_count, max_prims, x, y, bytes_ptr, length,
        font_size_px, fg_rgba8, clip_x0, clip_y0, clip_x1, clip_y1, m,
    )


def ui_emit_text(
    out_prims: Pointer[UIPrimitive, MutUntrackedOrigin], mut prim_count: Int, max_prims: Int,
    x: Float32, y: Float32, text: String, font_size_px: Float32, fg_rgba8: UInt32,
    clip_x0: Float32, clip_y0: Float32, clip_x1: Float32, clip_y1: Float32,
) -> Int:
    var m = UiFontMetrics()
    return ui_emit_text_ex(
        out_prims, prim_count, max_prims, x, y, text, font_size_px,
        fg_rgba8, clip_x0, clip_y0, clip_x1, clip_y1, m,
    )


def ui_emit_icon(
    out_prims: Pointer[UIPrimitive, MutUntrackedOrigin], mut prim_count: Int, max_prims: Int,
    x: Float32, y: Float32, size_px: Float32, icon_id: UInt32, fg_rgba8: UInt32,
    clip_x0: Float32, clip_y0: Float32, clip_x1: Float32, clip_y1: Float32,
) -> Int:
    if prim_count >= max_prims or clip_x1 <= clip_x0 or clip_y1 <= clip_y0 or x + size_px <= clip_x0 or x >= clip_x1 or y + size_px <= clip_y0 or y >= clip_y1:
        return 0
    var uv = ui_glyph_uv_fp16(icon_id)
    out_prims[unsafe_offset=prim_count] = UIPrimitive.glyph_uv(
        x, y, x + size_px, y + size_px, clip_x0, clip_y0, clip_x1, clip_y1,
        uv[0], uv[1], uv[2], uv[3], fg_rgba8, icon_id,
    )
    prim_count += 1
    return 1
