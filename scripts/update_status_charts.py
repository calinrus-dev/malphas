#!/usr/bin/env python3
"""Generate evidence-certified SVG radar charts and sync README maturity sections.

Pure Python 3.11+ stdlib implementation (zero third-party dependencies).
Reads `docs/maturity.json` (schema v2 weighted criteria backed by live repo
probes: file_exists, symbol_regex, ci_gate, pixi_task, bench_file), verifies
every probe against the checkout, computes axis scores strictly from verified
weights, renders `docs/assets/radar_engine.svg` and
`docs/assets/radar_workbench.svg`, and syncs README.md auto blocks:
  <!-- AUTO:RADAR_CHARTS:START --> ... <!-- AUTO:RADAR_CHARTS:END -->
  <!-- AUTO:MATURITY_TABLE:START --> ... <!-- AUTO:MATURITY_TABLE:END -->
"""

from __future__ import annotations

import argparse
import html
import json
import math
import re
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
MATURITY_REL = Path("docs/maturity.json")
README_REL = Path("README.md")
CI_REL = Path(".github/workflows/ci.yml")
PIXI_REL = Path("pixi.toml")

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
VALID_STATUSES = {"verified", "partial", "planned"}
VALID_CHECKS = {"file_exists", "symbol_regex", "test_file", "ci_gate", "pixi_task", "bench_file"}
EXEC_CHECKS = {"test_file", "ci_gate", "pixi_task"}


def _validate_axis(path: Path, chart_id: str, axis: dict[str, Any], schema: int) -> None:
    label = str(axis.get("label", "<unnamed>"))
    if schema == 1:
        score = axis.get("score")
        if not isinstance(score, int) or not (0 <= score <= 100):
            raise ValueError(f"{path}: axis '{label}' score must be an int in [0, 100]")
        return

    criteria = axis.get("criteria")
    if not isinstance(criteria, list) or not criteria:
        raise ValueError(f"{path}: chart '{chart_id}' axis '{label}' must define non-empty 'criteria'")

    weight_sum = 0
    seen_ids: set[str] = set()
    for crit in criteria:
        cid = str(crit.get("id", "")).strip()
        if not cid or cid in seen_ids:
            raise ValueError(f"{path}: axis '{label}' has missing or duplicate criterion id '{cid}'")
        seen_ids.add(cid)

        weight = crit.get("weight")
        if not isinstance(weight, int) or weight <= 0:
            raise ValueError(f"{path}: criterion '{label}.{cid}' weight must be a positive int")
        weight_sum += weight

        status = crit.get("status")
        if status not in VALID_STATUSES:
            raise ValueError(f"{path}: criterion '{label}.{cid}' invalid status '{status}'")

        if status == "partial":
            earned = crit.get("earned")
            if not isinstance(earned, int) or not (1 <= earned < weight):
                raise ValueError(f"{path}: partial criterion '{label}.{cid}' earned must be in [1, {weight - 1}]")
        elif "earned" in crit:
            raise ValueError(f"{path}: non-partial criterion '{label}.{cid}' must not set 'earned'")

        checks = crit.get("checks")
        if not isinstance(checks, dict):
            raise ValueError(f"{path}: criterion '{label}.{cid}' 'checks' must be a dict")
        unknown = set(checks.keys()) - VALID_CHECKS
        if unknown:
            raise ValueError(f"{path}: criterion '{label}.{cid}' unknown check kinds: {sorted(unknown)}")
        non_empty = sum(1 for val in checks.values() if isinstance(val, list) and len(val) > 0)
        if status in {"verified", "partial"} and non_empty == 0:
            raise ValueError(f"{path}: criterion '{label}.{cid}' ({status}) requires at least one repo check")
        if status == "verified":
            has_exec = any(isinstance(checks.get(k), list) and len(checks[k]) > 0 for k in EXEC_CHECKS)
            if not has_exec:
                raise ValueError(
                    f"{path}: verified criterion '{label}.{cid}' requires at least one executable anchor "
                    "(test_file, ci_gate, or pixi_task)"
                )

    if weight_sum != 100:
        raise ValueError(f"{path}: axis '{label}' criteria weights sum to {weight_sum}, expected 100")


