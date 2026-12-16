"""Exercise the benchmark runners against PAL log fixtures, without a GPU."""

import io
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bench"))
import run_bistro_bench as bistro
import run_gpu_bench as gpu


def telemetry(cmd, *, env, post=True, rt=True, **kwargs):
    def arg(key):
        return cmd[cmd.index(key) + 1]

    n = int(arg("--swarm")) if "--swarm" in cmd else 0
    active = int(rt and "MALPHAS_DISABLE_RT" not in env)
    backend = "headless_vk" if "--headless-render" in cmd else "wayland"
    size = f"{arg('--width')}x{arg('--height')}" if backend == "headless_vk" else "1280x720"
    info = (f'WORKBENCH LIVE | BACKEND={backend} GPU="test" VK=1.3 TIER=1 SG=32 VRAM=8192MiB XFER=0x6\n'
            f"BENCH_SUMMARY | label=test res={size} frames={arg('--bench-frames')} "
            "avg_gpu_ms=5.1 p50_gpu_ms=5.0 p95_gpu_ms=6.0 p99_gpu_ms=6.5 low1_gpu_ms=7.0 "
            "avg_gpu_fps=196.1 low1_gpu_fps=142.9 avg_wall_ms=8.0 p99_wall_ms=9.0\n")
    if "--pick-at" in cmd:
        assert arg("--pick-at") == ("960,60" if backend == "headless_vk" else "640,40")
        info += "PICK_VERIFY | cursor=(0,0) picked_entity=2147483659\n"
    names = ["SceneScatter"] + (["GpuSwarmStep"] if n else []) + (["TlasBuild"] if active else [])
    names += [p + i for i in ("P1", "P2") for p in ("HiZCull", "VisRaster", "HiZBuild")]
    names += ["MotionVecs", "HalfGBuf"] if post else []
    names += ["SiriusInvalidate", "SiriusUpdate"]
    names += (["ShadowAndRTAO", "SpecularRT", "ResolveOpaque", "Volumetrics", "TemporalAA", "Bloom",
               "AutoExposure", "TonemapAndUI"] if post else ["ResolveAndUI"])
    times = {"ResolveOpaque": 700, "TonemapAndUI": 200, "ResolveAndUI": 800}
    line = f"GPU_SWARM | active={n} mode=1 base_slot=10 inst_cap=1048576 state_vram=1.00MiB\n" if n else ""
    line += ("GPU_TELEMETRY | vram_used=215.00MiB vram_res=512.00MiB blocks=1 allocs=15 frag=0.1 | "
             f"rg_passes={len(names)} rg_gpu=1490.0us | swarm={n}(evts=0) "
             f"pbr_tex=20 rt={active}(blas={11*active}) | hiz_p1=12 hiz_p2=0 frust_cull={n} hiz_occ=0")
    line += "".join(f" {name}={times.get(name, 10):.1f}us" for name in names)
    return subprocess.CompletedProcess(cmd, 0, info, line)


class BenchTest(unittest.TestCase):
    def test_scaling(self):
        for post, rt, target, total in [(True, True, "1920x1080", "900"), (False, False, "1280x720", "800")]:
            with self.subTest(post=post), tempfile.TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()):
                path = Path(tmp) / "report.md"
                args = ["bench", "--trials", "1", "--width", "1920", "--height", "1080", "--out", str(path)]
                if post:
                    args.append("--headless")
                with patch.object(sys, "argv", args), patch.object(Path, "exists", return_value=True), \
                     patch.object(subprocess, "run", side_effect=lambda *a, **k: telemetry(*a, post=post, rt=rt, **k)) as run:
                    self.assertEqual(gpu.main(), 0)
                text = path.read_text()
                self.assertIn(target, text)
                self.assertIn("| 5.100 | 6.500 | 8.000 | 9.000 |", text)
                self.assertEqual(text.count(f"| 20.0 | {total}.0 |"), 5 + rt)
                self.assertIn("| 0 | 1 | 20 |" if rt else "| 0 | 0 | 10 |", text)
                self.assertEqual(run.call_count, 6 + rt)

    def test_invalid_sample(self):
        for n, before, after in [(0, "avg_wall_ms=8.0", "avg_wall_ms=0.0"),
                                 (0, "SceneScatter", "GpuSwarmStep"), (0, "TonemapAndUI", "Unknown"),
                                 (100000, "swarm=100000", "swarm=0"), (100000, "GPU_SWARM", "Missing"),
                                 (100000, "GpuSwarmStep", "Other"), (0, "frames=30", "frames=29")]:
            def bad(*args, **kwargs):
                sample = telemetry(*args, **kwargs)
                sample.stdout = sample.stdout.replace(before, after)
                sample.stderr = sample.stderr.replace(before, after)
                return sample

            with self.subTest(before=before), patch.object(subprocess, "run", side_effect=bad), self.assertRaises(RuntimeError):
                gpu.run_once(*[Path(".")] * 4, n, 30, width=1920, height=1080, warmup=10, headless=True)

    def test_bistro_recipe(self):
        args = ["bistro", "--frames", "120", "--warmup", "20", "--headless", "--include-tier0", "--no-captures", "--write-md"]
        with patch.object(sys, "argv", args), patch.object(Path, "is_file", return_value=True), \
             patch.object(subprocess, "run", side_effect=telemetry), patch.object(Path, "write_text") as write, \
             redirect_stdout(io.StringIO()):
            self.assertEqual(bistro.main(), 0)
        text = write.call_args.args[0]
        self.assertIn("--frames 120 --warmup 20 --headless --include-tier0 --no-captures --write-md", text)
        self.assertIn("Tier 0 (SDF Clipmap)", text)
        self.assertIn("Tier 1 (HW RayQuery)", text)


if __name__ == "__main__":
    unittest.main()
