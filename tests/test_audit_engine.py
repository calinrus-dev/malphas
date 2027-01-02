"""Contract tests for scripts/audit_engine.py determinism, ratchets, and CATH-001."""

import copy
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

import audit_engine  # noqa: E402


class AuditEngineTest(unittest.TestCase):
    def test_audit_is_byte_deterministic(self):
        first = audit_engine.collect_audit(ROOT)
        second = audit_engine.collect_audit(ROOT)
        self.assertEqual(
            json.dumps(first, indent=2, sort_keys=True),
            json.dumps(second, indent=2, sort_keys=True),
        )
        self.assertEqual(
            audit_engine.format_markdown(first),
            audit_engine.format_markdown(second),
        )

    def test_every_ratcheted_metric_rejects_regression(self):
        baseline = audit_engine.collect_audit(ROOT)
        self.assertEqual(audit_engine.check_against_baseline(baseline, baseline), [])

        for key in audit_engine.LOWER_IS_BETTER:
            with self.subTest(lower_is_better=key):
                regressed = copy.deepcopy(baseline)
                regressed["metrics"][key] += 1
                errors = audit_engine.check_against_baseline(regressed, baseline)
                self.assertEqual(len(errors), 1, errors)
                self.assertIn(key, errors[0])

                improved = copy.deepcopy(baseline)
                improved["metrics"][key] = max(0, improved["metrics"][key] - 1)
                self.assertEqual(audit_engine.check_against_baseline(improved, baseline), [])

        for key in audit_engine.HIGHER_IS_BETTER:
            with self.subTest(higher_is_better=key):
                regressed = copy.deepcopy(baseline)
                regressed["metrics"][key] -= 1
                errors = audit_engine.check_against_baseline(regressed, baseline)
                self.assertEqual(len(errors), 1, errors)
                self.assertIn(key, errors[0])

                improved = copy.deepcopy(baseline)
                improved["metrics"][key] += 1
                self.assertEqual(audit_engine.check_against_baseline(improved, baseline), [])

    def test_cathedral_gate_blocks_unconnected_expansion(self):
        baseline = {
            "schema": 1,
            "metrics": {},
            "pillars": {
                "procgen": {"R": 0.0, "rigor": 8.75, "gap": 8.75, "symbols": 19, "prod_symbols": 0},
                "physics": {"R": 7.5, "rigor": 8.0, "gap": 0.5, "symbols": 400, "prod_symbols": 350},
            },
        }
        same_r = copy.deepcopy(baseline)
        raised_r = copy.deepcopy(baseline)
        raised_r["pillars"]["procgen"]["R"] = 1.5
        raised_r["pillars"]["procgen"]["gap"] = 7.25

        with mock.patch.object(subprocess, "check_output", return_value="65\t0\tpackages/procgen/noise.mojo\n"):
            errors = audit_engine.check_cathedral_gate(ROOT, "HEAD~1", same_r, baseline)
            self.assertEqual(len(errors), 1, errors)
            self.assertIn("CATH-001 procgen", errors[0])
            self.assertEqual(audit_engine.check_cathedral_gate(ROOT, "HEAD~1", raised_r, baseline), [])

        with mock.patch.object(subprocess, "check_output", return_value="40\t0\tpackages/procgen/noise.mojo\n"):
            self.assertEqual(audit_engine.check_cathedral_gate(ROOT, "HEAD~1", same_r, baseline), [])

        with mock.patch.object(subprocess, "check_output", return_value="120\t0\tpackages/physics/world.mojo\n"):
            self.assertEqual(audit_engine.check_cathedral_gate(ROOT, "HEAD~1", same_r, baseline), [])

    def test_baseline_file_matches_repository(self):
        baseline_file = ROOT / audit_engine.BASELINE_PATH
        self.assertTrue(baseline_file.is_file(), f"Missing {baseline_file}")
        baseline = json.loads(baseline_file.read_text(encoding="utf-8"))
        current = audit_engine.collect_audit(ROOT)
        self.assertEqual(audit_engine.check_against_baseline(current, baseline), [])

    def test_base_with_the_former_rigor_key_keeps_the_ratchet(self):
        """A base committed when `rigor` was called `Q` loads under the new name and still rejects regressions."""
        current = audit_engine.collect_audit(ROOT)
        former = copy.deepcopy(current)
        for scores in former["pillars"].values():
            scores["Q"] = scores.pop("rigor")
        shown = subprocess.CompletedProcess([], 0, stdout=json.dumps(former))
        with mock.patch.object(subprocess, "run", return_value=shown):
            base = audit_engine.load_baseline_from_ref(ROOT, "origin/main")
        self.assertEqual(base, current)

        worse = copy.deepcopy(current)
        worse["metrics"]["unused_symbols"] += 1
        worse["pillars"]["physics"]["R"] -= 1.0
        errors = audit_engine.check_baseline_integrity(current, worse, base, set(), ROOT, {})
        self.assertEqual(len(errors), 2, errors)

    def test_pillar_of_a_retired_package_leaves_the_baseline(self):
        current = audit_engine.collect_audit(ROOT)
        base = copy.deepcopy(current)
        base["pillars"]["retired"] = {"R": 0.0, "rigor": 8.75, "gap": 8.75, "symbols": 25, "prod_symbols": 0}
        for dirs, count in ((("packages/retired",), 0), (("packages/retired", "packages/ecs"), 1)):
            with self.subTest(dirs=dirs):
                errors = audit_engine.check_baseline_integrity(current, current, base, set(), ROOT, {"retired": dirs})
                self.assertEqual(len(errors), count, errors)
        self.assertIn("packages/ecs remains", errors[0])

    def test_pillar_folders_come_from_the_base(self):
        dirs = audit_engine.load_pillar_dirs_from_ref(ROOT, "HEAD")
        self.assertEqual(dirs["animation"], ("packages/animation", "modules/anim_runtime"))

    def test_base_ratchet_blocks_self_certified_baseline_inflation(self):
        """A PR cannot hide a metric regression by inflating scripts/audit_baseline.json in HEAD."""
        base_audit = {
            "schema": 1,
            "metrics": {
                **{k: (10 if k in audit_engine.LOWER_IS_BETTER else 50) for k in (*audit_engine.LOWER_IS_BETTER, *audit_engine.HIGHER_IS_BETTER)},
                "total_mojo_suites": 80,
            },
            "pillars": {
                "physics": {"R": 7.9, "rigor": 8.0, "gap": 0.1, "symbols": 400, "prod_symbols": 350},
            },
        }
        regressed_audit = copy.deepcopy(base_audit)
        regressed_audit["metrics"]["demo_only_symbols"] = 14

        identity = ("-c", "user.name=test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false")
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            bpath = repo / audit_engine.BASELINE_PATH
            bpath.parent.mkdir(parents=True)
            bpath.write_text(json.dumps(base_audit), encoding="utf-8")
            subprocess.run(["git", *identity, "init", "-q"], cwd=repo, check=True)
            subprocess.run(["git", *identity, "add", "."], cwd=repo, check=True)
            subprocess.run(["git", *identity, "commit", "-qm", "base"], cwd=repo, check=True)

            # PR inflates its own audit_baseline.json to match the regressed metric (single-PR bypass).
            bpath.write_text(json.dumps(regressed_audit), encoding="utf-8")
            subprocess.run(["git", *identity, "commit", "-qam", "inflate baseline"], cwd=repo, check=True)

            with mock.patch.object(audit_engine, "collect_audit", return_value=regressed_audit):
                rc_fail = audit_engine.main(["--root", str(repo), "--check", "--base", "HEAD~1"])
                self.assertEqual(rc_fail, 1)

                with mock.patch.dict(
                    audit_engine.os.environ,
                    {"TEST_PR_BODY": "Audit-regression: demo_only_symbols removed fake DAG revealing 4 schedule symbols\n"},
                ):
                    rc_ok = audit_engine.main(
                        ["--root", str(repo), "--check", "--base", "HEAD~1", "--pr-body-env", "TEST_PR_BODY"]
                    )
                    self.assertEqual(rc_ok, 0)

            # Two-PR sandbagging: PR inflates audit_baseline.json WITHOUT regressing current code.
            with mock.patch.object(audit_engine, "collect_audit", return_value=base_audit):
                rc_sandbag = audit_engine.main(["--root", str(repo), "--check", "--base", "HEAD~1"])
                self.assertEqual(rc_sandbag, 1)

            # Lowering pillar R in baseline JSON must fail integrity check.
            lowered_r = copy.deepcopy(base_audit)
            lowered_r["pillars"]["physics"]["R"] = 5.0
            bpath.write_text(json.dumps(lowered_r), encoding="utf-8")
            with mock.patch.object(audit_engine, "collect_audit", return_value=base_audit):
                self.assertEqual(audit_engine.main(["--root", str(repo), "--check", "--base", "HEAD~1"]), 1)

            # Deleting a metric key or pillar from baseline JSON must fail integrity check.
            dropped_key = copy.deepcopy(base_audit)
            del dropped_key["metrics"]["demo_only_symbols"]
            bpath.write_text(json.dumps(dropped_key), encoding="utf-8")
            with mock.patch.object(audit_engine, "collect_audit", return_value=base_audit):
                self.assertEqual(audit_engine.main(["--root", str(repo), "--check", "--base", "HEAD~1"]), 1)

            dropped_pillar = copy.deepcopy(base_audit)
            del dropped_pillar["pillars"]["physics"]
            bpath.write_text(json.dumps(dropped_pillar), encoding="utf-8")
            with mock.patch.object(audit_engine, "collect_audit", return_value=base_audit):
                self.assertEqual(audit_engine.main(["--root", str(repo), "--check", "--base", "HEAD~1"]), 1)


if __name__ == "__main__":
    unittest.main()
