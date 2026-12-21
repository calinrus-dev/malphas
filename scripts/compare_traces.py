#!/usr/bin/env python3
"""Compare Malphas trace or benchmark JSON files and flag regressions.

Supports:
- Workbench/PAL frame-time and GPU-pass JSON traces (`metrics`, `passes`, `scopes`,
  `p50`/`p95`/`p99`/`mean_ms`, `vram_used_mib`)
- Malphas benchmark suite JSON files (`benchmarks` list, `medians` list)
- Generic flat or nested numeric dicts (such as hygiene metrics JSON)
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from dataclasses import dataclass
from pathlib import Path
from typing import Any

SKIP_CONTAINER_KEYS: frozenset[str] = frozenset({
    "hardware",
    "toolchains",
    "config",
    "sha256",
    "checksum_verification",
    "round_orders",
    "metadata",
    "env",
    "samples",
    "trials_us",
    "trial_checksums",
    "paired_wins",
})

SKIP_SCALAR_KEYS: frozenset[str] = frozenset({
    "schema_version",
    "seed",
    "trials",
    "trial",
    "rt_enabled",
    "checksum",
    "checksum_max_rel_diff",
    "pid",
    "tid",
})

HIGHER_IS_BETTER_TOKENS: frozenset[str] = frozenset({
    "fps",
    "throughput",
    "speedup",
    "bandwidth",
    "qps",
    "hit_rate",
})

HIGHER_IS_BETTER_SUFFIXES: tuple[str, ...] = (
    "_fps",
    "_per_sec",
    "_per_s",
    "_hz",
    "_qps",
    "_ops",
    "_hit_rate",
)


@dataclass(frozen=True)
class MetricDelta:
    metric: str
    direction: str
    before: float | None
    after: float | None
    delta: float | None
    pct: float | None
    status: str

    def to_dict(self) -> dict[str, Any]:
        return {
            "metric": self.metric,
            "direction": self.direction,
            "before": self.before,
            "after": self.after,
            "delta": self.delta,
            "pct": round(self.pct, 4) if self.pct is not None else None,
            "status": self.status,
        }


def _is_metric_number(value: Any) -> bool:
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(float(value))


def is_higher_is_better(metric: str) -> bool:
    leaf = metric.rsplit(".", 1)[-1].lower()
    if leaf in HIGHER_IS_BETTER_TOKENS:
        return True
    if leaf.startswith("speedup_"):
        return True
    if any(leaf.endswith(sfx) for sfx in HIGHER_IS_BETTER_SUFFIXES):
        return True
    parts = set(leaf.split("_"))
    return bool(parts & {"fps", "throughput", "speedup"})


def _insert_metric(out: dict[str, float], key: str, value: float) -> None:
    out[key] = float(value)


def _extract_named_list(out: dict[str, float], prefix: str, items: list[Any]) -> None:
    for idx, item in enumerate(items):
        if not isinstance(item, dict):
            continue
        name = item.get("name") or item.get("id") or item.get("label") or str(idx)
        base = f"{prefix}.{name}"
        numeric_fields = {
            k: float(v)
            for k, v in item.items()
            if k not in SKIP_SCALAR_KEYS and _is_metric_number(v)
        }
        if len(numeric_fields) == 1:
            only_key, only_val = next(iter(numeric_fields.items()))
            if only_key in {"value", "duration_ms", "duration_us", "ms", "us"}:
                _insert_metric(out, base, only_val)
                continue
        for k, v in numeric_fields.items():
            _insert_metric(out, f"{base}.{k}", v)
        for k, v in item.items():
            if isinstance(v, dict) and k not in SKIP_CONTAINER_KEYS:
                _flatten_dict(out, v, f"{base}.{k}")


def _extract_benchmarks_list(out: dict[str, float], items: list[Any]) -> None:
    for idx, entry in enumerate(items):
        if not isinstance(entry, dict):
            continue
        bench_id = str(entry.get("id") or entry.get("name") or idx)
        results = entry.get("results")
        if isinstance(results, dict):
            for engine, metrics in results.items():
                if isinstance(metrics, dict):
                    _flatten_dict(out, metrics, f"benchmarks.{bench_id}.{engine}")
        for k, v in entry.items():
            if k in SKIP_SCALAR_KEYS or k in SKIP_CONTAINER_KEYS or k == "results":
                continue
            if _is_metric_number(v):
                _insert_metric(out, f"benchmarks.{bench_id}.{k}", float(v))


def _extract_medians_list(out: dict[str, float], items: list[Any]) -> None:
    for idx, entry in enumerate(items):
        if not isinstance(entry, dict):
            continue
        scene_id = str(entry.get("scene_id") or entry.get("scene") or idx)
        label = str(entry.get("label") or entry.get("camera") or idx)
        tier = "rt" if entry.get("rt_enabled") else "sdf"
        prefix = f"medians.{scene_id}.{label}.{tier}"
        for k, v in entry.items():
            if k in SKIP_SCALAR_KEYS or not _is_metric_number(v):
                continue
            _insert_metric(out, f"{prefix}.{k}", float(v))


def _flatten_dict(out: dict[str, float], obj: dict[str, Any], prefix: str = "") -> None:
    for key, val in obj.items():
        if key in SKIP_CONTAINER_KEYS:
            continue
        if isinstance(val, dict):
            if prefix == "" and key == "metrics":
                for mk, mv in val.items():
                    if mk in SKIP_CONTAINER_KEYS or mk in SKIP_SCALAR_KEYS:
                        continue
                    target = mk if mk not in out else f"metrics.{mk}"
                    if _is_metric_number(mv):
                        _insert_metric(out, target, float(mv))
                    elif isinstance(mv, dict):
                        _flatten_dict(out, mv, target)
                    elif isinstance(mv, list):
                        _extract_named_list(out, target, mv)
            else:
                next_prefix = f"{prefix}.{key}" if prefix else key
                _flatten_dict(out, val, next_prefix)
        elif isinstance(val, list):
            if prefix == "" and key == "benchmarks":
                _extract_benchmarks_list(out, val)
            elif prefix == "" and key == "medians":
                _extract_medians_list(out, val)
            elif key in {"passes", "scopes", "metrics"} or (val and isinstance(val[0], dict)):
                next_prefix = f"{prefix}.{key}" if prefix else key
                _extract_named_list(out, next_prefix, val)
        elif _is_metric_number(val):
            if key in SKIP_SCALAR_KEYS:
                continue
            full_key = f"{prefix}.{key}" if prefix else key
            _insert_metric(out, full_key, float(val))


def extract_metrics(payload: Any) -> dict[str, float]:
    """Extracts a flat mapping of dotted metric names to finite float values."""
    out: dict[str, float] = {}
    if isinstance(payload, dict):
        _flatten_dict(out, payload, "")
    elif isinstance(payload, list):
        _extract_named_list(out, "items", payload)
    else:
        raise ValueError("Top-level JSON value must be an object or array of objects")
    return out


def compare_metrics(
    before_metrics: dict[str, float],
    after_metrics: dict[str, float],
    *,
    max_regression_pct: float = 5.0,
) -> list[MetricDelta]:
    """Compares two extracted metric dictionaries and classifies each key."""
    all_keys = sorted(set(before_metrics.keys()) | set(after_metrics.keys()))
    rows: list[MetricDelta] = []
    eps = 1e-9

    for key in all_keys:
        higher = is_higher_is_better(key)
        direction = "higher_is_better" if higher else "lower_is_better"
        in_before = key in before_metrics
        in_after = key in after_metrics

        if not in_before:
            rows.append(MetricDelta(key, direction, None, after_metrics[key], None, None, "ADDED"))
            continue
        if not in_after:
            rows.append(MetricDelta(key, direction, before_metrics[key], None, None, None, "REMOVED"))
            continue

        b_val = before_metrics[key]
        a_val = after_metrics[key]
        delta = a_val - b_val

        if abs(b_val) <= eps:
            if abs(a_val) <= eps:
                rows.append(MetricDelta(key, direction, b_val, a_val, 0.0, 0.0, "OK"))
            else:
                regressed = (delta < 0.0) if higher else (delta > 0.0)
                status = "REGRESSION" if regressed else "IMPROVED"
                rows.append(MetricDelta(key, direction, b_val, a_val, delta, None, status))
            continue

        pct = (delta / abs(b_val)) * 100.0
        reg_pct = -pct if higher else pct
        if reg_pct > max_regression_pct + eps:
            status = "REGRESSION"
        elif reg_pct < -eps:
            status = "IMPROVED"
        else:
            status = "OK"
        rows.append(MetricDelta(key, direction, b_val, a_val, delta, pct, status))

    return rows


def summarize_deltas(rows: list[MetricDelta]) -> dict[str, int]:
    compared = sum(1 for r in rows if r.status not in {"ADDED", "REMOVED"})
    improved = sum(1 for r in rows if r.status == "IMPROVED")
    ok = sum(1 for r in rows if r.status == "OK")
    regressions = sum(1 for r in rows if r.status == "REGRESSION")
    added = sum(1 for r in rows if r.status == "ADDED")
    removed = sum(1 for r in rows if r.status == "REMOVED")
    return {
        "compared": compared,
        "improved": improved,
        "ok": ok,
        "regressions": regressions,
        "added": added,
        "removed": removed,
    }


def _fmt_num(val: float | None, *, signed: bool = False) -> str:
    if val is None:
        return "-"
    if abs(val) < 1e-12:
        val = 0.0
    if val == int(val) and abs(val) < 1e12:
        return f"{int(val):+d}" if signed and val != 0 else f"{int(val)}"
    return f"{val:+.3f}" if signed else f"{val:.3f}"


def _fmt_pct(pct: float | None) -> str:
    if pct is None:
        return "N/A"
    if abs(pct) < 1e-9:
        return "0.00%"
    return f"{pct:+.2f}%"


def render_markdown_table(rows: list[MetricDelta], *, max_regression_pct: float) -> str:
    lines = [
        "| metric | before | after | delta | pct | status |",
        "| --- | ---: | ---: | ---: | ---: | --- |",
    ]
    for r in rows:
        lines.append(
            f"| {r.metric} | {_fmt_num(r.before)} | {_fmt_num(r.after)} | "
            f"{_fmt_num(r.delta, signed=True)} | {_fmt_pct(r.pct)} | {r.status} |"
        )
    summary = summarize_deltas(rows)
    verdict = "PASS" if summary["regressions"] == 0 else "FAIL"
    lines.append(
        f"\nSummary: compared={summary['compared']} improved={summary['improved']} "
        f"ok={summary['ok']} regressions={summary['regressions']} "
        f"added={summary['added']} removed={summary['removed']} "
        f"(max_regression_pct={max_regression_pct:.2f}%) -> {verdict}"
    )
    return "\n".join(lines)


def _load_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError as exc:
        raise ValueError(f"File not found: {path}") from exc
    except json.JSONDecodeError as exc:
        raise ValueError(f"Invalid JSON in {path}: {exc}") from exc


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Compare Malphas trace/benchmark JSON files and flag regressions."
    )
    parser.add_argument("before", nargs="?", type=Path, help="Baseline JSON trace/benchmark file")
    parser.add_argument("after", nargs="?", type=Path, help="Candidate JSON trace/benchmark file")
    parser.add_argument(
        "--compare",
        nargs=2,
        metavar=("BEFORE", "AFTER"),
        type=Path,
        default=None,
        help="Optional explicit flag form for baseline and candidate JSON files",
    )
    parser.add_argument(
        "--max-regression-pct",
        type=float,
        default=5.0,
        help="Maximum allowed regression percentage before failing with exit code 1 (default: 5.0)",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        dest="emit_json",
        help="Emit machine-readable JSON output instead of a markdown table",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    if args.max_regression_pct < 0.0 or not math.isfinite(args.max_regression_pct):
        parser.error("--max-regression-pct must be a finite non-negative number")

    if args.compare is not None:
        before_path, after_path = args.compare
    elif args.before is not None and args.after is not None:
        before_path, after_path = args.before, args.after
    else:
        parser.error("Provide <before.json> <after.json> (or --compare <before.json> <after.json>)")

    try:
        before_data = _load_json(before_path)
        after_data = _load_json(after_path)
        before_metrics = extract_metrics(before_data)
        after_metrics = extract_metrics(after_data)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    rows = compare_metrics(
        before_metrics,
        after_metrics,
        max_regression_pct=args.max_regression_pct,
    )
    summary = summarize_deltas(rows)
    passed = summary["regressions"] == 0

    if args.emit_json:
        payload = {
            "before": str(before_path),
            "after": str(after_path),
            "max_regression_pct": args.max_regression_pct,
            "passed": passed,
            "summary": summary,
            "metrics": [r.to_dict() for r in rows],
        }
        print(json.dumps(payload, indent=2))
    else:
        print(render_markdown_table(rows, max_regression_pct=args.max_regression_pct))

    return 0 if passed else 1


if __name__ == "__main__":
    raise SystemExit(main())
