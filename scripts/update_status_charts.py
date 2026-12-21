#!/usr/bin/env python3
"""Generate deterministic SVG radar charts and sync README maturity sections.

Pure Python 3.11+ stdlib implementation (zero third-party dependencies).
Reads `docs/maturity.json`, renders `docs/assets/radar_engine.svg` and
`docs/assets/radar_workbench.svg`, and syncs the auto-generated blocks in
`README.md`:
  <!-- AUTO:RADAR_CHARTS:START --> ... <!-- AUTO:RADAR_CHARTS:END -->
  <!-- AUTO:MATURITY_TABLE:START --> ... <!-- AUTO:MATURITY_TABLE:END -->
"""

from __future__ import annotations

import argparse
import html
import json
import math
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
MATURITY_REL = Path("docs/maturity.json")
README_REL = Path("README.md")

RADAR_START = "<!-- AUTO:RADAR_CHARTS:START -->"
RADAR_END = "<!-- AUTO:RADAR_CHARTS:END -->"
TABLE_START = "<!-- AUTO:MATURITY_TABLE:START -->"
TABLE_END = "<!-- AUTO:MATURITY_TABLE:END -->"

CARD_WIDTH = 560
CARD_HEIGHT = 484
CENTER_X = 280.0
CENTER_Y = 272.0
RADIUS = 114.0
RING_LEVELS: tuple[int, ...] = (25, 50, 75, 100)


def load_maturity(root: Path) -> dict[str, Any]:
    path = root / MATURITY_REL
    data = json.loads(path.read_text(encoding="utf-8"))
    charts = data.get("charts")
    if not isinstance(charts, list) or not charts:
        raise ValueError(f"{path}: 'charts' must be a non-empty list")
    for chart in charts:
        axes = chart.get("axes")
        if not isinstance(axes, list) or len(axes) < 3:
            raise ValueError(f"{path}: chart '{chart.get('id')}' must have at least 3 axes")
        for axis in axes:
            score = axis.get("score")
            if not isinstance(score, int) or not (0 <= score <= 100):
                raise ValueError(
                    f"{path}: axis '{axis.get('label')}' score must be an int in [0, 100]"
                )
    return data


def overall_score(axes: list[dict[str, Any]]) -> int:
    return round(sum(int(axis["score"]) for axis in axes) / len(axes))


def _polar_point(cx: float, cy: float, radius: float, index: int, total: int) -> tuple[float, float]:
    angle = -math.pi / 2.0 + (2.0 * math.pi * index / total)
    return cx + radius * math.cos(angle), cy + radius * math.sin(angle)


def _format_points(points: list[tuple[float, float]]) -> str:
    return " ".join(f"{x:.1f},{y:.1f}" for x, y in points)


def _escape(text: str) -> str:
    return html.escape(text, quote=True)


def _score_badge(
    cx: float,
    top_y: float,
    score: int,
    accent: str,
    accent_secondary: str,
    align: str,
) -> list[str]:
    badge_w = 44.0
    badge_h = 18.0
    if align == "middle":
        rect_x = cx - badge_w / 2.0
    elif align == "start":
        rect_x = cx
    else:
        rect_x = cx - badge_w
    text_x = rect_x + badge_w / 2.0
    text_y = top_y + 12.6
    return [
        f'    <rect x="{rect_x:.1f}" y="{top_y:.1f}" width="{badge_w:.1f}" height="{badge_h:.1f}" '
        f'rx="9" fill="{accent}" fill-opacity="0.14" stroke="{accent}" stroke-opacity="0.52" stroke-width="1"/>',
        f'    <text x="{text_x:.1f}" y="{text_y:.1f}" text-anchor="middle" '
        f'font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" '
        f'font-size="10.5" font-weight="700" fill="{accent_secondary}">{score}%</text>',
    ]


