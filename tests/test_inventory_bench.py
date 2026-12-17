"""Count MINST mesh reuse and material overrides without counting studio reserves as source assets."""
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bench"))
from run_scene_suite import check_inventory
from scene_inputs import inventory, mb
from check_shadows import IDENTITY, quad


class InventoryTest(unittest.TestCase):
    def test_instanced_counts(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "panel.mpak"
            mat = mb.BakedMaterial((1, 1, 1), .5, (0, 0, 0), 0)
            mesh_data = quad(0, 1, 1)
            mesh_data.tangents[0] = (.5, 0, 0)
            entries = [("manifest.mbak", mb.MPAK_KIND_MANIFEST, mb.pack_manifest(1, 2)),
                       ("materials.mmat", mb.MPAK_KIND_MMAT, mb.pack_mmat([mat, mat])),
                       ("mesh/0.mmesh", mb.MPAK_KIND_MMESH, mb.pack_mmesh(mesh_data))]
            for mesh, material in ((0, 2), (1, 1), (0, 3), (0, 0)):
                insts = [mb.BakedInstance(IDENTITY, 0, 1), mb.BakedInstance(IDENTITY, mesh, material)]
                mb.write_mpak(entries + [("instances.minst", mb.MPAK_KIND_MINST, mb.pack_minst(insts))], path)
                if (mesh, material) == (0, 2):
                    self.assertEqual(inventory(path, 2), dict(packed_meshes=1, packed_materials=2, packed_triangles=2,
                                     instances=2, referenced_meshes=1, referenced_materials=2, instanced_triangles=4, negative_tangents=1))
                else:
                    with self.assertRaisesRegex(RuntimeError, "reserve slot"):
                        inventory(path, 2)

    def test_hall_reserve(self):
        row = dict(scene_id="emissive", meshes=6, mats=10, insts=141, tris=260, swarm=0)
        packed = dict(packed_meshes=4, packed_materials=8, packed_triangles=260, instances=141,
                      referenced_meshes=4, referenced_materials=8, instanced_triangles=11896)
        self.assertEqual(check_inventory(row, packed)["reserve_materials"], 2)
        for key in ("meshes", "mats", "insts", "tris", "swarm"):
            with self.assertRaisesRegex(RuntimeError, "resource usage"):
                check_inventory(dict(row, **{key: row[key]+1}), packed)
        for key in ("referenced_materials", "referenced_meshes", "instanced_triangles"):
            with self.assertRaisesRegex(RuntimeError, "resource usage"):
                check_inventory(row, dict(packed, **{key: packed[key]-1}))
