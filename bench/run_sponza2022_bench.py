#!/usr/bin/env python3
"""Reproducible 3-camera + GPU_SWARM Intel Sponza 2022 (CC-BY 4.0) Vulkan 1.3 benchmark harness."""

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

DEFAULT_PAK = ROOT / "bench" / ".cache" / "sponza2022" / "intel_sponza_2022.mpak"
DEFAULT_OUT_MD = ROOT / "bench" / "SPONZA2022_RESULTS.md"
DEFAULT_CAP_DIR = ROOT / "bench" / ".cache" / "sponza2022" / "captures"

# 3 canonical Intel Sponza 2022 camera poses (pos_x,y,z, target_x,y,z, fov_deg)
SPONZA_CAMERAS = (
    ("cam1_atrium", "Central Atrium Hero View", "-9.5,2.2,0.0,6.0,3.0,0.0,55.0"),
    ("cam2_colonnade", "Lower Colonnade Bounce", "-8.5,1.8,-4.2,5.0,2.2,-4.0,55.0"),
    ("cam3_balcony", "Upper Balcony Overview", "8.8,6.4,3.8,-6.5,2.4,-1.5,58.0"),
)
SPONZA_SUN = "0.28,0.88,0.38"


def run_cam_lookat(
    pal_bin: Path, core_lib: Path, shaders_dir: Path, pak_path: Path,
    label: str, cam_lookat: str, width: int, height: int, frames: int, warmup: int,
    headless: bool, disable_rt: bool, swarm_n: int, screenshot_ppm: Path | None,
) -> dict:
    cmd = [
        str(pal_bin),
        "--core", str(core_lib),
        "--shaders", str(shaders_dir),
        "--pak", str(pak_path),
        "--width", str(width), "--height", str(height),
        "--cam-lookat", cam_lookat,
        "--sun", SPONZA_SUN,
        "--outdoor-sky", "--hide-ui",
        "--bench-frames", str(frames), "--bench-warmup", str(warmup),
        "--bench-label", label,
    ]
    if swarm_n > 0:
        cmd.extend(["--swarm", str(swarm_n)])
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

    tag = f"Tier-0 SDF" if disable_rt else (f"Tier-1 RT + {swarm_n} SWARM" if swarm_n > 0 else "Tier-1 RT")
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
        "passes_us": rb.parse_passes(m_tel.group(17)),
    }


def write_markdown(results: list[dict], out_md: Path, pak_path: Path) -> None:
    r0 = results[0]
    lines = [
        "# Intel Sponza 2022 (CC-BY 4.0) — Vulkan 1.3 Benchmark Results",
        "",
        f"- **GPU:** `{r0['gpu']}` (`{r0['backend']}`)",
        f"- **Host:** `{platform.system()} {platform.machine()}`",
        f"- **Scene:** `{pak_path.name}` — `{r0['meshes']}` meshes, `{r0['insts']}` instances, `{r0['mats']}` PBR materials, **`{r0['tris']:,}` triangles**",
        f"- **Resolution:** `{r0['width']}x{r0['height']}` (AgX Filmic + Physical Rayleigh/Mie Sky + Sirius GI)",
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
        "pixi run bench-sponza2022",
        "```",
        "",
    ])
    out_md.write_text("\n".join(lines), encoding="utf-8")
    print(f"Wrote {out_md}", flush=True)


def main() -> int:
    ap = argparse.ArgumentParser(description="Run Intel Sponza 2022 3-camera + GPU_SWARM Vulkan 1.3 benchmark.")
    ap.add_argument("--pak", type=Path, default=DEFAULT_PAK)
    ap.add_argument("--width", type=int, default=1920)
    ap.add_argument("--height", type=int, default=1080)
    ap.add_argument("--frames", type=int, default=60)
    ap.add_argument("--warmup", type=int, default=16)
    ap.add_argument("--headless", action="store_true")
    ap.add_argument("--include-tier0", action="store_true")
    ap.add_argument("--swarm", type=int, default=0, help="Optional GPU_SWARM stress count on cam1 (0 to disable)")
    ap.add_argument("--write-md", action="store_true")
    ap.add_argument("--out-json", type=Path, default=None)
    args = ap.parse_args()

    if not args.pak.is_file():
        raise FileNotFoundError(f"Missing {args.pak}. Run: python3 scripts/fetch_sponza2022.py --bake")

    pal_bin = ROOT / "build" / "verify" / "pal_posix"
    core_lib = ROOT / "build" / "host-player" / "libmalphas_core.so"
    shaders_dir = ROOT / "build" / "shaders"
    results = []
    for idx, (label, _desc, lookat) in enumerate(SPONZA_CAMERAS):
        cap = (DEFAULT_CAP_DIR / f"{label}_rt1.ppm") if idx == 0 else None
        results.append(run_cam_lookat(pal_bin, core_lib, shaders_dir, args.pak, label, lookat, args.width, args.height, args.frames, args.warmup, args.headless, False, 0, cap))
        if args.include_tier0:
            results.append(run_cam_lookat(pal_bin, core_lib, shaders_dir, args.pak, label, lookat, args.width, args.height, args.frames, args.warmup, args.headless, True, 0, None))
    if args.swarm > 0:
        results.append(run_cam_lookat(pal_bin, core_lib, shaders_dir, args.pak, "cam1_atrium_swarm", SPONZA_CAMERAS[0][2], args.width, args.height, args.frames, args.warmup, args.headless, False, args.swarm, None))

    if args.out_json:
        args.out_json.parent.mkdir(parents=True, exist_ok=True)
        args.out_json.write_text(json.dumps(results, indent=2), encoding="utf-8")
    if args.write_md:
        write_markdown(results, DEFAULT_OUT_MD, args.pak)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
