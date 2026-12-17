"""Check the Bistro Exterior and Intel Sponza material assignments before starting the Player."""
from collections import Counter
from pathlib import Path
import struct
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import malphas_baker as mb

# Zero-based glTF MASK materials and primitive counts in BistroExterior.gltf.
MASK_USES = {1: 7, 6: 36, 7: 11, 10: 1, 11: 1, 34: 27, 41: 71, 42: 13, 48: 1, 83: 5}


# BLEND material -> (instance count, packed base alpha).
BISTRO_BLEND = {65: (5, 84), 123: (5, 255)}
SPONZA_BLEND = {21: (4, 89)}

# Original sRGB values, before any resizing or BC7 encoding.
BISTRO_LIGHTS = {27: (255, 255, 255), 47: (255, 145, 71), 126: (255, 117, 19), 127: (255, 1, 0),
                 128: (255, 255, 255), 129: (255, 2, 198), 130: (0, 35, 255), 131: (0, 255, 5)}
BISTRO_SIGNS = (98, 99)
# Transmission material -> (instance count, packed scalar).
BISTRO_GLASS = {0: (1, 255), 3: (1, 255), 27: (25, 255), 30: (15, 255), 49: (2, 204), 93: (2, 255)}
BISTRO_EMISSIVE_TRIANGLES = 20638


def check_bistro(path):
    return _check_pack(path, "bistro", 132, 1591, MASK_USES, BISTRO_BLEND)


def check_sponza(path):
    return _check_pack(path, "sponza2022", 28, 405, {}, SPONZA_BLEND)


def _reader(path, stream, require):
    header = stream.read(mb.MPAK_HEADER_BYTES)
    require(len(header) == mb.MPAK_HEADER_BYTES, "header missing")
    magic, version, _, count, _, toc, _, size, checksum, _ = struct.unpack("<QIIIIQQQQQ", header)
    require(magic == mb.MPAK_MAGIC and version == mb.MPAK_VERSION and
            size == path.stat().st_size and toc + count * mb.MPAK_TOC_ENTRY_BYTES == size, "invalid header")
    stream.seek(toc)
    raw = stream.read()
    require(mb.fnv1a_64(raw) == checksum, "invalid table checksum")
    entries = {key: (off, length, kind) for key, off, length, kind, _ in struct.iter_unpack("<QQQII", raw)}
    require(len(entries) == count, "duplicate entry")

    def entry(name, kind, length, *, prefix=False, offset=0):
        start, n, tag = entries.get(mb.fnv1a_64(name.encode()), (0, 0, 0))
        valid_size = (n > 0) if length is None else (n >= offset + length if prefix else n == length)
        require(tag == kind and mb.MPAK_HEADER_BYTES <= start and start+n <= toc and valid_size,
                f"missing or invalid {name}")
        if length is not None:
            stream.seek(start + offset)
            return stream.read(length)

    return entry


