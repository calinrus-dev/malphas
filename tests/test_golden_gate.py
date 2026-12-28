"""The regression gate of bench/run_golden_master.py.

The references (70 MiB) and the RTX 3070 Ti are not in CI. There the real command line runs against a stand-in for
pal_posix that prints recorded log lines, and the image metrics are the ones measured on that GPU.
"""

from __future__ import annotations

import contextlib
import copy
import importlib.util
import io
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "bench"))
sys.path.insert(0, str(ROOT / "tests"))

from live_requirements import is_strict  # noqa: E402

try:
    import run_golden_master as gm
except ModuleNotFoundError as exc:
    if exc.name != "numpy":
        raise
    gm = None  # setUp fails each test: preflight.py takes an import error for a broken environment

BASELINE = ROOT / "bench" / "golden_master_rtx3070ti.json"
SCENE = "04_rough_metallic_gallery"  # Exposure moves its PSNR least: only the energy ratio shows it on T1.
MEASURED = {  # SCENE on T1 with each fault, RTX 3070 Ti Laptop, 64 frames
    "exposure": {"roi_psnr_db": 23.47, "roi_energy_ratio": 0.8719},
    "wrong-scene": {"roi_psnr_db": 9.418, "roi_energy_ratio": 0.2168},
}
HAZARD = "Validation Error: [ SYNC-HAZARD-READ-AFTER-WRITE ] | MessageID = 0xe4d96472"
LAYOUT = "VUID-vkCmdBeginRendering-pRenderingInfo-09592(ERROR / SPEC): msgNum: 1"
SPEC_LINK = "The Vulkan spec states: ... (https://docs.vulkan.org/spec/latest/chapters/x.html#VUID-vkCmdDraw-None-02699)"
DRAW = "Validation Error: [ VUID-vkCmdDraw-None-02699 ] | MessageID = 0x1"
FAKE_PAL = """#!/bin/sh
rt=1; [ -n "${MALPHAS_DISABLE_RT+x}" ] && rt=0
blas=$((rt * 8)); [ -e "$(dirname "$0")/no_blas" ] && blas=0
while [ $# -gt 0 ]; do
  case $1 in --pak) pak=$2;; --fixed-ev100) ev=$2;; --screenshot) shot=$2;; esac
  shift
done
echo 'WORKBENCH LIVE | BACKEND=headless_vk GPU="NVIDIA GeForce RTX 3070 Ti Laptop GPU" VK=1.4 TIER=1 SG=32 XFER=0x6(REBAR=1,ASYNC=1,UMA=0)'
echo "GPU_TELEMETRY | vram_used=76.95MiB | swarm=0(evts=0) pbr_tex=0 rt=$rt(blas=$blas) | SiriusUpdate=560.0us"
echo "BENCH_SUMMARY | label=scene res=960x540 frames=64 avg_gpu_ms=1.310"
[ -n "$VK_INSTANCE_LAYERS" ] && cat "$(dirname "$0")/validation.log" >&2
echo "$rt $ev $pak" > "$shot"
"""