def _criterion_earned(crit: dict[str, Any]) -> int:
    status = crit["status"]
    if status == "verified":
        return int(crit["weight"])
    if status == "partial":
        return int(crit["earned"])
    return 0


def axis_stats(axis: dict[str, Any], schema: int) -> tuple[int, int, int]:
    """Return (score, verified_count, total_count)."""
    if schema == 1:
        return int(axis["score"]), 1, 1
    criteria: list[dict[str, Any]] = list(axis["criteria"])
    score = sum(_criterion_earned(c) for c in criteria)
    verified = sum(1 for c in criteria if c["status"] == "verified")
    return score, verified, len(criteria)


def load_maturity(root: Path) -> dict[str, Any]:
    path = root / MATURITY_REL
    data = json.loads(path.read_text(encoding="utf-8"))
    schema = int(data.get("schema", 1))
    if schema not in {1, 2}:
        raise ValueError(f"{path}: unsupported schema '{schema}'")
    charts = data.get("charts")
    if not isinstance(charts, list) or not charts:
        raise ValueError(f"{path}: 'charts' must be a non-empty list")
    for chart in charts:
        axes = chart.get("axes")
        if not isinstance(axes, list) or len(axes) < 3:
            raise ValueError(f"{path}: chart '{chart.get('id')}' must have at least 3 axes")
        for axis in axes:
            _validate_axis(path, str(chart.get("id", "")), axis, schema)
    return data


def _extract_pixi_tasks(pixi_path: Path) -> set[str]:
    if not pixi_path.is_file():
        return set()
    tasks: set[str] = set()
    in_tasks = False
    for line in pixi_path.read_text(encoding="utf-8").splitlines():
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            in_tasks = stripped == "[tasks]"
            continue
        if in_tasks and stripped and not stripped.startswith("#") and "=" in stripped:
            name = stripped.split("=", 1)[0].strip()
            if name:
                tasks.add(name)
    return tasks


def _empty_tiers() -> dict[str, int]:
    return {
        "criteria_verified": 0,
        "criteria_total": 0,
        "exec_anchors": 0,
        "symbol_checks": 0,
        "bench_reports": 0,
        "struct_files": 0,
    }


def verify_criteria_probes(root: Path, data: dict[str, Any]) -> tuple[dict[str, dict[str, int]], list[str]]:
    """Run every declared repo probe in schema v2 and return per-chart tiered counts."""
    schema = int(data.get("schema", 1))
    tiers: dict[str, dict[str, int]] = {}
    if schema == 1:
        return tiers, []

    ci_text = (root / CI_REL).read_text(encoding="utf-8") if (root / CI_REL).is_file() else ""
    pixi_tasks = _extract_pixi_tasks(root / PIXI_REL)
    file_cache: dict[str, str] = {}
    failures: list[str] = []

    for chart in data["charts"]:
        chart_id = str(chart["id"])
        ct = _empty_tiers()
        tiers[chart_id] = ct
        for axis in chart["axes"]:
            axis_label = str(axis["label"])
            for crit in axis["criteria"]:
                ct["criteria_total"] += 1
                if crit["status"] == "verified":
                    ct["criteria_verified"] += 1
                tag = f"{chart_id}/{axis_label}/{crit['id']}"
                checks = crit.get("checks", {})
                for rel in checks.get("file_exists", []):
                    if (root / str(rel)).is_file():
                        ct["struct_files"] += 1
                    else:
                        failures.append(f"UNVERIFIED CRITERION [{tag}]: missing file '{rel}'")
                for rel in checks.get("bench_file", []):
                    if (root / str(rel)).is_file():
                        ct["bench_reports"] += 1
                    else:
                        failures.append(f"UNVERIFIED CRITERION [{tag}]: missing bench file '{rel}'")
                for rel in checks.get("test_file", []):
                    rel_s = str(rel).replace("\\", "/")
                    valid_loc = rel_s.startswith("tests/") or (rel_s.startswith("scripts/test_") and rel_s.endswith(".py"))
                    if valid_loc and (root / rel_s).is_file():
                        ct["exec_anchors"] += 1
                    else:
                        failures.append(f"UNVERIFIED CRITERION [{tag}]: invalid or missing test_file '{rel}'")
                for item in checks.get("symbol_regex", []):
                    rel = str(item.get("path", ""))
                    pattern = str(item.get("pattern", ""))
                    target = root / rel
                    if not target.is_file():
                        failures.append(f"UNVERIFIED CRITERION [{tag}]: missing file '{rel}' for regex '{pattern}'")
                        continue
                    if rel not in file_cache:
                        file_cache[rel] = target.read_text(encoding="utf-8", errors="replace")
                    if re.search(pattern, file_cache[rel]):
                        ct["symbol_checks"] += 1
                    else:
                        failures.append(f"UNVERIFIED CRITERION [{tag}]: regex '{pattern}' not found in '{rel}'")
                for needle in checks.get("ci_gate", []):
                    if needle and str(needle) in ci_text:
                        ct["exec_anchors"] += 1
                    else:
                        failures.append(f"UNVERIFIED CRITERION [{tag}]: CI gate '{needle}' not found in {CI_REL.as_posix()}")
                for task in checks.get("pixi_task", []):
                    if str(task) in pixi_tasks:
                        ct["exec_anchors"] += 1
                    else:
                        failures.append(f"UNVERIFIED CRITERION [{tag}]: pixi task '{task}' not found in {PIXI_REL.as_posix()}")

    return tiers, failures


