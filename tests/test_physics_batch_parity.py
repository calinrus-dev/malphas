"""Observations of a batch of worlds in builds without and with optimization."""

import shutil
import struct
import subprocess
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MOJO = shutil.which("mojo")


def rows(build: tuple[str, str, str]) -> list[int]:
    level, contract, scene = build
    command = [MOJO, "run", level, "--Werror", "--fp-mode", f"contract={contract}", "-I", "packages",
               "tests/test_physics_batch.mojo", scene]
    out = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, check=True).stdout
    return [int(word) for word in out.split()]


def floats(bits: list[int]) -> tuple[float, ...]:
    return struct.unpack(f"{len(bits)}f", struct.pack(f"{len(bits)}I", *bits))


@unittest.skipUnless(MOJO, "mojo not found")
class BatchParity(unittest.TestCase):
    def test_optimization_keeps_the_observations(self) -> None:
        """Fused operations round differently, and blows between stacked bodies amplify that. The piles are
        compared without them, bit for bit, and bodies side by side with them."""
        builds = [
            ("-O0", "off", "pile"), ("-O3", "off", "pile"), ("-O3", "fast", "pile"),
            ("-O0", "fast", "apart"), ("-O3", "fast", "apart"),
        ]
        with ThreadPoolExecutor(3) as pool:
            strict, strict_o3, fused_o3, apart, apart_o3 = pool.map(rows, builds)
        self.assertEqual(len(strict), 120 * 8 * 84)
        self.assertEqual(strict, strict_o3)
        self.assertNotEqual(strict_o3, fused_o3, "-O3 no longer fuses")
        self.assertLessEqual(max(abs(a - b) for a, b in zip(floats(apart), floats(apart_o3), strict=True)), 1e-5)


if __name__ == "__main__":
    unittest.main()
