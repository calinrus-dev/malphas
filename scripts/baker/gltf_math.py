"""glTF 2.0 buffer/accessor decoding, 4x4 matrix math, image loading, and scene normalization."""

from __future__ import annotations

import base64
import math
import struct
from itertools import chain
from pathlib import Path
from urllib.parse import unquote
from .constants import (
    COMPONENT_FORMATS,
    KTX2_IDENTIFIER,
    MAX_MESH_ASSETS,
    TYPE_COUNTS,
    BakedInstance,
    BakedMaterial,
    BakedMesh,
)
from .texture_bc import _decode_image_rgba, map_processes

# Smaller sets of compressed images decode faster than the worker processes start.
PARALLEL_DECODE_BYTES = 1 << 20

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
            buffers.append((base_dir / unquote(uri)).read_bytes())
    return buffers


def _accessor_components(gltf: dict, buffers: list[bytes], acc_idx: int) -> list[int] | list[float]:
    """Stored components of every element, one after another, with sparse values applied."""
    acc = gltf["accessors"][acc_idx]
    num_comp = TYPE_COUNTS[acc["type"]]

    def read(src: dict, component_type: int, components: int, n: int) -> tuple:
        bv = gltf["bufferViews"][src["bufferView"]]
        fmt_char, comp_sz, _ = COMPONENT_FORMATS[component_type]
        off = int(bv.get("byteOffset", 0)) + int(src.get("byteOffset", 0))
        size = comp_sz * components
        stride = int(bv.get("byteStride", size))
        data = buffers[bv["buffer"]]
        if stride == size:
            return struct.unpack_from(f"<{n * components}{fmt_char}", data, off)
        elem = struct.Struct(f"<{components}{fmt_char}")
        return tuple(chain.from_iterable([elem.unpack_from(data, off + i * stride) for i in range(n)]))

    count = int(acc["count"])
    raw = list(read(acc, acc["componentType"], num_comp, count)) if "bufferView" in acc else [0] * (num_comp * count)
    if "sparse" in acc:
        sparse = acc["sparse"]
        n = int(sparse["count"])
        slots = read(sparse["indices"], sparse["indices"]["componentType"], 1, n)
        values = read(sparse["values"], acc["componentType"], num_comp, n)
        for i, slot in enumerate(slots):
            for ch in range(num_comp):
                raw[slot * num_comp + ch] = values[i * num_comp + ch]
    return raw


def _decode_accessor(gltf: dict, buffers: list[bytes], acc_idx: int) -> list[tuple[float, ...]]:
    acc = gltf["accessors"][acc_idx]
    raw = _accessor_components(gltf, buffers, acc_idx)
    if acc.get("normalized", False) and acc["componentType"] != 5126:
        norm_div = COMPONENT_FORMATS[acc["componentType"]][2]
        raw = [max(-1.0, v / norm_div) for v in raw]
    components = map(float, raw)
    return list(zip(*[components] * TYPE_COUNTS[acc["type"]]))


def _read_gltf_images(
    gltf: dict, buffers: list[bytes], base_dir: Path
) -> tuple[list[tuple[int, int, bytearray] | None], list[bytes | None]]:
    encoded: list[bytes | None] = []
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
                p = base_dir / unquote(uri)
                if p.is_file():
                    raw_bytes = p.read_bytes()
        if raw_bytes and len(raw_bytes) >= 80 and raw_bytes[:12] == KTX2_IDENTIFIER:
            encoded.append(None)
            ktx2_raw.append(raw_bytes)
        else:
            encoded.append(raw_bytes)
            ktx2_raw.append(None)
    jobs = [raw_bytes for raw_bytes in encoded if raw_bytes]
    parallel = sum(map(len, jobs)) >= PARALLEL_DECODE_BYTES
    decoded = iter(map_processes(_decode_image_rgba, jobs) if parallel else map(_decode_image_rgba, jobs))
    return [next(decoded) if raw_bytes else None for raw_bytes in encoded], ktx2_raw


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


