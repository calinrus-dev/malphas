#!/usr/bin/env python3
"""Reproducible 24-benchmark ECS suite runner: Malphas Planar ECS vs Flecs v4.2.0 vs Bevy ECS 0.20.1."""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import math
import os
import platform
import shutil
import statistics
import subprocess
import sys
import tomllib
import urllib.request
from pathlib import Path
from typing import Any

if __package__:
    from . import ecs_protocol as protocol
else:
    import ecs_protocol as protocol

BENCH_DIR = Path(__file__).resolve().parent
REPO_ROOT = BENCH_DIR.parent
CACHE_DIR = BENCH_DIR / ".cache"
FLECS_CACHE = CACHE_DIR / "flecs"
BUILD_DIR = BENCH_DIR / "build"

FLECS_VERSION = "4.2.0"
FLECS_URLS = {
    "flecs.h": f"https://raw.githubusercontent.com/SanderMertens/flecs/v{FLECS_VERSION}/distr/flecs.h",
    "flecs.c": f"https://raw.githubusercontent.com/SanderMertens/flecs/v{FLECS_VERSION}/distr/flecs.c",
}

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
    {"id": "05_heavy_math_10k", "category": "Compute SIMD", "shared": True, "desc": "10k integrate + Cody-Waite sincos rotation"},
    {"id": "06_sparse_changed_2rdrs", "category": "Change Detect", "shared": True, "desc": "10k world, 1% clustered dirty, 2 non-destructive readers"},
    {"id": "07_hierarchy_4lvl_10k", "category": "Hierarchy", "shared": True, "desc": "10k 4-level scene graph transform propagation"},
    {"id": "08_add_remove_10k", "category": "Transitions", "shared": True, "desc": "10k archetype add+remove Vel roundtrip"},
    {"id": "09_random_lookup_10k", "category": "Random Access", "shared": True, "desc": "10k checked random entity Pos lookups (xorshift32)"},
    {"id": "10_parallel_iter_64k", "category": "Parallel 64K", "shared": True, "desc": "65,536 dense Pos += Vel * dt using six threads"},
    {"id": "11_dynamic_blobs_10k", "category": "Dynamic Blobs", "shared": True, "desc": "10k heterogeneous variable-size components (4/12/32/64B)"},
    {"id": "12_sparse_dontfrag_10k", "category": "SparseSet", "shared": True, "desc": "10k non-fragmenting sparse add + get + remove"},
    {"id": "13_mn_relations_10k", "category": "M:N Relations", "shared": True, "desc": "20k M:N Likes edges + wildcard query + 500 target deletes"},
    {"id": "14_deep_12lvl_dfs_10k", "category": "Deep Hierarchy", "shared": True, "desc": "10k hierarchy propagation after 100 setup reparents"},
    {"id": "15_scale_iter_100k", "category": "Scale 100K", "shared": True, "desc": "100k dense Pos += Vel * dt (L2/L3 cache regime)"},
    {"id": "16_scale_parallel_250k", "category": "Parallel 250K", "shared": True, "desc": "250k parallel Pos += Vel * dt using six threads (L3/DRAM)"},
    {"id": "17_sparse_changed_uniform_1pct", "category": "Change Detect", "shared": True, "desc": "10k world, 1% uniformly scattered (i%100==0), 2 readers"},
    {"id": "18_churn_spawn_despawn_50k", "category": "Entity Churn", "shared": True, "desc": "50k spawn + 25k interleaved despawn + 25k respawn + iter"},
    {"id": "19_mixed_frame_sim_50k", "category": "Mixed Frame", "shared": True, "desc": "50k frame: 30k move + 10k hierarchy + 1% dirty + 2k cmds"},
    {"id": "20_snapshot_roundtrip_50k", "category": "Snapshot", "shared": False, "subsystem": True, "desc": "50k binary world snapshot save + restore + checksum (Malphas)"},
    {"id": "21_complex_entity_24comp_hot_cold_50k", "category": "Hot/Cold 24C", "shared": True, "desc": "50k complex 24-comp (~416B/ent): 100% hot + 10% med + 0.5% cold"},
    {"id": "22_dirty_tile_broadphase_spatial_50k", "category": "Spatial 50K", "shared": True, "desc": "50k incremental Fat-AABB broadphase (5% moving) + 2,000 4x4x4 overlap queries"},
    {"id": "23_skeletal_hierarchy_skinning_2k_rigs", "category": "Skeletal 128K", "shared": True, "subsystem": True, "desc": "2,000 rigs x 64 bones (128k joints): Malphas AnimRigPool SIMD vs Flecs/Bevy ECS scalar"},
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


