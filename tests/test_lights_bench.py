"""Check the direct-light adapter and its image control without a GPU."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "bench"))
import run_lights as lights


class LightTest(unittest.TestCase):
    def test_pixel_threshold(self):
        with tempfile.TemporaryDirectory() as tmp:
            ppm = Path(tmp) / "control.ppm"
            pixels = bytes((0, 0, 4, 0, 5, 0, 5, 6, 8))
            ppm.write_bytes(b"P6\n3 1\n255\n" + pixels)
            self.assertEqual(lights.changed_pixels(lights.capture_rgb(ppm, 3, 1), bytes(9)), 2)
            with self.assertRaises(RuntimeError):
                lights.capture_rgb(ppm, 2, 1)

    @unittest.skipUnless(sys.platform == "linux", "Adapter targets the Linux PAL")
    def test_adapter_layout(self):
        subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-Wall", "-Wextra", "-Werror",
                        "-Ipal", "-Ideps/stolas/pal", "-Ideps/phoenix/pal", "-fsyntax-only", lights.SOURCE],
                       cwd=ROOT, check=True)


if __name__ == "__main__":
    unittest.main()
