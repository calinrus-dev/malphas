#!/usr/bin/env python3
"""Measure Vulkan GPU_SWARM scaling, Tier 0 fallback and bit-31 picking."""

from __future__ import annotations

import argparse
import os
import re
import statistics
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "bench"))
from run_bistro_bench import RE_MESH, RE_SUMMARY, parse_passes  # noqa: E402

TELEM_RE = re.compile(
    r"GPU_TELEMETRY \| vram_used=(?P<vram_used>[0-9.]+)MiB vram_res=(?P<vram_res>[0-9.]+)MiB "
    r"blocks=(?P<blocks>\d+) allocs=(?P<allocs>\d+) frag=(?P<frag>[0-9.]+) \| "
    r"rg_passes=(?P<rg_passes>\d+) rg_gpu=(?P<rg_gpu>[0-9.]+)us \| "
    r"swarm=(?P<swarm>\d+)(?:\(evts=(?P<evts>\d+)\))? pbr_tex=(?P<pbr_tex>\d+) rt=(?P<rt>\d+)\(blas=(?P<blas>\d+)\) \| "
    r"hiz_p1=(?P<hiz_p1>\d+) hiz_p2=(?P<hiz_p2>\d+) frust_cull=(?P<frust_cull>\d+) hiz_occ=(?P<hiz_occ>\d+)(?P<passes>.*)"
)
SWARM_RE = re.compile(
    r"GPU_SWARM \| active=(?P<active>\d+) mode=(?P<mode>\d+) base_slot=(?P<base>\d+) "
    r"inst_cap=(?P<cap>\d+) state_vram=(?P<state_vram>[0-9.]+)MiB"
)
LIVE_RE = re.compile(
    r'WORKBENCH LIVE \| BACKEND=(?P<backend>\S+) GPU="(?P<gpu>[^"]+)" VK=(?P<vk>\S+) '
    r"TIER=(?P<tier>\d+) SG=(?P<sg>\d+) VRAM=(?P<vram>\d+)MiB XFER=(?P<xfer>\S+)"
)
PICK_RE = re.compile(r"PICK_VERIFY \| cursor=\((\d+,\d+)\) picked_entity=(\d+)")
# With seed 0x51A7F00D and dense mode, sphere 500275 starts at (40.593, 3.174, -0.527).
# Look along its tangent so frame-dependent motion mostly changes depth.
PICK_SPHERE = 500275
PICK_CAMERA = "40.593,3.174,0.5,40.593,3.174,-1,8"


def revision() -> str:
    git = ["git", "-C", str(ROOT)]
    sha = subprocess.check_output([*git, "rev-parse", "HEAD"], text=True).strip()
    dirty = subprocess.check_output([*git, "status", "--porcelain"], text=True)
    return f"`{sha}` ({'modified' if dirty else 'clean'} working tree)"


