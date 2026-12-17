"""Exercise the reference MASK and BLEND contracts with small packs, without assets or Vulkan."""
import os
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "bench"))
import scene_inputs as inputs
import run_scene_suite as suite

import fetch_bistro

mb = inputs.mb


class SceneInputs(unittest.TestCase):
    def test_emission_before_resize(self):
        mat = dict(emissiveFactor=[.5, 1, .25], emissiveTexture={"index": 1},
                   extensions={"KHR_materials_emissive_strength": {"emissiveStrength": 2}})
        with patch.object(fetch_bistro, "_extract_ktx2_rgba") as decode:
            decode.return_value.getextrema.return_value = ((255, 255), (128, 128), (0, 0), (0, 255))
            value, data = fetch_bistro._emission(mat, Path("."), "light.ktx2", Path("ktx"), 16)
            self.assertIsNone(data)
            self.assertIsNone(decode.call_args.args[2])
            self.assertEqual(value[::2], (1, 0))
            self.assertAlmostEqual(value[1], .431721, places=6)
            decode.return_value.getextrema.return_value = ((254, 255), (0, 0), (0, 0), (255, 255))
            with patch.object(fetch_bistro, "_encode_emission", return_value=b"pattern"):
                result = fetch_bistro._emission(mat, Path("."), "sign.ktx2", Path("ktx"), 16)
                self.assertEqual(result, ((1, 2, .5), b"pattern"))

    def test_mask_contract(self):
        flags = [0xff8000] * 132
        materials = []
        textures = []
        for i, n in inputs.MASK_USES.items():
            flags[i] |= mb.MAT_FLAG_ALPHA_MASK
            materials.extend([i+1]*n)
            textures.append((f"tex/{i}_albedo.ktx2", mb.MPAK_KIND_MTEX, b"fixture"))
        for i, alpha in ((65, 84), (123, 255)):
            flags[i] = (alpha << 16) | mb.MAT_FLAG_ALPHA_BLEND
            materials.extend([i+1]*5)
            textures.append((f"tex/{i}_albedo.ktx2", mb.MPAK_KIND_MTEX, b"fixture"))
        for i, n, factor in ((0, 1, 255), (3, 1, 255), (27, 25, 255), (30, 15, 255), (49, 2, 204), (93, 2, 255)):
            flags[i] |= mb.MAT_FLAG_TRANSMISSION | (factor << 24)
            materials.extend([i+1]*n)
        materials.extend([3]*(1591-len(materials)))

        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/"scene.mpak"
            for issue in ("ok", "legacy", "cutoff", "moved", "blend", "missing", "opaque", "no texture", "dark",
                          "missing sign", "no glass", "wrong factor", "missing pane"):
                words = flags.copy()
                words[1] = {"legacy": 0x8004, "cutoff": 0xff7f04, "blend": 0xff8014,
                            "missing": 0xff8000}.get(issue, words[1])
                if issue == "opaque":
                    words[65] = 0xff8000
                ids = materials.copy()
                if issue == "no glass":
                    words[27] &= ~mb.MAT_FLAG_TRANSMISSION
                if issue == "wrong factor":
                    words[49] |= 255 << 24
                if issue == "missing pane":
                    ids[ids.index(31)] = 3
                if issue == "moved":
                    ids[0] = 7
                data = mb.pack_minst([mb.BakedInstance((0,)*12, 0, m) for m in ids])
                mats = [mb.BakedMaterial((0, 0, 0), 1, tuple(mb._SRGB_TO_LIN[c] for c in inputs.BISTRO_LIGHTS.get(i, (0, 0, 0))), 0)
                        for i in range(132)]
                if issue == "dark":
                    mats[47].emissive = (0, 0, 0)
                for i in (98, 99):
                    mats[i].emissive = (1, 1, 1)
                entries = [("materials.mmat", mb.MPAK_KIND_MMAT, mb.pack_mmat(mats)),
                           ("materials_flags.bin", mb.MPAK_KIND_MAT_FLAGS, struct.pack("<132I", *words)),
                           ("instances.minst", mb.MPAK_KIND_MINST, data)]
                for i in (98, 99):
                    if i != 99 or issue != "missing sign":
                        entries.append((f"tex/{i}_emission.ktx2", mb.MPAK_KIND_MTEX, b"fixture"))
                mb.write_mpak(entries + (textures[:-1] if issue == "no texture" else textures), path)
                with self.subTest(issue=issue):
                    if issue == "ok":
                        result = inputs.check_bistro(path)
                        self.assertEqual(sum(m["instances"] for m in result["transmission"]), 46)
                        self.assertEqual(result["mask"], dict(materials=10, instances=173, base=255, cutoff=128))
                        self.assertEqual([x["instances"] for x in result["blend"]], [5, 5])
                    else:
                        with self.assertRaisesRegex(RuntimeError, "Rebuild"):
                            inputs.check_bistro(path)

    def test_sponza_decals(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/"scene.mpak"
            for issue in ("ok", "opaque", "alpha", "omitted", "moved", "invalid"):
                words = [0xff8000]*28
                words[21] = {"opaque": 0xff8000, "alpha": 0xff8010}.get(issue, 0x598010)
                ids = [1]*401 + ([] if issue == "omitted" else [22]*4)
                if issue == "moved":
                    ids[-1] = 21
                if issue == "invalid":
                    ids[0] = 0
                data = mb.pack_minst([mb.BakedInstance((0,)*12, 0, m) for m in ids])
                mb.write_mpak([("materials_flags.bin", mb.MPAK_KIND_MAT_FLAGS, struct.pack("<28I", *words)),
                               ("instances.minst", mb.MPAK_KIND_MINST, data),
                               ("tex/21_albedo.ktx2", mb.MPAK_KIND_MTEX, b"fixture")], path)
                with self.subTest(issue=issue):
                    if issue == "ok":
                        self.assertEqual(inputs.check_sponza(path)["blend"], [dict(material=21, instances=4, base=89)])
                    else:
                        with self.assertRaisesRegex(RuntimeError, "fetch_sponza2022"):
                            inputs.check_sponza(path)

    def test_reject_before_launch(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)/"old.mpak"
            mb.write_mpak([], path)
            with patch.dict(os.environ), patch.dict(suite.SCENES, {"bistro": (path, ())}), patch.object(suite, "measure") as render:
                with self.assertRaisesRegex(RuntimeError, "materials_flags"):
                    suite.run(None)
                render.assert_not_called()
