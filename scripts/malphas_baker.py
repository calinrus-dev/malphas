#!/usr/bin/env python3
"""Offline glTF 2.0 / GLB asset baker producing MPAK0001 archives of 64B-aligned .mmesh & .mmat blobs.

Zero runtime bloat: parses real .glb/.gltf assets offline using Python stdlib only,
computes smooth normals/tangents, builds 64v/124t meshlet clusters, extracts PBR
metallic-roughness + emissive materials, and packs bit-identical MPAK0001 archives
compatible with both src/vfs/archive.mojo and pal/vk_mesh.c.
"""

from __future__ import annotations

import argparse
import base64
import json
import math
import struct
import sys
from dataclasses import dataclass
from pathlib import Path

# Binary magic constants (little-endian 8-byte tags)
MPAK_MAGIC = 0x313030304B41504D   # "MPAK0001"
MPAK_VERSION = 1
MPAK_HEADER_BYTES = 64
MPAK_TOC_ENTRY_BYTES = 32

MBAK_MAGIC = 0x313030304B41424D   # "MBAK0001"
MMSH_MAGIC = 0x3130303048534D4D   # "MMSH0001"
MMAT_MAGIC = 0x3130303054414D4D   # "MMAT0001"
MTEX_MAGIC = 0x313030305845544D   # "MTEX0001"
ASSET_VERSION = 1

MTEX_FMT_RGBA8_SRGB = 1
MTEX_FMT_RGBA8_UNORM = 2

MPAK_KIND_MMESH = 1
MPAK_KIND_MMAT = 2
MPAK_KIND_MANIFEST = 3
MPAK_KIND_MTEX = 4

GLB_MAGIC = 0x46546C67            # "glTF"
GLB_VERSION = 2
GLB_CHUNK_JSON = 0x4E4F534A       # "JSON"
GLB_CHUNK_BIN = 0x004E4942        # "BIN\0"

MAX_MESH_ASSETS = 64
MAX_GPU_MATERIALS = 64
MESHLET_MAX_VERTS = 64
MESHLET_MAX_TRIS = 124

COMPONENT_FORMATS: dict[int, tuple[str, int, float]] = {
    5120: ("b", 1, 127.0),
    5121: ("B", 1, 255.0),
    5122: ("h", 2, 32767.0),
    5123: ("H", 2, 65535.0),
    5125: ("I", 4, 4294967295.0),
    5126: ("f", 4, 1.0),
}
TYPE_COUNTS: dict[str, int] = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4}


@dataclass
class BakedMaterial:
    albedo: tuple[float, float, float]
    roughness: float
    emissive: tuple[float, float, float]
    metallic: float


@dataclass
class BakedMesh:
    name: str
    positions: list[tuple[float, float, float]]
    normals: list[tuple[float, float, float]]
    uvs: list[tuple[float, float]]
    tangents: list[tuple[float, float, float]]
    indices: list[int]
    material_index: int  # 1-based material ID (matches ECS convention)


def fnv1a_64(data: bytes) -> int:
    h = 0xCBF29CE484222325
    for b in data:
        h ^= b
        h = (h * 0x00000100000001B3) & 0xFFFFFFFFFFFFFFFF
    return h


def align_up(val: int, align: int) -> int:
    return (val + (align - 1)) & ~(align - 1)


def vec_norm(x: float, y: float, z: float) -> tuple[float, float, float]:
    l2 = x * x + y * y + z * z
    if l2 <= 1e-20:
        return (0.0, 1.0, 0.0)
    inv = 1.0 / math.sqrt(l2)
    return (x * inv, y * inv, z * inv)


def ortho_tangent(n: tuple[float, float, float]) -> tuple[float, float, float]:
    nx, ny, nz = n
    up = (1.0, 0.0, 0.0) if abs(ny) > 0.92 else (0.0, 1.0, 0.0)
    tx = up[1] * nz - up[2] * ny
    ty = up[2] * nx - up[0] * nz
    tz = up[0] * ny - up[1] * nx
    return vec_norm(tx, ty, tz)


def compute_smooth_normals(
    positions: list[tuple[float, float, float]],
    indices: list[int],
) -> list[tuple[float, float, float]]:
    acc = [[0.0, 0.0, 0.0] for _ in positions]
    for t in range(0, len(indices) - 2, 3):
        i0, i1, i2 = indices[t], indices[t + 1], indices[t + 2]
        p0, p1, p2 = positions[i0], positions[i1], positions[i2]
        e1x, e1y, e1z = p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2]
        e2x, e2y, e2z = p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2]
        fnx = e1y * e2z - e1z * e2y
        fny = e1z * e2x - e1x * e2z
        fnz = e1x * e2y - e1y * e2x
        for idx in (i0, i1, i2):
            acc[idx][0] += fnx
            acc[idx][1] += fny
            acc[idx][2] += fnz
    return [vec_norm(v[0], v[1], v[2]) for v in acc]


def compute_tangents(
    positions: list[tuple[float, float, float]],
    normals: list[tuple[float, float, float]],
    uvs: list[tuple[float, float]],
    indices: list[int],
) -> list[tuple[float, float, float]]:
    acc = [[0.0, 0.0, 0.0] for _ in positions]
    for t in range(0, len(indices) - 2, 3):
        i0, i1, i2 = indices[t], indices[t + 1], indices[t + 2]
        p0, p1, p2 = positions[i0], positions[i1], positions[i2]
        uv0, uv1, uv2 = uvs[i0], uvs[i1], uvs[i2]
        du1, dv1 = uv1[0] - uv0[0], uv1[1] - uv0[1]
        du2, dv2 = uv2[0] - uv0[0], uv2[1] - uv0[1]
        det = du1 * dv2 - du2 * dv1
        if abs(det) <= 1e-12:
            continue
        inv_det = 1.0 / det
        e1x, e1y, e1z = p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2]
        e2x, e2y, e2z = p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2]
        tx = (e1x * dv2 - e2x * dv1) * inv_det
        ty = (e1y * dv2 - e2y * dv1) * inv_det
        tz = (e1z * dv2 - e2z * dv1) * inv_det
        for idx in (i0, i1, i2):
            acc[idx][0] += tx
            acc[idx][1] += ty
            acc[idx][2] += tz
    out: list[tuple[float, float, float]] = []
    for i, n in enumerate(normals):
        tx, ty, tz = acc[i]
        # Gram-Schmidt orthogonalize against normal
        d = tx * n[0] + ty * n[1] + tz * n[2]
        ox, oy, oz = tx - n[0] * d, ty - n[1] * d, tz - n[2] * d
        if ox * ox + oy * oy + oz * oz <= 1e-12:
            out.append(ortho_tangent(n))
        else:
            out.append(vec_norm(ox, oy, oz))
    return out


