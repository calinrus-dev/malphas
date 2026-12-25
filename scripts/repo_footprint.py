#!/usr/bin/env python3
"""Audit repository disk footprint (GB/MiB), LOC, and AI-context token weight.

Pure Python 3.11+ stdlib implementation (zero third-party dependencies).
Uses a strict mutually-exclusive 9-category taxonomy separating first-party
authored code from non-authored weight (binary assets, vendored third-party
headers such as NVIDIA SDK, SPIR-V-in-C headers, lockfiles, and baselines).

Deterministic mode (`--update` / `--check`) measures ONLY root-repo
`git ls-files` (excluding its own generated doc/SVG) so CI checkouts with or
without submodules produce byte-for-byte identical outputs. Use
`--with-submodules` or `--local` to audit `deps/*` submodules, duplicate nested
submodules, and gitignored local caches/builds.
"""

from __future__ import annotations

import argparse
import html
import json
import os
import re
import subprocess
import sys
import tomllib
from collections import defaultdict
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
DOC_REL = Path("docs/REPO_FOOTPRINT.md")
SVG_REL = Path("docs/assets/repo_footprint.svg")
BAEL_CFG_REL = Path(".bael/config.toml")

SUMMARY_START = "<!-- AUTO:FOOTPRINT_SUMMARY:START -->"
SUMMARY_END = "<!-- AUTO:FOOTPRINT_SUMMARY:END -->"
MODULES_START = "<!-- AUTO:FOOTPRINT_MODULES:START -->"
MODULES_END = "<!-- AUTO:FOOTPRINT_MODULES:END -->"

CATEGORIES: tuple[str, ...] = (
    "engine_core",
    "workbench_ui",
    "tooling_ci",
    "tests",
    "benchmarks",
    "docs_prose",
    "vendored_third_party",
    "generated_locks",
    "binary_assets",
)
AUTHORED_CATS = {"engine_core", "workbench_ui", "tooling_ci", "tests", "benchmarks", "docs_prose"}
NON_AUTHORED_CATS = {"vendored_third_party", "generated_locks", "binary_assets"}

CAT_LABELS: dict[str, str] = {
    "engine_core": "engine_core",
    "workbench_ui": "workbench_ui",
    "tooling_ci": "tooling_ci",
    "tests": "tests",
    "benchmarks": "benchmarks",
    "docs_prose": "docs_prose",
    "vendored_third_party": "vendored_3p",
    "generated_locks": "gen_locks",
    "binary_assets": "binary_assets",
}

# Share by which a category may differ from the report before the check asks for a new one. An exact
# match would put the report in every pull request, where two open ones always conflict.
DRIFT_LIMIT = 0.05

CARD_W = 920
CARD_H = 446


def fmt_bytes(n: int) -> str:
    if n >= 1024**3:
        return f"{n / 1024**3:.2f} GiB"
    if n >= 1024**2:
        return f"{n / 1024**2:.2f} MiB"
    if n >= 1024:
        return f"{n / 1024:.1f} KiB"
    return f"{n} B"


def _est_tokens(text_bytes: int) -> int:
    return (text_bytes + 3) // 4


def _read_normalized(path: str) -> tuple[int, bool, int]:
    """Return canonical (size_bytes, is_binary, loc) normalizing CRLF -> LF for text files."""
    try:
        with open(path, "rb", buffering=0) as f:
            head = f.read(4096)
            if b"\x00" in head:
                return os.fstat(f.fileno()).st_size, True, 0
            raw = head + f.read()
    except OSError:
        return 0, True, 0
    norm = raw.replace(b"\r\n", b"\n") if b"\r" in raw else raw
    loc = 0 if not norm else norm.count(b"\n") + (0 if norm.endswith(b"\n") else 1)
    return len(norm), False, loc