FLECS_SHA256 = {
    "flecs.h": "5cb63ed919653774b50371128c6908560f90a7fdfb7ca3f7e0fe1e0e30f6a76f",
    "flecs.c": "56aad77cf5f9c958425a1fc0a5e53ef03f32f9e93f81fcb7c41bc409c2615a60",
}


def ensure_flecs_sources() -> None:
    FLECS_CACHE.mkdir(parents=True, exist_ok=True)
    bootstrap = os.environ.get("FLECS_CACHE_DIR")
    for name, url in FLECS_URLS.items():
        dest = FLECS_CACHE / name
        source = dest
        if not dest.is_file() and bootstrap and (Path(bootstrap) / name).is_file():
            source = Path(bootstrap) / name
        if source.is_file():
            data = source.read_bytes()
        else:
            print(f"[fetch] {url}", flush=True)
            with urllib.request.urlopen(url, timeout=60) as resp:
                data = resp.read()
        if hashlib.sha256(data).hexdigest() != FLECS_SHA256[name]:
            raise RuntimeError(f"Flecs v{FLECS_VERSION} digest mismatch for {source}. Check the cache.")
        if not dest.is_file():
            dest.write_bytes(data)


def build_flecs() -> Path:
    ensure_flecs_sources()
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    flecs_c = FLECS_CACHE / "flecs.c"
    flecs_o = FLECS_CACHE / "flecs.o"
    bench_c = BENCH_DIR / "flecs" / "bench_flecs.c"
    out_bin = BUILD_DIR / "bench_flecs"
    cflags = ["-O3", "-march=native", "-fno-math-errno", "-DNDEBUG", "-DFLECS_NDEBUG", "-flto=auto", "-std=gnu11"]
    run_cmd(["gcc", *cflags, "-c", str(flecs_c), "-o", str(flecs_o)])
    run_cmd([
        "gcc", *cflags, "-fuse-ld=bfd",
        "-I", str(FLECS_CACHE),
        str(bench_c), str(flecs_o),
        "-lm", "-lpthread",
        "-o", str(out_bin),
    ])
    return out_bin


