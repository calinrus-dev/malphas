"""glTF 2.0 material defaults (#208, #209) and texture coordinate selection (#210) tests."""

from __future__ import annotations

import contextlib
import io
import json
import math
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

            def bake_mat(pbr: dict, name: str, with_tex: bool = True) -> tuple[tuple[float, ...], list[tuple[int, int, bytes]] | None]:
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
                self.assertEqual(baker.bake_gltf_to_mpak(g, pak)["textures"], int(with_tex))
                entries = _read_mpak_entries(pak)
                mmat = _unpack_mmat(_mpak_get(entries, "materials.mmat"))[0]
                mips = _unpack_mtex_mips(_mpak_get(entries, "tex/0_nrm_arm.mtex")) if with_tex else None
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

    def test_shared_texture_transform_is_applied_and_the_rest_is_reported(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            blob, bvs, accs = _write_tri_bin(d, uv0=[(0.0, 0.0), (1.0, 0.0), (0.0, 1.0)], uv1=[(0.25, 0.25), (0.75, 0.25), (0.25, 0.75)])
            (d / "c.png").write_bytes(baker._encode_png_rgba(4, 4, bytes([255] * 64)))
            (d / "mr.ktx2").write_bytes(baker.KTX2_IDENTIFIER + bytes(68))
            pak = d / "scene.mpak"

            def bake(color: dict, attributes: dict | None = None, sampler: dict | None = None, **material) -> tuple[tuple[float, float], str]:
                path, warnings = d / "scene.gltf", io.StringIO()
                path.write_text(json.dumps({
                    "asset": {"version": "2.0"}, "nodes": [{"mesh": 0}],
                    "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "TEXCOORD_0": 2, "TEXCOORD_1": 3, **(attributes or {})},
                                                "indices": 1, "material": 0}]}],
                    "materials": [{"pbrMetallicRoughness": {"baseColorTexture": {"index": 0, **color}, **material.pop("pbr", {})}, **material}],
                    "images": [{"uri": "c.png"}, {"uri": "mr.ktx2"}], "samplers": [sampler or {}],
                    "textures": [{"source": 0, "sampler": 0}, {"source": 1}],
                    "buffers": [{"uri": "tri.bin", "byteLength": len(blob)}], "bufferViews": bvs, "accessors": accs,
                }))
                with contextlib.redirect_stderr(warnings):
                    baker.bake_gltf_to_mpak(path, pak)
                return _unpack_mmesh_meta_and_first_uv(_mpak_get(_read_mpak_entries(pak), "mesh/0.mmesh"))[1], warnings.getvalue()

            moved = {"extensions": {"KHR_texture_transform": {
                "offset": [0.5, 0.25], "rotation": math.pi / 2, "scale": [2.0, 1.0], "texCoord": 1}}}
            # A quarter turn counter-clockwise with V down. The baker does not read occlusion maps, so theirs may differ.
            uv, warnings = bake(moved, normalTexture={"index": 0, **moved}, occlusionTexture={"index": 0, "texCoord": 1})
            self.assertAlmostEqual(uv[0], 0.75, places=5)
            self.assertAlmostEqual(uv[1], -0.25, places=5)
            self.assertEqual(warnings, "")
            with self.assertRaisesRegex(ValueError, "different KHR_texture_transform"):
                bake(moved, normalTexture={"index": 0, "texCoord": 1})
            with self.assertRaisesRegex(ValueError, "one KTX2 image"):
                bake({}, pbr={"metallicRoughnessTexture": {"index": 1}})
            _, warnings = bake(moved, attributes={"COLOR_0": 0}, sampler={"wrapS": 33071})
            self.assertIn("vertex colors", warnings)
            self.assertIn("clamped and mirrored textures", warnings)

    def test_issue_298_a_skin_under_a_moved_armature_is_placed_by_its_joints(self):
        ident = [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0]
        ibm_child = ident[:12] + [0.0, -1.0, 0.0, 1.0]
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            blob, bvs, accs = _write_tri_bin(d)
            # Every vertex follows the first listed joint, which is the child.
            for data, component, count, kind in ((bytes(12), 5121, 3, "VEC4"), (struct.pack("<12f", *[1.0, 0.0, 0.0, 0.0] * 3), 5126, 3, "VEC4"),
                                                 (struct.pack("<32f", *ibm_child, *ident), 5126, 2, "MAT4")):
                bvs.append({"buffer": 0, "byteOffset": len(blob), "byteLength": len(data)})
                accs.append({"bufferView": len(bvs) - 1, "componentType": component, "count": count, "type": kind})
                blob += data
            (d / "tri.bin").write_bytes(blob)

            def bake(nodes: list[dict], **options):
                path = d / "scene.gltf"
                path.write_text(json.dumps({
                    "asset": {"version": "2.0"}, "scenes": [{"nodes": [0, 1]}], "nodes": nodes,
                    "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "JOINTS_0": 2, "WEIGHTS_0": 3}, "indices": 1}]}],
                    "skins": [{"joints": [3, 2], "inverseBindMatrices": 4}],
                    "buffers": [{"uri": "tri.bin", "byteLength": len(blob)}], "bufferViews": bvs, "accessors": accs,
                }))
                return baker.load_gltf_or_glb_instanced(path, **options)

            nodes = [{"mesh": 0, "skin": 0, "translation": [7.0, 0.0, 0.0]}, {"translation": [3.0, 0.0, 0.0], "children": [2]},
                     {"children": [3]}, {"translation": [0.0, 1.0, 0.0]}]
            for instanced in (False, True):
                meshes, _, instances, _ = bake(nodes, instanced=instanced)
                self.assertEqual(meshes[0].positions[1], (1.0, 0.0, 0.0))
                self.assertEqual(instances[0].world_3x4, (1.0, 0.0, 0.0, 3.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0))
                skin = meshes[0].skin_blob
                self.assertEqual(struct.unpack_from("<2i", skin, 32), (-1, 0))
                self.assertEqual(struct.unpack_from("<f", skin, 40 + 19 * 4)[0], -1.0)  # The child's inverse bind moved with it.
                self.assertEqual(struct.unpack_from("<4H", skin, len(skin) - 16), (1, 1, 1, 1))

            identity = [{**nodes[0]}, {"children": [2]}, *nodes[2:]]
            self.assertEqual(bake(identity)[2], [])
            for broken, message in (
                ([*nodes[:3], {"matrix": ident}], "stores a matrix"),
                ([*nodes[:2], {"children": [4]}, nodes[3], {"children": [3]}], "is not a joint"),
                ([nodes[0], {"children": [2, 4]}, {}, {}, {"translation": [1.0, 0.0, 0.0], "children": [3]}], "different transforms"),
            ):
                with self.assertRaisesRegex(ValueError, message):
                    bake(broken)

    def test_primitives_that_share_vertices_keep_their_own(self):
        """Two triangles 100 m apart in one vertex buffer."""
        corners = [(0, 0, 0), (1, 0, 0), (0, 1, 0), (100, 0, 0), (101, 0, 0), (100, 1, 0)]
        blob = b"".join(struct.pack("<3f", *p) for p in corners) + struct.pack("<6I", 0, 1, 2, 3, 4, 5)
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "two.bin").write_bytes(blob)
            (d / "two.gltf").write_text(json.dumps({
                "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0}],
                "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "indices": i} for i in (1, 2)]}],
                "accessors": [
                    {"bufferView": 0, "componentType": 5126, "count": 6, "type": "VEC3"},
                    {"bufferView": 1, "componentType": 5125, "count": 3, "type": "SCALAR"},
                    {"bufferView": 1, "byteOffset": 12, "componentType": 5125, "count": 3, "type": "SCALAR"},
                ],
                "bufferViews": [
                    {"buffer": 0, "byteOffset": 0, "byteLength": 72}, {"buffer": 0, "byteOffset": 72, "byteLength": 24},
                ],
                "buffers": [{"uri": "two.bin", "byteLength": len(blob)}],
            }))
            baker.bake_gltf_to_mpak(d / "two.gltf", d / "two.mpak", instanced=True)
            entries = _read_mpak_entries(d / "two.mpak")
            for i, x in enumerate((0.0, 100.0)):
                mesh = _mpak_get(entries, f"mesh/{i}.mmesh")
                vertices, indices = struct.unpack_from("<2I", mesh, 16)
                lo, hi = struct.unpack_from("<3f", mesh, 32), struct.unpack_from("<3f", mesh, 48)
                self.assertEqual((vertices, indices, lo, hi), (3, 3, (x, 0.0, 0.0), (x + 1.0, 1.0, 0.0)))

    def test_generated_tangents_match_an_authored_one(self):
        # A front quad with V down, as every glTF exporter writes it. Its authored tangent is (1, 0, 0, +1).
        points = [(0.0, 0.0, 0.0), (1.0, 0.0, 0.0), (1.0, 1.0, 0.0), (0.0, 1.0, 0.0)]
        normals = [(0.0, 0.0, 1.0)] * 4
        for u, sign in ((lambda x: x, 1.0), (lambda x: 1.0 - x, -1.0)):
            uvs = [(u(x), 1.0 - y) for x, y, _ in points]
            tangents = baker.compute_tangents(points, normals, uvs, [0, 1, 2, 0, 2, 3])
            self.assertEqual(tangents, [(sign * (1.0 if sign > 0 else 0.5), 0.0, 0.0)] * 4)

    def test_sparse_accessor_overrides_values_and_zeros(self):
        data = struct.pack("<6f2H3f", 1, 2, 3, 4, 5, 6, 1, 0, 7, 8, 9)
        views = [{"buffer": 0, "byteLength": 24}, {"buffer": 0, "byteOffset": 24, "byteLength": 4},
                 {"buffer": 0, "byteOffset": 28, "byteLength": 12}]
        sparse = {"count": 1, "indices": {"bufferView": 1, "componentType": 5123}, "values": {"bufferView": 2}}
        accessor = {"componentType": 5126, "count": 2, "type": "VEC3", "sparse": sparse}
        for base, first in (({"bufferView": 0}, (1, 2, 3)), ({}, (0, 0, 0))):
            doc = {"bufferViews": views, "accessors": [{**accessor, **base}]}
            self.assertEqual(baker._decode_accessor(doc, [data], 0), [first, (7, 8, 9)])

    def test_texture_images_are_found_or_stop_the_bake(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            blob, bvs, accs = _write_tri_bin(d, uv0=[(0.0, 0.0), (1.0, 0.0), (0.0, 1.0)])
            red = bytes([200, 10, 10, 255] * 16)
            (d / "my tex.png").write_bytes(baker._encode_png_rgba(4, 4, red))
            doc = {
                "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}], "nodes": [{"mesh": 0}],
                "meshes": [{"primitives": [{"attributes": {"POSITION": 0, "TEXCOORD_0": 2}, "indices": 1, "material": 0}]}],
                "materials": [{"pbrMetallicRoughness": {"baseColorTexture": {"index": 0}}}],
                "images": [{"uri": "gone.png"}, {"uri": "my%20tex.png"}],
                "buffers": [{"uri": "tri.bin", "byteLength": len(blob)}], "bufferViews": bvs, "accessors": accs,
            }
            path, pak = d / "scene.gltf", d / "scene.mpak"
            for texture in ({"source": 1}, {"source": 0, "extensions": {"EXT_texture_webp": {"source": 1}}}):
                path.write_text(json.dumps({**doc, "textures": [texture]}))
                baker.bake_gltf_to_mpak(path, pak)
                albedo = _mpak_get(_read_mpak_entries(pak), "tex/0_albedo.mtex")
                self.assertEqual(_unpack_mtex_mips(albedo)[0][2], red)
            previous = pak.read_bytes()
            path.write_text(json.dumps({**doc, "textures": [{"source": 0}]}))
            with self.assertRaisesRegex(ValueError, "Texture 0 has a missing"):
                baker.bake_gltf_to_mpak(path, pak)
            self.assertEqual(pak.read_bytes(), previous)

    def test_meshes_and_placements_beyond_the_runtime_limits_are_refused(self):
        mesh = baker.BakedMesh("big", [(0.0, 0.0, 0.0)] * ((1 << 20) + 1), [], [], [], [], 0)
        with self.assertRaisesRegex(ValueError, "Mesh big has 1048577 vertices"):
            baker.pack_mmesh(mesh)
        placement = baker.BakedInstance((1.0, 0.0, 0.0, 0.0) * 3, 0, 1, 1)
        with self.assertRaisesRegex(ValueError, "65537 placements"):
            baker.pack_minst([placement] * (65536 + 1))


if __name__ == "__main__":
    unittest.main()
