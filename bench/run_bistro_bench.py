#!/usr/bin/env python3
"""Reproducible 3-camera Amazon Lumberyard Bistro (CC-BY 4.0) GPU benchmark harness.

Uses the exact 3 official camera poses, 60-degree vertical FOV, 1920x1080 resolution, and
directional sun vector from Bevy's `examples/large_scenes/bistro/src/main.rs` for framing.
Material, lighting, post-processing and presentation parity must be checked separately.
"""

from __future__ import annotations

import argparse
import json
import math
import os
import platform
import re
import subprocess
import sys
from pathlib import Path

from scene_inputs import BISTRO_EMISSIVE_TRIANGLES, check_bistro

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_PAK = ROOT / "bench" / ".cache" / "bistro" / "bistro_exterior.mpak"
DEFAULT_SUITE_JSON = ROOT / "bench/.cache/scene-suite.json"
DEFAULT_OUT_MD = ROOT / "bench" / "BISTRO_RESULTS.md"
DEFAULT_CAP_DIR = ROOT / "bench" / ".cache" / "bistro" / "captures"

# Exact Bevy `examples/large_scenes/bistro/src/main.rs` CameraPositions[0..2] (fov = PI/3 = 60 deg)
BEVY_BISTRO_CAMERAS = (
    (
        "cam1_street",
        "Street Hero View (Bevy Cam 1)",
        "-10.5,1.7,-1.0,-0.05678932,0.7372272,-0.062454797,-0.670351,60.0",
    ),
    (
        "cam2_boulevard",
        "Far Boulevard Overview (Bevy Cam 2)",
        "56.23809,2.9985719,28.96291,0.0020175162,0.35272083,-0.0007605003,0.93572617,60.0",
    ),
    (
        "cam3_intersection",
        "Le Petit Coin Intersection (Bevy Anim Cam 1)",
        "-14.752817,6.279289,5.691277,-0.031593435,-0.516736,-0.019086324,0.8553488,60.0",
    ),
)

# Exact Bevy Bistro sun vector: R_x(-0.35*PI) * R_y(-0.13*PI) * (0, 0, +1)
BEVY_BISTRO_SUN = "-0.3971,0.8178,0.4167"

RE_LIVE = re.compile(r'WORKBENCH LIVE \| BACKEND=(\S+) GPU="([^"]+)" VK=(\S+) TIER=(\d+) SG=(\d+) VRAM=(\d+)MiB')
RE_MESH = re.compile(r"MESH POOL \| source=.+? meshes=(\d+) mats=(\d+) insts=(\d+) verts=(\d+) tris=(\d+)")
RE_SUMMARY = re.compile(
    r"BENCH_SUMMARY \| label=(\S+) res=(\d+)x(\d+) frames=(\d+) "
    r"avg_gpu_ms=([0-9.]+) p50_gpu_ms=([0-9.]+) p95_gpu_ms=([0-9.]+) p99_gpu_ms=([0-9.]+) "
    r"low1_gpu_ms=([0-9.]+) avg_gpu_fps=([0-9.]+) low1_gpu_fps=([0-9.]+) "
    r"avg_wall_ms=([0-9.]+) p99_wall_ms=([0-9.]+)"
)
RE_TEL = re.compile(
    r"GPU_TELEMETRY \| vram_used=([0-9.]+)MiB vram_res=([0-9.]+)MiB blocks=(\d+) allocs=(\d+) frag=([0-9.]+) \| "
    r"rg_passes=(\d+) rg_gpu=([0-9.]+)us \| swarm=(\d+)\(evts=(\d+)\) pbr_tex=(\d+) rt=(\d+)\(blas=(\d+)\) \| "
    r"hiz_p1=(\d+) hiz_p2=(\d+) frust_cull=(\d+) hiz_occ=(\d+)(.*)"
)


