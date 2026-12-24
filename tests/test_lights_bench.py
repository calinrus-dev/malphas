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
    def test_time_windows(self):
        # Warmup overshoot must not shorten the measured interval.
        self.assertEqual(lights.sample_window([8, 8, 4, 6, 9], .000010), (2, 4))
        self.assertIsNone(lights.sample_window([8, 8, 4], .000010))
        self.assertEqual(lights.sample_window([10, 10], .000010), (1, 2))

    def test_sample_clocks_and_pal_total(self):
        log = "LIGHT_US 0 2 3 4 1 5\nLIGHT_US 1 3 5 4 2 6\n"
        data = lights.read_samples(log, 2, 1, .005)
        self.assertEqual(data["process_cpu_us"], (4, 4))
        self.assertEqual(data["thread_cpu_us"], (1, 2))
        self.assertEqual(data["wall_us"], (5, 6))
        for bad in (log.replace("1 3 5", "2 3 5"), log.replace("2 6", "0 6"),
                    log.replace("2 6", "2"), log.replace("3 5", "3 9")):
            with self.assertRaises(RuntimeError):
                lights.read_samples(bad, 2, 1, .005)

    def test_trial_p99(self):
        for size, expected in ((1, 1), (100, 99), (120, 119)):
            self.assertEqual(lights.p99(list(range(size, 0, -1))), expected)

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
    return eval_physical_sky(up, up, 1u, scale, true).x - eval_physical_sky(up, -up, 1u, scale, true).x;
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
    def test_adapter_points(self):
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / "points"
            subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-Wall", "-Wextra", "-Werror",
                            "-Ibench", "-Ipal", "-Ideps/stolas/pal", "-Ideps/phoenix/pal",
                            "-x", "c", "-", "-o", exe, "-ldl"], cwd=ROOT, check=True, text=True, input="""
#include "lights_player.c"
int main(int argc, char **argv) {
    if (prepare_points(argv[1], argc > 2 && !strcmp(argv[2], "tail"), argc > 2 && !strcmp(argv[2], "spread"))) return 2;
    return fwrite(points, sizeof(*points), count, stdout) != count;
}
""")
            full = subprocess.check_output([exe, "1024"])
            records = list(struct.iter_unpack("=13fIIf", full))
            self.assertEqual(len(records), 1024)
            self.assertEqual(len({p[:3] for p in records}), 1024)
            self.assertTrue(all(p[3] == 5 and p[7] == 2 and p[13:15] == (1, 1) for p in records))
            spread = list(struct.iter_unpack("=13fIIf", subprocess.check_output([exe, "1024", "spread"])))
            self.assertEqual(spread[0], records[0])
            self.assertEqual(len({p[:3] for p in spread}), 1024)
            for a, b in zip(records, spread):
                self.assertEqual((a[1], a[3:]), (b[1], b[3:]))
                for axis in (0, 2):
                    center = records[0][axis]
                    self.assertAlmostEqual(b[axis]-center, 4*(a[axis]-center), places=5)
            for n in lights.DEFAULT_COUNTS:
                self.assertEqual(subprocess.check_output([exe, str(n)]), full[:64*n])
                if n > 256:
                    self.assertEqual(subprocess.check_output([exe, str(n), "tail"]), bytes(64*(n-1)) + full[:64])
            self.assertEqual(subprocess.run([exe, "1025"], capture_output=True).returncode, 2)

    @unittest.skipUnless(sys.platform == "linux" and shutil.which("slangc"), "Requires Linux and Slang")
    def test_resolve_last_light(self):
        with tempfile.TemporaryDirectory() as tmp:
            src, lib = Path(tmp) / "resolve.slang", Path(tmp) / "resolve.so"
            # CPU codegen cannot export graphics stages. Keep the actual resolve loop intact.
            shader = (ROOT / "shaders/visibility_resolve.slang").read_text()
            src.write_text(shader.replace('[shader("vertex")]', '').replace('[shader("fragment")]', '') + """
export __extern_cpp float brightness(uint64_t lights, uint n) {
    GpuLightEnvHeader32 env = (GpuLightEnvHeader32)0;
    env.light_count = n;
    float3 up = float3(0, 1, 0);
    return eval_multi_lights_bda(env, lights, float3(0), up, up, up, float3(1), 0.6, 0, 0, 0, 0).r;
}
""")
            subprocess.run(["slangc", src, "-I", ROOT / "shaders", "-target", "shader-sharedlib", "-o", lib], check=True)
            brightness = ctypes.CDLL(str(lib)).brightness
            brightness.argtypes, brightness.restype = [ctypes.c_uint64, ctypes.c_uint], ctypes.c_float
            for n in [*lights.DEFAULT_COUNTS, 1025]:
                buf = ctypes.create_string_buffer(64 * max(n, 1))
                struct.pack_into("=8f20xII", buf, 64*max(0, n-1), 0, 2.85, 0, 5, 1, 1, 1, 2, 1, 1)
                self.assertEqual(brightness(ctypes.addressof(buf), n) > 0, 0 < n <= 1024, n)


if __name__ == "__main__":
    unittest.main()