def overall_score(axes: list[dict[str, Any]], schema: int) -> int:
    return round(sum(axis_stats(axis, schema)[0] for axis in axes) / len(axes))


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
    verified_cnt: int,
    total_cnt: int,
    schema: int,
    accent: str,
    accent_secondary: str,
    align: str,
) -> list[str]:
    badge_w = 46.0 if schema == 2 else 44.0
    badge_h = 18.0
    if align == "middle":
        rect_x = cx - badge_w / 2.0
    elif align == "start":
        rect_x = cx
    else:
        rect_x = cx - badge_w
    text_x = rect_x + badge_w / 2.0
    text_y = top_y + 12.6
    out = [
        f'    <rect x="{rect_x:.1f}" y="{top_y:.1f}" width="{badge_w:.1f}" height="{badge_h:.1f}" '
        f'rx="9" fill="{accent}" fill-opacity="0.14" stroke="{accent}" stroke-opacity="0.52" stroke-width="1"/>',
        f'    <text x="{text_x:.1f}" y="{text_y:.1f}" text-anchor="middle" '
        f'font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" '
        f'font-size="10.5" font-weight="700" fill="{accent_secondary}">{score}%</text>',
    ]
    if schema == 2:
        sub_x = rect_x + badge_w + 5.0 if align == "start" else (rect_x - 5.0 if align == "end" else rect_x + badge_w + 5.0)
        sub_anchor = "start" if align in {"start", "middle"} else "end"
        out.append(
            f'    <text x="{sub_x:.1f}" y="{text_y - 0.5:.1f}" text-anchor="{sub_anchor}" '
            f'font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" '
            f'font-size="8.6" fill="#94a3b8">{verified_cnt}/{total_cnt}</text>'
        )
    return out