class GoldenGateTests(unittest.TestCase):
    def setUp(self) -> None:
        if gm is None:
            self.fail("bench/run_golden_master.py must not require numpy at import time for --check")
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.tmp = Path(folder.name)
        self.baseline = json.loads(BASELINE.read_text(encoding="utf-8"))
        pal = self.tmp / "build" / "verify" / "pal_posix"
        pal.parent.mkdir(parents=True)
        pal.write_text(FAKE_PAL, encoding="utf-8")
        pal.chmod(0o755)
        self.validation_log = pal.with_name("validation.log")
        self.validation_log.write_text("", encoding="utf-8")
        for name in self.baseline["T1"]:
            (self.tmp / "scenes" / name).mkdir(parents=True)
        scene = {"spp": 4096, "width": 960, "height": 540, "cam_lookat": "0,1.5,4,0,1.5,0,45"}
        (self.tmp / "golden_master_manifest.json").write_text(
            json.dumps({"scenes": dict.fromkeys(self.baseline["T1"], scene)}), encoding="utf-8"
        )
        self.blank = False

    def measure(self, ref_png: Path, out_ppm: Path, _heatmap: Path | None) -> dict:
        """The metrics of the frame that the stand-in was asked for."""
        rt, ev100, pak = out_ppm.read_text(encoding="utf-8").split()
        name = ref_png.parent.name
        metrics = dict(self.baseline[f"T{rt}"][name])
        if Path(pak).stem != name:
            metrics |= MEASURED["wrong-scene"]
        elif float(ev100) != 0.0:
            metrics |= MEASURED["exposure"]
        return {"blank": self.blank, "flip_p95": None, "psnr_db": 0.0, "energy_ratio": 1.0, **metrics}

    def run_gate(self, *args: object, layer: bool = False, check: Path = BASELINE) -> tuple[int, str]:
        argv = ["run_golden_master.py", "--suite", self.tmp, "--out", self.tmp / "out", *args]
        if "--write-baseline" not in args:
            argv += ["--check", check]
        out = io.StringIO()
        with (
            mock.patch.object(sys, "argv", [str(arg) for arg in argv]),
            mock.patch.object(gm, "ROOT", self.tmp),
            mock.patch.object(gm, "measure", self.measure),
            mock.patch.object(gm, "has_validation_layer", lambda: layer),
            contextlib.redirect_stdout(out), contextlib.redirect_stderr(out),
        ):
            return gm.main(), out.getvalue()

    def rows(self) -> list[dict]:
        """A T1 run with the metrics of the baseline."""
        run = {"tier": "T1", "blas": 8, "blank": False, "validation_errors": [], "gpu": self.baseline["gpu"]}
        return [{"scene": name, **run, **row} for name, row in self.baseline["T1"].items()]

    def write_baseline(self, baseline: object) -> Path:
        path = self.tmp / "edited.json"
        path.write_text(json.dumps(baseline), encoding="utf-8")
        return path

    def assert_red(self, result: tuple[int, str], *messages: str) -> None:
        self.assertEqual(result[0], 1, result[1])
        self.assertNotIn("PASS GOLDEN MASTER", result[1])
        for message in messages:
            self.assertIn(message, result[1])

    def test_committed_baseline_covers_every_scene_on_both_tiers(self) -> None:
        self.assertEqual(set(self.baseline), {"gpu", "frames", "T1", "T0"})
        self.assertIn("RTX 3070 Ti", self.baseline["gpu"])
        self.assertEqual(list(self.baseline["T1"]), list(self.baseline["T0"]))
        self.assertEqual([name[:2] for name in self.baseline["T1"]], [f"{i:02d}" for i in range(1, 13)])
        for tier in ("T1", "T0"):
            for name, row in self.baseline[tier].items():
                with self.subTest(tier=tier, scene=name):
                    self.assertEqual(set(row), set(gm.TOLERANCES))
                    self.assertTrue(20.0 < row["roi_psnr_db"] < 60.0, row)
                    self.assertTrue(0.2 < row["roi_energy_ratio"] < 1.3, row)
                    self.assertTrue(0.0 < row["flip_mean"] < 0.3, row)

    def test_matching_run_passes_and_can_become_the_baseline(self) -> None:
        code, out = self.run_gate("--both-tiers")
        self.assertEqual(code, 0, out)
        self.assertIn("PASS GOLDEN MASTER | T1+T0 12 scenes", out)
        written = self.tmp / "baseline.json"
        code, out = self.run_gate("--write-baseline", written, "--frames", "64")
        self.assertEqual(code, 0, out)
        self.assertEqual(written.read_text(encoding="utf-8"), BASELINE.read_text(encoding="utf-8"))

    def test_each_injected_fault_fails(self) -> None:
        energy, psnr = f"FAIL T1 {SCENE}: roi_energy_ratio", f"FAIL T1 {SCENE}: roi_psnr_db"
        for fault, messages in {
            "exposure": [energy], "wrong-scene": [energy, psnr],
            "tier-swap": [f"FAIL T1 {SCENE}: rendered on T0, expected T1"],
        }.items():
            with self.subTest(fault=fault):
                self.assert_red(self.run_gate("--scenes", SCENE, "--inject-fault", fault), *messages)
        self.assert_red(
            self.run_gate("--disable-rt", "--scenes", SCENE, "--inject-fault", "tier-swap"), "rendered on T1, expected T0"
        )

    def test_ray_query_without_blas_fails(self) -> None:
        (self.validation_log.parent / "no_blas").touch()
        self.assert_red(self.run_gate("--both-tiers"), f"FAIL T1 {SCENE}: rendered on T1 with blas=0 (BLAS build failed)")
        code, out = self.run_gate("--disable-rt")
        self.assertEqual(code, 0, out)

    def test_validation_errors_fail_and_a_missing_layer_fails_only_when_required(self) -> None:
        one = ("--scenes", SCENE)
        self.assertEqual(self.run_gate(*one, "--require-validation", layer=True)[0], 0)
        for log, count in (
            (HAZARD, 1), (LAYOUT, 1), (f"{LAYOUT} {SPEC_LINK}", 1), (f"{DRAW}\nvkCmdDraw(): ...\n{SPEC_LINK}", 1),
            (f"{DRAW}\n{SPEC_LINK}\n{HAZARD}", 2),
        ):
            with self.subTest(log=log):
                self.validation_log.write_text(log + "\n", encoding="utf-8")
                self.assert_red(
                    self.run_gate(*one, "--sync-validation", layer=True), f"{count} Vulkan validation errors", log.splitlines()[0]
                )
        self.assert_red(self.run_gate(*one, "--require-validation"), "VK_LAYER_KHRONOS_validation is not installed")
        code, out = self.run_gate(*one, "--sync-validation")
        self.assertEqual(code, 0, out)
        self.assertIn("sync validation off", out)

    def test_incomplete_or_invalid_runs_fail(self) -> None:
        rows, names = self.rows(), list(self.baseline["T1"])
        self.assertEqual(gm.check_rows(rows, self.baseline, "T1", names), [])
        self.assertEqual(gm.check_rows(rows[1:], self.baseline, "T1", names), [f"T1 {names[0]}: not rendered"])
        self.assertIn("rendered on llvmpipe", gm.check_rows([rows[0] | {"gpu": "llvmpipe"}], self.baseline, "T1", names[:1])[0])

        short = copy.deepcopy(self.baseline)
        del short["T1"][SCENE]
        self.assert_red(self.run_gate(check=self.write_baseline(short)), f"T1 {SCENE}: not in the baseline")
        for empty in ({}, None):
            self.assert_red(self.run_gate(check=self.write_baseline(empty)), "is not a baseline, it lacks: T0, T1, frames, gpu")
        self.blank = True
        self.assert_red(self.run_gate("--scenes", SCENE), "blank frame")
        written = self.tmp / "blank.json"
        self.assertEqual(self.run_gate("--write-baseline", written)[0], 1)
        self.assertFalse(written.exists())

    def test_missing_flip_warns(self) -> None:
        partial = copy.deepcopy(self.baseline)
        partial["T1"][SCENE]["flip_mean"] = None
        code, out = self.run_gate(check=self.write_baseline(partial))
        self.assertEqual(code, 0, out)
        self.assertIn("WARN T1: FLIP not checked in 1 of 12 scenes, the baseline has no value", out)
        self.assertIn("FLIP incomplete (see WARN)", out)
        self.assertNotIn("WARN", self.run_gate()[1])
        measured = self.measure
        self.measure = lambda *args: measured(*args) | {"flip_mean": None}
        written = self.tmp / "no_flip.json"
        for args in (("--both-tiers",), ("--write-baseline", written, "--frames", "64")):
            code, out = self.run_gate(*args)
            self.assertEqual(code, 0, out)
            for tier in ("T1", "T0"):
                self.assertIn(f"WARN {tier}: FLIP not checked in 12 of 12 scenes, this run has no value", out)

    def test_mean_tolerance_needs_every_scene(self) -> None:
        rows, names = self.rows(), list(self.baseline["T1"])
        for row in rows:
            row["roi_psnr_db"] -= 0.2
        self.assertEqual(gm.check_rows(rows[:11], self.baseline, "T1", names[:11]), [])
        errors = gm.check_rows(rows, self.baseline, "T1", names)
        self.assertEqual([error.split(":")[0] for error in errors], ["T1 mean"])

    def test_tolerances(self) -> None:
        names = list(self.baseline["T1"])
        for metric, delta, scenes, failures in (
            ("roi_psnr_db", -0.2, 1, []), ("roi_psnr_db", -0.3, 1, [names[0]]), ("roi_psnr_db", 3.0, 12, []),
            ("roi_psnr_db", -0.2, 12, ["mean"]),  # too small for a scene, too common for noise
            ("roi_energy_ratio", 0.015, 1, []), ("roi_energy_ratio", 0.03, 1, [names[0]]), ("roi_energy_ratio", -0.03, 1, [names[0]]),
            ("flip_mean", 0.004, 1, []), ("flip_mean", 0.006, 1, [names[0]]), ("flip_mean", -0.05, 12, []),
            ("flip_mean", None, 12, []),  # flip_evaluator is optional
            *((metric, value, 1, [names[0], "mean"]) for metric in gm.TOLERANCES for value in (float("nan"), float("inf"), -float("inf"))),
        ):
            rows = self.rows()
            for row in rows[:scenes]:
                row[metric] = None if delta is None else row[metric] + delta
            with self.subTest(metric=metric, delta=delta, scenes=scenes):
                errors = gm.check_rows(rows, self.baseline, "T1", names)
                self.assertEqual([error.split(":")[0] for error in errors], [f"T1 {name}" for name in failures], errors)


