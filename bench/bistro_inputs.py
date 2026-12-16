"""Check the reference Bistro Exterior material assignments before starting the Player."""
from collections import Counter
from pathlib import Path
import struct
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import malphas_baker as mb

# Zero-based glTF MASK materials and primitive counts in BistroExterior.gltf.
MASK_USES = {1: 7, 6: 36, 7: 11, 10: 1, 11: 1, 34: 27, 41: 71, 42: 13, 48: 1, 83: 5}


def check_masks(path):
    def require(ok, detail):
        if not ok:
            raise RuntimeError(f"Bistro {detail}. Rebuild with python3 scripts/fetch_bistro.py --bake")

    with path.open("rb") as stream:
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

        def entry(name, kind, length):
            start, n, tag = entries.get(mb.fnv1a_64(name.encode()), (0, 0, 0))
            require(tag == kind and mb.MPAK_HEADER_BYTES <= start and start+n <= toc and
                    (n == length if length else n > 0), f"missing or invalid {name}")
            if length is not None:
                stream.seek(start)
                return stream.read(length)

        flags = struct.unpack("<132I", entry("materials_flags.bin", mb.MPAK_KIND_MAT_FLAGS, 132*4))
        masked = {i for i, word in enumerate(flags) if word & mb.MAT_FLAG_ALPHA_MASK}
        require(masked == MASK_USES.keys(), "MASK material list changed")
        for i in masked:
            word = flags[i]
            cutoff, base = (word >> 8) & 255, (word >> 16) & 255
            require((base, cutoff) == (255, 128) and not word & mb.MAT_FLAG_ALPHA_BLEND,
                    f"material {i} requires MASK with base alpha 255 and cutoff 128")
            entry(f"tex/{i}_albedo.ktx2", mb.MPAK_KIND_MTEX, None)

        data = entry("instances.minst", mb.MPAK_KIND_MINST, 32+1591*64)
        require(struct.unpack_from("<QII", data) == (mb.MINST_MAGIC, mb.ASSET_VERSION, 1591),
                "instance header changed")
        uses = Counter(mat-1 for mat, in struct.iter_unpack("<52xI8x", data[32:]))
        require({i: uses[i] for i in masked} == MASK_USES, "MASK instance counts changed")
        return {"materials": len(masked), "instances": sum(MASK_USES.values()), "base": 255, "cutoff": 128}