def inventory(path, instance_count):
    """Count packed resources separately from effective MINST references, before culling."""
    def require(ok, detail):
        if not ok:
            raise RuntimeError(f"{path.name} inventory error: {detail}")

    with path.open("rb") as stream:
        entry = _reader(path, stream, require)
        header = entry("manifest.mbak", mb.MPAK_KIND_MANIFEST, 64)
        magic, version, meshes, materials = struct.unpack_from("<QIII", header)
        require(magic == mb.MBAK_MAGIC and version == mb.ASSET_VERSION and
                0 < meshes <= mb.MAX_MESH_ASSETS and 0 < materials <= mb.MAX_GPU_MATERIALS, "manifest")
        table = entry("materials.mmat", mb.MPAK_KIND_MMAT, 32 + 32*materials)
        require(struct.unpack_from("<QII", table) == (mb.MMAT_MAGIC, mb.ASSET_VERSION, materials), "materials")
        triangles = []
        negative = 0
        for i in range(meshes):
            data = entry(f"mesh/{i}.mmesh", mb.MPAK_KIND_MMESH, 64, prefix=True)
            magic, version, _, vertices, indices = struct.unpack_from("<QIIII", data)
            require(magic == mb.MMSH_MAGIC and version == mb.ASSET_VERSION and
                    vertices > 0 and indices > 0 and indices % 3 == 0, f"mesh {i}")
            triangles.append(indices // 3)
            # Attribute bytes follow the 64-byte header and the aligned position stream.
            offset = 64 + mb.align_up(vertices * 12, 64)
            attrs = entry(f"mesh/{i}.mmesh", mb.MPAK_KIND_MMESH, vertices*32, prefix=True, offset=offset)
            negative += sum(x*x + y*y + z*z < .56 for x, y, z in struct.iter_unpack("<20x3f", attrs))
        data = entry("instances.minst", mb.MPAK_KIND_MINST, 32 + 64*instance_count)
        require(struct.unpack_from("<QII", data) == (mb.MINST_MAGIC, mb.ASSET_VERSION, instance_count), "instances")
        mesh_ids, material_ids = set(), set()
        total = 0
        for mesh, material in struct.iter_unpack("<48xII8x", data[32:]):
            require(mesh < meshes and 0 < material <= materials, "instance references a reserve slot")
            mesh_ids.add(mesh)
            material_ids.add(material)
            total += triangles[mesh]
        return dict(packed_meshes=meshes, packed_materials=materials, packed_triangles=sum(triangles),
                    instances=instance_count, referenced_meshes=len(mesh_ids), referenced_materials=len(material_ids),
                    instanced_triangles=total, negative_tangents=negative)


def _check_pack(path, scene, material_count, instance_count, masks, blends):
    def require(ok, detail):
        if not ok:
            raise RuntimeError(f"{scene} {detail}. Rebuild with python3 scripts/fetch_{scene}.py --bake")

    with path.open("rb") as stream:
        entry = _reader(path, stream, require)
        flags = struct.unpack(f"<{material_count}I", entry("materials_flags.bin", mb.MPAK_KIND_MAT_FLAGS, material_count*4))
        masked = {i for i, word in enumerate(flags) if word & mb.MAT_FLAG_ALPHA_MASK}
        require(masked == masks.keys(), "MASK material list changed")
        for i in masked:
            word = flags[i]
            cutoff, base = (word >> 8) & 255, (word >> 16) & 255
            require((base, cutoff) == (255, 128) and not word & mb.MAT_FLAG_ALPHA_BLEND,
                    f"material {i} requires MASK with base alpha 255 and cutoff 128")
            entry(f"tex/{i}_albedo.ktx2", mb.MPAK_KIND_MTEX, None)

        blended = {i for i, word in enumerate(flags) if word & mb.MAT_FLAG_ALPHA_BLEND}
        require(blended == blends.keys(), "BLEND material list changed")
        for i in blended:
            require((flags[i] >> 16) & 255 == blends[i][1], f"BLEND material {i} base alpha changed")
            entry(f"tex/{i}_albedo.ktx2", mb.MPAK_KIND_MTEX, None)

        glass = BISTRO_GLASS if scene == "bistro" else {}
        require({i for i, word in enumerate(flags) if word & mb.MAT_FLAG_TRANSMISSION} == glass.keys(),
                "transmission material list changed")
        for i, (_, value) in glass.items():
            require(flags[i] >> 24 == value, f"transmission factor changed for material {i}")

        if scene == "bistro":
            materials = entry("materials.mmat", mb.MPAK_KIND_MMAT, 32+32*material_count)
            require(struct.unpack_from("<QII", materials) == (mb.MMAT_MAGIC, mb.ASSET_VERSION, material_count),
                    "material header changed")
            for i in BISTRO_SIGNS:
                entry(f"tex/{i}_emission.ktx2", mb.MPAK_KIND_MTEX, None)
                require(materials[48+32*i:60+32*i] == struct.pack("<3f", 1, 1, 1), f"sign {i} factor changed")
            for i, rgb in BISTRO_LIGHTS.items():
                expected = struct.pack("<3f", *(mb._SRGB_TO_LIN[c] for c in rgb))
                require(materials[48+32*i:60+32*i] == expected, f"emission changed for material {i}")

        data = entry("instances.minst", mb.MPAK_KIND_MINST, 32+instance_count*64)
        require(struct.unpack_from("<QII", data) == (mb.MINST_MAGIC, mb.ASSET_VERSION, instance_count),
                "instance header changed")
        uses = Counter(mat-1 for mat, in struct.iter_unpack("<52xI8x", data[32:]))
        require(all(0 <= i < material_count for i in uses), "invalid material assignment")
        require({i: uses[i] for i in masked} == masks, "MASK instance counts changed")
        require(all(uses[i] == blends[i][0] for i in blended), "BLEND instance counts changed")
        require(all(uses[i] == glass[i][0] for i in glass), "transmission instance counts changed")
        return {"transmission": [{"material": i, "instances": uses[i], "factor": flags[i] >> 24} for i in glass],
                "mask": {"materials": len(masked), "instances": sum(masks.values()), "base": 255, "cutoff": 128}
                if masks else None,
                "blend": [{"material": i, "instances": uses[i], "base": (flags[i] >> 16) & 255}
                          for i in sorted(blended)]}
