"""Mesh normal/tangent generation, meshlet clustering, and binary MMESH/MMAT/MINST packers."""

from __future__ import annotations

import math
import struct
from collections.abc import Iterable
from itertools import chain, islice
from .constants import (
    ASSET_VERSION,
    MAT_FLAG_ALPHA_BLEND,
    MAT_FLAG_ALPHA_MASK,
    MAT_FLAG_DOUBLE_SIDED,
    MAT_FLAG_TRANSMISSION,
    MAX_GPU_MATERIALS,
    MAX_INSTANCES,
    MAX_MESHLETS,
    MAX_MESH_INDICES,
    MAX_MESH_VERTICES,
    MBAK_MAGIC,
    MESHLET_MAX_TRIS,
    MESHLET_MAX_VERTS,
    MINST_MAGIC,
    MMAT_MAGIC,
    MMSH_MAGIC,
    BakedInstance,
    BakedMaterial,
    BakedMesh,
    align_up,
)

def vec_norm(x: float, y: float, z: float) -> tuple[float, float, float]:
    l2 = x * x + y * y + z * z
    if l2 <= 1e-20:
        return (0.0, 1.0, 0.0)
    inv = 1.0 / math.sqrt(l2)
    return (x * inv, y * inv, z * inv)


def normalize_all(vectors: Iterable[tuple[float, float, float]]) -> list[tuple[float, float, float]]:
    """`vec_norm` over a list."""
    sqrt = math.sqrt
    out = []
    for x, y, z in vectors:
        l2 = x * x + y * y + z * z
        if l2 <= 1e-20:
            out.append((0.0, 1.0, 0.0))
        else:
            inv = 1.0 / sqrt(l2)
            out.append((x * inv, y * inv, z * inv))
    return out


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
    ax, ay, az = ([0.0] * len(positions) for _ in range(3))
    corners = iter(indices)
    for i0, i1, i2 in zip(corners, corners, corners):
        x0, y0, z0 = positions[i0]
        x1, y1, z1 = positions[i1]
        x2, y2, z2 = positions[i2]
        e1x = x1 - x0; e1y = y1 - y0; e1z = z1 - z0
        e2x = x2 - x0; e2y = y2 - y0; e2z = z2 - z0
        fnx = e1y * e2z - e1z * e2y
        fny = e1z * e2x - e1x * e2z
        fnz = e1x * e2y - e1y * e2x
        ax[i0] += fnx; ay[i0] += fny; az[i0] += fnz
        ax[i1] += fnx; ay[i1] += fny; az[i1] += fnz
        ax[i2] += fnx; ay[i2] += fny; az[i2] += fnz
    return normalize_all(zip(ax, ay, az))


def compute_tangents(
    positions: list[tuple[float, float, float]],
    normals: list[tuple[float, float, float]],
    uvs: list[tuple[float, float]],
    indices: list[int],
) -> list[tuple[float, float, float]]:
    atx, aty, atz, abx, aby, abz = ([0.0] * len(positions) for _ in range(6))
    corners = iter(indices)
    for i0, i1, i2 in zip(corners, corners, corners):
        u0, v0 = uvs[i0]
        u1, v1 = uvs[i1]
        u2, v2 = uvs[i2]
        du1 = u1 - u0; dv1 = v1 - v0
        du2 = u2 - u0; dv2 = v2 - v0
        det = du1 * dv2 - du2 * dv1
        if abs(det) <= 1e-12:
            continue
        x0, y0, z0 = positions[i0]
        x1, y1, z1 = positions[i1]
        x2, y2, z2 = positions[i2]
        inv_det = 1.0 / det
        e1x = x1 - x0; e1y = y1 - y0; e1z = z1 - z0
        e2x = x2 - x0; e2y = y2 - y0; e2z = z2 - z0
        tx = (e1x * dv2 - e2x * dv1) * inv_det
        ty = (e1y * dv2 - e2y * dv1) * inv_det
        tz = (e1z * dv2 - e2z * dv1) * inv_det
        bx = (e2x * du1 - e1x * du2) * inv_det
        by = (e2y * du1 - e1y * du2) * inv_det
        bz = (e2z * du1 - e1z * du2) * inv_det
        for i in (i0, i1, i2):
            atx[i] += tx; aty[i] += ty; atz[i] += tz
            abx[i] += bx; aby[i] += by; abz[i] += bz
    out: list[tuple[float, float, float]] = []
    sqrt = math.sqrt
    for n, tx, ty, tz, bx, by, bz in zip(normals, atx, aty, atz, abx, aby, abz):
        nx, ny, nz = n
        # Gram-Schmidt orthogonalize against normal; encode negative bitangent sign via 0.5x length (0B ABI cost)
        d = tx * nx + ty * ny + tz * nz
        ox = tx - nx * d; oy = ty - ny * d; oz = tz - nz * d
        l2 = ox * ox + oy * oy + oz * oz
        if l2 <= 1e-12:
            out.append(ortho_tangent(n))
        else:
            inv = 1.0 / sqrt(l2)
            ox *= inv; oy *= inv; oz *= inv
            cx = ny * oz - nz * oy
            cy = nz * ox - nx * oz
            cz = nx * oy - ny * ox
            # glTF V points down and green points up, so the encoded bitangent is -dP/dv.
            scale = 0.5 if (cx * bx + cy * by + cz * bz) > 0.0 else 1.0
            out.append((ox * scale, oy * scale, oz * scale))
    return out


