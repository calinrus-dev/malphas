#!/usr/bin/env python3
"""Export the approved minimalist Malphas Engine brand kit into docs/brand/."""
import math
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BRAND = ROOT / "docs" / "brand"
BRAND.mkdir(parents=True, exist_ok=True)

OBSIDIAN   = "#0B0C10"
STEEL      = "#6B7280"
STEEL_MID  = "#CBD5E1"
LIGHT_MID  = "#4B5563"
LIGHT_SHAD = "#848D9A"
PURE_WHITE = "#F8FAFC"
EMERALD    = "#10B981"
AMBER      = "#F59E0B"

SANS_FONT = "Adwaita Sans, Fira Sans, Noto Sans, sans-serif"
MONO_FONT = "JetBrainsMonoNL Nerd Font, Fira Code, monospace"


def pts(coords):
    return " ".join(f"{x:.2f},{y:.2f}" for x, y in coords)


def path_poly(coords):
    s = f"M {coords[0][0]:.2f},{coords[0][1]:.2f}"
    for x, y in coords[1:]:
        s += f" L {x:.2f},{y:.2f}"
    return s + " Z"


def mark_polys():
    return {
        "left": [(36.0, 99.0), (66.0, 116.32), (66.0, 186.0), (36.0, 168.68)],
        "right": [(204.0, 99.0), (174.0, 116.32), (174.0, 186.0), (204.0, 168.68)],
        "spine": [(104.0, 148.0), (120.0, 138.76), (136.0, 148.0), (136.0, 205.0), (120.0, 214.24), (104.0, 205.0)],
        "raven_outer": [
            (36.0, 68.0), (58.0, 55.30), (110.0, 85.32), (136.0, 88.20),
            (150.0, 96.00), (169.0, 135.00), (140.0, 118.50), (124.0, 121.50),
            (109.0, 127.00), (36.0, 84.85),
        ],
        "eye_cut": [(121.2, 95.6), (138.2, 98.2), (134.4, 103.5), (120.0, 100.0)],
        "wing_r": [(143.0, 77.50), (182.0, 55.30), (204.0, 68.00), (204.0, 84.85), (160.0, 110.25)],
    }


def render_mark(m, mode="3tone_dark", include_eye=True):
    if mode == "mono_light":
        c_hero = c_mid = c_shadow = PURE_WHITE
    elif mode == "mono_dark":
        c_hero = c_mid = c_shadow = OBSIDIAN
    elif mode == "3tone_dark":
        c_hero, c_mid, c_shadow = PURE_WHITE, STEEL_MID, STEEL
    else:
        c_hero, c_mid, c_shadow = OBSIDIAN, LIGHT_MID, LIGHT_SHAD
    rd = path_poly(m["raven_outer"]) + ((" " + path_poly(m["eye_cut"])) if include_eye else "")
    return "\n".join([
        f'    <polygon points="{pts(m["left"])}" fill="{c_shadow}"/>',
        f'    <polygon points="{pts(m["right"])}" fill="{c_shadow}"/>',
        f'    <polygon points="{pts(m["spine"])}" fill="{c_mid}"/>',
        f'    <polygon points="{pts(m["wing_r"])}" fill="{c_mid}"/>',
        f'    <path d="{rd}" fill="{c_hero}" fill-rule="evenodd"/>',
    ])


def circular_text(text, cx, cy, radius, step_deg, top, font_family, font_size, font_weight, fill):
    n = len(text)
    total_span = (n - 1) * step_deg
    dy_px = font_size * 0.35
    out = []
    for i, ch in enumerate(text):
        if ch == " ":
            continue
        theta_deg = (-90.0 - total_span * 0.5 + i * step_deg) if top else (90.0 + total_span * 0.5 - i * step_deg)
        rot_deg = (theta_deg + 90.0) if top else (theta_deg - 90.0)
        rad = math.radians(theta_deg)
        x = cx + radius * math.cos(rad)
        y = cy + radius * math.sin(rad)
        safe = ch.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
        out.append(
            f'<text x="0" y="{dy_px:.2f}" transform="translate({x:.2f},{y:.2f}) rotate({rot_deg:.2f})" '
            f'fill="{fill}" font-family="{font_family}" font-size="{font_size}" font-weight="{font_weight}" '
            f'text-anchor="middle">{safe}</text>'
        )
    return "\n  ".join(out)


