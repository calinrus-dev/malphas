"""A selected glTF primitive must never disappear from a successful bake."""
import json
from pathlib import Path
import struct
import tempfile
import unittest

from test_punctual_bench import baker, fixture


class PrimitiveModeTest(unittest.TestCase):
    def test_unsupported_modes_preserve_archive(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = fixture(Path(tmp), [], [{}])
            pak = path.with_suffix(".mpak")
            baker.bake_gltf_to_mpak(path, pak)
            previous = pak.read_bytes()
            doc = json.loads(path.read_text())
            doc["nodes"] = [{"mesh": 1, "scale": [-1, 1, 1]}, {"mesh": 1}]
            data = struct.pack("<12f4B", -5, -5, -1, 5, -5, -1, -5, 5, -1, 5, 5, -1, 0, 1, 2, 3)
            (path.parent / "pos.bin").write_bytes(data)
            doc["buffers"][0]["byteLength"] = len(data)
            doc["bufferViews"] = [dict(buffer=0, byteLength=48), dict(buffer=0, byteOffset=48, byteLength=4)]
            doc["accessors"][0]["count"] = 3
            doc["accessors"].extend([dict(doc["accessors"][0], count=4),
                                     dict(bufferView=1, componentType=5121, count=4, type="SCALAR")])
            triangle = doc["meshes"][0]["primitives"][0]
            strip = {"mode": 5, "attributes": {"POSITION": 1}}
            doc["meshes"].append({})
            for primitives in ([triangle, strip], [triangle, dict(strip, indices=2)], [strip]):
                doc["meshes"][1]["primitives"] = primitives
                path.write_text(json.dumps(doc))
                for instanced in (False, True):
                    with self.subTest(primitives=primitives, instanced=instanced):
                        with self.assertRaisesRegex(ValueError, f"mesh 1, primitive {len(primitives)-1}.*mode 5"):
                            baker.bake_gltf_to_mpak(path, pak, instanced=instanced)
                        self.assertEqual(pak.read_bytes(), previous)
