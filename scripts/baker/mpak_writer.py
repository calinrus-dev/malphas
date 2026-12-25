"""MPAK0001 archive writer, top-level glTF-to-MPAK baker pipeline, and archive inspector."""

from __future__ import annotations

import os
import struct
import sys
from pathlib import Path
from .constants import (
    MPAK_HEADER_BYTES,
    MPAK_KIND_LIGHTS,
    MPAK_KIND_MANIM,
    MPAK_KIND_MANIFEST,
    MPAK_KIND_MAT_FLAGS,
    MPAK_KIND_MINST,
    MPAK_KIND_MMAT,
    MPAK_KIND_MMESH,
    MPAK_KIND_MMORP,
    MPAK_KIND_MSKIN,
    MPAK_KIND_MTEX,
    MPAK_MAGIC,
    MPAK_TOC_ENTRY_BYTES,
    MPAK_VERSION,
    SHOWCASE_MESH_FLAGS,
    BakedInstance,
    align_up,
    fnv1a_64,
)
from .gltf_loader import load_gltf_or_glb_instanced
from .gltf_math import _mat4_ident, _mat4_to_row3x4
from .mesh_opt import pack_manifest, pack_mat_flags, pack_minst, pack_mmat, pack_mmesh
from .texture_bc import map_processes, synthesize_pbr_mtex_pair

# Smaller scenes pack faster than the worker processes start.
PARALLEL_PACK_INDICES = 1 << 17


def _call(job: tuple):
    fn, *args = job
    return fn(*args)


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


def bake_gltf_to_mpak(
    in_path: Path, out_mpak: Path, normalize_unit: bool = False, max_tex_size: int = 256,
    instanced: bool = False, showcase: bool = False,
) -> dict:
    """Bakes a glTF scene. `showcase` adds the proxy flags and the procedural textures of the built-in scene."""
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
    if not instances and (lights or any(m.emission_ktx2 for m in materials)):
        # Keep world-space light positions and textured emitters out of the studio layout.
        identity = _mat4_to_row3x4(_mat4_ident())
        instances = [BakedInstance(identity, i, mesh.material_index) for i, mesh in enumerate(meshes)]
    if instances:
        entries.append(("instances.minst", MPAK_KIND_MINST, pack_minst(instances)))

    plain = [
        (midx, mat) for midx, mat in enumerate(materials)
        if (mat.albedo_ktx2 is None and mat.albedo_mtex is None)
        or (mat.nrm_arm_ktx2 is None and mat.nrm_arm_mtex is None)
    ] if showcase else []
    jobs = [(synthesize_pbr_mtex_pair, midx, mat, 256) for midx, mat in plain]
    jobs += [(pack_mmesh, mesh, SHOWCASE_MESH_FLAGS.get(mesh.name, 0) if showcase else 0) for mesh in meshes]
    parallel = plain or sum(len(mesh.indices) for mesh in meshes) >= PARALLEL_PACK_INDICES
    packed = map_processes(_call, jobs) if parallel else [_call(job) for job in jobs]
    synthesized = dict(zip([midx for midx, _ in plain], packed))
    mesh_blobs = packed[len(plain):]

    total_verts = 0
    total_tris = 0
    skin_count = 0
    morph_count = 0
    for idx, mesh in enumerate(meshes):
        entries.append((f"mesh/{idx}.mmesh", MPAK_KIND_MMESH, mesh_blobs[idx]))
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

    embedded_tex = 0
    ktx2_pass = 0
    for midx, mat in enumerate(materials):
        if mat.emission_ktx2 is not None:
            entries.append((f"tex/{midx}_emission.ktx2", MPAK_KIND_MTEX, mat.emission_ktx2))
            embedded_tex += 1
            ktx2_pass += int(mat.emission_passthrough)
        synth_alb, synth_nrm = synthesized.get(midx, (None, None))

        if mat.albedo_ktx2 is not None:
            entries.append((f"tex/{midx}_albedo.ktx2", MPAK_KIND_MTEX, mat.albedo_ktx2))
            embedded_tex += 1; ktx2_pass += 1
        elif mat.albedo_mtex is not None:
            entries.append((f"tex/{midx}_albedo.mtex", MPAK_KIND_MTEX, mat.albedo_mtex))
            embedded_tex += 1
        elif synth_alb is not None:
            entries.append((f"tex/{midx}_albedo.mtex", MPAK_KIND_MTEX, synth_alb))

        if mat.nrm_arm_ktx2 is not None:
            entries.append((f"tex/{midx}_nrm_arm.ktx2", MPAK_KIND_MTEX, mat.nrm_arm_ktx2))
            embedded_tex += 1; ktx2_pass += 1
        elif mat.nrm_arm_mtex is not None:
            entries.append((f"tex/{midx}_nrm_arm.mtex", MPAK_KIND_MTEX, mat.nrm_arm_mtex))
            embedded_tex += 1
        elif synth_nrm is not None:
            entries.append((f"tex/{midx}_nrm_arm.mtex", MPAK_KIND_MTEX, synth_nrm))

    total_bytes = write_mpak(entries, out_mpak)
    return {
        "meshes": len(meshes),
        "materials": len(materials),
        "instances": len(instances),
        "lights": len(lights),
        "textures": sum(kind == MPAK_KIND_MTEX for _, kind, _ in entries),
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

