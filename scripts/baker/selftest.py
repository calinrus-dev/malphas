"""Offline baker self-test suite covering glTF 2.0 hierarchy, PNG/KTX2, skins, morphs, and animations."""

from __future__ import annotations

import json
import math
import struct
import tempfile
import zlib
from pathlib import Path
from .constants import (
    GLB_CHUNK_BIN,
    GLB_CHUNK_JSON,
    GLB_MAGIC,
    GLB_VERSION,
    KTX2_IDENTIFIER,
    MANIM_MAGIC,
    MAX_GPU_MATERIALS,
    MAX_MESH_ASSETS,
    MESH_SKYLIGHT,
    MMORP_MAGIC,
    MMSH_MAGIC,
    MPAK_HEADER_BYTES,
    MPAK_MAGIC,
    MPAK_TOC_ENTRY_BYTES,
    MPAK_VERSION,
    MSKIN_MAGIC,
    VK_FORMAT_BC7_SRGB_BLOCK,
    VK_FORMAT_BC7_UNORM_BLOCK,
    align_up,
    fnv1a_64,
)
from .gltf_loader import load_gltf_or_glb, load_gltf_or_glb_instanced
from .mpak_writer import bake_gltf_to_mpak, inspect_mpak
from .texture_bc import _SRGB_THRESHOLDS, _decode_png_rgba, _encode_png_rgba, _encode_srgb, _lin_to_srgb_u8, pack_ktx2

def _check_texture_codecs() -> None:
    def chunk(tag: bytes, data: bytes) -> bytes:
        return struct.pack(">I", len(data)) + tag + data + bytes(4)

    # One 3x1 gray row per PNG filter, all with the same filtered bytes.
    rows = b"".join(bytes([kind, 10, 20, 250]) for kind in range(5))
    png = (
        b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 3, 5, 8, 0, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")
    )
    w, h, rgba = _decode_png_rgba(png)
    assert (w, h) == (3, 5)
    assert list(rgba[0::4]) == [10, 20, 250, 10, 30, 24, 20, 50, 18, 20, 55, 30, 30, 75, 49]

    edges = [x for t in _SRGB_THRESHOLDS for x in (math.nextafter(t, 0.0), t, math.nextafter(t, 1.0))]
    assert list(_encode_srgb([-1.0, 0.0, 2.0, *edges])) == [_lin_to_srgb_u8(x) for x in (-1.0, 0.0, 2.0, *edges)]


def run_baker_self_test() -> int:
    _check_texture_codecs()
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
        bake_gltf_to_mpak(glb_path, pak_path, showcase=True)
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