def build_meshlets(
    positions: list[tuple[float, float, float]],
    indices: list[int],
) -> tuple[list[int], list[tuple[int, int, int, int]]]:
    """Spatially orders triangles and groups into 64-vertex / 124-triangle meshlet clusters."""
    tri_count = len(indices) // 3
    if tri_count == 0:
        return list(indices), []

    # Sort triangles by Morton-like centroid grid for spatial + vertex-cache locality
    tris: list[tuple[tuple[float, float, float], tuple[int, int, int]]] = []
    for t in range(tri_count):
        i0, i1, i2 = indices[t * 3], indices[t * 3 + 1], indices[t * 3 + 2]
        p0, p1, p2 = positions[i0], positions[i1], positions[i2]
        cx = (p0[0] + p1[0] + p2[0]) / 3.0
        cy = (p0[1] + p1[1] + p2[1]) / 3.0
        cz = (p0[2] + p1[2] + p2[2]) / 3.0
        tris.append(((round(cy * 4.0), round(cx * 4.0), round(cz * 4.0)), (i0, i1, i2)))
    tris.sort(key=lambda item: item[0])

    ordered_indices: list[int] = []
    meshlets: list[tuple[int, int, int, int]] = []
    cur_verts: set[int] = set()
    cur_tri_start = 0
    cur_tri_count = 0

    for _, (i0, i1, i2) in tris:
        new_verts = {i0, i1, i2} - cur_verts
        if cur_tri_count > 0 and (
            cur_tri_count >= MESHLET_MAX_TRIS
            or len(cur_verts) + len(new_verts) > MESHLET_MAX_VERTS
        ):
            meshlets.append((min(cur_verts), cur_tri_start, len(cur_verts), cur_tri_count))
            cur_verts = set()
            cur_tri_start = len(ordered_indices) // 3
            cur_tri_count = 0
        ordered_indices.extend((i0, i1, i2))
        cur_verts.update((i0, i1, i2))
        cur_tri_count += 1

    if cur_tri_count > 0:
        meshlets.append((min(cur_verts), cur_tri_start, len(cur_verts), cur_tri_count))
    return ordered_indices, meshlets


def pack_mmesh(mesh: BakedMesh) -> bytes:
    """Packs a BakedMesh into the 64B-aligned MMSH0001 binary layout."""
    vcount = len(mesh.positions)
    ordered_idx, meshlets = build_meshlets(mesh.positions, mesh.indices)
    icount = len(ordered_idx)
    mcount = len(meshlets)

    mn = [1e30, 1e30, 1e30]
    mx = [-1e30, -1e30, -1e30]
    for p in mesh.positions:
        for k in range(3):
            if p[k] < mn[k]:
                mn[k] = p[k]
            if p[k] > mx[k]:
                mx[k] = p[k]
    if vcount == 0:
        mn = [-0.5, -0.5, -0.5]
        mx = [0.5, 0.5, 0.5]
    cx, cy, cz = (mn[0] + mx[0]) * 0.5, (mn[1] + mx[1]) * 0.5, (mn[2] + mx[2]) * 0.5
    rad = 0.0
    for p in mesh.positions:
        d = math.sqrt((p[0] - cx) ** 2 + (p[1] - cy) ** 2 + (p[2] - cz) ** 2)
        if d > rad:
            rad = d

    header = struct.pack(
        "<QIIIIII4f3fI",
        MMSH_MAGIC,
        ASSET_VERSION,
        0,
        vcount,
        icount,
        mcount,
        mesh.material_index,
        mn[0], mn[1], mn[2], max(rad, 0.05),
        mx[0], mx[1], mx[2],
        0,
    )
    assert len(header) == 64

    pos_buf = bytearray()
    for p in mesh.positions:
        pos_buf.extend(struct.pack("<3f", p[0], p[1], p[2]))
    pos_buf.extend(b"\x00" * (align_up(len(pos_buf), 64) - len(pos_buf)))

    attr_buf = bytearray()
    for i in range(vcount):
        n = mesh.normals[i]
        uv = mesh.uvs[i]
        tg = mesh.tangents[i]
        attr_buf.extend(struct.pack("<3f2f3f", n[0], n[1], n[2], uv[0], uv[1], tg[0], tg[1], tg[2]))
    attr_buf.extend(b"\x00" * (align_up(len(attr_buf), 64) - len(attr_buf)))

    idx_buf = bytearray()
    for idx in ordered_idx:
        idx_buf.extend(struct.pack("<I", idx))
    idx_buf.extend(b"\x00" * (align_up(len(idx_buf), 64) - len(idx_buf)))

    ml_buf = bytearray()
    for vo, to, vc, tc in meshlets:
        ml_buf.extend(struct.pack("<4I", vo, to, vc, tc))
    ml_buf.extend(b"\x00" * (align_up(len(ml_buf), 64) - len(ml_buf)))

    return bytes(header + pos_buf + attr_buf + idx_buf + ml_buf)


def pack_mmat(materials: list[BakedMaterial]) -> bytes:
    """Packs GpuMaterial32 table into MMAT0001 binary layout."""
    count = min(len(materials), MAX_GPU_MATERIALS)
    hdr = struct.pack("<QII4I", MMAT_MAGIC, ASSET_VERSION, count, 0, 0, 0, 0)
    assert len(hdr) == 32
    body = bytearray()
    for mat in materials[:count]:
        body.extend(
            struct.pack(
                "<8f",
                mat.albedo[0], mat.albedo[1], mat.albedo[2], max(min(mat.roughness, 1.0), 0.04),
                mat.emissive[0], mat.emissive[1], mat.emissive[2], max(min(mat.metallic, 1.0), 0.0),
            )
        )
    return bytes(hdr + body)


def pack_manifest(mesh_count: int, material_count: int) -> bytes:
    """Packs 64-byte MBAK0001 baker manifest."""
    hdr = struct.pack("<QIIII10I", MBAK_MAGIC, ASSET_VERSION, mesh_count, material_count, 0, *([0] * 10))
    assert len(hdr) == 64
    return hdr


_SRGB_TO_LIN: tuple[float, ...] = tuple(
    (c / 12.92) if c <= 0.04045 else (((c + 0.055) / 1.055) ** 2.4)
    for c in (i / 255.0 for i in range(256))
)


def _lin_to_srgb_u8(val: float) -> int:
    c = 0.0 if val <= 0.0 else (1.0 if val >= 1.0 else val)
    s = (c * 12.92) if c <= 0.0031308 else (1.055 * (c ** (1.0 / 2.4)) - 0.055)
    return int(s * 255.0 + 0.5)


def _clamp_u8(val: float) -> int:
    if val <= 0.0:
        return 0
    if val >= 1.0:
        return 255
    return int(val * 255.0 + 0.5)