def parse_scene_args(ap: argparse.ArgumentParser) -> argparse.Namespace:
    ap.add_argument("--fixed-ev100", type=float, help="Override scene compensation and skip auto-exposure")
    args = ap.parse_args()
    ev = args.fixed_ev100
    if ev is not None:
        if not -32 <= ev <= 32:
            ap.error("--fixed-ev100 requires a finite value in [-32, 32]")
        if args.write_md:
            ap.error("Fixed exposure requires a separate JSON report. Omit --write-md.")
        out = getattr(args, "out", None) or getattr(args, "out_json", None)
        if out and (out.resolve() == DEFAULT_SUITE_JSON.resolve() or out.resolve().suffix.lower() == ".md"):
            ap.error("Choose a separate JSON output for fixed exposure")
    return args


def require_exposure(log: str, passes: dict, fixed_ev100: float | None) -> dict:
    rows = [line for line in log.splitlines() if line.startswith("BENCH_EXPOSURE")]
    adaptive = "AutoExposure" in passes
    if fixed_ev100 is None:
        if rows != ["BENCH_EXPOSURE | mode=auto"] or ("TemporalAA" in passes and not adaptive):
            raise RuntimeError("Unexpected automatic exposure mode or pass list")
        return {"mode": "auto", "auto_pass": adaptive}
    match = re.fullmatch(r"BENCH_EXPOSURE [|] mode=fixed ev100=(\S+) multiplier=(\S+)", rows[0]) if len(rows) == 1 else None
    if not match or adaptive:
        raise RuntimeError("Expected fixed exposure without an AutoExposure pass")
    try:
        ev, multiplier = map(float, match.groups())
    except ValueError as exc:
        raise RuntimeError("Malformed fixed exposure metadata") from exc
    if (not -32 <= ev <= 32 or not math.isclose(ev, fixed_ev100, rel_tol=1e-7)
            or not math.isclose(multiplier, 2.0 ** -ev, rel_tol=1e-7)):
        raise RuntimeError("Fixed exposure or multiplier differs from the requested value")
    return {"mode": "fixed", "ev100": ev, "multiplier": multiplier, "auto_pass": False}


def parse_passes(tail: str) -> dict[str, float]:
    out: dict[str, float] = {}
    for tok in tail.strip().split():
        if "=" in tok and tok.endswith("us"):
            k, v = tok.split("=", 1)
            try:
                out[k] = float(v[:-2])
            except ValueError:
                pass
    return out


def require_coverage(log: str, instances: int, rt: int, warmup: int, frames: int) -> dict:
    """Reject incomplete packed scene submissions on either rendering path."""
    rows = re.findall(r"^RT_SCENE \| packed=(\d+) seeded=(\d+) tlas=(\d+) capacity=(\d+)$", log, re.M)
    history = re.findall(r"^SCENE_COVERAGE \| sdf=(\d+) frames=(\d+) last_partial=(\d+)$", log, re.M)
    if len(rows) != 1 or len(history) != 1 or not re.search(r"^BENCH_LIGHTS \| local=0 disabled=1$", log, re.M):
        raise RuntimeError("Missing or ambiguous scene coverage or unexpected Player lights")
    packed, seeded, tlas, capacity = map(int, rows[0])
    sdf, submitted, partial = map(int, history[0])
    # last_partial is one-based. The last two submissions drain the timing ring.
    if sdf != instances * (1 - rt) or partial > warmup or submitted != warmup + frames + 2:
        raise RuntimeError(f"Incomplete frame history for {instances} instances, RT={rt}: {history[0]}")
    if (instances <= 0 or packed != instances or seeded != instances or rt not in (0, 1)
            or tlas != instances * rt or capacity < tlas or (warmup + 1) * 4096 < instances):
        raise RuntimeError(f"Incomplete scene coverage for {instances} instances, RT={rt}: {rows[0]}")
    return {"packed": packed, "seeded": seeded, "tlas": tlas, "capacity": capacity, "local_lights": 0,
            "sdf": sdf, "submitted_frames": submitted, "last_partial_frame": partial}