def export_marks(m):
    specs = [
        ("malphas-mark-dark.svg", "3tone_dark", True, 512),
        ("malphas-mark-light.svg", "3tone_light", True, 512),
        ("malphas-mark-mono-light.svg", "mono_light", True, 512),
        ("malphas-mark-mono-dark.svg", "mono_dark", True, 512),
        ("malphas-mark-16px.svg", "mono_light", False, 16),
    ]
    for fname, mode, eye, sz in specs:
        svg = (
            f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 240 240" width="{sz}" height="{sz}">\n'
            f'  <g shape-rendering="geometricPrecision">\n{render_mark(m, mode, eye)}\n  </g>\n</svg>\n'
        )
        (BRAND / fname).write_text(svg, encoding="utf-8")


def export_app_icon(m):
    svg = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" width="512" height="512">
  <defs>
    <linearGradient id="sqStroke" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#FFFFFF" stop-opacity="0.28"/>
      <stop offset="100%" stop-color="#FFFFFF" stop-opacity="0.06"/>
    </linearGradient>
    <linearGradient id="sqFill" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#13161E"/>
      <stop offset="100%" stop-color="#0B0C10"/>
    </linearGradient>
  </defs>
  <rect x="24" y="24" width="464" height="464" rx="108" fill="url(#sqFill)" stroke="url(#sqStroke)" stroke-width="4"/>
  <g transform="translate(68, 58) scale(1.56)" shape-rendering="geometricPrecision">
{render_mark(m, "3tone_dark", True)}
  </g>
</svg>
'''
    p = BRAND / "malphas-app-icon.svg"
    p.write_text(svg, encoding="utf-8")
    subprocess.run(["rsvg-convert", "-w", "512", "-h", "512", str(p), "-o", str(BRAND / "malphas-app-icon.png")], check=True)


def export_seal(m, fname_stem, dark=True, color_accents=True):
    disc_bg = OBSIDIAN if dark else PURE_WHITE
    fg = PURE_WHITE if dark else OBSIDIAN
    bot_col = STEEL_MID if dark else "#334155"
    tick_col = "#94A3B8" if dark else "#475569"
    em = EMERALD if color_accents else fg
    am = AMBER if color_accents else fg
    mark_mode = "3tone_dark" if (dark and color_accents) else ("mono_light" if dark else "mono_dark")
    cx, cy = 256.0, 256.0
    r_disc, r_outer, r_outer2, r_inner = 238.0, 224.0, 215.0, 162.0
    r_mid = (r_outer2 + r_inner) * 0.5
    grid = []
    for k in range(-7, 8):
        off = k * 26.0
        grid.append(f'<line x1="{cx+off:.1f}" y1="{cy-165:.1f}" x2="{cx+off:.1f}" y2="{cy+165:.1f}"/>')
        grid.append(f'<line x1="{cx-175:.1f}" y1="{cy+off-101:.1f}" x2="{cx+175:.1f}" y2="{cy+off+101:.1f}"/>')
        grid.append(f'<line x1="{cx-175:.1f}" y1="{cy+off+101:.1f}" x2="{cx+175:.1f}" y2="{cy+off-101:.1f}"/>')
    ticks = []
    for i in range(12):
        ang = math.radians(i * 30.0)
        r0 = 148.0 if (i % 3 == 0) else 152.0
        ticks.append(
            f'<line x1="{cx+r0*math.cos(ang):.2f}" y1="{cy+r0*math.sin(ang):.2f}" '
            f'x2="{cx+161.0*math.cos(ang):.2f}" y2="{cy+161.0*math.sin(ang):.2f}" '
            f'stroke="{tick_col}" stroke-width="{1.8 if i%3==0 else 1.1}" opacity="0.65"/>'
        )
    top_t = circular_text("MALPHAS ENGINE", cx, cy, r_mid, 8.8, True, SANS_FONT, 21, 600, fg)
    bot_t = circular_text("VULKAN 1.3 · MOJO · C11", cx, cy, r_mid, 6.0, False, MONO_FONT, 16.5, 600, bot_col)
    lx, rx = cx - r_mid, cx + r_mid
    svg = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512" width="512" height="512">
  <defs><clipPath id="innerClip"><circle cx="256" cy="256" r="158"/></clipPath></defs>
  <circle cx="256" cy="256" r="{r_disc:.1f}" fill="{disc_bg}"/>
  <circle cx="256" cy="256" r="{r_outer:.1f}" fill="none" stroke="{fg}" stroke-width="2.4" opacity="0.92"/>
  <circle cx="256" cy="256" r="{r_outer2:.1f}" fill="none" stroke="{tick_col}" stroke-width="0.9" opacity="0.38"/>
  <circle cx="256" cy="256" r="{r_inner:.1f}" fill="none" stroke="{fg}" stroke-width="1.5" opacity="0.80"/>
  <g>{"".join(ticks)}</g>
  <g clip-path="url(#innerClip)" stroke="{STEEL}" stroke-width="0.8" opacity="0.09">{"".join(grid)}</g>
  <polygon points="{lx-6:.1f},256 {lx:.1f},250 {lx+6:.1f},256 {lx:.1f},262" fill="{em}"/>
  <polygon points="{rx-6:.1f},256 {rx:.1f},250 {rx+6:.1f},256 {rx:.1f},262" fill="{am}"/>
  {top_t}
  {bot_t}
  <g transform="translate(150, 136) scale(0.88)" shape-rendering="geometricPrecision">
{render_mark(m, mark_mode, True)}
  </g>
</svg>
'''
    p = BRAND / f"{fname_stem}.svg"
    p.write_text(svg, encoding="utf-8")
    subprocess.run(["rsvg-convert", "-w", "512", "-h", "512", str(p), "-o", str(BRAND / f"{fname_stem}.png")], check=True)