def pack_mtex(width: int, height: int, fmt: int, mip0_rgba: bytes | bytearray) -> bytes:
    """Packs a full mipmapped RGBA8 texture into the 64B-header MTEX0001 binary layout."""
    assert len(mip0_rgba) == width * height * 4
    is_srgb = (fmt == MTEX_FMT_RGBA8_SRGB)
    mip_buf = bytearray(mip0_rgba)
    cur = mip0_rgba
    w, h = width, height
    mip_count = 1
    s2l = _SRGB_TO_LIN

    while w > 1 or h > 1:
        nw = max(1, w >> 1)
        nh = max(1, h >> 1)
        nxt = bytearray(nw * nh * 4)
        row_stride = w * 4
        for y in range(nh):
            y0 = (y * 2) * row_stride
            y1 = (min(y * 2 + 1, h - 1)) * row_stride
            dst_row = y * nw * 4
            for x in range(nw):
                x0 = (x * 2) * 4
                x1 = (min(x * 2 + 1, w - 1)) * 4
                i00 = y0 + x0
                i10 = y0 + x1
                i01 = y1 + x0
                i11 = y1 + x1
                d = dst_row + x * 4
                if is_srgb:
                    r = 0.25 * (s2l[cur[i00]] + s2l[cur[i10]] + s2l[cur[i01]] + s2l[cur[i11]])
                    g = 0.25 * (s2l[cur[i00 + 1]] + s2l[cur[i10 + 1]] + s2l[cur[i01 + 1]] + s2l[cur[i11 + 1]])
                    b = 0.25 * (s2l[cur[i00 + 2]] + s2l[cur[i10 + 2]] + s2l[cur[i01 + 2]] + s2l[cur[i11 + 2]])
                    a = (cur[i00 + 3] + cur[i10 + 3] + cur[i01 + 3] + cur[i11 + 3] + 2) >> 2
                    nxt[d] = _lin_to_srgb_u8(r)
                    nxt[d + 1] = _lin_to_srgb_u8(g)
                    nxt[d + 2] = _lin_to_srgb_u8(b)
                    nxt[d + 3] = a
                else:
                    nxt[d] = (cur[i00] + cur[i10] + cur[i01] + cur[i11] + 2) >> 2
                    nxt[d + 1] = (cur[i00 + 1] + cur[i10 + 1] + cur[i01 + 1] + cur[i11 + 1] + 2) >> 2
                    nxt[d + 2] = (cur[i00 + 2] + cur[i10 + 2] + cur[i01 + 2] + cur[i11 + 2] + 2) >> 2
                    nxt[d + 3] = (cur[i00 + 3] + cur[i10 + 3] + cur[i01 + 3] + cur[i11 + 3] + 2) >> 2
        mip_buf.extend(nxt)
        cur = nxt
        w, h = nw, nh
        mip_count += 1

    hdr = struct.pack(
        "<QIIIIIIQ6I",
        MTEX_MAGIC, ASSET_VERSION, width, height, mip_count, fmt, 0, len(mip_buf),
        0, 0, 0, 0, 0, 0,
    )
    assert len(hdr) == 64
    return bytes(hdr + mip_buf)


def _tile_noise_grid(period: int, seed: int) -> list[float]:
    grid = [0.0] * (period * period)
    for y in range(period):
        for x in range(period):
            h = ((x * 374761393) ^ (y * 668265263) ^ (seed * 1274126177)) & 0xFFFFFFFF
            h = ((h ^ (h >> 13)) * 1274126177) & 0xFFFFFFFF
            grid[y * period + x] = ((h ^ (h >> 16)) & 0xFFFF) / 65535.0
    return grid


def _sample_tile_noise(grid: list[float], period: int, u: float, v: float) -> float:
    fx = (u * period) % period
    fy = (v * period) % period
    x0 = int(fx)
    y0 = int(fy)
    tx = fx - x0
    ty = fy - y0
    tx = tx * tx * (3.0 - 2.0 * tx)
    ty = ty * ty * (3.0 - 2.0 * ty)
    x1 = (x0 + 1) % period
    y1 = (y0 + 1) % period
    row0 = y0 * period
    row1 = y1 * period
    v0 = grid[row0 + x0] * (1.0 - tx) + grid[row0 + x1] * tx
    v1 = grid[row1 + x0] * (1.0 - tx) + grid[row1 + x1] * tx
    return v0 * (1.0 - ty) + v1 * ty