def classify_file(rel_path: str, is_binary: bool) -> str:
    """Assign every file to exactly one of the 9 mutually-exclusive categories."""
    rel = rel_path.replace("\\", "/")
    name = rel.rsplit("/", 1)[-1]
    if is_binary:
        return "binary_assets"
    if "/third_party/" in rel or rel.startswith("third_party/"):
        return "vendored_third_party"
    if (
        name in {"pixi.lock", "Cargo.lock"}
        or name.endswith(".lock")
        or name.endswith("_spv.h")
        or (rel.startswith("bench/baseline_") and name.endswith(".json"))
        or (rel.startswith("docs/assets/") and name.endswith(".svg"))
        or (rel.startswith("docs/brand/") and name.endswith(".svg"))
    ):
        return "generated_locks"
    if rel.startswith("bench/"):
        return "benchmarks"
    if rel.startswith("tests/") or "/tests/" in rel:
        return "tests"
    if rel.startswith("runtime/workbench/"):
        return "workbench_ui"
    if (
        rel.startswith(("packages/", "modules/", "runtime/abi/", "runtime/player/", "pal/", "shaders/", "sdk/", "android/", "src/"))
    ):
        return "engine_core"
    if (
        rel.startswith(("scripts/", ".github/", ".bael/"))
        or name in {"pixi.toml", "Makefile", "CMakeLists.txt"}
        or name.endswith(".toml")
    ):
        return "tooling_ci"
    return "docs_prose"


def _file_tag(rel: str, category: str) -> str:
    name = rel.rsplit("/", 1)[-1]
    if category == "vendored_third_party":
        return "VENDOR"
    if name.endswith("_spv.h"):
        return "SPV-C"
    if name.endswith(".lock") or name in {"pixi.lock", "Cargo.lock"}:
        return "LOCK"
    if "baseline_" in name and name.endswith(".json"):
        return "BASELINE"
    if name.endswith(".svg"):
        return "SVG"
    return {
        "tests": "TEST",
        "benchmarks": "BENCH",
        "workbench_ui": "UI",
        "engine_core": "CORE",
        "tooling_ci": "TOOL",
        "docs_prose": "DOC",
    }.get(category, "OTHER")


def _new_bucket() -> dict[str, int]:
    return {"files": 0, "disk_bytes": 0, "text_bytes": 0, "binary_bytes": 0, "loc": 0, "est_tokens": 0}


def _add_file(bucket: dict[str, int], size: int, is_bin: bool, loc: int) -> None:
    bucket["files"] += 1
    bucket["disk_bytes"] += size
    if is_bin:
        bucket["binary_bytes"] += size
    else:
        bucket["text_bytes"] += size
        bucket["loc"] += loc
        bucket["est_tokens"] += _est_tokens(size)


def _load_bael_presets(root: Path) -> list[dict[str, Any]]:
    cfg = root / BAEL_CFG_REL
    if not cfg.is_file():
        return []
    try:
        data = tomllib.loads(cfg.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError):
        return []
    return [
        {
            "name": str(item["name"]),
            "budget": int(item["budget"]),
            "mode": str(item.get("mode", "full")),
            "paths": [str(p) for p in item.get("paths", [])],
        }
        for item in data.get("presets", [])
        if isinstance(item, dict) and "name" in item and "budget" in item
    ]


