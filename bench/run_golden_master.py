#!/usr/bin/env python3
"""Permanent Sirius GI Golden Master Regression & Auto-Tuner against Mitsuba 3 EXR Suite.

Evaluates Malphas Sirius GI on all 12 Mitsuba 3 (4096-8192 spp) torture scenes stored under
`bench/.cache/golden_master/` and reports per-scene & aggregate NVIDIA FLIP, PSNR, RMSE,
energy conservation ratio, and GPU pass timings.
"""
from __future__ import annotations
import argparse
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "bench"))
import colab_sirius_oracle as oracle  # noqa: E402

DEFAULT_SUITE = ROOT / "bench" / ".cache" / "golden_master"
RE_SUMMARY = re.compile(r"BENCH_SUMMARY \| .*?avg_gpu_ms=([0-9.]+)")
RE_SIRIUS = re.compile(r"SiriusUpdate=([0-9.]+)us")
# The references hold area emitters only: every ray that leaves the room returns zero radiance.
BLACK_HDRI = b"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 4 +X 8\n" + bytes(4 * 8 * 4)


def eval_scene(
    name: str,
    meta: dict,
    suite_dir: Path,
    out_dir: Path,
    frames: int,
    disable_rt: bool = False,
    save_heatmaps: bool = False,
    shaders: Path = ROOT / "build/shaders",
) -> dict:
    sdir = suite_dir / "scenes" / name
    pak = sdir / f"{name}.mpak"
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
    if disable_rt:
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
        "--no-local-lights", "--hide-ui", "--fixed-ev100", "0.0",
        "--bench-frames", str(frames), "--bench-warmup", "0",
        "--headless-render",
        "--screenshot", str(out_ppm),
    ]
    proc = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
    combined = proc.stdout + "\n" + proc.stderr
    m_gpu = RE_SUMMARY.search(combined)
    m_sir = RE_SIRIUS.search(combined)
    avg_gpu_ms = float(m_gpu.group(1)) if m_gpu else 0.0
    sirius_us = float(m_sir.group(1)) if m_sir else 0.0

    ref = oracle._load_rgb_f32(ref_png)
    tst = oracle._load_rgb_f32(out_ppm)
    # Mask out empty exterior black border (where ref is pure 0 black outside open room front)
    mask = (ref.max(axis=-1) > 0.002)
    hmap = (out_dir / f"{name}_flip.png") if save_heatmaps else None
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
        "scene": name,
        "spp_ref": int(meta["spp"]),
        "frames": frames,
        "avg_gpu_ms": round(avg_gpu_ms, 3),
        "sirius_ms": round(sirius_us / 1000.0, 3),
        "flip_mean": full_m["flip_mean"],
        "flip_p95": full_m["flip_p95"],
        "psnr_db": full_m["psnr_db"],
        "roi_psnr_db": round(roi_psnr, 3),
        "energy_ratio": full_m["energy_ratio"],
        "roi_energy_ratio": round(roi_energy, 4),
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--suite", type=Path, default=DEFAULT_SUITE)
    ap.add_argument("--out", type=Path, default=ROOT / "build" / "golden_master_eval")
    ap.add_argument("--frames", type=int, default=128)
    ap.add_argument("--scenes", nargs="*", default=None, help="Optional subset of scene names")
    ap.add_argument("--disable-rt", action="store_true")
    ap.add_argument("--heatmaps", action="store_true")
    ap.add_argument("--out-json", type=Path, default=None)
    args = ap.parse_args()

    mpath = args.suite / "golden_master_manifest.json"
    if not mpath.is_file():
        print(f"Missing golden master manifest: {mpath}", file=sys.stderr)
        return 1
    manifest = json.loads(mpath.read_text(encoding="utf-8"))
    scene_items = list(manifest["scenes"].items())
    if args.scenes:
        wanted = set(args.scenes)
        scene_items = [(k, v) for k, v in scene_items if k in wanted]

    t0 = time.perf_counter()
    rows = []
    print(f"{'Scene':28s} | {'FLIP':>6s} | {'p95':>6s} | {'PSNR':>6s} | {'ROI_E':>6s} | {'GPU ms':>6s} | {'Sirius':>6s}", flush=True)
    print("-" * 82, flush=True)
    for name, meta in scene_items:
        r = eval_scene(name, meta, args.suite, args.out, args.frames, args.disable_rt, args.heatmaps)
        rows.append(r)
        fl = f"{r['flip_mean']:.4f}" if r["flip_mean"] is not None else "  n/a "
        fp = f"{r['flip_p95']:.4f}" if r["flip_p95"] is not None else "  n/a "
        print(f"{name:28s} | {fl:>6s} | {fp:>6s} | {r['roi_psnr_db']:6.2f} | {r['roi_energy_ratio']:6.3f} | {r['avg_gpu_ms']:6.2f} | {r['sirius_ms']:6.2f}", flush=True)

    flips = [r["flip_mean"] for r in rows if r["flip_mean"] is not None]
    mean_flip = round(float(np.mean(flips)), 5) if flips else None
    mean_psnr = round(float(np.mean([r["roi_psnr_db"] for r in rows])), 3)
    mean_energy = round(float(np.mean([r["roi_energy_ratio"] for r in rows])), 4)
    mean_gpu = round(float(np.mean([r["avg_gpu_ms"] for r in rows])), 3)
    mean_sir = round(float(np.mean([r["sirius_ms"] for r in rows])), 3)
    summary = {
        "frames": args.frames, "disable_rt": args.disable_rt,
        "mean_flip": mean_flip, "mean_roi_psnr_db": mean_psnr,
        "mean_roi_energy_ratio": mean_energy, "mean_gpu_ms": mean_gpu,
        "mean_sirius_ms": mean_sir, "elapsed_s": round(time.perf_counter() - t0, 2),
        "scenes": rows,
    }
    print("-" * 82)
    print(f"{'AGGREGATE (12 SCENES)':28s} | {mean_flip if mean_flip is not None else 0:6.4f} | {'':>6s} | {mean_psnr:6.2f} | {mean_energy:6.3f} | {mean_gpu:6.2f} | {mean_sir:6.2f}")
    if args.out_json:
        args.out_json.parent.mkdir(parents=True, exist_ok=True)
        args.out_json.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
