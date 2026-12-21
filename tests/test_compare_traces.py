#!/usr/bin/env python3
"""Unit tests for scripts/compare_traces.py."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts" / "compare_traces.py"
sys.path.insert(0, str(ROOT / "scripts"))

import compare_traces as ct  # noqa: E402


class CompareTracesTests(unittest.TestCase):
    def _run_cli(self, before_obj: dict, after_obj: dict, *extra_args: str) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as tmp:
            b_path = Path(tmp) / "before.json"
            a_path = Path(tmp) / "after.json"
            b_path.write_text(json.dumps(before_obj), encoding="utf-8")
            a_path.write_text(json.dumps(after_obj), encoding="utf-8")
            return subprocess.run(
                [sys.executable, str(SCRIPT), str(b_path), str(a_path), *extra_args],
                capture_output=True,
                text=True,
                check=False,
            )

    def test_improvements_and_within_threshold_pass(self) -> None:
        before = {
            "metrics": {"mean_ms": 4.0, "p50_ms": 3.8, "p95_ms": 4.6, "p99_ms": 5.0, "vram_used_mib": 120.0},
            "passes": {"HiZCull": 200.0, "Sirius": 900.0},
            "scopes": {"physics_step": {"mean_ms": 0.50}},
        }
        after = {
            "metrics": {"mean_ms": 3.6, "p50_ms": 3.8, "p95_ms": 4.78, "p99_ms": 5.2, "vram_used_mib": 118.0},
            "passes": {"HiZCull": 180.0, "Sirius": 936.0},
            "scopes": {"physics_step": {"mean_ms": 0.45}},
        }
        res = self._run_cli(before, after, "--max-regression-pct", "5.0")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("| metric | before | after | delta | pct | status |", res.stdout)
        self.assertIn("IMPROVED", res.stdout)
        self.assertIn("-> PASS", res.stdout)
        self.assertNotIn("REGRESSION", res.stdout)

    def test_regression_above_threshold_fails(self) -> None:
        before = {"mean_ms": 4.0, "p99_ms": 5.0, "vram_used_mib": 100.0}
        after = {"mean_ms": 4.1, "p99_ms": 5.5, "vram_used_mib": 100.0}
        res = self._run_cli(before, after, "--max-regression-pct", "5.0")
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        self.assertIn("p99_ms", res.stdout)
        self.assertIn("REGRESSION", res.stdout)
        self.assertIn("-> FAIL", res.stdout)

    def test_regression_below_threshold_passes(self) -> None:
        before = {"mean_ms": 10.0, "p95_ms": 12.0}
        after = {"mean_ms": 10.49, "p95_ms": 12.6}
        res = self._run_cli(before, after, "--max-regression-pct", "5.0")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertIn("OK", res.stdout)
        self.assertNotIn("REGRESSION", res.stdout)

    def test_missing_and_added_keys(self) -> None:
        before = {"mean_ms": 4.0, "legacy_pass_us": 50.0}
        after = {"mean_ms": 4.0, "new_pass_us": 25.0}
        res = self._run_cli(before, after, "--json")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        data = json.loads(res.stdout)
        by_key = {m["metric"]: m for m in data["metrics"]}
        self.assertEqual(by_key["legacy_pass_us"]["status"], "REMOVED")
        self.assertIsNone(by_key["legacy_pass_us"]["after"])
        self.assertEqual(by_key["new_pass_us"]["status"], "ADDED")
        self.assertIsNone(by_key["new_pass_us"]["before"])
        self.assertEqual(data["summary"]["added"], 1)
        self.assertEqual(data["summary"]["removed"], 1)

    def test_zero_baseline_safety(self) -> None:
        before = {"size_fails": 0, "warnings": 0, "avg_gpu_fps": 0.0}
        after = {"size_fails": 0, "warnings": 2, "avg_gpu_fps": 60.0}
        res = self._run_cli(before, after, "--json")
        self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
        data = json.loads(res.stdout)
        by_key = {m["metric"]: m for m in data["metrics"]}
        self.assertEqual(by_key["size_fails"]["status"], "OK")
        self.assertEqual(by_key["size_fails"]["pct"], 0.0)
        self.assertEqual(by_key["warnings"]["status"], "REGRESSION")
        self.assertIsNone(by_key["warnings"]["pct"])
        self.assertEqual(by_key["avg_gpu_fps"]["status"], "IMPROVED")
        self.assertIsNone(by_key["avg_gpu_fps"]["pct"])

    def test_higher_is_better_fps_regression(self) -> None:
        before = {"avg_gpu_fps": 100.0}
        after = {"avg_gpu_fps": 90.0}
        res = self._run_cli(before, after, "--max-regression-pct", "5.0", "--json")
        self.assertEqual(res.returncode, 1)
        data = json.loads(res.stdout)
        self.assertFalse(data["passed"])
        self.assertEqual(data["metrics"][0]["direction"], "higher_is_better")
        self.assertEqual(data["metrics"][0]["status"], "REGRESSION")

    def test_benchmarks_and_named_passes_list_shapes(self) -> None:
        before = {
            "schema_version": 2,
            "git_dirty": False,
            "benchmarks": [
                {
                    "id": "01_simple_insert",
                    "results": {"malphas": {"median_us": 180.0, "p95_us": 250.0, "trials_us": [170.0, 180.0]}},
                }
            ],
            "passes": [{"name": "VisRaster", "ms": 1.2}, {"name": "ResolveUI", "ms": 0.8}],
        }
        after = {
            "schema_version": 2,
            "git_dirty": True,
            "benchmarks": [
                {
                    "id": "01_simple_insert",
                    "results": {"malphas": {"median_us": 162.0, "p95_us": 240.0, "trials_us": [160.0, 162.0]}},
                }
            ],
            "passes": [{"name": "VisRaster", "ms": 1.1}, {"name": "ResolveUI", "ms": 0.8}],
        }
        res = self._run_cli(before, after, "--json")
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        data = json.loads(res.stdout)
        keys = {m["metric"] for m in data["metrics"]}
        self.assertIn("benchmarks.01_simple_insert.malphas.median_us", keys)
        self.assertIn("passes.VisRaster", keys)
        self.assertNotIn("schema_version", keys)
        self.assertNotIn("git_dirty", keys)
        self.assertTrue(data["passed"])

    def test_compare_flag_alias(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            b_path = Path(tmp) / "b.json"
            a_path = Path(tmp) / "a.json"
            b_path.write_text(json.dumps({"mean_ms": 2.0}), encoding="utf-8")
            a_path.write_text(json.dumps({"mean_ms": 1.8}), encoding="utf-8")
            res = subprocess.run(
                [sys.executable, str(SCRIPT), "--compare", str(b_path), str(a_path)],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("IMPROVED", res.stdout)

    def test_extract_ignores_non_finite_and_booleans(self) -> None:
        metrics = ct.extract_metrics({"ok": True, "count": 4, "nan_val": float("nan")})
        self.assertEqual(metrics, {"count": 4.0})


if __name__ == "__main__":
    unittest.main()
