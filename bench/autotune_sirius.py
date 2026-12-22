#!/usr/bin/env python3
"""Automated Sirius GI & Shader Occupancy Auto-Tuner against Mitsuba 3 Golden Master Suite.

Sweeps:
  1. GI hyperparameter candidates (spatial radius, temporal M cap, Jacobian clamp,
     SVGF edge-stopping & temporal blend, World Cache blend, ReSTIR weight clamp)
     measuring aggregate NVIDIA FLIP, PSNR, and energy balance across Golden Master scenes.
  2. Shader workgroup shapes & SPIR-V optimization flags measuring SPIR-V size and
     live Vulkan GPU pass timings (SiriusUpdate us / total GPU ms).
"""
from __future__ import annotations
import argparse
import json
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "bench"))
import run_golden_master as gm  # noqa: E402


def rebuild_shaders(extra_env: dict[str, str] | None = None) -> float:
    t0 = time.perf_counter()
    env = dict(**__import__("os").environ)
    if extra_env:
        env.update(extra_env)
    subprocess.run(["pixi", "run", "build-shaders"], cwd=ROOT, env=env, check=True, capture_output=True)
    return time.perf_counter() - t0


def score_battery(suite_dir: Path, scene_names: list[str], frames: int, out_dir: Path) -> dict:
    manifest = json.loads((suite_dir / "golden_master_manifest.json").read_text(encoding="utf-8"))
    rows = []
    for name in scene_names:
        rows.append(gm.eval_scene(name, manifest["scenes"][name], suite_dir, out_dir, frames))
    flips = [r["flip_mean"] for r in rows if r["flip_mean"] is not None]
    mean_flip = sum(flips) / max(len(flips), 1)
    mean_psnr = sum(r["roi_psnr_db"] for r in rows) / len(rows)
    mean_e_err = sum(abs(r["roi_energy_ratio"] - 1.0) for r in rows) / len(rows)
    mean_gpu = sum(r["avg_gpu_ms"] for r in rows) / len(rows)
    mean_sir = sum(r["sirius_ms"] for r in rows) / len(rows)
    return {
        "mean_flip": round(mean_flip, 5),
        "mean_psnr": round(mean_psnr, 3),
        "mean_energy_abs_err": round(mean_e_err, 4),
        "mean_gpu_ms": round(mean_gpu, 3),
        "mean_sirius_ms": round(mean_sir, 3),
        "per_scene": {r["scene"]: {"flip": r["flip_mean"], "psnr": r["roi_psnr_db"], "e": r["roi_energy_ratio"], "sir_ms": r["sirius_ms"]} for r in rows},
    }


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--suite", type=Path, default=gm.DEFAULT_SUITE)
    ap.add_argument("--frames", type=int, default=96)
    ap.add_argument("--out-json", type=Path, default=ROOT / "build" / "sirius_autotune_report.json")
    args = ap.parse_args()

    # Diverse 6-scene fast calibration subset covering all GI regimes:
    # classic bounce, glossy metals, narrow slit, small area contact, thin wall leak, high-contrast alcove
    tune_scenes = [
        "01_cornell_classic",
        "02_cornell_glossy_boxes",
        "03_slit_aperture_indirect",
        "05_small_area_contact",
        "07_thin_wall_leak_test",
        "12_high_contrast_alcove",
    ]
    out_dir = ROOT / "build" / "autotune_tmp"
    out_dir.mkdir(parents=True, exist_ok=True)

    # Snapshot shaders we will perturb
    targets = {
        "reuse": ROOT / "shaders/sirius_reuse.slang",
        "restir": ROOT / "shaders/sirius_restir.slang",
        "denoise": ROOT / "shaders/sirius_denoise.slang",
        "resolve": ROOT / "shaders/visibility_resolve.slang",
    }
    orig = {k: p.read_text(encoding="utf-8") for k, p in targets.items()}
    report: dict = {"tune_scenes": tune_scenes, "frames": args.frames, "candidates": []}

    # Inspect key constants present in shaders
    candidates: list[tuple[str, dict[str, list[tuple[str, str]]]]] = [
        ("baseline_current", {}),
        ("clamp_W_64_both", {
            "restir": [("clamp(w_tot / tp_di, 0.0f, 32.0f)", "clamp(w_tot / tp_di, 0.0f, 64.0f)"),
                       ("clamp(w_tot / tp_gi, 0.0f, 32.0f)", "clamp(w_tot / tp_gi, 0.0f, 64.0f)")],
            "reuse": [("clamp(w_sum / acc.target_p, 0.0f, 16.0f)", "clamp(w_sum / acc.target_p, 0.0f, 64.0f)")],
        }),
        ("temporal_M_24_jac_20", {
            "reuse": [("min(prev.m_and_flags & 0xFFFFu, 16u)", "min(prev.m_and_flags & 0xFFFFu, 24u)"),
                      ("if (!(jac >= 0.05f && jac <= 10.0f)) return false;", "if (!(jac >= 0.03f && jac <= 20.0f)) return false;")],
        }),
        ("spatial_rad_tight_5", {
            "reuse": [("float radius = 8.0f;", "float radius = 5.0f;")],
        }),
        ("spatial_rad_wide_14", {
            "reuse": [("float radius = 8.0f;", "float radius = 14.0f;")],
        }),
        ("cache_blend_pure_restir", {
            "resolve": [("bool need_cache = (gi_den_sample.a < 0.75f) || (show_guides_overlay != 0u);",
                         "bool need_cache = (gi_den_sample.a < 0.35f) || (show_guides_overlay != 0u);")],
        }),
        ("combo_W64_M24_rad5", {
            "restir": [("clamp(w_tot / tp_di, 0.0f, 32.0f)", "clamp(w_tot / tp_di, 0.0f, 64.0f)"),
                       ("clamp(w_tot / tp_gi, 0.0f, 32.0f)", "clamp(w_tot / tp_gi, 0.0f, 64.0f)")],
            "reuse": [("clamp(w_sum / acc.target_p, 0.0f, 16.0f)", "clamp(w_sum / acc.target_p, 0.0f, 64.0f)"),
                      ("min(prev.m_and_flags & 0xFFFFu, 16u)", "min(prev.m_and_flags & 0xFFFFu, 24u)"),
                      ("float radius = 8.0f;", "float radius = 5.0f;")],
        }),
        ("combo_W64_M24_rad5_pure", {
            "restir": [("clamp(w_tot / tp_di, 0.0f, 32.0f)", "clamp(w_tot / tp_di, 0.0f, 64.0f)"),
                       ("clamp(w_tot / tp_gi, 0.0f, 32.0f)", "clamp(w_tot / tp_gi, 0.0f, 64.0f)")],
            "reuse": [("clamp(w_sum / acc.target_p, 0.0f, 16.0f)", "clamp(w_sum / acc.target_p, 0.0f, 64.0f)"),
                      ("min(prev.m_and_flags & 0xFFFFu, 16u)", "min(prev.m_and_flags & 0xFFFFu, 24u)"),
                      ("float radius = 8.0f;", "float radius = 5.0f;")],
            "resolve": [("bool need_cache = (gi_den_sample.a < 0.75f) || (show_guides_overlay != 0u);",
                         "bool need_cache = (gi_den_sample.a < 0.35f) || (show_guides_overlay != 0u);")],
        }),
    ]

    try:
        for cname, patches in candidates:
            # Restore originals first
            for k, p in targets.items():
                p.write_text(orig[k], encoding="utf-8")
            applied = 0
            skipped = False
            for k, reps in patches.items():
                txt = orig[k]
                for old, new in reps:
                    if old not in txt:
                        skipped = True
                        break
                    txt = txt.replace(old, new)
                    applied += 1
                if skipped:
                    break
                targets[k].write_text(txt, encoding="utf-8")
            if skipped:
                print(f"SKIP {cname} (pattern not matched)", flush=True)
                continue
            bt = rebuild_shaders()
            res = score_battery(args.suite, tune_scenes, args.frames, out_dir)
            spv_bytes = sum((ROOT / "build/shaders" / f).stat().st_size for f in (
                "sirius_restir_rt.comp.spv", "sirius_temporal.comp.spv", "sirius_spatial_rt.comp.spv", "sirius_denoise.comp.spv"
            ) if (ROOT / "build/shaders" / f).is_file())
            entry = {"name": cname, "build_s": round(bt, 2), "spv_bytes": spv_bytes, **res}
            report["candidates"].append(entry)
            print(f"TUNE [{cname:24s}] FLIP={res['mean_flip']:.5f} PSNR={res['mean_psnr']:.2f}dB |E-1|={res['mean_energy_abs_err']:.4f} GPU={res['mean_gpu_ms']:.3f}ms Sirius={res['mean_sirius_ms']:.3f}ms spv={spv_bytes//1024}KB", flush=True)
    finally:
        for k, p in targets.items():
            p.write_text(orig[k], encoding="utf-8")
        rebuild_shaders()

    # Sort by lowest mean_flip
    best = min(report["candidates"], key=lambda x: x["mean_flip"])
    report["best_by_flip"] = best["name"]
    fastest = min(report["candidates"], key=lambda x: x["mean_sirius_ms"])
    report["fastest_sirius"] = fastest["name"]
    args.out_json.parent.mkdir(parents=True, exist_ok=True)
    args.out_json.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"\nBEST_BY_FLIP={best['name']} (FLIP={best['mean_flip']}) | FASTEST_SIRIUS={fastest['name']} ({fastest['mean_sirius_ms']}ms)", flush=True)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
