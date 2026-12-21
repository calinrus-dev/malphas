"""Procedural Sirius Gallery showcase GLB generator for offline baking and smoke tests."""

from __future__ import annotations

import json
import math
import struct
from pathlib import Path
from .constants import (
    GLB_CHUNK_BIN,
    GLB_CHUNK_JSON,
    GLB_MAGIC,
    GLB_VERSION,
    BakedMaterial,
    BakedMesh,
    align_up,
)
from .mesh_opt import compute_smooth_normals, compute_tangents, vec_norm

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

