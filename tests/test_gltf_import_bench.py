"""glTF 2.0 material defaults (#208, #209) and texture coordinate selection (#210) tests."""

from __future__ import annotations

import json
import struct
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import malphas_baker as baker


def _read_mpak_entries(pak_path: Path) -> dict[int, bytes]:
    raw = pak_path.read_bytes()
    magic, ver, _flags, count, _r0, toc_off, _data_off, _tot, _csum, _r1 = struct.unpack_from("<QIIIIQQQQQ", raw, 0)
    assert magic == baker.MPAK_MAGIC and ver == baker.MPAK_VERSION
    out: dict[int, bytes] = {}
    for i in range(count):
        phash, off, sz, _kind, _ef = struct.unpack_from("<QQQII", raw, toc_off + i * baker.MPAK_TOC_ENTRY_BYTES)
        out[phash] = raw[off : off + sz]
    return out


def _mpak_get(entries: dict[int, bytes], path: str) -> bytes:
    return entries[baker.fnv1a_64(path.encode("utf-8"))]


def _unpack_mmat(blob: bytes) -> list[tuple[float, ...]]:
    magic, ver, count = struct.unpack_from("<QII", blob, 0)
    assert magic == baker.MMAT_MAGIC and ver == baker.ASSET_VERSION
    return [struct.unpack_from("<8f", blob, 32 + i * 32) for i in range(count)]


def _unpack_mmesh_meta_and_first_uv(blob: bytes) -> tuple[int, tuple[float, float]]:
    # MMSH0001 header: magic(Q) ver(I) flags(I) vcnt(I) icnt(I) mcnt(I) mat_idx(I) + bounds = 64B
    magic, ver, _flags, vcnt, _icnt, _mcnt, mat_idx = struct.unpack_from("<Q6I", blob, 0)
    assert magic == baker.MMSH_MAGIC and ver == baker.ASSET_VERSION and vcnt > 0
    pos_bytes = baker.align_up(vcnt * 12, 64)
    # GpuVertexAttr32: normal(3f) + uv(2f) + tangent(3f) -> u at +12, v at +16
    u, v = struct.unpack_from("<2f", blob, 64 + pos_bytes + 12)
    return mat_idx, (u, v)


def _unpack_mtex_mips(blob: bytes) -> list[tuple[int, int, bytes]]:
    magic, ver, w, h, mips, _fmt, _flags = struct.unpack_from("<Q6I", blob, 0)
    assert magic == baker.MTEX_MAGIC and ver == baker.ASSET_VERSION
    out: list[tuple[int, int, bytes]] = []
    off = 64
    cw, ch = w, h
    for _ in range(mips):
        sz = cw * ch * 4
        out.append((cw, ch, blob[off : off + sz]))
        off += sz
        cw, ch = max(1, cw >> 1), max(1, ch >> 1)
    return out


def _write_tri_bin(folder: Path, uv0: list[tuple[float, float]] | None = None, uv1: list[tuple[float, float]] | None = None) -> tuple[bytes, list[dict], list[dict]]:
    pos = struct.pack("<9f", 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0)
    idx = struct.pack("<3I", 0, 1, 2)
    chunks = [pos, idx]
    bvs = [
        {"buffer": 0, "byteOffset": 0, "byteLength": len(pos)},
        {"buffer": 0, "byteOffset": len(pos), "byteLength": len(idx)},
    ]
    accs = [
        {"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"},
        {"bufferView": 1, "componentType": 5125, "count": 3, "type": "SCALAR"},
    ]
    off = len(pos) + len(idx)
    for uv in (uv0, uv1):
        if uv is not None:
            raw = struct.pack("<6f", *[c for pair in uv for c in pair])
            chunks.append(raw)
            bvs.append({"buffer": 0, "byteOffset": off, "byteLength": len(raw)})
            accs.append({"bufferView": len(bvs) - 1, "componentType": 5126, "count": 3, "type": "VEC2"})
            off += len(raw)
    blob = b"".join(chunks)
    (folder / "tri.bin").write_bytes(blob)
    return blob, bvs, accs


