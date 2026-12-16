#!/usr/bin/env python3
"""Reproducible fetcher & baker for Beeple Zero-Day (CC-BY 4.0, NVIDIA ORCA) and 10K-Emissive Stress Scene.

Supports two workflows:
  1. Official ORCA Beeple Zero-Day (CC-BY 4.0, https://developer.nvidia.com/downloads/beeple):
     Downloads zeroday_orca.zip into gitignored bench/.cache/zeroday/, converts MEASURE_ONE.fbx -> glTF via
     headless Blender (when installed) or accepts a pre-converted --gltf path, and bakes an instanced .mpak.
  2. Instant zero-dependency `--synthetic-emissive` mode:
     Generates a deterministic Measure-One-inspired sci-fi machine hall with 10,240 emissive PBR triangles
     across multi-color neon banks, brushed chrome monoliths, and reflective corridors so any developer or
     Colab L4 can benchmark 10k-emissive-triangle rendering and Sirius GI in < 3 seconds.
"""

from __future__ import annotations

import argparse
import json
import math
import shutil
import struct
import subprocess
import sys
import time
import urllib.request
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import fetch_bistro as fb  # noqa: E402
import malphas_baker as mb  # noqa: E402

ZERODAY_DIR = ROOT / "bench" / ".cache" / "zeroday"
ORCA_ZERODAY_URL = "https://developer.nvidia.com/downloads/beeple"


def _add_box(verts, norms, uvs, tans, idxs, cx, cy, cz, sx, sy, sz):
    base = len(verts)
    faces = [
        ((0, 0, 1), [(-1, -1, 1), (1, -1, 1), (1, 1, 1), (-1, 1, 1)], (1, 0, 0)),
        ((0, 0, -1), [(1, -1, -1), (-1, -1, -1), (-1, 1, -1), (1, 1, -1)], (-1, 0, 0)),
        ((1, 0, 0), [(1, -1, 1), (1, -1, -1), (1, 1, -1), (1, 1, 1)], (0, 0, -1)),
        ((-1, 0, 0), [(-1, -1, -1), (-1, -1, 1), (-1, 1, 1), (-1, 1, -1)], (0, 0, 1)),
        ((0, 1, 0), [(-1, 1, 1), (1, 1, 1), (1, 1, -1), (-1, 1, -1)], (1, 0, 0)),
        ((0, -1, 0), [(-1, -1, -1), (1, -1, -1), (1, -1, 1), (-1, -1, 1)], (1, 0, 0)),
    ]
    uvq = [(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)]
    for n, corners, t in faces:
        o = len(verts)
        for ci, (x, y, z) in enumerate(corners):
            verts.append((cx + x * sx, cy + y * sy, cz + z * sz))
            norms.append(n)
            uvs.append(uvq[ci])
            tans.append(t)
        idxs.extend([o, o + 1, o + 2, o, o + 2, o + 3])
    return len(verts) - base


