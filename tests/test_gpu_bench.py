"""Exercise the benchmark runners against PAL log fixtures, without a GPU."""

import argparse
import io
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bench"))
import run_bistro_bench as bistro
import run_gpu_bench as gpu
import run_sponza2022_bench as sponza
import run_scene_suite as suite


def telemetry(cmd, *, env, post=True, rt=True, **kwargs):
    def arg(key):
        return cmd[cmd.index(key) + 1]

    n = int(arg("--swarm")) if "--swarm" in cmd else 0
    active = int(rt and "MALPHAS_DISABLE_RT" not in env)
    backend = "headless_vk" if "--headless-render" in cmd else "wayland"
    size = f"{arg('--width')}x{arg('--height')}" if backend == "headless_vk" else "1280x720"
    info = (f'WORKBENCH LIVE | BACKEND={backend} GPU="test" VK=1.3 TIER=1 SG=32 VRAM=8192MiB XFER=0x6\n'
            "MESH POOL | source=test scene.mpak meshes=11 mats=10 insts=0 verts=23859 tris=26884\n"
            f"BENCH_SUMMARY | label=test res={size} frames={arg('--bench-frames')} "
            "avg_gpu_ms=5.1 p50_gpu_ms=5.0 p95_gpu_ms=6.0 p99_gpu_ms=6.5 low1_gpu_ms=7.0 "
            "avg_gpu_fps=196.1 low1_gpu_fps=142.9 avg_wall_ms=8.0 p99_wall_ms=9.0\n")
    if "--pick-at" in cmd:
        cursor = arg("--pick-at")
        assert cursor == ("960,540" if backend == "headless_vk" else "640,360")
        assert "--hide-ui" in cmd and "--cam-lookat" in cmd
        info += f"PICK_VERIFY | cursor=({cursor}) picked_entity=2147983933\n"
    elif "--swarm-mode" in cmd:
        assert "--cam-lookat" not in cmd
    names = ["SceneScatter"] + (["GpuSwarmStep"] if n else []) + (["TlasBuild"] if active else [])
    names += [p + i for i in ("P1", "P2") for p in ("HiZCull", "VisRaster", "HiZBuild")]
    names += ["MotionVecs", "HalfGBuf"] if post else []
    names += ["SiriusInvalidate", "SiriusUpdate"]
    names += (["ShadowAndRTAO", "SpecularRT", "ResolveOpaque", "Volumetrics", "TemporalAA", "Bloom",
               "AutoExposure", "TonemapAndUI"] if post else ["ResolveAndUI"])
    if "--fixed-ev100" in cmd:
        ev = float(arg("--fixed-ev100"))
        info += f"BENCH_EXPOSURE | mode=fixed ev100={ev} multiplier={2.0 ** -ev}\n"
        if post:
            names.remove("AutoExposure")
    else:
        info += "BENCH_EXPOSURE | mode=auto\n"
    times = {"ResolveOpaque": 700, "TonemapAndUI": 200, "ResolveAndUI": 800}
    line = f"GPU_SWARM | active={n} mode=1 base_slot=10 inst_cap=1048576 state_vram=1.00MiB\n" if n else ""
    line += ("GPU_TELEMETRY | vram_used=215.00MiB vram_res=512.00MiB blocks=1 allocs=15 frag=0.1 | "
             f"rg_passes={len(names)} rg_gpu=1490.0us | swarm={n}(evts=0) "
             f"pbr_tex=20 rt={active}(blas={11*active}) | hiz_p1=12 hiz_p2=0 frust_cull={n} hiz_occ=0")
    line += "".join(f" {name}={times.get(name, 10):.1f}us" for name in names)
    if "--no-local-lights" in cmd:
        info = info.replace("test scene.mpak", arg("--pak")).replace("insts=0", "insts=401")
        info = info.replace("label=test", "label=" + arg("--bench-label"))
        info += f"RT_SCENE | packed=401 seeded=401 tlas={401 * active} capacity=8192\n"
        submitted = int(arg("--bench-warmup")) + int(arg("--bench-frames")) + 2
        info += f"SCENE_COVERAGE | sdf={401 * (1-active)} frames={submitted} last_partial=0\n"
        info += "BENCH_LIGHTS | local=0 disabled=1\n"
        if arg("--pak") == str(bistro.DEFAULT_PAK):
            info += "SIRIUS VOSE | indexed 20638 emissive triangles\n"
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
                     patch.object(gpu, "revision", return_value="`abc123` (clean working tree)"), \
                     patch.object(subprocess, "run", side_effect=lambda *a, **k: telemetry(*a, post=post, rt=rt, **k)) as run:
                    self.assertEqual(gpu.main(), 0)
                text = path.read_text()
                self.assertIn(target, text)
                self.assertIn("**Revision:** `abc123` (clean working tree)", text)
                self.assertIn("| 5.100 | 6.500 | 8.000 | 9.000 |", text)
                self.assertEqual(text.count(f"| 20.0 | {total}.0 |"), 5 + rt)
                self.assertIn("| 0 | 1 | 20 |" if rt else "| 0 | 0 | 10 |", text)
                self.assertEqual(run.call_count, 6 + rt)

    def test_reference_pick(self):
        for before, after in [("2147983933", "7"), ("2147983933", "2147983934"),
                              ("960,540", "960,60"), ("PICK_VERIFY", "WORKBENCH EXIT")]:
            def wrong(*args, **kwargs):
                sample = telemetry(*args, **kwargs)
                sample.stdout = sample.stdout.replace(before, after)
                return sample

            with self.subTest(after=after), patch.object(subprocess, "run", side_effect=wrong), \
                    self.assertRaisesRegex(RuntimeError, "Expected swarm pick"):
                gpu.run_once(*[Path(".")] * 4, 1000000, 6, width=1920, height=1080, warmup=0,
                             headless=True, pick_at="960,540")

    def test_invalid_sample(self):
        for n, before, after in [(0, "MESH POOL", "using fallback mesh pool"),
                                 (0, "avg_wall_ms=8.0", "avg_wall_ms=0.0"),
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

    def test_bistro_scene(self):
        for before, after in (("MESH POOL", "using fallback mesh pool"), ("swarm=0", "swarm=2500")):
            def bad(*args, **kwargs):
                sample = telemetry(*args, **kwargs)
                self.assertEqual(sample.args[sample.args.index("--swarm") + 1], "0")
                sample.stdout = sample.stdout.replace(before, after)
                sample.stderr = sample.stderr.replace(before, after)
                return sample

            with self.subTest(before=before), patch.object(subprocess, "run", side_effect=bad), self.assertRaises(RuntimeError):
                bistro.run_camera(*[Path(".")] * 4, "test", "", 1920, 1080, 30, 10, True, False, None)

    def test_scene_coverage(self):
        for count in (141, 401, 1591, 8192):
            log = (f"RT_SCENE | packed={count} seeded={count} tlas={count} capacity=8192\n"
                   "SCENE_COVERAGE | sdf=0 frames=33 last_partial=1\n"
                   "BENCH_LIGHTS | local=0 disabled=1\n")
            self.assertEqual(bistro.require_coverage(log, count, 1, 1, 30)["tlas"], count)
            if count > 4096:
                with self.assertRaises(RuntimeError):
                    bistro.require_coverage(log.replace("frames=33 last_partial=1", "frames=32 last_partial=0"), count, 1, 0, 30)
            for bad in (log + log, log.replace("RT_SCENE", "absent"), log.replace("local=0", "local=1"),
                        log.replace(f"tlas={count}", "tlas=12"), log.replace(f"seeded={count}", "seeded=12"),
                        log.replace("capacity=8192", "capacity=128"), log.replace("last_partial=1", "last_partial=2"),
                        log.replace("frames=33", "frames=32"), log.replace("SCENE_COVERAGE", "absent")):
                with self.assertRaises(RuntimeError):
                    bistro.require_coverage(bad, count, 1, 1, 30)

    def test_sdf_coverage(self):
        log = ("RT_SCENE | packed=8193 seeded=8193 tlas=0 capacity=0\n"
               "SCENE_COVERAGE | sdf=8193 frames=34 last_partial=2\n"
               "BENCH_LIGHTS | local=0 disabled=1\n")
        self.assertEqual(bistro.require_coverage(log, 8193, 0, 2, 30)["sdf"], 8193)
        for bad in (log.replace("sdf=8193", "sdf=48"), log.replace("last_partial=2", "last_partial=3"),
                    log.replace("tlas=0 capacity=0", "tlas=8192 capacity=8192")):
            with self.assertRaises(RuntimeError):
                bistro.require_coverage(bad, 8193, 0, 2, 30)

    def test_sponza_auto_fallback(self):
        def sample(*args, **kwargs):
            result = telemetry(*args, rt=False, **kwargs)
            self.assertIn("--cam-lookat", result.args)
            self.assertIn("--no-local-lights", result.args)
            self.assertEqual(result.args[result.args.index("--swarm") + 1], "0")
            return result
        with patch.object(subprocess, "run", side_effect=sample), redirect_stdout(io.StringIO()):
            row = sponza.run_cam_lookat(*[Path(".")] * 4, "test", "", 1920, 1080, 30, 10, True, False, 0, None)
        self.assertEqual(row["tier"], "Tier-0 SDF")
        self.assertEqual(row["coverage"]["tlas"], 0)

    def test_suite_checks_content(self):
        row = dict(scene_id="sponza", insts=405, tris=3747018, mats=28, meshes=405, pbr_tex=49, emissive_triangles=8098)
        suite.check_scene(row)
        with self.assertRaises(RuntimeError):
            suite.check_scene(dict(row, insts=401, tris=3738878, meshes=401))
        for key in ("insts", "tris", "mats", "meshes", "pbr_tex", "emissive_triangles"):
            with self.subTest(key=key), self.assertRaises(RuntimeError):
                suite.check_scene(dict(row, **{key: 0}))

    def test_bistro_requires_live_emission(self):
        row = dict(scene_id="bistro", insts=1591, tris=2829226, mats=132, meshes=1591, pbr_tex=266)
        suite.check_scene(dict(row, emissive_triangles=20638))
        for count in (None, 0, 20478):
            with self.assertRaises(RuntimeError):
                suite.check_scene(dict(row, emissive_triangles=count))

    def test_suite_requires_complete_trials(self):
        for rt in (0, 1):
            rows = [dict(scene_id=name, label=label, trial=t, rt_enabled=tier,
                         **dict.fromkeys(suite.METRICS, float(t)))
                    for name, (_, poses) in suite.SCENES.items() for label, _, _ in poses
                    for t in (1, 2, 3) for tier in range(rt + 1)]
            medians = suite.summarize(rows, 3, rt)
            self.assertEqual(len(medians), 10 * (1 + rt))
            self.assertTrue(all(row["avg_gpu_ms"] == 2 for row in medians))
            for bad in (rows[:-1], [rows[1], *rows[1:]], rows + rows[:1]):
                with self.assertRaises(RuntimeError):
                    suite.summarize(bad, 3, rt)

    def test_report_trial_order(self):
        rows = [dict(scene_id=name, label=label, trial=t, rt_enabled=tier,
                     **dict.fromkeys(suite.METRICS, float(t+10*tier)))
                for name, (_, poses) in suite.SCENES.items() for label, _, _ in poses
                for t in (3, 1, 2) for tier in (0, 1)]
        report = dict(samples=rows, medians=suite.summarize(rows, 3, 1))
        lines = suite.report_lines(report, "emissive")
        self.assertEqual(len(lines), 10)
        self.assertTrue(lines[2].endswith("11.000, 12.000, 13.000 |"))
        self.assertTrue(lines[3].endswith("1.000, 2.000, 3.000 |"))
        self.assertIn("cam4_ring_open", lines[-1])

    def test_suite_exposure(self):
        for scene in ("bistro", "sponza"):
            for ev in (None, 0.0, -1.5, 13.0):
                args = argparse.Namespace(width=1920, height=1080, frames=30, warmup=10, fixed_ev100=ev)
                with self.subTest(scene=scene, ev=ev), patch.object(subprocess, "run", side_effect=telemetry), redirect_stdout(io.StringIO()):
                    row = suite.measure(scene, suite.SCENES[scene][1][0], args, False)
                    self.assertEqual(row["exposure"].get("ev100"), ev)
                    self.assertEqual("AutoExposure" in row["passes_us"], ev is None)

    def test_exposure_contract(self):
        fixed = "BENCH_EXPOSURE | mode=fixed ev100=1 multiplier=0.5"
        auto = "BENCH_EXPOSURE | mode=auto"
        for log, passes, ev in [
            ("", {}, 1), (fixed + "\n" + fixed, {}, 1), (fixed, {}, 0), (fixed, {"AutoExposure": 1}, 1),
            (fixed.replace("0.5", "1"), {}, 1), (fixed.replace("0.5", "nan"), {}, 1),
            (auto, {}, 1), (fixed, {}, None), (auto, {"TemporalAA": 1}, None),
        ]:
            with self.subTest(log=log, passes=passes, ev=ev), self.assertRaises(RuntimeError):
                bistro.require_exposure(log, passes, ev)

    def test_fixed_exposure_report_guards(self):
        for extra in (["--write-md"], ["--out-json", str(bistro.DEFAULT_OUT_MD)],
                      ["--out-json", str(bistro.DEFAULT_SUITE_JSON)]):
            with patch.object(sys, "argv", ["bench", "--fixed-ev100", "0", *extra]), \
                 redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as exc:
                bistro.main()
            self.assertEqual(exc.exception.code, 2)

    def test_bistro_recipe(self):
        args = ["bistro", "--frames", "120", "--warmup", "20", "--headless", "--include-tier0", "--no-captures", "--write-md"]
        with patch.object(sys, "argv", args), patch.object(Path, "is_file", return_value=True), \
             patch.object(subprocess, "run", side_effect=telemetry), patch.object(Path, "write_text") as write, \
             redirect_stdout(io.StringIO()):
            with patch.object(bistro, "check_bistro") as check:
                self.assertEqual(bistro.main(), 0)
                check.assert_called_once_with(bistro.DEFAULT_PAK)
        text = write.call_args.args[0]
        self.assertIn("--frames 120 --warmup 20 --headless --include-tier0 --no-captures --write-md", text)
        self.assertIn("Tier 0 (SDF Clipmap)", text)
        self.assertIn("Tier 1 (HW RayQuery)", text)


if __name__ == "__main__":
    unittest.main()
