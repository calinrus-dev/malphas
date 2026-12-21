#!/usr/bin/env python3
"""Offline glTF 2.0 / GLB asset baker producing MPAK0001 archives of 64B-aligned .mmesh & .mmat blobs.

Zero runtime bloat: parses real .glb/.gltf assets offline using Python stdlib only,
computes smooth normals/tangents, builds 64v/124t meshlet clusters, extracts PBR
metallic-roughness + emissive materials, and packs bit-identical MPAK0001 archives
compatible with both packages/vfs/archive.mojo and pal/vk_mesh.c.
"""

from __future__ import annotations

import argparse
import base64
import io
import json
import math
import os
import struct
import sys
import tempfile
import zlib
from dataclasses import dataclass, field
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
MINST_MAGIC = 0x3130303054534E49  # "MINST001"
MSKIN_MAGIC = 0x313030304E494B53  # "MSKIN001"
MANIM_MAGIC = 0x313030304D494E41  # "MANIM001"
MMORP_MAGIC = 0x31303050524F4D4D  # "MMORP001"
ASSET_VERSION = 1

MTEX_FMT_RGBA8_SRGB = 1
MTEX_FMT_RGBA8_UNORM = 2
MTEX_FMT_BC7_SRGB = 3
MTEX_FMT_BC7_UNORM = 4
KTX2_IDENTIFIER = b"\xABKTX 20\xBB\r\n\x1A\n"
VK_FORMAT_RGBA8_UNORM = 37
VK_FORMAT_RGBA8_SRGB = 43
VK_FORMAT_BC7_UNORM_BLOCK = 145
VK_FORMAT_BC7_SRGB_BLOCK = 146
VK_FORMAT_ASTC_4X4_SRGB_BLOCK = 158

MPAK_KIND_MMESH = 1
MPAK_KIND_MMAT = 2
MPAK_KIND_MANIFEST = 3
MPAK_KIND_MTEX = 4
MPAK_KIND_MINST = 5
MPAK_KIND_MAT_FLAGS = 6
MPAK_KIND_MSKIN = 7
MPAK_KIND_MANIM = 8
MPAK_KIND_MMORP = 9
MPAK_KIND_LIGHTS = 10

MAT_FLAG_ALPHA_MASK = 4
MAT_FLAG_DOUBLE_SIDED = 8
MAT_FLAG_ALPHA_BLEND = 16
MAT_FLAG_TRANSMISSION = 64

GLB_MAGIC = 0x46546C67            # "glTF"
GLB_VERSION = 2
GLB_CHUNK_JSON = 0x4E4F534A       # "JSON"
GLB_CHUNK_BIN = 0x004E4942        # "BIN\0"

MAX_MESH_ASSETS = 2048
MAX_ANIMATED_MESHES = 16  # MALPHAS_SKIN_MAX_MESHES in pal/vk_skin.h
MAX_MORPH_TARGETS = 8
MAX_GPU_MATERIALS = 512
MAX_GPU_LIGHTS = 1024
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
TYPE_COUNTS: dict[str, int] = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT2": 4, "MAT3": 9, "MAT4": 16}


@dataclass
class BakedMaterial:
    albedo: tuple[float, float, float]
    roughness: float
    emissive: tuple[float, float, float]
    metallic: float
    albedo_mtex: bytes | None = field(default=None, repr=False)
    nrm_arm_mtex: bytes | None = field(default=None, repr=False)
    albedo_ktx2: bytes | None = field(default=None, repr=False)
    nrm_arm_ktx2: bytes | None = field(default=None, repr=False)
    alpha_mask: bool = False
    double_sided: bool = False
    alpha_cutoff: float = 0.5
    alpha_blend: bool = False
    base_alpha: float = 1.0
    transmission: float = 0.0
    emission_ktx2: bytes | None = field(default=None, repr=False)
    emission_passthrough: bool = False


@dataclass
class BakedInstance:
    world_3x4: tuple[float, ...]  # 12 floats (row-major 3x4)
    mesh_id: int
    material_id: int
    flags: int = 1


@dataclass
class BakedMesh:
    name: str
    positions: list[tuple[float, float, float]]
    normals: list[tuple[float, float, float]]
    uvs: list[tuple[float, float]]
    tangents: list[tuple[float, float, float]]
    indices: list[int]
    material_index: int  # 1-based material ID (matches ECS convention)
    skin_blob: bytes | None = field(default=None, repr=False)
    morph_blob: bytes | None = field(default=None, repr=False)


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
    acc_t = [[0.0, 0.0, 0.0] for _ in positions]
    acc_b = [[0.0, 0.0, 0.0] for _ in positions]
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
        bx = (e2x * du1 - e1x * du2) * inv_det
        by = (e2y * du1 - e1y * du2) * inv_det
        bz = (e2z * du1 - e1z * du2) * inv_det
        for idx in (i0, i1, i2):
            acc_t[idx][0] += tx
            acc_t[idx][1] += ty
            acc_t[idx][2] += tz
            acc_b[idx][0] += bx
            acc_b[idx][1] += by
            acc_b[idx][2] += bz
    out: list[tuple[float, float, float]] = []
    for i, n in enumerate(normals):
        tx, ty, tz = acc_t[i]
        # Gram-Schmidt orthogonalize against normal; encode negative bitangent sign via 0.5x length (0B ABI cost)
        d = tx * n[0] + ty * n[1] + tz * n[2]
        ox, oy, oz = tx - n[0] * d, ty - n[1] * d, tz - n[2] * d
        if ox * ox + oy * oy + oz * oz <= 1e-12:
            out.append(ortho_tangent(n))
        else:
            tn = vec_norm(ox, oy, oz)
            cx = n[1] * tn[2] - n[2] * tn[1]
            cy = n[2] * tn[0] - n[0] * tn[2]
            cz = n[0] * tn[1] - n[1] * tn[0]
            bx, by, bz = acc_b[i]
            scale = 0.5 if (cx * bx + cy * by + cz * bz) < 0.0 else 1.0
            out.append((tn[0] * scale, tn[1] * scale, tn[2] * scale))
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


# MMSH flags are opt-in. The showcase owns its lighting conventions.
MESH_SPHERE_PROXY = 4
MESH_SKYLIGHT = 8
SHOWCASE_MESH_FLAGS = {
    "01_armillary_gyro": MESH_SPHERE_PROXY, "uv_sphere_hi": MESH_SPHERE_PROXY,
    "05_skylight_cove": MESH_SKYLIGHT, "emissive_canopy": MESH_SKYLIGHT,
}


def pack_mmesh(mesh: BakedMesh, flags: int = 0) -> bytes:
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
        flags,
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


def validate_material_count(count: int) -> None:
    if count > MAX_GPU_MATERIALS:
        raise ValueError(f"Scene has {count} materials, exceeding the limit of {MAX_GPU_MATERIALS}")


def pack_mmat(materials: list[BakedMaterial]) -> bytes:
    """Packs GpuMaterial32 table into MMAT0001 binary layout."""
    count = len(materials)
    validate_material_count(count)
    hdr = struct.pack("<QII4I", MMAT_MAGIC, ASSET_VERSION, count, 0, 0, 0, 0)
    assert len(hdr) == 32
    body = bytearray()
    for mat in materials:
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


def pack_mtex(width: int, height: int, fmt: int, mip0_rgba: bytes | bytearray, flags: int = 0) -> bytes:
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
        MTEX_MAGIC, ASSET_VERSION, width, height, mip_count, fmt, flags, len(mip_buf),
        0, 0, 0, 0, 0, 0,
    )
    assert len(hdr) == 64
    return bytes(hdr + mip_buf)


_BC7_W4: tuple[int, ...] = (0, 4, 9, 13, 17, 21, 26, 30, 34, 38, 43, 47, 51, 55, 60, 64)


def encode_bc7_mode6_block(rgba4x4: list[tuple[int, int, int, int]]) -> bytes:
    """Encodes a 4x4 RGBA block into a Khronos-spec 16-byte BC7 Mode 6 block (7.1-bit RGBA + 4-bit idx)."""
    # Bounding-box endpoints along principal luminance-weighted diagonal
    r0 = min(p[0] for p in rgba4x4); r1 = max(p[0] for p in rgba4x4)
    g0 = min(p[1] for p in rgba4x4); g1 = max(p[1] for p in rgba4x4)
    b0 = min(p[2] for p in rgba4x4); b1 = max(p[2] for p in rgba4x4)
    a0 = min(p[3] for p in rgba4x4); a1 = max(p[3] for p in rgba4x4)
    dr = r1 - r0; dg = g1 - g0; db = b1 - b0; da = a1 - a0
    denom = float(dr * dr + dg * dg + db * db + da * da)
    idxs = [0] * 16
    if denom > 1e-6:
        inv_d = 15.0 / denom
        for i, (r, g, b, a) in enumerate(rgba4x4):
            t = ((r - r0) * dr + (g - g0) * dg + (b - b0) * db + (a - a0) * da) * inv_d
            idxs[i] = 0 if t <= 0.0 else (15 if t >= 15.0 else int(t + 0.5))
    # BC7 Mode 6 anchor pixel 0 omits MSB -> ensure idxs[0] < 8 by swapping endpoints if needed
    if idxs[0] >= 8:
        r0, r1 = r1, r0; g0, g1 = g1, g0; b0, b1 = b1, b0; a0, a1 = a1, a0
        idxs = [15 - v for v in idxs]
    p0 = (r0 + g0 + b0 + a0) & 1
    p1 = (r1 + g1 + b1 + a1) & 1
    bits = 0x40  # Mode 6 = 0b1000000 (7 bits)
    pos = 7
    for val in (r0 >> 1, r1 >> 1, g0 >> 1, g1 >> 1, b0 >> 1, b1 >> 1, a0 >> 1, a1 >> 1):
        bits |= (val & 0x7F) << pos
        pos += 7
    bits |= (p0 & 1) << 63
    bits |= (p1 & 1) << 64
    bits |= (idxs[0] & 7) << 65
    pos = 68
    for i in range(1, 16):
        bits |= (idxs[i] & 0xF) << pos
        pos += 4
    return bits.to_bytes(16, "little")


def encode_bc7_mip(width: int, height: int, rgba: bytes | bytearray) -> bytes:
    """Encodes an RGBA8 mip level into tightly packed 16-byte BC7 Mode 6 4x4 blocks."""
    bx_cnt = max(1, (width + 3) >> 2)
    by_cnt = max(1, (height + 3) >> 2)
    out = bytearray(bx_cnt * by_cnt * 16)
    o = 0
    for by in range(by_cnt):
        for bx in range(bx_cnt):
            blk: list[tuple[int, int, int, int]] = []
            for py in range(4):
                sy = min(by * 4 + py, height - 1)
                row = sy * width * 4
                for px in range(4):
                    sx = min(bx * 4 + px, width - 1)
                    p = row + sx * 4
                    blk.append((rgba[p], rgba[p + 1], rgba[p + 2], rgba[p + 3]))
            out[o : o + 16] = encode_bc7_mode6_block(blk)
            o += 16
    return bytes(out)


