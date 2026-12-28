#!/usr/bin/env python3
"""Permanent Sirius GI Golden Master Regression & Auto-Tuner against Mitsuba 3 EXR Suite.

Evaluates Malphas Sirius GI on all 12 Mitsuba 3 (4096-8192 spp) torture scenes stored under
`bench/.cache/golden_master/` and reports per-scene & aggregate NVIDIA FLIP, PSNR, RMSE,
energy conservation ratio, and GPU pass timings. `--check` compares a run with a committed baseline
and fails on a loss of quality, the wrong ray tracing tier or a Vulkan validation error.
"""
from __future__ import annotations
import argparse
import ctypes
import json
import math
import os
import re
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "bench"))

DEFAULT_SUITE = ROOT / "bench" / ".cache" / "golden_master"
RE_SUMMARY = re.compile(r"BENCH_SUMMARY \| .*?avg_gpu_ms=([0-9.]+)")
RE_SIRIUS = re.compile(r"SiriusUpdate=([0-9.]+)us")
# The references hold area emitters only: every ray that leaves the room returns zero radiance.
BLACK_HDRI = b"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 4 +X 8\n" + bytes(4 * 8 * 4)
RE_GPU = re.compile(r'WORKBENCH LIVE \|.*? GPU="([^"]*)"')
# `TIER=` in the startup line is what the device supports. This field is what the frames used.
RE_RT = re.compile(r"GPU_TELEMETRY \|.*? rt=([01])\(blas=(\d+)\)")
# One match per message: newer layers print the link to the specification (`#VUID-`) on a line of its own.
RE_VALIDATION = re.compile(r"^.*(?:(?<!#)VUID-|SYNC-HAZARD|Validation Error).*$", re.MULTILINE)
VALIDATION_LAYER = "VK_LAYER_KHRONOS_validation"
# Older layers read only VK_LAYER_ENABLES. Newer ones accept both.
SYNC_VALIDATION_ENV = {
    "VK_INSTANCE_LAYERS": VALIDATION_LAYER,
    "VK_KHRONOS_VALIDATION_VALIDATE_SYNC": "true",
    "VK_LAYER_ENABLES": "VK_VALIDATION_FEATURE_ENABLE_SYNCHRONIZATION_VALIDATION_EXT",
}
FAULTS = ("exposure", "wrong-scene", "tier-swap")
FAULT_EV100 = "0.515"  # 2^-0.515 = 0.7
# metric: (tolerance per scene, tolerance of the mean of all scenes, direction of a regression; 0 means both)
TOLERANCES = {
    "roi_psnr_db": (0.25, 0.1, -1),
    "roi_energy_ratio": (0.02, 0.01, 0),
    "flip_mean": (0.005, 0.002, 1),
}


def has_validation_layer() -> bool:
    class LayerProperties(ctypes.Structure):
        _fields_ = [("name", ctypes.c_char * 256), ("versions", ctypes.c_uint32 * 2), ("description", ctypes.c_char * 256)]

    try:
        enumerate_layers = ctypes.CDLL("libvulkan.so.1").vkEnumerateInstanceLayerProperties
    except OSError:
        return False
    count = ctypes.c_uint32()
    enumerate_layers(ctypes.byref(count), None)
    layers = (LayerProperties * count.value)()
    enumerate_layers(ctypes.byref(count), layers)
    return VALIDATION_LAYER.encode() in [layer.name for layer in layers]


def run_errors(row: dict, tier: str) -> list[str]:
    """What makes a run invalid, whatever its image looks like."""
    errors = []
    if row["tier"] != tier:
        errors.append(f"rendered on {row['tier']}, expected {tier}")
    elif tier == "T1" and row["blas"] == 0:
        errors.append("rendered on T1 with blas=0 (BLAS build failed)")
    if row["blank"]:
        errors.append("blank frame")
    if row["validation_errors"]:
        errors.append(f"{len(row['validation_errors'])} Vulkan validation errors, first: {row['validation_errors'][0]}")
    return [f"{tier} {row['scene']}: {error}" for error in errors]


