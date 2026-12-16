"""Exercise the material factor with actual glTF imports and the shared Slang resolver."""
import ctypes
import json
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import malphas_baker as baker


class AlbedoTest(unittest.TestCase):
    @unittest.skipUnless(sys.platform == "linux" and shutil.which("slangc"), "Requires Linux and Slang")
    def test_texture_factor(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            src = d / "albedo.slang"
            src.write_text("""#include "scene_common.slang"
export __extern_cpp float channel(float factor, float sample, uint flags) {
    return resolve_albedo(float3(factor), float3(sample), flags).x;
}
""")
            lib = d / "albedo.so"
            subprocess.run(["slangc", src, "-I", ROOT / "shaders", "-target", "shader-sharedlib", "-o", lib], check=True)
            resolve = ctypes.CDLL(str(lib)).channel
            resolve.argtypes = [ctypes.c_float, ctypes.c_float, ctypes.c_uint32]
            resolve.restype = ctypes.c_float
            white = bytes([255] * 64)
            (d / "white.png").write_bytes(baker._encode_png_rgba(4, 4, white))
            (d / "white.ktx2").write_bytes(baker.pack_ktx2(4, 4, True, white, compress_bc7=False))
            (d / "tri.bin").write_bytes(struct.pack("<9f", 0, 0, 0, 1, 0, 0, 0, 1, 0))
            path = d / "scene.gltf"
            for count in (16, 17):
                for kind, flags in (("png", 1), ("ktx2", 33)):
                    with self.subTest(count=count, kind=kind):
                        path.write_text(json.dumps({
                            "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": list(range(count))}],
                            "nodes": [{"mesh": i} for i in range(count)],
                            "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "material": 0}]}] * count,
                            "buffers": [{"uri": "tri.bin", "byteLength": 36}],
                            "bufferViews": [{"buffer": 0, "byteLength": 36}],
                            "accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"}],
                            "images": [{"uri": "white." + kind}], "textures": [{"source": 0}],
                            "materials": [{"pbrMetallicRoughness": {"baseColorFactor": [0.5, 0.25, 1, 1],
                                                                   "baseColorTexture": {"index": 0}}}, {}],
                        }))
                        meshes, mats, _, _ = baker.load_gltf_or_glb_instanced(path, instanced=True)
                        self.assertEqual(len(meshes), count)
                        self.assertEqual(mats[1].albedo, (1, 1, 1))
                        mat = mats[0]
                        if kind == "ktx2":
                            self.assertEqual(mat.albedo_ktx2, (d / "white.ktx2").read_bytes())
                        for i, factor in enumerate(mat.albedo):
                            texel = 1.0 if kind == "ktx2" else baker._SRGB_TO_LIN[mat.albedo_mtex[64 + i]]
                            self.assertAlmostEqual(resolve(factor, texel, flags), factor, delta=0.003)