def _can_render_references() -> bool:
    if gm is None or is_strict() or not (gm.DEFAULT_SUITE / "golden_master_manifest.json").is_file():
        return False
    if any(importlib.util.find_spec(module) is None for module in ("numpy", "PIL")):
        return False
    pal = ROOT / "build" / "verify" / "pal_posix"
    if not pal.is_file() or not (ROOT / "build" / "host-player" / "libmalphas_core.so").is_file():
        return False
    probe = subprocess.run([str(pal), "--headless-check"], capture_output=True, text=True, timeout=30, check=False)
    return "RTX 3070 Ti" in probe.stdout


if _can_render_references():  # Not a skip: strict runs, CI among them, never have the reference cache.

    class LiveGoldenGateTests(unittest.TestCase):
        def test_one_scene_passes_and_each_fault_fails(self) -> None:
            for fault in (None, *gm.FAULTS):
                with self.subTest(fault=fault), tempfile.TemporaryDirectory() as tmp:
                    proc = subprocess.run([
                        sys.executable, str(ROOT / "bench" / "run_golden_master.py"), "--check", str(BASELINE), "--both-tiers",
                        "--scenes", SCENE, "--out", tmp, *(["--inject-fault", fault] if fault else []),
                    ], capture_output=True, text=True, timeout=120, check=False)
                    self.assertEqual(proc.returncode, 1 if fault else 0, proc.stdout + proc.stderr)
                    if fault:
                        self.assertIn(f"FAIL T1 {SCENE}", proc.stderr)
                        self.assertIn(f"FAIL T0 {SCENE}", proc.stderr)


if __name__ == "__main__":
    unittest.main()