def pack_ktx2(width: int, height: int, is_srgb: bool, mip0_rgba: bytes | bytearray, compress_bc7: bool = True) -> bytes:
    """Builds a standard Khronos KTX2 container (BC7 Mode 6 or RGBA8) with full mip chain."""
    mips_rgba: list[tuple[int, int, bytes]] = [(width, height, bytes(mip0_rgba))]
    cur = mip0_rgba
    w, h = width, height
    s2l = _SRGB_TO_LIN
    while w > 1 or h > 1:
        nw = max(1, w >> 1); nh = max(1, h >> 1)
        nxt = bytearray(nw * nh * 4)
        stride = w * 4
        for y in range(nh):
            y0 = (y * 2) * stride; y1 = min(y * 2 + 1, h - 1) * stride
            dst_r = y * nw * 4
            for x in range(nw):
                x0 = (x * 2) * 4; x1 = min(x * 2 + 1, w - 1) * 4
                i00, i10, i01, i11 = y0 + x0, y0 + x1, y1 + x0, y1 + x1
                d = dst_r + x * 4
                if is_srgb:
                    nxt[d]     = _lin_to_srgb_u8(0.25 * (s2l[cur[i00]] + s2l[cur[i10]] + s2l[cur[i01]] + s2l[cur[i11]]))
                    nxt[d + 1] = _lin_to_srgb_u8(0.25 * (s2l[cur[i00 + 1]] + s2l[cur[i10 + 1]] + s2l[cur[i01 + 1]] + s2l[cur[i11 + 1]]))
                    nxt[d + 2] = _lin_to_srgb_u8(0.25 * (s2l[cur[i00 + 2]] + s2l[cur[i10 + 2]] + s2l[cur[i01 + 2]] + s2l[cur[i11 + 2]]))
                    nxt[d + 3] = (cur[i00 + 3] + cur[i10 + 3] + cur[i01 + 3] + cur[i11 + 3] + 2) >> 2
                else:
                    for ch in range(4):
                        nxt[d + ch] = (cur[i00 + ch] + cur[i10 + ch] + cur[i01 + ch] + cur[i11 + ch] + 2) >> 2
        mips_rgba.append((nw, nh, bytes(nxt)))
        cur = nxt; w, h = nw, nh

    mip_blobs = [encode_bc7_mip(mw, mh, raw) if compress_bc7 else raw for mw, mh, raw in mips_rgba]
    vk_fmt = (
        (VK_FORMAT_BC7_SRGB_BLOCK if is_srgb else VK_FORMAT_BC7_UNORM_BLOCK)
        if compress_bc7 else (VK_FORMAT_RGBA8_SRGB if is_srgb else VK_FORMAT_RGBA8_UNORM)
    )
    hdr = bytearray(80)
    hdr[0:12] = KTX2_IDENTIFIER
    struct.pack_into(
        "<IIIIIIIIII", hdr, 12,
        vk_fmt, 1 if not compress_bc7 else 1, width, height, 0, 0, 1, len(mip_blobs), 0, 0,
    )
    level_idx_len = len(mip_blobs) * 24
    data_start = align_up(80 + level_idx_len, 16)
    level_idx = bytearray()
    payload = bytearray()
    cur_off = data_start
    for blob in mip_blobs:
        aligned = align_up(cur_off, 16)
        if aligned > cur_off:
            payload.extend(b"\x00" * (aligned - cur_off))
            cur_off = aligned
        level_idx.extend(struct.pack("<QQQ", cur_off, len(blob), len(blob)))
        payload.extend(blob)
        cur_off += len(blob)
    pad_hdr = b"\x00" * (data_start - (80 + level_idx_len))
    return bytes(hdr + level_idx + pad_hdr + payload)


def compress_mpak_zstd(src_mpak: Path, dst_zst: Path) -> tuple[int, int, str]:
    """Compresses an MPAK archive with zstd CLI (or zlib fallback) and returns (raw_sz, cmp_sz, codec)."""
    import shutil as _shutil
    import subprocess as _sp
    raw_sz = src_mpak.stat().st_size
    zstd_bin = _shutil.which("zstd")
    if zstd_bin:
        _sp.run([zstd_bin, "-q", "-f", "-9", str(src_mpak), "-o", str(dst_zst)], check=True)
        return raw_sz, dst_zst.stat().st_size, "zstd"
    # Portable stdlib fallback if zstd CLI is absent
    data = src_mpak.read_bytes()
    cmp_bytes = zlib.compress(data, level=9)
    dst_zst.write_bytes(cmp_bytes)
    return raw_sz, len(cmp_bytes), "zlib"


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

            if mat_idx == 0:
                # Anodized brushed gunmetal titanium (fine horizontal machining grain + subtle metallic sheen)
                streak = _sample_tile_noise(g32, 32, u * 0.25, v * 2.8) * 0.72 + n3 * 0.28
                fine = 0.5 + 0.5 * math.sin(tau * (v * 42.0 + n1 * 0.20))
                mval = 0.91 + 0.14 * streak + 0.04 * fine
                r, g, b = br * mval, bg * mval, bb * mval
                h = 0.65 * streak + 0.35 * fine
                rg = base_rough + (0.045 - 0.065 * streak)
            elif mat_idx == 9:
                # Ultra-smooth liquid-black polished obsidian mirror glass (zero tiles, zero brush streaks!)
                ripple = 0.5 + 0.5 * (fbm - 0.5) * 0.12
                mval = 0.98 + 0.04 * fbm
                r, g, b = br * mval, bg * mval, bb * mval
                h = ripple
                rg = 0.035
            elif mat_idx == 1:
                # Machined satin amber brass with micro-lathe turning marks
                grain = _sample_tile_noise(g32, 32, u * 0.35, v * 3.0)
                turn = 0.5 + 0.5 * math.sin(tau * (v * 28.0 + n2 * 0.18))
                patina = 0.93 + 0.11 * (0.65 * grain + 0.35 * turn)
                r = br * patina
                g = bg * (patina * (0.98 + 0.04 * n1))
                b = bb * (patina * (0.95 + 0.06 * n2))
                h = 0.60 * grain + 0.40 * turn
                rg = base_rough + (0.04 - 0.07 * grain)
            elif mat_idx == 2:
                # Deep polished veined Imperial Emerald Jade stone
                vein = abs(math.sin(tau * (u * 2.0 + v * 1.0 + 0.42 * fbm)))
                vein_mask = vein ** 0.36
                r = br * (0.62 + 0.42 * vein_mask)
                g = bg * (0.68 + 0.36 * vein_mask)
                b = bb * (0.66 + 0.38 * vein_mask)
                h = 0.55 * vein_mask + 0.45 * n2
                rg = base_rough + 0.06 * (1.0 - vein_mask)
            elif mat_idx == 3:
                # Monolithic dark honed architectural black basalt slabs (wide 2x2 subtle joints, zero busy grid!)
                tx = (u * 2.0) % 1.0
                ty = (v * 2.0) % 1.0
                tile_id = int(u * 2.0) * 5 + int(v * 2.0) * 11
                tile_tint = 0.96 + 0.06 * (((tile_id * 37) & 15) / 15.0)
                grout_d = min(min(tx, 1.0 - tx), min(ty, 1.0 - ty))
                grout = 1.0 if grout_d > 0.010 else (grout_d / 0.010)
                strata = 0.5 + 0.5 * math.sin(tau * (v * 3.0 + 0.25 * fbm))
                stone = tile_tint * (0.92 + 0.10 * fbm + 0.04 * strata)
                mix_g = 0.84 + 0.16 * grout
                r = br * stone * mix_g
                g = bg * stone * mix_g
                b = bb * stone * mix_g * 1.02
                h = grout * (0.84 + 0.10 * fbm + 0.06 * strata)
                rg = base_rough + 0.10 * (1.0 - grout) + 0.04 * (0.5 - strata)
            elif mat_idx in (4, 5):
                # Board-formed architectural dark basalt concrete (columns & brise-soleil louvers)
                plank = (u * 6.0) % 1.0
                seam_d = min(plank, 1.0 - plank)
                seam = 1.0 if seam_d > 0.032 else (0.76 + 0.24 * (seam_d / 0.032))
                grain = _sample_tile_noise(g32, 32, u * 2.0, v * 0.5)
                cast = 0.90 + 0.14 * (0.55 * grain + 0.45 * fbm)
                r = br * cast * seam
                g = bg * cast * seam
                b = bb * cast * seam
                h = seam * (0.55 * grain + 0.45 * fbm)
                rg = base_rough + 0.08 * (1.0 - seam) + 0.06 * (0.5 - grain)
            elif mat_idx == 6:
                # Warm fluted ochre Mediterranean travertine stone (organic strata + warm Sirius GI reflector)
                trowel = _sample_tile_noise(g8, 8, u + 0.14 * n1, v + 0.10 * n2)
                strata = 0.5 + 0.5 * math.sin(tau * (v * 9.0 + 0.30 * fbm))
                ashlar_y = (v * 3.0) % 1.0
                sd = min(ashlar_y, 1.0 - ashlar_y)
                seam = 1.0 if sd > 0.015 else (0.86 + 0.14 * (sd / 0.015))
                mottle = (0.91 + 0.12 * trowel + 0.06 * strata) * seam
                r = br * mottle
                g = bg * mottle * (0.98 + 0.03 * strata)
                b = bb * mottle * 0.96
                h = (0.55 * strata + 0.45 * trowel) * seam
                rg = base_rough + 0.08 * (0.5 - strata)
            elif mat_idx == 7:
                # Warm 3000K alabaster skylight diffuser ribs
                rib = 0.5 + 0.5 * math.sin(tau * u * 8.0)
                m = 0.95 + 0.07 * rib
                r, g, b = br * m, bg * m, bb * m
                h = 0.8 * rib + 0.2 * n2
            elif mat_idx == 8:
                # Patinated dark emerald architectural bronze (brushed metal + subtle verdigris veins)
                brush = _sample_tile_noise(g32, 32, u * 0.4, v * 2.2)
                patina_m = max(0.0, (fbm - 0.45) * 1.8)
                r = br * (0.88 + 0.18 * brush) * (1.0 - 0.18 * patina_m)
                g = bg * (0.92 + 0.16 * brush + 0.22 * patina_m)
                b = bb * (0.90 + 0.16 * brush + 0.18 * patina_m)
                h = 0.65 * brush + 0.35 * fbm
                rg = base_rough + 0.22 * patina_m - 0.06 * brush
                mt = max(0.0, base_metal - 0.28 * patina_m)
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
        0.34 if mat_idx == 3 else (
        0.26 if mat_idx in (4, 5, 6) else (
        0.16 if mat_idx in (2, 8) else 0.09))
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
        pack_mtex(size, size, MTEX_FMT_RGBA8_SRGB, albedo_px, flags=1),
        pack_mtex(size, size, MTEX_FMT_RGBA8_UNORM, nrm_px, flags=1),
    )


def write_mpak(entries: list[tuple[str, int, bytes]], out_path: Path) -> int:
    """Writes a bit-identical MPAK0001 archive verified by packages/vfs/archive.mojo and pal/vk_mesh.c."""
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
    tmp_path = out_path.with_name(f".{out_path.name}.tmp.{os.getpid()}")
    tmp_path.write_bytes(out)
    tmp_path.replace(out_path)
    return total_size


# =========================================================================
# Real glTF 2.0 / GLB Importer (Python stdlib only)
# =========================================================================

def triangle_primitives(mesh_index: int, mesh: dict) -> list[dict]:
    primitives = mesh.get("primitives", [])
    for index, primitive in enumerate(primitives):
        mode = primitive.get("mode", 4)
        if mode != 4:
            raise ValueError(
                f"glTF mesh {mesh_index}, primitive {index} has unsupported mode {mode}. "
                "Re-export the primitive as TRIANGLES (mode 4)."
            )
    return primitives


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


