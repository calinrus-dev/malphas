"""glTF emission maps must survive packing independently of the material factor."""
import json
from pathlib import Path
import struct
import tempfile
import unittest

from test_punctual_bench import baker, fixture


def panel(folder, kind="png", blend=False):
    path = fixture(folder, [], [{}])
    doc = json.loads(path.read_text())
    row = bytes([255, 0, 0, 0] * 12 + [0, 0, 0, 255] * 8 + [0, 255, 0, 0] * 12)
    pixels = row * 32
    image = folder / ("panel." + kind)
    image.write_bytes(baker._encode_png_rgba(32, 32, pixels) if kind == "png" else
                      baker.pack_ktx2(32, 32, True, pixels, compress_bc7=False))
    doc["images"] = [{"uri": image.name}]
    doc["textures"] = [{"source": 0}]
    mat = doc["materials"][0]
    mat["pbrMetallicRoughness"]["baseColorFactor"] = [0, 0, 0, 1]
    mat.update(emissiveFactor=[.5, .25, 1], emissiveTexture={"index": 0},
               extensions={"KHR_materials_emissive_strength": {"emissiveStrength": 2}},
               alphaMode="BLEND" if blend else "OPAQUE")
    doc["extensionsUsed"] = ["KHR_materials_emissive_strength"]
    doc.pop("extensions")
    (folder / "uv.bin").write_bytes(struct.pack("<12f", 0, 0, 1, 0, 1, 1, 1, 1, 0, 1, 0, 0))
    doc["buffers"].append({"uri": "uv.bin", "byteLength": 48})
    doc["bufferViews"].append({"buffer": 1, "byteLength": 48})
    doc["accessors"].append({"bufferView": 1, "componentType": 5126, "count": 6, "type": "VEC2"})
    doc["meshes"][0]["primitives"][0]["attributes"]["TEXCOORD_0"] = 1
    path.write_text(json.dumps(doc))
    return path


class EmissionTest(unittest.TestCase):
    def test_texture_and_factor(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            for ext in ("png", "ktx2"):
                path = panel(d, ext)
                pak = d / "panel.mpak"
                stats = baker.bake_gltf_to_mpak(path, pak)
                self.assertEqual((stats["instances"], stats["textures"], stats["ktx2_passthrough"]), (1, 3, int(ext == "ktx2")))
                raw = pak.read_bytes()
                toc = struct.unpack_from("<Q", raw, 24)[0]
                entries = {h: raw[o:o+n] for h, o, n, _, _ in struct.iter_unpack("<QQQII", raw[toc:])}
                mat = entries[baker.fnv1a_64(b"materials.mmat")]
                self.assertEqual(struct.unpack_from("<3f", mat, 48), (1, .5, 2))
                data = entries[baker.fnv1a_64(b"tex/0_emission.ktx2")]
                self.assertEqual(struct.unpack_from("<I", data, 12)[0], baker.VK_FORMAT_RGBA8_SRGB)
                offset = struct.unpack_from("<Q", data, 80)[0]
                self.assertEqual(data[offset:offset+3], bytes([255, 0, 0]))
                self.assertEqual(data[offset+124:offset+127], bytes([0, 255, 0]))
                if ext == "ktx2":
                    self.assertEqual(data, (d / "panel.ktx2").read_bytes())

    def test_unsupported(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            path = panel(d)
            doc = json.loads(path.read_text())
            del doc["meshes"][0]["primitives"][0]["attributes"]["TEXCOORD_0"]
            path.write_text(json.dumps(doc))
            with self.assertRaisesRegex(ValueError, "TEXCOORD_0"):
                baker.bake_gltf_to_mpak(path, d / "panel.mpak")
            for info in ({"index": 9}, {"index": 0, "texCoord": 1}, {"index": 0}):
                path = panel(d, "ktx2")
                doc = json.loads(path.read_text())
                doc["materials"][0]["emissiveTexture"] = info
                path.write_text(json.dumps(doc))
                (d / "panel.ktx2").write_bytes(baker.pack_ktx2(8, 8, False, bytes(256), compress_bc7=False))
                with self.assertRaisesRegex(ValueError, "emission|Emission"):
                    baker.bake_gltf_to_mpak(path, d / "panel.mpak")
