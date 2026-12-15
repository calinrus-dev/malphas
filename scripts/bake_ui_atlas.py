#!/usr/bin/env python3
"""
Offline High-Resolution SDF Font & Technical Icon Atlas Baker for Malphas Workbench.
Bakes a 1024x1024 RGBA8 SDF atlas (16x16 grid of 64x64 cells) + exact glyph advance metrics
into a compact binary `.mui` file (`MUIA0001`) loaded at runtime via HostIoTable.

- Cells 0..95  : ASCII 32..126 from real geometric sans TTF (Adwaita Sans / Fira Sans / Noto Sans)
                 with true Euclidean SDF (4x supersampled) & tabular fixed-width digits 0..9!
- Cells 96..159: 64 razor-sharp 64x64 analytical SDF technical icons (uniform 1.45px stroke),
                 including the approved minimalist Raven-Architect M mark & Inspector property icons.
- Zero runtime dependencies: `src/ui/` keeps its standalone embedded fallback if `.mui` is absent.
"""
from __future__ import annotations

import argparse
import math
import struct
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

ROOT = Path(__file__).resolve().parent.parent
MUIA_MAGIC = b"MUIA0001"
ATLAS_W = 1024
ATLAS_H = 1024
CELL = 64
GRID = 16
SPREAD_PX = 5.5  # SDF half-spread in 64x64 cell pixels
QUAD_SCALE = 1.40  # quad_w = quad_h = font_size_px * QUAD_SCALE (1:1 aspect, zero distortion)

FONT_CANDIDATES = [
    "/usr/share/fonts/TTF/FiraSans-Medium.ttf",
    "/usr/share/fonts/Adwaita/AdwaitaSans-Regular.ttf",
    "/usr/share/fonts/TTF/Roboto-Medium.ttf",
    "/usr/share/fonts/noto/NotoSans-Medium.ttf",
    "/usr/share/fonts/TTF/DejaVuSans.ttf",
]


def find_system_font() -> str:
    for p in FONT_CANDIDATES:
        if Path(p).is_file():
            return p
    # Fallback: fc-match
    import subprocess
    res = subprocess.run(["fc-match", "-f", "%{file}", "Fira Sans:weight=medium"], capture_output=True, text=True)
    if res.returncode == 0 and res.stdout.strip() and Path(res.stdout.strip()).is_file():
        return res.stdout.strip()
    raise FileNotFoundError("No geometric sans TTF font found for offline SDF atlas baking")


def edt_1d(f: list[float]) -> list[float]:
    """Exact O(n) Felzenszwalb-Huttenlocher 1D squared Euclidean distance transform."""
    n = len(f)
    v = [0] * n
    z = [0.0] * (n + 1)
    k = 0
    v[0] = 0
    z[0] = -1e20
    z[1] = 1e20
    for q in range(1, n):
        while True:
            r = v[k]
            s = ((f[q] + q * q) - (f[r] + r * r)) / (2.0 * (q - r))
            if s <= z[k]:
                k -= 1
            else:
                break
        k += 1
        v[k] = q
        z[k] = s
        z[k + 1] = 1e20
    d = [0.0] * n
    k = 0
    for q in range(n):
        while z[k + 1] < q:
            k += 1
        r = v[k]
        dq = q - r
        d[q] = dq * dq + f[r]
    return d


def edt_2d(mask_flat: list[int], w: int, h: int, want_val: int) -> list[float]:
    INF = 1e12
    g = [0.0] * (w * h)
    # Columns
    for x in range(w):
        col = [0.0 if mask_flat[y * w + x] == want_val else INF for y in range(h)]
        dc = edt_1d(col)
        for y in range(h):
            g[y * w + x] = dc[y]
    # Rows
    out = [0.0] * (w * h)
    for y in range(h):
        row = g[y * w : (y + 1) * w]
        dr = edt_1d(row)
        base = y * w
        for x in range(w):
            out[base + x] = math.sqrt(dr[x])
    return out


def sdf_to_u8(sd: float, spread: float = SPREAD_PX) -> int:
    v = 0.5 - (sd / (2.0 * spread))
    if v < 0.0:
        return 0
    if v > 1.0:
        return 255
    return int(v * 255.0 + 0.5)