def render_radar_svg(
    chart: dict[str, Any],
    release: str,
    schema: int,
    chart_tiers: dict[str, int] | None = None,
) -> str:
    chart_id = str(chart["id"])
    title = str(chart["title"])
    subtitle = str(chart["subtitle"])
    accent = str(chart["accent"])
    accent_secondary = str(chart.get("accent_secondary", accent))
    axes: list[dict[str, Any]] = list(chart["axes"])
    n = len(axes)
    stats = [axis_stats(axis, schema) for axis in axes]
    avg = round(sum(s[0] for s in stats) / n)

    grad_id = f"poly-fill-{chart_id}"
    card_grad_id = f"card-bg-{chart_id}"
    top_bar_grad_id = f"top-bar-{chart_id}"
    glow_id = f"radar-glow-{chart_id}"
    gauge_grad_id = f"gauge-arc-{chart_id}"
    card_clip_id = f"card-clip-{chart_id}"

    eyebrow = f"MALPHAS {chart_id.upper()} · PROBE-CERTIFIED" if schema == 2 else f"MALPHAS {chart_id.upper()} · TELEMETRY"
    gauge_cx, gauge_cy, gauge_r = 504.0, 44.0, 27.0
    gauge_circ = 2.0 * math.pi * gauge_r
    gauge_arc = gauge_circ * (avg / 100.0)

    lines: list[str] = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {CARD_WIDTH} {CARD_HEIGHT}" '
        f'width="{CARD_WIDTH}" height="{CARD_HEIGHT}" role="img" '
        f'aria-label="{_escape(title)} radar chart ({avg}% overall)">',
        f"  <title>{_escape(title)} — {avg}% overall</title>",
        "  <defs>",
        f'    <clipPath id="{card_clip_id}"><rect x="0.5" y="0.5" width="{CARD_WIDTH - 1}" height="{CARD_HEIGHT - 1}" rx="14"/></clipPath>',
        f'    <linearGradient id="{card_grad_id}" x1="0%" y1="0%" x2="100%" y2="100%">',
        '      <stop offset="0%" stop-color="#0b0e13"/><stop offset="100%" stop-color="#11161f"/>',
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
        f'      <stop offset="0%" stop-color="{accent_secondary}"/><stop offset="100%" stop-color="{accent}"/>',
        "    </linearGradient>",
        "  </defs>",
        f'  <rect x="0.5" y="0.5" width="{CARD_WIDTH - 1}" height="{CARD_HEIGHT - 1}" rx="14" fill="url(#{card_grad_id})" stroke="#272e3a" stroke-width="1"/>',
        f'  <g clip-path="url(#{card_clip_id})">',
        f'    <rect x="0" y="0" width="{CARD_WIDTH}" height="2.5" fill="url(#{top_bar_grad_id})"/>',
        f'    <circle cx="{CENTER_X:.1f}" cy="{CENTER_Y:.1f}" r="{RADIUS + 46.0:.1f}" fill="url(#{glow_id})"/>',
        "  </g>",
        '  <g id="corner-reticles" fill="none" stroke="#272e3a" stroke-width="1.1" stroke-linecap="square">',
        '    <path d="M 16 102 L 16 94 L 24 94"/><path d="M 536 94 L 544 94 L 544 102"/>',
        '    <path d="M 16 428 L 16 436 L 24 436"/><path d="M 536 436 L 544 436 L 544 428"/>',
        "  </g>",
        '  <g id="card-header">',
        f'    <polygon points="27.5,17.2 31.0,20.7 27.5,24.2 24.0,20.7" fill="{accent}"/>',
        f'    <text x="37" y="24" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" font-size="9.5" font-weight="600" letter-spacing="1.2" fill="{accent_secondary}">{_escape(eyebrow)}</text>',
        f'    <text x="24" y="48" font-family="-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, Arial, sans-serif" font-size="19" font-weight="700" fill="#f0f6fc">{_escape(title)}</text>',
        f'    <text x="24" y="67" font-family="-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, Arial, sans-serif" font-size="11.5" fill="#8b949e">{_escape(subtitle)}</text>',
        f'    <circle cx="{gauge_cx:.1f}" cy="{gauge_cy:.1f}" r="{gauge_r:.1f}" fill="#0d1118" stroke="#1f2630" stroke-width="4.2"/>',
        f'    <circle cx="{gauge_cx:.1f}" cy="{gauge_cy:.1f}" r="{gauge_r:.1f}" fill="none" stroke="{accent}" stroke-width="7.2" stroke-opacity="0.16" stroke-linecap="round" stroke-dasharray="{gauge_arc:.2f} {gauge_circ:.2f}" transform="rotate(-90 {gauge_cx:.1f} {gauge_cy:.1f})"/>',
        f'    <circle cx="{gauge_cx:.1f}" cy="{gauge_cy:.1f}" r="{gauge_r:.1f}" fill="none" stroke="url(#{gauge_grad_id})" stroke-width="4.2" stroke-linecap="round" stroke-dasharray="{gauge_arc:.2f} {gauge_circ:.2f}" transform="rotate(-90 {gauge_cx:.1f} {gauge_cy:.1f})"/>',
        f'    <text x="{gauge_cx:.1f}" y="{gauge_cy + 1.5:.1f}" text-anchor="middle" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" font-size="13.5" font-weight="700" fill="#f0f6fc">{avg}%</text>',
        f'    <text x="{gauge_cx:.1f}" y="{gauge_cy + 12.0:.1f}" text-anchor="middle" font-family="-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, Arial, sans-serif" font-size="6.8" font-weight="600" letter-spacing="0.8" fill="#8b949e">WEIGHTED</text>',
        '    <line x1="20" y1="82" x2="540" y2="82" stroke="#1e242e" stroke-width="1"/>',
        "  </g>",
        '  <g id="grid-rings">',
    ]

    for pct in reversed(RING_LEVELS):
        pts = [_polar_point(CENTER_X, CENTER_Y, RADIUS * (pct / 100.0), i, n) for i in range(n)]
        if pct == 100:
            lines.append(f'    <polygon points="{_format_points(pts)}" fill="#0e131b" fill-opacity="0.58" stroke="#364152" stroke-width="1.25"/>')
        else:
            lines.append(f'    <polygon points="{_format_points(pts)}" fill="none" stroke="#232b38" stroke-width="1" stroke-dasharray="3 3"/>')
    lines.append("  </g>")

    lines.append('  <g id="grid-axes">')
    for i in range(n):
        vx, vy = _polar_point(CENTER_X, CENTER_Y, RADIUS, i, n)
        tx, ty = _polar_point(CENTER_X, CENTER_Y, RADIUS + 6.5, i, n)
        lines.append(f'    <line x1="{CENTER_X:.1f}" y1="{CENTER_Y:.1f}" x2="{vx:.1f}" y2="{vy:.1f}" stroke="#242c38" stroke-width="1"/>')
        lines.append(f'    <line x1="{vx:.1f}" y1="{vy:.1f}" x2="{tx:.1f}" y2="{ty:.1f}" stroke="#475569" stroke-width="1.2" stroke-linecap="round"/>')
    lines.append("  </g>")

    data_pts = [_polar_point(CENTER_X, CENTER_Y, RADIUS * (stats[i][0] / 100.0), i, n) for i in range(n)]
    pts_str = _format_points(data_pts)
    lines.extend([
        '  <g id="data-polygon">',
        f'    <polygon points="{pts_str}" fill="none" stroke="{accent}" stroke-width="7.0" stroke-opacity="0.20" stroke-linejoin="round"/>',
        f'    <polygon points="{pts_str}" fill="url(#{grad_id})" stroke="{accent}" stroke-width="2.3" stroke-linejoin="round"/>',
        "  </g>",
        '  <g id="grid-ticks" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" font-size="8.5" fill="#94a3b8">',
    ])

    bisector_angle = -math.pi / 2.0 + math.pi / n
    apothem_scale = math.cos(math.pi / n)
    for pct in RING_LEVELS:
        base_r = RADIUS * (pct / 100.0) * apothem_scale
        tick_r = base_r + 8.5 if pct == 100 else base_r - 2.5
        tx = CENTER_X + tick_r * math.cos(bisector_angle)
        ty = CENTER_Y + tick_r * math.sin(bisector_angle) + 3.0
        lines.append(f'    <text x="{tx:.1f}" y="{ty:.1f}" text-anchor="middle" stroke="#0b0e13" stroke-opacity="0.72" stroke-width="2.6" paint-order="stroke">{pct}</text>')
    lines.append("  </g>")

    lines.append('  <g id="data-vertices">')
    for px, py in data_pts:
        lines.append(f'    <circle cx="{px:.1f}" cy="{py:.1f}" r="4.2" fill="#0b0e13" stroke="{accent}" stroke-width="2.1"/>')
        lines.append(f'    <circle cx="{px:.1f}" cy="{py:.1f}" r="1.7" fill="#f0f6fc"/>')
    lines.append("  </g>")

    lines.append('  <g id="axis-labels">')
    for i, axis in enumerate(axes):
        angle = -math.pi / 2.0 + (2.0 * math.pi * i / n)
        cos_a, sin_a = math.cos(angle), math.sin(angle)
        vx, vy = _polar_point(CENTER_X, CENTER_Y, RADIUS, i, n)
        short_lines = [str(s) for s in axis.get("short_lines", [axis["label"]])]
        score, verified_cnt, total_cnt = stats[i]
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
            first_line_y = vy - (len(short_lines) * line_h + 22.0) / 2.0 + 11.0
            badge_top = first_line_y + (len(short_lines) - 1) * line_h + 7.0
        else:
            align = "end"
            lx = vx - 18.0
            first_line_y = vy - (len(short_lines) * line_h + 22.0) / 2.0 + 11.0
            badge_top = first_line_y + (len(short_lines) - 1) * line_h + 7.0

        for line_idx, text in enumerate(short_lines):
            ly = first_line_y + line_idx * line_h
            lines.append(f'    <text x="{lx:.1f}" y="{ly:.1f}" text-anchor="{align}" font-family="-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, Arial, sans-serif" font-size="12" font-weight="600" fill="#f0f6fc">{_escape(text)}</text>')
        lines.extend(_score_badge(lx, badge_top, score, verified_cnt, total_cnt, schema, accent, accent_secondary, align))
    lines.append("  </g>")

    v_total = sum(s[1] for s in stats)
    c_total = sum(s[2] for s in stats)
    if schema == 2 and chart_tiers is not None:
        footer_left = (
            f"v{_escape(release)} · {chart_tiers['exec_anchors']} test/CI gates · "
            f"{chart_tiers['symbol_checks']} symbols · {chart_tiers['bench_reports']} benches"
        )
        pill_label = f"{chart_tiers['criteria_verified']}/{chart_tiers['criteria_total']} CRITERIA"
    elif schema == 2:
        footer_left = f"v{_escape(release)} · schema v2 · fixture mode"
        pill_label = f"{v_total}/{c_total} CRITERIA"
    else:
        footer_left = f"v{_escape(release)} · Evidence-backed · docs/maturity.json"
        pill_label = "CI-VERIFIED"
    lines.extend([
        '  <g id="card-footer">',
        '    <line x1="20" y1="448" x2="540" y2="448" stroke="#1e242e" stroke-width="1"/>',
        f'    <text x="24" y="469" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" font-size="9.5" fill="#8b949e">{footer_left}</text>',
        f'    <rect x="434" y="456" width="102" height="19" rx="9.5" fill="{accent}" fill-opacity="0.11" stroke="{accent}" stroke-opacity="0.42" stroke-width="1"/>',
        f'    <circle cx="446.0" cy="465.5" r="2.4" fill="{accent_secondary}"/>',
        f'    <text x="454.0" y="468.5" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" font-size="8.2" font-weight="700" letter-spacing="0.4" fill="{accent_secondary}">{pill_label}</text>',
        "  </g>",
        "</svg>",
        "",
    ])
    return "\n".join(lines)