def _mat4_points(m: list[float], points: list[tuple[float, float, float]]) -> list[tuple[float, float, float]]:
    m0, m1, m2, _, m4, m5, m6, _, m8, m9, m10, _, m12, m13, m14, _ = m
    return [
        (m0 * x + m4 * y + m8 * z + m12, m1 * x + m5 * y + m9 * z + m13, m2 * x + m6 * y + m10 * z + m14)
        for x, y, z in points
    ]


def _mat4_vectors(m: list[float], vectors: list[tuple[float, float, float]]) -> list[tuple[float, float, float]]:
    m0, m1, m2, _, m4, m5, m6, _, m8, m9, m10, *_ = m
    return [
        (m0 * x + m4 * y + m8 * z, m1 * x + m5 * y + m9 * z, m2 * x + m6 * y + m10 * z)
        for x, y, z in vectors
    ]


def _mat4_cofactor_normals(
    m: list[float], normals: list[tuple[float, float, float]], det_sign: float
) -> list[tuple[float, float, float]]:
    c0 = (m[0], m[1], m[2])
    c1 = (m[4], m[5], m[6])
    c2 = (m[8], m[9], m[10])
    r00, r01, r02 = c1[1] * c2[2] - c1[2] * c2[1], c1[2] * c2[0] - c1[0] * c2[2], c1[0] * c2[1] - c1[1] * c2[0]
    r10, r11, r12 = c2[1] * c0[2] - c2[2] * c0[1], c2[2] * c0[0] - c2[0] * c0[2], c2[0] * c0[1] - c2[1] * c0[0]
    r20, r21, r22 = c0[1] * c1[2] - c0[2] * c1[1], c0[2] * c1[0] - c0[0] * c1[2], c0[0] * c1[1] - c0[1] * c1[0]
    # The sign only flips the operands, so it can move from the normal to the matrix without rounding.
    r00, r01, r02 = r00 * det_sign, r01 * det_sign, r02 * det_sign
    r10, r11, r12 = r10 * det_sign, r11 * det_sign, r12 * det_sign
    r20, r21, r22 = r20 * det_sign, r21 * det_sign, r22 * det_sign
    return [
        (r00 * x + r10 * y + r20 * z, r01 * x + r11 * y + r21 * z, r02 * x + r12 * y + r22 * z)
        for x, y, z in normals
    ]


def _mat4_det(m: list[float]) -> float:
    """Determinant of the linear part."""
    return (m[0] * (m[5] * m[10] - m[6] * m[9])
            - m[4] * (m[1] * m[10] - m[2] * m[9])
            + m[8] * (m[1] * m[6] - m[2] * m[5]))


def _mat4_inverse(m: list[float]) -> list[float] | None:
    """Inverse of an affine matrix, or None if it flattens space."""
    det = _mat4_det(m)
    if not abs(det) > 1e-18:
        return None
    a, b, c, t = m[0:3], m[4:7], m[8:11], m[12:15]
    out = _mat4_ident()
    for r, (p, q) in enumerate(((b, c), (c, a), (a, b))):
        row = [(p[i - 2] * q[i - 1] - p[i - 1] * q[i - 2]) / det for i in range(3)]
        out[r], out[4 + r], out[8 + r] = row
        out[12 + r] = -sum(v * x for v, x in zip(row, t))
    return out


def _is_identity_mat4(m: list[float]) -> bool:
    ident = _mat4_ident()
    return all(abs(m[i] - ident[i]) <= 1e-6 for i in range(16))


def _mat4_to_row3x4(m: list[float]) -> tuple[float, ...]:
    return (
        m[0], m[4], m[8], m[12],
        m[1], m[5], m[9], m[13],
        m[2], m[6], m[10], m[14],
    )


