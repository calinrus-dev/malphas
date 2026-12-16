"""Scheduling, CPU affinity and output checks for the ECS comparison suite."""

from __future__ import annotations

import itertools
import math
import os
import random
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

ENGINES = ("flecs", "bevy", "malphas")
FULL_TRIALS = 18
CHECKSUM_REL_TOL = 1e-5
CHECKSUM_ABS_TOL = 1e-2
RELATIONS = "13_mn_relations_10k"
SPATIAL = "22_dirty_tile_broadphase_spatial_50k"
MIRROR = "24_ecs_to_gpu_scene_mirror_100k"
SPATIAL_COUNTS = (81152, 2020520488, 1235953792)


def round_orders(engines: list[str], trials: int, seed: int) -> list[list[str]]:
    """Shuffle complete permutation blocks, truncating only the last block."""
    if not engines or len(set(engines)) != len(engines) or not set(engines) <= set(ENGINES):
        raise ValueError(f"Expected a nonempty selection of distinct engines from {ENGINES}")
    if trials < 1:
        raise ValueError("--trials must be >= 1")
    rng = random.Random(seed)
    block = list(itertools.permutations(engines))
    orders = []
    while len(orders) < trials:
        rng.shuffle(block)
        orders.extend(list(order) for order in block[:trials - len(orders)])
    return orders


def detect_cores(allowed: set[int]) -> str:
    """Prefer one allowed thread per core near the highest advertised frequency."""
    entries = []
    for cpu in sorted(allowed):
        root = Path(f"/sys/devices/system/cpu/cpu{cpu}")
        try:
            freq = int((root / "cpufreq/cpuinfo_max_freq").read_text())
            siblings = (root / "topology/thread_siblings_list").read_text().strip()
        except (OSError, ValueError):
            continue
        entries.append((cpu, freq, siblings))
    selected = {}
    if entries:
        threshold = max(freq for _, freq, _ in entries) * 0.9
        for cpu, freq, siblings in entries:
            if freq >= threshold:
                selected.setdefault(siblings, cpu)
    return ",".join(map(str, selected.values() or sorted(allowed)))


def verified_affinity(requested: str | None) -> str | None:
    """Check that taskset applies the entire requested mask to a child process."""
    if not hasattr(os, "sched_getaffinity") or not shutil.which("taskset"):
        if requested is not None:
            raise RuntimeError("--pin-cores requires taskset and sched_getaffinity")
        return None
    allowed = os.sched_getaffinity(0)
    mask = requested if requested is not None else detect_cores(allowed)
    wanted = set()
    for part in mask.split(","):
        match = re.fullmatch(r"(\d+)(?:-(\d+)(?::([1-9]\d*))?)?", part)
        if not match:
            raise ValueError(f"Invalid CPU list: {mask!r}")
        lo, hi, step = match.groups()
        start, stop = int(lo), int(hi or lo)
        if start > stop or stop > max(allowed):
            raise ValueError(f"Unavailable CPU range: {part}")
        wanted.update(range(start, stop + 1, int(step or 1)))
    if not wanted <= allowed:
        raise ValueError(f"CPUs outside current affinity: {sorted(wanted - allowed)}")
    probe = subprocess.run(
        ["taskset", "-c", mask, sys.executable, "-c", "import os; print(*sorted(os.sched_getaffinity(0)))"],
        check=True, capture_output=True, text=True,
    )
    effective = set(map(int, probe.stdout.split()))
    if effective != wanted:
        raise RuntimeError(f"CPU affinity mismatch, requested {mask}, got {sorted(effective)}")
    return ",".join(map(str, sorted(effective)))


def parse_results(stdout: str) -> dict[str, dict[str, Any]]:
    results = {}
    for line in stdout.splitlines():
        parts = line.split()
        if not parts or parts[0] != "BENCH":
            continue
        if len(parts) < 4:
            raise ValueError(f"Malformed BENCH line: {line}")
        bid = parts[1]
        if bid in results:
            raise ValueError(f"Duplicate BENCH record: {bid}")
        us, checksum = map(float, parts[2:4])
        if not math.isfinite(us) or us <= 0 or not math.isfinite(checksum):
            raise ValueError(f"Invalid time or checksum: {line}")
        extra = {}
        for token in parts[4:]:
            key, _, value = token.partition("=")
            if not key or not value or key in extra:
                raise ValueError(f"Invalid or duplicate extra field: {token}")
            number = int(value) if value.isascii() and value.isdecimal() else float(value)
            if isinstance(number, float) and not math.isfinite(number):
                raise ValueError(f"Nonfinite extra field: {token}")
            extra[key] = number
        results[bid] = {"us": us, "checksum": checksum, "extra": extra}
    return results


def check_counts(bid: str, record: dict[str, Any]) -> None:
    checksum = record["checksum"]
    if bid == RELATIONS and checksum != 19290:
        raise ValueError(f"{bid}: expected 19290 sources across both graphs, got {checksum}")
    if bid not in (SPATIAL, MIRROR):
        return
    keys = ("overlaps", "id_sum", "xor_sum") if bid == SPATIAL else ("packets", "bytes")
    counts = tuple(record["extra"].get(k) for k in keys)
    if any(type(v) is not int or v < 0 for v in counts):
        raise ValueError(f"{bid}: expected unsigned integers for {keys}, got {counts}")
    if bid == SPATIAL and (counts != SPATIAL_COUNTS or sum(counts) != checksum):
        raise ValueError(f"{bid}: inconsistent spatial counts {counts} and checksum {checksum}")
    if bid == MIRROR and counts != (2100, 168000):
        raise ValueError(f"{bid}: expected 2100 packets and 168000 bytes, got {counts}")


def validate_checksums(
    engines: list[str], raw_trials: dict[str, list[dict[str, dict[str, Any]]]],
    active_meta: list[dict[str, Any]],
) -> dict[str, dict[str, Any]]:
    report = {}
    for meta in active_meta:
        bid = meta["id"]
        minimum, maximum = math.inf, -math.inf
        checksums = {}
        for eng in engines:
            if not meta["shared"] and eng != "malphas":
                continue
            if not raw_trials[eng]:
                raise ValueError(f"No rounds for {eng}")
            for index, result in enumerate(raw_trials[eng], 1):
                label = f"{bid} ({eng} round {index})"
                if bid not in result:
                    raise ValueError(f"Missing result for {label}")
                rec = result[bid]
                chk = rec["checksum"]
                check_counts(bid, rec)
                minimum, maximum = min(minimum, chk), max(maximum, chk)
                if not math.isclose(minimum, maximum, rel_tol=CHECKSUM_REL_TOL, abs_tol=CHECKSUM_ABS_TOL):
                    raise ValueError(f"{label}: checksum mismatch {minimum} vs {maximum}")
                checksums.setdefault(eng, chk)
        if checksums:
            max_rel = (maximum - minimum) / max(abs(minimum), abs(maximum), 1.0)
            report[bid] = {"status": "PASS", "checksums": checksums, "max_rel_diff": max_rel}
    return report