def check_rows(rows: list[dict], baseline: dict, tier: str, scenes: list[str]) -> list[str]:
    """Regressions of `rows` against the baseline of one tier, over the scenes that had to run.

    The tolerance of the mean is for all the scenes of the baseline. One scene can move the mean of a subset past it, so
    a subset is checked per scene only.
    """
    expected, live = baseline[tier], {row["scene"]: row for row in rows}
    errors = [f"{tier} {name}: not rendered" for name in scenes if name not in live]
    errors += [f"{tier} {name}: not in the baseline" for name in live if name not in expected]
    shared = [name for name in scenes if name in live and name in expected]
    for name in shared:
        errors += run_errors(live[name], tier)
        if live[name]["gpu"] != baseline["gpu"]:
            errors.append(f"{tier} {name}: rendered on {live[name]['gpu']}, the baseline is from {baseline['gpu']}")
    for metric, (scene_tol, mean_tol, sign) in TOLERANCES.items():
        pairs = [(name, live[name][metric], expected[name][metric]) for name in shared]
        if metric == "flip_mean":  # flip_warnings reports the scenes without it
            pairs = [pair for pair in pairs if None not in pair]
        checks = [(*pair, scene_tol) for pair in pairs]
        if pairs and len(pairs) == len(expected):
            checks.append(("mean", *(sum(pair[i] for pair in pairs) / len(pairs) for i in (1, 2)), mean_tol))
        for name, got, want, tol in checks:
            delta = got - want
            if not math.isfinite(delta) or (sign * delta if sign else abs(delta)) > tol:
                errors.append(f"{tier} {name}: {metric} {got:.4f}, baseline {want:.4f} ({delta:+.4f}, tolerance {tol})")
    return errors


def flip_warnings(rows: list[dict], expected: dict, tier: str) -> list[str]:
    """flip_evaluator is optional: a scene without FLIP on either side is not compared, and the run says so."""
    values = {
        "this run": [row["flip_mean"] for row in rows],
        "the baseline": [expected[row["scene"]]["flip_mean"] for row in rows if row["scene"] in expected],
    }
    return [f"{tier}: FLIP not checked in {flips.count(None)} of {len(rows)} scenes, {side} has no value"
            for side, flips in values.items() if None in flips]


def baseline_text(tiers: dict[str, list[dict]], frames: int) -> str:
    """One line per scene, so that a diff of the baseline shows which scenes moved."""
    blocks = [f'"gpu": {json.dumps(tiers["T1"][0]["gpu"])}', f'"frames": {frames}']
    for tier, rows in tiers.items():
        lines = [f'  "{row["scene"]}": {json.dumps({m: row[m] for m in TOLERANCES})}' for row in rows]
        blocks.append(f'"{tier}": {{\n' + ",\n".join(lines) + "\n}")
    return "{\n" + ",\n".join(blocks) + "\n}\n"


def eval_scene(
    name: str,
    meta: dict,
    suite_dir: Path,
    out_dir: Path,
    frames: int,
    disable_rt: bool = False,
    save_heatmaps: bool = False,
    shaders: Path = ROOT / "build/shaders",
    fault: str | None = None,
    sync_validation: bool = False,
) -> dict:
    sdir = suite_dir / "scenes" / name
    pak = sdir / f"{name}.mpak"
    if fault == "wrong-scene":
        others = sorted(p.name for p in (suite_dir / "scenes").iterdir())
        other = others[(others.index(name) + 1) % len(others)]
        pak = suite_dir / "scenes" / other / f"{other}.mpak"
    ref_png = sdir / "beauty_agx.png"
    w, h = int(meta["width"]), int(meta["height"])
    out_ppm = out_dir / f"{name}_f{frames}.ppm"
    out_ppm.parent.mkdir(parents=True, exist_ok=True)
    black_hdri = out_dir / "black.hdr"
    black_hdri.write_bytes(BLACK_HDRI)

    env = os.environ.copy()
    env.pop("WAYLAND_DISPLAY", None)
    env.pop("DISPLAY", None)
    env["MALPHAS_GPU_TELEMETRY"] = "1"
    if sync_validation:
        env.update(SYNC_VALIDATION_ENV)
    if disable_rt != (fault == "tier-swap"):
        env["MALPHAS_DISABLE_RT"] = "1"
    else:
        env.pop("MALPHAS_DISABLE_RT", None)

    cmd = [
        str(ROOT / "build/verify/pal_posix"),
        "--core", str(ROOT / "build/host-player/libmalphas_core.so"),
        "--shaders", str(shaders),
        "--pak", str(pak),
        "--swarm", "0",
        "--width", str(w), "--height", str(h),
        "--cam-lookat", meta["cam_lookat"],
        "--no-sun", "--hdri", str(black_hdri),
        "--no-local-lights", "--hide-ui", "--fixed-ev100", FAULT_EV100 if fault == "exposure" else "0.0",
        "--bench-frames", str(frames), "--bench-warmup", "0",
        "--headless-render",
        "--screenshot", str(out_ppm),
    ]
    out_ppm.unlink(missing_ok=True)
    proc = subprocess.run(cmd, env=env, capture_output=True, text=True, check=False)
    combined = proc.stdout + "\n" + proc.stderr
    if proc.returncode != 0 or not out_ppm.is_file():
        raise SystemExit(f"{name}: pal_posix exited with {proc.returncode}\n{combined[-2000:]}")
    m_gpu = RE_SUMMARY.search(combined)
    m_sir = RE_SIRIUS.search(combined)
    avg_gpu_ms = float(m_gpu.group(1)) if m_gpu else 0.0
    sirius_us = float(m_sir.group(1)) if m_sir else 0.0

    m_rt = RE_RT.search(combined)
    m_dev = RE_GPU.search(combined)
    return {
        "scene": name,
        "spp_ref": int(meta["spp"]),
        "frames": frames,
        "gpu": m_dev.group(1) if m_dev else "unknown",
        "tier": f"T{m_rt.group(1)}" if m_rt else "unknown",
        "blas": int(m_rt.group(2)) if m_rt else 0,
        "validation_errors": RE_VALIDATION.findall(combined),
        "avg_gpu_ms": round(avg_gpu_ms, 3),
        "sirius_ms": round(sirius_us / 1000.0, 3),
        **measure(ref_png, out_ppm, (out_dir / f"{name}_flip.png") if save_heatmaps else None),
    }


