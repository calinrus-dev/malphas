#!/usr/bin/env python3
"""Measure a synthetic emissive hall or a supplied instanced scene using Vulkan timestamps."""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import platform
import re
import shlex
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "bench"))
import run_bistro_bench as rb  # noqa: E402

DEFAULT_PAK = ROOT / "bench" / ".cache" / "zeroday" / "zeroday_emissive_10k.mpak"
DEFAULT_OUT_MD = ROOT / "bench" / "ZERODAY_RESULTS.md"
RE_POOL = re.compile(r"MESH POOL \| source=(.+?) meshes=(\d+) mats=(\d+) insts=(\d+) verts=(\d+) tris=(\d+)")
RE_VOSE = re.compile(r"SIRIUS VOSE \| indexed (\d+) emissive triangles")

EXTERNAL_CAMERAS = (
    ("cam1_hall_hero", "Machine Hall Hero Corridor", "0.0,3.2,18.5,0.0,3.6,-4.0,56.0"),
    ("cam2_emissive_core", "Pillar Occlusion Control", "-6.2,2.6,6.8,0.0,3.8,0.0,54.0"),
    ("cam3_gallery_wide", "Upper Gallery High Angle", "7.8,7.6,-15.5,0.0,3.0,4.0,60.0"),
)
ZERODAY_CAMERAS = EXTERNAL_CAMERAS + (
    ("cam4_ring_open", "Open Reactor Ring", "-2.0,2.6,6.8,0.0,3.8,0.0,54.0"),
)
HALL_VIEWS = ("`cam2_emissive_core` retains the historical pillar occlusion control. "
              "`cam4_ring_open` views the ring from the side with the same target and vertical FOV.")


