#!/usr/bin/env python3
"""Reproducible 24-benchmark ECS suite runner: Malphas Planar ECS vs Flecs v4.2.0 vs Bevy ECS 0.20.1."""

from __future__ import annotations

import argparse
import datetime as dt
import json
import math
import os
import platform
import shutil
import statistics
import subprocess
import sys
import urllib.request
from pathlib import Path
from typing import Any

BENCH_DIR = Path(__file__).resolve().parent
REPO_ROOT = BENCH_DIR.parent
CACHE_DIR = BENCH_DIR / ".cache"
FLECS_CACHE = CACHE_DIR / "flecs"
BUILD_DIR = BENCH_DIR / "build"

FLECS_VERSION = "4.2.0"
BEVY_VERSION = "0.20.1"
FLECS_URLS = {
    "flecs.h": f"https://raw.githubusercontent.com/SanderMertens/flecs/v{FLECS_VERSION}/distr/flecs.h",
    "flecs.c": f"https://raw.githubusercontent.com/SanderMertens/flecs/v{FLECS_VERSION}/distr/flecs.c",
}

CHECKSUM_REL_TOL = 1e-5
CHECKSUM_ABS_TOL = 1e-2

PERF_TARGET_BENCH = "21_complex_entity_24comp_hot_cold_50k"
PERF_EVENTS = [
    "L1-dcache-load-misses",
    "LLC-load-misses",
    "dTLB-load-misses",
    "instructions",
    "cycles",
]

BENCHMARK_META: list[dict[str, Any]] = [
    {"id": "01_simple_insert_10k", "category": "Spawn", "shared": True, "desc": "10k entity spawn (Pos, Vel) one-by-one"},
    {"id": "02_batch_insert_10k", "category": "Bulk Ingest", "shared": True, "desc": "10k batch spawn from external AoS RAM buffers (240 KB)"},
    {"id": "03_simple_iter_10k", "category": "Dense Iter", "shared": True, "desc": "10k dense Pos += Vel * dt (L1/L2 regime)"},
    {"id": "04_frag_iter_26x64", "category": "Fragmentation", "shared": True, "desc": "26 tag-fragmented archetypes x 64 entities scale"},
    {"id": "05_heavy_math_10k", "category": "Compute SIMD", "shared": True, "desc": "10k integrate + identical Cody-Waite sincos rotation"},
    {"id": "06_sparse_changed_2rdrs", "category": "Change Detect", "shared": True, "desc": "10k world, 1% clustered dirty, 2 non-destructive readers"},
    {"id": "07_hierarchy_4lvl_10k", "category": "Hierarchy", "shared": True, "desc": "10k 4-level scene graph transform propagation"},
    {"id": "08_add_remove_10k", "category": "Transitions", "shared": True, "desc": "10k archetype add+remove Vel roundtrip"},
    {"id": "09_random_lookup_10k", "category": "Random Access", "shared": True, "desc": "10k checked random entity Pos lookups (xorshift32)"},
    {"id": "10_parallel_iter_64k", "category": "Parallel 64K", "shared": True, "desc": "65,536 dense Pos += Vel * dt across 6 P-cores"},
    {"id": "11_dynamic_blobs_10k", "category": "Dynamic Blobs", "shared": True, "desc": "10k heterogeneous variable-size components (4/12/32/64B)"},
    {"id": "12_sparse_dontfrag_10k", "category": "SparseSet", "shared": True, "desc": "10k non-fragmenting sparse add + get + remove"},
    {"id": "13_mn_relations_10k", "category": "M:N Relations", "shared": True, "desc": "20k M:N Likes edges + wildcard query + 500 target deletes"},
    {"id": "14_deep_12lvl_dfs_10k", "category": "Deep Hierarchy", "shared": True, "desc": "10k 12-level DFS chains + 100 reparents + propagation"},
    {"id": "15_scale_iter_100k", "category": "Scale 100K", "shared": True, "desc": "100k dense Pos += Vel * dt (L2/L3 cache regime)"},
    {"id": "16_scale_parallel_250k", "category": "Parallel 250K", "shared": True, "desc": "250k parallel Pos += Vel * dt across 6 P-cores (L3/DRAM)"},
    {"id": "17_sparse_changed_uniform_1pct", "category": "Change Detect", "shared": True, "desc": "10k world, 1% uniformly scattered (i%100==0), 2 readers"},
    {"id": "18_churn_spawn_despawn_50k", "category": "Entity Churn", "shared": True, "desc": "50k spawn + 25k interleaved despawn + 25k respawn + iter"},
    {"id": "19_mixed_frame_sim_50k", "category": "Mixed Frame", "shared": True, "desc": "50k frame: 30k move + 10k hierarchy + 1% dirty + 2k cmds"},
    {"id": "20_snapshot_roundtrip_50k", "category": "Snapshot", "shared": False, "desc": "50k binary world snapshot save + restore + checksum (Malphas)"},
    {"id": "21_complex_entity_24comp_hot_cold_50k", "category": "Hot/Cold 24C", "shared": True, "desc": "50k complex 24-comp (~416B/ent): 100% hot + 10% med + 0.5% cold"},
    {"id": "22_dirty_tile_broadphase_spatial_50k", "category": "Spatial 50K", "shared": True, "desc": "50k incremental Fat-AABB broadphase (5% moving) + 2,000 4x4x4 overlap queries"},
    {"id": "23_skeletal_hierarchy_skinning_2k_rigs", "category": "Skeletal 128K", "shared": True, "desc": "2,000 rigs x 64 bones (128k joints): frustum cull (~60% vis) + NLERP + Mat3x4"},
    {"id": "24_ecs_to_gpu_scene_mirror_100k", "category": "GPU Mirror 100K", "shared": True, "desc": "100k renderables (2% move + 200 churn) -> write-only 80B DirtyXformPacket ring"},
]


def env_with_pixi() -> dict[str, str]:
    env = os.environ.copy()
    pixi_bin = str(Path.home() / ".pixi" / "bin")
    path_parts = env.get("PATH", "").split(os.pathsep)
    if pixi_bin not in path_parts:
        env["PATH"] = pixi_bin + os.pathsep + env.get("PATH", "")
    return env