def synthesize_pbr_mtex_pair(mat_idx: int, mat: BakedMaterial, size: int = 128) -> tuple[bytes, bytes]:
    """Synthesizes seamless tileable mipmapped PBR albedo (sRGB) + nrm_arm (UNORM) .mtex maps."""
    g8 = _tile_noise_grid(8, 17 + mat_idx * 31)
    g16 = _tile_noise_grid(16, 101 + mat_idx * 47)
    g32 = _tile_noise_grid(32, 257 + mat_idx * 71)

    br, bg, bb = mat.albedo
    base_rough = max(min(mat.roughness, 0.96), 0.06)
    base_metal = max(min(mat.metallic, 1.0), 0.0)

    albedo_px = bytearray(size * size * 4)
    heights = [0.0] * (size * size)
    rough_map = [base_rough] * (size * size)
    metal_map = [base_metal] * (size * size)
    inv_sz = 1.0 / float(size)
    tau = 2.0 * math.pi

    for y in range(size):
        v = y * inv_sz
        row = y * size
        for x in range(size):
            u = x * inv_sz
            n1 = _sample_tile_noise(g8, 8, u, v)
            n2 = _sample_tile_noise(g16, 16, u, v)
            n3 = _sample_tile_noise(g32, 32, u, v)
            fbm = 0.55 * n1 + 0.30 * n2 + 0.15 * n3

            r, g, b = br, bg, bb
            h = fbm
            rg = base_rough
            mt = base_metal

            if mat_idx in (0, 8, 9):
                # Ultra-fine anisotropic brushed titanium / gold / chrome metal
                streak = _sample_tile_noise(g32, 32, u * 0.25, v * 2.0) * 0.70 + n3 * 0.30
                fine = 0.5 + 0.5 * math.sin(tau * (v * 32.0 + n1 * 0.25))
                mval = 0.94 + 0.09 * streak + 0.03 * fine
                r, g, b = br * mval, bg * mval, bb * mval
                h = 0.65 * streak + 0.35 * fine
                rg = base_rough + (0.04 - 0.07 * streak)
            elif mat_idx == 1:
                # Satin spun copper with delicate warm patina
                grain = _sample_tile_noise(g16, 16, u * 0.5, v * 2.0)
                patina = 0.94 + 0.10 * (0.6 * grain + 0.4 * fbm)
                r = br * patina
                g = bg * (patina * (0.97 + 0.05 * n1))
                b = bb * (patina * (0.95 + 0.06 * n2))
                h = 0.55 * grain + 0.45 * n3
                rg = base_rough + (0.04 - 0.07 * grain)
            elif mat_idx == 2:
                # Polished veined emerald jade ceramic
                vein = abs(math.sin(tau * (u * 2.0 + v * 1.0 + 0.42 * fbm)))
                vein_mask = vein ** 0.32
                r = br * (0.68 + 0.38 * vein_mask)
                g = bg * (0.74 + 0.32 * vein_mask)
                b = bb * (0.70 + 0.36 * vein_mask)
                h = 0.60 * vein_mask + 0.40 * n2
                rg = base_rough + 0.08 * (1.0 - vein_mask)
            elif mat_idx == 3:
                # Honed architectural travertine limestone ashlar floor/plinth tiles (4x4)
                tx = (u * 4.0) % 1.0
                ty = (v * 4.0) % 1.0
                tile_id = int(u * 4.0) * 5 + int(v * 4.0) * 11
                tile_tint = 0.95 + 0.08 * (((tile_id * 37) & 15) / 15.0)
                grout_d = min(min(tx, 1.0 - tx), min(ty, 1.0 - ty))
                grout = 1.0 if grout_d > 0.022 else (grout_d / 0.022)
                strata = 0.5 + 0.5 * math.sin(tau * (v * 6.0 + 0.25 * fbm))
                stone = tile_tint * (0.93 + 0.07 * fbm + 0.04 * strata)
                mix_g = 0.68 + 0.32 * grout
                r = br * stone * mix_g
                g = bg * stone * mix_g
                b = bb * stone * mix_g * 0.99
                h = grout * (0.78 + 0.14 * fbm + 0.08 * strata)
                rg = base_rough + 0.14 * (1.0 - grout) + 0.04 * (0.5 - strata)
            elif mat_idx in (4, 5, 6):
                # Silky Venetian architectural lime-plaster (crimson / teal / ivory gallery walls)
                trowel = _sample_tile_noise(g8, 8, u + 0.12 * n1, v + 0.12 * n2)
                mottle = 0.94 + 0.10 * (0.60 * trowel + 0.40 * fbm)
                seam = 1.0
                if mat_idx == 6:
                    sy = (v * 2.0) % 1.0
                    sd = min(sy, 1.0 - sy)
                    if sd < 0.012:
                        seam = 0.91 + 0.09 * (sd / 0.012)
                r = br * mottle * seam
                g = bg * mottle * seam
                b = bb * mottle * seam
                h = (0.60 * trowel + 0.40 * n2) * seam
                rg = base_rough + 0.05 * (0.5 - trowel)
            elif mat_idx == 7:
                # Warm alabaster / architectural skylight diffuser ribs
                rib = 0.5 + 0.5 * math.sin(tau * u * 8.0)
                m = 0.95 + 0.07 * rib
                r, g, b = br * m, bg * m, bb * m
                h = 0.8 * rib + 0.2 * n2
            else:
                m = 0.90 + 0.18 * fbm
                r, g, b = br * m, bg * m, bb * m
                h = fbm

            idx = row + x
            heights[idx] = h
            rough_map[idx] = max(0.06, min(0.98, rg))
            metal_map[idx] = max(0.0, min(1.0, mt))
            p = idx * 4
            albedo_px[p] = _lin_to_srgb_u8(r)
            albedo_px[p + 1] = _lin_to_srgb_u8(g)
            albedo_px[p + 2] = _lin_to_srgb_u8(b)
            albedo_px[p + 3] = 255

    # Periodic Sobel tangent-space normal map + roughness (B) + metallic (A)
    # Normalized by Sobel weight sum (4.0) for crisp, physically-plausible architectural micro-relief
    nrm_px = bytearray(size * size * 4)
    strength = (
        0.28 if mat_idx == 3 else (
        0.13 if mat_idx in (4, 5, 6) else (
        0.12 if mat_idx == 2 else 0.07))
    ) * 0.25
    mask = size - 1
    for y in range(size):
        ym = ((y - 1) & mask) * size
        yc = y * size
        yp = ((y + 1) & mask) * size
        for x in range(size):
            xm = (x - 1) & mask
            xp = (x + 1) & mask
            gx = (
                (heights[ym + xp] + 2.0 * heights[yc + xp] + heights[yp + xp])
                - (heights[ym + xm] + 2.0 * heights[yc + xm] + heights[yp + xm])
            ) * strength
            gy = (
                (heights[yp + xm] + 2.0 * heights[yp + x] + heights[yp + xp])
                - (heights[ym + xm] + 2.0 * heights[ym + x] + heights[ym + xp])
            ) * strength
            nx, ny, nz = vec_norm(-gx, -gy, 1.0)
            idx = yc + x
            p = idx * 4
            nrm_px[p] = _clamp_u8(nx * 0.5 + 0.5)
            nrm_px[p + 1] = _clamp_u8(ny * 0.5 + 0.5)
            nrm_px[p + 2] = _clamp_u8(rough_map[idx])
            nrm_px[p + 3] = _clamp_u8(metal_map[idx])

    return (
        pack_mtex(size, size, MTEX_FMT_RGBA8_SRGB, albedo_px),
        pack_mtex(size, size, MTEX_FMT_RGBA8_UNORM, nrm_px),
    )


def write_mpak(entries: list[tuple[str, int, bytes]], out_path: Path) -> int:
    """Writes a bit-identical MPAK0001 archive verified by src/vfs/archive.mojo and pal/vk_mesh.c."""
    out = bytearray(MPAK_HEADER_BYTES)
    toc_rows: list[tuple[int, int, int, int, int]] = []
    seen_hashes: set[int] = set()

    for path_str, kind, payload in entries:
        phash = fnv1a_64(path_str.encode("utf-8"))
        if phash in seen_hashes:
            raise ValueError(f"Duplicate MPAK path hash for '{path_str}'")
        seen_hashes.add(phash)
        aligned_off = align_up(len(out), 8)
        if aligned_off > len(out):
            out.extend(b"\x00" * (aligned_off - len(out)))
        out.extend(payload)
        toc_rows.append((phash, aligned_off, len(payload), kind, 0))

    toc_offset = align_up(len(out), 8)
    if toc_offset > len(out):
        out.extend(b"\x00" * (toc_offset - len(out)))

    toc_rows.sort(key=lambda r: r[0])
    toc_bytes = bytearray()
    for phash, off, sz, kind, flags in toc_rows:
        toc_bytes.extend(struct.pack("<QQQII", phash, off, sz, kind, flags))
    assert len(toc_bytes) == len(toc_rows) * MPAK_TOC_ENTRY_BYTES

    out.extend(toc_bytes)
    total_size = len(out)
    toc_csum = fnv1a_64(bytes(toc_bytes))

    header = struct.pack(
        "<QIIIIQQQQQ",
        MPAK_MAGIC,
        MPAK_VERSION,
        0,
        len(toc_rows),
        0,
        toc_offset,
        MPAK_HEADER_BYTES,
        total_size,
        toc_csum,
        0,
    )
    assert len(header) == MPAK_HEADER_BYTES
    out[0:MPAK_HEADER_BYTES] = header

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(out)
    return total_size