def _scan_git_repo(
    repo_dir: Path,
    excluded: set[str],
    prefix_label: str = "",
    exclude_bench: bool = False,
    only_core: bool = False,
) -> dict[str, Any]:
    out = subprocess.check_output(["git", "ls-files", "-z"], cwd=repo_dir)
    files = [entry for entry in out.decode("utf-8", errors="replace").split("\0") if entry and entry not in excluded]
    totals = _new_bucket()
    authored = _new_bucket()
    non_authored = _new_bucket()
    by_cat: dict[str, dict[str, int]] = {c: _new_bucket() for c in CATEGORIES}
    by_mod: dict[str, dict[str, int]] = defaultdict(_new_bucket)
    top_text: list[dict[str, Any]] = []

    for rel in files:
        fpath = f"{repo_dir}/{rel}"
        if not os.path.isfile(fpath):
            continue
        size, is_bin, loc = _read_normalized(fpath)
        cat = classify_file(rel, is_bin)
        if exclude_bench and cat == "benchmarks":
            continue
        if only_core and cat != "engine_core":
            continue
        _add_file(totals, size, is_bin, loc)
        _add_file(by_cat[cat], size, is_bin, loc)
        _add_file(authored if cat in AUTHORED_CATS else non_authored, size, is_bin, loc)

        parts = rel.split("/")
        if len(parts) >= 3 and parts[0] in {"packages", "modules", "runtime"}:
            _add_file(by_mod[f"{prefix_label}{parts[0]}/{parts[1]}"], size, is_bin, loc)
        elif cat == "engine_core" and len(parts) >= 2:
            _add_file(by_mod[f"{prefix_label}{parts[0]}"], size, is_bin, loc)

        if not is_bin:
            top_text.append({
                "path": f"{prefix_label}{rel}",
                "category": cat,
                "tag": _file_tag(rel, cat),
                "bytes": size,
                "loc": loc,
                "est_tokens": _est_tokens(size),
            })

    cat_rows = [{"name": c, "label": CAT_LABELS[c], "authored": c in AUTHORED_CATS, **by_cat[c]} for c in CATEGORIES]
    mod_rows = [{"name": k, **v} for k, v in sorted(by_mod.items(), key=lambda kv: (-kv[1]["est_tokens"], kv[0]))]
    top_text.sort(key=lambda r: (-r["bytes"], r["path"]))
    return {
        "totals": totals,
        "authored": authored,
        "non_authored": non_authored,
        "categories": cat_rows,
        "modules": mod_rows,
        "top_text_files": top_text[:12],
    }


def collect_tracked_footprint(
    root: Path,
    exclude_bench: bool = False,
    only_core: bool = False,
) -> dict[str, Any]:
    excluded = {DOC_REL.as_posix(), SVG_REL.as_posix()}
    data = _scan_git_repo(root, excluded, prefix_label="", exclude_bench=exclude_bench, only_core=only_core)
    data["presets"] = _load_bael_presets(root)
    return data


def collect_submodules_footprint(
    root: Path,
    exclude_bench: bool = False,
    only_core: bool = False,
) -> dict[str, Any]:
    primary: list[dict[str, Any]] = []
    duplicates: list[dict[str, Any]] = []
    deps_dir = root / "deps"
    if not deps_dir.is_dir():
        return {"primary": primary, "duplicates": duplicates}

    for sub in sorted(p for p in deps_dir.iterdir() if p.is_dir() and (p / ".git").exists()):
        rel = sub.relative_to(root).as_posix()
        scan = _scan_git_repo(sub, set(), prefix_label=f"{rel}/", exclude_bench=exclude_bench, only_core=only_core)
        primary.append({"path": rel, "duplicate": False, **scan})
        nested_deps = sub / "deps"
        if nested_deps.is_dir():
            for nsub in sorted(p for p in nested_deps.iterdir() if p.is_dir() and (p / ".git").exists()):
                nrel = nsub.relative_to(root).as_posix()
                nscan = _scan_git_repo(nsub, set(), prefix_label=f"{nrel}/", exclude_bench=exclude_bench, only_core=only_core)
                duplicates.append({"path": nrel, "duplicate": True, "duplicates_path": f"deps/{nsub.name}", **nscan})
    return {"primary": primary, "duplicates": duplicates}


def _dir_size(path: Path) -> tuple[int, int]:
    total_bytes = 0
    file_count = 0
    for dirpath, _, filenames in os.walk(path, followlinks=False):
        for fname in filenames:
            fp = Path(dirpath) / fname
            try:
                if not fp.is_symlink():
                    total_bytes += fp.stat().st_size
                    file_count += 1
            except OSError:
                pass
    return total_bytes, file_count