def run_cmd(cmd: list[str], *, env: dict[str, str] | None = None, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
    print("+", " ".join(cmd), flush=True)
    return subprocess.run(cmd, check=True, env=env, cwd=cwd, text=True)


def detect_p_cores() -> str:
    """Auto-detect 1 logical thread per physical P-core (highest max_freq tier) on Linux."""
    cpu_root = Path("/sys/devices/system/cpu")
    entries: list[tuple[int, int, int]] = []  # (max_freq, core_id, cpu_id)
    if cpu_root.is_dir():
        for p in sorted(cpu_root.glob("cpu[0-9]*")):
            suffix = p.name[3:]
            if not suffix.isdigit():
                continue
            cpu_id = int(suffix)
            freq_p = p / "cpufreq" / "cpuinfo_max_freq"
            core_p = p / "topology" / "core_id"
            try:
                max_freq = int(freq_p.read_text().strip())
                core_id = int(core_p.read_text().strip())
                entries.append((max_freq, core_id, cpu_id))
            except OSError:
                continue
    if entries:
        top_freq = max(e[0] for e in entries)
        # Treat cores within 10% of top max frequency as P-cores (handles turbo-bin deltas e.g. 4.6 vs 4.7 GHz)
        threshold = int(top_freq * 0.90)
        by_core: dict[int, int] = {}
        for max_freq, core_id, cpu_id in sorted(entries, key=lambda x: x[2]):
            if max_freq >= threshold and core_id not in by_core:
                by_core[core_id] = cpu_id
        p_cpus = sorted(by_core.values())
        if len(p_cpus) >= 2:
            return ",".join(str(c) for c in p_cpus)
    # Fallback matching 6 P-core Alder Lake/Raptor Lake layout or available count
    ncpu = os.cpu_count() or 1
    if ncpu >= 12:
        return "0,2,4,6,8,10"
    return ",".join(str(i) for i in range(ncpu))


def _flecs_header_matches_version(hdr: Path) -> bool:
    if not hdr.is_file():
        return False
    head = hdr.read_text(encoding="utf-8", errors="ignore")[:8192]
    major, minor, patch = FLECS_VERSION.split(".")
    return (
        f"#define FLECS_VERSION_MAJOR {major}" in head
        and f"#define FLECS_VERSION_MINOR {minor}" in head
        and f"#define FLECS_VERSION_PATCH {patch}" in head
    )


def ensure_flecs_sources() -> None:
    FLECS_CACHE.mkdir(parents=True, exist_ok=True)
    dst_h = FLECS_CACHE / "flecs.h"
    dst_c = FLECS_CACHE / "flecs.c"
    if dst_c.is_file() and _flecs_header_matches_version(dst_h):
        return

    # Optional local bootstrap cache via FLECS_CACHE_DIR (if present and exact v4.2.0)
    if env_dir := os.environ.get("FLECS_CACHE_DIR"):
        bdir = Path(env_dir)
        bh = bdir / "flecs.h"
        bc = bdir / "flecs.c"
        if bc.is_file() and _flecs_header_matches_version(bh):
            print(f"[cache] Bootstrapping Flecs v{FLECS_VERSION} from {bdir}", flush=True)
            shutil.copy2(bh, dst_h)
            shutil.copy2(bc, dst_c)
            return

    for fname, url in FLECS_URLS.items():
        dst = FLECS_CACHE / fname
        print(f"[fetch] Downloading {url} -> {dst}", flush=True)
        with urllib.request.urlopen(url, timeout=60) as resp:
            dst.write_bytes(resp.read())
    if not _flecs_header_matches_version(dst_h):
        raise RuntimeError(f"Fetched Flecs header does not match v{FLECS_VERSION}")


def build_flecs() -> Path:
    ensure_flecs_sources()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    flecs_c = FLECS_CACHE / "flecs.c"
    flecs_o = FLECS_CACHE / "flecs.o"
    bench_c = BENCH_DIR / "flecs" / "bench_flecs.c"
    out_bin = BUILD_DIR / "bench_flecs"
    cflags = ["-O3", "-march=native", "-DNDEBUG", "-DFLECS_NDEBUG", "-flto=auto", "-std=gnu11"]
    if not flecs_o.is_file() or flecs_o.stat().st_mtime < flecs_c.stat().st_mtime:
        run_cmd(["gcc", *cflags, "-c", str(flecs_c), "-o", str(flecs_o)])
    run_cmd([
        "gcc", *cflags,
        "-I", str(FLECS_CACHE),
        str(bench_c), str(flecs_o),
        "-lm", "-lpthread",
        "-o", str(out_bin),
    ])
    return out_bin


def build_bevy() -> Path:
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    env = env_with_pixi()
    existing_rustflags = env.get("RUSTFLAGS", "").strip()
    env["RUSTFLAGS"] = (existing_rustflags + " -C target-cpu=native").strip()
    target_dir = BUILD_DIR / "bevy_target"
    run_cmd(
        [
            "cargo", "build", "--release",
            "--manifest-path", str(BENCH_DIR / "bevy" / "Cargo.toml"),
            "--target-dir", str(target_dir),
        ],
        env=env,
    )
    return target_dir / "release" / "bevy_ecs_bench"


def build_malphas() -> tuple[Path, Path]:
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    env = env_with_pixi()
    mojo = shutil.which("mojo", path=env["PATH"])
    pixi = shutil.which("pixi", path=env["PATH"])
    out_so = BUILD_DIR / "libbench_malphas.so"
    mojo_src = BENCH_DIR / "malphas" / "bench_malphas_lib.mojo"
    if mojo:
        mojo_cmd = [mojo, "build", "-I", str(REPO_ROOT / "src"), "--emit", "shared-lib", str(mojo_src), "-o", str(out_so)]
    elif pixi:
        mojo_cmd = [pixi, "run", "mojo", "build", "-I", str(REPO_ROOT / "src"), "--emit", "shared-lib", str(mojo_src), "-o", str(out_so)]
    else:
        raise RuntimeError("Neither 'mojo' nor 'pixi' found in PATH")
    run_cmd(mojo_cmd, env=env, cwd=REPO_ROOT)

    driver_c = BENCH_DIR / "malphas" / "bench_malphas_driver.c"
    out_bin = BUILD_DIR / "bench_malphas"
    run_cmd([
        "gcc", "-O3", "-march=native", "-DNDEBUG", "-std=c11",
        "-Wall", "-Wextra", "-Werror", "-Wpedantic",
        str(driver_c), "-ldl", "-lpthread",
        "-o", str(out_bin),
    ])
    return out_bin, out_so


def read_perf_event_paranoid() -> int | None:
    p = Path("/proc/sys/kernel/perf_event_paranoid")
    try:
        return int(p.read_text(encoding="utf-8").strip())
    except (OSError, ValueError):
        return None


def _parse_perf_csv(stderr_text: str) -> dict[str, int | None]:
    """Parse `perf stat -x,` output, handling both plain and hybrid PMU event names."""
    totals: dict[str, int | None] = {ev: None for ev in PERF_EVENTS}
    for raw_line in stderr_text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        fields = line.split(",")
        if len(fields) < 3:
            continue
        raw_val = fields[0].strip()
        raw_event = fields[2].strip()
        # Match canonical event name (handles plain `instructions` and hybrid `cpu_core/instructions/`)
        matched_ev: str | None = None
        for ev in PERF_EVENTS:
            if raw_event == ev or raw_event.endswith(f"/{ev}/") or raw_event.startswith(f"{ev}:") or f"/{ev}:" in raw_event:
                matched_ev = ev
                break
        if matched_ev is None:
            continue
        if raw_val.startswith("<") or not raw_val:
            continue
        try:
            num = int(float(raw_val))
        except ValueError:
            continue
        totals[matched_ev] = (totals[matched_ev] or 0) + num
    return totals


def collect_perf_telemetry(
    engines: list[str],
    cmds: dict[str, list[str]],
    pin_cores: str | None,
) -> dict[str, Any]:
    """Collect optional Linux `perf stat` hardware counters for Benchmark #21, degrading gracefully."""
    paranoid = read_perf_event_paranoid()
    perf_bin = shutil.which("perf")
    base_info: dict[str, Any] = {
        "requested": True,
        "available": False,
        "target_benchmark": PERF_TARGET_BENCH,
        "events": list(PERF_EVENTS),
        "perf_event_paranoid": paranoid,
        "reason": "",
        "engines": {},
    }
    if not perf_bin:
        p_note = f" (kernel perf_event_paranoid={paranoid})" if paranoid is not None else ""
        base_info["reason"] = f"'perf' binary not found in PATH{p_note}"
        print(f"[perf] Skipping hardware counters: {base_info['reason']}", flush=True)
        return base_info

    # Probe permissions on a trivial command before profiling engines
    ev_arg = ",".join(PERF_EVENTS)
    probe = subprocess.run(
        [perf_bin, "stat", "-x,", "-e", ev_arg, "--", "true"],
        capture_output=True,
        text=True,
    )
    probe_counts = _parse_perf_csv(probe.stderr)
    has_any_counter = any(v is not None for v in probe_counts.values())
    if probe.returncode != 0 or not has_any_counter:
        err_snip = ""
        for ln in probe.stderr.splitlines():
            s = ln.strip()
            if s and not s.startswith("<"):
                err_snip = s
                break
        p_note = f"perf_event_paranoid={paranoid}" if paranoid is not None else "restricted kernel PMU permissions"
        detail = f"; {err_snip}" if err_snip else ""
        base_info["reason"] = f"Hardware counters unavailable ({p_note}{detail})"
        print(f"[perf] Skipping hardware counters: {base_info['reason']}", flush=True)
        return base_info

    print(f"\n[perf] Collecting hardware counters for {PERF_TARGET_BENCH}...", flush=True)
    engines_out: dict[str, Any] = {}
    for eng in engines:
        cmd = [*cmds[eng], "--only", PERF_TARGET_BENCH]
        if pin_cores and shutil.which("taskset"):
            cmd = ["taskset", "-c", pin_cores, *cmd]
        perf_cmd = [perf_bin, "stat", "-x,", "-e", ev_arg, "--", *cmd]
        proc = subprocess.run(perf_cmd, capture_output=True, text=True)
        if proc.returncode != 0:
            base_info["reason"] = f"perf stat failed for {eng} (rc={proc.returncode})"
            print(f"[perf] Warning: {base_info['reason']}", flush=True)
            continue
        counts = _parse_perf_csv(proc.stderr)
        ins = counts.get("instructions")
        cyc = counts.get("cycles")
        ipc = round(float(ins) / float(cyc), 3) if (ins is not None and cyc is not None and cyc > 0) else None
        engines_out[eng] = {
            "L1-dcache-load-misses": counts.get("L1-dcache-load-misses"),
            "LLC-load-misses": counts.get("LLC-load-misses"),
            "dTLB-load-misses": counts.get("dTLB-load-misses"),
            "instructions": ins,
            "cycles": cyc,
            "ipc": ipc,
        }
        print(
            f"  [perf] {eng:8s} L1D_miss={counts.get('L1-dcache-load-misses')} "
            f"LLC_miss={counts.get('LLC-load-misses')} dTLB_miss={counts.get('dTLB-load-misses')} IPC={ipc}",
            flush=True,
        )

    if engines_out:
        base_info["available"] = True
        base_info["engines"] = engines_out
    elif not base_info["reason"]:
        base_info["reason"] = "perf stat collected no valid hardware counter samples"
    return base_info


def run_engine_once(cmd: list[str], pin_cores: str | None, only: str | None = None) -> dict[str, dict[str, Any]]:
    full_cmd = [*cmd, "--only", only] if only else list(cmd)
    if pin_cores and shutil.which("taskset"):
        full_cmd = ["taskset", "-c", pin_cores, *full_cmd]
    proc = subprocess.run(full_cmd, check=True, capture_output=True, text=True)
    parsed: dict[str, dict[str, Any]] = {}
    for line in proc.stdout.splitlines():
        line = line.strip()
        if not line.startswith("BENCH "):
            continue
        parts = line.split()
        if len(parts) < 4:
            raise RuntimeError(f"Malformed BENCH line: {line}")
        bench_id = parts[1]
        time_us = float(parts[2])
        checksum = float(parts[3])
        extra: dict[str, Any] = {}
        for tok in parts[4:]:
            if "=" in tok:
                k, v = tok.split("=", 1)
                try:
                    extra[k] = int(v) if v.isdigit() else float(v)
                except ValueError:
                    extra[k] = v
        parsed[bench_id] = {"us": time_us, "checksum": checksum, "extra": extra}
    return parsed


def percentile(sorted_vals: list[float], pct: float) -> float:
    if not sorted_vals:
        return 0.0
    if len(sorted_vals) == 1:
        return sorted_vals[0]
    pos = (len(sorted_vals) - 1) * (pct / 100.0)
    lo = math.floor(pos)
    hi = math.ceil(pos)
    if lo == hi:
        return sorted_vals[lo]
    return sorted_vals[lo] + (sorted_vals[hi] - sorted_vals[lo]) * (pos - lo)


def check_close(a: float, b: float) -> tuple[bool, float]:
    diff = abs(a - b)
    scale = max(abs(a), abs(b), 1.0)
    rel = diff / scale
    ok = diff <= max(CHECKSUM_ABS_TOL, CHECKSUM_REL_TOL * max(abs(a), abs(b)))
    return ok, rel


def validate_checksums(
    engines: list[str],
    raw_trials: dict[str, list[dict[str, dict[str, Any]]]],
    active_meta: list[dict[str, Any]] | None = None,
) -> dict[str, dict[str, Any]]:
    """Fail loudly if any within-engine or cross-engine Float64 checksum diverges."""
    failures: list[str] = []
    report: dict[str, dict[str, Any]] = {}

    for meta in (active_meta if active_meta is not None else BENCHMARK_META):
        bid = meta["id"]
        engine_chks: dict[str, float] = {}
        for eng in engines:
            if not meta["shared"] and eng != "malphas":
                continue
            trials_for_bid = [t[bid] for t in raw_trials[eng] if bid in t]
            if len(trials_for_bid) != len(raw_trials[eng]):
                failures.append(f"{bid}: engine '{eng}' missing results in one or more trials")
                continue
            ref_c = trials_for_bid[0]["checksum"]
            for ti, rec in enumerate(trials_for_bid[1:], start=2):
                ok, rel = check_close(ref_c, rec["checksum"])
                if not ok:
                    failures.append(
                        f"{bid}: engine '{eng}' unstable checksum between trial 1 ({ref_c:.6f}) "
                        f"and trial {ti} ({rec['checksum']:.6f}, rel={rel:.2e})"
                    )
            engine_chks[eng] = ref_c

        if len(engine_chks) >= 2:
            eng_names = list(engine_chks.keys())
            base_eng = eng_names[0]
            base_val = engine_chks[base_eng]
            max_rel = 0.0
            for other_eng in eng_names[1:]:
                ok, rel = check_close(base_val, engine_chks[other_eng])
                max_rel = max(max_rel, rel)
                if not ok:
                    failures.append(
                        f"{bid}: CHECKSUM MISMATCH {base_eng}={base_val:.6f} vs "
                        f"{other_eng}={engine_chks[other_eng]:.6f} (rel={rel:.2e})"
                    )
            report[bid] = {"status": "PASS", "checksums": engine_chks, "max_rel_diff": max_rel}
        elif len(engine_chks) == 1:
            report[bid] = {"status": "PASS", "checksums": engine_chks, "max_rel_diff": 0.0}

    if failures:
        print("\n=== CHECKSUM VALIDATION FAILED ===", file=sys.stderr)
        for f in failures:
            print("  FAIL:", f, file=sys.stderr)
        raise SystemExit(2)
    return report


def capture_cmd_line(cmd: list[str], *, env: dict[str, str] | None = None) -> str:
    try:
        res = subprocess.run(cmd, check=True, capture_output=True, text=True, env=env)
        for line in res.stdout.splitlines():
            if line.strip():
                return line.strip()
    except Exception:
        pass
    return "unknown"


def collect_machine_metadata(pin_cores: str) -> dict[str, Any]:
    env = env_with_pixi()
    cpu_model = "unknown"
    mem_gib = 0.0
    try:
        for line in Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="ignore").splitlines():
            if line.startswith("model name"):
                cpu_model = line.split(":", 1)[1].strip()
                break
    except OSError:
        pass
    try:
        for line in Path("/proc/meminfo").read_text(encoding="utf-8", errors="ignore").splitlines():
            if line.startswith("MemTotal:"):
                kb = int(line.split()[1])
                mem_gib = round(kb / (1024 * 1024), 1)
                break
    except OSError:
        pass

    mojo = shutil.which("mojo", path=env["PATH"])
    pixi = shutil.which("pixi", path=env["PATH"])
    mojo_ver = (
        capture_cmd_line([mojo, "--version"], env=env)
        if mojo
        else capture_cmd_line([pixi, "run", "mojo", "--version"], env=env)
        if pixi
        else "unknown"
    )
    git_sha = capture_cmd_line(["git", "-C", str(REPO_ROOT), "rev-parse", "--short", "HEAD"])

    return {
        "generated_at_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "git_commit": git_sha,
        "hardware": {
            "cpu_model": cpu_model,
            "arch": platform.machine(),
            "logical_cpus": os.cpu_count() or 1,
            "pinned_cores": pin_cores,
            "memory_gib": mem_gib,
            "os": f"{platform.system()} {platform.release()}",
        },
        "toolchains": {
            "gcc": capture_cmd_line(["gcc", "--version"]),
            "rustc": capture_cmd_line(["rustc", "--version"], env=env),
            "mojo": mojo_ver,
            "flecs": f"v{FLECS_VERSION}",
            "bevy_ecs": BEVY_VERSION,
        },
    }