def render_readme_charts_block(data: dict[str, Any]) -> str:
    schema = int(data.get("schema", 1))
    imgs = [
        f'  <img src="{c["output_svg"]}" alt="{c["title"]} radar chart ({overall_score(c["axes"], schema)}% overall)" width="49%" />'
        for c in data["charts"]
    ]
    return "\n".join(['<p align="center">', *imgs, "</p>"])


def _axis_evidence_text(axis: dict[str, Any], schema: int) -> str:
    if schema == 1:
        return str(axis["evidence"])
    parts = [str(c["label"]) for c in axis["criteria"] if c["status"] in {"verified", "partial"}]
    return "; ".join(parts) if parts else "Planned"


def render_readme_table_block(data: dict[str, Any]) -> str:
    schema = int(data.get("schema", 1))
    rows = [
        "| Track | Axis | Score | Verified | Probe-Backed Capabilities | Next Milestone |",
        "| --- | --- | ---: | :---: | --- | --- |",
    ]
    for chart in data["charts"]:
        track = chart["title"].replace(" Maturity", "")
        avg = overall_score(chart["axes"], schema)
        for idx, axis in enumerate(chart["axes"]):
            score, v_cnt, t_cnt = axis_stats(axis, schema)
            track_cell = f"**{track}** ({avg}%)" if idx == 0 else ""
            ver_cell = f"`{v_cnt}/{t_cnt}`" if schema == 2 else "`v1`"
            rows.append(
                f"| {track_cell} | **{axis['label']}** | **{score}%** | {ver_cell} "
                f"| {_axis_evidence_text(axis, schema)} | {axis['next']} |"
            )
    return "\n".join(rows)


