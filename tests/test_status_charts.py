"""Tests for scripts/update_status_charts.py and docs/maturity.json."""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "update_status_charts.py"

sys.path.insert(0, str(ROOT / "scripts"))
import update_status_charts as status_mod


class StatusTableTests(unittest.TestCase):
    def test_live_repo_check_and_probes_pass(self) -> None:
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--root", str(ROOT), "--check"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, msg=result.stdout + result.stderr)
        self.assertIn("PASS STATUS TABLE", result.stdout)
        self.assertIn("subsystems", result.stdout)
        self.assertIn("test/CI gates", result.stdout)

    def test_no_legacy_radar_svgs_or_percentage_scores(self) -> None:
        for rel in status_mod.LEGACY_SVGS:
            self.assertFalse((ROOT / rel).exists(), f"Legacy radar SVG should be removed: {rel}")

        data = status_mod.load_maturity(ROOT)
        self.assertNotIn("charts", data)
        table = status_mod.render_status_table_block(data)
        self.assertIn("| Subsystem | Status | Verified Evidence | Known Limit |", table)
        for item in data["subsystems"]:
            self.assertIn(item["status"], status_mod.VALID_STATUS_SET)
            self.assertNotIn("%", item["status"])
            self.assertNotIn("%", item["subsystem"])
            self.assertTrue(item["evidence"])
            self.assertTrue(item["known_limit"])

    def test_determinism_drift_and_schema_validation_in_temp_workspace(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            (work / "docs" / "assets").mkdir(parents=True)
            shutil.copy2(ROOT / "docs" / "maturity.json", work / "docs" / "maturity.json")
            (work / "README.md").write_text(
                "# Demo\n\n"
                f"{status_mod.TABLE_START}\nstale\n{status_mod.TABLE_END}\n",
                encoding="utf-8",
            )

            fail_before = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check", "--skip-probes"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(fail_before.returncode, 0)
            self.assertIn("DRIFT:", fail_before.stderr)

            gen_first = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--update-readme", "--skip-probes"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(gen_first.returncode, 0, msg=gen_first.stdout + gen_first.stderr)
            snap_readme = (work / "README.md").read_text(encoding="utf-8")

            gen_second = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--skip-probes"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(gen_second.returncode, 0, msg=gen_second.stdout + gen_second.stderr)
            self.assertEqual(snap_readme, (work / "README.md").read_text(encoding="utf-8"))

            # Stale legacy radar SVG must fail --check
            stale_svg = work / "docs" / "assets" / "radar_engine.svg"
            stale_svg.write_text("<svg/>", encoding="utf-8")
            bad_svg = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check", "--skip-probes"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(bad_svg.returncode, 0)
            self.assertIn("Legacy radar SVG", bad_svg.stderr)
            stale_svg.unlink()

            # CI verified without executable check must fail schema validation
            maturity = json.loads((work / "docs/maturity.json").read_text(encoding="utf-8"))
            maturity["subsystems"][0]["status"] = "CI verified"
            maturity["subsystems"][0]["checks"] = {"file_exists": ["README.md"]}
            (work / "docs/maturity.json").write_text(json.dumps(maturity, indent=2), encoding="utf-8")
            bad_exec = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check", "--skip-probes"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(bad_exec.returncode, 0)
            self.assertIn("executable anchor", bad_exec.stderr)

            # Non-closed status (e.g. percentage or old status name) must fail schema validation
            maturity["subsystems"][0]["status"] = "95%"
            (work / "docs/maturity.json").write_text(json.dumps(maturity, indent=2), encoding="utf-8")
            bad_status = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check", "--skip-probes"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(bad_status.returncode, 0)
            self.assertIn("invalid status", bad_status.stderr)

            # Legacy radar `charts` schema must be rejected
            (work / "docs/maturity.json").write_text(json.dumps({"charts": []}), encoding="utf-8")
            bad_legacy_schema = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check", "--skip-probes"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(bad_legacy_schema.returncode, 0)
            self.assertIn("legacy 'charts' radar schema", bad_legacy_schema.stderr)

            # Legacy README radar markers must be rejected
            shutil.copy2(ROOT / "docs" / "maturity.json", work / "docs" / "maturity.json")
            (work / "README.md").write_text(
                "# Demo\n<!-- AUTO:RADAR_CHARTS:START -->\n<!-- AUTO:RADAR_CHARTS:END -->\n"
                f"{status_mod.TABLE_START}\n{status_mod.TABLE_END}\n",
                encoding="utf-8",
            )
            bad_marker = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check", "--skip-probes"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(bad_marker.returncode, 0)
            self.assertIn("Legacy radar/maturity marker", bad_marker.stderr)

    def test_failed_probe_rejects_missing_evidence_or_checks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            (work / "docs").mkdir(parents=True)
            (work / "README.md").write_text(
                f"# Demo\n\n{status_mod.TABLE_START}\n{status_mod.TABLE_END}\n",
                encoding="utf-8",
            )
            sample = {
                "release": "0.2.0-dev",
                "subsystems": [
                    {
                        "id": "demo",
                        "subsystem": "Demo Subsystem",
                        "status": "Measured manually",
                        "evidence": [{"label": "missing", "path": "docs/missing.md"}],
                        "known_limit": "Fixture limit.",
                        "checks": {"file_exists": ["does/not/exist.mojo"]},
                    }
                ],
            }
            (work / "docs/maturity.json").write_text(json.dumps(sample, indent=2), encoding="utf-8")
            failed_missing = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(failed_missing.returncode, 0)
            self.assertIn("BROKEN EVIDENCE", failed_missing.stderr)
            self.assertIn("UNVERIFIED SUBSYSTEM", failed_missing.stderr)

            # Fix evidence and file_exists, break ci_gate
            (work / "docs/real.md").write_text("ok\n", encoding="utf-8")
            sample["subsystems"][0]["evidence"] = [{"label": "real", "path": "docs/real.md"}]
            sample["subsystems"][0]["status"] = "CI verified"
            sample["subsystems"][0]["checks"] = {"ci_gate": ["nonexistent-job"]}
            (work / "docs/maturity.json").write_text(json.dumps(sample, indent=2), encoding="utf-8")
            failed_ci = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(failed_ci.returncode, 0)
            self.assertIn("CI gate", failed_ci.stderr)


if __name__ == "__main__":
    unittest.main()