class GltfImportComplianceTest(unittest.TestCase):
    def test_issue_208_unassigned_primitive_gets_gltf_default_in_both_orders(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            blob, bvs, accs = _write_tri_bin(d)
            base_doc = {
                "asset": {"version": "2.0"},
                "scene": 0,
                "scenes": [{"nodes": [0]}],
                "nodes": [{"mesh": 0}],
                "buffers": [{"uri": "tri.bin", "byteLength": len(blob)}],
                "bufferViews": bvs,
                "accessors": accs,
            }
            # Reference file with no materials array
            no_mat_gltf = d / "no_mat.gltf"
            no_mat_gltf.write_text(json.dumps({
                **base_doc,
                "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "indices": 1}]}],
            }))
            no_mat_pak = d / "no_mat.mpak"
            baker.bake_gltf_to_mpak(no_mat_gltf, no_mat_pak)
            default_rec = _unpack_mmat(_mpak_get(_read_mpak_entries(no_mat_pak), "materials.mmat"))[0]

            red_mat = {"pbrMetallicRoughness": {"baseColorFactor": [1.0, 0.0, 0.0, 1.0], "roughnessFactor": 0.4, "metallicFactor": 0.0}}
            red_prim = {"attributes": {"POSITION": 0}, "indices": 1, "material": 0}
            unassigned_prim = {"attributes": {"POSITION": 0}, "indices": 1}

            for order_name, prims, red_i, def_i in (
                ("red_then_unassigned", [red_prim, unassigned_prim], 0, 1),
                ("unassigned_then_red", [unassigned_prim, red_prim], 1, 0),
            ):
                with self.subTest(order=order_name):
                    g = d / f"{order_name}.gltf"
                    g.write_text(json.dumps({
                        **base_doc,
                        "meshes": [{"primitives": prims}],
                        "materials": [red_mat],
                    }))
                    pak = d / f"{order_name}.mpak"
                    stats = baker.bake_gltf_to_mpak(g, pak)
                    self.assertEqual(stats["materials"], 2)
                    entries = _read_mpak_entries(pak)
                    mmat = _unpack_mmat(_mpak_get(entries, "materials.mmat"))
                    self.assertEqual(len(mmat), 2)
                    red_mat_id, _ = _unpack_mmesh_meta_and_first_uv(_mpak_get(entries, f"mesh/{red_i}.mmesh"))
                    def_mat_id, _ = _unpack_mmesh_meta_and_first_uv(_mpak_get(entries, f"mesh/{def_i}.mmesh"))
                    self.assertNotEqual(red_mat_id, def_mat_id)
                    self.assertEqual(mmat[red_mat_id - 1][:3], (1.0, 0.0, 0.0))
                    self.assertEqual(mmat[def_mat_id - 1], default_rec)

    def test_issue_208_512_explicit_plus_unassigned_rejects_without_overwriting(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            blob, bvs, accs = _write_tri_bin(d)
            good_gltf = d / "good.gltf"
            good_gltf.write_text(json.dumps({
                "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}],
                "nodes": [{"mesh": 0}],
                "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "indices": 1, "material": 0}]}],
                "materials": [{"pbrMetallicRoughness": {"baseColorFactor": [0.2, 0.8, 0.3, 1.0]}}],
                "buffers": [{"uri": "tri.bin", "byteLength": len(blob)}],
                "bufferViews": bvs, "accessors": accs,
            }))
            pak = d / "out.mpak"
            baker.bake_gltf_to_mpak(good_gltf, pak)
            known_good = pak.read_bytes()

            overflow_gltf = d / "overflow.gltf"
            overflow_gltf.write_text(json.dumps({
                "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}],
                "nodes": [{"mesh": 0}],
                "meshes": [{"primitives": [
                    {"attributes": {"POSITION": 0}, "indices": 1, "material": 0},
                    {"attributes": {"POSITION": 0}, "indices": 1},
                ]}],
                "materials": [{"pbrMetallicRoughness": {"baseColorFactor": [1.0, 0.0, 0.0, 1.0]}}] * baker.MAX_GPU_MATERIALS,
                "buffers": [{"uri": "tri.bin", "byteLength": len(blob)}],
                "bufferViews": bvs, "accessors": accs,
            }))
            with self.assertRaisesRegex(ValueError, "513 materials"):
                baker.bake_gltf_to_mpak(overflow_gltf, pak)
            self.assertEqual(pak.read_bytes(), known_good)

    def test_issue_209_metallic_roughness_defaults_and_explicit_zero(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            blob, bvs, accs = _write_tri_bin(d, uv0=[(0.0, 0.0), (1.0, 0.0), (0.0, 1.0)])
            # 4x4 metallicRoughnessTexture with G=128 (roughness) and B=192 (metallic)
            mr_rgba = bytes([0, 128, 192, 255] * 16)
            (d / "mr.png").write_bytes(baker._encode_png_rgba(4, 4, mr_rgba))

            def bake_mat(pbr: dict, name: str, with_tex: bool = True) -> tuple[tuple[float, ...], list[tuple[int, int, bytes]]]:
                pbr_obj = dict(pbr)
                if with_tex:
                    pbr_obj["metallicRoughnessTexture"] = {"index": 0}
                doc = {
                    "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}],
                    "nodes": [{"mesh": 0}],
                    "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "TEXCOORD_0": 2}, "indices": 1, "material": 0}]}],
                    "materials": [{"pbrMetallicRoughness": pbr_obj}],
                    "buffers": [{"uri": "tri.bin", "byteLength": len(blob)}],
                    "bufferViews": bvs, "accessors": accs,
                }
                if with_tex:
                    doc["images"] = [{"uri": "mr.png"}]
                    doc["textures"] = [{"source": 0}]
                g = d / f"{name}.gltf"
                g.write_text(json.dumps(doc))
                pak = d / f"{name}.mpak"
                baker.bake_gltf_to_mpak(g, pak)
                entries = _read_mpak_entries(pak)
                mmat = _unpack_mmat(_mpak_get(entries, "materials.mmat"))[0]
                mips = _unpack_mtex_mips(_mpak_get(entries, "tex/0_nrm_arm.mtex"))
                return mmat, mips

            # Criterion 1: omitted factors vs explicit 1.0 must produce identical MMAT and identical mips
            omitted_mat, omitted_mips = bake_mat({}, "omitted", with_tex=True)
            ones_mat, ones_mips = bake_mat({"roughnessFactor": 1.0, "metallicFactor": 1.0}, "ones", with_tex=True)
            self.assertEqual(omitted_mat, ones_mat)
            self.assertEqual(omitted_mat[3], 1.0)
            self.assertEqual(omitted_mat[7], 1.0)
            self.assertEqual(len(omitted_mips), len(ones_mips))
            for (w0, h0, b0), (w1, h1, b1) in zip(omitted_mips, ones_mips, strict=True):
                self.assertEqual((w0, h0), (w1, h1))
                self.assertEqual(b0, b1)
                for p in range(0, len(b0), 4):
                    self.assertEqual(b0[p + 2], 128)
                    self.assertEqual(b0[p + 3], 192)

            # Criterion 2: roughness=0.5, metallic=0 (with map and without map) + untextured omitted defaults
            half_zero_mat, half_zero_mips = bake_mat({"roughnessFactor": 0.5, "metallicFactor": 0}, "half_zero", with_tex=True)
            self.assertAlmostEqual(half_zero_mat[3], 0.5, places=6)
            self.assertEqual(half_zero_mat[7], 0.0)
            for _w, _h, mb in half_zero_mips:
                for p in range(0, len(mb), 4):
                    self.assertEqual(mb[p + 2], 64)
                    self.assertEqual(mb[p + 3], 0)

            notex_omitted, _ = bake_mat({}, "notex_omitted", with_tex=False)
            self.assertEqual(notex_omitted[3], 1.0)
            self.assertEqual(notex_omitted[7], 1.0)
            notex_hz, _ = bake_mat({"roughnessFactor": 0.5, "metallicFactor": 0}, "notex_hz", with_tex=False)
            self.assertAlmostEqual(notex_hz[3], 0.5, places=6)
            self.assertEqual(notex_hz[7], 0.0)

    def test_issue_210_honors_texcoord_selector_and_diagnoses_unsupported_cases(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            uv0 = [(0.0, 0.0), (1.0, 0.0), (0.0, 1.0)]
            uv1 = [(0.25, 0.25), (0.75, 0.25), (0.25, 0.75)]
            blob, bvs, accs = _write_tri_bin(d, uv0=uv0, uv1=uv1)
            (d / "c.png").write_bytes(baker._encode_png_rgba(4, 4, bytes([255, 255, 255, 255] * 16)))
            (d / "mr.png").write_bytes(baker._encode_png_rgba(4, 4, bytes([0, 128, 192, 255] * 16)))

            def make_doc(bc_tc: int | None, mr_tc: int | None, include_uv1: bool = True) -> dict:
                attrs = {"POSITION": 0, "TEXCOORD_0": 2}
                if include_uv1:
                    attrs["TEXCOORD_1"] = 3
                bc_info: dict = {"index": 0}
                mr_info: dict = {"index": 1}
                if bc_tc is not None:
                    bc_info["texCoord"] = bc_tc
                if mr_tc is not None:
                    mr_info["texCoord"] = mr_tc
                return {
                    "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}],
                    "nodes": [{"mesh": 0}],
                    "meshes": [{"primitives": [{"attributes": attrs, "indices": 1, "material": 0}]}],
                    "materials": [{"pbrMetallicRoughness": {"baseColorTexture": bc_info, "metallicRoughnessTexture": mr_info}}],
                    "images": [{"uri": "c.png"}, {"uri": "mr.png"}],
                    "textures": [{"source": 0}, {"source": 1}],
                    "buffers": [{"uri": "tri.bin", "byteLength": len(blob)}],
                    "bufferViews": bvs, "accessors": accs,
                }

            # Criterion 1a: select TEXCOORD_1 on both color and metallic-roughness maps -> (0.25, 0.25)
            g1 = d / "uv1.gltf"
            g1.write_text(json.dumps(make_doc(1, 1)))
            pak = d / "uv.mpak"
            baker.bake_gltf_to_mpak(g1, pak)
            _, first_uv = _unpack_mmesh_meta_and_first_uv(_mpak_get(_read_mpak_entries(pak), "mesh/0.mmesh"))
            self.assertAlmostEqual(first_uv[0], 0.25, places=5)
            self.assertAlmostEqual(first_uv[1], 0.25, places=5)

            # Criterion 1b: omit selector -> TEXCOORD_0 (0.0, 0.0)
            g0 = d / "uv0.gltf"
            g0.write_text(json.dumps(make_doc(None, None)))
            baker.bake_gltf_to_mpak(g0, pak)
            _, first_uv0 = _unpack_mmesh_meta_and_first_uv(_mpak_get(_read_mpak_entries(pak), "mesh/0.mmesh"))
            self.assertAlmostEqual(first_uv0[0], 0.0, places=5)
            self.assertAlmostEqual(first_uv0[1], 0.0, places=5)
            known_good = pak.read_bytes()

            # Criterion 2a: request a missing set (TEXCOORD_1 absent) -> diagnostic & pack unchanged
            g_miss = d / "uv_missing.gltf"
            g_miss.write_text(json.dumps(make_doc(1, 1, include_uv1=False)))
            with self.assertRaisesRegex(ValueError, "TEXCOORD_1"):
                baker.bake_gltf_to_mpak(g_miss, pak)
            self.assertEqual(pak.read_bytes(), known_good)

            # Criterion 2b: request two different sets in the same primitive -> diagnostic & pack unchanged
            g_mixed = d / "uv_mixed.gltf"
            g_mixed.write_text(json.dumps(make_doc(0, 1, include_uv1=True)))
            with self.assertRaisesRegex(ValueError, "TEXCOORD_0.*TEXCOORD_1"):
                baker.bake_gltf_to_mpak(g_mixed, pak)
            self.assertEqual(pak.read_bytes(), known_good)


if __name__ == "__main__":
    unittest.main()
