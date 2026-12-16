"""Check the direct-light adapter and its image control without a GPU."""

import ctypes
import os
from pathlib import Path
import shutil
import struct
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

    @unittest.skipUnless(sys.platform == "linux" and shutil.which("slangc"), "Requires Linux and Slang")
    def test_sun_intensity(self):
        # Run the production Slang code on the CPU, including the camera header offset.
        with tempfile.TemporaryDirectory() as tmp:
            src, lib = Path(tmp) / "sun.slang", Path(tmp) / "sun.so"
            src.write_text("""#include "scene_common.slang"
export __extern_cpp float scene_sun(uint64_t camera) {
    return load_light_environment(camera).sun_intensity;
}
export __extern_cpp float sky_glow(float scale) {
    float3 up = float3(0, 1, 0);
    return eval_physical_sky(up, up, 1u, scale).x - eval_physical_sky(up, -up, 1u, scale).x;
}
""")
            subprocess.run(["slangc", src, "-I", ROOT / "shaders", "-target", "shader-sharedlib", "-o", lib], check=True)
            shader = ctypes.CDLL(str(lib))
            sun, glow = shader.scene_sun, shader.sky_glow
            sun.argtypes, glow.argtypes = [ctypes.c_uint64], [ctypes.c_float]
            sun.restype = glow.restype = ctypes.c_float
            self.assertEqual(sun(0), 1.0)
            camera = ctypes.create_string_buffer(128)
            # Empty, exposure-only and local-shadow headers lack authored intensities.
            for flags, value, expected in [(0, 0, 1), (1, 0, 1), (4, 0, 1), (2, 0, 0), (7, 0, 0),
                                           (7, 0.0005, 0.0005), (7, 1, 1), (7, -1, 1), (0, 1.15, 1.15)]:
                with self.subTest(flags=flags, value=value):
                    struct.pack_into("=I8xf", camera, 96 + 12, flags, value)
                    self.assertEqual(sun(ctypes.addressof(camera)), ctypes.c_float(expected).value)
            self.assertEqual(glow(0), 0.0)
            self.assertGreater(glow(1), 0.0)

    @unittest.skipUnless(sys.platform == "linux", "Adapter targets the Linux PAL")
    def test_adapter_layout(self):
        subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-Wall", "-Wextra", "-Werror",
                        "-Ipal", "-Ideps/stolas/pal", "-Ideps/phoenix/pal", "-fsyntax-only", lights.SOURCE],
                       cwd=ROOT, check=True)


if __name__ == "__main__":
    unittest.main()