def _run_cam_indoor(
    pal_bin: Path, core_lib: Path, shaders_dir: Path, pak_path: Path,
    label: str, cam_lookat: str, width: int, height: int, frames: int, warmup: int,
    headless: bool, disable_rt: bool, *, fixed_ev100: float | None = None,
) -> dict:
    cmd = [
        str(pal_bin), "--core", str(core_lib), "--shaders", str(shaders_dir),
        "--pak", str(pak_path), "--swarm", "0",
        "--width", str(width), "--height", str(height),
        "--cam-lookat", cam_lookat, "--sun", "0.15,0.95,0.25", "--hide-ui", "--no-local-lights",
        "--bench-frames", str(frames), "--bench-warmup", str(warmup), "--bench-label", label,
    ]
    if fixed_ev100 is not None:
        cmd.extend(["--fixed-ev100", str(fixed_ev100)])
    env = dict(os.environ, MALPHAS_GPU_TELEMETRY="1")
    if headless:
        cmd.append("--headless-render")
        env.pop("WAYLAND_DISPLAY", None)
        env.pop("DISPLAY", None)
    if disable_rt:
        env["MALPHAS_DISABLE_RT"] = "1"
    else:
        env.pop("MALPHAS_DISABLE_RT", None)

    proc = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
    combined = proc.stdout + "\n" + proc.stderr
    pool = RE_POOL.search(combined)
    if not pool or pool[1] != str(pak_path) or "using fallback mesh pool" in combined:
        raise RuntimeError(f"Could not verify scene load for {label}: {pak_path}")
    meshes, mats, insts, verts, tris = map(int, pool.groups()[1:])
    if min(meshes, mats, insts, verts, tris) <= 0:
        raise RuntimeError(f"Empty or uninstanced scene: {pool[0]}")

    vose = RE_VOSE.search(combined)
    indexed = int(vose[1]) if vose else 0
    synthetic = pak_path.resolve() == DEFAULT_PAK.resolve()
    if (synthetic and indexed != 10_240) or (insts, verts, tris, indexed) == (141, 392, 196, 5120):
        raise RuntimeError(f"Expected 10,240 indexed emissive triangles, got {indexed:,}. "
                           "Rebuild with python3 scripts/fetch_zeroday.py --synthetic-emissive")
    if synthetic and (insts, verts, tris) != (141, 424, 260):
        raise RuntimeError(f"Unexpected synthetic geometry: {pool[0]}")
    if not indexed:
        raise RuntimeError(f"No indexed emissive triangles reported by SIRIUS VOSE for {pak_path}")

    live = rb.RE_LIVE.search(combined)
    summary = rb.RE_SUMMARY.search(combined)
    tel = rb.RE_TEL.search(combined)
    if not live or not summary or not tel:
        raise RuntimeError(f"Incomplete GPU telemetry for {label}")
    size = int(summary[2]), int(summary[3])
    if headless and (live[1] != "headless_vk" or size != (width, height)):
        raise RuntimeError(f"Unexpected headless target for {label}: {live[1]} {size}")
    if (summary[1] != label or int(summary[4]) != frames
            or not all(math.isfinite(v) and v > 0 for v in map(float, summary.groups()[4:]))):
        raise RuntimeError(f"Invalid frame sample for {label}: {summary[0]}")
    passes = rb.parse_passes(tel[17])
    rt = int(tel[11])
    if (rt not in (0, 1) or (disable_rt and rt) or bool(rt) != ("TlasBuild" in passes)
            or (rt and not int(tel[12]))):
        raise RuntimeError(f"Inconsistent RT telemetry for {label}")
    if (int(tel[8]) or "GpuSwarmStep" in passes or len(passes) != int(tel[6])
            or "SiriusUpdate" not in passes or float(tel[7]) <= 0 or int(tel[13]) + int(tel[14]) == 0):
        raise RuntimeError(f"Unexpected scene workload for {label}: {tel[0]}")
    tier = "Tier-1 RT" if rt else "Tier-0 SDF"
    print(f"+ [{label}] {tier} | VOSE={indexed:,} | avg_gpu={summary[5]} ms", flush=True)
    return {
        "coverage": rb.require_coverage(combined, insts, rt, warmup, frames),
        "label": label, "camera": cam_lookat, "tier": tier, "rt_enabled": rt, "synthetic": synthetic,
        "gpu": live[2], "backend": live[1], "width": size[0], "height": size[1],
        "passes_us": passes,
        "exposure": rb.require_exposure(combined, passes, fixed_ev100),
        "frames": frames, "warmup": warmup, "emissive_triangles": indexed,
        "avg_wall_ms": float(summary[12]), "p99_wall_ms": float(summary[13]),
        "avg_gpu_ms": float(summary[5]), "p50_gpu_ms": float(summary[6]),
        "p95_gpu_ms": float(summary[7]), "p99_gpu_ms": float(summary[8]),
        "low1_gpu_ms": float(summary[9]), "avg_gpu_fps": float(summary[10]),
        "low1_gpu_fps": float(summary[11]), "vram_used_mib": float(tel[1]),
        "meshes": meshes, "mats": mats, "insts": insts, "tris": tris, "swarm": int(tel[8]),
    }