# =========================================================================
# Real glTF 2.0 / GLB Importer (Python stdlib only)
# =========================================================================

def _read_gltf_buffers(gltf: dict, base_dir: Path, glb_bin: bytes | None) -> list[bytes]:
    buffers: list[bytes] = []
    for idx, bdesc in enumerate(gltf.get("buffers", [])):
        uri = bdesc.get("uri")
        if uri is None:
            if idx == 0 and glb_bin is not None:
                buffers.append(glb_bin)
            else:
                raise ValueError(f"glTF buffer {idx} missing URI and BIN chunk")
        elif uri.startswith("data:"):
            _, b64 = uri.split(",", 1)
            buffers.append(base64.b64decode(b64))
        else:
            buffers.append((base_dir / uri).read_bytes())
    return buffers


def _decode_accessor(gltf: dict, buffers: list[bytes], acc_idx: int) -> list[tuple[float, ...]]:
    acc = gltf["accessors"][acc_idx]
    bv = gltf["bufferViews"][acc["bufferView"]]
    buf = buffers[bv["buffer"]]
    fmt_char, comp_sz, norm_div = COMPONENT_FORMATS[acc["componentType"]]
    num_comp = TYPE_COUNTS[acc["type"]]
    count = int(acc["count"])
    normalized = bool(acc.get("normalized", False))

    base_off = int(bv.get("byteOffset", 0)) + int(acc.get("byteOffset", 0))
    stride = int(bv.get("byteStride", comp_sz * num_comp))
    elem_struct = struct.Struct(f"<{num_comp}{fmt_char}")

    out: list[tuple[float, ...]] = []
    for i in range(count):
        off = base_off + i * stride
        vals = elem_struct.unpack_from(buf, off)
        if normalized and acc["componentType"] != 5126:
            vals = tuple(max(-1.0, float(v) / norm_div) for v in vals)
        else:
            vals = tuple(float(v) for v in vals)
        out.append(vals)
    return out


def load_gltf_or_glb(path: Path, normalize_unit: bool = False) -> tuple[list[BakedMesh], list[BakedMaterial]]:
    raw = path.read_bytes()
    glb_bin: bytes | None = None

    if len(raw) >= 12 and struct.unpack_from("<I", raw, 0)[0] == GLB_MAGIC:
        _, version, total_len = struct.unpack_from("<3I", raw, 0)
        if version != GLB_VERSION or total_len > len(raw):
            raise ValueError(f"Unsupported or truncated GLB file: {path}")
        pos = 12
        gltf: dict | None = None
        while pos + 8 <= total_len:
            clen, ctype = struct.unpack_from("<2I", raw, pos)
            pos += 8
            chunk = raw[pos : pos + clen]
            pos += clen
            if ctype == GLB_CHUNK_JSON:
                gltf = json.loads(chunk.decode("utf-8"))
            elif ctype == GLB_CHUNK_BIN:
                glb_bin = chunk
        if gltf is None:
            raise ValueError(f"GLB missing JSON chunk: {path}")
    else:
        gltf = json.loads(raw.decode("utf-8"))

    buffers = _read_gltf_buffers(gltf, path.parent, glb_bin)

    materials: list[BakedMaterial] = []
    for mdesc in gltf.get("materials", []):
        pbr = mdesc.get("pbrMetallicRoughness", {})
        bc = pbr.get("baseColorFactor", [0.8, 0.8, 0.8, 1.0])
        rough = float(pbr.get("roughnessFactor", 0.55))
        metal = float(pbr.get("metallicFactor", 0.0))
        em = mdesc.get("emissiveFactor", [0.0, 0.0, 0.0])
        em_ext = mdesc.get("extensions", {}).get("KHR_materials_emissive_strength", {})
        em_str = float(em_ext.get("emissiveStrength", 1.0))
        materials.append(
            BakedMaterial(
                albedo=(float(bc[0]), float(bc[1]), float(bc[2])),
                roughness=rough,
                emissive=(float(em[0]) * em_str, float(em[1]) * em_str, float(em[2]) * em_str),
                metallic=metal,
            )
        )
    if not materials:
        materials.append(BakedMaterial((0.72, 0.74, 0.78), 0.45, (0.0, 0.0, 0.0), 0.05))

    meshes: list[BakedMesh] = []
    for mi, mdesc in enumerate(gltf.get("meshes", [])):
        mname = str(mdesc.get("name", f"mesh_{mi}"))
        for pi, prim in enumerate(mdesc.get("primitives", [])):
            if len(meshes) >= MAX_MESH_ASSETS:
                break
            mode = int(prim.get("mode", 4))
            if mode != 4:
                continue  # TRIANGLES only
            attrs = prim.get("attributes", {})
            if "POSITION" not in attrs:
                continue
            pos_raw = _decode_accessor(gltf, buffers, int(attrs["POSITION"]))
            positions = [(p[0], p[1], p[2]) for p in pos_raw]

            if normalize_unit and positions:
                mn = [min(p[k] for p in positions) for k in range(3)]
                mx = [max(p[k] for p in positions) for k in range(3)]
                ext = max(mx[0] - mn[0], mx[1] - mn[1], mx[2] - mn[2], 1e-5)
                cx, cy, cz = (mn[0] + mx[0]) * 0.5, (mn[1] + mx[1]) * 0.5, (mn[2] + mx[2]) * 0.5
                positions = [((p[0] - cx) / ext, (p[1] - cy) / ext, (p[2] - cz) / ext) for p in positions]

            if "indices" in prim:
                idx_raw = _decode_accessor(gltf, buffers, int(prim["indices"]))
                indices = [int(v[0]) for v in idx_raw]
            else:
                indices = list(range(len(positions)))

            if "NORMAL" in attrs:
                nrm_raw = _decode_accessor(gltf, buffers, int(attrs["NORMAL"]))
                normals = [vec_norm(n[0], n[1], n[2]) for n in nrm_raw]
            else:
                normals = compute_smooth_normals(positions, indices)

            if "TEXCOORD_0" in attrs:
                uv_raw = _decode_accessor(gltf, buffers, int(attrs["TEXCOORD_0"]))
                uvs = [(u[0], u[1]) for u in uv_raw]
            else:
                uvs = [(p[0] + 0.5, p[2] + 0.5) for p in positions]

            if "TANGENT" in attrs:
                tan_raw = _decode_accessor(gltf, buffers, int(attrs["TANGENT"]))
                tangents = [vec_norm(t[0], t[1], t[2]) for t in tan_raw]
            else:
                tangents = compute_tangents(positions, normals, uvs, indices)

            mat_idx = int(prim.get("material", 0)) + 1
            sub_name = mname if pi == 0 else f"{mname}_{pi}"
            meshes.append(BakedMesh(sub_name, positions, normals, uvs, tangents, indices, mat_idx))

    return meshes, materials


# =========================================================================
# High-Quality Showcase Architectural PBR .glb Generator (Roundtrip Proof)
# =========================================================================

