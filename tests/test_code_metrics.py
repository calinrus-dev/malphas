"""Exercise the report on real Git objects in a temporary, branchless repository."""

import contextlib
import io
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import code_metrics as metrics


class MetricsTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(tmp.name)
        metrics.git("init", "-q")

    def snapshot(self, parent=None):
        metrics.git("add", "-A")
        tree = metrics.git("write-tree").decode().strip()
        parents = ["-p", parent] if parent else []
        return metrics.git("-c", "user.name=Fixture", "-c", "user.email=test@example.invalid",
                           "commit-tree", tree, "-m", "fixture", *parents).decode().strip()

    def test_density_changes_round_only_once(self):
        before = dict(lines=3, code=1)
        after = dict(lines=3, code=2)
        self.assertEqual(round(metrics.density_delta(before, after), 2), 33.33)

    def test_revision_and_scope(self):
        Path("packages/math").mkdir(parents=True)
        Path("packages/math/x.mojo").write_bytes(b"# Note\r\n\r\nx = 0\r\n")
        Path("tests").mkdir()
        Path("tests/a b.py").write_text("x = 1  # note")
        Path("README.md").write_text("# Heading\n")
        Path("config.toml").write_text("[values]\n")
        Path("data.json").write_text("{}")
        Path("pixi.lock").write_text("unused")
        Path("binary.c").write_bytes(b"\0")
        first = self.snapshot()
        Path("tests/a b.py").unlink()
        Path("packages/math/z.h").write_text("int a;\nint b;\n")
        second = self.snapshot(first)
        Path("packages/math/z.h").write_text("/* local */")
        Path("ignored.c").write_text("int extra;")
        first_result = metrics.report(first)
        self.assertIsNone(first_result["previous"])
        self.assertEqual(first_result["totals"]["density_pct"], 50)
        self.assertEqual(first_result["other_lines"], {"Markdown": 1, "Configuration": 1, "JSON": 1})
        self.assertEqual(first_result["excluded"], {"other files": 1, "binary files": 1})
        data = metrics.report(second)
        self.assertEqual(data["base"], first)
        self.assertEqual(data["totals"], dict(files=2, lines=5, code=3, comments=1, blank=1, density_pct=60))
        self.assertEqual(data["groups"]["module"]["packages/math"]["delta"], 2)
        self.assertEqual(data["groups"]["area"]["Tests"]["delta"], -1)
        self.assertEqual(data["groups"]["language"]["Python"]["files"], 0)
        for group in data["groups"].values():
            self.assertEqual(sum(r["delta"] for r in group.values()), 1)
        self.assertEqual(metrics.report(first, second)["previous"], data["totals"])
        with self.assertRaises(subprocess.CalledProcessError):
            metrics.report("missing-ref")

    def test_summary_handles_names_and_an_empty_source_tree(self):
        Path("README.md").write_text("Documentation")
        start = self.snapshot()
        self.assertEqual(metrics.report(start)["totals"]["density_pct"], 0)
        Path("modules/a|b").mkdir(parents=True)
        Path("modules/a|b/test.c").write_text("// comment\n")
        data = metrics.report(self.snapshot(start))
        with contextlib.redirect_stdout(io.StringIO()) as out:
            metrics.markdown(data)
        self.assertIn("modules/a&#124;b", out.getvalue())
        self.assertIn("0.00% code", out.getvalue())
