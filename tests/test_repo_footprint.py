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
    def test_report_is_not_tracked(self) -> None:
        generated = ("docs/REPO_FOOTPRINT.md", "docs/assets/repo_footprint.svg")
        tracked = subprocess.run(["git", "ls-files", "--", *generated], cwd=ROOT, capture_output=True, text=True, check=True)
        self.assertEqual(tracked.stdout, "")

    def test_update_writes_a_deterministic_report_under_build(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            work = Path(tmp) / "repo"
            source = work / "packages" / "ecs" / "a.mojo"
            source.parent.mkdir(parents=True)
            source.write_text("def f():\n    pass\n", encoding="utf-8")
            subprocess.run(["git", "init", "-q"], cwd=work, check=True)
            subprocess.run(["git", "add", "."], cwd=work, check=True)

            other = Path(tmp) / "other"
            for extra in ([], ["--out-dir", str(other)]):
                res = subprocess.run(
                    [sys.executable, str(SCRIPT), "--root", str(work), "--update", *extra],
                    capture_output=True,
                    text=True,
                )
                with self.subTest(args=extra):
                    self.assertEqual(res.returncode, 0, msg=res.stdout + res.stderr)

            report = work / "build" / "repo_footprint"
            self.assertFalse((work / "docs").exists())
            self.assertTrue((report / "REPO_FOOTPRINT.md").is_file())
            for name in ("REPO_FOOTPRINT.md", "repo_footprint.svg"):
                self.assertEqual((report / name).read_bytes(), (other / name).read_bytes())
            doc = (report / "REPO_FOOTPRINT.md").read_text(encoding="utf-8")
            self.assertIn("](repo_footprint.svg)", doc)
            self.assertIn("| `packages/ecs` | 1 |", doc)
            svg = ET.parse(report / "repo_footprint.svg").getroot()
            self.assertEqual(svg.tag, f"{SVG_NS}svg")
            for bars in ("disk-bars", "token-bars"):
                self.assertIsNotNone(svg.find(f".//{SVG_NS}g[@id='{bars}']"))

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