def _make_beveled_box(name: str, bevel: float, mat_idx: int) -> BakedMesh:
    """Chamfered 3D box (beveled edges + smooth corner transitions) in [-0.5, 0.5]^3."""
    h = 0.5
    b = max(min(bevel, 0.16), 0.02)
    i = h - b
    # Generate 24-vertex beveled octa-grid per face (4x4 grid on cube projected to rounded box)
    n_seg = 5
    positions: list[tuple[float, float, float]] = []
    normals: list[tuple[float, float, float]] = []
    uvs: list[tuple[float, float]] = []
    indices: list[int] = []

    def eval_rounded_box(sx: float, sy: float, sz: float) -> tuple[tuple[float, float, float], tuple[float, float, float]]:
        # Map cube point onto smooth beveled box surface with radius b around inner box [-i, i]^3
        cx = max(-i, min(i, sx))
        cy = max(-i, min(i, sy))
        cz = max(-i, min(i, sz))
        dx, dy, dz = sx - cx, sy - cy, sz - cz
        nx, ny, nz = vec_norm(dx, dy, dz)
        return (cx + nx * b, cy + ny * b, cz + nz * b), (nx, ny, nz)

    faces = (
        ((0.0, 0.0, 1.0), (1.0, 0.0, 0.0), (0.0, 1.0, 0.0)),
        ((0.0, 0.0, -1.0), (-1.0, 0.0, 0.0), (0.0, 1.0, 0.0)),
        ((1.0, 0.0, 0.0), (0.0, 0.0, -1.0), (0.0, 1.0, 0.0)),
        ((-1.0, 0.0, 0.0), (0.0, 0.0, 1.0), (0.0, 1.0, 0.0)),
        ((0.0, 1.0, 0.0), (1.0, 0.0, 0.0), (0.0, 0.0, -1.0)),
        ((0.0, -1.0, 0.0), (1.0, 0.0, 0.0), (0.0, 0.0, 1.0)),
    )
    # Non-uniform parameter samples concentrated near edges for crisp bevels
    ts = (-1.0, -0.84, -0.50, 0.50, 0.84, 1.0)
    grid = len(ts)
    for fn, fu, fv in faces:
        base = len(positions)
        for iy, ty in enumerate(ts):
            for ix, tx in enumerate(ts):
                sx = fn[0] * h + fu[0] * tx * h + fv[0] * ty * h
                sy = fn[1] * h + fu[1] * tx * h + fv[1] * ty * h
                sz = fn[2] * h + fu[2] * tx * h + fv[2] * ty * h
                p, n = eval_rounded_box(sx, sy, sz)
                positions.append(p)
                normals.append(n)
                uvs.append((tx * 0.5 + 0.5, ty * 0.5 + 0.5))
        for iy in range(grid - 1):
            for ix in range(grid - 1):
                v0 = base + iy * grid + ix
                v1 = v0 + 1
                v2 = v0 + grid + 1
                v3 = v0 + grid
                indices.extend((v0, v1, v2, v0, v2, v3))

    tangents = compute_tangents(positions, normals, uvs, indices)
    return BakedMesh(name, positions, normals, uvs, tangents, indices, mat_idx)


def _make_uv_sphere(name: str, slices: int, stacks: int, mat_idx: int) -> BakedMesh:
    """Smooth high-resolution UV sphere with radius 0.5 (fits [-0.5, 0.5]^3)."""
    positions: list[tuple[float, float, float]] = []
    normals: list[tuple[float, float, float]] = []
    uvs: list[tuple[float, float]] = []
    tangents: list[tuple[float, float, float]] = []
    indices: list[int] = []

    for iy in range(stacks + 1):
        v = iy / float(stacks)
        phi = v * math.pi
        sp, cp = math.sin(phi), math.cos(phi)
        for ix in range(slices + 1):
            u = ix / float(slices)
            theta = u * 2.0 * math.pi
            st, ct = math.sin(theta), math.cos(theta)
            nx, ny, nz = sp * ct, cp, sp * st
            positions.append((nx * 0.5, ny * 0.5, nz * 0.5))
            normals.append((nx, ny, nz))
            uvs.append((u, v))
            tangents.append(vec_norm(-st, 0.0, ct))

    stride = slices + 1
    for iy in range(stacks):
        for ix in range(slices):
            v0 = iy * stride + ix
            v1 = v0 + 1
            v2 = v0 + stride + 1
            v3 = v0 + stride
            if iy > 0:
                indices.extend((v0, v1, v2))
            if iy < stacks - 1:
                indices.extend((v0, v2, v3))
    return BakedMesh(name, positions, normals, uvs, tangents, indices, mat_idx)


def _make_torus(name: str, major_r: float, minor_r: float, maj_seg: int, min_seg: int, mat_idx: int) -> BakedMesh:
    """Smooth architectural torus standing upright (tilted visually) inside [-0.5, 0.5]^3."""
    positions: list[tuple[float, float, float]] = []
    normals: list[tuple[float, float, float]] = []
    uvs: list[tuple[float, float]] = []
    tangents: list[tuple[float, float, float]] = []
    indices: list[int] = []

    for i in range(maj_seg + 1):
        u = i / float(maj_seg)
        a = u * 2.0 * math.pi
        ca, sa = math.cos(a), math.sin(a)
        for j in range(min_seg + 1):
            v = j / float(min_seg)
            b = v * 2.0 * math.pi
            cb, sb = math.cos(b), math.sin(b)
            rr = major_r + minor_r * cb
            # Stand torus upright in XY plane so camera immediately sees full ring hole
            px, py, pz = rr * ca, rr * sa, minor_r * sb
            nx, ny, nz = cb * ca, cb * sa, sb
            positions.append((px, py, pz))
            normals.append(vec_norm(nx, ny, nz))
            uvs.append((u, v))
            tangents.append(vec_norm(-sa, ca, 0.0))

    stride = min_seg + 1
    for i in range(maj_seg):
        for j in range(min_seg):
            v0 = i * stride + j
            v1 = v0 + 1
            v2 = v0 + stride + 1
            v3 = v0 + stride
            indices.extend((v0, v2, v1, v0, v3, v2))
    return BakedMesh(name, positions, normals, uvs, tangents, indices, mat_idx)


