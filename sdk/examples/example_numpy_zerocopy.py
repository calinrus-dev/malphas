#!/usr/bin/env python3
"""Zero-copy Python ctypes (+ NumPy when installed) consumer for libmalphas_ecs & libmalphas_physics."""

from __future__ import annotations

import ctypes
import platform
import sys
from pathlib import Path

MECS_COMP_TRANSFORM = 1 << 0
MECS_COMP_VELOCITY = 1 << 1


class MecsSlabView(ctypes.Structure):
    _fields_ = [
        ("entity_ids", ctypes.POINTER(ctypes.c_uint64)),
        ("local_x", ctypes.POINTER(ctypes.c_float)),
        ("local_y", ctypes.POINTER(ctypes.c_float)),
        ("local_z", ctypes.POINTER(ctypes.c_float)),
        ("vel_x", ctypes.POINTER(ctypes.c_float)),
        ("vel_y", ctypes.POINTER(ctypes.c_float)),
        ("vel_z", ctypes.POINTER(ctypes.c_float)),
        ("count", ctypes.c_uint32),
        ("arch_index", ctypes.c_uint32),
        ("slab_index", ctypes.c_uint32),
        ("reserved", ctypes.c_uint32),
    ]


class MphysBodyDesc(ctypes.Structure):
    _fields_ = [
        ("motion_type", ctypes.c_uint32),
        ("shape_kind", ctypes.c_uint32),
        ("pos", ctypes.c_float * 3),
        ("vel", ctypes.c_float * 3),
        ("half_extents", ctypes.c_float * 3),
        ("mass", ctypes.c_float),
        ("restitution", ctypes.c_float),
        ("friction", ctypes.c_float),
        ("pad0", ctypes.c_uint32),
        ("user_entity_id", ctypes.c_uint64),
    ]


def main() -> int:
    sdk_dir = Path(sys.argv[1]) if len(sys.argv) > 1 else Path("build/sdk")
    ext = ".dylib" if platform.system() == "Darwin" else ".so"
    ecs = ctypes.CDLL(str(sdk_dir / f"libmalphas_ecs{ext}"))
    phys = ctypes.CDLL(str(sdk_dir / f"libmalphas_physics{ext}"))

    ecs.mecs_world_create.argtypes = [ctypes.c_uint32, ctypes.c_void_p, ctypes.c_void_p]
    ecs.mecs_world_create.restype = ctypes.c_void_p
    ecs.mecs_world_destroy.argtypes = [ctypes.c_void_p]
    ecs.mecs_spawn_batch.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint64)]
    ecs.mecs_spawn_batch.restype = ctypes.c_uint32
    ecs.mecs_iter_slabs.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.POINTER(MecsSlabView), ctypes.c_uint32]
    ecs.mecs_iter_slabs.restype = ctypes.c_uint32
    ecs.mecs_get_pos.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.POINTER(ctypes.c_float)]
    ecs.mecs_get_pos.restype = ctypes.c_int32

    n = 2048
    world = ecs.mecs_world_create(4096, None, None)
    assert world, "mecs_world_create failed"
    ids = (ctypes.c_uint64 * n)()
    assert ecs.mecs_spawn_batch(world, MECS_COMP_TRANSFORM | MECS_COMP_VELOCITY, n, ids) == n

    mask = MECS_COMP_TRANSFORM | MECS_COMP_VELOCITY
    n_slabs = ecs.mecs_iter_slabs(world, mask, None, 0)
    assert n_slabs >= 1
    views = (MecsSlabView * n_slabs)()
    found = ecs.mecs_iter_slabs(world, mask, views, n_slabs)
    assert found == n_slabs

    try:
        import numpy as np  # type: ignore

        mode = f"numpy-{np.__version__}"
        for s in range(n_slabs):
            cnt = views[s].count
            lx = np.ctypeslib.as_array(views[s].local_x, shape=(cnt,))
            vx = np.ctypeslib.as_array(views[s].vel_x, shape=(cnt,))
            vx[:] = 4.0
            lx[:] = np.arange(cnt, dtype=np.float32) + vx * 0.25
    except ImportError:
        mode = "ctypes-stdlib"
        for s in range(n_slabs):
            cnt = views[s].count
            for i in range(cnt):
                views[s].vel_x[i] = 4.0
                views[s].local_x[i] = float(i) + 1.0

    out_p = (ctypes.c_float * 3)()
    assert ecs.mecs_get_pos(world, ids[0], out_p) == 0
    assert abs(out_p[0] - 1.0) < 1e-4, f"expected 1.0, got {out_p[0]}"
    ecs.mecs_world_destroy(world)

    phys.mphys_world_create.argtypes = [ctypes.c_uint32, ctypes.c_void_p, ctypes.c_uint64]
    phys.mphys_world_create.restype = ctypes.c_void_p
    phys.mphys_world_destroy.argtypes = [ctypes.c_void_p]
    phys.mphys_spawn_body.argtypes = [ctypes.c_void_p, ctypes.POINTER(MphysBodyDesc)]
    phys.mphys_spawn_body.restype = ctypes.c_uint64
    phys.mphys_step.argtypes = [ctypes.c_void_p, ctypes.c_float]
    phys.mphys_step.restype = ctypes.c_int32
    phys.mphys_get_pos.argtypes = [ctypes.c_void_p, ctypes.c_uint64, ctypes.POINTER(ctypes.c_float)]
    phys.mphys_get_pos.restype = ctypes.c_int32

    pw = phys.mphys_world_create(64, None, 0)
    assert pw
    ball = MphysBodyDesc(2, 0, (0.0, 10.0, 0.0), (0.0, 0.0, 0.0), (0.5, 0.5, 0.5), 1.0, 0.2, 0.5, 0, 0)
    h = phys.mphys_spawn_body(pw, ctypes.byref(ball))
    for _ in range(30):
        assert phys.mphys_step(pw, 1.0 / 60.0) == 0
    assert phys.mphys_get_pos(pw, h, out_p) == 0
    assert out_p[1] < 9.0, f"expected gravity drop, got y={out_p[1]}"
    phys.mphys_world_destroy(pw)

    print(f"PASS SDK PYTHON ({mode}) | zero-copy SoA {n} ents + physics gravity drop y={out_p[1]:.2f} OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