def render_radar_svg(chart: dict[str, Any], release: str) -> str:
    chart_id = str(chart["id"])
    title = str(chart["title"])
    subtitle = str(chart["subtitle"])
    accent = str(chart["accent"])
    accent_secondary = str(chart.get("accent_secondary", accent))
    axes: list[dict[str, Any]] = list(chart["axes"])
    n = len(axes)
    avg = overall_score(axes)

    grad_id = f"poly-fill-{chart_id}"
    card_grad_id = f"card-bg-{chart_id}"
    top_bar_grad_id = f"top-bar-{chart_id}"
    glow_id = f"radar-glow-{chart_id}"
    gauge_grad_id = f"gauge-arc-{chart_id}"
    card_clip_id = f"card-clip-{chart_id}"

    eyebrow = f"MALPHAS {chart_id.upper()} · TELEMETRY"

    gauge_cx = 504.0
    gauge_cy = 44.0
    gauge_r = 27.0
    gauge_circ = 2.0 * math.pi * gauge_r
    gauge_arc = gauge_circ * (avg / 100.0)

    lines: list[str] = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {CARD_WIDTH} {CARD_HEIGHT}" '
        f'width="{CARD_WIDTH}" height="{CARD_HEIGHT}" role="img" '
        f'aria-label="{_escape(title)} radar chart ({avg}% overall)">',
        f"  <title>{_escape(title)} — {avg}% overall</title>",
        "  <defs>",
        f'    <clipPath id="{card_clip_id}">',
        f'      <rect x="0.5" y="0.5" width="{CARD_WIDTH - 1}" height="{CARD_HEIGHT - 1}" rx="14"/>',
        "    </clipPath>",
        f'    <linearGradient id="{card_grad_id}" x1="0%" y1="0%" x2="100%" y2="100%">',
        '      <stop offset="0%" stop-color="#0b0e13"/>',
        '      <stop offset="100%" stop-color="#11161f"/>',
        "    </linearGradient>",
        f'    <linearGradient id="{top_bar_grad_id}" x1="0%" y1="0%" x2="100%" y2="0%">',
        f'      <stop offset="0%" stop-color="{accent}" stop-opacity="0.95"/>',
        f'      <stop offset="55%" stop-color="{accent_secondary}" stop-opacity="0.85"/>',
        f'      <stop offset="100%" stop-color="{accent}" stop-opacity="0.22"/>',
        "    </linearGradient>",
        f'    <radialGradient id="{glow_id}" cx="50%" cy="50%" r="50%">',
        f'      <stop offset="0%" stop-color="{accent}" stop-opacity="0.16"/>',
        f'      <stop offset="55%" stop-color="{accent}" stop-opacity="0.05"/>',
        f'      <stop offset="100%" stop-color="{accent}" stop-opacity="0"/>',
        "    </radialGradient>",
        f'    <linearGradient id="{grad_id}" x1="0%" y1="0%" x2="100%" y2="100%">',
        f'      <stop offset="0%" stop-color="{accent}" stop-opacity="0.34"/>',
        f'      <stop offset="100%" stop-color="{accent_secondary}" stop-opacity="0.12"/>',
        "    </linearGradient>",
        f'    <linearGradient id="{gauge_grad_id}" x1="0%" y1="0%" x2="100%" y2="100%">',
        f'      <stop offset="0%" stop-color="{accent_secondary}"/>',
        f'      <stop offset="100%" stop-color="{accent}"/>',
        "    </linearGradient>",
        "  </defs>",
        "",
        "  <!-- Obsidian telemetry card frame (readable on both GitHub Light and Dark) -->",
        f'  <rect x="0.5" y="0.5" width="{CARD_WIDTH - 1}" height="{CARD_HEIGHT - 1}" '
        f'rx="14" fill="url(#{card_grad_id})" stroke="#272e3a" stroke-width="1"/>',
        f'  <g clip-path="url(#{card_clip_id})">',
        f'    <rect x="0" y="0" width="{CARD_WIDTH}" height="2.5" fill="url(#{top_bar_grad_id})"/>',
        f'    <circle cx="{CENTER_X:.1f}" cy="{CENTER_Y:.1f}" r="{RADIUS + 46.0:.1f}" fill="url(#{glow_id})"/>',
        "  </g>",
        "",
        "  <!-- Corner reticle ticks -->",
        '  <g id="corner-reticles" fill="none" stroke="#272e3a" stroke-width="1.1" stroke-linecap="square">',
        '    <path d="M 16 102 L 16 94 L 24 94"/>',
        '    <path d="M 536 94 L 544 94 L 544 102"/>',
        '    <path d="M 16 428 L 16 436 L 24 436"/>',
        '    <path d="M 536 436 L 544 436 L 544 428"/>',
        "  </g>",
        "",
        "  <!-- Header -->",
        '  <g id="card-header">',
        f'    <polygon points="27.5,17.2 31.0,20.7 27.5,24.2 24.0,20.7" fill="{accent}"/>',
        f'    <text x="37" y="24" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" '
        f'font-size="9.5" font-weight="600" letter-spacing="1.2" fill="{accent_secondary}">{_escape(eyebrow)}</text>',
        f'    <text x="24" y="48" font-family="-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, Arial, sans-serif" '
        f'font-size="19" font-weight="700" fill="#f0f6fc">{_escape(title)}</text>',
        f'    <text x="24" y="67" font-family="-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, Arial, sans-serif" '
        f'font-size="11.5" fill="#8b949e">{_escape(subtitle)}</text>',
        "    <!-- Circular radial progress gauge -->",
        f'    <circle cx="{gauge_cx:.1f}" cy="{gauge_cy:.1f}" r="{gauge_r:.1f}" '
        f'fill="#0d1118" stroke="#1f2630" stroke-width="4.2"/>',
        f'    <circle cx="{gauge_cx:.1f}" cy="{gauge_cy:.1f}" r="{gauge_r:.1f}" fill="none" '
        f'stroke="{accent}" stroke-width="7.2" stroke-opacity="0.16" stroke-linecap="round" '
        f'stroke-dasharray="{gauge_arc:.2f} {gauge_circ:.2f}" '
        f'transform="rotate(-90 {gauge_cx:.1f} {gauge_cy:.1f})"/>',
        f'    <circle cx="{gauge_cx:.1f}" cy="{gauge_cy:.1f}" r="{gauge_r:.1f}" fill="none" '
        f'stroke="url(#{gauge_grad_id})" stroke-width="4.2" stroke-linecap="round" '
        f'stroke-dasharray="{gauge_arc:.2f} {gauge_circ:.2f}" '
        f'transform="rotate(-90 {gauge_cx:.1f} {gauge_cy:.1f})"/>',
        f'    <text x="{gauge_cx:.1f}" y="{gauge_cy + 1.5:.1f}" text-anchor="middle" '
        f'font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" '
        f'font-size="13.5" font-weight="700" fill="#f0f6fc">{avg}%</text>',
        f'    <text x="{gauge_cx:.1f}" y="{gauge_cy + 12.0:.1f}" text-anchor="middle" '
        'font-family="-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, Arial, sans-serif" '
        'font-size="6.8" font-weight="600" letter-spacing="0.8" fill="#8b949e">OVERALL</text>',
        '    <line x1="20" y1="82" x2="540" y2="82" stroke="#1e242e" stroke-width="1"/>',
        "  </g>",
        "",
        "  <!-- Concentric percentage rings -->",
        '  <g id="grid-rings">',
    ]

    for pct in reversed(RING_LEVELS):
        r = RADIUS * (pct / 100.0)
        pts = [_polar_point(CENTER_X, CENTER_Y, r, i, n) for i in range(n)]
        if pct == 100:
            lines.append(
                f'    <polygon points="{_format_points(pts)}" fill="#0e131b" '
                f'fill-opacity="0.58" stroke="#364152" stroke-width="1.25"/>'
            )
        else:
            lines.append(
                f'    <polygon points="{_format_points(pts)}" fill="none" '
                f'stroke="#232b38" stroke-width="1" stroke-dasharray="3 3"/>'
            )
    lines.append("  </g>")
    lines.append("")

    lines.append("  <!-- Radial axes and outer-vertex micro-ticks -->")
    lines.append('  <g id="grid-axes">')
    for i in range(n):
        vx, vy = _polar_point(CENTER_X, CENTER_Y, RADIUS, i, n)
        tx, ty = _polar_point(CENTER_X, CENTER_Y, RADIUS + 6.5, i, n)
        lines.append(
            f'    <line x1="{CENTER_X:.1f}" y1="{CENTER_Y:.1f}" x2="{vx:.1f}" y2="{vy:.1f}" '
            'stroke="#242c38" stroke-width="1"/>'
        )
        lines.append(
            f'    <line x1="{vx:.1f}" y1="{vy:.1f}" x2="{tx:.1f}" y2="{ty:.1f}" '
            'stroke="#475569" stroke-width="1.2" stroke-linecap="round"/>'
        )
    lines.append("  </g>")
    lines.append("")

    data_pts = [
        _polar_point(CENTER_X, CENTER_Y, RADIUS * (int(axis["score"]) / 100.0), i, n)
        for i, axis in enumerate(axes)
    ]
    pts_str = _format_points(data_pts)

    lines.extend(
        [
            "  <!-- Data polygon with layered soft glow -->",
            '  <g id="data-polygon">',
            f'    <polygon points="{pts_str}" fill="none" stroke="{accent}" '
            f'stroke-width="7.0" stroke-opacity="0.20" stroke-linejoin="round"/>',
            f'    <polygon points="{pts_str}" fill="url(#{grad_id})" stroke="{accent}" '
            f'stroke-width="2.3" stroke-linejoin="round"/>',
            "  </g>",
            "",
            "  <!-- Scale tick labels along 30-deg upper-right bisector (clear of vertices and strokes) -->",
            '  <g id="grid-ticks" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" '
            'font-size="8.5" fill="#94a3b8">',
        ]
    )
    bisector_angle = -math.pi / 2.0 + math.pi / n  # -60 deg (30 deg clockwise from north)
    apothem_scale = math.cos(math.pi / n)
    for pct in RING_LEVELS:
        base_r = RADIUS * (pct / 100.0) * apothem_scale
        tick_r = base_r + 8.5 if pct == 100 else base_r - 2.5
        tx = CENTER_X + tick_r * math.cos(bisector_angle)
        ty = CENTER_Y + tick_r * math.sin(bisector_angle) + 3.0
        lines.append(
            f'    <text x="{tx:.1f}" y="{ty:.1f}" text-anchor="middle" '
            f'stroke="#0b0e13" stroke-opacity="0.72" stroke-width="2.6" paint-order="stroke">{pct}</text>'
        )
    lines.extend(
        [
            "  </g>",
            "",
            "  <!-- Vertex dots -->",
            '  <g id="data-vertices">',
        ]
    )
    for px, py in data_pts:
        lines.append(
            f'    <circle cx="{px:.1f}" cy="{py:.1f}" r="4.2" fill="#0b0e13" '
            f'stroke="{accent}" stroke-width="2.1"/>'
        )
        lines.append(
            f'    <circle cx="{px:.1f}" cy="{py:.1f}" r="1.7" fill="#f0f6fc"/>'
        )
    lines.append("  </g>")
    lines.append("")

    lines.append("  <!-- Axis labels and score badges -->")
    lines.append('  <g id="axis-labels">')
    for i, axis in enumerate(axes):
        angle = -math.pi / 2.0 + (2.0 * math.pi * i / n)
        cos_a = math.cos(angle)
        sin_a = math.sin(angle)
        vx, vy = _polar_point(CENTER_X, CENTER_Y, RADIUS, i, n)
        short_lines = [str(s) for s in axis.get("short_lines", [axis["label"]])]
        score = int(axis["score"])
        line_h = 15.0

        if abs(cos_a) < 0.25:
            align = "middle"
            lx = CENTER_X
            if sin_a < 0:
                badge_top = vy - 33.0
                first_line_y = badge_top - 7.0 - (len(short_lines) - 1) * line_h
            else:
                first_line_y = vy + 24.0
                badge_top = first_line_y + (len(short_lines) - 1) * line_h + 7.0
        elif cos_a > 0:
            align = "start"
            lx = vx + 18.0
            total_block_h = len(short_lines) * line_h + 22.0
            first_line_y = vy - total_block_h / 2.0 + 11.0
            badge_top = first_line_y + (len(short_lines) - 1) * line_h + 7.0
        else:
            align = "end"
            lx = vx - 18.0
            total_block_h = len(short_lines) * line_h + 22.0
            first_line_y = vy - total_block_h / 2.0 + 11.0
            badge_top = first_line_y + (len(short_lines) - 1) * line_h + 7.0

        for line_idx, text in enumerate(short_lines):
            ly = first_line_y + line_idx * line_h
            lines.append(
                f'    <text x="{lx:.1f}" y="{ly:.1f}" text-anchor="{align}" '
                f'font-family="-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, Arial, sans-serif" '
                f'font-size="12" font-weight="600" fill="#f0f6fc">{_escape(text)}</text>'
            )
        lines.extend(_score_badge(lx, badge_top, score, accent, accent_secondary, align))
    lines.append("  </g>")
    lines.append("")

    lines.extend(
        [
            "  <!-- Footer -->",
            '  <g id="card-footer">',
            '    <line x1="20" y1="448" x2="540" y2="448" stroke="#1e242e" stroke-width="1"/>',
            '    <text x="24" y="469" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" '
            f'font-size="9.5" fill="#8b949e">v{_escape(release)} · Evidence-backed · docs/maturity.json</text>',
            f'    <rect x="446" y="456" width="90" height="19" rx="9.5" fill="{accent}" '
            f'fill-opacity="0.11" stroke="{accent}" stroke-opacity="0.42" stroke-width="1"/>',
            f'    <circle cx="458.0" cy="465.5" r="2.4" fill="{accent_secondary}"/>',
            '    <text x="466.0" y="468.5" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" '
            f'font-size="8.2" font-weight="700" letter-spacing="0.5" fill="{accent_secondary}">CI-VERIFIED</text>',
            "  </g>",
            "</svg>",
            "",
        ]
    )
    return "\n".join(lines)


