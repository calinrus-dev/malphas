"""README GPU timings must match the tracked benchmark reports."""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
README = (ROOT / "README.md").read_text(encoding="utf-8")


def cells(report):
    text = (ROOT / "bench" / report).read_text(encoding="utf-8")
    return [[c.strip() for c in line.strip("|").split("|")] for line in text.splitlines() if line.startswith("|")]


class ReadmeBenchmarks(unittest.TestCase):
    def row(self, report):
        found = re.findall(rf"^\|.*\(bench/{report}\) \|$", README, re.M)
        self.assertEqual(len(found), 1, f"README needs one row for {report}")
        return found[0]

    def test_scene_ranges(self):
        for report in ("BISTRO_RESULTS.md", "SPONZA2022_RESULTS.md"):
            for path, label in (("SDF", "SDF"), ("RT", "HW RT")):
                means = [float(c[2]) for c in cells(report) if c[1] == path]
                with self.subTest(report=report, path=path):
                    self.assertIn(f"**{min(means):.2f}–{max(means):.2f} ms** ({label})", self.row(report))

    def test_swarm_timings(self):
        frames = {c[0]: c for c in cells("GPU_RESULTS.md") if len(c) == 9 and c[1] == "1"}
        for count, label in (("100,000", "100k"), ("1,000,000", "1M")):
            mean, p99 = map(float, frames[count][3:5])
            with self.subTest(swarm=count):
                self.assertIn(f"**{label}** entities: **{mean:.2f} / {p99:.2f} ms** GPU", self.row("GPU_RESULTS.md"))


if __name__ == "__main__":
    unittest.main()
