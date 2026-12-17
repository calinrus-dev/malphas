#!/usr/bin/env python3
"""Time ResolveOpaque on Linux with a fixed point-light list after each Player tick."""
import argparse
import hashlib
import json
import math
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


METRICS = ("resolve_us", "gpu_us", "process_cpu_us", "thread_cpu_us", "wall_us")


def sample_window(wall, seconds):
    """Select consecutive complete frames. Each phase reaches its own wall-time target."""
    ends = []
    elapsed = 0.0
    for end, interval in enumerate(wall, 1):
        elapsed += interval
        if elapsed >= seconds * 1e6:
            ends.append(end)
            if len(ends) == 2:
                return tuple(ends)
            elapsed = 0.0
    return None


def read_samples(log, count, warmup, pal_gpu_ms):
    rows = re.findall(r"^LIGHT_US (\d+) " + " ".join([r"([\d.]+)"] * len(METRICS)) + "$", log, re.M)
    if [int(row[0]) for row in rows] != list(range(count)):
        raise RuntimeError("Incomplete frame sequence")
    data = {key: tuple(float(row[i]) for row in rows) for i, key in enumerate(METRICS, 1)}
    if any(not math.isfinite(v) or v <= 0 for series in data.values() for v in series):
        raise RuntimeError("Invalid frame interval")
    if abs(stats.mean(data["gpu_us"][warmup:]) - pal_gpu_ms * 1000) > 0.51:
        raise RuntimeError("The per-frame total disagrees with BENCH_SUMMARY")
    return data