def render_readme_charts_block(data: dict[str, Any]) -> str:
    charts = data["charts"]
    imgs = []
    for chart in charts:
        avg = overall_score(chart["axes"])
        src = chart["output_svg"]
        alt = f'{chart["title"]} radar chart ({avg}% overall)'
        imgs.append(f'  <img src="{src}" alt="{alt}" width="49%" />')
    lines = [
        '<p align="center">',
        *imgs,
        "</p>",
    ]
    return "\n".join(lines)


def render_readme_table_block(data: dict[str, Any]) -> str:
    rows: list[str] = [
        "| Track | Axis | Score | Verified Capabilities | Next Milestone |",
        "| --- | --- | ---: | --- | --- |",
    ]
    for chart in data["charts"]:
        track = chart["title"].replace(" Maturity", "")
        avg = overall_score(chart["axes"])
        for idx, axis in enumerate(chart["axes"]):
            track_cell = f"**{track}** ({avg}%)" if idx == 0 else ""
            rows.append(
                f"| {track_cell} | **{axis['label']}** | **{axis['score']}%** "
                f"| {axis['evidence']} | {axis['next']} |"
            )
    return "\n".join(rows)


def replace_auto_block(text: str, start_marker: str, end_marker: str, body: str) -> str:
    start_idx = text.find(start_marker)
    if start_idx == -1:
        raise ValueError(f"Missing marker: {start_marker}")
    end_idx = text.find(end_marker, start_idx + len(start_marker))
    if end_idx == -1:
        raise ValueError(f"Missing marker: {end_marker}")
    before = text[: start_idx + len(start_marker)]
    after = text[end_idx:]
    return f"{before}\n{body}\n{after}"


