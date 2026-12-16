"""Check the emissive workload and PAL log contract without Vulkan or downloaded assets."""

import io
import struct
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "bench"), str(ROOT / "scripts")]
import run_zeroday_bench as runner
import fetch_zeroday as baker
import malphas_baker as mb


def telemetry(cmd, *, env, rt=True, **kwargs):
    def arg(key):
        return cmd[cmd.index(key) + 1]

    assert "--screenshot" not in cmd and arg("--swarm") == "0"
    active = int(rt and "MALPHAS_DISABLE_RT" not in env)
    log = (
        'WORKBENCH LIVE | BACKEND=headless_vk GPU="test" VK=1.3 TIER=1 SG=32 VRAM=8192MiB\n'
        f"BENCH_SUMMARY | label={arg('--bench-label')} res=1920x1080 frames=60 "
        "avg_gpu_ms=5.0 p50_gpu_ms=5.0 p95_gpu_ms=5.2 p99_gpu_ms=5.3 low1_gpu_ms=5.5 "
        "avg_gpu_fps=200.0 low1_gpu_fps=181.8 avg_wall_ms=5.1 p99_wall_ms=5.4\n"
    )
    submitted = int(arg("--bench-warmup")) + int(arg("--bench-frames")) + 2
    err = (
        "SIRIUS VOSE | indexed 10240 emissive triangles (320.0 KiB VRAM, total_power=700.0)\n"
        f"MESH POOL | source={arg('--pak')} meshes=6 mats=10 insts=141 verts=424 tris=260\n"
        f"RT_SCENE | packed=141 seeded=141 tlas={141 * active} capacity=8192\n"
        f"SCENE_COVERAGE | sdf={141 * (1-active)} frames={submitted} last_partial=0\n"
        "BENCH_LIGHTS | local=0 disabled=1\n"
        "GPU_TELEMETRY | vram_used=174.2MiB vram_res=512.0MiB blocks=1 allocs=15 frag=0.1 | "
        f"rg_passes={2 + active} rg_gpu=5000.0us | swarm=0(evts=0) pbr_tex=0 rt={active}(blas={6 * active}) | "
        "hiz_p1=90 hiz_p2=1 frust_cull=30 hiz_occ=20 SiriusUpdate=950.0us ResolveAndUI=4000.0us"
    )
    if "--fixed-ev100" in cmd:
        ev = float(arg("--fixed-ev100"))
        log += f"BENCH_EXPOSURE | mode=fixed ev100={ev} multiplier={2.0 ** -ev}\n"
    else:
        log += "BENCH_EXPOSURE | mode=auto\n"
    return subprocess.CompletedProcess(cmd, 0, log, err + (" TlasBuild=50.0us" if active else ""))


