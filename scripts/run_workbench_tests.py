#!/usr/bin/env python3
"""Parallel sharded & precompile-cached runner for the Workbench functional tests.

Reads the authoritative suite list directly from `tests/test_workbench.mojo` so every
new test added there is picked up automatically. Uses bounded parallel Mojo invocations
plus optional mtime-cached `.mojoc` package precompilation under `build/mojoc/` to cut
the ~6.5-7.5 min monolith `-O0` compile bottleneck down to ~1-1.5 min.
"""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import hashlib
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parent.parent
WORKBENCH_MONOLITH = ROOT / "tests" / "test_workbench.mojo"
CACHE_DIR = ROOT / "build" / "mojoc"
INCLUDE_DIRS = (
    ROOT / "packages",
    ROOT / "modules",
    ROOT / "runtime",
    ROOT / "tests",
    ROOT / "deps" / "stolas" / "src",
    ROOT / "deps" / "phoenix" / "src",
)

# Peak memory of the larger of two shards, the split that CI uses, at -O0 on Linux x86-64.
SHARD_MIB = 7000

# Standalone packages ordered by dependency layer for `mojo precompile` caching.
PRECOMPILE_PACKAGES: tuple[tuple[str, Path], ...] = (
    ("math", ROOT / "packages" / "math"),
    ("vfs", ROOT / "packages" / "vfs"),
    ("input", ROOT / "packages" / "input"),
    ("sirius", ROOT / "packages" / "sirius"),
    ("ecs", ROOT / "packages" / "ecs"),
    ("physics", ROOT / "packages" / "physics"),
    ("animation", ROOT / "packages" / "animation"),
    ("ui", ROOT / "deps" / "stolas" / "src" / "ui"),
    ("phx_audio", ROOT / "deps" / "phoenix" / "src" / "phx_audio"),
)

# Keep helper-sharing tests in the same shard to avoid duplicate compilation.
COUPLED_TESTS: tuple[tuple[str, str], ...] = (
    ("test_workbench_documents", "test_workbench_revisions"),
    ("test_workbench_play_recovery", "test_workbench_impacts"),
    ("test_workbench_inspect", "test_workbench_playtest"),
    ("test_workbench_inspector", "test_workbench_inspector_reach"),
)

_IMPORT_RE = re.compile(r"^from\s+(test_[a-zA-Z0-9_]+)\s+import\s+main\s+as\s+([a-zA-Z0-9_]+)\s*$")


def parse_workbench_suites(monolith_path: Path = WORKBENCH_MONOLITH) -> list[tuple[str, str]]:
    suites: list[tuple[str, str]] = []
    for line in monolith_path.read_text(encoding="utf-8").splitlines():
        m = _IMPORT_RE.match(line.strip())
        if m:
            suites.append((m.group(1), m.group(2)))
    if not suites:
        raise RuntimeError(f"No workbench test imports found in {monolith_path}")
    return suites


def _mojo_version_stamp() -> str:
    res = subprocess.run(["mojo", "--version"], capture_output=True, text=True, check=True)
    return res.stdout.strip()


def _dir_fingerprint(src_dir: Path, stamp: str, dep_fps: tuple[str, ...] = ()) -> str:
    h = hashlib.sha256()
    h.update(stamp.encode("utf-8"))
    for dep_fp in dep_fps:
        h.update(f"dep:{dep_fp}\n".encode("utf-8"))
    for p in sorted(src_dir.rglob("*.mojo")):
        st = p.stat()
        h.update(f"{p.relative_to(src_dir)}:{st.st_mtime_ns}:{st.st_size}\n".encode("utf-8"))
    return h.hexdigest()[:16]