def _decode_png_rgba(raw: bytes) -> tuple[int, int, bytearray] | None:
    """Pure Python stdlib 8-bit PNG decoder (Gray, RGB, Palette, GrayAlpha, RGBA; all 5 filters)."""
    if len(raw) < 33 or raw[:8] != b"\x89PNG\r\n\x1a\n":
        return None
    pos = 8
    w = h = bit_depth = color_type = interlace = 0
    palette: bytes = b""
    trns: bytes = b""
    idat = bytearray()
    while pos + 8 <= len(raw):
        clen, ctype = struct.unpack_from(">I4s", raw, pos)
        pos += 8
        cdata = raw[pos : pos + clen]
        pos += clen + 4  # skip CRC
        if ctype == b"IHDR" and clen >= 13:
            w, h, bit_depth, color_type, _comp, _filt, interlace = struct.unpack_from(">IIBBBBB", cdata, 0)
        elif ctype == b"PLTE":
            palette = cdata
        elif ctype == b"tRNS":
            trns = cdata
        elif ctype == b"IDAT":
            idat.extend(cdata)
        elif ctype == b"IEND":
            break
    if w <= 0 or h <= 0 or bit_depth != 8 or interlace != 0:
        return None
    bpp_map = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}
    bpp = bpp_map.get(color_type)
    if bpp is None:
        return None
    try:
        decomp = zlib.decompress(bytes(idat))
    except zlib.error:
        return None
    stride = w * bpp
    if len(decomp) < h * (stride + 1):
        return None

    prev = bytearray(stride)
    recon = bytearray(h * stride)
    src = 0
    for y in range(h):
        ftype = decomp[src]
        src += 1
        row = bytearray(decomp[src : src + stride])
        src += stride
        if ftype == 1:  # Sub
            for i in range(bpp, stride):
                row[i] = (row[i] + row[i - bpp]) & 0xFF
        elif ftype == 2:  # Up
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 0xFF
        elif ftype == 3:  # Average
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                row[i] = (row[i] + ((a + prev[i]) >> 1)) & 0xFF
        elif ftype == 4:  # Paeth
            for i in range(stride):
                a = row[i - bpp] if i >= bpp else 0
                b = prev[i]
                c = prev[i - bpp] if i >= bpp else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else c)
                row[i] = (row[i] + pr) & 0xFF
        recon[y * stride : (y + 1) * stride] = row
        prev = row

    if color_type == 6:
        return w, h, recon
    out = bytearray(w * h * 4)
    if color_type == 2:
        for i in range(w * h):
            s = i * 3
            d = i * 4
            out[d] = recon[s]
            out[d + 1] = recon[s + 1]
            out[d + 2] = recon[s + 2]
            out[d + 3] = 255
    elif color_type == 0:
        for i in range(w * h):
            g = recon[i]
            d = i * 4
            out[d] = out[d + 1] = out[d + 2] = g
            out[d + 3] = 255
    elif color_type == 4:
        for i in range(w * h):
            g = recon[i * 2]
            d = i * 4
            out[d] = out[d + 1] = out[d + 2] = g
            out[d + 3] = recon[i * 2 + 1]
    elif color_type == 3:
        plen = len(palette) // 3
        for i in range(w * h):
            pi = recon[i]
            d = i * 4
            if pi < plen:
                out[d] = palette[pi * 3]
                out[d + 1] = palette[pi * 3 + 1]
                out[d + 2] = palette[pi * 3 + 2]
                out[d + 3] = trns[pi] if pi < len(trns) else 255
            else:
                out[d + 3] = 255
    return w, h, out


def _decode_image_rgba(raw: bytes) -> tuple[int, int, bytearray] | None:
    """Decodes PNG (stdlib) or JPEG/WebP (optional Pillow fallback) into RGBA8."""
    res = _decode_png_rgba(raw)
    if res is not None:
        return res
    try:
        from PIL import Image  # type: ignore
        with Image.open(io.BytesIO(raw)) as im:
            im = im.convert("RGBA")
            return im.width, im.height, bytearray(im.tobytes())
    except Exception:
        return None


def _nearest_pot(n: int, max_dim: int) -> int:
    p = 1
    while p < n and p < max_dim:
        p <<= 1
    return min(p, max_dim)


def _resize_rgba(w: int, h: int, rgba: bytearray, nw: int, nh: int) -> bytearray:
    if w == nw and h == nh:
        return rgba
    out = bytearray(nw * nh * 4)
    sx = float(w) / float(nw)
    sy = float(h) / float(nh)
    for y in range(nh):
        fy = (y + 0.5) * sy - 0.5
        y0 = max(0, min(h - 1, int(math.floor(fy))))
        y1 = min(h - 1, y0 + 1)
        ty = max(0.0, min(1.0, fy - y0))
        r0 = y0 * w * 4
        r1 = y1 * w * 4
        dst_r = y * nw * 4
        for x in range(nw):
            fx = (x + 0.5) * sx - 0.5
            x0 = max(0, min(w - 1, int(math.floor(fx))))
            x1 = min(w - 1, x0 + 1)
            tx = max(0.0, min(1.0, fx - x0))
            i00 = r0 + x0 * 4
            i10 = r0 + x1 * 4
            i01 = r1 + x0 * 4
            i11 = r1 + x1 * 4
            d = dst_r + x * 4
            w00 = (1.0 - tx) * (1.0 - ty)
            w10 = tx * (1.0 - ty)
            w01 = (1.0 - tx) * ty
            w11 = tx * ty
            for c in range(4):
                v = rgba[i00 + c] * w00 + rgba[i10 + c] * w10 + rgba[i01 + c] * w01 + rgba[i11 + c] * w11
                out[d + c] = int(v + 0.5)
    return out


def _read_gltf_images(
    gltf: dict, buffers: list[bytes], base_dir: Path
) -> tuple[list[tuple[int, int, bytearray] | None], list[bytes | None]]:
    decoded: list[tuple[int, int, bytearray] | None] = []
    ktx2_raw: list[bytes | None] = []
    for img in gltf.get("images", []):
        raw_bytes: bytes | None = None
        if "bufferView" in img:
            bv = gltf["bufferViews"][int(img["bufferView"])]
            buf = buffers[int(bv["buffer"])]
            off = int(bv.get("byteOffset", 0))
            ln = int(bv["byteLength"])
            raw_bytes = buf[off : off + ln]
        elif "uri" in img:
            uri = str(img["uri"])
            if uri.startswith("data:"):
                _, b64 = uri.split(",", 1)
                raw_bytes = base64.b64decode(b64)
            else:
                p = base_dir / uri
                if p.is_file():
                    raw_bytes = p.read_bytes()
        if raw_bytes and len(raw_bytes) >= 80 and raw_bytes[:12] == KTX2_IDENTIFIER:
            decoded.append(None)
            ktx2_raw.append(raw_bytes)
        else:
            decoded.append(_decode_image_rgba(raw_bytes) if raw_bytes else None)
            ktx2_raw.append(None)
    return decoded, ktx2_raw


def _mat4_ident() -> list[float]:
    return [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0]


def _mat4_mul(a: list[float], b: list[float]) -> list[float]:
    """Column-major 4x4 matrix multiply (glTF 2.0 convention)."""
    out = [0.0] * 16
    for c in range(4):
        c4 = c * 4
        b0, b1, b2, b3 = b[c4], b[c4 + 1], b[c4 + 2], b[c4 + 3]
        for r in range(4):
            out[c4 + r] = a[r] * b0 + a[4 + r] * b1 + a[8 + r] * b2 + a[12 + r] * b3
    return out


def _mat4_from_node(node: dict) -> list[float]:
    if "matrix" in node:
        return [float(v) for v in node["matrix"]]
    t = node.get("translation", [0.0, 0.0, 0.0])
    q = node.get("rotation", [0.0, 0.0, 0.0, 1.0])
    s = node.get("scale", [1.0, 1.0, 1.0])
    qx, qy, qz, qw = float(q[0]), float(q[1]), float(q[2]), float(q[3])
    sx, sy, sz = float(s[0]), float(s[1]), float(s[2])
    xx, yy, zz = qx * qx, qy * qy, qz * qz
    xy, xz, yz = qx * qy, qx * qz, qy * qz
    wx, wy, wz = qw * qx, qw * qy, qw * qz
    return [
        (1.0 - 2.0 * (yy + zz)) * sx, (2.0 * (xy + wz)) * sx, (2.0 * (xz - wy)) * sx, 0.0,
        (2.0 * (xy - wz)) * sy, (1.0 - 2.0 * (xx + zz)) * sy, (2.0 * (yz + wx)) * sy, 0.0,
        (2.0 * (xz + wy)) * sz, (2.0 * (yz - wx)) * sz, (1.0 - 2.0 * (xx + yy)) * sz, 0.0,
        float(t[0]), float(t[1]), float(t[2]), 1.0,
    ]


def _mat4_pos(m: list[float], p: tuple[float, float, float]) -> tuple[float, float, float]:
    x, y, z = p
    return (
        m[0] * x + m[4] * y + m[8] * z + m[12],
        m[1] * x + m[5] * y + m[9] * z + m[13],
        m[2] * x + m[6] * y + m[10] * z + m[14],
    )


def _mat4_vector(m: list[float], d: tuple[float, float, float]) -> tuple[float, float, float]:
    x, y, z = d
    return (
        m[0] * x + m[4] * y + m[8] * z,
        m[1] * x + m[5] * y + m[9] * z,
        m[2] * x + m[6] * y + m[10] * z,
    )


def _mat4_normal_cofactor(m: list[float], n: tuple[float, float, float], det_sign: float) -> tuple[float, float, float]:
    c0 = (m[0], m[1], m[2])
    c1 = (m[4], m[5], m[6])
    c2 = (m[8], m[9], m[10])
    r0 = (c1[1] * c2[2] - c1[2] * c2[1], c1[2] * c2[0] - c1[0] * c2[2], c1[0] * c2[1] - c1[1] * c2[0])
    r1 = (c2[1] * c0[2] - c2[2] * c0[1], c2[2] * c0[0] - c2[0] * c0[2], c2[0] * c0[1] - c2[1] * c0[0])
    r2 = (c0[1] * c1[2] - c0[2] * c1[1], c0[2] * c1[0] - c0[0] * c1[2], c0[0] * c1[1] - c0[1] * c1[0])
    n = (n[0] * det_sign, n[1] * det_sign, n[2] * det_sign)
    return (
        r0[0] * n[0] + r1[0] * n[1] + r2[0] * n[2],
        r0[1] * n[0] + r1[1] * n[1] + r2[1] * n[2],
        r0[2] * n[0] + r1[2] * n[1] + r2[2] * n[2],
    )


def _is_identity_mat4(m: list[float]) -> bool:
    ident = _mat4_ident()
    return all(abs(m[i] - ident[i]) <= 1e-6 for i in range(16))


def _mat4_to_row3x4(m: list[float]) -> tuple[float, ...]:
    return (
        m[0], m[4], m[8], m[12],
        m[1], m[5], m[9], m[13],
        m[2], m[6], m[10], m[14],
    )


def _decode_joint_keys(
    gltf: dict, buffers: list[bytes], samp: dict, rotation: bool, label: str,
) -> tuple[list[tuple[float, ...]], list[tuple[float, ...]]]:
    mode = samp.get("interpolation", "LINEAR")
    if mode != "LINEAR":
        raise ValueError(f"{label} uses unsupported interpolation {mode!r}. Export LINEAR keys.")
    src, dst = samp.get("input", -1), samp.get("output", -1)
    accessors = gltf["accessors"]
    if any(not isinstance(i, int) or not 0 <= i < len(accessors) for i in (src, dst)):
        raise ValueError(f"{label} has an invalid accessor index")
    times, values = accessors[src], accessors[dst]
    if "sparse" in times or "sparse" in values:
        raise ValueError(f"{label} uses unsupported sparse animation data")
    if times["type"] != "SCALAR" or times["componentType"] != 5126:
        raise ValueError(f"{label} requires scalar float times")
    shape = "VEC4" if rotation else "VEC3"
    packed = rotation and values.get("normalized") and values["componentType"] in (5120, 5121, 5122, 5123)
    if values["type"] != shape or (values["componentType"] != 5126 and not packed):
        raise ValueError(f"{label} requires {shape} values with a valid component type")
    if times["count"] < 1 or times["count"] != values["count"]:
        raise ValueError(f"{label} requires one value per key and at least one key")
    return _decode_accessor(gltf, buffers, src), _decode_accessor(gltf, buffers, dst)