def _make_fluted_column(name: str, segs: int, mat_idx: int) -> BakedMesh:
    """Classical/modern fluted architectural column with beveled plinth & capital in [-0.5, 0.5]^3."""
    profile = (
        (-0.50, 0.48), (-0.42, 0.48), (-0.38, 0.36),
        (-0.34, 0.31), (0.34, 0.29),
        (0.38, 0.36), (0.42, 0.48), (0.50, 0.48),
    )
    positions: list[tuple[float, float, float]] = []
    normals: list[tuple[float, float, float]] = []
    uvs: list[tuple[float, float]] = []
    indices: list[int] = []

    flutes = 12
    for r_idx, (y, base_r) in enumerate(profile):
        in_shaft = (r_idx in (3, 4))
        for s in range(segs + 1):
            u = s / float(segs)
            a = u * 2.0 * math.pi
            flute = -0.024 * abs(math.sin(a * flutes * 0.5)) if in_shaft else 0.0
            rad = base_r + flute
            positions.append((math.cos(a) * rad, y, math.sin(a) * rad))
            uvs.append((u, y + 0.5))

    stride = segs + 1
    for r_idx in range(len(profile) - 1):
        for s in range(segs):
            v0 = r_idx * stride + s
            v1 = v0 + 1
            v2 = v0 + stride + 1
            v3 = v0 + stride
            indices.extend((v0, v2, v1, v0, v3, v2))

    # Top and bottom caps
    for cap_y, ring_idx, flip in ((-0.50, 0, False), (0.50, len(profile) - 1, True)):
        c_idx = len(positions)
        positions.append((0.0, cap_y, 0.0))
        uvs.append((0.5, 0.5))
        ring_base = ring_idx * stride
        for s in range(segs):
            a = ring_base + s
            b = ring_base + s + 1
            if flip:
                indices.extend((c_idx, b, a))
            else:
                indices.extend((c_idx, a, b))

    normals = compute_smooth_normals(positions, indices)
    tangents = compute_tangents(positions, normals, uvs, indices)
    return BakedMesh(name, positions, normals, uvs, tangents, indices, mat_idx)


def showcase_materials() -> list[BakedMaterial]:
    """Calibrated studio PBR material table (1-based material_id maps to index id - 1)."""
    return [
        # 1: Brushed Cobalt Titanium (Monolith / Hero metallic)
        BakedMaterial((0.42, 0.62, 0.92), 0.24, (0.0, 0.0, 0.0), 0.78),
        # 2: Satin Copper / Warm Amber (Hero UV Sphere)
        BakedMaterial((0.94, 0.52, 0.24), 0.22, (0.0, 0.0, 0.0), 0.62),
        # 3: Polished Jade / Emerald Ceramic (Hero Torus)
        BakedMaterial((0.18, 0.80, 0.58), 0.28, (0.0, 0.0, 0.0), 0.25),
        # 4: Honed Limestone / Light Gallery Stone (Floor / Plinth — shows Sirius color bleed clearly!)
        BakedMaterial((0.66, 0.67, 0.70), 0.76, (0.0, 0.0, 0.0), 0.02),
        # 5: Matte Architectural Crimson Plaster (Left Sirius GI Color-Bleed Wall)
        BakedMaterial((0.92, 0.09, 0.07), 0.90, (0.0, 0.0, 0.0), 0.00),
        # 6: Matte Architectural Teal / Emerald Plaster (Right Sirius GI Color-Bleed Wall)
        BakedMaterial((0.06, 0.76, 0.54), 0.90, (0.0, 0.0, 0.0), 0.00),
        # 7: Matte Ivory Gallery Wall / Column Plaster (Back Wall & Columns)
        BakedMaterial((0.76, 0.75, 0.73), 0.84, (0.0, 0.0, 0.0), 0.00),
        # 8: Warm 3200K Architectural Skylight Diffuser (Emissive Sirius GI Area Light)
        BakedMaterial((1.00, 0.94, 0.84), 0.40, (3.20, 2.40, 1.55), 0.00),
        # 9: Brushed Gold Metallic Accent
        BakedMaterial((0.96, 0.78, 0.34), 0.18, (0.0, 0.0, 0.0), 0.92),
        # 10: Mirror Chrome / Silver
        BakedMaterial((0.90, 0.92, 0.95), 0.12, (0.0, 0.0, 0.0), 0.95),
    ]


def write_showcase_glb(out_glb: Path) -> None:
    """Writes a real standards-compliant glTF 2.0 .glb containing all 6 showcase PBR meshes."""
    meshes = [
        _make_beveled_box("beveled_monolith", 0.09, 1),
        _make_uv_sphere("uv_sphere_hi", 36, 20, 2),
        _make_torus("sculpted_torus", 0.34, 0.14, 36, 18, 3),
        _make_beveled_box("gallery_stage", 0.05, 4),
        _make_fluted_column("fluted_column", 32, 7),
        _make_beveled_box("emissive_canopy", 0.08, 8),
    ]
    materials = showcase_materials()

    bin_blob = bytearray()
    buffer_views: list[dict] = []
    accessors: list[dict] = []
    gltf_meshes: list[dict] = []

    def push_view(data: bytes, target: int) -> int:
        off = align_up(len(bin_blob), 4)
        bin_blob.extend(b"\x00" * (off - len(bin_blob)))
        bin_blob.extend(data)
        idx = len(buffer_views)
        buffer_views.append({"buffer": 0, "byteOffset": off, "byteLength": len(data), "target": target})
        return idx

    for mesh in meshes:
        p_bytes = b"".join(struct.pack("<3f", *p) for p in mesh.positions)
        n_bytes = b"".join(struct.pack("<3f", *n) for n in mesh.normals)
        u_bytes = b"".join(struct.pack("<2f", *u) for u in mesh.uvs)
        i_bytes = b"".join(struct.pack("<I", i) for i in mesh.indices)

        bv_p = push_view(p_bytes, 34962)
        bv_n = push_view(n_bytes, 34962)
        bv_u = push_view(u_bytes, 34962)
        bv_i = push_view(i_bytes, 34963)

        mn = [min(p[k] for p in mesh.positions) for k in range(3)]
        mx = [max(p[k] for p in mesh.positions) for k in range(3)]

        acc_p = len(accessors)
        accessors.append({"bufferView": bv_p, "componentType": 5126, "count": len(mesh.positions), "type": "VEC3", "min": mn, "max": mx})
        acc_n = len(accessors)
        accessors.append({"bufferView": bv_n, "componentType": 5126, "count": len(mesh.normals), "type": "VEC3"})
        acc_u = len(accessors)
        accessors.append({"bufferView": bv_u, "componentType": 5126, "count": len(mesh.uvs), "type": "VEC2"})
        acc_i = len(accessors)
        accessors.append({"bufferView": bv_i, "componentType": 5125, "count": len(mesh.indices), "type": "SCALAR"})

        gltf_meshes.append({
            "name": mesh.name,
            "primitives": [{
                "attributes": {"POSITION": acc_p, "NORMAL": acc_n, "TEXCOORD_0": acc_u},
                "indices": acc_i,
                "material": max(0, mesh.material_index - 1),
                "mode": 4,
            }],
        })

    gltf_mats: list[dict] = []
    for idx, mat in enumerate(materials):
        em_max = max(mat.emissive)
        entry: dict = {
            "name": f"mat_{idx + 1}",
            "pbrMetallicRoughness": {
                "baseColorFactor": [mat.albedo[0], mat.albedo[1], mat.albedo[2], 1.0],
                "metallicFactor": mat.metallic,
                "roughnessFactor": mat.roughness,
            },
        }
        if em_max > 0.0:
            if em_max > 1.0:
                entry["emissiveFactor"] = [c / em_max for c in mat.emissive]
                entry["extensions"] = {"KHR_materials_emissive_strength": {"emissiveStrength": em_max}}
            else:
                entry["emissiveFactor"] = list(mat.emissive)
        gltf_mats.append(entry)

    gltf_doc = {
        "asset": {"version": "2.0", "generator": "malphas-baker"},
        "extensionsUsed": ["KHR_materials_emissive_strength"],
        "scene": 0,
        "scenes": [{"nodes": list(range(len(meshes)))}],
        "nodes": [{"name": m.name, "mesh": i} for i, m in enumerate(meshes)],
        "meshes": gltf_meshes,
        "materials": gltf_mats,
        "accessors": accessors,
        "bufferViews": buffer_views,
        "buffers": [{"byteLength": len(bin_blob)}],
    }

    json_bytes = json.dumps(gltf_doc, separators=(",", ":")).encode("utf-8")
    json_bytes += b" " * (align_up(len(json_bytes), 4) - len(json_bytes))
    bin_blob.extend(b"\x00" * (align_up(len(bin_blob), 4) - len(bin_blob)))

    total_len = 12 + 8 + len(json_bytes) + 8 + len(bin_blob)
    glb = bytearray()
    glb.extend(struct.pack("<3I", GLB_MAGIC, GLB_VERSION, total_len))
    glb.extend(struct.pack("<2I", len(json_bytes), GLB_CHUNK_JSON))
    glb.extend(json_bytes)
    glb.extend(struct.pack("<2I", len(bin_blob), GLB_CHUNK_BIN))
    glb.extend(bin_blob)

    out_glb.parent.mkdir(parents=True, exist_ok=True)
    out_glb.write_bytes(glb)