def measure(ref_png: Path, out_ppm: Path, hmap: Path | None) -> dict:
    # Imported here because CI tests the gate with a Python that has no numpy.
    import colab_sirius_oracle as oracle
    import numpy as np

    ref = oracle._load_rgb_f32(ref_png)
    tst = oracle._load_rgb_f32(out_ppm)
    # Mask out empty exterior black border (where ref is pure 0 black outside open room front)
    mask = (ref.max(axis=-1) > 0.002)
    full_m = oracle.evaluate_pair(ref, tst, hmap)

    # Interior-only ROI metrics (ignoring outer black background outside open Cornell-style boxes)
    if mask.mean() > 0.15 and mask.mean() < 0.99:
        diff = tst[mask] - ref[mask]
        mse = float(np.mean(diff * diff))
        roi_psnr = 99.0 if mse <= 1e-12 else float(-10.0 * np.log10(mse))
        ref_l = oracle._srgb_to_linear(np.clip(ref[mask], 0.0, 1.0))
        tst_l = oracle._srgb_to_linear(np.clip(tst[mask], 0.0, 1.0))
        lw = np.array([0.2126, 0.7152, 0.0722], dtype=np.float32)
        roi_energy = float(np.mean(tst_l @ lw) / max(float(np.mean(ref_l @ lw)), 1e-6))
    else:
        roi_psnr = float(full_m["psnr_db"] or 0.0)
        roi_energy = float(full_m["energy_ratio"] or 1.0)

    return {
        "blank": bool(tst.max() == tst.min()),
        "flip_mean": full_m["flip_mean"],
        "flip_p95": full_m["flip_p95"],
        "psnr_db": full_m["psnr_db"],
        "roi_psnr_db": round(roi_psnr, 3),
        "energy_ratio": full_m["energy_ratio"],
        "roi_energy_ratio": round(roi_energy, 4),
    }


