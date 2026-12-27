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
                "net": {"R": 0.0, "Q": 8.75, "gap": 8.75, "symbols": 25, "prod_symbols": 0},
                "physics": {"R": 7.5, "Q": 8.0, "gap": 0.5, "symbols": 400, "prod_symbols": 350},
            },
        }
        same_r = copy.deepcopy(baseline)
        raised_r = copy.deepcopy(baseline)
        raised_r["pillars"]["net"]["R"] = 1.5
        raised_r["pillars"]["net"]["gap"] = 7.25

        with mock.patch.object(subprocess, "check_output", return_value="65\t0\tpackages/net/link.mojo\n"):
            errors = audit_engine.check_cathedral_gate(ROOT, "HEAD~1", same_r, baseline)
            self.assertEqual(len(errors), 1, errors)
            self.assertIn("CATH-001 net", errors[0])
            self.assertEqual(audit_engine.check_cathedral_gate(ROOT, "HEAD~1", raised_r, baseline), [])

        with mock.patch.object(subprocess, "check_output", return_value="40\t0\tpackages/net/link.mojo\n"):
            self.assertEqual(audit_engine.check_cathedral_gate(ROOT, "HEAD~1", same_r, baseline), [])

        with mock.patch.object(subprocess, "check_output", return_value="120\t0\tpackages/physics/world.mojo\n"):
            self.assertEqual(audit_engine.check_cathedral_gate(ROOT, "HEAD~1", same_r, baseline), [])

    def test_baseline_file_matches_repository(self):
        baseline_file = ROOT / audit_engine.BASELINE_PATH
        self.assertTrue(baseline_file.is_file(), f"Missing {baseline_file}")
        baseline = json.loads(baseline_file.read_text(encoding="utf-8"))
        current = audit_engine.collect_audit(ROOT)
        self.assertEqual(audit_engine.check_against_baseline(current, baseline), [])


if __name__ == "__main__":
    unittest.main()