def ensure_precompiled_packages(cache_dir: Path = CACHE_DIR, jobs: int = 4) -> Path:
    cache_dir.mkdir(parents=True, exist_ok=True)
    stamp = _mojo_version_stamp()
    meta_file = cache_dir / ".version"
    if not meta_file.exists() or meta_file.read_text(encoding="utf-8").strip() != stamp:
        for old in cache_dir.glob("*.mojoc"):
            old.unlink()
        for old in cache_dir.glob("*.hash"):
            old.unlink()
        meta_file.write_text(stamp + "\n", encoding="utf-8")

    # Remove stale .mojoc/.hash artifacts from retired or renamed packages.
    expected_names = {name for name, _ in PRECOMPILE_PACKAGES}
    for artifact in (*cache_dir.glob("*.mojoc"), *cache_dir.glob("*.hash")):
        if artifact.stem not in expected_names:
            artifact.unlink()

    # Layer 0 (zero internal deps) can precompile in parallel; Layer 1 (depends on math) follows.
    layers = (
        PRECOMPILE_PACKAGES[:3] + PRECOMPILE_PACKAGES[7:],  # math, vfs, input, ui, phx_audio
        PRECOMPILE_PACKAGES[3:7],                           # sirius, ecs, physics, animation
    )
    dep_map: dict[str, tuple[str, ...]] = {
        "sirius": ("math",),
        "ecs": ("math",),
        "physics": ("math",),
        "animation": ("math",),
    }
    fingerprints: dict[str, str] = {}
    built = 0
    t0 = time.monotonic()

    def _compile_one(name: str, src_dir: Path, dep_fps: tuple[str, ...]) -> tuple[str, str, bool]:
        out_pkg = cache_dir / f"{name}.mojoc"
        hash_file = cache_dir / f"{name}.hash"
        fp = _dir_fingerprint(src_dir, stamp, dep_fps)
        if out_pkg.exists() and hash_file.exists() and hash_file.read_text(encoding="utf-8").strip() == fp:
            return name, fp, False
        cmd = [
            "mojo", "precompile",
            "-I", str(cache_dir),
            "-I", str(ROOT / "packages"),
            "-I", str(ROOT / "deps" / "stolas" / "src"),
            "-I", str(ROOT / "deps" / "phoenix" / "src"),
            str(src_dir),
            "-o", str(out_pkg),
        ]
        res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
        if res.returncode != 0:
            raise RuntimeError(f"mojo precompile failed for {name}:\n{res.stdout}\n{res.stderr}")
        hash_file.write_text(fp + "\n", encoding="utf-8")
        return name, fp, True

    for layer in layers:
        with ThreadPoolExecutor(max_workers=max(1, min(jobs, len(layer)))) as pool:
            futs = [
                pool.submit(_compile_one, name, src_dir, tuple(fingerprints[d] for d in dep_map.get(name, ())))
                for name, src_dir in layer
            ]
            for fut in as_completed(futs):
                pkg_name, pkg_fp, did_build = fut.result()
                fingerprints[pkg_name] = pkg_fp
                if did_build:
                    built += 1

    if built > 0:
        print(f"Precompiled {built} package(s) into {cache_dir.relative_to(ROOT)} ({time.monotonic() - t0:.1f}s)")
    return cache_dir


def partition_suites(suites: list[tuple[str, str]], num_shards: int) -> list[list[tuple[str, str]]]:
    k = max(1, min(num_shards, len(suites)))
    suite_map = dict(suites)
    line_weight = {
        mod: sum(1 for _ in (ROOT / "tests" / f"{mod}.mojo").open(encoding="utf-8"))
        for mod, _ in suites
    }

    # Build atomic groups (coupled pairs stay together) and greedy-balance by line count.
    used: set[str] = set()
    groups: list[list[tuple[str, str]]] = []
    for a, b in COUPLED_TESTS:
        if a in suite_map and b in suite_map:
            groups.append([(a, suite_map[a]), (b, suite_map[b])])
            used.add(a)
            used.add(b)
    for mod, fn in suites:
        if mod not in used:
            groups.append([(mod, fn)])
            used.add(mod)

    groups.sort(key=lambda g: sum(line_weight[m] for m, _ in g), reverse=True)
    buckets: list[list[tuple[str, str]]] = [[] for _ in range(k)]
    loads = [0] * k
    for grp in groups:
        idx = min(range(k), key=lambda i: loads[i])
        buckets[idx].extend(grp)
        loads[idx] += sum(line_weight[m] for m, _ in grp)
    return [b for b in buckets if b]


