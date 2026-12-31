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


@unittest.skipUnless(sys.platform == "linux" and shutil.which("slangc"), "Requires Linux and Slang")
class AlbedoTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            src = d / "albedo.slang"
            src.write_text("""#include "scene_common.slang"
#include "tangent_frame.slang"
export __extern_cpp float frame(float x, float size, float sx) {
    GpuVertexAttr32 a = (GpuVertexAttr32)0, b = (GpuVertexAttr32)0;
    a.normal = b.normal = float3(0, 0, 1);
    float y = sqrt(1 - x * x);
    a.tangent = float3(x, y, 0) * size;
    b.tangent = float3(x, -y, 0) * size;
    float3 n, t;
    float hand;
    float3x4 m = float3x4(sx,0,0,3, 0,0.5,0,0, 0,0,1,0);
    interpolate_frame(m, a, b, b, float3(0.5, 0.25, 0.25), n, t, hand);
    return cross(n, t).y * hand;
}
export __extern_cpp float half_res_normal(float x, float y, float z, float rounding) {
    float3 n = normalize(float3(x, y, z));
    uint p = pack_half_gbuf_u32(n, 1.0f);
    return dot(n, clarberg_decode_vis(float2(p & 0xFFu, (p >> 8u) & 0xFFu) * (rounding / 255.0f)));
}
export __extern_cpp uint normal_bins(float x, float y, float z) {
    uint2 b = guide_normal_bins_vis(float3(x, y, z));
    return b.x * 10u + b.y;
}
export __extern_cpp uint visible_slot(SiriusGlobalsGPU* scene, GpuInstanceMeta* metas, uint id) {
    uint slot;
    return visibility_slot(scene, metas, id, slot) ? slot : 0xFFFFFFFFu;
}
export __extern_cpp float tint(SiriusGlobalsGPU* scene, uint id) {
    GpuMaterial32 mat = (GpuMaterial32)0;
    mat.albedo = float3(0.5f);
    apply_surface(load_surface(scene, id), mat);
    return mat.albedo.x;
}
export __extern_cpp uint authored_flags(SiriusGlobalsGPU* scene, uint id) {
    return surface_coverage(scene, 1, id).flags;
}
export __extern_cpp float surface_value(SiriusGlobalsGPU* scene, uint id, uint prop) {
    GpuMaterial32 mat = (GpuMaterial32)0;
    SurfaceOverride s = load_surface(scene, id);
    apply_surface(s, mat);
    if (prop == 0) return mat.roughness;
    if (prop == 1) return mat.metallic;
    if (prop == 2) return mat.emissive.y;
    return surface_uv_scale(s);
}
export __extern_cpp float channel(float factor, float sample, uint flags) {
    return resolve_albedo(float3(factor), float3(sample), flags).x;
}
export __extern_cpp float coverage(uint flags, float texel) {
    return forward_coverage(flags, texel);
}
export __extern_cpp float transmission(uint flags) {
    return forward_transmission(flags);
}
export __extern_cpp uint covered(uint flags, uint slot, float texel) {
    GpuMaterialTexInfo16 ti = (GpuMaterialTexInfo16)0;
    ti.flags = flags;
    ti.albedo_slot = slot;
    return coverage_solid(flags, coverage_has_texture(ti) ? texel : 1.0f) ? 1u : 0u;
}
""")
            lib = d / "albedo.so"
            subprocess.run(["slangc", src, "-I", ROOT / "shaders", "-target", "shader-sharedlib", "-o", lib], check=True)
            cls.shader = ctypes.CDLL(str(lib))

    def test_half_res_normals_survive_a_fused_decode(self):
        kept = self.shader.half_res_normal
        kept.argtypes = [ctypes.c_float] * 4
        kept.restype = ctypes.c_float
        # A GPU may fuse the unpacking, which leaves the largest code one step above 1.
        for rounding in (1.0, 1.0 + 2.0**-23):
            for x in (-1.0, -0.6, -0.003, 0.0, 0.003, 0.6, 1.0):
                for y in (-1.0, -0.003, 0.0, 0.6):
                    for z in (-1.0, 1.0):
                        self.assertGreater(kept(x, y, z, rounding), 0.999, (x, y, z, rounding))

    def test_noise_keeps_the_cache_key_of_an_axis(self):
        """The Mojo encoder has the same table in test_sirius_standalone.mojo."""
        bins = self.shader.normal_bins
        bins.argtypes = [ctypes.c_float] * 3
        bins.restype = ctypes.c_uint32
        for a, b in ((0.0, 0.0), (1e-4, 1e-4), (-1e-4, 1e-4), (1e-4, -1e-4), (-1e-4, -1e-4), (-0.19, 0.0)):
            got = [bins(*n) for n in ((1, a, b), (-1, a, b), (a, 1, b), (a, -1, b), (a, b, 1), (a, b, -1))]
            self.assertEqual(got, [74, 4, 47, 40, 44, 77], (a, b))
        self.assertEqual([bins(0.3, 1, 0), bins(-0.3, 1, 0), bins(-0.3, -0.3, -1)], [47, 37, 0])

    def test_visibility_uses_draw_slots_and_validates_ownership(self):
        resolve = self.shader.visible_slot
        resolve.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint32]
        resolve.restype = ctypes.c_uint32
        draws = 128 + 8192 + 65536 * 48
        data = ctypes.create_string_buffer(draws + 65536 * 24)
        metas = ctypes.create_string_buffer(80 * 16)
        invalid = 0xFFFFFFFF
        struct.pack_into("<I", data, 52, 80)  # includes the swarm range
        struct.pack_into("<I", data, 124, 80)
        struct.pack_into("<I", data, 104, 8)
        struct.pack_into("<I", data, draws + 4, 66)
        for entity, slot in ((2, 0), (4, 1), (68, 65)):
            struct.pack_into("<I", data, draws + entity * 24 + 4, slot)
            struct.pack_into("<II", metas, 16 * slot + 8, entity, 1)
            self.assertEqual(resolve(data, metas, entity), slot)
        # A stale copy outside the ECS range must not win, even with a matching ID.
        struct.pack_into("<II", metas, 16 * 67 + 8, 68, 1)
        self.assertEqual(resolve(data, metas, 68), 65)
        for slot in (67, 1, invalid):
            struct.pack_into("<I", data, draws + 68 * 24 + 4, slot)
            self.assertEqual(resolve(data, metas, 68), invalid)
        for entity in (0, 65536, 0x40000002):
            self.assertEqual(resolve(data, metas, entity), invalid)
        swarm = 0x8000004F
        struct.pack_into("<II", metas, 16 * 79 + 8, swarm, 1)
        self.assertEqual(resolve(data, metas, swarm), 79)
        struct.pack_into("<I", data, 104, 0)  # MINST owns a dense stream
        self.assertEqual(resolve(data, metas, 68), 67)
        struct.pack_into("<I", data, 52, 67)
        self.assertEqual(resolve(data, metas, 68), invalid)

    def test_instance_tint(self):
        tint = self.shader.tint
        tint.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
        tint.restype = ctypes.c_float
        data = ctypes.create_string_buffer(128 + 8192 + 65536 * 48)
        struct.pack_into("<I", data, 104, 4)
        for entity in (7, 65535):
            struct.pack_into("<I", data, 128 + (entity // 32) * 4, 1 << (entity % 32))
            struct.pack_into("<f", data, 128 + 8192 + 48 * entity, 0.125)
            self.assertEqual(tint(data, entity), 0.0625)
        for other in (0, 6, 8, 65536, 0x80000007):
            self.assertEqual(tint(data, other), 0.5)
        struct.pack_into("<I", data, 104, 0)
        self.assertEqual(tint(data, 7), 0.5)
        self.assertEqual(tint(None, 7), 0.5)

    def test_instance_surface(self):
        field = self.shader.surface_value
        field.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_uint32]
        field.restype = ctypes.c_float
        data = ctypes.create_string_buffer(128 + 8192 + 65536 * 48)
        struct.pack_into("<I", data, 104, 4)
        struct.pack_into("<I", data, 128, 1 << 2)
        struct.pack_into("<12f", data, 128 + 8192 + 48 * 2,
                         1, 1, 1, 0.25, 0.75, 1, 0, 0.5, 0, 8, 0, 2)
        self.assertEqual([field(data, 2, i) for i in range(4)], [0.25, 0.75, 4, 2])
        self.assertEqual([field(data, 1, i) for i in range(4)], [0, 0, 0, 1])

    def test_authored_coverage(self):
        field = self.shader.authored_flags
        field.argtypes = [ctypes.c_void_p, ctypes.c_uint32]
        field.restype = ctypes.c_uint32
        offset = 128 + 8192 + 65536 * 48
        data = ctypes.create_string_buffer(offset + 65536 * 24)
        struct.pack_into("<I", data, 104, 4)
        struct.pack_into("<I", data, 128, 1 << 2)
        for flags in (0x00204005, 0x00804011, 0x60204041):
            struct.pack_into("<I", data, offset + 2 * 24, flags)
            self.assertEqual(field(data, 2), flags & ~1)
            self.assertEqual(field(data, 1), 0)
            self.assertEqual(field(data, 65536), 0)
        self.assertEqual(field(None, 2), 0)

    def test_alpha_mask(self):
        covered = self.shader.covered
        covered.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.c_float]
        covered.restype = ctypes.c_uint32
        # The baker quantizes both factors. Slot 4096 is outside the bindless array.
        for base, cutoff, slot, texel, expected in (
            (0, 0, None, 0, 1), (0, 0.5, None, 1, 0), (0.5, 0.5, None, 0, 1),
            (0.49, 0.5, 4096, 1, 0), (1, 0.5, 4096, 0, 1), (0.5, 0.5, 0, 1, 1),
            (0.6, 0.5, 0, 0.7, 0), (0.8, 0.5, 0, 0.7, 1), (1, 0.5, 0, 0, 0),
        ):
            with self.subTest(base=base, cutoff=cutoff, slot=slot, texel=texel):
                mat = baker.BakedMaterial((1, 1, 1), 1, (0, 0, 0), 0, alpha_mask=True,
                                          alpha_cutoff=cutoff, base_alpha=base)
                flags, = struct.unpack("<I", baker.pack_mat_flags([mat]))
                if slot is not None:
                    flags |= 1
                for raw in (0, 32):
                    self.assertEqual(covered(flags | raw, slot or 0, texel), expected)
                self.assertEqual(covered(flags & ~baker.MAT_FLAG_ALPHA_MASK, slot or 0, texel), 1)

    def test_blend_occlusion(self):
        covered = self.shader.covered
        covered.argtypes = [ctypes.c_uint32, ctypes.c_uint32, ctypes.c_float]
        covered.restype = ctypes.c_uint32
        for base, texel, slot, expected in (
            (0, 1, None, 0), (0, 1, 0, 0), (1, 0, 0, 0), (1, 0, 4096, 1),
            (0.5, 0, None, 1), (0.5, 1/255, 0, 1), (1, 1, 0, 1),
        ):
            with self.subTest(base=base, texel=texel, slot=slot):
                mat = baker.BakedMaterial((1, 1, 1), 1, (0, 0, 0), 0, alpha_blend=True, base_alpha=base)
                flags, = struct.unpack("<I", baker.pack_mat_flags([mat]))
                self.assertEqual(covered(flags | int(slot is not None), slot or 0, texel), expected)
                self.assertEqual(covered(1, slot or 0, texel), 1)

    def test_forward_alpha(self):
        coverage, transmission = self.shader.coverage, self.shader.transmission
        coverage.argtypes = [ctypes.c_uint32, ctypes.c_float]
        transmission.argtypes = [ctypes.c_uint32]
        coverage.restype = transmission.restype = ctypes.c_float
        modes = [("OPAQUE", 0, 0), ("OPAQUE", 0.5, 0.5), ("BLEND", 0, 0),
                 ("BLEND", 0.5, 0), ("BLEND", 1, 0), ("BLEND", 0, 1),
                 ("MASK", 0.5, 0.25), ("OPAQUE", 1, 0.01)]
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "tri.bin").write_bytes(struct.pack("<9f", 0, 0, 0, 1, 0, 0, 0, 1, 0))
            path = d / "scene.gltf"
            path.write_text(json.dumps({
                "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}],
                "nodes": [{"mesh": 0}], "meshes": [{"primitives": [{"attributes": {"POSITION": 0}, "material": 0}]}],
                "buffers": [{"uri": "tri.bin", "byteLength": 36}],
                "bufferViews": [{"buffer": 0, "byteLength": 36}],
                "accessors": [{"bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"}],
                "materials": [{"alphaMode": mode, "pbrMetallicRoughness": {"baseColorFactor": [1, 1, 1, a]},
                               "extensions": {"KHR_materials_transmission": {"transmissionFactor": t}} if t else {}}
                              for mode, a, t in modes],
            }))
            _, mats, _, _ = baker.load_gltf_or_glb_instanced(path, instanced=True)
        words = struct.unpack(f"<{len(modes)}I", baker.pack_mat_flags(mats))
        for (mode, alpha, factor), flags in zip(modes, words):
            with self.subTest(mode=mode, alpha=alpha, factor=factor):
                self.assertEqual(bool(flags & 16), mode == "BLEND")
                self.assertEqual(bool(flags & 64), factor > 0)
                self.assertAlmostEqual(transmission(flags), round(255 * factor) / 255, places=6)
                for texel in (0, 128/255, 1):
                    expected = round(255 * alpha) / 255 * texel if mode == "BLEND" else 1
                    self.assertAlmostEqual(coverage(flags, texel), expected, places=6)

    def test_texture_factor(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            resolve = self.shader.channel
            resolve.argtypes = [ctypes.c_float, ctypes.c_float, ctypes.c_uint32]
            resolve.restype = ctypes.c_float
            white = bytes([255] * 64)
            tint = {"baseColorFactor": [0.5, 0.25, 1, 1]}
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
                            "materials": [{"pbrMetallicRoughness": {"baseColorTexture": {"index": 0}, **pbr}}
                                          for pbr in (tint, {}, tint)],
                        }))
                        meshes, mats, _, _ = baker.load_gltf_or_glb_instanced(path, instanced=True)
                        self.assertEqual(len(meshes), count)
                        self.assertEqual(mats[1].albedo, (1, 1, 1))
                        self.assertEqual(mats[0].albedo_mtex, mats[2].albedo_mtex)
                        mat = mats[0]
                        if kind == "ktx2":
                            self.assertEqual(mat.albedo_ktx2, (d / "white.ktx2").read_bytes())
                        for i, factor in enumerate(mat.albedo):
                            texel = 1.0 if kind == "ktx2" else baker._SRGB_TO_LIN[mat.albedo_mtex[64 + i]]
                            self.assertAlmostEqual(resolve(factor, texel, flags), factor, delta=0.003)

    def test_interpolated_frame(self):
        frame = self.shader.frame
        frame.argtypes = [ctypes.c_float] * 3
        frame.restype = ctypes.c_float
        for direction in (1, .5, 0):  # parallel, 120 degrees apart, cancelling
            for scale in (2, -2):
                for encoded, expected in ((1, 1), (.5, -1)):
                    with self.subTest(direction=direction, scale=scale, encoded=encoded):
                        self.assertAlmostEqual(frame(direction, encoded, scale), expected, places=5)