def collect_local_footprint(root: Path) -> dict[str, Any]:
    entries: list[dict[str, Any]] = []
    grand_bytes = 0
    grand_files = 0
    for child in sorted(root.iterdir(), key=lambda p: p.name):
        if child.is_symlink():
            continue
        if child.is_dir():
            b, cnt = _dir_size(child)
            kind = "dir"
        elif child.is_file():
            try:
                b, cnt = child.stat().st_size, 1
            except OSError:
                continue
            kind = "file"
        else:
            continue
        grand_bytes += b
        grand_files += cnt
        entries.append({"name": child.name, "kind": kind, "bytes": b, "files": cnt})

    entries.sort(key=lambda e: (-e["bytes"], e["name"]))
    heavy_sub: list[dict[str, Any]] = []
    for rel in [".pixi/envs", "bench/.cache", "bench/build", "build", "dist", ".git", "deps/phoenix", "deps/stolas"]:
        target = root / rel
        if target.exists():
            b, cnt = _dir_size(target) if target.is_dir() else (target.stat().st_size, 1)
            heavy_sub.append({"path": rel, "bytes": b, "files": cnt})
    heavy_sub.sort(key=lambda e: (-e["bytes"], e["path"]))
    return {"total_bytes": grand_bytes, "total_files": grand_files, "top_entries": entries[:15], "heavy_paths": heavy_sub}


def _pct(val: int, whole: int) -> str:
    return f"{(100.0 * val / whole):.1f}%" if whole > 0 else "0.0%"


