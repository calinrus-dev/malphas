#!/usr/bin/env python3
"""Time ResolveOpaque on Linux with a fixed point-light list after each Player tick."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import statistics as stats
import subprocess
import tempfile

CAMERA = "0.3,2.55,6.2,0,1.3,0,52"
SUN = "-0.70,0.52,0.48"
SOURCE = Path(__file__).with_name("lights_player.c")
MAX_LIGHTS = 1024
DEFAULT_COUNTS = [0, 1, 16, 64, 256, 257, MAX_LIGHTS]


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def match(pattern, log):
    found = re.search(pattern, log)
    if not found or "LIGHT_ERROR" in log or "using fallback mesh pool" in log:
        raise RuntimeError(f"Failed check {pattern!r}\n{log[:1200]}")
    return found


def capture_rgb(path, w, h):
    data = path.read_bytes()
    header = f"P6\n{w} {h}\n255\n".encode()
    if not data.startswith(header) or len(data) != len(header) + w*h*3:
        raise RuntimeError("Unexpected capture format or dimensions")
    return data[len(header):]


def changed_pixels(a, b):
    # A pixel changed if any RGB channel changed by at least five 8-bit codes.
    return sum(abs(a[i]-b[i]) >= 5 or abs(a[i+1]-b[i+1]) >= 5 or abs(a[i+2]-b[i+2]) >= 5
               for i in range(0, len(a), 3))


def p99(values):
    # Nearest rank. Keep each trial separate, as for the median.
    return sorted(values)[(99 * len(values) - 1) // 100]


def run(args, temp):
    root, w, h = args.engine.resolve(), args.width, args.height
    build = root / "build"
    real = build / "host-player/libmalphas_core.so"
    pal = build / "verify/pal_posix"
    shaders = build / "shaders"
    pak = build / "assets/showcase.mpak"
    wrapper = temp / "lights_player.so"
    subprocess.run([os.environ.get("CC", "cc"), "-std=c11", "-O2", "-fPIC", "-shared",
                    "-Wall", "-Wextra", "-Werror", "-I", root / "pal", "-I", root / "deps/stolas/pal",
                    "-I", root / "deps/phoenix/pal", SOURCE, "-o", wrapper, "-ldl"], check=True)
    env = {k: v for k, v in os.environ.items()
           if k not in ("DISPLAY", "WAYLAND_DISPLAY") and not k.startswith(("MALPHAS_", "LIGHT_"))}
    env.update(LIGHT_PLAYER=str(real), MALPHAS_GPU_TELEMETRY="1", LC_ALL="C")
    if args.disable_rt:
        env["MALPHAS_DISABLE_RT"] = "1"
    base = [pal, "--core", wrapper]
    guard = subprocess.run([*base, "--check-player"], cwd=temp, env=dict(env, LIGHT_COUNT=str(MAX_LIGHTS+1)),
                           capture_output=True, text=True, timeout=30)
    if guard.returncode != 2 or f"LIGHT_ERROR expected 0..{MAX_LIGHTS} lights" not in guard.stderr:
        raise RuntimeError("The out-of-range check failed")
    cmd = [*base, "--swarm", "0", "--headless-render", "--shaders", shaders, "--pak", pak,
           "--width", str(w), "--height", str(h), "--cam-lookat", CAMERA, "--sun", SUN, "--hide-ui", "--fixed-ev100", "0"]
    result = dict(width=w, height=h, camera=CAMERA, sun=SUN, frames=args.frames, warmup=args.warmup,
                  trials=args.trials, ev100=0, light_bytes=MAX_LIGHTS * 64, rejected_count=MAX_LIGHTS+1, local_shadows=False, counts=args.counts,
                  sha256={p.name: digest(p) for p in (real, pal, pak, SOURCE, shaders/"visibility_resolve.frag.spv")},
                  runs=[])
    profile = None

    def execute(n, *extra, ticks, tail=False):
        nonlocal profile
        run_env = dict(env, LIGHT_COUNT=str(n))
        if tail:
            run_env["LIGHT_TAIL_ONLY"] = "1"
        p = subprocess.run([*cmd, *extra], cwd=temp, env=run_env,
                           capture_output=True, text=True, timeout=180)
        log = p.stdout + "\n" + p.stderr
        if p.returncode:
            raise RuntimeError(f"PAL returned {p.returncode}\n{log[:1200]}")
        match(r"MESH POOL \| source=" + re.escape(str(pak)) + r" meshes=11 mats=10 insts=0 verts=\d+ tris=26884", log)
        gpu = match(r'BACKEND=headless_vk GPU="([^"]+)" VK=(\S+)', log)
        rt = int(match(r"GPU_TELEMETRY .* swarm=0\(.*? rt=([01])\(", log)[1])
        match(rf"BENCH_LIGHTS \| local={n} disabled=0", log)
        match(r"BENCH_EXPOSURE \| mode=fixed ev100=0 multiplier=1", log)
        match(r"LOCAL_SHADOWS \| resolve_rt=0", log)
        if re.findall(r"^LIGHT_TAIL slot=(\d+)$", log, re.M) != ([str(n-1)] if tail else []):
            raise RuntimeError("Unexpected tail control mode")
        header = match(rf"LIGHT_RUN count={n} ticks={ticks} original=1 sun=1.00 ambient=1.00 flags=(\d+)", log)
        match(rf"WORKBENCH EXIT .*rendered_frames={ticks} .*reloads=0", log)
        current = dict(gpu=gpu[1], vulkan=gpu[2], rt=rt, flags=int(header[1]))
        if (profile is not None and current != profile) or (args.disable_rt and rt):
            raise RuntimeError("Rendering path or environment changed")
        profile = current
        return log

    # Separate first-frame checks avoid contaminating timed runs with file I/O.
    captures = args.captures or temp
    captures.mkdir(parents=True, exist_ok=True)
    def image(n, tag, tail=False):
        ppm = captures / f"{tag}.ppm"
        ppm.unlink(missing_ok=True)
        execute(n, "--max-frames", "1", "--screenshot", ppm, ticks=1, tail=tail)
        return capture_rgb(ppm, w, h)
    baseline = image(0, "zero")
    noise = changed_pixels(baseline, image(0, "zero-repeat"))
    diffs = {n: changed_pixels(baseline, image(n, f"points-{n}")) for n in args.counts if n}
    if min(diffs.values()) <= noise:
        raise RuntimeError(f"Light response not above repeated-zero noise ({noise}): {diffs}")
    # A stale resolve shader capped at 256 would still pass every dense-grid check above.
    tails = {n: changed_pixels(baseline, image(n, f"tail-{n}", tail=True)) for n in args.counts if n > 256}
    if any(changed <= noise for changed in tails.values()):
        raise RuntimeError(f"Last light not visible above repeated-zero noise ({noise}): {tails}")
    result.update(profile=profile, pixels=dict(threshold=5, repeated_zero=noise, changed=diffs, tail_only=tails))
    print("Pixel control", result["pixels"], profile, flush=True)

    for trial in range(args.trials):
        # Paired forward and reverse runs counterbalance load and clock drift.
        for n in (args.counts if trial % 2 == 0 else reversed(args.counts)):
            log = execute(n, "--bench-frames", str(args.frames), "--bench-warmup", str(args.warmup),
                          ticks=args.frames + args.warmup + 2)
            fields = match(rf"BENCH_SUMMARY .*res={w}x{h} frames={args.frames} avg_gpu_ms=([\d.]+)"
                           r".*avg_wall_ms=([\d.]+)", log)
            rows = re.findall(r"^LIGHT_US (\d+) ([\d.]+) ([\d.]+) ([\d.]+)$", log, re.M)
            if [int(row[0]) for row in rows] != list(range(args.warmup + args.frames)):
                raise RuntimeError("Incomplete frame sequence")
            resolve, total, cpu = zip(*[tuple(map(float, row[1:])) for row in rows[args.warmup:]])
            if min(cpu) <= 0:
                raise RuntimeError("Missing process CPU interval")
            if abs(stats.mean(total) - float(fields[1])*1000) > 0.51:
                raise RuntimeError("The per-frame total disagrees with BENCH_SUMMARY")
            result["runs"].append(dict(trial=trial+1, points=n, resolve_us=resolve, gpu_us=total, process_cpu_us=cpu,
                                       avg_wall_ms=float(fields[2])))
            print(f"trial {trial+1}, {n:3} lights   ResolveOpaque {stats.median(resolve):8.1f} us"
                  f"   GPU {stats.median(total):8.1f} us", flush=True)
    # Summaries are medians over trial medians, not pooled frame samples.
    summary = {}
    for n in args.counts:
        cases = [row for row in result["runs"] if row["points"] == n]
        summary[n] = {}
        for key in ("resolve_us", "gpu_us", "process_cpu_us"):
            summary[n][key] = stats.median(stats.median(row[key]) for row in cases)
            summary[n]["p99_" + key] = stats.median(p99(row[key]) for row in cases)
        summary[n]["delta_resolve_us"] = summary[n]["resolve_us"] - summary[0]["resolve_us"]
        summary[n]["delta_gpu_us"] = summary[n]["gpu_us"] - summary[0]["gpu_us"]
    result["median_of_medians"] = summary
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, indent=2, allow_nan=False) + "\n")
    print(json.dumps(summary, indent=2))


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("engine", type=Path, help="Built Malphas checkout with matching private PAL headers")
    ap.add_argument("--out", type=Path, default=Path("bench/.cache/lights.json"))
    ap.add_argument("--captures", type=Path)
    ap.add_argument("--counts", type=int, nargs="+", default=DEFAULT_COUNTS)
    ap.add_argument("--width", type=int, default=1920)
    ap.add_argument("--height", type=int, default=1080)
    ap.add_argument("--frames", type=int, default=120)
    ap.add_argument("--warmup", type=int, default=30)
    ap.add_argument("--trials", type=int, default=4)
    ap.add_argument("--disable-rt", action="store_true", help="Use SDF for the scene instead of hardware RT")
    a = ap.parse_args()
    if len(a.counts) < 2 or a.counts != sorted(set(a.counts)) or a.counts[0] != 0 or a.counts[-1] > MAX_LIGHTS:
        ap.error(f"counts must start at zero and increase up to {MAX_LIGHTS}")
    if a.frames < 1 or a.warmup < 0 or a.frames+a.warmup > 65536 or a.trials < 1 or a.width < 640 or a.height < 360:
        ap.error("invalid size, warmup, sample count or trials")
    if a.captures:
        a.captures = a.captures.resolve()
    with tempfile.TemporaryDirectory(prefix="malphas_lights_") as folder:
        run(a, Path(folder))
