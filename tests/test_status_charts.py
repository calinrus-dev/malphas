"""Tests for scripts/update_status_charts.py and docs/maturity.json."""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "update_status_charts.py"
SVG_NS = "{http://www.w3.org/2000/svg}"

sys.path.insert(0, str(ROOT / "scripts"))
import update_status_charts as charts_mod


class StatusChartsTests(unittest.TestCase):
    def test_live_repo_check_and_probes_pass(self) -> None:
        result = subprocess.run(
            [sys.executable, str(SCRIPT), "--root", str(ROOT), "--check"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(result.returncode, 0, msg=result.stdout + result.stderr)
        self.assertIn("PASS STATUS CHARTS", result.stdout)
        self.assertIn("criteria |", result.stdout)
        self.assertIn("test/CI gates", result.stdout)

    def test_generated_svgs_are_valid_xml_with_exact_vertices_and_bounds(self) -> None:
        data = charts_mod.load_maturity(ROOT)
        self.assertNotIn("schema", data)
        self.assertEqual(len(data["charts"]), 2)

        for chart in data["charts"]:
            svg_path = ROOT / chart["output_svg"]
            self.assertTrue(svg_path.is_file(), f"Missing {svg_path}")
            svg_text = svg_path.read_text(encoding="utf-8")
            self.assertNotIn("PROBE-" + "CERTIFIED", svg_text)
            self.assertNotIn("sche" + "ma v2", svg_text)
            tree = ET.parse(svg_path)
            svg = tree.getroot()
            self.assertEqual(svg.tag, f"{SVG_NS}svg")

            width = float(svg.attrib["width"])
            height = float(svg.attrib["height"])
            self.assertEqual(svg.attrib["viewBox"], f"0 0 {int(width)} {int(height)}")

            expected_axes = len(chart["axes"])
            self.assertEqual(expected_axes, 6)

            data_group = svg.find(f".//{SVG_NS}g[@id='data-polygon']")
            self.assertIsNotNone(data_group)
            polygons = data_group.findall(f"{SVG_NS}polygon")
            self.assertEqual(len(polygons), 2)
            for poly in polygons:
                pts = [p.strip() for p in poly.attrib["points"].split() if p.strip()]
                self.assertEqual(len(pts), expected_axes)
                for pt in pts:
                    x_str, y_str = pt.split(",")
                    x, y = float(x_str), float(y_str)
                    self.assertGreater(x, 0.0)
                    self.assertLess(x, width)
                    self.assertGreater(y, 0.0)
                    self.assertLess(y, height)

            rings_group = svg.find(f".//{SVG_NS}g[@id='grid-rings']")
            self.assertIsNotNone(rings_group)
            self.assertEqual(len(rings_group.findall(f"{SVG_NS}polygon")), len(charts_mod.RING_LEVELS))

            ticks_group = svg.find(f".//{SVG_NS}g[@id='grid-ticks']")
            self.assertIsNotNone(ticks_group)
            self.assertEqual(
                [t.text for t in ticks_group.findall(f"{SVG_NS}text")],
                [str(level) for level in charts_mod.RING_LEVELS],
            )

            verts_group = svg.find(f".//{SVG_NS}g[@id='data-vertices']")
            self.assertIsNotNone(verts_group)
            self.assertEqual(len(verts_group.findall(f"{SVG_NS}circle")), expected_axes * 2)

            labels_group = svg.find(f".//{SVG_NS}g[@id='axis-labels']")
            self.assertIsNotNone(labels_group)
            for txt in labels_group.findall(f"{SVG_NS}text"):
                tx = float(txt.attrib["x"])
                ty = float(txt.attrib["y"])
                self.assertGreaterEqual(tx, 10.0)
                self.assertLessEqual(tx, width - 10.0)
                self.assertGreaterEqual(ty, 75.0)
                self.assertLessEqual(ty, height - 20.0)

    def test_determinism_and_drift_detection_in_temp_workspace(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            (work / "docs" / "assets").mkdir(parents=True)
            shutil.copy2(ROOT / "docs" / "maturity.json", work / "docs" / "maturity.json")
            (work / "README.md").write_text(
                "# Demo\n\n"
                f"{charts_mod.RADAR_START}\nstale\n{charts_mod.RADAR_END}\n\n"
                f"{charts_mod.TABLE_START}\nstale\n{charts_mod.TABLE_END}\n",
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

            snap_engine = (work / "docs/assets/radar_engine.svg").read_text(encoding="utf-8")
            snap_workbench = (work / "docs/assets/radar_workbench.svg").read_text(encoding="utf-8")
            snap_readme = (work / "README.md").read_text(encoding="utf-8")

            gen_second = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--skip-probes"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(gen_second.returncode, 0, msg=gen_second.stdout + gen_second.stderr)
            self.assertEqual(snap_engine, (work / "docs/assets/radar_engine.svg").read_text(encoding="utf-8"))
            self.assertEqual(snap_workbench, (work / "docs/assets/radar_workbench.svg").read_text(encoding="utf-8"))
            self.assertEqual(snap_readme, (work / "README.md").read_text(encoding="utf-8"))

            # Flipping a criterion to verified without a check must fail schema validation
            maturity = json.loads((work / "docs/maturity.json").read_text(encoding="utf-8"))
            maturity["charts"][0]["axes"][0]["criteria"][-1]["status"] = "verified"
            maturity["charts"][0]["axes"][0]["criteria"][-1]["checks"] = {}
            (work / "docs/maturity.json").write_text(json.dumps(maturity, indent=2), encoding="utf-8")
            bad_schema = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check", "--skip-probes"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(bad_schema.returncode, 0)
            self.assertIn("requires at least one repo check", bad_schema.stderr)

    def test_failed_probe_rejects_unverified_criterion(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            (work / "docs").mkdir(parents=True)
            sample = {
                "release": "0.2.0-dev",
                "charts": [
                    {
                        "id": "demo",
                        "title": "Demo Maturity",
                        "subtitle": "Fixture",
                        "output_svg": "docs/demo.svg",
                        "accent": "#10b981",
                        "axes": [
                            {
                                "label": f"Axis {i}",
                                "next": "TBD",
                                "criteria": [
                                    {
                                        "id": "crit_a",
                                        "label": "Requires missing file",
                                        "weight": 100,
                                        "status": "verified",
                                        "checks": {"file_exists": ["does/not/exist.mojo"]},
                                    }
                                ],
                            }
                            for i in range(3)
                        ],
                    }
                ],
            }
            (work / "docs/maturity.json").write_text(json.dumps(sample, indent=2), encoding="utf-8")
            res = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("executable anchor", res.stderr)

            # Structural-only verified criterion must be rejected even if file exists
            (work / "docs" / "stub.txt").write_text("ok", encoding="utf-8")
            for ax in sample["charts"][0]["axes"]:
                ax["criteria"][0]["checks"] = {"file_exists": ["docs/stub.txt"]}
            (work / "docs/maturity.json").write_text(json.dumps(sample, indent=2), encoding="utf-8")
            no_exec = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(no_exec.returncode, 0)
            self.assertIn("executable anchor", no_exec.stderr)

            # Verified criterion with missing test_file must fail live probe check
            for ax in sample["charts"][0]["axes"]:
                ax["criteria"][0]["checks"] = {"test_file": ["tests/missing_probe.mojo"]}
            (work / "docs/maturity.json").write_text(json.dumps(sample, indent=2), encoding="utf-8")
            bad_probe = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(bad_probe.returncode, 0)
            self.assertIn("UNVERIFIED CRITERION", bad_probe.stderr)


if __name__ == "__main__":
    unittest.main()
