#!/usr/bin/env python3
"""Reproducible 3-camera + GPU_SWARM Intel Sponza 2022 Vulkan 1.3 benchmark harness."""

from __future__ import annotations

import argparse
import json
import platform
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "bench"))
import run_bistro_bench as rb  # noqa: E402
from scene_inputs import check_sponza  # noqa: E402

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
    *, fixed_ev100: float | None = None,
) -> dict:
    row = rb.run_camera(pal_bin, core_lib, shaders_dir, pak_path, label, cam_lookat, width, height,
                        frames, warmup, headless, disable_rt, screenshot_ppm,
                        lookat=True, sun=SPONZA_SUN, swarm=swarm_n, fixed_ev100=fixed_ev100)
    row["tier"] = "Tier-1 RT" if row["rt_enabled"] else "Tier-0 SDF"
    if swarm_n:
        row["tier"] += f" + {swarm_n} SWARM"
    row.update(row["scene"])
    return row


def write_markdown(results: list[dict], out_md: Path, args: argparse.Namespace) -> None:
    r0 = results[0]
    lines = [
        "# Intel Sponza 2022 — Vulkan 1.3 Benchmark Results",
        "",
        f"- **GPU:** `{r0['gpu']}` (`{r0['backend']}`)",
        f"- **Host:** `{platform.system()} {platform.machine()}`",
        f"- **Scene:** `{args.pak.name}` — `{r0['meshes']}` meshes, `{r0['insts']}` instances, `{r0['mats']}` PBR materials, **`{r0['tris']:,}` triangles**",
        f"- **Resolution:** `{r0['width']}x{r0['height']}`",
        "",
        f"- **Measurement:** {args.frames} frames after {args.warmup} warmup frames. No Player lights.",
        "- **Coverage:** RT rows require the full packed scene. Any extra swarm is raster only.",
        "- **Scope:** GPU pass sums and frame intervals are distinct. Earlier partial RT timings are withdrawn.",
        "",
        "| Camera | Mode | Avg GPU (ms) | p99 GPU (ms) | Avg wall (ms) | p99 wall (ms) | TLSF VRAM (MiB) |",
        "| :--- | :--- | ---: | ---: | ---: | ---: | ---: |",
    ]
    for r in results:
        lines.append(
            f"| `{r['label']}` | {r['tier']} | **{r['avg_gpu_ms']:.2f}** | {r['p99_gpu_ms']:.2f} | {r['avg_wall_ms']:.3f} | {r['p99_wall_ms']:.3f} | {r['vram_used_mib']:.1f} |"
        )
    lines.extend([
        "",
        "Source: Frank Meinl and Anton Kaplanyan, [Intel Sample Library](https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-processing-research/samples.html), 2022. See the archive credits_license.txt.",
        "",
        "## Reproducing",
        "```bash",
        "python3 scripts/fetch_sponza2022.py --bake",
        f"python3 bench/run_sponza2022_bench.py --width {args.width} --height {args.height} "
        f"--frames {args.frames} --warmup {args.warmup} --swarm {args.swarm}"
        + (" --headless" if args.headless else "") + (" --include-tier0" if args.include_tier0 else "")
        + (" --no-captures" if args.no_captures else "") + " --write-md",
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
    ap.add_argument("--no-captures", action="store_true")
    args = rb.parse_scene_args(ap)
    if min(args.width, args.height, args.frames) <= 0 or min(args.warmup, args.swarm) < 0:
        ap.error("Invalid target size, frame, warmup or swarm count")

    if not args.pak.is_file():
        raise FileNotFoundError(f"Missing {args.pak}. Run: python3 scripts/fetch_sponza2022.py --bake")

    if args.write_md or args.pak.resolve() == DEFAULT_PAK.resolve():
        check_sponza(args.pak)

    pal_bin = ROOT / "build" / "verify" / "pal_posix"
    core_lib = ROOT / "build" / "host-player" / "libmalphas_core.so"
    shaders_dir = ROOT / "build" / "shaders"
    results = []

    def measure(label, lookat, disable_rt=False, swarm=0, capture=None):
        row = run_cam_lookat(pal_bin, core_lib, shaders_dir, args.pak, label, lookat,
                             args.width, args.height, args.frames, args.warmup, args.headless,
                             disable_rt, swarm, capture, fixed_ev100=args.fixed_ev100)
        if results and (any(row[k] != results[0][k] for k in ("gpu", "backend", "width", "height", "scene", "pbr_tex"))
                        or (not disable_rt and row["rt_enabled"] != results[0]["rt_enabled"])):
            raise RuntimeError("Cannot compare cameras with different render targets, paths or scenes")
        results.append(row)

    for idx, (label, _desc, lookat) in enumerate(SPONZA_CAMERAS):
        suffix = "auto" if args.fixed_ev100 is None else f"ev{args.fixed_ev100}"
        cap = DEFAULT_CAP_DIR / f"{label}_{suffix}.ppm" if idx == 0 and not args.no_captures else None
        measure(label, lookat, capture=cap)
        if args.include_tier0 and results[0]["rt_enabled"]:
            measure(label, lookat, disable_rt=True)
    if args.swarm > 0:
        measure("cam1_atrium_swarm", SPONZA_CAMERAS[0][2], swarm=args.swarm)

    if args.out_json:
        args.out_json.parent.mkdir(parents=True, exist_ok=True)
        args.out_json.write_text(json.dumps(results, indent=2), encoding="utf-8")
    if args.write_md:
        write_markdown(results, DEFAULT_OUT_MD, args)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
