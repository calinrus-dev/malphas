"""Compare flattened morphs with the same glTF nodes baked as instances."""
import contextlib
import io
import json
from pathlib import Path
import struct
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import malphas_baker as baker


class MorphTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "tri.gltf"
        # Reuse the positions as deltas. The normal target turns +Z into +X.
        data = [1, 0, 0, 0, 1, 0, 0, 0, 0] + [0, 0, 1] * 3 + [1, 0, -1] * 3
        self.path.with_suffix(".bin").write_bytes(struct.pack("<27f", *data))
        node = {"mesh": 0, "scale": [2, 3, 4], "weights": [.75]}
        self.path.write_text(json.dumps({
            "asset": {"version": "2.0"}, "scenes": [{"nodes": [0, 1, 2]}], "scene": 0,
            "nodes": [node, dict(node, translation=[3, 0, 0]),
                      {"mesh": 0, "scale": [2, 3, 4], "rotation": [.5] * 4}],
            "meshes": [{"weights": [.25], "primitives": [{"attributes": {"POSITION": 0, "NORMAL": 1},
                                                          "targets": [{"POSITION": 0, "NORMAL": 2}]}]}],
            "buffers": [{"uri": "tri.bin", "byteLength": 108}],
            "bufferViews": [{"buffer": 0, "byteOffset": i * 36, "byteLength": 36} for i in range(3)],
            "accessors": [{"bufferView": i, "componentType": 5126, "count": 3, "type": "VEC3"} for i in range(3)],
        }))

    def test_flattened(self):
        meshes, _ = baker.load_gltf_or_glb(self.path)
        for mesh, x, result in zip(meshes[:2], (2, 5), (3.5, 6.5), strict=True):
            weight, dx, dy, dz = struct.unpack_from("<4f", mesh.morph_blob, 32)
            self.assertEqual((mesh.positions[0], dx, dy, dz, weight), ((x, 0, 0), 2, 0, 0, .75))
            self.assertEqual(mesh.positions[0][0] + weight * dx, result)
        rotated = meshes[2]  # The rotation sends X to Y and Y to Z.
        weight, *delta = struct.unpack_from("<19f", rotated.morph_blob, 32)
        self.assertEqual(weight, .25)
        self.assertEqual(delta[9:12], [-1, 2, 0])  # Same inverse transpose and divisor as the base normal.
        for i, expected in enumerate(((0, 2.5, 0), (0, 0, 3.75), (0, 0, 0))):
            self.assertEqual(tuple(p + weight * delta[i*3+j] for j, p in enumerate(rotated.positions[i])), expected)

    def test_instanced(self):
        meshes, _, instances, _ = baker.load_gltf_or_glb_instanced(self.path, instanced=True)
        self.assertEqual([i.mesh_id for i in instances], [0, 0, 1])
        for mesh, weight in zip(meshes, (.75, .25), strict=True):
            self.assertEqual(struct.unpack_from("<4f", mesh.morph_blob, 32), (weight, 1, 0, 0))
            self.assertEqual(struct.unpack_from("<3f", mesh.morph_blob, 72), (1, 0, -1))

    def test_normalize_unit(self):
        meshes, _ = baker.load_gltf_or_glb(self.path, normalize_unit=True)
        self.assertAlmostEqual(struct.unpack_from("<f", meshes[0].morph_blob, 36)[0], 2 / 5)
        local, _, instances, _ = baker.load_gltf_or_glb_instanced(self.path, normalize_unit=True, instanced=True)
        self.assertEqual([i.mesh_id for i in instances], [0, 0, 1])
        for flat, inst in zip(meshes, instances, strict=True):
            mesh = local[inst.mesh_id]
            weight, *local_delta = struct.unpack_from("<4f", mesh.morph_blob, 32)
            self.assertEqual(local_delta, [1, 0, 0])
            posed = [x + weight * d for x, d in zip(mesh.positions[0], local_delta, strict=True)] + [1]
            for axis, delta in enumerate(struct.unpack_from("<3f", flat.morph_blob, 36)):
                row = inst.world_3x4[4*axis:4*axis+4]
                actual = sum(a * x for a, x in zip(row, posed, strict=True))
                self.assertAlmostEqual(actual, flat.positions[0][axis] + weight * delta)

    def test_translated_unit_triangle(self):
        doc = json.loads(self.path.read_text())
        doc["nodes"] = [{"mesh": 0, "translation": [3, 0, 0]}]
        doc["scenes"][0]["nodes"] = [0]
        self.path.write_text(json.dumps(doc))
        flat, _ = baker.load_gltf_or_glb(self.path, normalize_unit=True)
        for normalize, bounds in ((False, [3, 4]), (True, [-.5, .5])):
            meshes, _, instances, _ = baker.load_gltf_or_glb_instanced(self.path, normalize_unit=normalize, instanced=True)
            a, b, c, t = instances[0].world_3x4[:4]
            xs = [a*x + b*y + c*z + t for x, y, z in meshes[0].positions]
            self.assertEqual([min(xs), max(xs)], bounds)
            if normalize:
                self.assertEqual(xs, [p[0] for p in flat[0].positions])

    def add_keys(self, doc, end):
        """Accessors 3 and 4: the times 0 and 1, and weights that go from 0 to `end`."""
        keys = struct.pack(f"<{2 + 2 * len(end)}f", 0, 1, *[0] * len(end), *end)
        buffer = self.path.with_suffix(".bin")
        buffer.write_bytes(buffer.read_bytes()[:108] + keys)
        doc["buffers"][0]["byteLength"] = 108 + len(keys)
        for offset, size, count in ((108, 8, 2), (116, 8 * len(end), 2 * len(end))):
            doc["bufferViews"].append({"buffer": 0, "byteOffset": offset, "byteLength": size})
            doc["accessors"].append({"bufferView": len(doc["bufferViews"]) - 1, "componentType": 5126, "count": count, "type": "SCALAR"})

    def test_weight_clip(self):
        """A node with a `weights` channel gets its own mesh, without a skin. Five weights take two channels."""
        doc = json.loads(self.path.read_text())
        doc["nodes"] = [{"mesh": 0}, {"mesh": 0}, {"mesh": 0}]
        doc["meshes"][0] = {"primitives": [{"attributes": {"POSITION": 0}, "targets": [{"POSITION": 0}] * 5}]}
        end = [i / 8 for i in range(1, 6)]
        self.add_keys(doc, end)
        doc["animations"] = [{
            "name": "smile", "samplers": [{"input": 3, "output": 4}],
            "channels": [{"sampler": 0, "target": {"node": 1, "path": path}} for path in ("translation", "weights")],
        }]
        self.path.write_text(json.dumps(doc))
        errors = io.StringIO()
        with contextlib.redirect_stderr(errors):
            _, _, instances, clips = baker.load_gltf_or_glb_instanced(self.path, instanced=True)
        self.assertEqual([i.mesh_id for i in instances], [0, 1, 0])
        self.assertIn("animation 0 (smile) drops channels 0: requires VEC3 values", errors.getvalue())
        self.assertEqual(struct.unpack_from("<8I", clips[0], 32), (1, 3, 0, 2, 1, 4, 2, 2))
        self.assertEqual(struct.unpack_from("<20f", clips[0], 64), (0, 1, 0, 1, *[0] * 4, *end[:4], *[0] * 4, end[4], 0, 0, 0))

        doc["accessors"][4]["count"] = 9
        self.path.write_text(json.dumps(doc))
        with contextlib.redirect_stderr(errors), self.assertRaisesRegex(ValueError, "smile.*requires 5 weights per key"):
            baker.load_gltf_or_glb_instanced(self.path, instanced=True)
        doc["accessors"][4]["count"] = 10
        for mode in ("STEP", "CUBICSPLINE"):
            doc["animations"][0]["samplers"][0]["interpolation"] = mode
            self.path.write_text(json.dumps(doc))
            with contextlib.redirect_stderr(errors), self.assertRaisesRegex(ValueError, f"smile.*\\(weights\\).*'{mode}'"):
                baker.load_gltf_or_glb_instanced(self.path, instanced=True)

    def test_capacity_of_animated_nodes(self):
        """Nodes with equal weights share a mesh, but not if each has its own `weights` channel."""
        source = self.path.read_text()
        for count in (16, 17):
            doc = json.loads(source)
            doc["nodes"] = [{"mesh": 0}] * count
            doc["scenes"][0]["nodes"] = list(range(count))
            self.add_keys(doc, [1])
            channels = [{"sampler": 0, "target": {"node": i, "path": "weights"}} for i in range(count)]
            doc["animations"] = [{"samplers": [{"input": 3, "output": 4}], "channels": channels}]
            self.path.write_text(json.dumps(doc))
            if count == 16:
                _, _, instances, _ = baker.load_gltf_or_glb_instanced(self.path, instanced=True)
                self.assertEqual([i.mesh_id for i in instances], list(range(16)))
            else:
                with self.assertRaisesRegex(ValueError, "16 animated"):
                    baker.load_gltf_or_glb_instanced(self.path, instanced=True)

    def test_capacity(self):
        pak = self.path.with_suffix(".mpak")
        for count, targets in ((16, 8), (17, 1), (1, 9)):
            doc = json.loads(self.path.read_text())
            doc["nodes"] = [{"mesh": 0, "weights": [i / 16] * targets} for i in range(count)]
            doc["scenes"][0]["nodes"] = list(range(count))
            doc["meshes"][0] = {"primitives": [{"attributes": {"POSITION": 0}, "targets": [{"POSITION": 0}] * targets}]}
            self.path.write_text(json.dumps(doc))
            if count == 16:
                self.assertEqual(baker.bake_gltf_to_mpak(self.path, pak, instanced=True)["morphs"], 16)
                previous = pak.read_bytes()
            else:
                with self.subTest(count=count, targets=targets), self.assertRaisesRegex(ValueError, "16 animated|8 morph"):
                    baker.bake_gltf_to_mpak(self.path, pak, instanced=True)
                self.assertEqual(pak.read_bytes(), previous)
