"""Exercise the reference MASK contract with small packs, without assets or Vulkan."""
import os
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bench"))
import bistro_inputs as inputs
import run_scene_suite as suite

mb = inputs.mb


class BistroInputs(unittest.TestCase):
    def test_mask_contract(self):
        flags = [0xff8000] * 132
        materials = []
        textures = []
        for i, n in inputs.MASK_USES.items():
            flags[i] |= mb.MAT_FLAG_ALPHA_MASK
            materials.extend([i+1]*n)
            textures.append((f"tex/{i}_albedo.ktx2", mb.MPAK_KIND_MTEX, b"fixture"))
        materials.extend([1]*(1591-len(materials)))

        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/"scene.mpak"
            for issue in ("ok", "legacy", "cutoff", "moved", "blend", "missing", "no texture"):
                words = flags.copy()
                words[1] = {"legacy": 0x8004, "cutoff": 0xff7f04, "blend": 0xff8014,
                            "missing": 0xff8000}.get(issue, words[1])
                ids = materials.copy()
                if issue == "moved":
                    ids[0] = 7
                data = mb.pack_minst([mb.BakedInstance((0,)*12, 0, m) for m in ids])
                entries = [("materials_flags.bin", mb.MPAK_KIND_MAT_FLAGS, struct.pack("<132I", *words)),
                           ("instances.minst", mb.MPAK_KIND_MINST, data)]
                mb.write_mpak(entries + (textures[:-1] if issue == "no texture" else textures), path)
                with self.subTest(issue=issue):
                    if issue == "ok":
                        self.assertEqual(inputs.check_masks(path), dict(materials=10, instances=173, base=255, cutoff=128))
                    else:
                        with self.assertRaisesRegex(RuntimeError, "Rebuild"):
                            inputs.check_masks(path)

    def test_reject_before_launch(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/"old.mpak"
            mb.write_mpak([], path)
            with patch.dict(os.environ), patch.dict(suite.SCENES, {"bistro": (path, ())}), patch.object(suite, "measure") as render:
                with self.assertRaisesRegex(RuntimeError, "materials_flags"):
                    suite.run(None)
                render.assert_not_called()