def render_summary_md(tracked: dict[str, Any]) -> str:
    tot = tracked["totals"]
    auth = tracked["authored"]
    nauth = tracked["non_authored"]
    lines = [
        f"**Root repo (`git ls-files`)**: `{tot['files']}` files / **{fmt_bytes(tot['disk_bytes'])}** "
        f"(`{tot['loc']:,}` LOC, **~`{tot['est_tokens']:,}` AI tokens**). "
        f"First-party authored: `{auth['files']}` files (**{fmt_bytes(auth['disk_bytes'])}**, `~{auth['est_tokens']:,}` tok) / "
        f"Non-authored/locks/binaries: `{nauth['files']}` files (**{fmt_bytes(nauth['disk_bytes'])}**, `~{nauth['est_tokens']:,}` tok).",
        "",
        "| Category | Group | Files | Disk | % Disk | LOC | Est. Tokens | % Tokens |",
        "| --- | :---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for row in tracked["categories"]:
        if row["files"] == 0:
            continue
        grp = "authored" if row["authored"] else "non-authored"
        lines.append(
            f"| `{row['name']}` | {grp} | {row['files']} | {fmt_bytes(row['disk_bytes'])} | {_pct(row['disk_bytes'], tot['disk_bytes'])} "
            f"| {row['loc']:,} | ~{row['est_tokens']:,} | {_pct(row['est_tokens'], tot['est_tokens'])} |"
        )

    lines.extend(["", "### Top 10 Heaviest Tracked Text Files", "", "| Tag | Path | Disk | LOC | Est. Tokens |", "| :---: | --- | ---: | ---: | ---: |"])
    for item in tracked["top_text_files"][:10]:
        lines.append(f"| `{item['tag']}` | `{item['path']}` | {fmt_bytes(item['bytes'])} | {item['loc']:,} | ~{item['est_tokens']:,} |")

    presets = tracked.get("presets", [])
    if presets:
        lines.extend(["", "### Bael AI-Context Budget Comparison", "", "| Preset | Mode | Budget (tokens) | Savings vs Root Text |", "| --- | :---: | ---: | ---: |"])
        full_tok = max(tot["est_tokens"], 1)
        for p in presets:
            lines.append(f"| `{p['name']}` | `{p['mode']}` | {p['budget']:,} | **{full_tok / max(p['budget'], 1):.1f}x smaller** |")
    return "\n".join(lines)


def render_modules_md(tracked: dict[str, Any]) -> str:
    tot_tok = sum(r["est_tokens"] for r in tracked["modules"])
    tot_disk = sum(r["disk_bytes"] for r in tracked["modules"])
    lines = [
        f"Engine core & runtime modules (`packages/*`, `modules/*`, `runtime/*`, `pal`, `shaders`, `sdk`): **{fmt_bytes(tot_disk)}** / **~`{tot_tok:,}` AI tokens**.",
        "",
        "| Module | Files | Disk | LOC | Est. Tokens | % Module Tokens |",
        "| --- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for row in tracked["modules"]:
        lines.append(
            f"| `{row['name']}` | {row['files']} | {fmt_bytes(row['disk_bytes'])} "
            f"| {row['loc']:,} | ~{row['est_tokens']:,} | {_pct(row['est_tokens'], tot_tok)} |"
        )
    return "\n".join(lines)


def _bar_rows(
    rows: list[dict[str, Any]], x0: float, y0: float, bar_w: float, label_w: float,
    value_key: str, color_auth: str, color_non: str, fmt_fn: Any, limit: int = 9,
) -> list[str]:
    subset = rows[:limit]
    max_val = max((int(r[value_key]) for r in subset), default=1)
    out: list[str] = []
    for idx, row in enumerate(subset):
        y = y0 + idx * 30.0
        val = int(row[value_key])
        w = max(2.0, bar_w * (val / max(max_val, 1))) if val > 0 else 0.0
        name = html.escape(str(row.get("label", row["name"])), quote=True)
        fill = color_auth if row.get("authored", True) else color_non
        out.append(f'    <text x="{x0:.1f}" y="{y + 12.5:.1f}" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" font-size="10.2" fill="#cbd5e1">{name}</text>')
        bx = x0 + label_w
        out.append(f'    <rect x="{bx:.1f}" y="{y + 2.0:.1f}" width="{bar_w:.1f}" height="14" rx="4" fill="#17202b"/>')
        if w > 0.0:
            out.append(f'    <rect x="{bx:.1f}" y="{y + 2.0:.1f}" width="{w:.1f}" height="14" rx="4" fill="{fill}" fill-opacity="0.88"/>')
        out.append(f'    <text x="{bx + bar_w + 8.0:.1f}" y="{y + 12.5:.1f}" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" font-size="9.5" fill="#94a3b8">{html.escape(fmt_fn(val), quote=True)}</text>')
    return out


def render_footprint_svg(tracked: dict[str, Any]) -> str:
    tot = tracked["totals"]
    auth = tracked["authored"]
    nauth = tracked["non_authored"]
    disk_cats = sorted([c for c in tracked["categories"] if c["disk_bytes"] > 0], key=lambda r: (-r["disk_bytes"], r["name"]))
    tok_cats = sorted([c for c in tracked["categories"] if c["est_tokens"] > 0], key=lambda r: (-r["est_tokens"], r["name"]))
    lines = [
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {CARD_W} {CARD_H}" width="{CARD_W}" height="{CARD_H}" role="img" aria-label="Malphas categorized repository disk and AI token footprint">',
        f"  <title>Repository Footprint - {fmt_bytes(tot['disk_bytes'])} / ~{tot['est_tokens']:,} tokens</title>",
        "  <defs>",
        '    <linearGradient id="fp-bg" x1="0%" y1="0%" x2="100%" y2="100%"><stop offset="0%" stop-color="#0b0e13"/><stop offset="100%" stop-color="#11161f"/></linearGradient>',
        '    <linearGradient id="fp-bar" x1="0%" y1="0%" x2="100%" y2="0%"><stop offset="0%" stop-color="#10b981"/><stop offset="55%" stop-color="#38bdf8"/><stop offset="100%" stop-color="#f59e0b"/></linearGradient>',
        "  </defs>",
        f'  <rect x="0.5" y="0.5" width="{CARD_W - 1}" height="{CARD_H - 1}" rx="14" fill="url(#fp-bg)" stroke="#272e3a" stroke-width="1"/>',
        f'  <rect x="0" y="0" width="{CARD_W}" height="2.5" rx="1" fill="url(#fp-bar)"/>',
        '  <text x="24" y="25" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" font-size="9.5" font-weight="600" letter-spacing="1.2" fill="#38bdf8">MALPHAS / 9-CATEGORY WEIGHT &amp; TOKEN AUDIT</text>',
        '  <text x="24" y="49" font-family="-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, Arial, sans-serif" font-size="19" font-weight="700" fill="#f0f6fc">Repository Footprint</text>',
        f'  <text x="24" y="68" font-family="-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, Arial, sans-serif" font-size="11.5" fill="#8b949e">Root: {tot["files"]} files / {fmt_bytes(tot["disk_bytes"])} / ~{tot["est_tokens"]:,} tok  |  Authored: {fmt_bytes(auth["disk_bytes"])} / Non-authored/locks/bin: {fmt_bytes(nauth["disk_bytes"])}</text>',
        '  <line x1="20" y1="82" x2="900" y2="82" stroke="#1e242e" stroke-width="1"/>',
        '  <text x="24" y="106" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" font-size="10.5" font-weight="700" fill="#38bdf8">DISK SIZE BY CATEGORY</text>',
        '  <g id="disk-bars">',
        *_bar_rows(disk_cats, 24.0, 120.0, 210.0, 102.0, "disk_bytes", "#10b981", "#f59e0b", fmt_bytes, 9),
        "  </g>",
        '  <line x1="460" y1="96" x2="460" y2="396" stroke="#1e242e" stroke-width="1"/>',
        '  <text x="484" y="106" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" font-size="10.5" font-weight="700" fill="#34d399">EST. AI TOKENS BY CATEGORY</text>',
        '  <g id="token-bars">',
        *_bar_rows(tok_cats, 484.0, 120.0, 206.0, 102.0, "est_tokens", "#38bdf8", "#f59e0b", lambda v: f"~{v // 1000}k" if v >= 1000 else f"~{v}", 9),
        "  </g>",
        '  <line x1="20" y1="410" x2="900" y2="410" stroke="#1e242e" stroke-width="1"/>',
        '  <text x="24" y="431" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" font-size="9.5" fill="#8b949e">Green/Blue = first-party authored / Amber = vendored / locks / binaries / run --with-submodules for deps/</text>',
        '  <rect x="774" y="418" width="122" height="19" rx="9.5" fill="#38bdf8" fill-opacity="0.11" stroke="#38bdf8" stroke-opacity="0.42" stroke-width="1"/>',
        '  <text x="835" y="430.5" text-anchor="middle" font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" font-size="8.2" font-weight="700" fill="#7dd3fc">9 CATEGORIES</text>',
        "</svg>",
        "",
    ]
    return "\n".join(lines)


def _replace_block(text: str, start: str, end: str, body: str) -> str:
    si = text.find(start)
    if si == -1:
        raise ValueError(f"Missing marker: {start}")
    ei = text.find(end, si + len(start))
    if ei == -1:
        raise ValueError(f"Missing marker: {end}")
    return f"{text[:si + len(start)]}\n{body}\n{text[ei:]}"


def _doc_template() -> str:
    return "\n".join([
        "# Repository Footprint (9-Category Disk & AI-Context Tokens)",
        "",
        "Automated weight and token-budget inventory generated by `python3 scripts/repo_footprint.py --update` and verified in CI with `python3 scripts/repo_footprint.py --check`, which fails when a category has moved by more than 5 %.",
        "",
        "> **Scope note:** Tracked tables below scan only root-repo `git ls-files` (mutually-exclusive 9-category taxonomy) so a checkout gives the same numbers with or without submodules. Run `pixi run footprint-full` (`--with-submodules`) to dissect `deps/phoenix`, `deps/stolas`, NVIDIA vendor headers, SPIR-V-in-C headers, and duplicate nested submodules; run `pixi run footprint` (`--local`) to include `.pixi/`, `bench/.cache/`, `build/`, and `dist/`.",
        "",
        "![Repository Footprint](assets/repo_footprint.svg)",
        "",
        "## Root Repo Taxonomy",
        "",
        SUMMARY_START,
        SUMMARY_END,
        "",
        "## Engine Modules",
        "",
        MODULES_START,
        MODULES_END,
        "",
    ])


def _reported_sizes(doc: str) -> dict[str, float]:
    """Bytes of each category in the report."""
    units = {"B": 1, "KiB": 1024, "MiB": 1024**2, "GiB": 1024**3}
    rows = re.findall(r"^\| `(\w+)` \| (?:non-)?authored \| \d+ \| ([\d.]+) (\w+) \|", doc, re.MULTILINE)
    return {name: float(size) * units[unit] for name, size, unit in rows}


def _drifts(tracked: dict[str, Any], doc: str, svg: str) -> list[str]:
    reported = _reported_sizes(doc)
    drifts = []
    for cat in tracked["categories"]:
        old = reported.get(cat["name"], 0.0)
        if abs(cat["disk_bytes"] - old) > DRIFT_LIMIT * old:
            drifts.append(f"{cat['name']}: {fmt_bytes(int(old))} in the report, {fmt_bytes(cat['disk_bytes'])} tracked")
    title = re.search(r"~([\d,]+) tokens</title>", svg)
    if not title or f"**~`{title[1]}` AI tokens**" not in doc:
        drifts.append(f"{SVG_REL.as_posix()} and {DOC_REL.as_posix()} come from different runs")
    return drifts


def sync_or_check(root: Path, check: bool) -> int:
    tracked = collect_tracked_footprint(root)
    svg_path = root / SVG_REL
    doc_path = root / DOC_REL

    if check:
        drifts = [f"Missing {p.relative_to(root).as_posix()}" for p in (svg_path, doc_path) if not p.is_file()]
        if not drifts:
            drifts = _drifts(tracked, doc_path.read_text(encoding="utf-8"), svg_path.read_text(encoding="utf-8"))
        if drifts:
            for d in drifts:
                print(f"DRIFT: {d}", file=sys.stderr)
            print("Run `python3 scripts/repo_footprint.py --update` to refresh SVG and report.", file=sys.stderr)
            return 1
        tot = tracked["totals"]
        auth = tracked["authored"]
        nauth = tracked["non_authored"]
        print(
            f"PASS REPO FOOTPRINT | {tot['files']} files · {fmt_bytes(tot['disk_bytes'])} · ~{tot['est_tokens']:,} tok "
            f"(authored={fmt_bytes(auth['disk_bytes'])}/~{auth['est_tokens']:,}t, non_authored={fmt_bytes(nauth['disk_bytes'])}/~{nauth['est_tokens']:,}t)."
        )
        return 0

    doc = _replace_block(_doc_template(), SUMMARY_START, SUMMARY_END, render_summary_md(tracked))
    doc = _replace_block(doc, MODULES_START, MODULES_END, render_modules_md(tracked))
    svg_path.parent.mkdir(parents=True, exist_ok=True)
    svg_path.write_text(render_footprint_svg(tracked), encoding="utf-8")
    doc_path.parent.mkdir(parents=True, exist_ok=True)
    doc_path.write_text(doc, encoding="utf-8")
    tot = tracked["totals"]
    print(f"Wrote {SVG_REL.as_posix()} and {DOC_REL.as_posix()} ({tot['files']} files, {fmt_bytes(tot['disk_bytes'])}, ~{tot['est_tokens']:,} tok)")
    return 0


def _print_submodules(subs: dict[str, Any]) -> None:
    if not subs["primary"] and not subs["duplicates"]:
        return
    print("\nSubmodules (deps/*):")
    for s in subs["primary"]:
        t, a, na = s["totals"], s["authored"], s["non_authored"]
        print(f"  {s['path']:<26} {t['files']:>4} files | {fmt_bytes(t['disk_bytes']):>9} | ~{t['est_tokens']:>7,} tok (auth=~{a['est_tokens']:,}t, non_auth=~{na['est_tokens']:,}t)")
        for item in s["top_text_files"][:6]:
            print(f"      [{item['tag']:<8}] {fmt_bytes(item['bytes']):>9}  ~{item['est_tokens']:>7,} tok  {item['path']}")
    if subs["duplicates"]:
        print("\nDUPLICATE nested submodules (excluded from unique total):")
        for d in subs["duplicates"]:
            t = d["totals"]
            print(f"  {d['path']:<26} {t['files']:>4} files | {fmt_bytes(t['disk_bytes']):>9} | ~{t['est_tokens']:>7,} tok (dup of {d['duplicates_path']})")


def print_report(tracked: dict[str, Any], subs: dict[str, Any] | None, local: dict[str, Any] | None, as_json: bool) -> None:
    if as_json:
        payload: dict[str, Any] = {"tracked": tracked}
        if subs is not None:
            payload["submodules"] = subs
        if local is not None:
            payload["local"] = local
        print(json.dumps(payload, indent=2))
        return
    if local is not None:
        tot = tracked["totals"]
        print(f"LOCAL WORKSPACE : {fmt_bytes(local['total_bytes'])} ({local['total_files']:,} files)")
        print(f"ROOT TRACKED    : {fmt_bytes(tot['disk_bytes'])} ({tot['files']} files, {tot['loc']:,} LOC, ~{tot['est_tokens']:,} tokens)")
        print(f"UNTRACKED/CACHE : {fmt_bytes(max(local['total_bytes'] - tot['disk_bytes'], 0))}\n")
        print("Top local paths:")
        for e in local["top_entries"][:12]:
            print(f"  {e['name']:<16} {fmt_bytes(e['bytes']):>10}  ({e['files']:>6,} files)")
        print("")
    print(render_summary_md(tracked))
    if subs is not None:
        _print_submodules(subs)
    print("\n" + render_modules_md(tracked))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Audit Malphas 9-category disk footprint and AI-context tokens.")
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root directory")
    parser.add_argument("--update", action="store_true", help="Write docs/assets/repo_footprint.svg and docs/REPO_FOOTPRINT.md")
    parser.add_argument("--check", action="store_true", help="Verify that no category of root git ls-files has moved by more than 5 %% since the report")
    parser.add_argument("--with-submodules", action="store_true", help="Dissect deps/* submodules and duplicate nested repos")
    parser.add_argument("--exclude-bench", action="store_true", help="Exclude benchmarks category from report")
    parser.add_argument("--exclude-deps", action="store_true", help="Exclude deps/* submodules (overrides --with-submodules)")
    parser.add_argument("--only-core", action="store_true", help="Show only engine_core category")
    parser.add_argument("--local", action="store_true", help="Scan full local workspace + submodules + caches")
    parser.add_argument("--json", action="store_true", help="Emit machine-readable JSON")
    args = parser.parse_args(argv)

    root = args.root.resolve()
    try:
        if args.update or args.check:
            return sync_or_check(root, check=args.check)
        tracked = collect_tracked_footprint(root, exclude_bench=args.exclude_bench, only_core=args.only_core)
        want_subs = (args.with_submodules or args.local) and not args.exclude_deps
        subs = collect_submodules_footprint(root, exclude_bench=args.exclude_bench, only_core=args.only_core) if want_subs else None
        local = collect_local_footprint(root) if args.local else None
        print_report(tracked, subs, local, as_json=args.json)
        return 0
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