def bake_gltf_to_mpak(in_path: Path, out_mpak: Path, normalize_unit: bool = False) -> dict:
    meshes, materials = load_gltf_or_glb(in_path, normalize_unit=normalize_unit)
    if not meshes:
        raise ValueError(f"No triangle meshes found in {in_path}")

    entries: list[tuple[str, int, bytes]] = [
        ("manifest.mbak", MPAK_KIND_MANIFEST, pack_manifest(len(meshes), len(materials))),
        ("materials.mmat", MPAK_KIND_MMAT, pack_mmat(materials)),
    ]
    total_verts = 0
    total_tris = 0
    for idx, mesh in enumerate(meshes):
        entries.append((f"mesh/{idx}.mmesh", MPAK_KIND_MMESH, pack_mmesh(mesh)))
        total_verts += len(mesh.positions)
        total_tris += len(mesh.indices) // 3

    tex_count = 0
    for midx, mat in enumerate(materials[:MAX_GPU_MATERIALS]):
        alb_mtex, nrm_mtex = synthesize_pbr_mtex_pair(midx, mat, size=128)
        entries.append((f"tex/{midx}_albedo.mtex", MPAK_KIND_MTEX, alb_mtex))
        entries.append((f"tex/{midx}_nrm_arm.mtex", MPAK_KIND_MTEX, nrm_mtex))
        tex_count += 2

    total_bytes = write_mpak(entries, out_mpak)
    return {
        "meshes": len(meshes),
        "materials": len(materials),
        "textures": tex_count,
        "vertices": total_verts,
        "triangles": total_tris,
        "bytes": total_bytes,
    }


def inspect_mpak(path: Path) -> int:
    raw = path.read_bytes()
    if len(raw) < MPAK_HEADER_BYTES:
        print(f"error: truncated mpak ({len(raw)} bytes)", file=sys.stderr)
        return 1
    magic, ver, flags, count, _, toc_off, data_off, total_sz, toc_csum, _ = struct.unpack_from("<QIIIIQQQQQ", raw, 0)
    if magic != MPAK_MAGIC or ver != MPAK_VERSION:
        print(f"error: invalid MPAK header (magic=0x{magic:x}, ver={ver})", file=sys.stderr)
        return 1
    toc_len = count * MPAK_TOC_ENTRY_BYTES
    calc_csum = fnv1a_64(raw[toc_off : toc_off + toc_len])
    if calc_csum != toc_csum:
        print(f"error: TOC checksum mismatch (got 0x{calc_csum:x}, expected 0x{toc_csum:x})", file=sys.stderr)
        return 1
    print(f"MPAK OK | {path} | entries={count} total={total_sz}B toc_off={toc_off} csum=0x{toc_csum:016x}")
    for i in range(count):
        ph, off, sz, kind, eflags = struct.unpack_from("<QQQII", raw, toc_off + i * MPAK_TOC_ENTRY_BYTES)
        print(f"  [{i:02d}] hash=0x{ph:016x} off={off} size={sz}B kind={kind} flags={eflags}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Offline glTF 2.0 / GLB baker to MPAK0001 archives.")
    parser.add_argument("--in", dest="in_path", type=Path, help="Input .glb or .gltf asset path")
    parser.add_argument("--out", dest="out_path", type=Path, help="Output .mpak archive path")
    parser.add_argument("--generate-showcase", action="store_true", help="Generate and bake the Sirius Gallery PBR .glb showcase")
    parser.add_argument("--emit-glb", type=Path, default=Path("build/assets/sirius_gallery.glb"), help="Path for generated showcase .glb")
    parser.add_argument("--normalize-unit", action="store_true", help="Normalize imported meshes into [-0.5, 0.5]^3 unit bounds")
    parser.add_argument("--inspect", type=Path, help="Verify and inspect an existing .mpak archive")
    args = parser.parse_args()

    if args.inspect:
        return inspect_mpak(args.inspect)

    if args.generate_showcase:
        out_mpak = args.out_path or Path("build/assets/showcase.mpak")
        write_showcase_glb(args.emit_glb)
        stats = bake_gltf_to_mpak(args.emit_glb, out_mpak, normalize_unit=False)
        print(
            f"PASS BAKER | glb={args.emit_glb} -> mpak={out_mpak} "
            f"meshes={stats['meshes']} mats={stats['materials']} tex={stats['textures']} "
            f"verts={stats['vertices']} tris={stats['triangles']} size={stats['bytes']}B"
        )
        return 0

    if not args.in_path or not args.out_path:
        parser.error("Provide --in <file.glb|.gltf> --out <out.mpak>, --generate-showcase, or --inspect <file.mpak>")

    stats = bake_gltf_to_mpak(args.in_path, args.out_path, normalize_unit=args.normalize_unit)
    print(
        f"PASS BAKER | in={args.in_path} -> mpak={args.out_path} "
        f"meshes={stats['meshes']} mats={stats['materials']} tex={stats['textures']} "
        f"verts={stats['vertices']} tris={stats['triangles']} size={stats['bytes']}B"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