class MirroredMeshTest(unittest.TestCase):
    def test_flattened_normal_matches_winding(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            data = [0, 0, 0, 1, 0, 0, 0, 1, -1] + [0, 2**-.5, 2**-.5] * 3 + [1, 0, 0, 1] * 3
            (d / "tri.bin").write_bytes(struct.pack("<30f", *data))
            path = d / "tri.gltf"
            path.write_text(json.dumps({
                "asset": {"version": "2.0"}, "scene": 0, "scenes": [{"nodes": [0]}],
                "nodes": [{"mesh": 0, "scale": [-2, 1, 2]}],
                "meshes": [{"primitives": [{"attributes": attrs} for attrs in
                            ({"POSITION": 0, "NORMAL": 1, "TANGENT": 2}, {"POSITION": 0})]}],
                "buffers": [{"uri": "tri.bin", "byteLength": 120}],
                "bufferViews": [{"buffer": 0, "byteOffset": i, "byteLength": n}
                                for i, n in ((0, 36), (36, 36), (72, 48))],
                "accessors": [{"bufferView": i, "componentType": 5126, "count": 3, "type": t}
                              for i, t in enumerate(("VEC3", "VEC3", "VEC4"))],
            }))
            (supplied, generated), _ = baker.load_gltf_or_glb(path)
            self.assertEqual(supplied.tangents[0], (-.5, 0, 0))
            for mesh in (supplied, generated):
                self.assertEqual(mesh.indices, [0, 2, 1])
                for actual, expected in zip(mesh.normals[0], baker.vec_norm(0, 2, 1)):
                    self.assertAlmostEqual(actual, expected)
