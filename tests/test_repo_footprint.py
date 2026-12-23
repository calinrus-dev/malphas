"""Tests for scripts/repo_footprint.py."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "repo_footprint.py"
SVG_NS = "{http://www.w3.org/2000/svg}"

sys.path.insert(0, str(ROOT / "scripts"))
import repo_footprint as fp_mod


class RepoFootprintTests(unittest.TestCase):
    def test_live_repo_footprint_check_passes(self) -> None:
        res = subprocess.run(
            [sys.executable, str(SCRIPT), "--root", str(ROOT), "--check"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, msg=res.stdout + res.stderr)
        self.assertIn("PASS REPO FOOTPRINT", res.stdout)

    def test_generated_svg_is_valid_xml(self) -> None:
        svg_path = ROOT / "docs" / "assets" / "repo_footprint.svg"
        self.assertTrue(svg_path.is_file())
        svg_text = svg_path.read_text(encoding="utf-8")
        self.assertIn("9 CATEGORIES", svg_text)
        self.assertNotIn("TAXONOMY " + "V2", svg_text)
        svg = ET.parse(svg_path).getroot()
        self.assertEqual(svg.tag, f"{SVG_NS}svg")
        self.assertIsNotNone(svg.find(f".//{SVG_NS}g[@id='disk-bars']"))
        self.assertIsNotNone(svg.find(f".//{SVG_NS}g[@id='token-bars']"))

    def test_temp_git_repo_update_determinism_and_drift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=work, check=True)
            (work / "packages" / "ecs").mkdir(parents=True)
            (work / "packages" / "ecs" / "a.mojo").write_text("def f():\n    pass\n", encoding="utf-8")
            subprocess.run(["git", "add", "packages/ecs/a.mojo"], cwd=work, check=True)

            chk_fail = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(chk_fail.returncode, 0)
            self.assertIn("DRIFT:", chk_fail.stderr)

            upd1 = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--update"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(upd1.returncode, 0, msg=upd1.stdout + upd1.stderr)
            svg1 = (work / "docs/assets/repo_footprint.svg").read_text(encoding="utf-8")
            doc1 = (work / "docs/REPO_FOOTPRINT.md").read_text(encoding="utf-8")

            upd2 = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--update"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(upd2.returncode, 0, msg=upd2.stdout + upd2.stderr)
            self.assertEqual(svg1, (work / "docs/assets/repo_footprint.svg").read_text(encoding="utf-8"))
            self.assertEqual(doc1, (work / "docs/REPO_FOOTPRINT.md").read_text(encoding="utf-8"))

            chk_ok = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check"],
                capture_output=True,
                text=True,
            )
            self.assertEqual(chk_ok.returncode, 0, msg=chk_ok.stdout + chk_ok.stderr)

            # Adding a tracked file triggers drift
            (work / "packages" / "ecs" / "b.mojo").write_text("def g():\n    return 1\n", encoding="utf-8")
            subprocess.run(["git", "add", "packages/ecs/b.mojo"], cwd=work, check=True)
            chk_drift = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--check"],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(chk_drift.returncode, 0)
            self.assertIn("DRIFT:", chk_drift.stderr)

    def test_check_asks_for_a_new_report_past_five_percent(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            source = work / "packages" / "ecs" / "a.mojo"
            source.parent.mkdir(parents=True)
            source.write_text("# 3456789\n" * 1000, encoding="utf-8")
            subprocess.run(["git", "init", "-q"], cwd=work, check=True)
            subprocess.run(["git", "add", "."], cwd=work, check=True)
            self.assertEqual(fp_mod.sync_or_check(work, check=False), 0)
            for lines, code in ((960, 0), (1040, 0), (940, 1), (1060, 1)):
                source.write_text("# 3456789\n" * lines, encoding="utf-8")
                self.assertEqual(fp_mod.sync_or_check(work, check=True), code, msg=f"{lines} lines")

            # After a merge that took each file from another side
            source.write_text("# 3456789\n" * 1000, encoding="utf-8")
            svg = work / fp_mod.SVG_REL
            svg.write_text(svg.read_text(encoding="utf-8").replace("~2,500 tokens</title>", "~2,600 tokens</title>"), encoding="utf-8")
            self.assertEqual(fp_mod.sync_or_check(work, check=True), 1)

    def test_local_json_schema(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=work, check=True)
            (work / "a.txt").write_text("hello world\n", encoding="utf-8")
            subprocess.run(["git", "add", "a.txt"], cwd=work, check=True)
            res = subprocess.run(
                [sys.executable, str(SCRIPT), "--root", str(work), "--local", "--json"],
                capture_output=True,
                text=True,
                check=True,
            )
            payload = json.loads(res.stdout)
            self.assertIn("tracked", payload)
            self.assertIn("local", payload)
            self.assertEqual(payload["tracked"]["totals"]["files"], 1)
            self.assertGreaterEqual(payload["local"]["total_bytes"], 12)

    def test_taxonomy_conservation_classification_and_filters(self) -> None:
        self.assertEqual(fp_mod.classify_file("pal/third_party/nvidia/nvEncodeAPI.h", False), "vendored_third_party")
        self.assertEqual(fp_mod.classify_file("pal/phx_vk_spv.h", False), "generated_locks")
        self.assertEqual(fp_mod.classify_file("pixi.lock", False), "generated_locks")
        self.assertEqual(fp_mod.classify_file("bench/baseline_linux_x86_64.json", False), "generated_locks")
        self.assertEqual(fp_mod.classify_file("packages/ecs/a.mojo", False), "engine_core")
        self.assertEqual(fp_mod.classify_file("runtime/workbench/app.mojo", False), "workbench_ui")
        self.assertEqual(fp_mod.classify_file("tests/t.mojo", False), "tests")
        self.assertEqual(fp_mod.classify_file("docs/a.png", True), "binary_assets")

    def test_crlf_and_lf_text_files_yield_identical_footprint(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp)
            subprocess.run(["git", "init", "-q"], cwd=work, check=True)
            ps1 = work / "install.ps1"
            ps1.write_bytes(b"echo one\necho two\n")
            subprocess.run(["git", "add", "install.ps1"], cwd=work, check=True)
            lf_fp = fp_mod.collect_tracked_footprint(work)
            ps1.write_bytes(b"echo one\r\necho two\r\n")
            crlf_fp = fp_mod.collect_tracked_footprint(work)
            self.assertEqual(lf_fp["totals"], crlf_fp["totals"])

        tracked = fp_mod.collect_tracked_footprint(ROOT)
        self.assertEqual(
            sum(c["disk_bytes"] for c in tracked["categories"]),
            tracked["totals"]["disk_bytes"],
        )
        self.assertEqual(
            sum(c["est_tokens"] for c in tracked["categories"]),
            tracked["totals"]["est_tokens"],
        )
        no_bench = fp_mod.collect_tracked_footprint(ROOT, exclude_bench=True)
        self.assertLess(no_bench["totals"]["files"], tracked["totals"]["files"])
        core_only = fp_mod.collect_tracked_footprint(ROOT, only_core=True)
        self.assertGreater(core_only["totals"]["files"], 0)
        self.assertLess(core_only["totals"]["est_tokens"], tracked["totals"]["est_tokens"])


if __name__ == "__main__":
    unittest.main()
