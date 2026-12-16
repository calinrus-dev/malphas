#!/usr/bin/env python3
"""Reproducible 3-camera Beeple Zero-Day / 10K-Emissive Vulkan 1.3 benchmark harness."""

from __future__ import annotations

import argparse
import json
import os
import platform
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "bench"))
import run_bistro_bench as rb  # noqa: E402

DEFAULT_PAK = ROOT / "bench" / ".cache" / "zeroday" / "zeroday_emissive_10k.mpak"
DEFAULT_OUT_MD = ROOT / "bench" / "ZERODAY_RESULTS.md"
DEFAULT_CAP_DIR = ROOT / "bench" / ".cache" / "zeroday" / "captures"

ZERODAY_CAMERAS = (
    ("cam1_hall_hero", "Machine Hall Hero Corridor", "0.0,3.2,18.5,0.0,3.6,-4.0,56.0"),
    ("cam2_emissive_core", "Reactor Core Emissive Ring", "-6.2,2.6,6.8,0.0,3.8,0.0,54.0"),
    ("cam3_gallery_wide", "Upper Gallery High Angle", "7.8,7.6,-15.5,0.0,3.0,4.0,60.0"),
)


def _run_cam_indoor(
    pal_bin: Path, core_lib: Path, shaders_dir: Path, pak_path: Path,
    label: str, cam_lookat: str, width: int, height: int, frames: int, warmup: int,
    headless: bool, disable_rt: bool, screenshot_ppm: Path | None,
) -> dict:
    cmd = [
        str(pal_bin),
        "--core", str(core_lib),
        "--shaders", str(shaders_dir),
        "--pak", str(pak_path),
        "--width", str(width), "--height", str(height),
        "--cam-lookat", cam_lookat,
        "--sun", "0.15,0.95,0.25",
        "--hide-ui",
        "--bench-frames", str(frames), "--bench-warmup", str(warmup),
        "--bench-label", label,
    ]
    if headless:
        cmd.append("--headless-render")
    if screenshot_ppm is not None:
        screenshot_ppm.parent.mkdir(parents=True, exist_ok=True)
        cmd.extend(["--screenshot", str(screenshot_ppm)])
    env = os.environ.copy()
    env["MALPHAS_GPU_TELEMETRY"] = "1"
    if headless:
        env.pop("WAYLAND_DISPLAY", None)
        env.pop("DISPLAY", None)
    if disable_rt:
        env["MALPHAS_DISABLE_RT"] = "1"
    else:
        env.pop("MALPHAS_DISABLE_RT", None)
    tag = "Tier-0 SDF" if disable_rt else "Tier-1 RT"
    print(f"+ [{label}] {tag} ({width}x{height}, {frames}f)...", flush=True)
    proc = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
    combined = proc.stdout + "\n" + proc.stderr
    m_live = rb.RE_LIVE.search(combined)
    m_mesh = list(rb.RE_MESH.finditer(combined))
    m_sum = rb.RE_SUMMARY.search(combined)
    m_tel = rb.RE_TEL.search(combined)
    if not m_sum or not m_tel:
        raise RuntimeError(f"Missing BENCH_SUMMARY or GPU_TELEMETRY for {label}:\n{combined[-1200:]}")
    mesh_info = m_mesh[-1] if m_mesh else None
    return {
        "label": label, "tier": tag,
        "gpu": m_live.group(2) if m_live else "unknown",
        "backend": m_live.group(1) if m_live else "unknown",
        "width": int(m_sum.group(2)), "height": int(m_sum.group(3)), "frames": int(m_sum.group(4)),
        "avg_gpu_ms": float(m_sum.group(5)), "p50_gpu_ms": float(m_sum.group(6)),
        "p95_gpu_ms": float(m_sum.group(7)), "p99_gpu_ms": float(m_sum.group(8)),
        "low1_gpu_ms": float(m_sum.group(9)), "avg_gpu_fps": float(m_sum.group(10)),
        "low1_gpu_fps": float(m_sum.group(11)),
        "vram_used_mib": float(m_tel.group(1)),
        "meshes": int(mesh_info.group(1)) if mesh_info else 0,
        "mats": int(mesh_info.group(2)) if mesh_info else 0,
        "insts": int(mesh_info.group(3)) if mesh_info else 0,
        "tris": int(mesh_info.group(5)) if mesh_info else 0,
    }