class EmissiveTest(unittest.TestCase):
    def test_packed_geometry(self):
        with tempfile.TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()):
            data = baker.bake_synthetic_emissive_10k(Path(tmp) / "scene.mpak").read_bytes()
        count, _, toc = struct.unpack_from("<IIQ", data, 16)
        offsets = dict(struct.unpack_from("<QQ", data, toc + i * mb.MPAK_TOC_ENTRY_BYTES) for i in range(count))

        def offset(name):
            return offsets[mb.fnv1a_64(name.encode())]

        mat = offset("materials.mmat")
        inst = offset("instances.minst")
        # Test both look-at segments against the 48 axis-aligned packed pillar shafts.
        cams = {label: tuple(map(float, pose.split(","))) for label, _, pose in runner.ZERODAY_CAMERAS}
        blocked, clear = cams["cam2_emissive_core"], cams["cam4_ring_open"]
        self.assertEqual(blocked, (-6.2, 2.6, 6.8, 0, 3.8, 0, 54))
        self.assertEqual(clear, (-2, *blocked[1:]))
        vertices = [struct.unpack_from("<3f", data, offset("mesh/1.mmesh") + 64 + i * 12) for i in range(24)]
        hits = [0, 0]
        total = 0
        for i in range(struct.unpack_from("<I", data, inst + 12)[0]):
            mid, material = struct.unpack_from("<II", data, inst + 32 + i * 64 + 48)
            if mid == 1:
                xf = struct.unpack_from("<12f", data, inst + 32 + i * 64)
                self.assertEqual(xf[:3] + xf[4:7] + xf[8:11], (1, 0, 0, 0, 1, 0, 0, 0, 1))
                for j, pose in enumerate((blocked, clear)):
                    near, far = 0.0, 1.0
                    for eye, aim, shift, coords in zip(pose, pose[3:], xf[3::4], zip(*vertices)):
                        t = [(v + shift - eye) / (aim - eye) for v in (min(coords), max(coords))]
                        near, far = max(near, min(t)), min(far, max(t))
                    hits[j] += near <= far
            if any(struct.unpack_from("<3f", data, mat + material * 32 + 16)):
                total += struct.unpack_from("<I", data, offset(f"mesh/{mid}.mmesh") + 20)[0] // 3
        self.assertEqual(total, 10_240)
        self.assertGreater(hits[0], 0)
        self.assertEqual(hits[1], 0)

    def test_invalid_sample(self):
        for before, after in [("tlas=141", "tlas=12"), ("10240", "5120"), ("SIRIUS VOSE", "unknown"), ("MESH POOL", "using fallback mesh pool"),
                              ("source=", "source=other_"), ("rt=1", "rt=0"), ("swarm=0", "swarm=2500"),
                              ("frames=60", "frames=59"), ("avg_gpu_ms=5.0", "avg_gpu_ms=0.0"), ("1920", "1280"),
                              ("avg_wall_ms=5.1", "avg_wall_ms=0.0"), ("insts=141", "insts=142")]:
            def bad(*args, **kwargs):
                sample = telemetry(*args, **kwargs)
                sample.stdout = sample.stdout.replace(before, after)
                sample.stderr = sample.stderr.replace(before, after)
                return sample

            with self.subTest(before=before), patch.object(subprocess, "run", side_effect=bad), self.assertRaises(RuntimeError) as err:
                runner._run_cam_indoor(*[Path(".")] * 3, runner.DEFAULT_PAK, "test", "", 1920, 1080, 60, 16, True, False)
            if after == "5120":
                self.assertIn("--synthetic-emissive", str(err.exception))

    def test_fixed_exposure_direct_resolve(self):
        with patch.object(subprocess, "run", side_effect=telemetry), redirect_stdout(io.StringIO()):
            row = runner._run_cam_indoor(*[Path(".")] * 3, runner.DEFAULT_PAK, "test", "", 1920, 1080,
                                         60, 16, True, False, fixed_ev100=0.0)
        self.assertEqual(row["exposure"], {"mode": "fixed", "ev100": 0.0, "multiplier": 1.0, "auto_pass": False})
        self.assertIn("ResolveAndUI", row["passes_us"])
        self.assertNotIn("AutoExposure", row["passes_us"])

    def test_measured_tiers_and_external_scene(self):
        for synthetic in (True, False):
            def sample(*args, **kwargs):
                result = telemetry(*args, rt=synthetic, **kwargs)
                if not synthetic:
                    result.stderr = result.stderr.replace("10240", "5120").replace("141", "230")
                return result

            with self.subTest(synthetic=synthetic), tempfile.TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()):
                report = Path(tmp) / "report.md"
                scene = Path(tmp) / ("synthetic.mpak" if synthetic else "external scene.mpak")
                scene.write_bytes(b"fixture")
                args = ["bench", "--headless", "--include-tier0", "--write-md"]
                if not synthetic:
                    args += ["--pak", str(scene)]
                with patch.object(sys, "argv", args), patch.object(runner, "DEFAULT_PAK", Path(tmp) / "synthetic.mpak"), \
                     patch.object(runner, "DEFAULT_OUT_MD", report), patch.object(subprocess, "run", side_effect=sample):
                    self.assertEqual(runner.main(), 0)
                text = report.read_text()
                self.assertEqual(text.count("Tier-0 SDF"), 4 if synthetic else 3)
                self.assertEqual(text.count("Tier-1 RT"), 4 if synthetic else 0)
                self.assertEqual("cam4_ring_open" in text, synthetic)
                self.assertIn("10,240" if synthetic else "5,120", text)
                self.assertEqual("--synthetic-emissive" in text, synthetic)
                self.assertNotIn("ORCA", text)


if __name__ == "__main__":
    unittest.main()