def _pack_light(light: dict, world: list[float], center: tuple[float, ...], extent: float) -> bytes:
    """Static KHR_lights_punctual node in the renderer's GpuLight64 layout."""
    if not isinstance(light, dict) or not isinstance(light.get("type"), str):
        raise ValueError("Invalid punctual light definition")
    kind = {"directional": 0, "point": 1, "spot": 2}.get(light["type"])
    if kind is None:
        raise ValueError("Invalid punctual light type")

    def scalar(value: float) -> float:
        if type(value) not in (int, float) or not 0 <= value <= 3.402823466e38:
            raise ValueError("Invalid punctual light value")
        return float(value)

    color = light.get("color", [1, 1, 1])
    if not isinstance(color, list) or len(color) != 3 or any(scalar(c) > 1 for c in color):
        raise ValueError("Invalid punctual light color")
    power = scalar(light.get("intensity", 1))
    # No finite cutoff unless authored. Node scale affects position, never photometric properties.
    radius = 3.402823466e38
    if "range" in light:
        radius = scalar(light["range"]) / extent
        if radius <= 0 or kind == 0:
            raise ValueError("Invalid punctual light range")
    spot = light.get("spot", {})
    if not isinstance(spot, dict) or ("spot" in light and kind != 2):
        raise ValueError("Invalid spot light parameters")
    inner = scalar(spot.get("innerConeAngle", 0))
    outer = scalar(spot.get("outerConeAngle", math.pi / 4))
    if not inner < outer <= math.pi / 2:
        raise ValueError("Invalid spot light angles")
    pos = [(world[i+12] - center[i]) / extent for i in range(3)]
    axis = [-v for v in world[8:11]]
    length = math.hypot(*axis)
    if kind != 1 and not 0 < length < math.inf:
        raise ValueError("Invalid punctual light direction")
    direction = (0, 0, -1) if kind == 1 else tuple(v / length for v in axis)
    if not all(abs(x) <= 3.402823466e38 for x in pos) or radius > 3.402823466e38:
        raise ValueError("Invalid punctual light position")
    # Preserve dark nodes without spending the limited shadow budget on them.
    flags = 3 if power and any(color) else 0
    return struct.pack("<13fIIf", *pos, radius, *color, power, *direction, math.cos(inner),
                       math.cos(outer), kind, flags, 0)


def require_mesh_slot(mesh_count: int, *, instanced: bool) -> None:
    if mesh_count >= MAX_MESH_ASSETS:
        hint = "Split the scene" if instanced else "Use --instanced for repeated geometry or split the scene"
        raise ValueError(f"MPAK mesh limit of {MAX_MESH_ASSETS} exceeded. {hint}.")


def _normalize_scene(meshes: list[BakedMesh], instances: list[BakedInstance]) -> tuple[tuple[float, ...], float]:
    """Fit the world-space base geometry and return the same transform for punctual lights."""
    def world_positions():
        if not instances:
            for mesh in meshes:
                yield from mesh.positions
        # A rotated local bounding box can overestimate the bounds of the actual vertices.
        for inst in instances:
            m = inst.world_3x4
            for x, y, z in meshes[inst.mesh_id].positions:
                yield (m[0] * x + m[1] * y + m[2] * z + m[3],
                       m[4] * x + m[5] * y + m[6] * z + m[7],
                       m[8] * x + m[9] * y + m[10] * z + m[11])

    mn, mx = [math.inf] * 3, [-math.inf] * 3
    for p in world_positions():
        for k in range(3):
            if p[k] < mn[k]:
                mn[k] = p[k]
            if p[k] > mx[k]:
                mx[k] = p[k]
    if mn[0] == math.inf:
        return (0.0, 0.0, 0.0), 1.0
    center = tuple((mn[k] + mx[k]) * 0.5 for k in range(3))
    extent = max(mx[0] - mn[0], mx[1] - mn[1], mx[2] - mn[2], 1e-5)
    if instances:
        for inst in instances:
            world = list(inst.world_3x4)
            for axis, offset in enumerate(center):
                world[4 * axis + 3] -= offset
            inst.world_3x4 = tuple(v / extent for v in world)
    else:
        cx, cy, cz = center
        for mesh in meshes:
            mesh.positions = [((x - cx) / extent, (y - cy) / extent, (z - cz) / extent) for x, y, z in mesh.positions]
    return center, extent


def _gltf_default_material() -> BakedMaterial:
    """glTF 2.0 spec default material (baseColor=1, metallic=1, roughness=1, emissive=0)."""
    return BakedMaterial((1.0, 1.0, 1.0), 1.0, (0.0, 0.0, 0.0), 1.0)


def _collect_material_texcoords(mat_index: int, mdesc: dict, pbr: dict, trans_ext: dict) -> tuple[set[int], bool]:
    """Collects all texCoord sets referenced by a glTF material and whether any selector was explicit."""
    sets: set[int] = set()
    explicit = False
    tex_infos = (
        pbr.get("baseColorTexture"),
        pbr.get("metallicRoughnessTexture"),
        mdesc.get("normalTexture"),
        mdesc.get("occlusionTexture"),
        mdesc.get("emissiveTexture"),
        trans_ext.get("transmissionTexture") if isinstance(trans_ext, dict) else None,
    )
    for info in tex_infos:
        if not isinstance(info, dict) or "index" not in info:
            continue
        raw_tc = info.get("texCoord")
        if raw_tc is not None:
            if isinstance(raw_tc, bool) or not isinstance(raw_tc, int) or raw_tc < 0:
                raise ValueError(f"Material {mat_index} specifies invalid texCoord {raw_tc!r}")
            sets.add(raw_tc)
            explicit = True
        else:
            sets.add(0)
    return sets, explicit


