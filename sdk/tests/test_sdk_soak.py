#!/usr/bin/env python3
"""Repeats world lifetimes of the SDK libraries through ctypes and watches resident memory."""

from __future__ import annotations

import ctypes as C
import platform
import re
import sys
from pathlib import Path

import test_sdk as sdk
from test_sdk import F32, INVALID, U32, U64, floats

RSS_LIMIT_KIB = 1024
# ctypes classes whose name is not the C name without its prefix.
C_NAMES = {"Sweep": "MphysCapsuleSweep", "Move": "MphysCharMoveDesc", "MoveResult": "MphysCharMoveResult",
           "Columns": "MphysBodyColumns"}


def check_struct_sizes() -> int:
    """Every struct size the headers assert must match its ctypes mirror."""
    headers = "".join(path.read_text(encoding="utf-8") for path in sdk.INCLUDE.glob("*.h"))
    declared = {name: int(size) for name, size in re.findall(r"sizeof\((M(?:ecs|phys|nav)\w+)\) == (\d+)", headers)}
    mirrors = {}
    for name, cls in vars(sdk).items():
        if isinstance(cls, type) and issubclass(cls, C.Structure):
            c_name = C_NAMES.get(name) or next(p + name for p in ("Mecs", "Mphys", "Mnav") if p + name in declared)
            mirrors[c_name] = C.sizeof(cls)
    assert mirrors == declared, f"ctypes {mirrors} differ from headers {declared}"
    return len(declared)


def rss_kib() -> int:
    """Resident set in KiB, or 0 where /proc is missing."""
    status = Path("/proc/self/status")
    return int(re.search(r"VmRSS:\s*(\d+)", status.read_text())[1]) if status.exists() else 0


def lifetime(ecs: dict, phys: dict, nav: dict) -> tuple[float, ...]:
    w, p = ecs["mecs_world_create"](256, None, None), phys["mphys_world_create"](64, None, 0)
    assert w and p
    ids, out = (U64 * 128)(), floats(0, 0, 0)
    assert ecs["mecs_spawn_batch"](w, 2, 128, ids) == 128
    ball = sdk.BodyDesc(motion_type=2, pos=floats(0, 3, 0), half_extents=floats(0.5, 0, 0), mass=1, user_entity_id=ids[0])
    body = phys["mphys_spawn_body"](p, C.byref(ball))
    for _ in range(8):
        assert phys["mphys_step"](p, 1 / 60) == 0
    assert phys["mphys_get_pos"](p, body, out) == 0 and ecs["mecs_set_pos"](w, ids[0], out) == 0

    view = sdk.SlabView()
    assert ecs["mecs_iter_slabs"](w, 2, C.byref(view), 1) == 1 and view.count == 128
    assert C.cast(view.ly, C.POINTER(F32))[0] == out[1]

    size = ecs["mecs_snapshot_bytes"](w)
    snapshot = C.create_string_buffer(size)
    assert ecs["mecs_snapshot_save"](w, snapshot, size) == size
    assert ecs["mecs_despawn"](w, ids[0]) == 0 and phys["mphys_despawn_body"](p, body) == 0
    reused, body2 = ecs["mecs_spawn"](w, 0, None, None), phys["mphys_spawn_body"](p, C.byref(ball))
    assert U32(reused).value == U32(ids[0]).value and U32(body2).value == U32(body).value
    for stale in (ids[0], INVALID):
        assert ecs["mecs_is_alive"](w, stale) == 0 and ecs["mecs_despawn"](w, stale) == -2
    for stale in (body, INVALID):
        assert phys["mphys_is_alive"](p, stale) == 0 and phys["mphys_despawn_body"](p, stale) == -2
    assert ecs["mecs_get_pos"](None, ids[1], out) == -1 and phys["mphys_step"](None, 0.01) == -1

    assert ecs["mecs_snapshot_load"](w, snapshot, size) == 0
    assert ecs["mecs_is_alive"](w, ids[0]) == 1 and ecs["mecs_is_alive"](w, reused) == 0
    ecs["mecs_world_destroy"](w)
    phys["mphys_world_destroy"](p)
    return (*out, *sdk.test_nav(nav, 60))


def main() -> int:
    lib_dir, cycles = Path(sys.argv[1]), int(sys.argv[2])
    ext = ".dylib" if platform.system() == "Darwin" else ".so"
    structs = check_struct_sizes()
    libs = [sdk.bind(lib_dir / f"libmalphas_{stem}{ext}", f"malphas_{stem}.h", set())[0] for stem in ("ecs", "physics", "nav")]
    first = lifetime(*libs)
    warm_up = cycles // 5
    for cycle in range(1, cycles):
        if cycle == warm_up:
            warm_rss = rss_kib()
        assert lifetime(*libs) == first, f"cycle {cycle} diverged"
    growth = rss_kib() - warm_rss
    assert growth <= RSS_LIMIT_KIB, f"resident memory grew by {growth} KiB"
    memory = f"RSS {warm_rss} KiB {growth:+d} KiB after warm-up" if warm_rss else "RSS not measured"
    print(f"PASS SDK SOAK PYTHON | {cycles} cycles, {structs} struct sizes, {memory}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
