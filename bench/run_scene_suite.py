#!/usr/bin/env python3
"""Measure ten headless cameras in rotating order on one Linux Vulkan device."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import platform
from statistics import median
import tempfile

import run_bistro_bench as bistro
import run_sponza2022_bench as sponza
import run_zeroday_bench as hall
from scene_inputs import inventory

ROOT = bistro.ROOT
PAL = ROOT / "build/verify/pal_posix"
PLAYER = ROOT / "build/host-player/libmalphas_core.so"
SHADERS = ROOT / "build/shaders"
SCENES = {
    "bistro": (bistro.DEFAULT_PAK, bistro.BEVY_BISTRO_CAMERAS),
    "sponza": (sponza.DEFAULT_PAK, sponza.SPONZA_CAMERAS),
    "emissive": (hall.DEFAULT_PAK, hall.ZERODAY_CAMERAS),
}
METRICS = ("avg_gpu_ms", "p50_gpu_ms", "p95_gpu_ms", "p99_gpu_ms", "avg_wall_ms", "p99_wall_ms")


def fingerprint():
    files = [PAL, PLAYER, *sorted(SHADERS.glob("*.spv")), *(s[0] for s in SCENES.values())]
    hashes = {}
    for path in files:
        with path.open("rb") as stream:
            hashes[str(path.relative_to(ROOT))] = hashlib.file_digest(stream, "sha256").hexdigest()
    return hashes


def measure(scene, camera, args, disable_rt):
    pack, _ = SCENES[scene]
    label, _, pose = camera
    common = (PAL, PLAYER, SHADERS, pack, label, pose, args.width, args.height,
              args.frames, args.warmup, True, disable_rt)
    if scene == "emissive":
        row = hall._run_cam_indoor(*common, fixed_ev100=args.fixed_ev100)
    elif scene == "sponza":
        row = sponza.run_cam_lookat(*common, 0, None, fixed_ev100=args.fixed_ev100)
    else:
        row = bistro.run_camera(*common, None, fixed_ev100=args.fixed_ev100)
    return dict(row, scene_id=scene, camera=pose)


def summarize(rows, trials, rt):
    """Require one observation per trial, camera and supported path."""
    summary = []
    if len(rows) != trials * sum(len(poses) for _, poses in SCENES.values()) * (1 + rt):
        raise RuntimeError("Unexpected number of samples")
    for scene, (_, poses) in SCENES.items():
        for label, _, _ in poses:
            for tier in range(rt, -1, -1):
                group = [r for r in rows if (r["scene_id"], r["label"], r["rt_enabled"]) == (scene, label, tier)]
                if sorted(r["trial"] for r in group) != list(range(1, trials + 1)):
                    raise RuntimeError(f"Missing or duplicate trial for {scene}/{label}/RT={tier}")
                stats = {key: median(r[key] for r in group) for key in METRICS}
                summary.append(dict(scene_id=scene, label=label, rt_enabled=tier, **stats))
    return summary


def check_scene(row):
    # A consistently incomplete pack would otherwise pass comparison across trials.
    expected = {"bistro": (1591, 2829226, 132, 1591, 266, bistro.BISTRO_EMISSIVE_TRIANGLES),
                "sponza": (405, 3747018, 28, 405, 49, 8098),
                "emissive": (141, 260, 10, 6, None, 10240)}
    geom = row.get("scene", row)
    profile = (geom["insts"], geom["tris"], geom["mats"], geom["meshes"],
               row.get("pbr_tex"), row.get("emissive_triangles"))
    if expected[row["scene_id"]] != profile:
        raise RuntimeError(f"Unexpected {row['scene_id']} workload: {profile}")


def check_inventory(row, packed):
    geom = row.get("scene", row)
    scene = row["scene_id"]
    extra = (geom["meshes"] - packed["packed_meshes"], geom["mats"] - packed["packed_materials"])
    expected = (2, 2) if scene == "emissive" else (0, 0)
    if (extra != expected or row["swarm"] != 0 or geom["insts"] != packed["instances"]
            or geom["tris"] != packed["packed_triangles"]
            or packed["instanced_triangles"] != (11896 if scene == "emissive" else geom["tris"])
            or packed["referenced_meshes"] != packed["packed_meshes"]
            or packed["referenced_materials"] != packed["packed_materials"]):
        raise RuntimeError(f"Unexpected {scene} resource usage: {packed}, reserve={extra}, swarm={row['swarm']}")
    return dict(packed, reserve_meshes=extra[0], reserve_materials=extra[1], swarm=row["swarm"])


def report_lines(report, scene):
    """Show the actual process means in trial order next to their median and tails."""
    lines = [
        "| Camera | Path | GPU mean | GPU p50 | GPU p95 | GPU p99 | Wall mean | Wall p99 | GPU means by trial |",
        "| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | --- |",
    ]
    for row in report["medians"]:
        if row["scene_id"] != scene:
            continue
        mode = "RT" if row["rt_enabled"] else "SDF"
        cells = " | ".join(f"{row[key]:.3f}" for key in METRICS)
        trials = sorted((r["trial"], r["avg_gpu_ms"]) for r in report["samples"]
                        if (r["scene_id"], r["label"], r["rt_enabled"]) == (scene, row["label"], row["rt_enabled"]))
        means = ", ".join(f"{ms:.3f}" for _, ms in trials)
        lines.append(f"| `{row['label']}` | {mode} | {cells} | {means} |")
    return lines


def write_reports(report):
    titles = {"bistro": ("Amazon Lumberyard Bistro Exterior", bistro.DEFAULT_OUT_MD),
              "sponza": ("Intel Sponza 2022", sponza.DEFAULT_OUT_MD),
              "emissive": ("Synthetic emissive hall", hall.DEFAULT_OUT_MD)}
    for scene, (title, path) in titles.items():
        first = next(r for r in report["samples"] if r["scene_id"] == scene)
        pack = SCENES[scene][0].relative_to(ROOT)
        resources = report["resources"][scene]
        lines = [
            f"# {title} — headless Vulkan",
            "",
            f"{report['utc'][:10]} UTC · {first['gpu']} · {first['width']} × {first['height']} · {report['host']}",
            "",
            f"{resources['instances']:,} instances reference {resources['referenced_meshes']:,} packed meshes and "
            f"{resources['referenced_materials']} materials. The meshes contain {resources['packed_triangles']:,} triangles. "
            f"Counting every instance gives {resources['instanced_triangles']:,} triangles before culling. "
            f"{resources['negative_tangents']:,} packed vertices have negative tangent handedness. "
            f"The loaded pool adds {resources['reserve_meshes']} reserve meshes and {resources['reserve_materials']} reserve materials. "
            "Automatic exposure. Player lights and swarm disabled. SDF uses analytic proxies.",
            "",
            f"Median of {report['trials']} runs per camera and path. Each run measured {report['frames']} frames "
            f"after {report['warmup']} warmup frames. All times are milliseconds. GPU sums timed passes. "
            "Wall measures intervals between frame starts. The p99 columns give the median of the per-run p99s.",
            "",
            *report_lines(report, scene),
        ]
        if scene == "bistro":
            lines.extend(["", "Ten MASK materials cover 173 instances. Two BLEND materials cover ten instances. "
                          f"The live Vose table indexed {first['emissive_triangles']:,} triangles from eight uniform maps "
                          "and two textured shop signs. Six materials use scalar transmission on 46 instances (896 triangles)."])
        elif scene == "sponza":
            lines.extend(["", "The four BLEND decal instances account for 8,140 of the packed triangles. "
                          f"The live Vose table indexed {first['emissive_triangles']:,} light bulb triangles."])
        else:
            lines.extend(["", "The four source meshes include shared emitters. "
                          "The studio reserves are unused by the packed instances."])
        lines.extend(["", f"Pack SHA-256 `{report['sha256'][str(pack)]}`.", "",
                      "Reproduce with `pixi run bench-scenes --write-md` after [scene preparation](SCENES.md). "
                      "Earlier partial RT timings are withdrawn.", ""])
        if scene == "emissive":
            lines.extend([hall.HALL_VIEWS, "", f"The live Vose table indexed {first['emissive_triangles']:,} emissive triangles. "
                          "The synthetic scene is separate from the external Zero-Day asset.", ""])
        if scene == "sponza":
            lines.extend(["Frank Meinl and Anton Kaplanyan, [Intel Sample Library]"
                          "(https://www.intel.com/content/www/us/en/developer/topic-technology/graphics-processing-research/samples.html), 2022. "
                          "See the archive credits_license.txt.", ""])
        path.write_text("\n".join(lines), encoding="utf-8")


def run(args):
    for name in list(os.environ):
        if name.startswith("MALPHAS_"):
            del os.environ[name]
    exterior = bistro.check_bistro(SCENES["bistro"][0])
    atrium = sponza.check_sponza(SCENES["sponza"][0])
    hashes = fingerprint()
    instance_counts = {"bistro": 1591, "sponza": 405, "emissive": 141}
    inputs = {key: inventory(scene[0], instance_counts[key]) for key, scene in SCENES.items()}
    for key, expected in (("bistro", 550768), ("sponza", 134935)):
        if inputs[key]["negative_tangents"] != expected:
            raise RuntimeError(f"Unexpected tangent signs in {key}. Rebuild the scene pack before benchmarking.")
    resources = {}
    rows = []
    scenes = list(SCENES)
    rt = None
    for trial in range(args.trials):
        for scene in scenes[trial % len(scenes):] + scenes[:trial % len(scenes)]:
            cameras = SCENES[scene][1]
            for camera in cameras[trial % len(cameras):] + cameras[:trial % len(cameras)]:
                for disable_rt in ((True, False) if trial % 2 and rt else (False, True)):
                    if disable_rt and not rt:
                        continue
                    row = measure(scene, camera, args, disable_rt)
                    if rt is None:
                        rt = row["rt_enabled"]
                        if args.require_rt and not rt:
                            raise RuntimeError("Hardware ray queries were requested but unavailable")
                    if rows and (row["gpu"], row["backend"]) != (rows[0]["gpu"], rows[0]["backend"]):
                        raise RuntimeError("Device or backend changed")
                    if rows and row["exposure"] != rows[0]["exposure"]:
                        raise RuntimeError("Exposure changed between samples")
                    check_scene(row)
                    resources[scene] = check_inventory(row, inputs[scene])
                    if row["rt_enabled"] != (0 if disable_rt else rt):
                        raise RuntimeError(f"Rendering path changed for {scene}")
                    rows.append(dict(row, trial=trial + 1))
    summary = summarize(rows, args.trials, rt)
    if hashes != fingerprint():
        raise RuntimeError("Scene, shaders or executables changed during measurement")
    report = dict(utc=datetime.now(timezone.utc).isoformat(), host=platform.platform(), trials=args.trials,
                  warmup=args.warmup, frames=args.frames, exposure=rows[0]["exposure"],
                  resources=resources, sha256=hashes, bistro_masks=exterior["mask"], bistro_transmission=exterior["transmission"],
                  blend={"bistro": exterior["blend"], "sponza": atrium["blend"]}, samples=rows, medians=summary)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.out.parent) as tmp:
        path = Path(tmp) / "report.json"
        path.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n")
        path.replace(args.out)
    if args.write_md:
        write_reports(report)
    print(f"Wrote {len(rows)} samples and {len(summary)} camera/path summaries to {args.out}")


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", type=Path)
    ap.add_argument("--trials", type=int, default=3)
    ap.add_argument("--frames", type=int, default=120)
    ap.add_argument("--warmup", type=int, default=20)
    ap.add_argument("--width", type=int, default=1920)
    ap.add_argument("--height", type=int, default=1080)
    ap.add_argument("--write-md", action="store_true", help="Update the three tracked camera reports")
    ap.add_argument("--require-rt", action="store_true")
    args = bistro.parse_scene_args(ap)
    if args.out is None:
        args.out = bistro.DEFAULT_SUITE_JSON
        if args.fixed_ev100 is not None:
            args.out = args.out.with_name(f"scene-suite-ev{args.fixed_ev100}.json")
    if min(args.trials, args.frames, args.width, args.height) <= 0 or args.warmup < 0:
        ap.error("Invalid trial count, target size, frame count or warmup")
    run(args)