def run_once(
    pal: Path, core: Path, shaders: Path, pak: Path,
    swarm_count: int, frames: int, *, width: int, height: int, warmup: int, headless: bool,
    pick_at: str | None = None, disable_rt: bool = False,
) -> dict:
    env = dict(os.environ)
    env["MALPHAS_GPU_TELEMETRY"] = "1"
    if disable_rt:
        env["MALPHAS_DISABLE_RT"] = "1"
    else:
        env.pop("MALPHAS_DISABLE_RT", None)
    cmd = [
        str(pal), "--core", str(core), "--shaders", str(shaders), "--pak", str(pak),
        "--swarm", str(swarm_count), "--swarm-mode", "1",
        "--width", str(width), "--height", str(height),
        "--bench-frames", str(frames), "--bench-warmup", str(warmup),
    ]
    if headless:
        cmd.append("--headless-render")
        env.pop("WAYLAND_DISPLAY", None)
        env.pop("DISPLAY", None)
    if pick_at:
        cmd.extend(["--hide-ui", "--cam-lookat", PICK_CAMERA, "--pick-at", pick_at])
    res = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=120, check=True)
    combined = res.stdout + "\n" + res.stderr

    live = LIVE_RE.search(combined)
    tel = TELEM_RE.search(combined)
    summary = RE_SUMMARY.search(combined)
    swarm = SWARM_RE.search(combined)
    if not RE_MESH.search(combined) or "using fallback mesh pool" in combined:
        raise RuntimeError(f"Could not verify scene load for {pak}")
    if not tel or not live or not summary:
        raise RuntimeError(f"Missing telemetry for swarm={swarm_count}:\n{combined[-800:]}")
    actual = (int(summary[2]), int(summary[3]))
    if int(summary[4]) != frames or min(float(summary[5]), float(summary[12])) <= 0:
        raise RuntimeError(f"Invalid frame sample: {summary[0]}")
    if headless and (live["backend"] != "headless_vk" or actual != (width, height)):
        raise RuntimeError(f"Unexpected headless target: {live['backend']} {actual}")

    passes = parse_passes(tel["passes"])
    required = {"HiZCullP1", "HiZCullP2", "VisRasterP1", "VisRasterP2", "SiriusInvalidate", "SiriusUpdate"}
    if len(passes) != int(tel["rg_passes"]) or not required.issubset(passes):
        raise RuntimeError(f"Incomplete pass timings: {tel[0]}")
    if (int(tel["swarm"]) != swarm_count or bool(swarm) != bool(swarm_count)
            or ("GpuSwarmStep" in passes) != bool(swarm_count)):
        raise RuntimeError(f"Swarm count, buffer or pass mismatch for requested {swarm_count}: {tel[0]}")
    if swarm and (int(swarm["active"]) != swarm_count or swarm["mode"] != "1"
                  or float(swarm["state_vram"]) <= 0 or int(swarm["base"]) + swarm_count > int(swarm["cap"])):
        raise RuntimeError(f"Invalid swarm allocation: {swarm[0]}")

    rt = int(tel["rt"])
    if (disable_rt and rt) or bool(rt) != ("TlasBuild" in passes):
        raise RuntimeError(f"Unexpected RT path: {tel[0]}")
    resolve_passes = {"ResolveOpaque", "TonemapAndUI", "ResolveAndUI"} & passes.keys()
    if resolve_passes == {"ResolveAndUI"}:
        resolve = passes["ResolveAndUI"]
    elif resolve_passes == {"ResolveOpaque", "TonemapAndUI"}:
        resolve = passes["ResolveOpaque"] + passes["TonemapAndUI"]
    else:
        raise RuntimeError(f"Missing or ambiguous resolve timings: {tel[0]}")

    # PICK_VERIFY reads the injected pointer after two in-flight frames. The desktop
    # cursor may already have replaced it by WORKBENCH EXIT.
    pick = PICK_RE.search(combined)
    if pick_at:
        if not swarm or swarm_count <= PICK_SPHERE:
            raise RuntimeError("The reference sphere is outside the active swarm")
        expected = 0x80000000 | (int(swarm["base"]) + PICK_SPHERE)
        if not pick or pick[1] != pick_at or int(pick[2]) != expected:
            observed = pick[0] if pick else "no readback"
            raise RuntimeError(f"Expected swarm pick 0x{expected:08X} at {pick_at}, got {observed}")
    return {
        "gpu": live["gpu"], "backend": live["backend"], "vk": live["vk"], "size": actual,
        "vram_total_mib": int(live["vram"]), "pbr_tex": int(tel["pbr_tex"]),
        "rt": rt, "blas": int(tel["blas"]), "passes": set(passes),
        "swarm": int(tel["swarm"]), "base": int(swarm["base"]) if swarm else 0,
        "picked": int(pick[2]) if pick else 0,
        "avg_gpu_ms": float(summary[5]), "p99_gpu_ms": float(summary[8]),
        "avg_wall_ms": float(summary[12]), "p99_wall_ms": float(summary[13]),
        "vram_used": float(tel["vram_used"]),
        "state_vram": float(swarm["state_vram"]) if swarm else 0.0,
        "swarm_evts": int(tel["evts"] or 0),
        "swarm_step_us": passes.get("GpuSwarmStep", 0.0),
        "tlas_us": passes.get("TlasBuild", 0.0),
        "hiz_cull_us": passes["HiZCullP1"] + passes["HiZCullP2"],
        "vis_raster_us": passes["VisRasterP1"] + passes["VisRasterP2"],
        "sirius_us": passes["SiriusInvalidate"] + passes["SiriusUpdate"],
        "resolve_us": resolve,
        "culled": int(tel["frust_cull"]) + int(tel["hiz_occ"]),
        "drawn": int(tel["hiz_p1"]) + int(tel["hiz_p2"]),
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Run Malphas Vulkan GPU benchmarks (#25 & #27).")
    parser.add_argument("--trials", type=int, default=3)
    parser.add_argument("--frames", type=int, default=30, help="Measured frames per trial")
    parser.add_argument("--warmup", type=int, default=10)
    parser.add_argument("--width", type=int, default=3840)
    parser.add_argument("--height", type=int, default=2160)
    parser.add_argument("--headless", action="store_true", help="Render without a display")
    parser.add_argument("--out", type=Path, default=ROOT / "bench" / "GPU_RESULTS.md")
    args = parser.parse_args()
    if min(args.trials, args.frames, args.width, args.height) <= 0 or args.warmup < 0:
        parser.error("Trials, frames and dimensions must be positive, warmup must be nonnegative")

    pal = ROOT / "build" / "verify" / "pal_posix"
    core = ROOT / "build" / "host-player" / "libmalphas_core.so"
    shaders = ROOT / "build" / "shaders"
    pak = ROOT / "build" / "assets" / "showcase.mpak"
    for p in (pal, core, shaders, pak):
        if not p.exists():
            print(f"error: missing required build artifact {p}", file=sys.stderr)
            return 1

    tested = revision()
    options = dict(width=args.width, height=args.height, headless=args.headless)
    rows = []

    def measure(count: int, disable_rt: bool = False) -> dict:
        samples = [
            run_once(pal, core, shaders, pak, count, args.frames, **options, warmup=args.warmup, disable_rt=disable_rt)
            for _ in range(args.trials)
        ]
        ref = rows[0] if rows else samples[0]
        for s in samples:
            if (any(s[k] != ref[k] for k in ("gpu", "backend", "size"))
                    or s["rt"] != (0 if disable_rt else ref["rt"])
                    or s["passes"] - {"GpuSwarmStep", "TlasBuild"} != ref["passes"] - {"GpuSwarmStep", "TlasBuild"}):
                raise RuntimeError("Cannot compare trials with different targets, RT tiers or pass sets")
        row = dict(samples[0])
        for key in ("avg_gpu_ms", "p99_gpu_ms", "avg_wall_ms", "p99_wall_ms", "vram_used", "swarm_evts",
                    "swarm_step_us", "tlas_us", "hiz_cull_us", "vis_raster_us", "sirius_us", "resolve_us",
                    "culled", "drawn"):
            row[key] = statistics.median(s[key] for s in samples)
        print(f"BENCH GPU | swarm={count:>7d} | rt={row['rt']} | passes={len(row['passes'])} | "
              f"step={row['swarm_step_us']:.1f}us | sirius={row['sirius_us']:.1f}us | "
              f"resolve={row['resolve_us']:.1f}us | avg_gpu={row['avg_gpu_ms']:.3f}ms | "
              f"avg_wall={row['avg_wall_ms']:.3f}ms")
        return row

    for count in (0, 2500, 100000, 250000, 1000000):
        rows.append(measure(count))
    base = rows[0]
    if base["rt"]:
        rows.append(measure(0, disable_rt=True))

    width, height = base["size"]
    coord = f"{width // 2},{height // 2}"
    pick = run_once(pal, core, shaders, pak, 1000000, 6, **options, warmup=0, pick_at=coord)
    if pick["size"] != base["size"]:
        raise RuntimeError("Picking resolution differs from the measured resolution")
    slot = pick["picked"] & 0x3FFFFFFF

    now = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
    command = (f"python3 bench/run_gpu_bench.py --trials {args.trials} --frames {args.frames} "
               f"--warmup {args.warmup} --width {args.width} --height {args.height}"
               + (" --headless" if args.headless else ""))
    lines = [
        "# Malphas — Vulkan GPU Benchmarks (#25 & #27)",
        "",
        f"Generated by `{command}` on **{now}**.",
        "",
        f"- **Revision:** {tested}",
        f"- **GPU:** `{base['gpu']}` (Vulkan {base['vk']}, {base['vram_total_mib']} MiB VRAM)",
        f"- **Target:** `{base['backend']}` at `{width}x{height}` with `showcase.mpak` and {base['pbr_tex']} PBR textures.",
        f"- **Samples:** Median across {args.trials} trials, each measuring {args.frames} frames after {args.warmup} warmup frames.",
        "- **GPU:** Sum of timestamped pass durations, excluding presentation. Wall time measures elapsed frame intervals.",
        "",
        "## Frame statistics (ms)",
        "",
        "| Swarm | RT | BLAS | Avg GPU | p99 GPU | Avg wall | p99 wall | TLSF MiB | Swarm state MiB |",
        "| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for r in rows:
        lines.append(
            f"| {r['swarm']:,} | {r['rt']} | {r['blas']} | {r['avg_gpu_ms']:.3f} | {r['p99_gpu_ms']:.3f} | "
            f"{r['avg_wall_ms']:.3f} | {r['p99_wall_ms']:.3f} | {r['vram_used']:.2f} | {r['state_vram']:.2f} |"
        )
    lines.extend([
        "",
        "## Last completed telemetry sample per trial (median, µs)",
        "",
        "Sirius combines `SiriusInvalidate` and `SiriusUpdate`. Resolve/UI combines `ResolveOpaque` and "
        "`TonemapAndUI` or uses `ResolveAndUI` on the single-pass path.",
        "",
        "| Swarm | RT | Passes | TLAS | Swarm step | Billion steps/s | Events | Hi-Z cull | Culled | Drawn | Vis raster | Sirius | Resolve/UI |",
        "| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ])
    for r in rows:
        step = r["swarm_step_us"]
        rate = f"{r['swarm'] / step / 1000:.2f}" if step else "—"
        lines.append(
            f"| {r['swarm']:,} | {r['rt']} | {len(r['passes'])} | {r['tlas_us']:.1f} | {step:.1f} | {rate} | "
            f"{r['swarm_evts']:,} | {r['hiz_cull_us']:.1f} | {r['culled']:,} | {r['drawn']:,} | "
            f"{r['vis_raster_us']:.1f} | {r['sirius_us']:.1f} | {r['resolve_us']:.1f} |"
        )
    lines.extend([
        "",
        "No swarm allocation or `GpuSwarmStep` pass was reported at zero entities. "
        "A separate camera check targets sphere 500,275 at the center pixel. "
        f"Bit-31 pick at 1,000,000 entities returned `0x{pick['picked']:08X}` (slot {slot:,}).",
        "",
    ])
    args.out.write_text("\n".join(lines), encoding="utf-8")
    print(f"Wrote {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