def export_github_header(m, dark=True):
    bg = OBSIDIAN if dark else PURE_WHITE
    fg = PURE_WHITE if dark else OBSIDIAN
    sub = "#94A3B8" if dark else STEEL
    border = "#FFFFFF" if dark else "#0B0C10"
    mark_mode = "3tone_dark" if dark else "3tone_light"
    seal_href = "malphas-seal-obsidian.png" if dark else "malphas-seal-light.png"
    grid = []
    for x in range(0, 1320, 44):
        grid.append(f'<line x1="{x}" y1="0" x2="{x}" y2="320"/>')
    for k in range(-10, 26):
        x0 = k * 88
        grid.append(f'<line x1="{x0}" y1="0" x2="{x0+554}" y2="320"/>')
        grid.append(f'<line x1="{x0}" y1="320" x2="{x0+554}" y2="0"/>')
    svg = f'''<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1280 300" width="1280" height="300">
  <defs>
    <radialGradient id="fadeMaskGrad" cx="50%" cy="50%" r="55%">
      <stop offset="0%" stop-color="#FFFFFF" stop-opacity="1"/>
      <stop offset="100%" stop-color="#FFFFFF" stop-opacity="0"/>
    </radialGradient>
    <mask id="gridMask"><rect width="1280" height="300" fill="url(#fadeMaskGrad)"/></mask>
  </defs>
  <rect x="1" y="1" width="1278" height="298" rx="16" fill="{bg}" stroke="{border}" stroke-opacity="0.10" stroke-width="1.5"/>
  <g mask="url(#gridMask)" stroke="{STEEL}" stroke-width="0.7" opacity="{0.10 if dark else 0.08}">
    {"".join(grid)}
  </g>
  <!-- Left Hero Raven-Architect M -->
  <g transform="translate(88, 60) scale(0.74)" shape-rendering="geometricPrecision">
{render_mark(m, mark_mode, True)}
  </g>
  <!-- Center-Left Wordmark -->
  <text x="304" y="148" fill="{fg}" font-family="{SANS_FONT}" font-size="64" font-weight="600" letter-spacing="13">MALPHAS</text>
  <text x="308" y="188" fill="{sub}" font-family="{MONO_FONT}" font-size="16" font-weight="500" letter-spacing="3.6">DATA-ORIENTED · FREESTANDING · VULKAN 1.3</text>
  <line x1="308" y1="210" x2="418" y2="210" stroke="{EMERALD}" stroke-width="2.5"/>
  <line x1="430" y1="210" x2="478" y2="210" stroke="{AMBER}" stroke-width="2.5"/>
  <!-- Right Official Seal -->
  <image href="{seal_href}" x="1026" y="40" width="220" height="220" opacity="0.92"/>
</svg>
'''
    stem = "malphas-github-header-dark" if dark else "malphas-github-header-light"
    p = BRAND / f"{stem}.svg"
    p.write_text(svg, encoding="utf-8")
    subprocess.run(["rsvg-convert", "-w", "1280", "-h", "300", str(p), "-o", str(BRAND / f"{stem}.png")], check=True)


if __name__ == "__main__":
    m = mark_polys()
    export_marks(m)
    export_app_icon(m)
    export_seal(m, "malphas-seal-obsidian", dark=True, color_accents=True)
    export_seal(m, "malphas-seal-light", dark=False, color_accents=False)
    export_github_header(m, dark=True)
    export_github_header(m, dark=False)
    print(f"Exported Malphas brand kit to {BRAND}")