def load_gltf_or_glb_instanced(
    path: Path, normalize_unit: bool = False, max_tex_size: int = 256, instanced: bool = False,
    *, lights_out: list[bytes] | None = None,
) -> tuple[list[BakedMesh], list[BakedMaterial], list[BakedInstance], list[bytes]]:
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

    mats_desc = gltf.get("materials", [])
    validate_material_count(len(mats_desc))
    buffers = _read_gltf_buffers(gltf, path.parent, glb_bin)
    images, images_ktx2 = _read_gltf_images(gltf, buffers, path.parent)
    textures = gltf.get("textures", [])

    def resolve_tex_source(tex_info: dict | None) -> int | None:
        if not tex_info or "index" not in tex_info:
            return None
        tidx = int(tex_info["index"])
        if tidx < 0 or tidx >= len(textures):
            return None
        tdesc = textures[tidx]
        sidx = tdesc.get("extensions", {}).get("KHR_texture_basisu", {}).get("source")
        if sidx is None:
            sidx = tdesc.get("source")
        if sidx is None or int(sidx) < 0 or int(sidx) >= len(images):
            return None
        return int(sidx)

    def resolve_tex_image(tex_info: dict | None) -> tuple[int, int, bytearray] | None:
        sidx = resolve_tex_source(tex_info)
        return images[sidx] if sidx is not None else None

    def resolve_tex_ktx2(tex_info: dict | None) -> bytes | None:
        sidx = resolve_tex_source(tex_info)
        return images_ktx2[sidx] if sidx is not None else None

    materials: list[BakedMaterial] = []
    mat_texcoord_reqs: list[tuple[set[int], bool]] = []
    for midx_src, mdesc in enumerate(mats_desc):
        pbr = mdesc.get("pbrMetallicRoughness", {})
        bc = pbr.get("baseColorFactor", [1.0, 1.0, 1.0, 1.0])
        # glTF 2.0 spec Section 5.22: roughnessFactor and metallicFactor both default to 1.0
        rough_raw = pbr.get("roughnessFactor")
        metal_raw = pbr.get("metallicFactor")
        rough = 1.0 if rough_raw is None else float(rough_raw)
        metal = 1.0 if metal_raw is None else float(metal_raw)
        em = mdesc.get("emissiveFactor", [0.0, 0.0, 0.0])
        em_info = mdesc.get("emissiveTexture")
        em_map = resolve_tex_ktx2(em_info)
        passthrough = em_map is not None
        if em_info is not None:
            if em_info.get("texCoord", 0) != 0 or "KHR_texture_transform" in em_info.get("extensions", {}):
                raise ValueError("Emission requires untransformed TEXCOORD_0")
            if em_map is not None:
                formats = (VK_FORMAT_RGBA8_SRGB, VK_FORMAT_BC7_SRGB_BLOCK, VK_FORMAT_ASTC_4X4_SRGB_BLOCK)
                if len(em_map) < 104 or struct.unpack_from("<I", em_map, 12)[0] not in formats or any(em_map[44:48]):
                    raise ValueError("Emission requires native sRGB KTX2 without supercompression")
            else:
                img = resolve_tex_image(em_info)
                if img is None:
                    raise ValueError("Missing or unsupported emission image")
                iw, ih, rgba = img
                tw, th = _nearest_pot(iw, max_tex_size), _nearest_pot(ih, max_tex_size)
                rgba = bytearray(rgba)  # This image can also supply base alpha.
                rgba[3::4] = b"\xff" * (iw * ih)
                px = _resize_rgba(iw, ih, rgba, tw, th)
                em_map = pack_ktx2(tw, th, True, px, compress_bc7=False)
        em_ext = mdesc.get("extensions", {}).get("KHR_materials_emissive_strength", {})
        em_str = float(em_ext.get("emissiveStrength", 1.0))
        alpha_mode = str(mdesc.get("alphaMode", "OPAQUE")).upper()
        alpha_mask = alpha_mode == "MASK"
        alpha_cutoff = max(0.0, min(1.0, float(mdesc.get("alphaCutoff", 0.5))))
        double_sided = bool(mdesc.get("doubleSided", False))
        trans_ext = mdesc.get("extensions", {}).get("KHR_materials_transmission", {})
        trans_factor = float(trans_ext.get("transmissionFactor", 0.0))
        base_alpha = max(0.0, min(1.0, float(bc[3]) if len(bc) >= 4 else 1.0))
        alpha_blend = alpha_mode == "BLEND"
        if not (alpha_blend or alpha_mask):
            base_alpha = 1.0

        albedo_mtex: bytes | None = None
        albedo_ktx2 = resolve_tex_ktx2(pbr.get("baseColorTexture"))
        bc_img = None if albedo_ktx2 is not None else resolve_tex_image(pbr.get("baseColorTexture"))
        if bc_img is not None:
            iw, ih, irgba = bc_img
            tw, th = _nearest_pot(iw, max_tex_size), _nearest_pot(ih, max_tex_size)
            px = _resize_rgba(iw, ih, irgba, tw, th)
            fr, fg, fb = float(bc[0]), float(bc[1]), float(bc[2])
            if (fr, fg, fb) != (1.0, 1.0, 1.0):
                # A no-op resize returns the decoded image shared by other materials.
                if px is irgba:
                    px = px.copy()
                s2l = _SRGB_TO_LIN
                for i in range(0, len(px), 4):
                    px[i] = _lin_to_srgb_u8(s2l[px[i]] * fr)
                    px[i + 1] = _lin_to_srgb_u8(s2l[px[i + 1]] * fg)
                    px[i + 2] = _lin_to_srgb_u8(s2l[px[i + 2]] * fb)
            albedo_mtex = pack_mtex(tw, th, MTEX_FMT_RGBA8_SRGB, px)

        nrm_arm_mtex: bytes | None = None
        nrm_info = mdesc.get("normalTexture")
        nrm_arm_ktx2 = resolve_tex_ktx2(nrm_info)
        nrm_img = None if nrm_arm_ktx2 is not None else resolve_tex_image(nrm_info)
        mr_img = None if nrm_arm_ktx2 is not None else resolve_tex_image(pbr.get("metallicRoughnessTexture"))
        if nrm_img is not None or mr_img is not None:
            ref_w = max(nrm_img[0] if nrm_img else 1, mr_img[0] if mr_img else 1)
            ref_h = max(nrm_img[1] if nrm_img else 1, mr_img[1] if mr_img else 1)
            tw, th = _nearest_pot(ref_w, max_tex_size), _nearest_pot(ref_h, max_tex_size)
            nrm_px = _resize_rgba(nrm_img[0], nrm_img[1], nrm_img[2], tw, th) if nrm_img else None
            mr_px = _resize_rgba(mr_img[0], mr_img[1], mr_img[2], tw, th) if mr_img else None
            nscale = float(nrm_info.get("scale", 1.0)) if nrm_info else 1.0
            out_na = bytearray(tw * th * 4)
            def_r = _clamp_u8(max(0.06, min(0.98, rough)))
            def_m = _clamp_u8(max(0.0, min(1.0, metal)))
            for i in range(0, tw * th * 4, 4):
                if nrm_px is not None:
                    nx = ((nrm_px[i] / 255.0) * 2.0 - 1.0) * nscale
                    ny = ((nrm_px[i + 1] / 255.0) * 2.0 - 1.0) * nscale
                    out_na[i] = _clamp_u8(nx * 0.5 + 0.5)
                    out_na[i + 1] = _clamp_u8(ny * 0.5 + 0.5)
                else:
                    out_na[i] = 128
                    out_na[i + 1] = 128
                if mr_px is not None:
                    # glTF 2.0 spec: metallicRoughnessTexture G = roughness, B = metallic
                    out_na[i + 2] = _clamp_u8(max(0.06, min(0.98, (mr_px[i + 1] / 255.0) * rough)))
                    out_na[i + 3] = _clamp_u8(max(0.0, min(1.0, (mr_px[i + 2] / 255.0) * metal)))
                else:
                    out_na[i + 2] = def_r
                    out_na[i + 3] = def_m
            nrm_arm_mtex = pack_mtex(tw, th, MTEX_FMT_RGBA8_UNORM, out_na)

        materials.append(
            BakedMaterial(
                albedo=(float(bc[0]), float(bc[1]), float(bc[2])),
                roughness=rough,
                emissive=(float(em[0]) * em_str, float(em[1]) * em_str, float(em[2]) * em_str),
                metallic=metal,
                emission_ktx2=em_map,
                emission_passthrough=passthrough,
                albedo_mtex=albedo_mtex,
                nrm_arm_mtex=nrm_arm_mtex,
                albedo_ktx2=albedo_ktx2,
                nrm_arm_ktx2=nrm_arm_ktx2,
                alpha_mask=alpha_mask,
                double_sided=double_sided,
                alpha_cutoff=alpha_cutoff,
                alpha_blend=alpha_blend,
                base_alpha=base_alpha,
                transmission=max(0.0, min(1.0, trans_factor)),
            )
        )
        mat_texcoord_reqs.append(_collect_material_texcoords(midx_src, mdesc, pbr, trans_ext))
    default_mat_idx: int | None = None
    if not materials:
        materials.append(_gltf_default_material())
        mat_texcoord_reqs.append((set(), False))
        default_mat_idx = 1

    node_instances: list[tuple[int, list[float], str, int, list[float] | None]] = []
    light_nodes: list[tuple[dict, list[float]]] = []
    punctual = gltf.get("extensions", {}).get("KHR_lights_punctual", {})
    light_defs = punctual.get("lights", []) if isinstance(punctual, dict) else None
    if not isinstance(light_defs, list):
        raise ValueError("Invalid KHR_lights_punctual definitions")
    gltf_nodes = gltf.get("nodes", [])
    gltf_scenes = gltf.get("scenes", [])
    if gltf_nodes:
        roots: list[int] = []
        if gltf_scenes:
            sc_idx = int(gltf.get("scene", 0))
            roots = [int(r) for r in gltf_scenes[sc_idx].get("nodes", [])]
        else:
            child_set = {int(c) for n in gltf_nodes for c in n.get("children", [])}
            roots = [i for i in range(len(gltf_nodes)) if i not in child_set]

        def visit(nidx: int, parent_m: list[float]) -> None:
            node = gltf_nodes[nidx]
            world_m = _mat4_mul(parent_m, _mat4_from_node(node))
            extensions = node.get("extensions", {})
            if lights_out is not None and "KHR_lights_punctual" in extensions:
                binding = extensions["KHR_lights_punctual"]
                ref = binding.get("light") if isinstance(binding, dict) else None
                if type(ref) is not int or not 0 <= ref < len(light_defs):
                    raise ValueError(f"Invalid punctual light reference at node {nidx}")
                if len(light_nodes) >= MAX_GPU_LIGHTS:
                    raise ValueError(f"Scene exceeds the {MAX_GPU_LIGHTS} punctual light limit")
                light_nodes.append((light_defs[ref], world_m))
            if "mesh" in node:
                s_idx = int(node["skin"]) if "skin" in node else -1
                node_instances.append((int(node["mesh"]), world_m, str(node.get("name", f"node_{nidx}")),
                                       s_idx, node.get("weights")))
            for ch in node.get("children", []):
                visit(int(ch), world_m)

        for ridx in roots:
            visit(ridx, _mat4_ident())

    if not node_instances and not gltf_scenes:
        for mi, mdesc in enumerate(gltf.get("meshes", [])):
            node_instances.append((mi, _mat4_ident(), str(mdesc.get("name", f"mesh_{mi}")), -1, None))

    gltf_skins = gltf.get("skins", [])
    gltf_anims = gltf.get("animations", [])
    primary_skin_joints: list[int] = []

    def _pack_skin_blob(mesh_idx: int, s_idx: int, joints_raw: list[tuple[float, ...]], weights_raw: list[tuple[float, ...]]) -> bytes | None:
        if s_idx < 0 or s_idx >= len(gltf_skins):
            return None
        skin = gltf_skins[s_idx]
        j_nodes = [int(j) for j in skin.get("joints", [])][:256]
        if not j_nodes:
            return None
        if not primary_skin_joints:
            primary_skin_joints.extend(j_nodes)
        node_to_joint = {nid: j for j, nid in enumerate(j_nodes)}
        parents = [-1] * len(j_nodes)
        for j, nid in enumerate(j_nodes):
            if 0 <= nid < len(gltf_nodes):
                for ch in gltf_nodes[nid].get("children", []):
                    cj = node_to_joint.get(int(ch))
                    if cj is not None:
                        parents[cj] = j
        inv_binds: list[float] = []
        if "inverseBindMatrices" in skin:
            ibm_raw = _decode_accessor(gltf, buffers, int(skin["inverseBindMatrices"]))
            for j in range(len(j_nodes)):
                m = list(ibm_raw[j]) if j < len(ibm_raw) else _mat4_ident()
                inv_binds.extend(_mat4_to_row3x4(m))
        else:
            for _ in j_nodes:
                inv_binds.extend([1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0])
        bind_trs: list[float] = []
        for nid in j_nodes:
            nd = gltf_nodes[nid] if 0 <= nid < len(gltf_nodes) else {}
            t = nd.get("translation", [0.0, 0.0, 0.0])
            r = nd.get("rotation", [0.0, 0.0, 0.0, 1.0])
            s = nd.get("scale", [1.0, 1.0, 1.0])
            bind_trs.extend([float(t[0]), float(t[1]), float(t[2]),
                             float(r[0]), float(r[1]), float(r[2]), float(r[3]),
                             float(s[0]), float(s[1]), float(s[2])])
        vcount = min(len(joints_raw), len(weights_raw))
        buf = bytearray(struct.pack("<Q6I", MSKIN_MAGIC, ASSET_VERSION, mesh_idx, len(j_nodes), vcount, 0, 0))
        buf.extend(struct.pack(f"<{len(parents)}i", *parents))
        buf.extend(struct.pack(f"<{len(inv_binds)}f", *inv_binds))
        buf.extend(struct.pack(f"<{len(bind_trs)}f", *bind_trs))
        for k in range(vcount):
            jr = joints_raw[k]
            wr = weights_raw[k]
            j4 = [max(0, min(len(j_nodes) - 1, int(jr[c]))) if c < len(jr) else 0 for c in range(4)]
            w4 = [max(0.0, min(1.0, float(wr[c]))) if c < len(wr) else 0.0 for c in range(4)]
            wsum = sum(w4)
            if wsum > 1e-6:
                w4 = [x / wsum for x in w4]
            else:
                w4 = [1.0, 0.0, 0.0, 0.0]
            wu = [max(0, min(65535, int(round(x * 65535.0)))) for x in w4]
            buf.extend(struct.pack("<8H", *j4, *wu))
        return bytes(buf)

    gltf_meshes = gltf.get("meshes", [])
    meshes: list[BakedMesh] = []
    instances: list[BakedInstance] = []
    unique_map: dict[tuple[int, int, tuple[float, ...]], tuple[int, int]] = {}
    animated_meshes = 0
    morphs = []

    for mi, world_m, label, s_idx, node_weights in node_instances:
        if mi < 0 or mi >= len(gltf_meshes):
            continue
        mdesc = gltf_meshes[mi]
        defaults = node_weights if node_weights is not None else mdesc.get("weights", [])
        mname = str(mdesc.get("name", label))
        apply_xf = (not instanced) and (not _is_identity_mat4(world_m))
        det_flip = 1.0
        if apply_xf:
            m = world_m
            det = (m[0] * (m[5] * m[10] - m[6] * m[9])
                   - m[4] * (m[1] * m[10] - m[2] * m[9])
                   + m[8] * (m[1] * m[6] - m[2] * m[5]))
            if det < 0:
                det_flip = -1.0
        for pi, prim in enumerate(triangle_primitives(mi, mdesc)):
            targets = prim.get("targets", [])
            if len(targets) > MAX_MORPH_TARGETS:
                raise ValueError(f"Mesh {mi}, primitive {pi} exceeds the {MAX_MORPH_TARGETS} morph target limit")
            weights = tuple(float(defaults[t]) if t < len(defaults) else 0.0 for t in range(len(targets)))
            # MMORP stores weights per mesh, so only identical defaults can share a vertex buffer.
            key = (mi, pi, weights)
            if instanced and key in unique_map:
                uid, u_mat = unique_map[key]
                instances.append(BakedInstance(_mat4_to_row3x4(world_m), uid, u_mat, 1))
                continue
            attrs = prim.get("attributes", {})
            if "POSITION" not in attrs:
                continue
            require_mesh_slot(len(meshes), instanced=instanced)
            pos_raw = _decode_accessor(gltf, buffers, int(attrs["POSITION"]))
            positions = [(p[0], p[1], p[2]) for p in pos_raw]
            if apply_xf:
                positions = [_mat4_pos(world_m, p) for p in positions]

            if "indices" in prim:
                idx_raw = _decode_accessor(gltf, buffers, int(prim["indices"]))
                indices = [int(v[0]) for v in idx_raw]
            else:
                indices = list(range(len(positions)))

            if det_flip < 0:
                # A flattened mirror no longer has an instance transform to correct winding.
                for i in range(0, len(indices) - 2, 3):
                    indices[i + 1], indices[i + 2] = indices[i + 2], indices[i + 1]

            if "NORMAL" in attrs:
                nrm_raw = _decode_accessor(gltf, buffers, int(attrs["NORMAL"]))
                if apply_xf:
                    nrm_raw = [_mat4_normal_cofactor(world_m, n, det_flip) for n in nrm_raw]
                normals = [vec_norm(*n) for n in nrm_raw]
            else:
                normals = compute_smooth_normals(positions, indices)

            raw_mat = prim.get("material")
            if raw_mat is None:
                if default_mat_idx is None:
                    validate_material_count(len(materials) + 1)
                    materials.append(_gltf_default_material())
                    mat_texcoord_reqs.append((set(), False))
                    default_mat_idx = len(materials)
                mat_idx = default_mat_idx
            else:
                mat_slot = int(raw_mat)
                if mat_slot < 0 or mat_slot >= len(mats_desc):
                    raise ValueError(f"Mesh {mi}, primitive {pi} references out-of-range material {mat_slot}")
                mat_idx = mat_slot + 1

            tc_sets, explicit_tc = mat_texcoord_reqs[mat_idx - 1]
            if len(tc_sets) > 1:
                names = ", ".join(f"TEXCOORD_{t}" for t in sorted(tc_sets))
                raise ValueError(
                    f"Mesh {mi}, primitive {pi} (material {mat_idx - 1}) selects multiple texture coordinate sets "
                    f"({names}); Malphas packs one UV set per primitive."
                )
            want_tc = next(iter(tc_sets)) if tc_sets else 0
            uv_attr = f"TEXCOORD_{want_tc}"
            if uv_attr in attrs:
                uv_raw = _decode_accessor(gltf, buffers, int(attrs[uv_attr]))
                uvs = [(u[0], u[1]) for u in uv_raw]
            elif want_tc != 0 or explicit_tc:
                raise ValueError(
                    f"Mesh {mi}, primitive {pi} (material {mat_idx - 1}) requests missing attribute {uv_attr}."
                )
            elif 0 < mat_idx <= len(materials) and materials[mat_idx - 1].emission_ktx2:
                raise ValueError("Emission texture requires TEXCOORD_0 on its primitive")
            else:
                uvs = [(p[0] + 0.5, p[2] + 0.5) for p in positions]

            if "TANGENT" in attrs:
                tan_raw = _decode_accessor(gltf, buffers, int(attrs["TANGENT"]))
                tangents = []
                for t in tan_raw:
                    td = vec_norm(*_mat4_vector(world_m, t[:3])) if apply_xf else vec_norm(*t[:3])
                    tw = (float(t[3]) if len(t) >= 4 else 1.0) * det_flip
                    sc = 0.5 if tw < 0.0 else 1.0
                    tangents.append((td[0] * sc, td[1] * sc, td[2] * sc))
            else:
                tangents = compute_tangents(positions, normals, uvs, indices)

            sub_name = mname if pi == 0 else f"{mname}_{pi}"
            new_id = len(meshes)
            skin_blob: bytes | None = None
            if s_idx >= 0 and "JOINTS_0" in attrs and "WEIGHTS_0" in attrs:
                j_raw = _decode_accessor(gltf, buffers, int(attrs["JOINTS_0"]))
                w_raw = _decode_accessor(gltf, buffers, int(attrs["WEIGHTS_0"]))
                skin_blob = _pack_skin_blob(new_id, s_idx, j_raw, w_raw)
            if skin_blob is not None or targets:
                animated_meshes += 1
                if animated_meshes > MAX_ANIMATED_MESHES:
                    raise ValueError(f"Scene exceeds the {MAX_ANIMATED_MESHES} animated mesh limit. Split the scene.")
            if targets:
                # The shader adds deltas to an already normalized base normal.
                lengths = []
                if any("NORMAL" in tgt for tgt in targets):
                    if "NORMAL" not in attrs:
                        raise ValueError(f"Mesh {mi}, primitive {pi} requires base normals for NORMAL targets")
                    if apply_xf:
                        lengths = [math.hypot(*n) for n in nrm_raw]
                        if any(length <= 1e-10 for length in lengths):
                            raise ValueError(f"Mesh {mi}, primitive {pi} has a degenerate morph normal")
                morphs.append((new_id, weights, targets, world_m if apply_xf else None, det_flip, lengths))
            meshes.append(BakedMesh(sub_name, positions, normals, uvs, tangents, indices, mat_idx, skin_blob))
            if instanced:
                unique_map[key] = (new_id, mat_idx)
                instances.append(BakedInstance(_mat4_to_row3x4(world_m), new_id, mat_idx, 1))

    center, extent = (0.0, 0.0, 0.0), 1.0
    if normalize_unit:
        center, extent = _normalize_scene(meshes, instances)

    # Decode one target at a time once the scene's unit scale is known.
    for mesh_id, weights, targets, transform, det_flip, lengths in morphs:
        mesh = meshes[mesh_id]
        vcount = len(mesh.positions)
        mb = bytearray(struct.pack("<Q6I", MMORP_MAGIC, ASSET_VERSION, mesh_id, len(weights), vcount, 0, 0))
        mb.extend(struct.pack(f"<{len(weights)}f", *weights))
        for attr in ("POSITION", "NORMAL"):
            for tgt in targets:
                if attr not in tgt:
                    mb.extend(bytes(12 * vcount))
                    continue
                deltas = _decode_accessor(gltf, buffers, int(tgt[attr]))
                for k in range(vcount):
                    v = deltas[k] if k < len(deltas) else (0.0, 0.0, 0.0)
                    if attr == "POSITION":
                        if transform is not None:
                            v = _mat4_vector(transform, v)
                        # Instanced morphs inherit the scene scale from their placement matrix.
                        if not instanced and extent != 1.0:
                            v = tuple(x / extent for x in v)
                    elif transform is not None:
                        v = tuple(x / lengths[k] for x in _mat4_normal_cofactor(transform, v, det_flip))
                    mb.extend(struct.pack("<3f", *v))
        mesh.morph_blob = bytes(mb)

    if lights_out is not None:
        lights_out.extend(_pack_light(light, world, center, extent) for light, world in light_nodes)

    anim_blobs: list[bytes] = []
    if primary_skin_joints and gltf_anims:
        node_to_joint = {nid: j for j, nid in enumerate(primary_skin_joints)}
        path_map = {"translation": 0, "rotation": 1, "scale": 2}
        for clip_idx, anim_obj in enumerate(gltf_anims[:16]):
            samplers = anim_obj.get("samplers", [])
            ch_recs: list[tuple[int, int, int, int]] = []
            all_times: list[float] = []
            all_vals: list[float] = []
            max_t = 0.0
            for ch_idx, ch in enumerate(anim_obj.get("channels", [])):
                tgt = ch.get("target", {})
                if "node" not in tgt or tgt.get("path") not in path_map:
                    continue
                jidx = node_to_joint.get(int(tgt["node"]))
                if jidx is None:
                    continue
                label = f"animation {clip_idx} ({anim_obj.get('name', 'unnamed')}), channel {ch_idx} ({tgt['path']})"
                s_i = ch.get("sampler", -1)
                if not isinstance(s_i, int) or not 0 <= s_i < len(samplers):
                    raise ValueError(f"{label} has an invalid sampler index")
                samp = samplers[s_i]
                rotation = tgt["path"] == "rotation"
                t_raw, v_raw = _decode_joint_keys(gltf, buffers, samp, rotation, label)
                ch_recs.append((jidx, path_map[tgt["path"]], len(all_times), len(t_raw)))
                for k, ((tv,), vr) in enumerate(zip(t_raw, v_raw)):
                    if not math.isfinite(tv) or tv < 0 or (k and tv <= all_times[-1]):
                        raise ValueError(f"{label} has invalid time at key {k}. Expected increasing nonnegative times.")
                    if not all(map(math.isfinite, vr)) or (rotation and not any(vr)):
                        raise ValueError(f"{label} has an invalid value at key {k}")
                    all_times.append(tv)
                    all_vals.extend(vr if rotation else (*vr, 0.0))
                max_t = max(max_t, all_times[-1])
            if ch_recs and all_times:
                ab = bytearray(struct.pack("<QIIIfII", MANIM_MAGIC, ASSET_VERSION, len(ch_recs), len(all_times), max(max_t, 0.01), 1, 0))
                for r_ch in ch_recs:
                    ab.extend(struct.pack("<4I", *r_ch))
                ab.extend(struct.pack(f"<{len(all_times)}f", *all_times))
                ab.extend(struct.pack(f"<{len(all_vals)}f", *all_vals))
                anim_blobs.append(bytes(ab))

    return meshes, materials, instances, anim_blobs