def build_bevy() -> Path:
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    env = env_with_pixi()
    env.pop("CARGO_ENCODED_RUSTFLAGS", None)
    env["RUSTFLAGS"] = "-C target-cpu=native"
    target_dir = BUILD_DIR / "bevy_target"
    run_cmd(
        [
            "cargo", "build", "--release", "--locked",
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
    mojo_incs = ["-I", str(REPO_ROOT / "packages"), "-I", str(REPO_ROOT / "modules"), "-I", str(REPO_ROOT / "runtime")]
    if mojo:
        mojo_cmd = [mojo, "build", *mojo_incs, "--emit", "shared-lib", str(mojo_src), "-o", str(out_so)]
    elif pixi:
        mojo_cmd = [pixi, "run", "mojo", "build", *mojo_incs, "--emit", "shared-lib", str(mojo_src), "-o", str(out_so)]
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
        if pin_cores:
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
    if pin_cores:
        full_cmd = ["taskset", "-c", pin_cores, *full_cmd]
    proc = subprocess.run(full_cmd, check=True, capture_output=True, text=True)
    return protocol.parse_results(proc.stdout)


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


def capture_cmd_line(cmd: list[str], *, env: dict[str, str] | None = None) -> str:
    try:
        res = subprocess.run(cmd, check=True, capture_output=True, text=True, env=env)
        for line in res.stdout.splitlines():
            if line.strip():
                return line.strip()
    except Exception:
        pass
    return "unknown"


def artifact_hashes(cmds: dict[str, list[str]]) -> dict[str, str]:
    paths = [Path(p) for cmd in cmds.values() for p in cmd]
    paths.append(BENCH_DIR / "bevy" / "Cargo.lock")
    hashes = {}
    for path in paths:
        with path.open("rb") as stream:
            hashes[str(path.relative_to(REPO_ROOT))] = hashlib.file_digest(stream, "sha256").hexdigest()
    return hashes


def collect_machine_metadata(pin_cores: str | None, cmds: dict[str, list[str]]) -> dict[str, Any]:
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
    git = ["git", "-C", str(REPO_ROOT)]
    git_sha = subprocess.check_output([*git, "rev-parse", "HEAD"], text=True).strip()
    dirty = bool(subprocess.check_output([*git, "status", "--porcelain"], text=True))
    with (BENCH_DIR / "bevy" / "Cargo.lock").open("rb") as lock:
        bevy_version = next(pkg["version"] for pkg in tomllib.load(lock)["package"] if pkg["name"] == "bevy_ecs")

    return {
        "generated_at_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "git_commit": git_sha,
        "git_dirty": dirty,
        "sha256": artifact_hashes(cmds),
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
            "bevy_ecs": bevy_version,
        },
    }


def fmt_ratio(other_us: float | None, malphas_us: float | None) -> str:
    if other_us is None or malphas_us is None or malphas_us <= 0.0:
        return "—"
    r = other_us / malphas_us
    if r > 1.0:
        return f"**{r:.2f}x**"
    return f"{r:.2f}x"


def write_outputs(
    metadata: dict[str, Any],
    engines: list[str],
    trials: int,
    mode: str,
    pin_cores: str | None,
    raw_trials: dict[str, list[dict[str, dict[str, Any]]]],
    chk_report: dict[str, dict[str, Any]],
    orders: list[list[str]],
    seed: int,
    skip_build: bool,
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
            "subsystem": bool(meta.get("subsystem", False)),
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
                "median_us": round(statistics.median(svals), 5),
                "min_us": round(svals[0], 4),
                "p95_us": round(percentile(svals, 95.0), 4),
                "trials_us": vals,
                "trial_checksums": [t[bid]["checksum"] for t in raw_trials[eng]],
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
        entry["paired_wins"] = {}
        for competitor, other in (("flecs", f_res), ("bevy", b_res)):
            if m_res and other:
                pairs = zip(m_res["trials_us"], other["trials_us"], strict=True)
                entry["paired_wins"][competitor] = sum(m < rival for m, rival in pairs)
        benchmarks_out.append(entry)

    payload = {
        "schema_version": 2,
        **metadata,
        "config": {
            "mode": mode,
            "trials": trials,
            "engines": engines,
            "seed": seed,
            "round_orders": orders,
            "skip_build": skip_build,
            "pin_cores": pin_cores,
            "checksum_rel_tol": protocol.CHECKSUM_REL_TOL,
            "checksum_abs_tol": protocol.CHECKSUM_ABS_TOL,
            "flecs_source_sha256": FLECS_SHA256,
            "compiler_flags": {
                "flecs": "-O3 -march=native -fno-math-errno -DNDEBUG -DFLECS_NDEBUG -flto=auto -std=gnu11 -fuse-ld=bfd",
                "bevy": "cargo --release (lto=thin, codegen-units=1) RUSTFLAGS='-C target-cpu=native'",
                "malphas": "mojo build -I packages -I modules -I runtime --emit shared-lib (+ gcc -O3 -march=native driver)",
            },
        },
        "checksum_verification": "PASS",
        "perf_telemetry": perf_telemetry,
        "benchmarks": benchmarks_out,
    }

    arch_tag = platform.machine()
    json_path = BENCH_DIR / f"baseline_{platform.system().lower()}_{arch_tag}.json"

    # Generate RESULTS.md
    hw = metadata["hardware"]
    tc = metadata["toolchains"]
    affinity = f"verified CPU list `{pin_cores}`" if pin_cores else "no verified CPU pinning"
    table = [
        f"| # | Benchmark | Malphas (µs) | Flecs {tc['flecs']} (µs) | Bevy ECS {tc['bevy_ecs']} (µs) | "
        "vs Flecs | vs Bevy | Wins vs Flecs | Wins vs Bevy | Checksum |",
        "|---:|---|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]
    lines = [
        "# Malphas Planar ECS Benchmark Results",
        "",
        f"Generated `{metadata['generated_at_utc']}` at `{metadata['git_commit']}` "
        f"({'dirty' if metadata['git_dirty'] else 'clean'} working tree).",
        f"Each engine ran {trials} rounds with seed `{seed}` and {affinity}. "
        f"Build mode was {'reuse binaries' if skip_build else 'build from source'}.",
        "",
        "## Test Environment",
        "",
        f"- {hw['cpu_model']} ({hw['logical_cpus']} logical CPUs), {hw['memory_gib']} GiB RAM, "
        f"{hw['os']} ({hw['arch']})",
        f"- Malphas Planar ECS with `{tc['mojo']}`",
        f"- Flecs {tc['flecs']} with `{tc['gcc']}`",
        f"- Bevy ECS {tc['bevy_ecs']} with `{tc['rustc']}`",
        "",
        "## Shared ECS Benchmarks",
        "",
        "Lower median latency wins. Ratios divide each competitor's median by the Malphas median. "
        "Wins count rounds where Malphas was strictly faster than that competitor. Ties count for neither engine.",
        "",
        *table,
    ]

    wins_flecs = 0
    wins_bevy = 0
    shared_ecs_count = 0
    subsystem_rows: list[str] = []
    for idx, b in enumerate(benchmarks_out, start=1):
        m = b["results"].get("malphas")
        f = b["results"].get("flecs")
        bv = b["results"].get("bevy")
        m_str = f"{m['median_us']:.5f}" if m else "N/A"
        f_str = f"{f['median_us']:.5f}" if f else "N/A*"
        bv_str = f"{bv['median_us']:.5f}" if bv else "N/A*"
        is_sub = bool(b.get("subsystem", False))
        if m and f and bv and not is_sub:
            shared_ecs_count += 1
            if m["median_us"] < f["median_us"]:
                wins_flecs += 1
            if m["median_us"] < bv["median_us"]:
                wins_bevy += 1
        if b["id"] == "20_snapshot_roundtrip_50k" and m and m["extra"]:
            m_str = f"{m['median_us']:.5f} ({m['extra']['mb_s']:.1f} MB/s)"
        elif b["id"] == "24_ecs_to_gpu_scene_mirror_100k":
            if m and m["extra"] and "kib_frame" in m["extra"]:
                m_str = f"{m['median_us']:.5f} ({m['extra']['kib_frame']:.2f} KiB/f)"
            if f and f["extra"] and "kib_frame" in f["extra"]:
                f_str = f"{f['median_us']:.5f} ({f['extra']['kib_frame']:.2f} KiB/f)"
            if bv and bv["extra"] and "kib_frame" in bv["extra"]:
                bv_str = f"{bv['median_us']:.5f} ({bv['extra']['kib_frame']:.2f} KiB/f)"
        chk_val = (m or f or bv)["checksum"]
        chk_cell = f"`{chk_val:.1f}` ({b['checksum_status']})"
        paired = b["paired_wins"]
        f_wins = f"{paired['flecs']}/{trials}" if "flecs" in paired else "—"
        b_wins = f"{paired['bevy']}/{trials}" if "bevy" in paired else "—"
        row_md = (
            f"| {idx:02d} | `{b['id']}` | {m_str} | {f_str} | {bv_str} | "
            f"{fmt_ratio(f['median_us'] if f else None, m['median_us'] if m else None)} | "
            f"{fmt_ratio(bv['median_us'] if bv else None, m['median_us'] if m else None)} | "
            f"{f_wins} | {b_wins} | {chk_cell} |"
        )
        if is_sub:
            subsystem_rows.append(row_md)
        else:
            lines.append(row_md)

    lines.extend([
        "",
        f"Malphas recorded a lower median on **{wins_flecs}/{shared_ecs_count}** cases against Flecs "
        f"and **{wins_bevy}/{shared_ecs_count}** against Bevy ECS.",
        "",
        "## Engine Subsystems Excluded from the ECS Count",
        "",
        "Case 20 uses a native Malphas snapshot. Case 23 compares the Malphas SIMD animation pool "
        "with scalar ECS loops in the other engines.",
        "",
        *table,
        *subsystem_rows,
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
            return f"{res['min_us']:.4f} / {res['median_us']:.5f} / {res['p95_us']:.4f}"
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
    lines.extend([
        "",
        "## Measurement Scope",
        "",
        "- These timings describe the tested CPU, builds and workloads. Paired wins are descriptive counts.",
        "- Cases 01, 02 and 18 include different allocation and registration paths. "
        "Case 02 includes allocating a Bevy ID vector. Malphas reuses a buffer and Flecs returns a pointer.",
        "- Cases 06 and 17 time two readers after the writes. Detection operates on "
        "Bevy entities, eight-row Malphas tiles or Flecs tables.",
        "- Case 13 checks 20,000 directed edges in an untimed replay and 15,000 after deletion. "
        "The checksum counts sources with at least one target before and after deletion.",
        "- Case 14 measures propagation after the setup reparents.",
        "- Case 22 includes grid queries. The overlap count, ID sum and sum of per-query XORs "
        "must each agree exactly.",
        "- Case 24 times CPU staging of aligned batches. It checks 2,100 packets and 168,000 bytes "
        "per frame and a sample of the last two buffers. GPU transfers are outside the measurement.",
        f"- [Raw timings, round orders, checksums and SHA-256 digests]({json_path.name})",
        "",
    ])

    json_path.write_text(json.dumps(payload, indent=2, allow_nan=False) + "\n", encoding="utf-8")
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
    mode_group.add_argument("--full", action="store_true", help="Full run (18 trials per engine, default)")
    parser.add_argument("--seed", type=int, default=0, help="Random seed for shuffling engine order (default: 0)")
    parser.add_argument("--trials", type=int, default=None, help="Explicit number of trials per engine")
    parser.add_argument("--pin-cores", type=str, default=None, help="CPU list for taskset -c (default: auto-detect allowed CPUs)")
    parser.add_argument("--engines", type=str, default="flecs,bevy,malphas", help="Comma-separated subset: flecs,bevy,malphas")
    parser.add_argument("--only", type=str, default=None, help="Run a single benchmark ID (implies --no-write)")
    parser.add_argument("--perf", action="store_true", help=f"Collect Linux perf stat hardware counters for {PERF_TARGET_BENCH}")
    parser.add_argument("--skip-build", action="store_true", help="Skip compilation and reuse binaries in bench/build/")
    parser.add_argument("--no-write", action="store_true", help="Do not overwrite baseline JSON or RESULTS.md")
    args = parser.parse_args()

    mode = "quick" if args.quick else "full"
    trials = args.trials if args.trials is not None else (1 if args.quick else protocol.FULL_TRIALS)
    engines = [e.strip().lower() for e in args.engines.split(",")]
    orders = protocol.round_orders(engines, trials, args.seed)
    active_meta = [m for m in BENCHMARK_META if not args.only or m["id"] == args.only]
    if not active_meta or not any(m["shared"] or "malphas" in engines for m in active_meta):
        parser.error(f"No selected engine supports benchmark {args.only!r}")

    complete = (not args.quick and not args.only and set(engines) == set(protocol.ENGINES)
                and trials >= protocol.FULL_TRIALS and trials % math.factorial(len(engines)) == 0)
    if not complete and not args.no_write:
        print("[cfg] Partial run, preserving baseline files.", flush=True)
        args.no_write = True

    pin_cores = protocol.verified_affinity(args.pin_cores)
    print(f"[cfg] mode={mode} trials={trials} seed={args.seed} engines={engines} "
          f"pin_cores={pin_cores or 'unverified'} perf={args.perf}", flush=True)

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

    metadata = None if args.no_write else collect_machine_metadata(pin_cores, cmds)
    raw_trials: dict[str, list[dict[str, dict[str, Any]]]] = {e: [] for e in engines}
    for t_idx, order in enumerate(orders, 1):
        print(f"\n[run] Trial {t_idx}/{trials} order={','.join(order)}", flush=True)
        for eng in order:
            expected = {m["id"] for m in active_meta if m["shared"] or eng == "malphas"}
            if not expected:
                continue
            result = run_engine_once(cmds[eng], pin_cores, only=args.only)
            if set(result) != expected:
                raise ValueError(f"{eng} round {t_idx}: missing {expected - result.keys()}, "
                                 f"unexpected {result.keys() - expected}")
            raw_trials[eng].append(result)

    chk_report = protocol.validate_checksums(engines, raw_trials, active_meta)
    print_console_summary(engines, raw_trials, chk_report, active_meta=active_meta)

    perf_telemetry: dict[str, Any] | None = None
    if args.perf:
        perf_telemetry = collect_perf_telemetry(engines, cmds, pin_cores)

    if metadata is not None:
        if metadata["sha256"] != artifact_hashes(cmds):
            raise RuntimeError("A benchmark binary or Cargo.lock changed during the run")
        write_outputs(metadata, engines, trials, mode, pin_cores, raw_trials, chk_report,
                      orders, args.seed, args.skip_build, perf_telemetry=perf_telemetry)

    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (ValueError, RuntimeError) as exc:
        sys.exit(f"[error] {exc}")
