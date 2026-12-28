#!/usr/bin/env python3
"""Verify subsystem status evidence and sync the generated README tables.

Pure Python 3.11+ stdlib implementation (zero third-party dependencies).
Reads `docs/maturity.json` subsystem entries backed by live repo checks
(file_exists, symbol_regex, test_file, ci_gate, pixi_task, bench_file),
verifies every evidence link and probe against the checkout, ensures legacy
radar chart SVGs are absent, and syncs the README.md auto blocks:
  <!-- AUTO:STATUS_TABLE:START --> ... <!-- AUTO:STATUS_TABLE:END -->
  <!-- AUTO:BENCH_ECS:START --> ... <!-- AUTO:BENCH_ECS:END -->
The second one comes from the report that `bench/run_all.py` writes.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
MATURITY_REL = Path("docs/maturity.json")
README_REL = Path("README.md")
CI_REL = Path(".github/workflows/ci.yml")
PIXI_REL = Path("pixi.toml")
ECS_REPORT_REL = Path("bench/baseline_linux_x86_64.json")

TABLE_START = "<!-- AUTO:STATUS_TABLE:START -->"
TABLE_END = "<!-- AUTO:STATUS_TABLE:END -->"
BENCH_START = "<!-- AUTO:BENCH_ECS:START -->"
BENCH_END = "<!-- AUTO:BENCH_ECS:END -->"
LEGACY_MARKERS = (
    "<!-- AUTO:RADAR_CHARTS:START -->",
    "<!-- AUTO:RADAR_CHARTS:END -->",
    "<!-- AUTO:MATURITY_TABLE:START -->",
    "<!-- AUTO:MATURITY_TABLE:END -->",
)
LEGACY_SVGS = (
    "docs/assets/radar_engine.svg",
    "docs/assets/radar_workbench.svg",
)

VALID_STATUSES = ("CI verified", "Measured manually", "Experimental")
VALID_STATUS_SET = set(VALID_STATUSES)
VALID_CHECKS = {"file_exists", "symbol_regex", "test_file", "ci_gate", "pixi_task", "bench_file"}
EXEC_CHECKS = {"test_file", "ci_gate", "pixi_task"}


def _validate_subsystem(path: Path, item: dict[str, Any], seen_ids: set[str]) -> None:
    sid = str(item.get("id", "")).strip()
    if not sid or sid in seen_ids:
        raise ValueError(f"{path}: missing or duplicate subsystem id '{sid}'")
    seen_ids.add(sid)

    name = str(item.get("subsystem", "")).strip()
    if not name:
        raise ValueError(f"{path}: subsystem '{sid}' must define a non-empty 'subsystem' title")

    status = item.get("status")
    if status not in VALID_STATUS_SET:
        raise ValueError(
            f"{path}: subsystem '{sid}' invalid status '{status}' "
            f"(expected one of {list(VALID_STATUSES)})"
        )

    evidence = item.get("evidence")
    if not isinstance(evidence, list) or not evidence:
        raise ValueError(f"{path}: subsystem '{sid}' must define non-empty 'evidence' links")
    for entry in evidence:
        if not isinstance(entry, dict):
            raise ValueError(f"{path}: subsystem '{sid}' evidence entries must be objects")
        label = str(entry.get("label", "")).strip()
        epath = str(entry.get("path", "")).strip()
        if not label or not epath:
            raise ValueError(f"{path}: subsystem '{sid}' evidence entry requires non-empty 'label' and 'path'")

    limit = str(item.get("known_limit", "")).strip()
    if not limit:
        raise ValueError(f"{path}: subsystem '{sid}' must define a non-empty 'known_limit'")

    checks = item.get("checks")
    if not isinstance(checks, dict):
        raise ValueError(f"{path}: subsystem '{sid}' 'checks' must be a dict")
    unknown = set(checks.keys()) - VALID_CHECKS
    if unknown:
        raise ValueError(f"{path}: subsystem '{sid}' unknown check kinds: {sorted(unknown)}")

    non_empty = sum(1 for val in checks.values() if isinstance(val, list) and len(val) > 0)
    if status in {"CI verified", "Measured manually"} and non_empty == 0:
        raise ValueError(f"{path}: subsystem '{sid}' ({status}) requires at least one repo check")
    if status == "CI verified":
        has_exec = any(isinstance(checks.get(k), list) and len(checks[k]) > 0 for k in EXEC_CHECKS)
        if not has_exec:
            raise ValueError(
                f"{path}: CI verified subsystem '{sid}' requires at least one executable anchor "
                "(test_file, ci_gate, or pixi_task)"
            )


def load_maturity(root: Path) -> dict[str, Any]:
    path = root / MATURITY_REL
    data = json.loads(path.read_text(encoding="utf-8"))
    if "charts" in data:
        raise ValueError(f"{path}: legacy 'charts' radar schema is removed; use 'subsystems'")
    subsystems = data.get("subsystems")
    if not isinstance(subsystems, list) or not subsystems:
        raise ValueError(f"{path}: 'subsystems' must be a non-empty list")
    seen_ids: set[str] = set()
    for item in subsystems:
        if not isinstance(item, dict):
            raise ValueError(f"{path}: each entry in 'subsystems' must be an object")
        _validate_subsystem(path, item, seen_ids)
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


def verify_status_probes(root: Path, data: dict[str, Any]) -> tuple[dict[str, int], list[str]]:
    """Verify every declared evidence link and repo check."""
    counts = {
        "subsystems": 0,
        "ci_verified": 0,
        "measured_manually": 0,
        "experimental": 0,
        "evidence_links": 0,
        "exec_anchors": 0,
        "symbol_checks": 0,
        "bench_reports": 0,
        "struct_files": 0,
    }

    ci_text = (root / CI_REL).read_text(encoding="utf-8") if (root / CI_REL).is_file() else ""
    pixi_tasks = _extract_pixi_tasks(root / PIXI_REL)
    file_cache: dict[str, str] = {}
    failures: list[str] = []

    for item in data["subsystems"]:
        sid = str(item["id"])
        status = str(item["status"])
        counts["subsystems"] += 1
        if status == "CI verified":
            counts["ci_verified"] += 1
        elif status == "Measured manually":
            counts["measured_manually"] += 1
        else:
            counts["experimental"] += 1

        for entry in item["evidence"]:
            rel = str(entry["path"]).strip()
            target = root / rel
            if target.is_file() or target.is_dir():
                counts["evidence_links"] += 1
            else:
                failures.append(f"BROKEN EVIDENCE [{sid}]: missing path '{rel}'")

        checks = item.get("checks", {})
        for rel in checks.get("file_exists", []):
            if (root / str(rel)).is_file():
                counts["struct_files"] += 1
            else:
                failures.append(f"UNVERIFIED SUBSYSTEM [{sid}]: missing file '{rel}'")
        for rel in checks.get("bench_file", []):
            if (root / str(rel)).is_file():
                counts["bench_reports"] += 1
            else:
                failures.append(f"UNVERIFIED SUBSYSTEM [{sid}]: missing bench file '{rel}'")
        for rel in checks.get("test_file", []):
            rel_s = str(rel).replace("\\", "/")
            valid_loc = rel_s.startswith("tests/") or (
                rel_s.startswith("scripts/test_") and rel_s.endswith(".py")
            )
            if valid_loc and (root / rel_s).is_file():
                counts["exec_anchors"] += 1
            else:
                failures.append(f"UNVERIFIED SUBSYSTEM [{sid}]: invalid or missing test_file '{rel}'")
        for sym in checks.get("symbol_regex", []):
            rel = str(sym.get("path", ""))
            pattern = str(sym.get("pattern", ""))
            target = root / rel
            if not target.is_file():
                failures.append(f"UNVERIFIED SUBSYSTEM [{sid}]: missing file '{rel}' for regex '{pattern}'")
                continue
            if rel not in file_cache:
                file_cache[rel] = target.read_text(encoding="utf-8", errors="replace")
            if re.search(pattern, file_cache[rel]):
                counts["symbol_checks"] += 1
            else:
                failures.append(f"UNVERIFIED SUBSYSTEM [{sid}]: regex '{pattern}' not found in '{rel}'")
        for needle in checks.get("ci_gate", []):
            if needle and str(needle) in ci_text:
                counts["exec_anchors"] += 1
            else:
                failures.append(f"UNVERIFIED SUBSYSTEM [{sid}]: CI gate '{needle}' not found in {CI_REL.as_posix()}")
        for task in checks.get("pixi_task", []):
            if str(task) in pixi_tasks:
                counts["exec_anchors"] += 1
            else:
                failures.append(f"UNVERIFIED SUBSYSTEM [{sid}]: pixi task '{task}' not found in {PIXI_REL.as_posix()}")

    return counts, failures


def render_status_table_block(data: dict[str, Any]) -> str:
    rows = [
        "| Subsystem | Status | Verified Evidence | Known Limit |",
        "| --- | --- | --- | --- |",
    ]
    for item in data["subsystems"]:
        evidence_md = ", ".join(
            f"[`{entry['label']}`]({entry['path']})" for entry in item["evidence"]
        )
        rows.append(
            f"| {item['subsystem']} | `{item['status']}` | {evidence_md} | {item['known_limit']} |"
        )
    return "\n".join(rows)


def render_ecs_benchmark_block(report: dict[str, Any]) -> str:
    """Summarizes the report of bench/run_all.py. A case is lost or level unless 3 of 4 paired rounds are faster."""
    rows = report["benchmarks"]
    if failed := [row["id"] for row in rows if row["checksum_status"] != "PASS"]:
        raise ValueError(f"{ECS_REPORT_REL.as_posix()}: checksum failures in {', '.join(failed)}")
    cases = [row for row in rows if row["shared"] and not row["subsystem"]]
    host, tools, config = report["hardware"], report["toolchains"], report["config"]
    trials = config["trials"]
    tree = " (modified working tree)" if report["git_dirty"] else ""
    lines = [
        f"Planar ECS, measured on `{report['generated_at_utc'][:10]}` at commit `{report['git_commit'][:8]}`{tree} on "
        f"`{host['cpu_model']}`, {host['os']}, `{tools['mojo']}`, CPUs `{config['pin_cores']}`: "
        f"`pixi run --frozen python3 bench/run_all.py --{config['mode']} --trials {trials} --seed {config['seed']}`. "
        f"`{len(rows)}/{len(rows)}` checksums PASS. "
        "All cases are in [`bench/RESULTS.md`](bench/RESULTS.md).",
        "",
        "| Compared with | Lower median | Faster rounds | Slower, or faster in under 3/4 of rounds (Malphas / other, us) |",
        "| --- | --- | --- | --- |",
    ]
    for engine, name in (("flecs", f"Flecs `{tools['flecs']}`"), ("bevy", f"Bevy ECS `{tools['bevy_ecs']}`")):
        lower = won = 0
        behind = []
        for row in cases:
            ours, other = (row["results"][key]["median_us"] for key in ("malphas", engine))
            wins = row["paired_wins"][engine]
            lower += ours < other
            won += wins
            if ours >= other or wins < 0.75 * trials:
                behind.append(f"`{row['id']}` {ours:.2f} / {other:.2f}")
        lines.append(f"| {name} | `{lower}/{len(cases)}` | `{won}/{len(cases) * trials}` | {', '.join(behind) or 'None'} |")
    return "\n".join(lines)


def commits_since(root: Path, commit: str, path: str) -> int | None:
    """Counts the commits that touched `path` after `commit`, or None when the clone does not reach it."""
    result = subprocess.run(
        ["git", "-C", str(root), "rev-list", "--count", f"{commit}..HEAD", "--", path], capture_output=True, text=True
    )
    return int(result.stdout) if result.returncode == 0 else None


def replace_auto_block(text: str, start_marker: str, end_marker: str, body: str) -> str:
    start_idx = text.find(start_marker)
    if start_idx == -1:
        raise ValueError(f"Missing marker: {start_marker}")
    end_idx = text.find(end_marker, start_idx + len(start_marker))
    if end_idx == -1:
        raise ValueError(f"Missing marker: {end_marker}")
    return f"{text[:start_idx + len(start_marker)]}\n{body}\n{text[end_idx:]}"


def compute_expected_readme(readme_text: str, data: dict[str, Any], ecs_report: dict[str, Any] | None = None) -> str:
    for marker in LEGACY_MARKERS:
        if marker in readme_text:
            raise ValueError(f"Legacy radar/maturity marker still present: {marker}")
    text = replace_auto_block(readme_text, TABLE_START, TABLE_END, render_status_table_block(data))
    if ecs_report:
        text = replace_auto_block(text, BENCH_START, BENCH_END, render_ecs_benchmark_block(ecs_report))
    elif BENCH_START in text:
        raise ValueError(f"missing {ECS_REPORT_REL.as_posix()}")
    return text


def sync_or_check(root: Path, check: bool, update_readme: bool, skip_probes: bool = False) -> int:
    data = load_maturity(root)
    counts: dict[str, int] | None = None
    if not skip_probes:
        counts, probe_failures = verify_status_probes(root, data)
        if probe_failures:
            for item in probe_failures:
                print(item, file=sys.stderr)
            print(f"FAIL STATUS TABLE | {len(probe_failures)} probe checks failed.", file=sys.stderr)
            return 1

    report_path = root / ECS_REPORT_REL
    ecs_report = json.loads(report_path.read_text(encoding="utf-8")) if report_path.is_file() else None

    drifts: list[str] = []
    for rel_svg in LEGACY_SVGS:
        svg_path = root / rel_svg
        if svg_path.exists():
            if check:
                drifts.append(f"Legacy radar SVG must be removed: {rel_svg}")
            else:
                svg_path.unlink()
                print(f"Removed legacy radar SVG: {rel_svg}")

    if update_readme or check:
        readme_path = root / README_REL
        if not readme_path.is_file():
            drifts.append(f"Missing {README_REL.as_posix()}")
        else:
            current_readme = readme_path.read_text(encoding="utf-8")
            try:
                expected_readme = compute_expected_readme(current_readme, data, ecs_report)
            except ValueError as exc:
                if check:
                    drifts.append(f"{README_REL.as_posix()}: {exc}")
                else:
                    raise
            else:
                if check:
                    if current_readme != expected_readme:
                        drifts.append(f"Out-of-date generated table in {README_REL.as_posix()}")
                elif current_readme != expected_readme:
                    readme_path.write_text(expected_readme, encoding="utf-8")
                    print(f"Updated generated tables in {README_REL.as_posix()}")
                else:
                    print(f"{README_REL.as_posix()} already up to date")

    if check:
        if drifts:
            for item in drifts:
                print(f"DRIFT: {item}", file=sys.stderr)
            print("Run `python3 scripts/update_status_charts.py` to refresh the generated README tables.", file=sys.stderr)
            return 1
        if counts is not None:
            probe_note = (
                f"{counts['subsystems']} subsystems "
                f"({counts['ci_verified']} CI verified, {counts['measured_manually']} Measured manually, "
                f"{counts['experimental']} Experimental) | "
                f"{counts['evidence_links']} evidence links, {counts['exec_anchors']} test/CI gates, "
                f"{counts['symbol_checks']} symbols, {counts['bench_reports']} benches, {counts['struct_files']} files"
            )
        else:
            probe_note = "probes skipped"
        print(f"PASS STATUS TABLE | {README_REL.as_posix()} matches {MATURITY_REL.as_posix()} ({probe_note}).")
        if ecs_report:
            measured = ecs_report["git_commit"]
            newer = commits_since(root, measured, "packages/ecs")
            if newer is None:
                print(f"WARN BENCH | cannot count commits since {measured[:8]}: not in this clone")
            elif newer:
                print(f"WARN BENCH | {newer} commits touched packages/ecs since {ECS_REPORT_REL.as_posix()} was measured.")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify subsystem status evidence and sync README.md Status table.")
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root directory")
    parser.add_argument("--check", action="store_true", help="Verify probes and README Status table with zero drift")
    parser.add_argument("--update-readme", action="store_true", help="Update README.md Status table (enabled by default)")
    parser.add_argument("--skip-probes", action="store_true", help="Skip live repo probes (isolated fixture tests only)")
    args = parser.parse_args(argv)

    try:
        return sync_or_check(
            args.root.resolve(),
            check=args.check,
            update_readme=True,
            skip_probes=args.skip_probes,
        )
    except (OSError, ValueError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