def load_gltf_or_glb(
    path: Path, normalize_unit: bool = False, max_tex_size: int = 256
) -> tuple[list[BakedMesh], list[BakedMaterial]]:
    meshes, materials, _, _ = load_gltf_or_glb_instanced(path, normalize_unit=normalize_unit, max_tex_size=max_tex_size, instanced=False)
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


def pack_mat_flags(materials: list[BakedMaterial]) -> bytes:
    validate_material_count(len(materials))
    out = bytearray()
    for mat in materials:
        fl = 0
        if mat.alpha_mask:
            fl |= MAT_FLAG_ALPHA_MASK
        if mat.double_sided:
            fl |= MAT_FLAG_DOUBLE_SIDED
        if mat.alpha_blend:
            fl |= MAT_FLAG_ALPHA_BLEND
        transmission = max(0, min(255, int(round(mat.transmission * 255.0))))
        if transmission:
            fl |= MAT_FLAG_TRANSMISSION | (transmission << 24)
        cutoff_u8 = max(0, min(255, int(round(mat.alpha_cutoff * 255.0))))
        alpha_u8 = max(0, min(255, int(round(mat.base_alpha * 255.0))))
        fl |= (cutoff_u8 << 8) | (alpha_u8 << 16)
        out.extend(struct.pack("<I", fl))
    return bytes(out)


def pack_minst(instances: list[BakedInstance]) -> bytes:
    hdr = struct.pack("<QII4I", MINST_MAGIC, ASSET_VERSION, len(instances), 0, 0, 0, 0)
    body = bytearray(hdr)
    for inst in instances:
        body.extend(struct.pack("<12f4I", *inst.world_3x4, inst.mesh_id, inst.material_id, inst.flags, 0))
    return bytes(body)


def bake_gltf_to_mpak(
    in_path: Path, out_mpak: Path, normalize_unit: bool = False, max_tex_size: int = 256,
    instanced: bool = False, mesh_flags: dict[str, int] | None = None,
) -> dict:
    lights: list[bytes] = []
    meshes, materials, instances, anim_blobs = load_gltf_or_glb_instanced(
        in_path, normalize_unit=normalize_unit, max_tex_size=max_tex_size, instanced=instanced, lights_out=lights
    )
    if not meshes:
        raise ValueError(f"No triangle meshes found in {in_path}")

    entries: list[tuple[str, int, bytes]] = [
        ("manifest.mbak", MPAK_KIND_MANIFEST, pack_manifest(len(meshes), len(materials))),
        ("materials.mmat", MPAK_KIND_MMAT, pack_mmat(materials)),
    ]
    if any(m.alpha_mask or m.double_sided or m.alpha_blend or m.transmission for m in materials):
        entries.append(("materials_flags.bin", MPAK_KIND_MAT_FLAGS, pack_mat_flags(materials)))

    if lights:
        entries.append(("lights.bin", MPAK_KIND_LIGHTS, b"".join(lights)))
    if not instanced and (lights or any(m.emission_ktx2 for m in materials)):
        # Keep world-space light positions and textured emitters out of the studio layout.
        identity = _mat4_to_row3x4(_mat4_ident())
        instances = [BakedInstance(identity, i, mesh.material_index) for i, mesh in enumerate(meshes)]
    if instances:
        entries.append(("instances.minst", MPAK_KIND_MINST, pack_minst(instances)))

    total_verts = 0
    total_tris = 0
    skin_count = 0
    morph_count = 0
    for idx, mesh in enumerate(meshes):
        flags = mesh_flags.get(mesh.name, 0) if mesh_flags else 0
        entries.append((f"mesh/{idx}.mmesh", MPAK_KIND_MMESH, pack_mmesh(mesh, flags)))
        if mesh.skin_blob is not None:
            entries.append((f"skin/{idx}.mskin", MPAK_KIND_MSKIN, mesh.skin_blob))
            skin_count += 1
        if mesh.morph_blob is not None:
            entries.append((f"morph/{idx}.mmorph", MPAK_KIND_MMORP, mesh.morph_blob))
            morph_count += 1
        total_verts += len(mesh.positions)
        total_tris += len(mesh.indices) // 3
    for a_idx, ab in enumerate(anim_blobs):
        entries.append((f"anim/{a_idx}.manim", MPAK_KIND_MANIM, ab))

    tex_count = 0
    embedded_tex = 0
    ktx2_pass = 0
    for midx, mat in enumerate(materials):
        if mat.emission_ktx2 is not None:
            entries.append((f"tex/{midx}_emission.ktx2", MPAK_KIND_MTEX, mat.emission_ktx2))
            tex_count += 1
            embedded_tex += 1
            ktx2_pass += int(mat.emission_passthrough)
        has_alb = (mat.albedo_ktx2 is not None) or (mat.albedo_mtex is not None)
        has_nrm = (mat.nrm_arm_ktx2 is not None) or (mat.nrm_arm_mtex is not None)
        synth_alb = synth_nrm = None
        if not (has_alb and has_nrm):
            synth_alb, synth_nrm = synthesize_pbr_mtex_pair(midx, mat, size=256)

        if mat.albedo_ktx2 is not None:
            entries.append((f"tex/{midx}_albedo.ktx2", MPAK_KIND_MTEX, mat.albedo_ktx2))
            embedded_tex += 1; ktx2_pass += 1
        elif mat.albedo_mtex is not None:
            entries.append((f"tex/{midx}_albedo.mtex", MPAK_KIND_MTEX, mat.albedo_mtex))
            embedded_tex += 1
        else:
            entries.append((f"tex/{midx}_albedo.mtex", MPAK_KIND_MTEX, synth_alb or b""))

        if mat.nrm_arm_ktx2 is not None:
            entries.append((f"tex/{midx}_nrm_arm.ktx2", MPAK_KIND_MTEX, mat.nrm_arm_ktx2))
            embedded_tex += 1; ktx2_pass += 1
        elif mat.nrm_arm_mtex is not None:
            entries.append((f"tex/{midx}_nrm_arm.mtex", MPAK_KIND_MTEX, mat.nrm_arm_mtex))
            embedded_tex += 1
        else:
            entries.append((f"tex/{midx}_nrm_arm.mtex", MPAK_KIND_MTEX, synth_nrm or b""))
        tex_count += 2

    total_bytes = write_mpak(entries, out_mpak)
    return {
        "meshes": len(meshes),
        "materials": len(materials),
        "instances": len(instances),
        "lights": len(lights),
        "textures": tex_count,
        "embedded_textures": embedded_tex,
        "ktx2_passthrough": ktx2_pass,
        "vertices": total_verts,
        "triangles": total_tris,
        "skins": skin_count,
        "morphs": morph_count,
        "anim_clips": len(anim_blobs),
        "has_anim": len(anim_blobs) > 0,
        "bytes": total_bytes,
    }


