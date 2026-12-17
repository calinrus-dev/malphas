"""Compare the NumPy reference importers with the general glTF baker, including interleaved UVs."""
import json
from pathlib import Path
import struct
import tempfile

import numpy as np

from test_emission_bench import baker, panel
import fetch_bistro


def check(folder):
    path = panel(folder)
    doc = json.loads(path.read_text())
    uv = (folder / "uv.bin").read_bytes()
    source = b"".join(uv[8*i:8*i+8] + struct.pack("<4f", 1, 0, 0, 1 if i < 3 else -1) for i in range(6))
    (folder / "uv.bin").write_bytes(source)
    doc["buffers"][1]["byteLength"] = len(source)
    doc["bufferViews"][1].update(byteLength=len(source), byteStride=24)
    doc["accessors"].append(dict(bufferView=1, byteOffset=8, componentType=5126, count=6, type="VEC4"))
    doc["meshes"][0]["primitives"][0]["attributes"]["TANGENT"] = 2
    path.write_text(json.dumps(doc))
    meshes, _, _, _ = baker.load_gltf_or_glb_instanced(path, instanced=True)
    tangents = fetch_bistro._read_tangents_np(doc, memoryview(source), 2)
    np.testing.assert_array_equal(tangents, meshes[0].tangents)
    np.testing.assert_array_equal(tangents[:, 0], [1, 1, 1, .5, .5, .5])
    for bad in ((0, 0, 0, -1), (1, 0, 0, 0), (float("nan"), 0, 0, 1)):
        buf = bytearray(source)
        struct.pack_into("<4f", buf, 8, *bad)
        with np.testing.assert_raises(ValueError):
            fetch_bistro._read_tangents_np(doc, memoryview(buf), 2)
    print("PASS interleaved tangent signs and directions match the general baker")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as tmp:
        check(Path(tmp))