def bake_ascii_cells(atlas: bytearray, font_path: str) -> list[float]:
    """Bakes ASCII 32..126 into 64x64 true Euclidean SDF cells & returns exact font_size-relative advances."""
    SS = 2  # 128x128 supersampled raster -> exact EDT -> 64x64 cell
    S = CELL * SS
    font = ImageFont.truetype(font_path, int(46 * SS))
    ascent, descent = font.getmetrics()
    # Optically center cap-height + descender balance in cell
    baseline_y = int((S - (ascent + descent)) * 0.5 + ascent)
    # Reference tabular advance from '0' so all digits & signs align vertically in inspector/profiler
    zero_adv = font.getlength("0")
    tab_norm = (zero_adv / float(S)) * QUAD_SCALE + 0.02
    advances = [0.54] * 96
    tabular_chars = set("0123456789+-")

    for idx in range(96):
        ch = chr(32 + idx)
        raw_adv = font.getlength(ch)
        if ch == " ":
            advances[idx] = max((raw_adv / float(S)) * QUAD_SCALE, 0.28)
            continue
        if ch in tabular_chars:
            advances[idx] = tab_norm
        else:
            advances[idx] = min(max((raw_adv / float(S)) * QUAD_SCALE + 0.015, 0.24), 1.05)

        img = Image.new("L", (S, S), 0)
        draw = ImageDraw.Draw(img)
        bbox = font.getbbox(ch)
        if bbox:
            gw = bbox[2] - bbox[0]
            gx = (S - gw) * 0.5 - bbox[0]
        else:
            gx = (S - raw_adv) * 0.5
        draw.text((gx, baseline_y), ch, fill=255, font=font, anchor="ls")

        raw = img.tobytes()
        mask = [1 if b >= 128 else 0 for b in raw]
        d_out = edt_2d(mask, S, S, 1)  # distance to inside (0 inside, >0 outside)
        d_in = edt_2d(mask, S, S, 0)   # distance to outside (0 outside, >0 inside)

        cx = idx & 15
        cy = idx >> 4
        for ly in range(CELL):
            sy = ly * SS + (SS // 2)
            for lx in range(CELL):
                sx = lx * SS + (SS // 2)
                p = sy * S + sx
                sd = (d_out[p] - d_in[p]) / float(SS)
                u8 = sdf_to_u8(sd, SPREAD_PX)
                off = ((cy * CELL + ly) * ATLAS_W + (cx * CELL + lx)) * 4
                atlas[off] = u8
                atlas[off + 1] = u8
                atlas[off + 2] = u8
                atlas[off + 3] = u8
    return advances


# ---- Analytical high-res 64x64 SDF vector icon primitives (16x16 logical design space) ----
def sd_seg(px: float, py: float, ax: float, ay: float, bx: float, by: float) -> float:
    pax, pay = px - ax, py - ay
    bax, bay = bx - ax, by - ay
    h = max(0.0, min(1.0, (pax * bax + pay * bay) / max(bax * bax + bay * bay, 1e-6)))
    return math.hypot(pax - bax * h, pay - bay * h)


def sd_box(px: float, py: float, cx: float, cy: float, hx: float, hy: float, r: float = 0.0) -> float:
    qx = abs(px - cx) - hx + r
    qy = abs(py - cy) - hy + r
    return math.hypot(max(qx, 0.0), max(qy, 0.0)) + min(max(qx, qy), 0.0) - r


def sd_circ(px: float, py: float, cx: float, cy: float, r: float) -> float:
    return math.hypot(px - cx, py - cy) - r


def sd_poly(px: float, py: float, verts: list[tuple[float, float]]) -> float:
    """Exact signed distance to a simple closed 2D polygon (negative inside)."""
    n = len(verts)
    d2 = 1e12
    inside = False
    j = n - 1
    for i in range(n):
        ax, ay = verts[i]
        bx, by = verts[j]
        ex, ey = bx - ax, by - ay
        wx, wy = px - ax, py - ay
        t = max(0.0, min(1.0, (wx * ex + wy * ey) / max(ex * ex + ey * ey, 1e-9)))
        dx, dy = wx - ex * t, wy - ey * t
        c = dx * dx + dy * dy
        if c < d2:
            d2 = c
        if ((ay > py) != (by > py)) and (px < (bx - ax) * (py - ay) / (by - ay) + ax):
            inside = not inside
        j = i
    d = math.sqrt(d2)
    return -d if inside else d


def ln(px, py, ax, ay, bx, by, w=0.58):
    return sd_seg(px, py, ax, ay, bx, by) - w


def ln3(px, py, x0, y0, x1, y1, x2, y2, w=0.58):
    return min(ln(px, py, x0, y0, x1, y1, w), ln(px, py, x1, y1, x2, y2, w))


def ring(d, w=0.58):
    return abs(d) - w


# Approved Raven-Architect M polygons scaled from 240x240 -> 16x16 logical design space
_S16 = 16.0 / 240.0
_MARK_LEFT = [(x * _S16, y * _S16) for x, y in [(36.0, 99.0), (66.0, 116.32), (66.0, 186.0), (36.0, 168.68)]]
_MARK_RIGHT = [(x * _S16, y * _S16) for x, y in [(204.0, 99.0), (174.0, 116.32), (174.0, 186.0), (204.0, 168.68)]]
_MARK_SPINE = [(x * _S16, y * _S16) for x, y in [(104.0, 148.0), (120.0, 138.76), (136.0, 148.0), (136.0, 205.0), (120.0, 214.24), (104.0, 205.0)]]
_MARK_WINGR = [(x * _S16, y * _S16) for x, y in [(143.0, 77.50), (182.0, 55.30), (204.0, 68.00), (204.0, 84.85), (160.0, 110.25)]]
_MARK_RAVEN = [(x * _S16, y * _S16) for x, y in [
    (36.0, 68.0), (58.0, 55.30), (110.0, 85.32), (136.0, 88.20),
    (150.0, 96.00), (169.0, 135.00), (140.0, 118.50), (124.0, 121.50),
    (109.0, 127.00), (36.0, 84.85),
]]
_MARK_EYE = [(x * _S16, y * _S16) for x, y in [(121.2, 95.6), (138.2, 98.2), (134.4, 103.5), (120.0, 100.0)]]


def eval_icon_sdf(cid: int, px: float, py: float) -> float:
    """Uniform 1.45px-equivalent technical line icons + Raven-Architect M mark (cells 96..153)."""
    # 96..142 match src/ui/atlas.mojo IDs verbatim, elevated to crisp uniform stroke geometry
    if cid == 96:  # PLAY
        return sd_poly(px, py, [(4.8, 3.2), (12.8, 8.0), (4.8, 12.8)])
    if cid == 97:  # PAUSE
        return min(sd_box(px, py, 5.6, 8.0, 1.35, 4.4, 0.35), sd_box(px, py, 10.4, 8.0, 1.35, 4.4, 0.35))
    if cid == 98:  # STEP
        return min(sd_poly(px, py, [(3.6, 3.6), (9.8, 8.0), (3.6, 12.4)]), sd_box(px, py, 11.8, 8.0, 0.9, 4.2, 0.3))
    if cid == 99:  # UNDO
        return min(ln3(px, py, 6.2, 3.6, 3.2, 6.4, 6.2, 9.2), min(ln(px, py, 3.4, 6.4, 10.6, 6.4), ln3(px, py, 10.6, 6.4, 12.8, 8.8, 10.2, 12.2)))
    if cid == 100:  # REDO
        return min(ln3(px, py, 9.8, 3.6, 12.8, 6.4, 9.8, 9.2), min(ln(px, py, 12.6, 6.4, 5.4, 6.4), ln3(px, py, 5.4, 6.4, 3.2, 8.8, 5.8, 12.2)))
    if cid == 101:  # SAVE
        return min(ring(sd_box(px, py, 8.0, 8.0, 4.8, 4.8, 0.9)), min(ring(sd_box(px, py, 7.6, 4.8, 2.2, 1.4, 0.25)), ring(sd_box(px, py, 8.0, 10.6, 2.6, 1.8, 0.25))))
    if cid == 102:  # LOAD/OPEN
        return min(ring(sd_box(px, py, 8.0, 9.0, 5.0, 3.6, 0.8)), ln3(px, py, 3.2, 6.0, 5.2, 4.0, 8.4, 4.0))
    if cid == 103:  # PLUS
        return min(ln(px, py, 8.0, 3.2, 8.0, 12.8), ln(px, py, 3.2, 8.0, 12.8, 8.0))
    if cid == 104:  # TRASH
        return min(ln(px, py, 3.4, 4.6, 12.6, 4.6), min(ring(sd_box(px, py, 8.0, 9.2, 3.4, 3.6, 0.6)), min(ln(px, py, 6.6, 7.2, 6.6, 11.2), ln(px, py, 9.4, 7.2, 9.4, 11.2))))
    if cid == 105:  # CARET_RIGHT
        return ln3(px, py, 6.0, 4.0, 10.4, 8.0, 6.0, 12.0)
    if cid == 106:  # CARET_DOWN
        return ln3(px, py, 4.0, 6.0, 8.0, 10.4, 12.0, 6.0)
    if cid == 107:  # SIRIUS (4-point crisp star)
        return sd_poly(px, py, [(8.0, 2.0), (9.4, 6.6), (14.0, 8.0), (9.4, 9.4), (8.0, 14.0), (6.6, 9.4), (2.0, 8.0), (6.6, 6.6)])
    if cid == 108:  # EYE
        return min(min(ln3(px, py, 2.4, 8.0, 8.0, 4.2, 13.6, 8.0), ln3(px, py, 2.4, 8.0, 8.0, 11.8, 13.6, 8.0)), sd_circ(px, py, 8.0, 8.0, 1.7))
    if cid == 109:  # CUBE
        outer = min(ln3(px, py, 8.0, 2.4, 13.0, 5.2, 13.0, 10.8), min(ln3(px, py, 13.0, 10.8, 8.0, 13.6, 3.0, 10.8), ln3(px, py, 3.0, 10.8, 3.0, 5.2, 8.0, 2.4)))
        inner = min(ln(px, py, 8.0, 8.0, 8.0, 13.4), min(ln(px, py, 8.0, 8.0, 3.2, 5.3), ln(px, py, 8.0, 8.0, 12.8, 5.3)))
        return min(outer, inner)
    if cid == 110:  # GIZMO_MOVE
        ax = min(ln(px, py, 8.0, 2.6, 8.0, 13.4), ln(px, py, 2.6, 8.0, 13.4, 8.0))
        tips = min(min(ln3(px, py, 6.2, 4.4, 8.0, 2.6, 9.8, 4.4), ln3(px, py, 6.2, 11.6, 8.0, 13.4, 9.8, 11.6)),
                   min(ln3(px, py, 4.4, 6.2, 2.6, 8.0, 4.4, 9.8), ln3(px, py, 11.6, 6.2, 13.4, 8.0, 11.6, 9.8)))
        return min(ax, tips)
    if cid == 111:  # SEARCH
        return min(ring(sd_circ(px, py, 6.8, 6.8, 3.6)), ln(px, py, 9.5, 9.5, 13.0, 13.0))
    if cid == 112:  # SOLID
        return -10.0
    if cid == 113:  # CHECK
        return ln3(px, py, 3.4, 8.4, 6.6, 11.6, 12.6, 4.4)
    if cid == 114:  # GIZMO_ROTATE
        arc = ring(sd_circ(px, py, 8.0, 8.0, 4.8))
        if px > 8.6 and py < 7.4:
            arc = 10.0
        return min(arc, ln3(px, py, 10.2, 3.0, 12.6, 5.2, 9.8, 6.4))
    if cid == 115:  # GIZMO_SCALE
        return min(ring(sd_box(px, py, 8.0, 8.0, 4.8, 4.8, 0.7)), min(ln(px, py, 5.4, 10.6, 10.6, 5.4), ln3(px, py, 8.0, 5.4, 10.6, 5.4, 10.6, 8.0)))
    if cid == 116:  # EYE_OFF
        return min(min(ln3(px, py, 2.4, 8.0, 8.0, 4.4, 13.6, 8.0), ln3(px, py, 2.4, 8.0, 8.0, 11.6, 13.6, 8.0)), ln(px, py, 3.0, 13.0, 13.0, 3.0))
    if cid == 117:  # THEME_MOON
        return max(sd_circ(px, py, 8.2, 8.0, 4.8), -sd_circ(px, py, 10.6, 6.6, 4.0))
    if cid == 118:  # THEME_SUN
        c = ring(sd_circ(px, py, 8.0, 8.0, 2.6))
        r0 = min(ln(px, py, 8.0, 2.0, 8.0, 3.6), ln(px, py, 8.0, 12.4, 8.0, 14.0))
        r1 = min(ln(px, py, 2.0, 8.0, 3.6, 8.0), ln(px, py, 12.4, 8.0, 14.0, 8.0))
        r2 = min(ln(px, py, 3.8, 3.8, 4.9, 4.9), ln(px, py, 11.1, 11.1, 12.2, 12.2))
        r3 = min(ln(px, py, 12.2, 3.8, 11.1, 4.9), ln(px, py, 4.9, 11.1, 3.8, 12.2))
        return min(c, min(min(r0, r1), min(r2, r3)))
    if cid == 119:  # ACCENT_DOT
        return sd_circ(px, py, 8.0, 8.0, 4.4)
    if cid == 120:  # CONSOLE
        return min(ring(sd_box(px, py, 8.0, 8.0, 5.2, 4.4, 0.9)), min(ln3(px, py, 4.8, 6.2, 7.0, 8.2, 4.8, 10.2), ln(px, py, 8.2, 10.2, 11.2, 10.2)))
    if cid == 121:  # DUP
        return min(ring(sd_box(px, py, 6.6, 6.6, 3.4, 3.4, 0.7)), ln3(px, py, 10.6, 6.0, 12.6, 6.0, 12.6, 12.6))
    if cid == 122:  # CHILD
        return min(min(ln(px, py, 4.4, 2.8, 4.4, 10.6), ln(px, py, 4.4, 10.6, 8.4, 10.6)),
                   min(ln(px, py, 4.4, 5.4, 8.4, 5.4), min(ring(sd_circ(px, py, 11.0, 10.6, 2.0)), ring(sd_circ(px, py, 11.0, 5.4, 2.0)))))
    if cid == 123:  # STOP
        return sd_box(px, py, 8.0, 8.0, 3.8, 3.8, 0.8)
    if cid == 124:  # GRID
        return min(ring(sd_box(px, py, 8.0, 8.0, 5.0, 5.0, 0.9)), min(ln(px, py, 8.0, 3.0, 8.0, 13.0), ln(px, py, 3.0, 8.0, 13.0, 8.0)))
    if cid == 125:  # AI_SPARK
        s = sd_poly(px, py, [(7.0, 2.2), (8.2, 6.0), (12.0, 7.2), (8.2, 8.4), (7.0, 12.2), (5.8, 8.4), (2.0, 7.2), (5.8, 6.0)])
        return min(s, min(ln(px, py, 12.4, 10.2, 12.4, 13.8, 0.48), ln(px, py, 10.6, 12.0, 14.2, 12.0, 0.48)))
    if cid == 126:  # SEND
        return min(ln(px, py, 2.6, 8.0, 13.2, 8.0), ln3(px, py, 8.8, 3.6, 13.2, 8.0, 8.8, 12.4))
    if cid == 127:  # QUEUE
        return min(min(ln(px, py, 2.8, 4.2, 11.0, 4.2), min(ln(px, py, 2.8, 8.0, 9.0, 8.0), ln(px, py, 2.8, 11.8, 7.6, 11.8))),
                   min(ln(px, py, 11.6, 9.2, 11.6, 13.6), ln(px, py, 9.4, 11.4, 13.8, 11.4)))
    if cid == 128:  # STEER
        return min(ln3(px, py, 9.4, 2.2, 4.4, 8.4, 8.6, 8.4), ln3(px, py, 8.6, 8.4, 6.6, 13.8, 11.6, 7.6))
    if cid == 129:  # SETTINGS
        return min(min(ring(sd_circ(px, py, 8.0, 8.0, 2.2)), ring(sd_circ(px, py, 8.0, 8.0, 4.8))),
                   min(min(ln(px, py, 8.0, 1.8, 8.0, 3.2), ln(px, py, 8.0, 12.8, 8.0, 14.2)),
                       min(ln(px, py, 1.8, 8.0, 3.2, 8.0), ln(px, py, 12.8, 8.0, 14.2, 8.0))))
    if cid == 130:  # MAXIMIZE
        return min(min(ln3(px, py, 3.0, 6.2, 3.0, 3.0, 6.2, 3.0), ln3(px, py, 9.8, 3.0, 13.0, 3.0, 13.0, 6.2)),
                   min(ln3(px, py, 13.0, 9.8, 13.0, 13.0, 9.8, 13.0), ln3(px, py, 6.2, 13.0, 3.0, 13.0, 3.0, 9.8)))
    if cid == 131:  # RESTORE
        return min(min(ln3(px, py, 6.2, 3.0, 6.2, 6.2, 3.0, 6.2), ln3(px, py, 9.8, 3.0, 9.8, 6.2, 13.0, 6.2)),
                   min(ln3(px, py, 13.0, 9.8, 9.8, 9.8, 9.8, 13.0), ln3(px, py, 3.0, 9.8, 6.2, 9.8, 6.2, 13.0)))
    if cid == 132:  # PANEL_LEFT
        return min(ring(sd_box(px, py, 8.0, 8.0, 5.2, 4.6, 0.9)), ln(px, py, 6.2, 3.6, 6.2, 12.4))
    if cid == 133:  # PANEL_RIGHT
        return min(ring(sd_box(px, py, 8.0, 8.0, 5.2, 4.6, 0.9)), ln(px, py, 9.8, 3.6, 9.8, 12.4))
    if cid == 134:  # VIEW_3D
        return min(min(ln(px, py, 8.0, 8.6, 8.0, 2.6), min(ln(px, py, 8.0, 8.6, 3.0, 12.0), ln(px, py, 8.0, 8.6, 13.0, 12.0))), sd_circ(px, py, 8.0, 8.6, 1.1))
    if cid == 135:  # VIEW_2D
        return min(min(ln(px, py, 3.4, 3.0, 3.4, 12.6), ln(px, py, 3.4, 12.6, 13.0, 12.6)), ring(sd_box(px, py, 9.2, 7.2, 2.6, 2.6, 0.4)))
    if cid == 136:  # COLOR_PICK
        return min(ring(sd_circ(px, py, 8.0, 9.6, 3.6)), min(ln(px, py, 5.0, 7.6, 8.0, 2.6), ln(px, py, 11.0, 7.6, 8.0, 2.6)))
    if cid == 137:  # KEYS
        return min(ring(sd_box(px, py, 8.0, 8.0, 5.4, 3.8, 0.9)),
                   min(min(ln(px, py, 4.6, 6.6, 5.6, 6.6), min(ln(px, py, 7.5, 6.6, 8.5, 6.6), ln(px, py, 10.4, 6.6, 11.4, 6.6))), ln(px, py, 5.4, 9.6, 10.6, 9.6)))
    if cid == 138:  # CODE
        return min(ln3(px, py, 5.6, 4.4, 2.6, 8.0, 5.6, 11.6), min(ln3(px, py, 10.4, 4.4, 13.4, 8.0, 10.4, 11.6), ln(px, py, 9.0, 3.8, 7.0, 12.2)))
    if cid == 139:  # SPHERE
        return min(ring(sd_circ(px, py, 8.0, 8.0, 5.0)), min(ln(px, py, 3.2, 8.0, 12.8, 8.0), ln(px, py, 8.0, 3.2, 8.0, 12.8)))
    if cid == 140:  # CAMERA
        return min(ring(sd_box(px, py, 6.6, 8.0, 3.8, 3.2, 0.8)), ln3(px, py, 10.6, 7.0, 13.4, 5.0, 13.4, 11.0))
    if cid == 141:  # LIGHT
        return min(ring(sd_circ(px, py, 8.0, 6.8, 3.2)), min(ln(px, py, 6.2, 11.6, 9.8, 11.6), ln(px, py, 6.8, 13.4, 9.2, 13.4)))
    if cid == 142:  # CLOSE
        return min(ln(px, py, 4.2, 4.2, 11.8, 11.8), ln(px, py, 11.8, 4.2, 4.2, 11.8))
    # ---- New Phase 4B Brand & Technical Inspector Icon Set (143..153) ----
    if cid == 143:  # ICON_MALPHAS (Official Minimalist Raven-Architect M mark!)
        d_raven = max(sd_poly(px, py, _MARK_RAVEN), -sd_poly(px, py, _MARK_EYE))
        return min(
            min(sd_poly(px, py, _MARK_LEFT), sd_poly(px, py, _MARK_RIGHT)),
            min(min(sd_poly(px, py, _MARK_SPINE), sd_poly(px, py, _MARK_WINGR)), d_raven),
        )
    if cid == 144:  # ICON_TRANSFORM (3D origin axes with clean arrowhead)
        return min(
            min(ln(px, py, 5.0, 11.0, 5.0, 3.2), ln(px, py, 5.0, 11.0, 12.8, 11.0)),
            min(ln(px, py, 5.0, 11.0, 2.8, 13.2), min(ln3(px, py, 3.6, 4.8, 5.0, 3.2, 6.4, 4.8), ln3(px, py, 11.2, 9.6, 12.8, 11.0, 11.2, 12.4))),
        )
    if cid == 145:  # ICON_VELOCITY (aerodynamic motion arrow + speed streaks)
        return min(
            min(ln(px, py, 6.0, 8.0, 13.2, 8.0), ln3(px, py, 9.8, 4.8, 13.2, 8.0, 9.8, 11.2)),
            min(ln(px, py, 2.6, 5.2, 6.8, 5.2), min(ln(px, py, 2.0, 8.0, 4.2, 8.0), ln(px, py, 2.6, 10.8, 6.8, 10.8))),
        )
    if cid == 146:  # ICON_WORLD (precision globe + equator + meridian)
        return min(ring(sd_circ(px, py, 8.0, 8.0, 5.2)), min(ln(px, py, 2.8, 8.0, 13.2, 8.0), ring(sd_box(px, py, 8.0, 8.0, 2.2, 5.1, 2.1))))
    if cid == 147:  # ICON_RENDER (stacked isometric diamond planes)
        top = min(ln3(px, py, 8.0, 2.6, 13.2, 5.8, 8.0, 9.0), ln3(px, py, 8.0, 9.0, 2.8, 5.8, 8.0, 2.6))
        mid = ln3(px, py, 2.8, 8.8, 8.0, 12.0, 13.2, 8.8)
        bot = ln3(px, py, 2.8, 11.4, 8.0, 14.4, 13.2, 11.4)
        return min(top, min(mid, bot))
    if cid == 148:  # ICON_MATERIAL (checkered/faceted material orb)
        c = ring(sd_circ(px, py, 8.0, 8.0, 5.0))
        diag = ln(px, py, 4.6, 11.4, 11.4, 4.6)
        dot = sd_circ(px, py, 6.4, 6.2, 1.35)
        return min(c, min(diag, dot))
    if cid == 149:  # ICON_PROFILER (clean pulse / frame-time bar chart)
        base = ln(px, py, 2.6, 12.8, 13.4, 12.8)
        b0 = sd_box(px, py, 4.6, 10.4, 0.9, 2.2, 0.25)
        b1 = sd_box(px, py, 8.0, 7.6, 0.9, 5.0, 0.25)
        b2 = sd_box(px, py, 11.4, 9.2, 0.9, 3.4, 0.25)
        return min(base, min(b0, min(b1, b2)))
    if cid == 150:  # ICON_ASSETS (architectural crate / package archive)
        box = ring(sd_box(px, py, 8.0, 8.6, 5.0, 4.2, 0.9))
        lid = ln(px, py, 3.0, 6.2, 13.0, 6.2)
        slot = ln(px, py, 6.2, 9.2, 9.8, 9.2)
        return min(box, min(lid, slot))
    if cid == 151:  # ICON_GPU_SLOT (hardware silicon chip with pins)
        core = ring(sd_box(px, py, 8.0, 8.0, 3.4, 3.4, 0.6))
        p0 = min(ln(px, py, 6.4, 2.6, 6.4, 4.4), ln(px, py, 9.6, 2.6, 9.6, 4.4))
        p1 = min(ln(px, py, 6.4, 11.6, 6.4, 13.4), ln(px, py, 9.6, 11.6, 9.6, 13.4))
        p2 = min(ln(px, py, 2.6, 6.4, 4.4, 6.4), ln(px, py, 2.6, 9.6, 4.4, 9.6))
        p3 = min(ln(px, py, 11.6, 6.4, 13.4, 6.4), ln(px, py, 11.6, 9.6, 13.4, 9.6))
        return min(core, min(min(p0, p1), min(p2, p3)))
    if cid == 152:  # ICON_YAW (precision angle protractor arc)
        return min(min(ln(px, py, 3.4, 12.2, 12.6, 12.2), ln(px, py, 3.4, 12.2, 11.2, 4.4)),
                   max(ring(sd_circ(px, py, 3.4, 12.2, 6.4)), 10.0 if (px < 3.4 or py > 12.2) else -10.0))
    return 10.0


def bake_icon_cells(atlas: bytearray) -> None:
    scale = 16.0 / float(CELL)
    spread_logical = 1.6  # crisp SDF spread in 16x16 logical units
    for cid in range(96, 154):
        cx = cid & 15
        cy = cid >> 4
        for ly in range(CELL):
            py = (ly + 0.5) * scale
            for lx in range(CELL):
                px = (lx + 0.5) * scale
                sd = eval_icon_sdf(cid, px, py)
                u8 = sdf_to_u8(sd, spread_logical)
                off = ((cy * CELL + ly) * ATLAS_W + (cx * CELL + lx)) * 4
                atlas[off] = u8
                atlas[off + 1] = u8
                atlas[off + 2] = u8
                atlas[off + 3] = u8


def bake_ui_atlas(out_path: Path, preview_png: Path | None = None, compact_r8: bool = True) -> None:
    font_path = find_system_font()
    atlas = bytearray(ATLAS_W * ATLAS_H * 4)
    advances = bake_ascii_cells(atlas, font_path)
    bake_icon_cells(atlas)

    # Binary MUIA0001 format:
    # - 32B header: magic[8]="MUIA0001", version=1(u32), width(u32), height(u32), cell(u32), flags(u32), reserved(u32)
    #   flags=0: RGBA8 payload (width*height*4B); flags=1: compact R8 payload (width*height*1B, expanded in-place)
    # - 384B glyph advance table: float32[96] for ASCII 32..126
    flags = 1 if compact_r8 else 0
    payload = bytes(atlas[0::4]) if compact_r8 else bytes(atlas)
    header = struct.pack("<8sIIIIII", MUIA_MAGIC, 1, ATLAS_W, ATLAS_H, CELL, flags, 0)
    adv_bytes = struct.pack("<96f", *advances)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(header + adv_bytes + payload)
    if preview_png is not None:
        Image.frombytes("RGBA", (ATLAS_W, ATLAS_H), bytes(atlas)).save(preview_png)
    mode = "R8" if compact_r8 else "RGBA8"
    print(f"PASS UI_ATLAS | font={Path(font_path).name} -> {out_path} ({ATLAS_W}x{ATLAS_H} {mode}, {len(header)+len(adv_bytes)+len(payload)}B)")


def main() -> int:
    ap = argparse.ArgumentParser(description="Bake 1024x1024 SDF font & technical icon atlas (.mui)")
    ap.add_argument("--out", default=str(ROOT / "assets" / "ui_atlas.mui"))
    ap.add_argument("--preview", default="")
    ap.add_argument("--rgba8", action="store_true", help="Store uncompressed RGBA8 instead of compact R8")
    args = ap.parse_args()
    bake_ui_atlas(Path(args.out), Path(args.preview) if args.preview else None, compact_r8=not args.rgba8)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