def fmt_ratio(other_us: float | None, malphas_us: float | None) -> str:
    if other_us is None or malphas_us is None or malphas_us <= 0.0:
        return "—"
    r = other_us / malphas_us
    if r >= 1.0:
        return f"**{r:.2f}x**"
    return f"{r:.2f}x"


def write_outputs(
    metadata: dict[str, Any],
    engines: list[str],
    trials: int,
    mode: str,
    pin_cores: str,
    raw_trials: dict[str, list[dict[str, dict[str, Any]]]],
    chk_report: dict[str, dict[str, Any]],
    perf_telemetry: dict[str, Any] | None = None,
) -> None:
    benchmarks_out: list[dict[str, Any]] = []
    for meta in BENCHMARK_META:
        bid = meta["id"]
        entry: dict[str, Any] = {
            "id": bid,
            "category": meta["category"],
            "description": meta["desc"],
            "shared": meta["shared"],
            "checksum_status": chk_report.get(bid, {}).get("status", "N/A"),
            "checksum_max_rel_diff": chk_report.get(bid, {}).get("max_rel_diff", 0.0),
            "results": {},
        }
        for eng in engines:
            if not meta["shared"] and eng != "malphas":
                entry["results"][eng] = None
                continue
            vals = [t[bid]["us"] for t in raw_trials[eng]]
            svals = sorted(vals)
            extra = raw_trials[eng][-1][bid].get("extra", {})
            if bid == "20_snapshot_roundtrip_50k" and "bytes" in extra:
                med = statistics.median(svals)
                extra = {
                    "bytes": extra["bytes"],
                    "mb_s": round(float(extra["bytes"]) / med, 2) if med > 0 else 0.0,
                }
            elif bid == "24_ecs_to_gpu_scene_mirror_100k" and "bytes" in extra:
                b_cnt = int(extra["bytes"])
                extra = {
                    "packets": int(extra.get("packets", b_cnt // 80)),
                    "bytes": b_cnt,
                    "kib_frame": round(float(b_cnt) / 1024.0, 2),
                }
            entry["results"][eng] = {
                "median_us": round(statistics.median(svals), 4),
                "min_us": round(svals[0], 4),
                "p95_us": round(percentile(svals, 95.0), 4),
                "trials_us": [round(v, 4) for v in vals],
                "checksum": raw_trials[eng][0][bid]["checksum"],
                "extra": extra,
            }
        m_res = entry["results"].get("malphas")
        f_res = entry["results"].get("flecs")
        b_res = entry["results"].get("bevy")
        entry["speedup_vs_flecs"] = (
            round(f_res["median_us"] / m_res["median_us"], 2)
            if (m_res and f_res and m_res["median_us"] > 0)
            else None
        )
        entry["speedup_vs_bevy"] = (
            round(b_res["median_us"] / m_res["median_us"], 2)
            if (m_res and b_res and m_res["median_us"] > 0)
            else None
        )
        benchmarks_out.append(entry)

    payload = {
        "schema_version": 1,
        **metadata,
        "config": {
            "mode": mode,
            "trials": trials,
            "engines": engines,
            "pin_cores": pin_cores,
            "checksum_rel_tol": CHECKSUM_REL_TOL,
            "checksum_abs_tol": CHECKSUM_ABS_TOL,
            "compiler_flags": {
                "flecs": "-O3 -march=native -DNDEBUG -DFLECS_NDEBUG -flto=auto -std=gnu11",
                "bevy": "cargo --release (lto=thin, codegen-units=1) RUSTFLAGS='-C target-cpu=native'",
                "malphas": "mojo build -I src --emit shared-lib (+ gcc -O3 -march=native driver)",
            },
        },
        "checksum_verification": "PASS",
        "perf_telemetry": perf_telemetry,
        "benchmarks": benchmarks_out,
    }

    arch_tag = platform.machine()
    json_path = BENCH_DIR / f"baseline_linux_{arch_tag}.json"
    json_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")

    # Generate RESULTS.md
    hw = metadata["hardware"]
    tc = metadata["toolchains"]
    lines: list[str] = [
        "# Malphas Planar ECS Benchmark Results",
        "",
        f"Generated: `{metadata['generated_at_utc']}` | Commit: `{metadata['git_commit']}` | "
        f"Mode: `{mode}` (`{trials}` pinned trials per engine) | Checksums: **100% PASS**",
        "",
        "## Test Environment",
        "",
        f"- **CPU**: `{hw['cpu_model']}` (`{hw['logical_cpus']}` logical CPUs; pinned via `taskset -c {hw['pinned_cores']}` to physical P-cores)",
        f"- **Memory / OS**: `{hw['memory_gib']} GiB` RAM | `{hw['os']}` (`{hw['arch']}`)",
        f"- **Malphas Planar ECS (`malphas_ecs`)**: `{tc['mojo']}` (`mojo build -I src --emit shared-lib`; standalone `ecs.types` with zero `abi.host` coupling)",
        f"- **Flecs {tc['flecs']}**: `{tc['gcc']}` (`-O3 -march=native -DNDEBUG -DFLECS_NDEBUG -flto=auto -std=gnu11`)",
        f"- **Bevy ECS {tc['bevy_ecs']}**: `{tc['rustc']}` (`--release`, `lto = \"thin\"`, `codegen-units = 1`, `RUSTFLAGS=\"-C target-cpu=native\"`)",
        "",
        "## Head-to-Head Comparison (Median Latency in Microseconds, Lower Is Better)",
        "",
        "| # | Benchmark | Malphas Planar ECS (us) | Flecs v4.2.0 (us) | Bevy ECS 0.20.1 (us) | vs Flecs | vs Bevy | Float64 Checksum |",
        "|---:|---|---:|---:|---:|---:|---:|---:|",
    ]

    wins_flecs = 0
    wins_bevy = 0
    shared_count = 0
    for idx, b in enumerate(benchmarks_out, start=1):
        m = b["results"].get("malphas")
        f = b["results"].get("flecs")
        bv = b["results"].get("bevy")
        m_str = f"{m['median_us']:.2f}" if m else "N/A"
        f_str = f"{f['median_us']:.2f}" if f else "N/A*"
        bv_str = f"{bv['median_us']:.2f}" if bv else "N/A*"
        if m and f and bv:
            shared_count += 1
            if m["median_us"] < f["median_us"]:
                wins_flecs += 1
            if m["median_us"] < bv["median_us"]:
                wins_bevy += 1
        if b["id"] == "20_snapshot_roundtrip_50k" and m and m["extra"]:
            m_str = f"{m['median_us']:.2f} ({m['extra']['mb_s']:.1f} MB/s)"
        elif b["id"] == "24_ecs_to_gpu_scene_mirror_100k":
            if m and m["extra"] and "kib_frame" in m["extra"]:
                m_str = f"{m['median_us']:.2f} ({m['extra']['kib_frame']:.2f} KiB/f)"
            if f and f["extra"] and "kib_frame" in f["extra"]:
                f_str = f"{f['median_us']:.2f} ({f['extra']['kib_frame']:.2f} KiB/f)"
            if bv and bv["extra"] and "kib_frame" in bv["extra"]:
                bv_str = f"{bv['median_us']:.2f} ({bv['extra']['kib_frame']:.2f} KiB/f)"
        chk_val = (m or f or bv)["checksum"]
        chk_cell = f"`{chk_val:.1f}` ({b['checksum_status']})"
        lines.append(
            f"| {idx:02d} | `{b['id']}` | {m_str} | {f_str} | {bv_str} | "
            f"{fmt_ratio(f['median_us'] if f else None, m['median_us'] if m else None)} | "
            f"{fmt_ratio(bv['median_us'] if bv else None, m['median_us'] if m else None)} | "
            f"{chk_cell} |"
        )

    lines.extend([
        "",
        f"Summary across `{shared_count}` shared benchmarks (`01`–`19`, `21`–`24`): Malphas Planar ECS leads Flecs v4.2.0 on **{wins_flecs}/{shared_count}** and Bevy ECS 0.20.1 on **{wins_bevy}/{shared_count}**.",
        "",
        "## Trial Spread (Min / Median / P95 in Microseconds)",
        "",
        "| Benchmark | Malphas (min / med / p95) | Flecs (min / med / p95) | Bevy (min / med / p95) |",
        "|---|---:|---:|---:|",
    ])
    for b in benchmarks_out:
        def _tri(res: dict[str, Any] | None) -> str:
            if not res:
                return "N/A"
            return f"{res['min_us']:.2f} / {res['median_us']:.2f} / {res['p95_us']:.2f}"
        lines.append(
            f"| `{b['id']}` | {_tri(b['results'].get('malphas'))} | "
            f"{_tri(b['results'].get('flecs'))} | {_tri(b['results'].get('bevy'))} |"
        )

    if perf_telemetry is not None:
        lines.extend([
            "",
            f"## Hardware Counter Telemetry (`--perf`, `{PERF_TARGET_BENCH}`)",
            "",
        ])
        if perf_telemetry.get("available") and perf_telemetry.get("engines"):
            lines.extend([
                "| Engine | L1D Load Misses | LLC Load Misses | dTLB Load Misses | Instructions | Cycles | IPC |",
                "|---|---:|---:|---:|---:|---:|---:|",
            ])
            def _fmt_cnt(v: Any) -> str:
                return f"{int(v):,}" if isinstance(v, (int, float)) else "N/A"
            for eng in engines:
                rec = perf_telemetry["engines"].get(eng)
                if not rec:
                    continue
                ipc_s = f"{rec['ipc']:.3f}" if rec.get("ipc") is not None else "N/A"
                lines.append(
                    f"| `{eng}` | {_fmt_cnt(rec.get('L1-dcache-load-misses'))} | "
                    f"{_fmt_cnt(rec.get('LLC-load-misses'))} | {_fmt_cnt(rec.get('dTLB-load-misses'))} | "
                    f"{_fmt_cnt(rec.get('instructions'))} | {_fmt_cnt(rec.get('cycles'))} | {ipc_s} |"
                )
        else:
            reason = perf_telemetry.get("reason") or "Hardware counters unavailable on this host"
            lines.append(f"- **Status**: Graceful fallback — {reason}.")
            lines.append("- **To enable on Linux**: install `perf` and lower `/proc/sys/kernel/perf_event_paranoid` (e.g., `sudo sysctl kernel.perf_event_paranoid=1`), then re-run `python3 bench/run_all.py --full --perf`.")

    lines.extend([
        "",
        "## Methodological Caveats & Fairness Rules",
        "",
        "- **Identical Workload & Checksum Gate**: Every shared benchmark (`01`–`19`, `21`–`24`) executes the exact same initial data, math (including identical Cody-Waite + minimax `fast_sincos` on `05` and `24`), and post-run Float64 verification across all three engines. `bench/run_all.py` fails loudly if any checksum diverges beyond `rel_tol=1e-5` / `abs_tol=1e-2`.",
        "- **Idiomatic Fast Paths for Competitors**: Flecs runs with `EcsQueryCacheAuto`, `ecs_bulk_init`, `EcsSparse`, `EcsDontFragment`, `EcsCascade | EcsUp`, `ecs_readonly_begin/end` (stage-deferred commands), and `ecs_set_threads(6)` under `-O3 -march=native -DNDEBUG -DFLECS_NDEBUG -flto=auto`. Bevy 0.20.1 runs with `contiguous_iter_mut`, `contiguous_par_iter_mut`, `ChildOf`/`Children`, `Query::get`, `#[component(storage = \"SparseSet\")]`, `CommandQueue`, and `ComputeTaskPool(6)` under `--release` + `target-cpu=native` + thin LTO.",
        "- **Change-Detection Granularity (`06` Clustered vs `17` Uniform 1%)**: Both benchmarks mutate 1% of 10,000 entities and verify 2 independent non-destructive readers (`r1 == r2 > 0` plus full 10k `WorldPos.x` checksum). Bevy tracks per-entity `ComponentTicks` (8 B/entity), Malphas tracks 8-wide SIMD tile epochs (0.5 B/entity, visiting 13 tiles = 104 entities in `06` and 100 tiles = 800 entities in `17`), and Flecs tracks table-level `EcsQueryDetectChanges` (visiting the full 10k table). Reporting both clustered (`06`) and uniformly scattered (`17`) patterns exposes this architectural trade-off transparently.",
        "- **L2/L3/DRAM Scale Regime (`15_scale_iter_100k`, `16_scale_parallel_250k`)**: At 100k–250k entities (~2.4–6.0 MB working sets), throughput becomes memory-bandwidth bound rather than L1 compute-bound. Malphas replaces per-tile epoch loops during full-chunk sweeps with O(1) `uniform_epoch` in `SlabHeader` and walks contiguous per-archetype slab pointer arrays instead of linked lists.",
        "- **Heterogeneous Dynamic Structs (`11_dynamic_blobs_10k`)**: 10,000 entities across 4 heterogeneous archetypes carrying variable-size user components (`Blob4` 4 B, `Blob12` 12 B, `Blob32` 32 B, `Blob64` 64 B), updating `Blob4.a += Blob64.v[0]` for 500 iterations. Flecs and Bevy store each struct in AoS table columns (`Blob64` streams 64 B/entity); Malphas auto-routes all 4 scalar POD structs to True Per-Field SoA (`STORAGE_TABLE_PLANAR_SOA` + `ecs_arch_planar_view[T]`), storing all 16 leaves of `Blob64` in separate 64B-aligned SIMD `W = 8` columns so the sweep reads only `v0` (4 B/entity instead of 64 B/entity).",
        "- **Complex 24-Component Hot/Cold Entities (`21_complex_entity_24comp_hot_cold_50k`)**: 50,000 entities carrying 24 distinct components (~416 B/entity: 6 Hot = 76 B, 4 Medium = 32 B, 14 Cold = 304 B). Each of 100 measured frames executes (a) 100% hot spatial integration (`Pos += Vel * dt; WorldPos = Pos + AabbExt * 0.5`), (b) 10% medium gameplay tick (every 10th entity: `Health.cur += Stamina.cur * 0.001`), and (c) 0.5% cold tick (every 200th entity: `Inventory.slots[0] += 1.0`). Flecs and Bevy store each component in a separate AoS table column; Malphas separates its 14 `Cold[T]` (`STORAGE_TABLE_COLD`) components into sibling `cold_slab_ptr` chunks while auto-routing all 7 Hot/Medium user structs (`BenchRotQuat`, `BenchScale`, `BenchAabbExt`, `BenchHealth`, `BenchStamina`, `BenchCooldown`, `BenchAiState`) to True Per-Field SoA (`STORAGE_TABLE_PLANAR_SOA` + `PlanarView[T]`) for fused 64B-aligned AVX2 `W = 8` sweeps over `AabbExt.{x,y,z}` and zero `.max` cache-line pollution on `Health.cur`/`Stamina.cur`.",
        "- **Incremental Spatial Broadphase (`22_dirty_tile_broadphase_spatial_50k`)**: 50,000 entities in `[0, 200)^3` with `Pos` + `HalfExtent` (`0.5..1.5`). Over 30 measured frames, 5% (`2,500`/frame, rotating batch) move by `(0.05, -0.03, 0.04)` and update the spatial index incrementally with a 15% Fat-AABB margin (avoiding cell re-bucketing while inside fat bounds), followed by 2,000 deterministic `4x4x4` AABB overlap queries. Malphas uses `src/ecs/spatial.mojo` (`SpatialGrid` with packed 32B `Aabb32` tight/fat arrays — 2 per 64B cache line — plus `PlanarView[BenchHalfExtent]`/`PlanarView[BenchSpatialSlot]` dirty-tile sync); Flecs and Bevy use an idiomatic uniform spatial hash grid with equivalent 15% Fat-AABB margin and change-detection updates. All 3 engines match exact overlap count + ID sum + per-query ID XOR.",
        "- **Skeletal Hierarchy Skinning (`23_skeletal_hierarchy_skinning_2k_rigs`)**: 2,000 character rigs x 64 topological bones (`128,000` joints, depth 8–11, 2 keyframes with shortest-path quaternion NLERP sign flips). Every frame frustum-culls all 2,000 rigs (exact 60% = 1,200 visible = 76,800 evaluated joints; 40% = 800 culled) and writes sequential `Mat3x4` (`48 B`) palettes into a `6.14 MB` buffer. Malphas uses `src/ecs/anim.mojo` (`AnimRigPool` + `anim_cull_rigs_frustum_simd` + `anim_evaluate_visible_rigs_simd`, evaluating 8 visible rigs simultaneously in SIMD); Flecs and Bevy store rig state in ECS components and evaluate the exact same math into contiguous palette slices.",
        "- **ECS-to-GPU Scene Mirror (`24_ecs_to_gpu_scene_mirror_100k`)**: 100,000 renderable entities (`Pos`, `Yaw`, `Scale`, 32-bit `GpuSlot`, `MeshId`, `MatId`). Each of 50 measured frames mutates 2% (`2,000` rotating 8-aligned entities) + despawns 100 and respawns 100 transient renderables, then packs all 2,100 dirty entities sequentially write-only into a double-buffered `80 B` `DirtyXformPacket` `UploadRing[2]` (`164.06 KiB/frame`) using identical Cody-Waite `fast_sincos`. Malphas uses `src/rhi/planner.mojo` (`rhi_pack_dirty_xform_packets` over `DIRTY_CH_XFORM`/`DIRTY_CH_RENDER` + 32-bit `gpu_slot` + 8-wide SIMD `sincos_tile`); Flecs uses `EcsQueryDetectChanges` + `DirtyMark`; Bevy uses `Or<(Changed<RenderTransform>, Added<RenderTransform>)>`.",
        "- **M:N Relationships (`13_mn_relations_10k`)**: Flecs uses native `EcsDontFragment` pairs with automatic target-delete cleanup; Malphas uses its bidirectional M:N `RelationStore`; Bevy lacks built-in M:N pair relations and uses the standard `LikesTargets(Vec<Entity>)` + `HashSet` retain pattern. All three verify identical pre- and post-delete edge counts.",
        "- **Binary World Snapshot (`20_snapshot_roundtrip_50k`)**: Marked `N/A*` for Flecs and Bevy because neither provides an equivalent zero-schema raw planar binary world snapshot/restore API out of the box (Flecs's built-in serializer targets text/JSON; Bevy's `DynamicScene` requires reflection/RON serialization). Throughput reports decimal payload `MB/s` (`written_bytes / roundtrip_us`, covering full save + deserialize + exact Float64 verification of 50,000 entities).",
        "- **Full Machine-Readable Data**: See [`baseline_linux_" + arch_tag + ".json`](baseline_linux_" + arch_tag + ".json) for raw per-trial samples and exact metadata.",
        "",
    ])

    md_path = BENCH_DIR / "RESULTS.md"
    md_path.write_text("\n".join(lines), encoding="utf-8")
    print(f"[ok] Wrote {json_path.relative_to(REPO_ROOT)} and {md_path.relative_to(REPO_ROOT)}", flush=True)


def print_console_summary(
    engines: list[str],
    raw_trials: dict[str, list[dict[str, dict[str, Any]]]],
    chk_report: dict[str, dict[str, Any]],
    active_meta: list[dict[str, Any]] | None = None,
) -> None:
    print("\n=== BENCHMARK SUMMARY (median us) ===")
    hdr = f"{'Benchmark':40s}" + "".join(f"{e:>14s}" for e in engines) + "   Checksum"
    print(hdr)
    print("-" * len(hdr))
    for meta in (active_meta if active_meta is not None else BENCHMARK_META):
        bid = meta["id"]
        row = f"{bid:40s}"
        for eng in engines:
            if not meta["shared"] and eng != "malphas":
                row += f"{'N/A':>14s}"
                continue
            med = statistics.median(t[bid]["us"] for t in raw_trials[eng])
            row += f"{med:14.2f}"
        status = chk_report.get(bid, {}).get("status", "N/A")
        row += f"   {status}"
        print(row)


def main() -> int:
    parser = argparse.ArgumentParser(description="Run Malphas Planar ECS 24-benchmark suite.")
    mode_group = parser.add_mutually_exclusive_group()
    mode_group.add_argument("--quick", action="store_true", help="Fast smoke run (1 trial per engine)")
    mode_group.add_argument("--full", action="store_true", help="Full reproducible run (5 trials per engine, default)")
    parser.add_argument("--trials", type=int, default=None, help="Explicit number of trials per engine")
    parser.add_argument("--pin-cores", type=str, default=None, help="CPU list for taskset -c (default: auto-detect P-cores)")
    parser.add_argument("--engines", type=str, default="flecs,bevy,malphas", help="Comma-separated subset: flecs,bevy,malphas")
    parser.add_argument("--only", type=str, default=None, help="Run a single benchmark ID (implies --no-write)")
    parser.add_argument("--perf", action="store_true", help=f"Collect Linux perf stat hardware counters for {PERF_TARGET_BENCH}")
    parser.add_argument("--skip-build", action="store_true", help="Skip compilation and reuse binaries in bench/build/")
    parser.add_argument("--no-write", action="store_true", help="Do not overwrite baseline JSON or RESULTS.md")
    args = parser.parse_args()

    mode = "quick" if args.quick else "full"
    trials = args.trials if args.trials is not None else (1 if args.quick else 5)
    if trials < 1:
        raise ValueError("--trials must be >= 1")

    engines = [e.strip().lower() for e in args.engines.split(",") if e.strip()]
    valid = {"flecs", "bevy", "malphas"}
    if not engines or any(e not in valid for e in engines):
        raise ValueError(f"Invalid --engines '{args.engines}'; expected subset of {sorted(valid)}")

    active_meta = BENCHMARK_META
    if args.only:
        active_meta = [m for m in BENCHMARK_META if m["id"] == args.only]
        if not active_meta:
            raise ValueError(f"Unknown --only benchmark ID '{args.only}'")
        args.no_write = True

    pin_cores = args.pin_cores if args.pin_cores is not None else detect_p_cores()
    print(f"[cfg] mode={mode} trials={trials} engines={','.join(engines)} pin_cores={pin_cores} perf={args.perf}", flush=True)

    cmds: dict[str, list[str]] = {}
    if not args.skip_build:
        if "flecs" in engines:
            cmds["flecs"] = [str(build_flecs())]
        if "bevy" in engines:
            cmds["bevy"] = [str(build_bevy())]
        if "malphas" in engines:
            bin_p, so_p = build_malphas()
            cmds["malphas"] = [str(bin_p), str(so_p)]
    else:
        if "flecs" in engines:
            cmds["flecs"] = [str(BUILD_DIR / "bench_flecs")]
        if "bevy" in engines:
            cmds["bevy"] = [str(BUILD_DIR / "bevy_target" / "release" / "bevy_ecs_bench")]
        if "malphas" in engines:
            cmds["malphas"] = [str(BUILD_DIR / "bench_malphas"), str(BUILD_DIR / "libbench_malphas.so")]

    raw_trials: dict[str, list[dict[str, dict[str, Any]]]] = {e: [] for e in engines}
    for t_idx in range(trials):
        print(f"\n[run] Trial {t_idx + 1}/{trials} (pinned to cores {pin_cores})", flush=True)
        for eng in engines:
            print(f"  -> {eng}...", flush=True)
            raw_trials[eng].append(run_engine_once(cmds[eng], pin_cores, only=args.only))

    chk_report = validate_checksums(engines, raw_trials, active_meta=active_meta)
    print_console_summary(engines, raw_trials, chk_report, active_meta=active_meta)

    perf_telemetry: dict[str, Any] | None = None
    if args.perf:
        perf_telemetry = collect_perf_telemetry(engines, cmds, pin_cores)

    if not args.no_write:
        metadata = collect_machine_metadata(pin_cores)
        write_outputs(metadata, engines, trials, mode, pin_cores, raw_trials, chk_report, perf_telemetry=perf_telemetry)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