def compute_expected_readme(readme_text: str, data: dict[str, Any]) -> str:
    updated = replace_auto_block(
        readme_text, RADAR_START, RADAR_END, render_readme_charts_block(data)
    )
    updated = replace_auto_block(
        updated, TABLE_START, TABLE_END, render_readme_table_block(data)
    )
    return updated


def sync_or_check(root: Path, check: bool, update_readme: bool) -> int:
    data = load_maturity(root)
    release = str(data.get("release", "0.1.0"))
    drifts: list[str] = []

    for chart in data["charts"]:
        svg_path = root / chart["output_svg"]
        expected_svg = render_radar_svg(chart, release)
        if check:
            if not svg_path.is_file():
                drifts.append(f"Missing SVG: {chart['output_svg']}")
            else:
                actual_svg = svg_path.read_text(encoding="utf-8")
                if actual_svg != expected_svg:
                    drifts.append(f"Out-of-date SVG: {chart['output_svg']}")
        else:
            svg_path.parent.mkdir(parents=True, exist_ok=True)
            svg_path.write_text(expected_svg, encoding="utf-8")
            print(f"Wrote {chart['output_svg']} ({overall_score(chart['axes'])}% overall)")

    if update_readme or check:
        readme_path = root / README_REL
        if not readme_path.is_file():
            drifts.append(f"Missing {README_REL.as_posix()}")
        else:
            current_readme = readme_path.read_text(encoding="utf-8")
            try:
                expected_readme = compute_expected_readme(current_readme, data)
            except ValueError as exc:
                if check:
                    drifts.append(f"{README_REL.as_posix()}: {exc}")
                else:
                    raise
            else:
                if check:
                    if current_readme != expected_readme:
                        drifts.append(f"Out-of-date auto blocks in {README_REL.as_posix()}")
                elif current_readme != expected_readme:
                    readme_path.write_text(expected_readme, encoding="utf-8")
                    print(f"Updated auto blocks in {README_REL.as_posix()}")
                else:
                    print(f"{README_REL.as_posix()} already up to date")

    if check:
        if drifts:
            for item in drifts:
                print(f"DRIFT: {item}", file=sys.stderr)
            print(
                "Run `python3 scripts/update_status_charts.py` to refresh SVGs and README.",
                file=sys.stderr,
            )
            return 1
        print(
            f"PASS STATUS CHARTS | {len(data['charts'])} SVGs and {README_REL.as_posix()} "
            f"match {MATURITY_REL.as_posix()} with zero drift."
        )
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Generate deterministic Engine & Workbench maturity SVG radar charts and sync README.md."
    )
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root directory")
    parser.add_argument(
        "--check",
        action="store_true",
        help="Verify SVGs and README auto blocks match docs/maturity.json with zero drift",
    )
    parser.add_argument(
        "--update-readme",
        action="store_true",
        help="Update README.md auto-generated radar and maturity table blocks (enabled by default)",
    )
    parser.add_argument(
        "--svg-only",
        action="store_true",
        help="Only write SVG charts without modifying README.md",
    )
    args = parser.parse_args(argv)

    if args.check and args.svg_only:
        parser.error("--check cannot be combined with --svg-only")

    update_readme = not args.svg_only or args.update_readme
    try:
        return sync_or_check(args.root.resolve(), check=args.check, update_readme=update_readme)
    except (OSError, ValueError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