def temperature(gpu):
    # Outside the timed process. Never guess which GPU ran a multi-device test.
    try:
        lines = subprocess.check_output(
            ["nvidia-smi", "--query-gpu=name,temperature.gpu", "--format=csv,noheader,nounits"],
            text=True, timeout=5, stderr=subprocess.DEVNULL).splitlines()
        if len(lines) == 1 and lines[0].rsplit(",", 1)[0].strip() == gpu:
            value = float(lines[0].rsplit(",", 1)[1])
            return value if math.isfinite(value) else None
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return None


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
    if args.spread:
        env["LIGHT_SPREAD"] = "1"
    if args.disable_rt:
        env["MALPHAS_DISABLE_RT"] = "1"
    base = [pal, "--core", wrapper]
    guard = subprocess.run([*base, "--check-player"], cwd=temp, env=dict(env, LIGHT_COUNT=str(MAX_LIGHTS+1)),
                           capture_output=True, text=True, timeout=30)
    if guard.returncode != 2 or f"LIGHT_ERROR expected 0..{MAX_LIGHTS} lights" not in guard.stderr:
        raise RuntimeError("The out-of-range check failed")
    cmd = [*base, "--swarm", "0", "--headless-render", "--shaders", shaders, "--pak", pak,
           "--width", str(w), "--height", str(h), "--cam-lookat", CAMERA, "--sun", SUN, "--hide-ui", "--fixed-ev100", "0"]
    result = dict(width=w, height=h, camera=CAMERA, sun=SUN, frames=None if args.seconds else args.frames,
                  warmup=None if args.seconds else args.warmup, seconds_per_phase=args.seconds,
                  spacing_factor=4 if args.spread else 1,
                  trials=args.trials, ev100=0, light_bytes=MAX_LIGHTS * 64, rejected_count=MAX_LIGHTS+1, local_shadows=False, counts=args.counts,
                  sha256={p.name: digest(p) for p in (real, pal, pak, SOURCE, Path(__file__), shaders/"visibility_resolve.frag.spv",
                                                     shaders/"visibility_resolve_rt.frag.spv")},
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
        match(rf"(?m)^LIGHT_SPACING factor={result['spacing_factor']}$", log)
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

    budgets = {}
    for trial in range(args.trials):
        # Paired forward and reverse runs counterbalance load and clock drift.
        for n in (args.counts if trial % 2 == 0 else reversed(args.counts)):
            # Start with a short pilot for each load. Retry the full process on a short window.
            warmup = 4 if args.seconds else args.warmup
            budget = budgets.get(n, 36) if args.seconds else warmup + args.frames
            discarded = []
            for _ in range(5):
                frames = budget - warmup
                before = temperature(profile["gpu"])
                log = execute(n, "--bench-frames", str(frames), "--bench-warmup", str(warmup),
                              ticks=budget + 2)
                after = temperature(profile["gpu"])
                fields = match(rf"BENCH_SUMMARY .*res={w}x{h} frames={frames} avg_gpu_ms=([\d.]+)"
                               r".*avg_wall_ms=([\d.]+)", log)
                data = read_samples(log, budget, warmup, float(fields[1]))
                wall = data["wall_us"]
                window = sample_window(wall, args.seconds) if args.seconds else (warmup, budget)
                if window:
                    break
                discarded.append(budget)
                estimate = math.ceil(2.2e6 * args.seconds / stats.median(wall[warmup:]))
                budget = min(65536, max(math.ceil(budget * 1.15), estimate))
            else:
                raise RuntimeError(f"Could not reach both time targets at {n} lights: {discarded}")
            start, end = window
            budgets[n] = budget
            selected = {k: v[start:end] for k, v in data.items()}
            result["runs"].append(dict(trial=trial+1, points=n, **selected, sample_start=start,
                                       sample_end=end, total_frames=budget, discarded_budgets=discarded,
                                       warmup_us=sum(wall[:start]), warmup_last_us=wall[start-1] if start else 0,
                                       measured_us=sum(selected["wall_us"]), temperature_c=[before, after],
                                       process_cpu_cores=sum(selected["process_cpu_us"])/sum(selected["wall_us"]),
                                       avg_wall_ms=float(fields[2])))
            print(f"trial {trial+1}, {n:4} lights, {end-start} frames"
                  f"   ResolveOpaque {stats.median(selected['resolve_us']):8.1f} us"
                  f"   GPU {stats.median(selected['gpu_us']):8.1f} us", flush=True)
    # Summaries are medians over trial medians, not pooled frame samples.
    summary = {}
    for n in args.counts:
        cases = [row for row in result["runs"] if row["points"] == n]
        summary[n] = {}
        for key in METRICS:
            summary[n][key] = stats.median(stats.median(row[key]) for row in cases)
            summary[n]["p99_" + key] = stats.median(p99(row[key]) for row in cases)
        summary[n]["process_cpu_cores"] = stats.median(row["process_cpu_cores"] for row in cases)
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
    ap.add_argument("--frames", type=int)
    ap.add_argument("--warmup", type=int)
    ap.add_argument("--seconds", type=float, help="Minimum wall seconds for each of warmup and measurement")
    ap.add_argument("--spread", action="store_true", help="Quadruple XZ spacing around the first point")
    ap.add_argument("--trials", type=int, default=4)
    ap.add_argument("--disable-rt", action="store_true", help="Use SDF for the scene instead of hardware RT")
    a = ap.parse_args()
    if a.seconds is not None and (a.frames is not None or a.warmup is not None or not 0 < a.seconds <= 60):
        ap.error("use --seconds in (0, 60] without --frames or --warmup")
    a.frames = 120 if a.frames is None else a.frames
    a.warmup = 30 if a.warmup is None else a.warmup
    if len(a.counts) < 2 or a.counts != sorted(set(a.counts)) or a.counts[0] != 0 or a.counts[-1] > MAX_LIGHTS:
        ap.error(f"counts must start at zero and increase up to {MAX_LIGHTS}")
    if a.frames < 1 or a.warmup < 0 or a.frames+a.warmup > 65536 or a.trials < 1 or a.width < 640 or a.height < 360:
        ap.error("invalid size, warmup, sample count or trials")
    if a.captures:
        a.captures = a.captures.resolve()
    with tempfile.TemporaryDirectory(prefix="malphas_lights_") as folder:
        run(a, Path(folder))