def run_camera(
    pal_bin: Path,
    core_lib: Path,
    shaders_dir: Path,
    pak_path: Path,
    label: str,
    cam_quat: str,
    width: int,
    height: int,
    frames: int,
    warmup: int,
    headless: bool,
    disable_rt: bool,
    screenshot_ppm: Path | None,
    *,
    lookat: bool = False,
    sun: str = BEVY_BISTRO_SUN,
    swarm: int = 0,
    fixed_ev100: float | None = None,
) -> dict:
    cmd = [
        str(pal_bin),
        "--core", str(core_lib),
        "--shaders", str(shaders_dir),
        "--pak", str(pak_path),
        "--swarm", str(swarm),
        "--width", str(width),
        "--height", str(height),
        "--cam-lookat" if lookat else "--cam-quat", cam_quat,
        "--sun", sun,
        "--outdoor-sky", "--no-local-lights",
        "--hide-ui",
        "--bench-frames", str(frames),
        "--bench-warmup", str(warmup),
        "--bench-label", label,
    ]
    if fixed_ev100 is not None:
        cmd.extend(["--fixed-ev100", str(fixed_ev100)])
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

    print(f"+ [{label}] {'Tier-0 SDF' if disable_rt else 'RT auto'} ({width}x{height}, {frames}f)...", flush=True)
    proc = subprocess.run(cmd, env=env, capture_output=True, text=True, check=True)
    combined = proc.stdout + "\n" + proc.stderr

    m_live = RE_LIVE.search(combined)
    m_mesh = list(RE_MESH.finditer(combined))
    m_sum = RE_SUMMARY.search(combined)
    m_tel = RE_TEL.search(combined)
    if (len(m_mesh) != 1 or not m_mesh[0][0].startswith(f"MESH POOL | source={pak_path} meshes=")
            or "using fallback mesh pool" in combined):
        raise RuntimeError(f"Could not verify scene load for {label}: {pak_path}")
    if not m_live or not m_sum or not m_tel:
        raise RuntimeError(f"Missing BENCH_SUMMARY or GPU_TELEMETRY for {label}:\n{combined[-1200:]}")

    indexed = re.findall(r"SIRIUS VOSE \| indexed (\d+) emissive triangles", combined)
    if len(indexed) > 1:
        raise RuntimeError(f"Ambiguous emissive triangle count for {label}")
    passes = parse_passes(m_tel[17])
    rt = int(m_tel[11])
    if (int(m_tel[8]) != swarm or ("GpuSwarmStep" in passes) != bool(swarm)
            or ("TlasBuild" in passes) != bool(rt) or (rt and not int(m_tel[12]))
            or len(passes) != int(m_tel[6]) or float(m_tel[7]) <= 0
            or int(m_tel[13]) + int(m_tel[14]) == 0 or "SiriusUpdate" not in passes):
        raise RuntimeError(f"Unexpected scene workload for {label}: {m_tel[0]}")
    if swarm:
        info = re.search(r"GPU_SWARM \| active=(\d+) mode=\d+ base_slot=(\d+) inst_cap=(\d+)", combined)
        if (not info or int(info[1]) != swarm or int(info[2]) < int(m_mesh[0][3])
                or int(info[2]) + swarm > int(info[3])):
            raise RuntimeError("Missing or overlapping swarm range")
    res = {
        "coverage": require_coverage(combined, int(m_mesh[0][3]), rt, warmup, frames),
        "swarm": swarm, "warmup": warmup,
        "emissive_triangles": int(indexed[0]) if indexed else None,
        "label": m_sum.group(1),
        "tier": int(m_tel.group(11)),
        "backend": m_live.group(1) if m_live else "unknown",
        "gpu": m_live.group(2) if m_live else "unknown",
        "vk": m_live.group(3) if m_live else "1.3",
        "vram_total_mib": int(m_live.group(6)) if m_live else 0,
        "width": int(m_sum.group(2)),
        "height": int(m_sum.group(3)),
        "frames": int(m_sum.group(4)),
        "avg_gpu_ms": float(m_sum.group(5)),
        "p50_gpu_ms": float(m_sum.group(6)),
        "p95_gpu_ms": float(m_sum.group(7)),
        "p99_gpu_ms": float(m_sum.group(8)),
        "low1_gpu_ms": float(m_sum.group(9)),
        "avg_gpu_fps": float(m_sum.group(10)),
        "low1_gpu_fps": float(m_sum.group(11)),
        "avg_wall_ms": float(m_sum.group(12)),
        "p99_wall_ms": float(m_sum.group(13)),
        "vram_used_mib": float(m_tel.group(1)),
        "vram_res_mib": float(m_tel.group(2)),
        "pbr_tex": int(m_tel.group(10)),
        "rt_enabled": int(m_tel.group(11)),
        "blas_count": int(m_tel.group(12)),
        "hiz_p1": int(m_tel.group(13)),
        "hiz_p2": int(m_tel.group(14)),
        "frust_cull": int(m_tel.group(15)),
        "hiz_occ": int(m_tel.group(16)),
        "passes_us": passes,
        "exposure": require_exposure(combined, passes, fixed_ev100),
    }
    if (res["label"] != label or res["frames"] != frames
            or min(res["avg_gpu_ms"], res["avg_wall_ms"]) <= 0
            or (disable_rt and res["rt_enabled"])):
        raise RuntimeError(f"Invalid frame sample or RT path for {label}: {m_sum[0]}")
    if headless and ((m_live and res["backend"] != "headless_vk") or (res["width"], res["height"]) != (width, height)):
        raise RuntimeError(f"Unexpected headless target for {label}: {m_sum[0]}")
    lm = m_mesh[-1]
    res["scene"] = {
        "meshes": int(lm.group(1)),
        "mats": int(lm.group(2)),
        "insts": int(lm.group(3)),
        "verts": int(lm.group(4)),
        "tris": int(lm.group(5)),
    }
    if screenshot_ppm is not None and screenshot_ppm.is_file():
        try:
            from PIL import Image

            png_path = screenshot_ppm.with_suffix(".png")
            Image.open(screenshot_ppm).save(png_path)
            screenshot_ppm.unlink(missing_ok=True)
            res["capture_png"] = str(png_path)
        except Exception:
            res["capture_ppm"] = str(screenshot_ppm)
    print(
        f"  -> avg_gpu={res['avg_gpu_ms']:.2f}ms ({res['avg_gpu_fps']:.1f} GPU FPS equiv.) "
        f"avg_wall={res['avg_wall_ms']:.3f}ms p50={res['p50_gpu_ms']:.2f}ms p99={res['p99_gpu_ms']:.2f}ms 1%low={res['low1_gpu_fps']:.1f} FPS "
        f"| Hi-Z P1={res['hiz_p1']} P2={res['hiz_p2']} frust={res['frust_cull']} occ={res['hiz_occ']} "
        f"| VRAM={res['vram_used_mib']:.1f}MiB",
        flush=True,
    )
    return res


