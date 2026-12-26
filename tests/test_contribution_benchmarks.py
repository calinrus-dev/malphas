"""README benchmark tables stay hardware-separated and match tracked reports once populated."""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
README = (ROOT / "README.md").read_text(encoding="utf-8")
PENDING_MARKER = "Pending local v0.2.0 verification"


def cells(report: str) -> list[list[str]]:
    text = (ROOT / "bench" / report).read_text(encoding="utf-8")
    return [[c.strip() for c in line.strip("|").split("|")] for line in text.splitlines() if line.startswith("|")]


def section_between(text: str, start_heading: str, end_heading: str) -> str:
    start = text.index(start_heading)
    end = text.index(end_heading, start + len(start_heading))
    return text[start:end]


class ReadmeBenchmarks(unittest.TestCase):
    def local_section(self) -> str:
        return section_between(README, "### Local Desktop", "### Datacenter")

    def datacenter_section(self) -> str:
        return section_between(README, "### Datacenter", "## Standalone Packages")

    def local_row(self, report: str) -> str:
        found = re.findall(rf"^\|.*\(bench/{report}\) \|$", self.local_section(), re.M)
        self.assertEqual(len(found), 1, f"Local Desktop table needs one row for {report}")
        return found[0]

    def test_hardware_tables_are_separated_and_no_rank_hype(self) -> None:
        local = self.local_section()
        dc = self.datacenter_section()
        self.assertIn("i7-12700H", local)
        self.assertIn("RTX 3070 Ti", local)
        self.assertIn("EPYC 9B45", dc)
        self.assertIn("RTX PRO 6000 Blackwell", dc)
        self.assertNotIn("#1", local)
        self.assertNotIn("#1", dc)
        self.assertIn("10 bodies + ground, 46 contacts/world", dc)
        self.assertIn("15/23", dc)

    def test_scene_ranges(self) -> None:
        for report in ("BISTRO_RESULTS.md", "SPONZA2022_RESULTS.md"):
            row = self.local_row(report)
            if PENDING_MARKER in row:
                continue
            for path, label in (("SDF", "SDF"), ("RT", "HW RT")):
                means = [float(c[2]) for c in cells(report) if len(c) > 2 and c[1] == path]
                with self.subTest(report=report, path=path):
                    self.assertIn(f"{min(means):.2f}-{max(means):.2f} ms ({label})", row)

    def test_swarm_timings(self) -> None:
        row = self.local_row("GPU_RESULTS.md")
        if PENDING_MARKER in row:
            return
        frames = {c[0]: c for c in cells("GPU_RESULTS.md") if len(c) == 9 and c[1] == "1"}
        for count, label in (("100,000", "100k"), ("1,000,000", "1M")):
            mean, p99 = map(float, frames[count][3:5])
            with self.subTest(swarm=count):
                self.assertIn(f"{label} entities: {mean:.2f} / {p99:.2f} ms GPU", row)


if __name__ == "__main__":
    unittest.main()