def _decode_clip_keys(
    gltf: dict, buffers: list[bytes], samp: dict, path: str, label: str, targets: int = 0,
) -> tuple[list[tuple[float, ...]], list[tuple[float, ...]]]:
    """Times and values of a channel. One of `weights` has a value for each of the morph `targets` in every key."""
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
    shape = {"rotation": "VEC4", "weights": "SCALAR"}.get(path, "VEC3")
    packed = shape != "VEC3" and values.get("normalized") and values["componentType"] in (5120, 5121, 5122, 5123)
    if values["type"] != shape or (values["componentType"] != 5126 and not packed):
        raise ValueError(f"{label} requires {shape} values with a valid component type")
    if times["count"] < 1 or times["count"] * max(targets, 1) != values["count"]:
        each = f"{targets} weights" if targets else "one value"
        raise ValueError(f"{label} requires {each} per key and at least one key")
    decoded = _decode_accessor(gltf, buffers, dst)
    if targets:
        decoded = list(zip(*[iter(w for (w,) in decoded)] * targets))
    return _decode_accessor(gltf, buffers, src), decoded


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
    def world_axes():
        if not instances:
            for mesh in meshes:
                yield from enumerate(zip(*mesh.positions))
        # A rotated local bounding box can overestimate the bounds of the actual vertices.
        for inst in instances:
            m = inst.world_3x4
            positions = meshes[inst.mesh_id].positions
            for axis in range(3):
                a, b, c, d = m[4 * axis : 4 * axis + 4]
                yield axis, [a * x + b * y + c * z + d for x, y, z in positions]

    mn, mx = [math.inf] * 3, [-math.inf] * 3
    for axis, values in world_axes():
        mn[axis] = min(chain((mn[axis],), values))
        mx[axis] = max(chain((mx[axis],), values))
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


def _uv_transform(tex_info: dict) -> tuple[float, ...]:
    """KHR_texture_transform as (offset u, offset v, rotation, scale u, scale v)."""
    ext = tex_info.get("extensions", {}).get("KHR_texture_transform", {})
    return (*map(float, ext.get("offset", (0, 0))), float(ext.get("rotation", 0)), *map(float, ext.get("scale", (1, 1))))


def _apply_uv_transform(uvs: list, transform: tuple[float, ...]) -> list[tuple[float, float]]:
    ou, ov, rotation, su, sv = transform
    c, s = math.cos(rotation), math.sin(rotation)
    # Counter-clockwise on screen. V points down.
    return [(c * su * u[0] + s * sv * u[1] + ou, -s * su * u[0] + c * sv * u[1] + ov) for u in uvs]


def _collect_material_texcoords(
    mat_index: int, mdesc: dict, pbr: dict, trans_ext: dict
) -> tuple[set[int], bool, set[tuple[float, ...]]]:
    """Collects the texCoord sets of a glTF material, whether any selector was explicit, and the UV transforms."""
    sets: set[int] = set()
    explicit = False
    baked = (
        pbr.get("baseColorTexture"),
        pbr.get("metallicRoughnessTexture"),
        mdesc.get("normalTexture"),
        mdesc.get("emissiveTexture"),
    )
    transforms = {_uv_transform(info) for info in baked if isinstance(info, dict) and "index" in info}
    tex_infos = (
        *baked,
        mdesc.get("occlusionTexture"),
        trans_ext.get("transmissionTexture") if isinstance(trans_ext, dict) else None,
    )
    for info in tex_infos:
        if not isinstance(info, dict) or "index" not in info:
            continue
        raw_tc = info.get("extensions", {}).get("KHR_texture_transform", {}).get("texCoord", info.get("texCoord"))
        if raw_tc is not None:
            if isinstance(raw_tc, bool) or not isinstance(raw_tc, int) or raw_tc < 0:
                raise ValueError(f"Material {mat_index} specifies invalid texCoord {raw_tc!r}")
            sets.add(raw_tc)
            explicit = True
        else:
            sets.add(0)
    return sets, explicit, transforms