def render_markdown(results: list[dict], args: argparse.Namespace) -> str:
    r0 = results[0]
    sc = r0.get("scene", {})
    command = (f"python3 bench/run_bistro_bench.py --width {args.width} --height {args.height} "
               f"--frames {args.frames} --warmup {args.warmup}"
               + (" --headless" if args.headless else "")
               + (" --include-tier0" if args.include_tier0 else "")
               + (" --no-captures" if args.no_captures else "") + " --write-md")
    lines = [
        "# Amazon Lumberyard Bistro — Live Vulkan 1.3 GPU Benchmark Results",
        "",
        "Measured live on the **Amazon Lumberyard Bistro Exterior** scene (ORCA v5.2, CC-BY 4.0) using the **exact 3 official camera poses, 60° vertical FOV, and directional sun vector** from Bevy's `examples/large_scenes/bistro/src/main.rs`.",
        "",
        "## Hardware & Scene Configuration",
        "",
        f"- **GPU:** `{r0['gpu']}` (Vulkan `{r0['vk']}`, `{r0['vram_total_mib']} MiB` VRAM)",
        f"- **Host OS / Arch:** `{platform.system()} {platform.release()} ({platform.machine()})`",
        f"- **Backend / Resolution:** `{r0['backend']}` @ `{r0['width']}x{r0['height']}` (`--hide-ui`, pure fullscreen 3D viewport)",
        f"- **Scene (`{args.pak.name}`):** `{sc.get('tris', 0):,}` triangles, `{sc.get('verts', 0):,}` vertices, `{sc.get('meshes', 0)}` unique meshes, `{sc.get('insts', 0)}` `MINST001` instances, `{sc.get('mats', 0)}` PBR materials, `{r0['pbr_tex']}` mipmapped BC7 KTX2 bindless textures, `ALPHA_MASK` foliage cutout enabled",
        "- **Coverage:** No Player lights or swarm. All packed instances must be uploaded and included in each RT sample.",
        f"- **Measurement:** `{r0['frames']}` hardware Vulkan timestamped frames per pose after {args.warmup} warmup frames. GPU FPS equivalents use the summed pass durations, excluding presentation.",
        "",
        "## Per-Camera GPU Performance (3 Official Bevy Bistro Poses)",
        "",
        "| Camera Pose | Ray Tier | Avg GPU (ms) | GPU FPS equiv. | p50 GPU (ms) | p99 GPU (ms) | 1% Low GPU FPS | Avg wall (ms) | p99 wall (ms) | Hi-Z P1+P2 Drawn | Frustum / Hi-Z Culled | TLSF VRAM (MiB) |",
        "| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ]
    for r in results:
        tier_s = f"Tier {r['tier']} ({'HW RayQuery' if r['rt_enabled'] else 'SDF Clipmap'})"
        drawn = f"{r['hiz_p1']}+{r['hiz_p2']}"
        culled = f"{r['frust_cull']} / {r['hiz_occ']}"
        lines.append(
            f"| `{r['label']}` | {tier_s} | **{r['avg_gpu_ms']:.2f}** | **{r['avg_gpu_fps']:.1f}** | "
            f"{r['p50_gpu_ms']:.2f} | {r['p99_gpu_ms']:.2f} | {r['low1_gpu_fps']:.1f} | "
            f"{r['avg_wall_ms']:.3f} | {r['p99_wall_ms']:.3f} | {drawn} | {culled} | {r['vram_used_mib']:.1f} |"
        )

    lines.extend([
        "",
        "## Per-Pass Render Graph GPU Breakdown (Last Completed Sample, us)",
        "",
        "| Camera Pose | Tier | TlasBuild | HiZCull P1+P2 | VisRaster P1+P2 | HiZBuild P1+P2 | Sirius GI | Shadow/Spec | Resolve | Post (TAA/Bloom/Vol) |",
        "| :--- | :---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
    ])
    for r in results:
        p = r["passes_us"]
        cull = p.get("HiZCullP1", 0.0) + p.get("HiZCullP2", 0.0)
        vis = p.get("VisRasterP1", 0.0) + p.get("VisRasterP2", 0.0)
        hiz = p.get("HiZBuildP1", 0.0) + p.get("HiZBuildP2", 0.0)
        sir = p.get("SiriusInvalidate", 0.0) + p.get("SiriusUpdate", 0.0) + p.get("SiriusReSTIR", 0.0) + p.get("SiriusDenoise", 0.0)
        sspec = p.get("ShadowAndRTAO", 0.0) + p.get("SpecularRT", 0.0)
        res_us = p.get("ResolveOpaque", p.get("ResolveAndUI", 0.0))
        post_us = (
            p.get("MotionVecs", 0.0) + p.get("HalfGBuf", 0.0) + p.get("Volumetrics", 0.0) +
            p.get("TemporalAA", 0.0) + p.get("Bloom", 0.0) + p.get("AutoExposure", 0.0) + p.get("TonemapAndUI", 0.0)
        )
        lines.append(
            f"| `{r['label']}` | T{r['tier']} | {p.get('TlasBuild', 0.0):.1f} us | {cull:.1f} us | "
            f"{vis:.1f} us | {hiz:.1f} us | {sir:.1f} us | {sspec:.1f} us | {res_us:.1f} us | {post_us:.1f} us |"
        )

    lines.extend([
        "",
        "## Reproducibility",
        "",
        "```bash",
        "# 1. Fetch & bake Amazon Lumberyard Bistro Exterior (CC-BY 4.0) into gitignored bench/.cache/bistro/",
        "python3 scripts/fetch_bistro.py --bake --max-tex 1024",
        "",
        "# 2. Run the 3-camera benchmark (works locally and headless on cloud GPUs such as Google Colab L4)",
        command,
        "```",
        "",
        "> These measurements replace the earlier RT baseline, which built the ray scene from the Player entity count.",
        "",
    ])
    return "\n".join(lines)


def main() -> int:
    ap = argparse.ArgumentParser(description="Run 3-camera Amazon Lumberyard Bistro Vulkan 1.3 benchmark")
    ap.add_argument("--pak", type=Path, default=DEFAULT_PAK)
    ap.add_argument("--pal", type=Path, default=ROOT / "build" / "verify" / "pal_posix")
    ap.add_argument("--core", type=Path, default=ROOT / "build" / "host-player" / "libmalphas_core.so")
    ap.add_argument("--shaders", type=Path, default=ROOT / "build" / "shaders")
    ap.add_argument("--width", type=int, default=1920)
    ap.add_argument("--height", type=int, default=1080)
    ap.add_argument("--frames", type=int, default=60)
    ap.add_argument("--warmup", type=int, default=10)
    ap.add_argument("--headless", action="store_true", help="Force display-less --headless-render (ideal for Colab/CI GPUs)")
    ap.add_argument("--include-tier0", action="store_true", help="Also benchmark Tier-0 Global SDF Clipmap fallback")
    ap.add_argument("--captures-dir", type=Path, default=DEFAULT_CAP_DIR)
    ap.add_argument("--no-captures", action="store_true")
    ap.add_argument("--write-md", action="store_true", help="Write bench/BISTRO_RESULTS.md")
    ap.add_argument("--out-json", type=Path, default=None)
    args = parse_scene_args(ap)
    if min(args.frames, args.width, args.height) <= 0 or args.warmup < 0:
        ap.error("Frames and dimensions must be positive, warmup must be nonnegative")

    if not args.pak.is_file():
        print(f"error: Bistro .mpak not found at {args.pak}. Run: python3 scripts/fetch_bistro.py --bake", file=sys.stderr)
        return 1

    reference = args.write_md or args.pak.resolve() == DEFAULT_PAK.resolve()
    if reference:
        check_bistro(args.pak)
    results: list[dict] = []
    tiers = [False, True] if args.include_tier0 else [False]
    for disable_rt in tiers:
        if disable_rt and not results[0]["rt_enabled"]:
            break
        for cam_id, _desc, cam_quat in BEVY_BISTRO_CAMERAS:
            tag = f"{cam_id}_t0" if disable_rt else cam_id
            suffix = "" if args.fixed_ev100 is None else f"_ev{args.fixed_ev100}"
            cap = None if args.no_captures else (args.captures_dir / f"{tag}{suffix}.ppm")
            res = run_camera(
                args.pal, args.core, args.shaders, args.pak,
                tag, cam_quat, args.width, args.height, args.frames, args.warmup,
                args.headless, disable_rt, cap, fixed_ev100=args.fixed_ev100,
            )
            if reference and res["emissive_triangles"] != BISTRO_EMISSIVE_TRIANGLES:
                raise RuntimeError("Unexpected Bistro emissive triangle count")
            if results and (any(res[k] != results[0][k] for k in ("gpu", "backend", "width", "height", "scene", "pbr_tex"))
                            or (not disable_rt and res["rt_enabled"] != results[0]["rt_enabled"])):
                raise RuntimeError("Cannot compare cameras with different render targets")
            results.append(res)

    if args.out_json:
        args.out_json.parent.mkdir(parents=True, exist_ok=True)
        args.out_json.write_text(json.dumps(results, indent=2), encoding="utf-8")
    if args.write_md:
        DEFAULT_OUT_MD.write_text(render_markdown(results, args), encoding="utf-8")
        print(f"Wrote {DEFAULT_OUT_MD.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