def shards_in_memory(count: int, meminfo: Path = Path("/proc/meminfo"), mib: int = SHARD_MIB) -> int:
    """How many of `count` runs of `mib` fit in free memory, at least one. All of them where the system has no meminfo."""
    if not meminfo.is_file():
        return count
    free_mib = int(re.search(r"MemAvailable:\s+(\d+)", meminfo.read_text())[1]) // 1024
    return max(1, min(count, free_mib // mib))


def _run_shard(
    shard_idx: int,
    total_shards: int,
    shard_suites: list[tuple[str, str]],
    opt_level: str,
    cache_dir: Path | None,
    tmp_dir: Path,
) -> tuple[int, float, int, str]:
    runner = tmp_dir / f"wb_shard_{shard_idx}.mojo"
    lines = [f"from {mod} import main as {fn}" for mod, fn in shard_suites]
    lines.append("")
    lines.append("def main() raises:")
    for mod, fn in shard_suites:
        lines.append(f'    print("START {mod}", flush=True)')
        lines.append(f"    {fn}()")
    runner.write_text("\n".join(lines) + "\n", encoding="utf-8")

    cmd = ["mojo", "run", f"-{opt_level}"]
    if cache_dir is not None:
        cmd.extend(["-I", str(cache_dir)])
    for inc in INCLUDE_DIRS:
        cmd.extend(["-I", str(inc)])
    cmd.append(str(runner))

    t0 = time.monotonic()
    res = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True)
    dt = time.monotonic() - t0
    out = (res.stdout + res.stderr).strip()
    return shard_idx, dt, res.returncode, out


def main() -> int:
    cpu = os.cpu_count() or 4
    default_shards = max(1, min(4, cpu // 2 if cpu >= 4 else 1))
    parser = argparse.ArgumentParser(description="Sharded parallel runner for Malphas Workbench tests.")
    parser.add_argument("--shards", type=int, default=default_shards, help="Number of balanced parallel shards (default: 4)")
    parser.add_argument("--jobs", type=int, default=0, help="Max concurrent shard processes (default: as many as fit in free memory)")
    parser.add_argument("--opt", default="O0", choices=("O0", "O1", "O2", "O3"), help="Mojo optimization level (default: O0)")
    parser.add_argument("--precompile", dest="precompile", action="store_true", default=True, help="Use cached .mojoc package precompilation (default)")
    parser.add_argument("--no-precompile", dest="precompile", action="store_false", help="Disable .mojoc package precompilation")
    parser.add_argument("--only", type=str, default="", help="Run only suites whose module name contains this substring")
    parser.add_argument("--monolith", action="store_true", help="Run tests/test_workbench.mojo as a single monolithic process")
    args = parser.parse_args()

    t_all = time.monotonic()
    if args.monolith:
        cmd = ["mojo", "run", f"-{args.opt}"]
        for inc in INCLUDE_DIRS:
            cmd.extend(["-I", str(inc)])
        cmd.append(str(WORKBENCH_MONOLITH))
        return subprocess.run(cmd, cwd=ROOT).returncode

    suites = parse_workbench_suites()
    if args.only:
        suites = [(m, f) for m, f in suites if args.only in m]
        if not suites:
            print(f"error: no workbench suite matches --only={args.only!r}", file=sys.stderr)
            return 2

    shards = partition_suites(suites, args.shards)
    jobs = args.jobs if args.jobs > 0 else shards_in_memory(len(shards))
    if jobs < len(shards):
        print(f"Running {jobs} of {len(shards)} shards at a time", flush=True)
    cache_dir: Path | None = None
    if args.precompile and shutil.which("mojo"):
        cache_dir = ensure_precompiled_packages(jobs=jobs)

    failed = 0
    with tempfile.TemporaryDirectory(prefix="malphas_wb_shards_") as td:
        tmp_dir = Path(td)
        with ThreadPoolExecutor(max_workers=max(1, min(jobs, len(shards)))) as pool:
            futs = [
                pool.submit(_run_shard, i + 1, len(shards), sh, args.opt, cache_dir, tmp_dir)
                for i, sh in enumerate(shards)
            ]
            for fut in as_completed(futs):
                idx, dt, rc, out = fut.result()
                names = ", ".join(m.removeprefix("test_workbench_") for m, _ in shards[idx - 1])
                status = "PASS" if rc == 0 else f"FAIL(rc={rc})"
                print(f"  [shard {idx}/{len(shards)}] {status} ({dt:.1f}s): {names}", flush=True)
                if rc != 0:
                    failed += 1
                    started = re.findall(r"^START (\S+)$", out, re.M)
                    print(f"  last suite started: {started[-1] if started else 'none, the shard did not run'}", flush=True)
                    if out:
                        print(out, file=sys.stderr, flush=True)

    total_dt = time.monotonic() - t_all
    if failed:
        print(f"FAIL WORKBENCH | {failed}/{len(shards)} shard(s) failed ({total_dt:.1f}s)", file=sys.stderr)
        return 1
    print(f"Workbench functional checks passed ({len(suites)} suites across {len(shards)} shards in {total_dt:.1f}s)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
