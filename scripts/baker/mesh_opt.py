"""Mesh normal/tangent generation, meshlet clustering, and binary MMESH/MMAT/MINST packers."""

from __future__ import annotations

import math
import struct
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
            # glTF V points down and green points up, so the encoded bitangent is -dP/dv.
            scale = 0.5 if (cx * bx + cy * by + cz * bz) > 0.0 else 1.0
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