def write_markdown(results: list[dict], out_md: Path, pak_path: Path) -> None:
    first = results[0]
    scene = "Synthetic emissive hall" if first["synthetic"] else "External emissive scene"
    lines = [
        f"# {scene} — Vulkan GPU benchmark",
        "",
        f"Measured on {datetime.now(timezone.utc):%Y-%m-%d %H:%M UTC} using `{first['gpu']}` "
        f"on {platform.system()} {platform.machine()} (`{first['backend']}`, {first['width']}×{first['height']}).",
        "",
        f"`{pak_path.name}` contains {first['tris']:,} triangles across its unique meshes and "
        f"{first['insts']:,} instances. The Sirius Vose table indexed **{first['emissive_triangles']:,} "
        "emissive triangles** across those instances. The count describes geometry in the sampling table. "
        "Player lights and swarm are disabled. RT rows require complete scene coverage.",
        "",
        f"Scene SHA-256 `{first['scene_sha256']}`.",
        "",
        f"Each camera measured {first['frames']} frames after {first['warmup']} warmup frames. "
        "GPU times sum the timed passes. Wall times measure intervals between frame starts. "
        + ("The headless target excludes presentation." if first["backend"] == "headless_vk" else ""),
        "",
        "| Camera | Mode | Avg GPU (ms) | GPU p99 (ms) | Avg wall (ms) | Wall p99 (ms) | TLSF (MiB) |",
        "| :--- | :--- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for r in results:
        lines.append(
            f"| `{r['label']}` | {r['tier']} | {r['avg_gpu_ms']:.3f} | {r['p99_gpu_ms']:.3f} | "
            f"{r['avg_wall_ms']:.3f} | {r['p99_wall_ms']:.3f} | {r['vram_used_mib']:.1f} |"
        )
    if first["synthetic"]:
        lines.extend(["", HALL_VIEWS])
    lines.extend(["", "## Reproducing", "", "```bash"])
    cmd = ["python3", "bench/run_zeroday_bench.py", "--width", str(first["width"]), "--height", str(first["height"]),
           "--frames", str(first["frames"]), "--warmup", str(first["warmup"])]
    if pak_path == DEFAULT_PAK:
        lines.append("python3 scripts/fetch_zeroday.py --synthetic-emissive")
    else:
        cmd.extend(["--pak", str(pak_path)])
    if first["backend"] == "headless_vk":
        cmd.append("--headless")
    if any(not r["rt_enabled"] for r in results) and first["rt_enabled"]:
        cmd.append("--include-tier0")
    lines.extend([shlex.join(cmd + ["--write-md"]), "```", ""])
    out_md.write_text("\n".join(lines), encoding="utf-8")
    print(f"Wrote {out_md}", flush=True)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--pak", type=Path, default=DEFAULT_PAK)
    ap.add_argument("--width", type=int, default=1920)
    ap.add_argument("--height", type=int, default=1080)
    ap.add_argument("--frames", type=int, default=60)
    ap.add_argument("--warmup", type=int, default=16)
    ap.add_argument("--headless", action="store_true")
    ap.add_argument("--include-tier0", action="store_true")
    ap.add_argument("--write-md", action="store_true")
    ap.add_argument("--out-json", type=Path, default=None)
    args = rb.parse_scene_args(ap)

    if min(args.width, args.height, args.frames) <= 0 or args.warmup < 0:
        ap.error("Frames and dimensions must be positive, warmup must be nonnegative")
    if not args.pak.is_file():
        hint = " Run python3 scripts/fetch_zeroday.py --synthetic-emissive" if args.pak == DEFAULT_PAK else ""
        raise FileNotFoundError(f"Missing {args.pak}.{hint}")

    pal_bin = ROOT / "build" / "verify" / "pal_posix"
    core_lib = ROOT / "build" / "host-player" / "libmalphas_core.so"
    shaders_dir = ROOT / "build" / "shaders"
    with args.pak.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    results = []
    cameras = ZERODAY_CAMERAS if args.pak.resolve() == DEFAULT_PAK.resolve() else EXTERNAL_CAMERAS
    for label, _desc, lookat in cameras:
        for disable_rt in (False, True):
            if disable_rt and not (args.include_tier0 and results[0]["rt_enabled"]):
                break
            row = _run_cam_indoor(pal_bin, core_lib, shaders_dir, args.pak, label, lookat, args.width,
                                  args.height, args.frames, args.warmup, args.headless, disable_rt,
                                  fixed_ev100=args.fixed_ev100)
            if results and (any(row[k] != results[0][k] for k in ("gpu", "backend", "width", "height",
                                                                   "insts", "tris", "emissive_triangles"))
                            or (not disable_rt and row["rt_enabled"] != results[0]["rt_enabled"])):
                raise RuntimeError("Cannot compare cameras with different render targets or scenes")
            row["scene_sha256"] = digest
            results.append(row)
    with args.pak.open("rb") as stream:
        if digest != hashlib.file_digest(stream, "sha256").hexdigest():
            raise RuntimeError("Scene changed during measurement")

    if args.out_json:
        args.out_json.parent.mkdir(parents=True, exist_ok=True)
        args.out_json.write_text(json.dumps(results, indent=2), encoding="utf-8")
    if args.write_md:
        write_markdown(results, DEFAULT_OUT_MD, args.pak)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
