"""glTF scene selection, world transforms and packed punctual light records."""
import json
import math
from pathlib import Path
import struct
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import malphas_baker as baker

EXT = "KHR_lights_punctual"


def fixture(folder, lights, nodes):
    points = [(-5, -5, -1), (5, -5, -1), (5, 5, -1), (-5, 5, -1)]
    (folder / "pos.bin").write_bytes(b"".join(struct.pack("<3f", *points[i]) for i in [0, 1, 2, 2, 3, 0]))
    path = folder / "scene.gltf"
    path.write_text(json.dumps({
        "asset": {"version": "2.0"}, "extensionsUsed": [EXT], "extensions": {EXT: {"lights": lights}},
        "scene": 0, "scenes": [{"nodes": [0, 1]}], "nodes": [{"mesh": 0}, *nodes],
        "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "material": 0}]}],
        "materials": [{"pbrMetallicRoughness": {"baseColorFactor": [.2, .7, .2, 1], "metallicFactor": 0}}],
        "buffers": [{"uri": "pos.bin", "byteLength": 72}],
        "bufferViews": [{"buffer": 0, "byteLength": 72}],
        "accessors": [{"bufferView": 0, "componentType": 5126, "count": 6, "type": "VEC3",
                       "min": [-5, -5, -1], "max": [5, 5, -1]}],
    }))
    return path


def node(index, **transform):
    return {"extensions": {EXT: {"light": index}}, **transform}


class PunctualTest(unittest.TestCase):
    def test_normalized_instances_and_point(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = fixture(Path(tmp), [{"type": "point", "range": 6, "intensity": 20}],
                           [node(0, mesh=0, translation=[15, 0, 0], scale=[-2, 1, 1])])
            flat_lights, lights = [], []
            flat, _, _, _ = baker.load_gltf_or_glb_instanced(path, normalize_unit=True, lights_out=flat_lights)
            meshes, _, instances, _ = baker.load_gltf_or_glb_instanced(
                path, normalize_unit=True, instanced=True, lights_out=lights)
            self.assertEqual((len(meshes), len(instances)), (1, 2))
            for mesh, inst in zip(flat, instances, strict=True):
                for p, q in zip(meshes[0].positions, mesh.positions, strict=True):
                    for axis in range(3):
                        a, b, c, t = inst.world_3x4[4*axis:4*axis+4]
                        self.assertAlmostEqual(a*p[0] + b*p[1] + c*p[2] + t, q[axis])
            self.assertEqual(lights, flat_lights)
            point = struct.unpack("<13fIIf", lights[0])
            for actual, expected in zip(point[:4], (1/6, 0, 1/30, 1/5), strict=True):
                self.assertAlmostEqual(actual, expected)
            self.assertEqual(point[7], 20)

    def test_world_lights(self):
        lights = [{"type": "point", "range": 8, "intensity": 20, "color": [0, .5, 1]},
                  {"type": "directional"}, {"type": "spot", "spot": {"outerConeAngle": 1}}]
        root = {"translation": [1, 2, 3], "scale": [2, 2, 2], "rotation": [0, 1, 0, 0],
                "children": [2, 3, 4, 5]}
        nodes = [root, node(0, translation=[1, 0, 2]), node(1), node(2), node(0), node(2)]
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            path = fixture(d, lights, nodes)
            pak = d / "scene.mpak"
            stats = baker.bake_gltf_to_mpak(path, pak)
            self.assertEqual((stats["instances"], stats["lights"]), (1, 4))
            raw = pak.read_bytes()
            count, _, toc = struct.unpack_from("<IIQ", raw, 16)
            entries = [struct.unpack_from("<QQQII", raw, toc + i*32) for i in range(count)]
            _, offset, size, kind, _ = next(e for e in entries if e[0] == baker.fnv1a_64(b"lights.bin"))
            self.assertEqual((kind, size), (10, 4*64))
            point, sun, spot, other = struct.iter_unpack("<13fIIf", raw[offset:offset+size])
            self.assertEqual(point[:8], (-1, 2, -1, 8, 0, .5, 1, 20))
            self.assertEqual(other[:4], (1, 2, 3, 8))
            self.assertEqual(sun[4:11], (1, 1, 1, 1, 0, 0, 1))
            self.assertGreater(spot[3], 1e30)
            self.assertEqual(spot[8:12], (0, 0, 1, 1))
            self.assertAlmostEqual(spot[12], math.cos(1))
            self.assertEqual([x[13:15] for x in (point, sun, spot)], [(1, 3), (0, 3), (2, 3)])

    def test_capacity_and_dark_lights(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = {"children": list(range(2, 1026))}
            lights = [{"type": "spot", "intensity": 0}]
            path = fixture(Path(tmp), lights, [root] + [node(0)]*1024)
            records = []
            baker.load_gltf_or_glb_instanced(path, instanced=True, lights_out=records)
            self.assertEqual(len(records), 1024)
            spot = struct.unpack("<13fIIf", records[0])
            self.assertEqual(spot[14], 0)
            self.assertAlmostEqual(spot[12], math.cos(math.pi/4))

    def test_invalid_light_keeps_existing_pack(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            pak = d / "scene.mpak"
            pak.write_bytes(b"keep")
            for desc, index in (({"type": "area"}, 0), ({"type": "point"}, -1),
                                ({"type": "point", "range": 0}, 0), ({"type": "point", "color": [2, 0, 0]}, 0),
                                ({"type": "spot", "spot": {"innerConeAngle": 1}}, 0)):
                with self.subTest(desc=desc, index=index), self.assertRaises(ValueError):
                    baker.bake_gltf_to_mpak(fixture(d, [desc], [node(index)]), pak)
            root = {"children": list(range(2, 1027))}
            with self.assertRaisesRegex(ValueError, "1024"):
                baker.bake_gltf_to_mpak(fixture(d, [{"type": "point"}], [root] + [node(0)]*1025), pak)
            self.assertEqual(pak.read_bytes(), b"keep")