def write_markdown(results: list[dict], out_md: Path, pak_path: Path) -> None:
    r0 = results[0]
    lines = [
        "# Beeple Zero-Day / 10K-Emissive Stress — Vulkan 1.3 Benchmark Results",
        "",
        f"- **GPU:** `{r0['gpu']}` (`{r0['backend']}`)",
        f"- **Host:** `{platform.system()} {platform.machine()}`",
        f"- **Scene:** `{pak_path.name}` — `{r0['meshes']}` meshes, `{r0['insts']}` instances, `{r0['mats']}` PBR materials, **`{r0['tris']:,}` triangles** (`10,240` emissive triangles in synthetic stress mode)",
        f"- **Resolution:** `{r0['width']}x{r0['height']}` (AgX Filmic + Multi-Light BDA + Sirius ReSTIR PT & Denoiser)",
        "",
        "| Camera | Mode | Avg GPU (ms) | p99 (ms) | Avg FPS | 1% Low FPS | TLSF VRAM (MiB) |",
        "| :--- | :--- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for r in results:
        lines.append(
            f"| `{r['label']}` | {r['tier']} | **{r['avg_gpu_ms']:.2f}** | {r['p99_gpu_ms']:.2f} | **{r['avg_gpu_fps']:.1f}** | {r['low1_gpu_fps']:.1f} | {r['vram_used_mib']:.1f} |"
        )
    lines.extend([
        "",
        "## Reproducing",
        "```bash",
        "# Instant 10,240-emissive-triangle stress benchmark (no 1.1 GB download required):",
        "pixi run bench-zeroday",
        "",
        "# Official NVIDIA ORCA Beeple Zero-Day Measure One (CC-BY 4.0, requires Blender for FBX->glTF):",
        "python3 scripts/fetch_zeroday.py && python3 bench/run_zeroday_bench.py --pak bench/.cache/zeroday/zeroday_measure_one.mpak --headless --include-tier0 --write-md",
        "```",
        "",
    ])
    out_md.write_text("\n".join(lines), encoding="utf-8")
    print(f"Wrote {out_md}", flush=True)


def main() -> int:
    ap = argparse.ArgumentParser(description="Run Zero-Day / 10K-Emissive 3-camera Vulkan 1.3 benchmark.")
    ap.add_argument("--pak", type=Path, default=DEFAULT_PAK)
    ap.add_argument("--width", type=int, default=1920)
    ap.add_argument("--height", type=int, default=1080)
    ap.add_argument("--frames", type=int, default=60)
    ap.add_argument("--warmup", type=int, default=16)
    ap.add_argument("--headless", action="store_true")
    ap.add_argument("--include-tier0", action="store_true")
    ap.add_argument("--write-md", action="store_true")
    ap.add_argument("--out-json", type=Path, default=None)
    args = ap.parse_args()

    if not args.pak.is_file():
        raise FileNotFoundError(f"Missing {args.pak}. Run: python3 scripts/fetch_zeroday.py --synthetic-emissive")

    pal_bin = ROOT / "build" / "verify" / "pal_posix"
    core_lib = ROOT / "build" / "host-player" / "libmalphas_core.so"
    shaders_dir = ROOT / "build" / "shaders"
    results = []
    for idx, (label, _desc, lookat) in enumerate(ZERODAY_CAMERAS):
        cap = (DEFAULT_CAP_DIR / f"{label}_rt1.ppm") if idx == 0 else None
        results.append(_run_cam_indoor(pal_bin, core_lib, shaders_dir, args.pak, label, lookat, args.width, args.height, args.frames, args.warmup, args.headless, False, cap))
        if args.include_tier0:
            results.append(_run_cam_indoor(pal_bin, core_lib, shaders_dir, args.pak, label, lookat, args.width, args.height, args.frames, args.warmup, args.headless, True, None))

    if args.out_json:
        args.out_json.parent.mkdir(parents=True, exist_ok=True)
        args.out_json.write_text(json.dumps(results, indent=2), encoding="utf-8")
    if args.write_md:
        write_markdown(results, DEFAULT_OUT_MD, args.pak)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