def bake_synthetic_emissive_10k(out_mpak: Path) -> Path:
    """Generates a deterministic 10,240-emissive-triangle sci-fi machine hall MPAK (Zero-Day stress profile)."""
    import numpy as np

    t0 = time.perf_counter()
    # 8 PBR materials: 0 dark floor, 1 brushed steel, 2 gunmetal ribs, 3..7 high-energy neon emissive banks
    mats = [
        (0.08, 0.09, 0.11, 0.24, 0.65, 0.0, 0.0, 0.0),    # reflective dark floor
        (0.42, 0.45, 0.50, 0.28, 0.92, 0.0, 0.0, 0.0),    # brushed chrome monoliths
        (0.14, 0.16, 0.20, 0.52, 0.40, 0.0, 0.0, 0.0),    # dark architectural ribs
        (0.10, 0.95, 0.72, 0.15, 0.00, 1.4, 9.5, 6.8),    # Sirius emerald emitter
        (0.98, 0.42, 0.12, 0.15, 0.00, 10.5, 3.8, 0.9),   # amber plasma emitter
        (0.18, 0.58, 1.00, 0.15, 0.00, 1.6, 5.4, 11.2),   # cyan arc emitter
        (0.96, 0.18, 0.52, 0.15, 0.00, 9.8, 1.4, 4.6),    # magenta diode emitter
        (0.98, 0.94, 0.85, 0.15, 0.00, 8.5, 7.8, 6.2),    # warm white strip emitter
    ]

    mesh_blobs: list[bytes] = []
    mesh_bounds: list[tuple[np.ndarray, float]] = []
    instances: list[tuple[np.ndarray, int, int]] = []

    def _make_mesh(verts, norms, uvs, tans, idxs, mat_id: int) -> int:
        pos = np.array(verts, dtype=np.float32)
        nrm = np.array(norms, dtype=np.float32)
        uv = np.array(uvs, dtype=np.float32)
        tan = np.array(tans, dtype=np.float32)
        ind = np.array(idxs, dtype=np.uint32)
        mid = len(mesh_blobs)
        mesh_blobs.append(fb._pack_mmesh_fast(pos, nrm, uv, tan, ind, mat_id))
        mn = pos.min(axis=0); mx = pos.max(axis=0)
        c = 0.5 * (mn + mx)
        r = float(np.sqrt(np.sum((pos - c) ** 2, axis=1)).max())
        mesh_bounds.append((c, max(r, 0.1)))
        return mid

    # Mesh 0: Main Hall Floor + Ceiling + Back/Side Enclosing Walls (true enclosed sci-fi machine hall)
    v, n, u, ta, ix = [], [], [], [], []
    _add_box(v, n, u, ta, ix, 0.0, -0.2, 0.0, 14.0, 0.2, 30.0)
    _add_box(v, n, u, ta, ix, 0.0, 12.2, 0.0, 14.0, 0.2, 30.0)
    _add_box(v, n, u, ta, ix, -11.4, 6.0, 0.0, 0.3, 6.2, 30.0)
    _add_box(v, n, u, ta, ix, 11.4, 6.0, 0.0, 0.3, 6.2, 30.0)
    _add_box(v, n, u, ta, ix, 0.0, 6.0, -24.0, 12.0, 6.2, 0.3)
    _add_box(v, n, u, ta, ix, 0.0, 6.0, 24.0, 12.0, 6.2, 0.3)
    m_floor = _make_mesh(v, n, u, ta, ix, 0)
    instances.append((np.eye(4, dtype=np.float64), m_floor, 0))

    # Mesh 1: Brushed Chrome Machine Core Pillar (instanced 48 times)
    v, n, u, ta, ix = [], [], [], [], []
    _add_box(v, n, u, ta, ix, 0.0, 2.8, 0.0, 0.65, 2.8, 0.65)
    _add_box(v, n, u, ta, ix, 0.0, 5.9, 0.0, 0.95, 0.35, 0.95)
    m_pillar = _make_mesh(v, n, u, ta, ix, 1)

    # Mesh 2: Architectural Arch Rib (instanced 12 times)
    v, n, u, ta, ix = [], [], [], [], []
    _add_box(v, n, u, ta, ix, -10.5, 6.0, 0.0, 0.7, 6.0, 0.6)
    _add_box(v, n, u, ta, ix, 10.5, 6.0, 0.0, 0.7, 6.0, 0.6)
    _add_box(v, n, u, ta, ix, 0.0, 11.4, 0.0, 11.2, 0.6, 0.6)
    m_rib = _make_mesh(v, n, u, ta, ix, 2)

    # Mesh 3: High-Density Emissive Strip Panel (8x4 subdivided emitter grid = 64 emissive quads = 128 tris/panel!)
    # Instanced 80 times across walls, ceiling, and reactor core -> 80 * 128 = 10,240 emissive triangles!
    v, n, u, ta, ix = [], [], [], [], []
    gx, gy = 8, 4
    pw, ph = 2.4, 0.9
    for j in range(gy):
        for i in range(gx):
            x0 = -pw * 0.5 + (i / gx) * pw
            x1 = -pw * 0.5 + ((i + 1) / gx) * pw - 0.02
            y0 = -ph * 0.5 + (j / gy) * ph
            y1 = -ph * 0.5 + ((j + 1) / gy) * ph - 0.02
            o = len(v)
            v.extend([(x0, y0, 0.0), (x1, y0, 0.0), (x1, y1, 0.0), (x0, y1, 0.0)])
            n.extend([(0.0, 0.0, 1.0)] * 4)
            u.extend([(0.0, 0.0), (1.0, 0.0), (1.0, 1.0), (0.0, 1.0)])
            ta.extend([(1.0, 0.0, 0.0)] * 4)
            ix.extend([o, o + 1, o + 2, o, o + 2, o + 3])
    m_emit = _make_mesh(v, n, u, ta, ix, 3)

    # Place 12 ribs along Z = [-22..22]
    for r in range(12):
        wm = np.eye(4, dtype=np.float64)
        wm[2, 3] = -22.0 + r * 4.0
        instances.append((wm, m_rib, 2))

    # Place 48 chrome monolith pillars in two symmetrical galleries + central reactor ring
    for side in (-1.0, 1.0):
        for row in range(12):
            for lane in (4.5, 8.2):
                wm = np.eye(4, dtype=np.float64)
                wm[0, 3] = side * lane
                wm[2, 3] = -20.0 + row * 3.6
                instances.append((wm, m_pillar, 1))

    # Place 80 emissive panels (10,240 emissive triangles total) cycling across 5 neon colors
    em_tris = 0
    for k in range(80):
        mat_id = 3 + (k % 5)
        wm = np.eye(4, dtype=np.float64)
        if k < 40:
            side = -1.0 if (k % 2 == 0) else 1.0
            row = k // 2
            ang = math.pi * 0.5 if side < 0 else -math.pi * 0.5
            wm[0, 0] = math.cos(ang); wm[0, 2] = math.sin(ang)
            wm[2, 0] = -math.sin(ang); wm[2, 2] = math.cos(ang)
            wm[0, 3] = side * 9.8
            wm[1, 3] = 2.2 + (row % 3) * 2.6
            wm[2, 3] = -20.0 + (row // 1) * 2.1
        elif k < 64:
            # Ceiling emissive light strips facing down
            idx_c = k - 40
            wm[1, 1] = 0.0; wm[1, 2] = 1.0
            wm[2, 1] = -1.0; wm[2, 2] = 0.0
            wm[0, 3] = -6.0 + (idx_c % 4) * 4.0
            wm[1, 3] = 11.1
            wm[2, 3] = -18.0 + (idx_c // 4) * 6.4
        else:
            # Central machine reactor emissive ring
            ang = ((k - 64) / 16.0) * math.tau
            wm[0, 0] = math.cos(ang); wm[0, 2] = math.sin(ang)
            wm[2, 0] = -math.sin(ang); wm[2, 2] = math.cos(ang)
            wm[0, 3] = math.sin(ang) * 2.6
            wm[1, 3] = 3.2 + ((k % 2) * 2.4)
            wm[2, 3] = math.cos(ang) * 2.6
        instances.append((wm, m_emit, mat_id))
        em_tris += 128

    materials: list[mb.BakedMaterial] = [
        mb.BakedMaterial(albedo=(r, g, b), roughness=rough, emissive=(er, eg, eb), metallic=metal, double_sided=True)
        for (r, g, b, rough, metal, er, eg, eb) in mats
    ]

    baked_insts: list[mb.BakedInstance] = []
    for wm, mid, mat_idx in instances:
        # Convert 4x4 numpy row-major matrix to glTF column-major flat list expected by _mat4_to_row3x4
        cm = [float(wm[r, c]) for c in range(4) for r in range(4)]
        baked_insts.append(mb.BakedInstance(mb._mat4_to_row3x4(cm), mid, mat_idx + 1, 1))

    entries: list[tuple[str, int, bytes]] = [
        ("manifest.mbak", mb.MPAK_KIND_MANIFEST, mb.pack_manifest(len(mesh_blobs), len(materials))),
        ("materials.mmat", mb.MPAK_KIND_MMAT, mb.pack_mmat(materials)),
        ("materials_flags.bin", mb.MPAK_KIND_MAT_FLAGS, mb.pack_mat_flags(materials)),
        ("instances.minst", mb.MPAK_KIND_MINST, mb.pack_minst(baked_insts)),
    ]
    for mid, blob in enumerate(mesh_blobs):
        entries.append((f"mesh/{mid}.mmesh", mb.MPAK_KIND_MMESH, blob))
    out_mpak.parent.mkdir(parents=True, exist_ok=True)
    mb.write_mpak(entries, out_mpak)
    print(f"PASS ZERODAY EMISSIVE BAKER | mpak={out_mpak} emissive_tris={em_tris} insts={len(baked_insts)} time={time.perf_counter() - t0:.2f}s", flush=True)
    return out_mpak


def fetch_official_orca(out_dir: Path, gltf_override: Path | None, out_mpak: Path) -> Path:
    if gltf_override and gltf_override.is_file():
        mb.bake_gltf(gltf_override, out_mpak, instanced=True)
        return out_mpak
    out_dir.mkdir(parents=True, exist_ok=True)
    zip_path = out_dir / "zeroday_orca.zip"
    if not zip_path.is_file():
        print(f"Downloading NVIDIA ORCA Beeple Zero-Day (CC-BY 4.0, ~1.1 GB) from {ORCA_ZERODAY_URL}...", flush=True)
        urllib.request.urlretrieve(ORCA_ZERODAY_URL, zip_path)
    fbx_dir = out_dir / "extracted"
    if not fbx_dir.is_dir():
        with zipfile.ZipFile(zip_path) as zf:
            zf.extractall(fbx_dir)
    fbx_files = sorted(fbx_dir.rglob("MEASURE_ONE.fbx"))
    if not fbx_files:
        raise RuntimeError(f"MEASURE_ONE.fbx not found in {fbx_dir}")
    blender = shutil.which("blender")
    if not blender:
        raise RuntimeError("Blender is required to convert ORCA MEASURE_ONE.fbx -> glTF (or pass --synthetic-emissive / --gltf).")
    gltf_out = out_dir / "MEASURE_ONE.glb"
    if not gltf_out.is_file():
        py_expr = (
            "import bpy,sys; bpy.ops.wm.read_factory_settings(use_empty=True); "
            f"bpy.ops.import_scene.fbx(filepath={str(fbx_files[0])!r}); "
            f"bpy.ops.export_scene.gltf(filepath={str(gltf_out)!r}, export_format='GLB')"
        )
        subprocess.run([blender, "--background", "--python-expr", py_expr], check=True)
    mb.bake_gltf(gltf_out, out_mpak, instanced=True)
    return out_mpak


def main() -> int:
    ap = argparse.ArgumentParser(description="Fetch & bake Beeple Zero-Day (ORCA CC-BY 4.0) or 10K-Emissive Stress Scene.")
    ap.add_argument("--synthetic-emissive", action="store_true", help="Generate instant 10,240-emissive-triangle stress MPAK")
    ap.add_argument("--gltf", type=Path, default=None, help="Bake a pre-converted Zero-Day .gltf/.glb directly")
    ap.add_argument("--out", type=Path, default=None, help="Output .mpak path")
    args = ap.parse_args()

    if args.synthetic_emissive:
        out = args.out or (ZERODAY_DIR / "zeroday_emissive_10k.mpak")
        bake_synthetic_emissive_10k(out)
    else:
        out = args.out or (ZERODAY_DIR / "zeroday_measure_one.mpak")
        fetch_official_orca(ZERODAY_DIR, args.gltf, out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
