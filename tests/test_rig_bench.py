"""Pose the meshes of a baked glTF with two skins and two animated rigid nodes as the runtime does, by joint index."""
import contextlib
import io
import json
import math
from pathlib import Path
import struct
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import malphas_baker as baker

PATHS = ("translation", "rotation", "scale")
ARM, PROP, TAIL, HINGE = range(4)  # Baked meshes, in the order of the scene
REST = {ARM: (1, 1, 0), PROP: (2, 1, 0), TAIL: (6, 0, 0), HINGE: (0, 5, 0)}  # First vertex of each one
END = {ARM: (1, 2, 0), PROP: (2, 2, 0), TAIL: (6, 0, 4), HINGE: (0, 5, 3)}


def moved(x, y, z):
    return [*baker._mat4_ident()[:12], x, y, z, 1]


def column_major(rows):
    return [v for c in range(4) for v in (rows[c], rows[4 + c], rows[8 + c], float(c == 3))]


class RigTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "rig.gltf"
        self.parts, self.accessors = [], []
        attributes = {"POSITION": self.add("VEC3", "f", 5126, [(1, 0, 0), (0, 1, 0), (0, 0, 0)])}
        skinned = {**attributes, "JOINTS_0": self.add("VEC4", "H", 5123, [(0, 0, 0, 0)] * 3),
                   "WEIGHTS_0": self.add("VEC4", "f", 5126, [(1, 0, 0, 0)] * 3)}
        self.times = self.add("SCALAR", "f", 5126, [(0,), (1,)])
        inverses = self.add("MAT4", "f", 5126, [moved(0, -1, 0), moved(-5, 0, 0)])
        self.doc = {
            "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0, 1, 3, 4, 6]}],
            "nodes": [
                {"mesh": 0, "skin": 0}, {"children": [2]}, {"translation": [0, 1, 0], "children": [7]},
                {"mesh": 0, "skin": 1}, {"translation": [5, 0, 0], "children": [5]}, {"translation": [0, 1, 0]},
                {"mesh": 1, "name": "hinge", "translation": [0, 3, 0], "rotation": [0, 0, 0.5 ** 0.5, 0.5 ** 0.5], "scale": [2, 2, 2]},
                {"mesh": 1, "name": "prop", "translation": [1, 0, 0]},
            ],
            "skins": [{"joints": [2, 1]}, {"joints": [5, 4], "inverseBindMatrices": inverses}],
            "meshes": [{"primitives": [{"attributes": skinned}]}, {"primitives": [{"attributes": attributes}]}],
            "animations": [self.clip("move", {2: (0, 2, 0), 5: (0, 1, 4), 6: (0, 3, 3)})],
        }

    def add(self, kind, code, component, rows):
        self.parts.append(struct.pack(f"<{len(rows) * len(rows[0])}{code}", *(v for row in rows for v in row)))
        self.accessors.append({"bufferView": len(self.parts) - 1, "componentType": component, "count": len(rows), "type": kind})
        return len(self.parts) - 1

    def clip(self, name, ends, **sampler):
        """Moves each node in 1 s from the origin to its end."""
        samplers = [{"input": self.times, "output": self.add("VEC3", "f", 5126, [(0, 0, 0), end]), **sampler} for end in ends.values()]
        channels = [{"sampler": i, "target": {"node": node, "path": "translation"}} for i, node in enumerate(ends)]
        return {"name": name, "samplers": samplers, "channels": channels}

    def write(self):
        blob, views = b"", []
        for part in self.parts:
            views.append({"buffer": 0, "byteOffset": len(blob), "byteLength": len(part)})
            blob += part
        self.path.with_suffix(".bin").write_bytes(blob)
        self.path.write_text(json.dumps({
            **self.doc, "accessors": self.accessors, "bufferViews": views,
            "buffers": [{"uri": "rig.bin", "byteLength": len(blob)}],
        }))

    def load(self, **options):
        """What the baker returns, and its warnings."""
        self.write()
        errors = io.StringIO()
        with contextlib.redirect_stderr(errors):
            return baker.load_gltf_or_glb_instanced(self.path, **options), errors.getvalue()

    def first_vertex(self, baked, mesh_id, clip=None):
        """Where it is at the last key of a clip, or at rest."""
        meshes, _, instances, clips = baked
        mesh = meshes[mesh_id]
        matrix = next((column_major(i.world_3x4) for i in instances if i.mesh_id == mesh_id), baker._mat4_ident())
        if mesh.skin_blob is not None:
            count = struct.unpack_from("<I", mesh.skin_blob, 16)[0]
            at = 32 + 4 * count
            parents = struct.unpack_from(f"<{count}i", mesh.skin_blob, 32)
            inverses = [struct.unpack_from("<12f", mesh.skin_blob, at + 48 * j) for j in range(count)]
            joints = []
            for j in range(count):
                trs = struct.unpack_from("<10f", mesh.skin_blob, at + 48 * count + 40 * j)
                joints.append({"translation": trs[:3], "rotation": trs[3:7], "scale": trs[7:]})
            for joint, path, offset, keys in self.channels(clips[clip]) if clip is not None else ():
                if joint < count and path < 3:
                    channel_count, key_count = struct.unpack_from("<2I", clips[clip], 12)
                    value = 32 + 16 * channel_count + 4 * key_count + 16 * (offset + keys - 1)
                    joints[joint][PATHS[path]] = struct.unpack_from("<4f", clips[clip], value)
            worlds = []
            for j, parent in enumerate(parents):
                self.assertLess(parent, j)
                local = baker._mat4_from_node(joints[j])
                worlds.append(baker._mat4_mul(worlds[parent], local) if parent >= 0 else local)
            joint = struct.unpack_from("<H", mesh.skin_blob, at + 88 * count)[0]
            matrix = baker._mat4_mul(matrix, baker._mat4_mul(worlds[joint], column_major(inverses[joint])))
        return tuple(round(v, 4) for v in baker._mat4_points(matrix, mesh.positions[:1])[0])

    @staticmethod
    def channels(clip):
        return [struct.unpack_from("<4I", clip, 32 + 16 * i) for i in range(struct.unpack_from("<I", clip, 12)[0])]

    def test_every_skin_and_rigid_node_moves(self):
        for instanced in (False, True):
            baked, warnings = self.load(instanced=instanced)
            self.assertEqual(warnings, "")
            self.assertEqual(len(baked[0]), 4)
            for mesh in range(4):
                with self.subTest(mesh=mesh, instanced=instanced):
                    self.assertEqual(self.first_vertex(baked, mesh), REST[mesh])
                    self.assertEqual(self.first_vertex(baked, mesh, clip=0), END[mesh])

    def test_a_unit_scale_keeps_the_motion_in_proportion(self):
        baked, _ = self.load(normalize_unit=True)
        scale = (self.first_vertex(baked, TAIL)[0] - self.first_vertex(baked, ARM)[0]) / 5
        self.assertAlmostEqual(self.first_vertex(baked, HINGE, clip=0)[2] - self.first_vertex(baked, HINGE)[2], 3 * scale, places=3)

    def test_the_bounds_of_a_rigid_node_cover_its_clips(self):
        """Halfway through a half turn about Y, the first vertex of the hinge is outside the box of both keys."""
        spin = self.add("VEC4", "f", 5126, [(0, 0, 0, 1), (0, 1, 0, 0)])
        self.doc["animations"].append({
            "samplers": [{"input": self.times, "output": spin}],
            "channels": [{"sampler": 0, "target": {"node": 6, "path": "rotation"}}],
        })
        for instanced in (False, True):
            meshes = self.load(instanced=instanced)[0][0]
            self.assertEqual(meshes[ARM].swept, [])
            for mesh, points in ((PROP, [REST[PROP], END[PROP]]), (HINGE, [REST[HINGE], END[HINGE], (0, 3, -2)])):
                *low, radius, hx, hy, hz = struct.unpack_from("<7f", baker.pack_mmesh(meshes[mesh]), 32)
                high = (hx, hy, hz)
                center = [(a + b) / 2 for a, b in zip(low, high)]
                for point in points:
                    with self.subTest(mesh=mesh, point=point, instanced=instanced):
                        self.assertTrue(all(a - 1e-5 <= p <= b + 1e-5 for a, p, b in zip(low, point, high)), (low, high))
                        self.assertLessEqual(math.dist(center, point), radius + 1e-5)

    def test_the_bounds_of_a_turning_chain_match_its_reach(self):
        """Twelve joints that turn, 1 m apart. The far corner of the triangle's box (1, 1, 0) is sqrt(2) m from the last joint."""
        spin = self.add("VEC4", "f", 5126, [(0, 0, 0, 1), (0, 1, 0, 0)])
        self.doc["nodes"] = [{"translation": [1, 0, 0], "children": [i + 1]} for i in range(11)]
        self.doc["nodes"].append({"translation": [1, 0, 0], "mesh": 1})
        self.doc["scenes"][0]["nodes"] = [0]
        del self.doc["skins"]
        self.doc["animations"] = [{
            "samplers": [{"input": self.times, "output": spin}],
            "channels": [{"sampler": 0, "target": {"node": node, "path": "rotation"}} for node in range(12)],
        }]
        meshes = self.load(instanced=True)[0][0]
        *low, _, hx, hy, hz = struct.unpack_from("<7f", baker.pack_mmesh(next(mesh for mesh in meshes if mesh.swept)), 32)
        reach = 11 + math.sqrt(2)
        for got, want in zip((*low, hx, hy, hz), (1 - reach, -reach, -reach, 1 + reach, reach, reach)):
            self.assertAlmostEqual(got, want, places=4)

    def test_skins_share_joints(self):
        self.doc["skins"][1]["joints"] = [2, 1]
        baked, _ = self.load(instanced=True)
        self.assertEqual([struct.unpack_from("<I", baked[0][mesh].skin_blob, 16)[0] for mesh in (ARM, TAIL)], [2, 2])
        self.assertEqual((self.first_vertex(baked, TAIL), self.first_vertex(baked, TAIL, clip=0)), ((1, 0, 0), (1, 1, 0)))
        self.assertEqual(self.first_vertex(baked, ARM, clip=0), END[ARM])

        # The joints of the first skin are in the table without the one above them.
        self.doc["nodes"].append({"children": [1]})
        self.doc["scenes"][0]["nodes"][1] = 8
        self.doc["skins"][1]["joints"] = [2, 1, 8]
        baked, warnings = self.load(instanced=True)
        self.assertIn("skin 1 keep the rest pose: it has a joint above those of the first skin", warnings)
        self.assertEqual(self.first_vertex(baked, TAIL, clip=0), (1, 0, 0))
        self.assertEqual(self.first_vertex(baked, ARM, clip=0), END[ARM])

        # The second skin adds the root and the body, both at the origin, above the head of the first one.
        root, body, head = 8, 1, 2
        self.doc["skins"] = [{"joints": [head]}, {"joints": [root, body]}, {"joints": [root, body, head]}]
        self.doc["scenes"][0]["nodes"].append(len(self.doc["nodes"]))
        self.doc["nodes"].append({"mesh": 0, "skin": 2})
        self.doc["animations"].append(self.clip("root", {root: (0, 0, 2)}))
        self.assertIn("skin 2 keep the rest pose: it has a joint above those of the first skin", self.load(instanced=True)[1])

    def test_the_first_skin_keeps_its_indexes(self):
        shared, _ = self.load(instanced=True)
        self.assertEqual(len(self.channels(shared[3][0])), 3)
        self.doc["nodes"][3:] = [{}] * 5
        self.doc["nodes"][2].pop("children")
        alone, _ = self.load(instanced=True)
        self.assertEqual(shared[0][ARM].skin_blob, alone[0][ARM].skin_blob)
        self.assertEqual(self.channels(shared[3][0])[0], self.channels(alone[3][0])[0])

    def test_what_exceeds_the_joints_rests(self):
        """The second skin lists 256 joints, and the first one has two already."""
        nodes = self.doc["nodes"]
        extra = range(len(nodes), len(nodes) + 254)
        nodes += [{}] * 254
        nodes[4]["children"] += extra
        self.doc["skins"][1]["joints"] += extra
        baked, warnings = self.load(instanced=True)
        self.assertIn("skin 1 keep the rest pose: the scene exceeds 256 joints", warnings)
        for mesh in range(4):
            self.assertEqual(self.first_vertex(baked, mesh, clip=0), REST[mesh] if mesh == TAIL else END[mesh])

    def test_what_exceeds_the_animated_meshes_rests(self):
        """Four animated meshes, and 13 more hinges. The 17th stays as it is."""
        nodes, ends = self.doc["nodes"], {}
        for i in range(13):
            ends[len(nodes)] = (0, 3, 3)
            self.doc["scenes"][0]["nodes"].append(len(nodes))
            nodes.append({**nodes[6], "name": f"hinge {i}"})
        self.doc["animations"].append(self.clip("more", ends))
        baked, warnings = self.load(instanced=True)
        self.assertEqual(sum(mesh.skin_blob is not None for mesh in baked[0]), 16)
        self.assertIn("node 20 (hinge 12) keep the rest pose: the scene exceeds 16 animated meshes", warnings)
        for mesh in (HINGE + 12, HINGE + 13):
            self.assertEqual(self.first_vertex(baked, mesh, clip=1), END[HINGE] if mesh == HINGE + 12 else REST[HINGE])

        # A skin rests as a whole.
        self.doc["meshes"].append({"primitives": self.doc["meshes"][0]["primitives"] * 17})
        nodes[3]["mesh"] = 2
        try:
            baked, warnings = self.load(instanced=True)
        except ValueError as error:
            self.fail(error)
        self.assertIn("skin 1 keep the rest pose: the scene exceeds 16 animated meshes", warnings)
        self.assertEqual(self.first_vertex(baked, TAIL, clip=0), REST[TAIL])

    def test_a_clip_without_channels_keeps_its_place(self):
        """The baker refuses STEP keys. On a rigid node it leaves the channel out."""
        move = self.doc["animations"][0]
        refused = self.clip("refused", {6: (0, 3, 3)}, interpolation="STEP")
        self.doc["animations"] = [refused, move, refused]
        baked, warnings = self.load(instanced=True)
        self.assertIn("animation 0 (refused) drops channels 0", warnings)
        self.assertEqual([len(self.channels(clip)) for clip in baked[3]], [0, 3])
        self.assertEqual(self.first_vertex(baked, TAIL, clip=1), END[TAIL])
        with contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(baker.bake_gltf_to_mpak(self.path, self.path.with_suffix(".mpak"), instanced=True)["anim_clips"], 2)