def _encode_png_rgba(w: int, h: int, rgba: bytes) -> bytes:
    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    rows = b"".join(b"\x00" + rgba[y * w * 4 : (y + 1) * w * 4] for y in range(h))
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 6, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(rows, 6))
        + chunk(b"IEND", b"")
    )


def run_baker_self_test() -> int:
    """Roundtrips a multi-node hierarchical glTF 2.0 .glb with real embedded PNG PBR textures."""
    with tempfile.TemporaryDirectory(prefix="malphas_baker_selftest_") as td:
        tmp = Path(td)
        glb_path = tmp / "hier_tex.glb"
        pak_path = tmp / "hier_tex.mpak"

        # 4x4 distinct embedded PNGs: albedo (warm crimson), normal (flat +Z), metallicRoughness (G=102, B=204)
        alb_png = _encode_png_rgba(4, 4, bytes([210, 64, 48, 255] * 16))
        nrm_png = _encode_png_rgba(4, 4, bytes([128, 128, 255, 255] * 16))
        mr_png = _encode_png_rgba(4, 4, bytes([0, 102, 204, 255] * 16))

        pos_b = struct.pack("<9f", 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0)
        uv_b = struct.pack("<6f", 0.0, 0.0, 1.0, 0.0, 0.0, 1.0)
        idx_b = struct.pack("<3I", 0, 1, 2)

        bin_blob = bytearray()
        bvs: list[dict] = []

        def add_bv(data: bytes) -> int:
            off = align_up(len(bin_blob), 4)
            bin_blob.extend(b"\x00" * (off - len(bin_blob)))
            bin_blob.extend(data)
            bvs.append({"buffer": 0, "byteOffset": off, "byteLength": len(data)})
            return len(bvs) - 1

        bv_p, bv_u, bv_i = add_bv(pos_b), add_bv(uv_b), add_bv(idx_b)
        bv_alb, bv_nrm, bv_mr = add_bv(alb_png), add_bv(nrm_png), add_bv(mr_png)

        # Parent rotates +90 deg around Y (x -> -z) and translates (+2, 0, 0); child scales X by 2
        s45 = math.sin(math.pi * 0.25)
        c45 = math.cos(math.pi * 0.25)
        doc = {
            "asset": {"version": "2.0"},
            "scene": 0,
            "scenes": [{"nodes": [0]}],
            "nodes": [
                {"name": "parent", "translation": [2.0, 0.0, 0.0], "rotation": [0.0, s45, 0.0, c45], "children": [1]},
                {"name": "child", "scale": [2.0, 1.0, 1.0], "mesh": 0},
            ],
            "meshes": [{
                "name": "05_skylight_cove",
                "primitives": [{"attributes": {"POSITION": 0, "TEXCOORD_0": 1}, "indices": 2, "material": 0, "mode": 4}],
            }],
            "materials": [{
                "pbrMetallicRoughness": {
                    "baseColorFactor": [1.0, 1.0, 1.0, 1.0],
                    "baseColorTexture": {"index": 0},
                    "metallicFactor": 1.0,
                    "roughnessFactor": 1.0,
                    "metallicRoughnessTexture": {"index": 2},
                },
                "normalTexture": {"index": 1},
            }],
            "textures": [{"source": 0}, {"source": 1}, {"source": 2}],
            "images": [
                {"bufferView": bv_alb, "mimeType": "image/png"},
                {"bufferView": bv_nrm, "mimeType": "image/png"},
                {"bufferView": bv_mr, "mimeType": "image/png"},
            ],
            "accessors": [
                {"bufferView": bv_p, "componentType": 5126, "count": 3, "type": "VEC3"},
                {"bufferView": bv_u, "componentType": 5126, "count": 3, "type": "VEC2"},
                {"bufferView": bv_i, "componentType": 5125, "count": 3, "type": "SCALAR"},
            ],
            "bufferViews": bvs,
            "buffers": [{"byteLength": len(bin_blob)}],
        }
        jbytes = json.dumps(doc, separators=(",", ":")).encode("utf-8")
        jbytes += b" " * (align_up(len(jbytes), 4) - len(jbytes))
        bin_blob.extend(b"\x00" * (align_up(len(bin_blob), 4) - len(bin_blob)))
        tot = 12 + 8 + len(jbytes) + 8 + len(bin_blob)
        glb_path.write_bytes(
            struct.pack("<3I", GLB_MAGIC, GLB_VERSION, tot)
            + struct.pack("<2I", len(jbytes), GLB_CHUNK_JSON) + jbytes
            + struct.pack("<2I", len(bin_blob), GLB_CHUNK_BIN) + bytes(bin_blob)
        )

        meshes, mats = load_gltf_or_glb(glb_path, normalize_unit=False)
        assert len(meshes) == 1 and len(mats) == 1
        # Vertex 1 was (1, 0, 0) -> child scale (2, 0, 0) -> parent rot +90Y (0, 0, -2) -> translate (2, 0, -2)
        p1 = meshes[0].positions[1]
        assert abs(p1[0] - 2.0) < 1e-4 and abs(p1[1]) < 1e-4 and abs(p1[2] + 2.0) < 1e-4, f"bad node xf: {p1}"
        assert mats[0].albedo_mtex is not None and mats[0].nrm_arm_mtex is not None
        assert mats[0].albedo_mtex[64:68] == bytes([210, 64, 48, 255]), "albedo PNG mismatch"
        assert mats[0].nrm_arm_mtex[64:68] == bytes([128, 128, 102, 204]), "nrm_arm PNG mismatch"

        st = bake_gltf_to_mpak(glb_path, pak_path)
        assert st["embedded_textures"] == 2 and inspect_mpak(pak_path) == 0

        # Imported names alone never opt into the showcase proxy flags.
        def mesh_flags_in_pack() -> int:
            data = pak_path.read_bytes()
            return struct.unpack_from("<I", data, data.index(struct.pack("<Q", MMSH_MAGIC)) + 12)[0]

        assert mesh_flags_in_pack() == 0
        bake_gltf_to_mpak(glb_path, pak_path, mesh_flags=SHOWCASE_MESH_FLAGS)
        assert mesh_flags_in_pack() == MESH_SKYLIGHT

        # Every referenced material must fit in the table or leave the previous pack intact.
        source = tmp / "materials.gltf"
        (tmp / "materials.bin").write_bytes(bin_blob)
        scene = {**doc, "buffers": [{"uri": "materials.bin", "byteLength": len(bin_blob)}]}
        primitive = doc["meshes"][0]["primitives"][0]
        for count in (MAX_GPU_MATERIALS - 1, MAX_GPU_MATERIALS, MAX_GPU_MATERIALS + 1):
            scene["materials"] = doc["materials"] * count
            scene["meshes"] = [{"primitives": [{**primitive, "material": i} for i in range(count)]}]
            source.write_text(json.dumps(scene), encoding="utf-8")
            for instanced in (False, True):
                previous = pak_path.read_bytes()
                try:
                    bake_gltf_to_mpak(source, pak_path, instanced=instanced)
                except ValueError as exc:
                    assert count > MAX_GPU_MATERIALS and f"{count} materials" in str(exc), exc
                    assert str(MAX_GPU_MATERIALS) in str(exc), exc
                    assert pak_path.read_bytes() == previous
                else:
                    assert count <= MAX_GPU_MATERIALS, "accepted too many materials"
                    data = pak_path.read_bytes()
                    assert struct.unpack_from("<I", data, data.index(b"MBAK0001") + 16)[0] == count
                    assert struct.unpack_from("<I", data, data.index(b"MMAT0001") + 12)[0] == count

        # Verify BC7 Mode 6 + KTX2 mipmapped packing (4x4 -> 16B, 8x8 -> 4+1+1 = 96B blocks)
        raw_8x8 = bytes([((x * 31 + y * 17) & 255) for y in range(8) for x in range(8) for _ in range(4)])
        ktx2_bc7 = pack_ktx2(8, 8, True, raw_8x8, compress_bc7=True)
        assert ktx2_bc7[:12] == KTX2_IDENTIFIER
        k_fmt, _, kw, kh, _, _, _, kmips = struct.unpack_from("<IIIIIIII", ktx2_bc7, 12)
        assert k_fmt == VK_FORMAT_BC7_SRGB_BLOCK and kw == 8 and kh == 8 and kmips == 4
        lv0_off, lv0_len, _ = struct.unpack_from("<QQQ", ktx2_bc7, 80)
        assert lv0_len == 64 and lv0_off + lv0_len <= len(ktx2_bc7)

        # Verify external .gltf + KHR_texture_basisu KTX2 passthrough + ALPHA_MASK + true node instancing (2 nodes -> 1 mesh, 2 instances)
        (tmp / "leaf.ktx2").write_bytes(ktx2_bc7)
        (tmp / "tri.bin").write_bytes(pos_b + uv_b + idx_b)
        gltf_inst = {
            "asset": {"version": "2.0"},
            "extensionsUsed": ["KHR_texture_basisu"],
            "scene": 0,
            "scenes": [{"nodes": [0, 1]}],
            "nodes": [
                {"name": "leaf_a", "translation": [1.0, 0.0, 0.0], "mesh": 0},
                {"name": "leaf_b", "translation": [-2.0, 0.5, 3.0], "mesh": 0},
            ],
            "meshes": [{
                "name": "leaf_card",
                "primitives": [{"attributes": {"POSITION": 0, "TEXCOORD_0": 1}, "indices": 2, "material": 0, "mode": 4}],
            }],
            "materials": [{
                "alphaMode": "MASK",
                "alphaCutoff": 0.45,
                "doubleSided": True,
                "pbrMetallicRoughness": {"baseColorTexture": {"index": 0}, "roughnessFactor": 0.8, "metallicFactor": 0.0},
            }],
            "textures": [{"extensions": {"KHR_texture_basisu": {"source": 0}}}],
            "images": [{"uri": "leaf.ktx2", "mimeType": "image/ktx2"}],
            "accessors": [
                {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
                {"bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC2"},
                {"bufferView": 2, "componentType": 5125, "count": 3, "type": "SCALAR"},
            ],
            "bufferViews": [
                {"buffer": 0, "byteOffset": 0, "byteLength": len(pos_b)},
                {"buffer": 0, "byteOffset": len(pos_b), "byteLength": len(uv_b)},
                {"buffer": 0, "byteOffset": len(pos_b) + len(uv_b), "byteLength": len(idx_b)},
            ],
            "buffers": [{"uri": "tri.bin", "byteLength": len(pos_b) + len(uv_b) + len(idx_b)}],
        }
        gltf_p = tmp / "inst_ktx2.gltf"
        gltf_p.write_text(json.dumps(gltf_inst), encoding="utf-8")
        inst_pak = tmp / "inst_ktx2.mpak"
        ist = bake_gltf_to_mpak(gltf_p, inst_pak, instanced=True)
        assert ist["meshes"] == 1 and ist["instances"] == 2 and ist["ktx2_passthrough"] == 1
        assert inspect_mpak(inst_pak) == 0

        # A repeated primitive consumes one slot per node only when flattened.
        gltf_inst["nodes"] = [{"mesh": 0, "translation": [i, 0, 0]} for i in range(MAX_MESH_ASSETS + 1)]
        roots = gltf_inst["scenes"][0]["nodes"] = list(range(MAX_MESH_ASSETS))
        gltf_p.write_text(json.dumps(gltf_inst), encoding="utf-8")
        assert bake_gltf_to_mpak(gltf_p, inst_pak)["meshes"] == MAX_MESH_ASSETS
        original = pak_path.read_bytes()
        roots.append(MAX_MESH_ASSETS)
        gltf_p.write_text(json.dumps(gltf_inst), encoding="utf-8")
        try:
            bake_gltf_to_mpak(gltf_p, pak_path)
        except ValueError as exc:
            assert str(MAX_MESH_ASSETS) in str(exc) and pak_path.read_bytes() == original
        else:
            raise AssertionError("Flattened scene was silently truncated")
        ist = bake_gltf_to_mpak(gltf_p, inst_pak, instanced=True)
        assert ist["meshes"] == 1 and ist["instances"] == len(roots)

        # Verify glTF 2.0 skeletal skinning (MSKIN001), animation clip (MANIM001), and ALPHA_BLEND glass material
        s_pos = struct.pack("<12f", -0.2, 0.0, 0.0,  0.2, 0.0, 0.0,  0.2, 1.0, 0.0,  -0.2, 1.0, 0.0)
        s_idx = struct.pack("<6I", 0, 1, 2, 0, 2, 3)
        s_jnt = struct.pack("<16H", 0, 0, 0, 0,  0, 0, 0, 0,  1, 0, 0, 0,  1, 0, 0, 0)
        s_wgt = struct.pack("<16f", 1, 0, 0, 0,  1, 0, 0, 0,  0.75, 0.25, 0, 0,  0.75, 0.25, 0, 0)
        s_ibm = struct.pack("<32f",
            1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, 0, 0, 1,
            1, 0, 0, 0,  0, 1, 0, 0,  0, 0, 1, 0,  0, -0.5, 0, 1,
        )
        s_tim = struct.pack("<3f", 0.0, 0.5, 1.0)
        s_rot = struct.pack("<12f", 0.0, 0.0, 0.0, 1.0,  0.0, 0.0, 0.382683, 0.92388,  0.0, 0.0, 0.0, 1.0)
        s_rot2 = struct.pack("<12f", 0.0, 0.0, 0.0, 1.0,  0.0, 0.0, -0.382683, 0.92388,  0.0, 0.0, 0.0, 1.0)
        s_morph0 = struct.pack("<12f", 0.0, 0.0, 0.0,  0.0, 0.0, 0.0,  0.15, 0.25, 0.0,  -0.15, 0.25, 0.0)
        s_morph1 = struct.pack("<12f", 0.0, 0.0, 0.0,  0.0, 0.0, 0.0,  0.0, 0.0, 0.2,  0.0, 0.0, -0.2)
        cubic = b"".join(bytes(16) + s_rot2[i:i+16] + bytes(16) for i in range(0, len(s_rot2), 16))
        s_chunks = (s_pos, s_idx, s_jnt, s_wgt, s_ibm, s_tim, s_rot, s_rot2, s_morph0, s_morph1,
                    cubic, struct.pack("<3f", 0.0, 0.0, 1.0))
        s_bin = b"".join(s_chunks)
        (tmp / "skin.bin").write_bytes(s_bin)
        offs = [0]
        for chunk in s_chunks:
            offs.append(offs[-1] + len(chunk))
        gltf_skin = {
            "asset": {"version": "2.0"},
            "scene": 0,
            "scenes": [{"nodes": [0, 1]}],
            "nodes": [
                {"name": "skinned_arm", "mesh": 0, "skin": 0},
                {"name": "root_bone", "children": [2]},
                {"name": "tip_bone", "translation": [0.0, 0.5, 0.0]},
            ],
            "skins": [{"joints": [1, 2], "inverseBindMatrices": 4}],
            "animations": [
                {
                    "name": "bend_left",
                    "channels": [{"sampler": 0, "target": {"node": 2, "path": "rotation"}}],
                    "samplers": [{"input": 5, "output": 6, "interpolation": "LINEAR"}],
                },
                {
                    "name": "bend_right",
                    "channels": [{"sampler": 0, "target": {"node": 2, "path": "rotation"}}],
                    "samplers": [{"input": 5, "output": 7, "interpolation": "LINEAR"}],
                },
            ],
            "meshes": [{
                "name": "glass_arm",
                "weights": [0.25, 0.0],
                "primitives": [{
                    "attributes": {"POSITION": 0, "JOINTS_0": 2, "WEIGHTS_0": 3},
                    "targets": [{"POSITION": 8}, {"POSITION": 9}],
                    "indices": 1, "material": 0, "mode": 4,
                }],
            }],
            "materials": [{
                "alphaMode": "BLEND",
                "pbrMetallicRoughness": {"baseColorFactor": [0.75, 0.90, 0.96, 0.35], "roughnessFactor": 0.08, "metallicFactor": 0.0},
            }],
            "accessors": [
                {"bufferView": 0, "componentType": 5126, "count": 4, "type": "VEC3"},
                {"bufferView": 1, "componentType": 5125, "count": 6, "type": "SCALAR"},
                {"bufferView": 2, "componentType": 5123, "count": 4, "type": "VEC4"},
                {"bufferView": 3, "componentType": 5126, "count": 4, "type": "VEC4"},
                {"bufferView": 4, "componentType": 5126, "count": 2, "type": "MAT4"},
                {"bufferView": 5, "componentType": 5126, "count": 3, "type": "SCALAR"},
                {"bufferView": 6, "componentType": 5126, "count": 3, "type": "VEC4"},
                {"bufferView": 7, "componentType": 5126, "count": 3, "type": "VEC4"},
                {"bufferView": 8, "componentType": 5126, "count": 4, "type": "VEC3"},
                {"bufferView": 9, "componentType": 5126, "count": 4, "type": "VEC3"},
            ],
            "bufferViews": [
                {"buffer": 0, "byteOffset": offs[i], "byteLength": offs[i + 1] - offs[i]} for i in range(len(s_chunks))
            ],
            "buffers": [{"uri": "skin.bin", "byteLength": len(s_bin)}],
        }
        skin_gltf = tmp / "skin_arm.gltf"
        skin_gltf.write_text(json.dumps(gltf_skin), encoding="utf-8")
        skin_pak = tmp / "skin_arm.mpak"
        sk_st = bake_gltf_to_mpak(skin_gltf, skin_pak, instanced=True)
        assert sk_st["skins"] == 1 and sk_st["morphs"] == 1 and sk_st["anim_clips"] == 2 and sk_st["has_anim"] is True
        assert inspect_mpak(skin_pak) == 0
        original = skin_pak.read_bytes()
        sampler = gltf_skin["animations"][1]["samplers"][0]
        del sampler["interpolation"]
        skin_gltf.write_text(json.dumps(gltf_skin), encoding="utf-8")
        bake_gltf_to_mpak(skin_gltf, skin_pak, instanced=True)
        assert skin_pak.read_bytes() == original  # glTF defaults to LINEAR

        def expect_clip_error(message: str) -> None:
            skin_gltf.write_text(json.dumps(gltf_skin), encoding="utf-8")
            try:
                bake_gltf_to_mpak(skin_gltf, skin_pak, instanced=True)
            except ValueError as exc:
                assert "bend_right" in str(exc) and "channel 0" in str(exc) and message in str(exc), exc
            else:
                raise AssertionError(f"Expected animation import error containing {message!r}")
            assert skin_pak.read_bytes() == original

        accessors = gltf_skin["accessors"]
        accessors.append({**accessors[7], "bufferView": 10, "count": 9})
        for mode in ("STEP", "CUBICSPLINE", "UNKNOWN"):
            sampler["output"] = 10 if mode == "CUBICSPLINE" else 7
            sampler["interpolation"] = mode
            expect_clip_error(mode)
        sampler["output"] = 7
        del sampler["interpolation"]
        for field, invalid, message in (("count", 2, "one value"), ("type", "VEC3", "VEC4"), ("sparse", {}, "sparse")):
            output = accessors[7]
            accessors[7] = {**output, field: invalid}
            expect_clip_error(message)
            accessors[7] = output
        sampler["input"] = len(accessors)
        accessors.append({**accessors[5], "bufferView": 11})
        expect_clip_error("time at key 1")
        print("PASS BAKER SELF-TEST | glTF 2.0 T*R*S + PNG + KTX2 + ALPHA_MASK + ALPHA_BLEND + MSKIN001 + multi-clip MANIM001 + MMORP001 verified")
    return 0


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
    parser.add_argument("--in", dest="in_path", type=Path,
                        help=f"Input .glb or .gltf asset path (max {MAX_GPU_MATERIALS} declared materials)")
    parser.add_argument("--out", dest="out_path", type=Path, help="Output .mpak archive path")
    parser.add_argument("--generate-showcase", action="store_true", help="Generate and bake the Sirius Gallery PBR .glb showcase")
    parser.add_argument("--emit-glb", type=Path, default=Path("build/assets/sirius_gallery.glb"), help="Path for generated showcase .glb")
    parser.add_argument("--normalize-unit", action="store_true",
                        help="Fit scene geometry into [-0.5, 0.5]^3 and adjust light positions and ranges, also with --instanced")
    parser.add_argument(
        "--instanced", action="store_true",
        help=f"Share repeated primitives through instances.minst. Split scenes exceeding {MAX_MESH_ASSETS:,} mesh assets.",
    )
    parser.add_argument("--max-tex-size", type=int, default=256, help="Max power-of-two dimension for decoded glTF PBR textures")
    parser.add_argument("--inspect", type=Path, help="Verify and inspect an existing .mpak archive")
    parser.add_argument("--self-test", action="store_true", help="Run glTF 2.0 node hierarchy + embedded PNG texture roundtrip test")
    args = parser.parse_args()

    if args.self_test:
        return run_baker_self_test()

    if args.inspect:
        return inspect_mpak(args.inspect)

    if args.generate_showcase:
        out_mpak = args.out_path or Path("build/assets/showcase.mpak")
        sanctum_glb = Path(__file__).resolve().parent.parent / "assets" / "malphas_sanctum.glb"
        if sanctum_glb.is_file():
            src_glb = sanctum_glb
        else:
            write_showcase_glb(args.emit_glb)
            src_glb = args.emit_glb
        stats = bake_gltf_to_mpak(src_glb, out_mpak, max_tex_size=args.max_tex_size, mesh_flags=SHOWCASE_MESH_FLAGS)
        print(
            f"PASS BAKER | glb={src_glb} -> mpak={out_mpak} "
            f"meshes={stats['meshes']} mats={stats['materials']} tex={stats['textures']} "
            f"verts={stats['vertices']} tris={stats['triangles']} size={stats['bytes']}B"
        )
        return 0

    if not args.in_path or not args.out_path:
        parser.error("Provide --in <file.glb|.gltf> --out <out.mpak>, --generate-showcase, --inspect, or --self-test")

    try:
        stats = bake_gltf_to_mpak(
            args.in_path, args.out_path, normalize_unit=args.normalize_unit,
            max_tex_size=args.max_tex_size, instanced=args.instanced,
        )
    except ValueError as exc:
        parser.error(f"{args.in_path}: {exc}")
    print(
        f"PASS BAKER | in={args.in_path} -> mpak={args.out_path} "
        f"meshes={stats['meshes']} insts={stats['instances']} lights={stats['lights']} mats={stats['materials']} "
        f"tex={stats['textures']} (embedded={stats['embedded_textures']} ktx2={stats['ktx2_passthrough']}) "
        f"verts={stats['vertices']} tris={stats['triangles']} size={stats['bytes']}B"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