def run_tier(args: argparse.Namespace, scenes: dict[str, dict], disable_rt: bool, sync_validation: bool) -> dict:
    t0 = time.perf_counter()
    rows = []
    print(f"{'Scene':28s} | {'FLIP':>6s} | {'p95':>6s} | {'PSNR':>6s} | {'ROI_E':>6s} | {'GPU ms':>6s} | {'Sirius':>6s}", flush=True)
    print("-" * 82, flush=True)
    for name, meta in scenes.items():
        r = eval_scene(name, meta, args.suite, args.out, args.frames, disable_rt, args.heatmaps,
                       fault=args.inject_fault, sync_validation=sync_validation)
        rows.append(r)
        fl = f"{r['flip_mean']:.4f}" if r["flip_mean"] is not None else "  n/a "
        fp = f"{r['flip_p95']:.4f}" if r["flip_p95"] is not None else "  n/a "
        print(f"{name:28s} | {fl:>6s} | {fp:>6s} | {r['roi_psnr_db']:6.2f} | {r['roi_energy_ratio']:6.3f} | {r['avg_gpu_ms']:6.2f} | {r['sirius_ms']:6.2f}", flush=True)

    def mean(key: str, digits: int) -> float | None:
        values = [r[key] for r in rows if r[key] is not None]
        return round(sum(values) / len(values), digits) if values else None

    summary = {
        "frames": args.frames, "disable_rt": disable_rt,
        "mean_flip": mean("flip_mean", 5), "mean_roi_psnr_db": mean("roi_psnr_db", 3),
        "mean_roi_energy_ratio": mean("roi_energy_ratio", 4), "mean_gpu_ms": mean("avg_gpu_ms", 3),
        "mean_sirius_ms": mean("sirius_ms", 3), "elapsed_s": round(time.perf_counter() - t0, 2),
        "scenes": rows,
    }
    print("-" * 82)
    print(f"{f'AGGREGATE ({len(rows)} SCENES)':28s} | {summary['mean_flip'] or 0:6.4f} | {'':>6s} | {summary['mean_roi_psnr_db']:6.2f} | {summary['mean_roi_energy_ratio']:6.3f} | {summary['mean_gpu_ms']:6.2f} | {summary['mean_sirius_ms']:6.2f}")
    return summary


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--suite", type=Path, default=DEFAULT_SUITE)
    ap.add_argument("--out", type=Path, default=ROOT / "build" / "golden_master_eval")
    ap.add_argument("--frames", type=int, default=None, help="Default: the frames of the --check baseline, or 128")
    ap.add_argument("--scenes", nargs="*", default=None, help="Optional subset of scene names")
    ap.add_argument("--disable-rt", action="store_true")
    ap.add_argument("--both-tiers", action="store_true", help="Run T1 (ray query), then T0 (MALPHAS_DISABLE_RT=1)")
    ap.add_argument("--heatmaps", action="store_true")
    ap.add_argument("--out-json", type=Path, default=None)
    ap.add_argument("--check", type=Path, metavar="BASELINE", help="Fail on a regression against this baseline")
    ap.add_argument("--write-baseline", type=Path, metavar="BASELINE", help="Run every scene on both tiers and save the result")
    ap.add_argument("--sync-validation", action="store_true", help="Fail on Vulkan validation errors, if the layer is installed")
    ap.add_argument("--require-validation", action="store_true", help="Like --sync-validation, and fail without the layer")
    ap.add_argument("--inject-fault", choices=FAULTS, help="Break the render on purpose: --check must fail")
    args = ap.parse_args()
    if args.write_baseline and (args.check or args.scenes or args.inject_fault or args.disable_rt):
        ap.error("--write-baseline runs every scene on both tiers without faults")

    mpath = args.suite / "golden_master_manifest.json"
    if not mpath.is_file():
        print(f"Missing golden master manifest: {mpath}", file=sys.stderr)
        return 1
    scenes = json.loads(mpath.read_text(encoding="utf-8"))["scenes"]
    if args.scenes:
        if unknown := set(args.scenes) - set(scenes):
            ap.error(f"unknown scenes: {', '.join(sorted(unknown))}")
        scenes = {k: v for k, v in scenes.items() if k in args.scenes}
    baseline = json.loads(args.check.read_text(encoding="utf-8")) if args.check else None
    if args.check and (missing := {"gpu", "frames", "T1", "T0"} - set(baseline or ())):
        print(f"FAIL {args.check} is not a baseline, it lacks: {', '.join(sorted(missing))}", file=sys.stderr)
        return 1
    if baseline is not None and args.frames not in (None, baseline["frames"]):
        ap.error(f"the baseline has {baseline['frames']} frames")
    args.frames = args.frames or (baseline["frames"] if baseline is not None else 128)

    sync_validation = args.sync_validation or args.require_validation
    if sync_validation and not has_validation_layer():
        print(f"{VALIDATION_LAYER} is not installed: no synchronization validation", file=sys.stderr)
        if args.require_validation:
            return 1
        sync_validation = False

    tiers = ("T1", "T0") if args.both_tiers or args.write_baseline else ("T0" if args.disable_rt else "T1",)
    runs = {tier: run_tier(args, scenes, tier == "T0", sync_validation) for tier in tiers}
    if args.out_json:
        args.out_json.parent.mkdir(parents=True, exist_ok=True)
        args.out_json.write_text(json.dumps(runs if len(runs) > 1 else runs[tiers[0]], indent=2) + "\n", encoding="utf-8")

    errors, warnings = [], []
    for tier, run in runs.items():
        if args.check or args.write_baseline:
            warnings += flip_warnings(run["scenes"], baseline[tier] if baseline is not None else {}, tier)
        if baseline is not None:
            errors += check_rows(run["scenes"], baseline, tier, args.scenes or list(baseline[tier]))
        elif args.write_baseline or sync_validation:
            errors += [error for row in run["scenes"] for error in run_errors(row, tier)]
    for warning in warnings:
        print(f"WARN {warning}", file=sys.stderr)
    for error in errors:
        print(f"FAIL {error}", file=sys.stderr)
    if baseline is not None and not errors:
        flip = ", FLIP incomplete (see WARN)" if warnings else ""
        print(f"PASS GOLDEN MASTER | {'+'.join(tiers)} {len(scenes)} scenes, sync validation {'on' if sync_validation else 'off'}{flip}")
    if args.write_baseline and not errors:
        args.write_baseline.write_text(baseline_text({tier: run["scenes"] for tier, run in runs.items()}, args.frames), encoding="utf-8")
    return 1 if errors else 0


if __name__ == "__main__":
    raise SystemExit(main())