def build_meshlets(
    positions: list[tuple[float, float, float]],
    indices: list[int],
) -> tuple[list[int], list[tuple[int, int, int, int]]]:
    """Spatially orders triangles and groups into 64-vertex / 124-triangle meshlet clusters."""
    if len(indices) < 3:
        return list(indices), []

    # Sort triangles by Morton-like centroid grid for spatial + vertex-cache locality
    corners = iter(indices)
    tris = list(zip(corners, corners, corners))
    keys = []
    for i0, i1, i2 in tris:
        x0, y0, z0 = positions[i0]
        x1, y1, z1 = positions[i1]
        x2, y2, z2 = positions[i2]
        keys.append((
            round((y0 + y1 + y2) / 3.0 * 4.0), round((x0 + x1 + x2) / 3.0 * 4.0), round((z0 + z1 + z2) / 3.0 * 4.0)
        ))
    tris = [tris[t] for t in sorted(range(len(tris)), key=keys.__getitem__)]

    meshlets: list[tuple[int, int, int, int]] = []
    cur_verts: set[int] = set()
    start = 0
    for t, tri in enumerate(tris):
        if t - start >= MESHLET_MAX_TRIS or (
            len(cur_verts) > MESHLET_MAX_VERTS - 3 and len(cur_verts.union(tri)) > MESHLET_MAX_VERTS
        ):
            meshlets.append((min(cur_verts), start, len(cur_verts), t - start))
            cur_verts = set()
            start = t
        cur_verts.update(tri)
    meshlets.append((min(cur_verts), start, len(cur_verts), len(tris) - start))
    return list(chain.from_iterable(tris)), meshlets


def _pack_section(fmt: str, values: Iterable, count: int) -> bytes:
    data = struct.pack(f"<{count}{fmt}", *values)
    return data.ljust(align_up(len(data), 64), b"\x00")


def pack_mmesh(mesh: BakedMesh, flags: int = 0) -> bytes:
    """Packs a BakedMesh into the 64B-aligned MMSH0001 binary layout."""
    vcount = len(mesh.positions)
    ordered_idx, meshlets = build_meshlets(mesh.positions, mesh.indices)
    icount = len(ordered_idx)
    mcount = len(meshlets)
    if vcount > MAX_MESH_VERTICES or icount > MAX_MESH_INDICES or mcount > MAX_MESHLETS:
        raise ValueError(
            f"Mesh {mesh.name} has {vcount} vertices, {icount} indices and {mcount} meshlets. The limits are "
            f"{MAX_MESH_VERTICES}, {MAX_MESH_INDICES} and {MAX_MESHLETS}. Split the mesh."
        )

    points = [*mesh.positions, *mesh.swept]
    axes = list(zip(*points))
    mn = [min(chain((1e30,), axis)) for axis in axes]
    mx = [max(chain((-1e30,), axis)) for axis in axes]
    if vcount == 0:
        mn = [-0.5, -0.5, -0.5]
        mx = [0.5, 0.5, 0.5]
    cx, cy, cz = (mn[0] + mx[0]) * 0.5, (mn[1] + mx[1]) * 0.5, (mn[2] + mx[2]) * 0.5
    rad = math.sqrt(max(chain((0.0,), ((x - cx) ** 2 + (y - cy) ** 2 + (z - cz) ** 2 for x, y, z in points))))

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

    attributes = islice(zip(mesh.normals, mesh.uvs, mesh.tangents), vcount)
    return b"".join((
        header,
        _pack_section("f", chain.from_iterable(mesh.positions), vcount * 3),
        _pack_section("f", chain.from_iterable(chain.from_iterable(attributes)), vcount * 8),
        _pack_section("I", ordered_idx, icount),
        _pack_section("I", chain.from_iterable(meshlets), mcount * 4),
    ))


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
    if len(instances) > MAX_INSTANCES:
        raise ValueError(f"Scene has {len(instances)} placements, exceeding the limit of {MAX_INSTANCES}")
    hdr = struct.pack("<QII4I", MINST_MAGIC, ASSET_VERSION, len(instances), 0, 0, 0, 0)
    body = bytearray(hdr)
    for inst in instances:
        body.extend(struct.pack("<12f4I", *inst.world_3x4, inst.mesh_id, inst.material_id, inst.flags, 0))
    return bytes(body)