def replace_auto_block(text: str, start_marker: str, end_marker: str, body: str) -> str:
    start_idx = text.find(start_marker)
    if start_idx == -1:
        raise ValueError(f"Missing marker: {start_marker}")
    end_idx = text.find(end_marker, start_idx + len(start_marker))
    if end_idx == -1:
        raise ValueError(f"Missing marker: {end_marker}")
    return f"{text[:start_idx + len(start_marker)]}\n{body}\n{text[end_idx:]}"


def compute_expected_readme(readme_text: str, data: dict[str, Any]) -> str:
    updated = replace_auto_block(readme_text, RADAR_START, RADAR_END, render_readme_charts_block(data))
    return replace_auto_block(updated, TABLE_START, TABLE_END, render_readme_table_block(data))


def sync_or_check(root: Path, check: bool, update_readme: bool, skip_probes: bool = False) -> int:
    data = load_maturity(root)
    schema = int(data.get("schema", 1))
    release = str(data.get("release", "0.1.0"))
    tiers: dict[str, dict[str, int]] = {}
    if not skip_probes:
        tiers, probe_failures = verify_criteria_probes(root, data)
        if probe_failures:
            for item in probe_failures:
                print(item, file=sys.stderr)
            print(f"FAIL STATUS CHARTS | {len(probe_failures)} probe checks failed.", file=sys.stderr)
            return 1

    drifts: list[str] = []
    for chart in data["charts"]:
        svg_path = root / chart["output_svg"]
        chart_tiers = tiers.get(str(chart["id"])) if not skip_probes else None
        expected_svg = render_radar_svg(chart, release, schema, chart_tiers)
        if check:
            if not svg_path.is_file():
                drifts.append(f"Missing SVG: {chart['output_svg']}")
            elif svg_path.read_text(encoding="utf-8") != expected_svg:
                drifts.append(f"Out-of-date SVG: {chart['output_svg']}")
        else:
            svg_path.parent.mkdir(parents=True, exist_ok=True)
            svg_path.write_text(expected_svg, encoding="utf-8")
            print(f"Wrote {chart['output_svg']} ({overall_score(chart['axes'], schema)}% weighted)")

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
            print("Run `python3 scripts/update_status_charts.py` to refresh SVGs and README.", file=sys.stderr)
            return 1
        if schema == 2 and not skip_probes:
            tot_v = sum(t["criteria_verified"] for t in tiers.values())
            tot_c = sum(t["criteria_total"] for t in tiers.values())
            tot_e = sum(t["exec_anchors"] for t in tiers.values())
            tot_s = sum(t["symbol_checks"] for t in tiers.values())
            tot_b = sum(t["bench_reports"] for t in tiers.values())
            tot_f = sum(t["struct_files"] for t in tiers.values())
            probe_note = f"{tot_v}/{tot_c} criteria | {tot_e} test/CI gates, {tot_s} symbols, {tot_b} benches, {tot_f} files"
        else:
            probe_note = "probes skipped"
        print(f"PASS STATUS CHARTS | {len(data['charts'])} SVGs and {README_REL.as_posix()} match {MATURITY_REL.as_posix()} ({probe_note}).")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Generate probe-certified maturity SVG radar charts and sync README.md.")
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root directory")
    parser.add_argument("--check", action="store_true", help="Verify probes, SVGs, and README auto blocks with zero drift")
    parser.add_argument("--update-readme", action="store_true", help="Update README.md auto blocks (enabled by default)")
    parser.add_argument("--svg-only", action="store_true", help="Only write SVG charts without modifying README.md")
    parser.add_argument("--skip-probes", action="store_true", help="Skip live repo probes (isolated fixture tests only)")
    args = parser.parse_args(argv)

    if args.check and args.svg_only:
        parser.error("--check cannot be combined with --svg-only")

    update_readme = not args.svg_only or args.update_readme
    try:
        return sync_or_check(args.root.resolve(), check=args.check, update_readme=update_readme, skip_probes=args.skip_probes)
    except (OSError, ValueError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
