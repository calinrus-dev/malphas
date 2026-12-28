"""Imports a .glb with embedded maps into the live Workbench and checks what each map does to the image."""

from __future__ import annotations

import json
import math
import os
import struct
import subprocess
import sys
import tempfile
import unittest
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "tests"))

from live_requirements import unavailable  # noqa: E402
from visual_diff import read_ppm  # noqa: E402

HOST = ROOT / "build" / "verify" / "pal_posix"
CORE = ROOT / "build" / "host-editor" / "libmalphas_core.so"
SHADERS = ROOT / "build" / "shaders"
MISSING = [str(p.relative_to(ROOT)) for p in (HOST, CORE, SHADERS / "visibility_resolve.frag.spv") if not p.exists()]
WIDTH, HEIGHT, FOV_DEG, DISTANCE = 520, 200, 7.0, 40.0
PIXELS_PER_METRE = HEIGHT / (2 * DISTANCE * math.tan(math.radians(FOV_DEG / 2)))


def png(*quadrants: tuple[int, ...]) -> bytes:
    """An 8x8 image with one color per quadrant: upper left, upper right, lower left, lower right."""
    def chunk(kind: bytes, body: bytes) -> bytes:
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))

    rows = b"".join(b"\0" + bytes(quadrants[y // 4 * 2]) * 4 + bytes(quadrants[y // 4 * 2 + 1]) * 4 for y in range(8))
    header = struct.pack(">IIBBBBB", 8, 8, 8, 6 if len(quadrants[0]) == 4 else 2, 0, 0, 0)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b"")


def surface(maps: dict | None = None, **factors: object) -> dict:
    return {"pbrMetallicRoughness": {"metallicFactor": 0, **factors}, **(maps or {})}


def quad_center(column: int, row: int) -> tuple[float, float]:
    return (column - 2) * 2.2, 41.1 - row * 2.2


def pack_glb(doc: dict, parts: list[bytes]) -> bytes:
    """A .glb whose buffer views are `parts`, in order."""
    blob, views = b"", []
    for part in parts:
        views.append({"buffer": 0, "byteOffset": len(blob), "byteLength": len(part)})
        blob += part + bytes(-len(part) % 4)
    text = json.dumps({"asset": {"version": "2.0"}, **doc, "bufferViews": views, "buffers": [{"byteLength": len(blob)}]}).encode()
    text += b" " * (-len(text) % 4)
    header = struct.pack("<5I", 0x46546C67, 2, 28 + len(text) + len(blob), len(text), 0x4E4F534A)
    return header + text + struct.pack("<2I", len(blob), 0x4E4942) + blob


def glb(columns: list[tuple[dict, dict]], images: list[bytes], z: float = 0) -> bytes:
    """Quads of 2 x 2 m that face +Z. A column has its first material on the upper quad and its second on the lower one."""
    parts = [
        struct.pack("<12f", -1, -1, 0, 1, -1, 0, 1, 1, 0, -1, 1, 0), struct.pack("<12f", *(0, 0, 1) * 4),
        struct.pack("<8f", 0, 1, 1, 1, 1, 0, 0, 0), struct.pack("<6H", 0, 1, 2, 0, 2, 3), *images,
    ]
    materials = [material for column in columns for material in column]
    primitive = {"attributes": {"POSITION": 0, "NORMAL": 1, "TEXCOORD_0": 2}, "indices": 3}
    doc = {
        "scene": 0, "scenes": [{"nodes": list(range(len(materials)))}],
        "nodes": [{"mesh": i, "translation": [*quad_center(i // 2, i % 2), z]} for i in range(len(materials))],
        "meshes": [{"primitives": [{**primitive, "material": i}]} for i in range(len(materials))],
        "materials": materials, "textures": [{"source": i} for i in range(len(images))],
        "images": [{"bufferView": 4 + i, "mimeType": "image/png"} for i in range(len(images))],
        "accessors": [
            {"bufferView": 0, "componentType": 5126, "count": 4, "type": "VEC3"},
            {"bufferView": 1, "componentType": 5126, "count": 4, "type": "VEC3"},
            {"bufferView": 2, "componentType": 5126, "count": 4, "type": "VEC2"},
            {"bufferView": 3, "componentType": 5123, "count": 6, "type": "SCALAR"},
        ],
    }
    return pack_glb(doc, parts)


class GlbTextureTests(unittest.TestCase):
    def setUp(self) -> None:
        if MISSING:
            unavailable(f"not built: {', '.join(MISSING)}")

    def render(self, *files: bytes) -> None:
        """The quads stand 40 m above the built-in scene under an even sky, with the sun at the upper right."""
        tmp = tempfile.TemporaryDirectory(prefix="malphas-glb-")
        self.addCleanup(tmp.cleanup)
        folder = Path(tmp.name)
        (folder / "sky.hdr").write_bytes(b"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 4 +X 8\n" + bytes([128, 128, 128, 126]) * 32)
        command = [
            str(HOST), "--core", str(CORE), "--shaders", str(SHADERS), "--pak", "@builtin", "--headless-render",
            "--width", str(WIDTH), "--height", str(HEIGHT), "--max-frames", "8", "--hide-ui", "--no-local-lights",
            "--hdri", "sky.hdr", "--sun", "0.5,0.5,0.7", "--fixed-ev100", "0",
            "--cam-lookat", f"0,40,{DISTANCE},0,40,0,{FOV_DEG}", "--screenshot", "out.ppm",
        ]
        for i, data in enumerate(files):
            (folder / f"{i}.glb").write_bytes(data)
            command += ["--import", f"{i}.glb"]
        env = {**os.environ, "XDG_RUNTIME_DIR": tmp.name, "MALPHAS_AUDIO_BACKEND": "null"}
        run = subprocess.run(command, cwd=folder, env=env, capture_output=True, text=True, timeout=180, check=False)
        if run.returncode != 0 and "requires Vulkan" in run.stdout + run.stderr:
            unavailable("no Vulkan 1.3 device")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.image = read_ppm(folder / "out.ppm")

    def color(self, x: float, y: float) -> list[float]:
        """The mean of half a metre around a point of the plane of the quads."""
        side = int(PIXELS_PER_METRE / 2)
        left, top = int(WIDTH / 2 + x * PIXELS_PER_METRE - side / 2), int(HEIGHT / 2 - (y - 40) * PIXELS_PER_METRE - side / 2)
        first, stride = (top * WIDTH + left) * 3, WIDTH * 3
        rows = [self.image.data[at : at + side * 3] for at in range(first, first + side * stride, stride)]
        return [sum(sum(row[channel::3]) for row in rows) / side**2 for channel in range(3)]

    def quadrants(self, column: int) -> list[list[float]]:
        """The colors of the upper quad, in the order of png()."""
        x, y = quad_center(column, 0)
        return [self.color(x + dx, y + dy) for dy in (0.5, -0.5) for dx in (-0.5, 0.5)]

    def assert_near(self, color: list[float], expected: list[float]) -> None:
        self.assertLess(max(abs(a - b) for a, b in zip(color, expected)), 5, f"{color} and {expected}")

    def test_each_map_reaches_the_image(self) -> None:
        """An upper quad has a map. The quad below it has the values of that map as factors."""
        orange, black = [0.8, 0.4, 0.1, 1], [0, 0, 0, 1]
        images = [
            png((230, 40, 30), (40, 200, 40), (30, 60, 220), (188, 188, 188)),  # sRGB 188 is half the light of white
            png((217, 128, 217), (39, 128, 217), (128, 217, 217), (128, 39, 217)),  # turned to the right, left, top, bottom
            png(*[(0, 128, 200)] * 4),
            png((255, 255, 255), (255, 255, 255), (0, 0, 0), (0, 0, 0)),
            png((30, 60, 220, 0), (30, 60, 220, 255), (30, 60, 220, 0), (30, 60, 220, 255)),
        ]
        glow = {"emissiveFactor": [0.5, 0.25, 0]}
        columns = [
            (surface(baseColorTexture={"index": 0}), surface(baseColorFactor=[0.5, 0.5, 0.5, 1])),
            (surface({"normalTexture": {"index": 1}}), surface()),
            (surface(metallicRoughnessTexture={"index": 2}, baseColorFactor=orange, metallicFactor=0.6, roughnessFactor=0.6),
             surface(baseColorFactor=orange, metallicFactor=0.6 * 200 / 255, roughnessFactor=0.6 * 128 / 255)),
            (surface({**glow, "emissiveTexture": {"index": 3}}, baseColorFactor=black), surface(glow, baseColorFactor=black)),
            (surface({"alphaMode": "MASK"}, baseColorTexture={"index": 4}), surface()),
        ]
        behind_the_camera = glb([(surface(), surface())], [], z=60)  # makes the renderer load its mesh pool again
        self.render(glb(columns, images), behind_the_camera)
        below = [self.color(*quad_center(column, 1)) for column in range(5)]

        with self.subTest("base color"):
            *tinted, gray = self.quadrants(0)
            for channel, color in enumerate(tinted):
                self.assertGreater(color[channel], max(color[:channel] + color[channel + 1 :]) + 60, color)
            self.assert_near(gray, below[0])
        with self.subTest("normal"):
            right, left, top, bottom = (color[1] for color in self.quadrants(1))
            self.assertGreater(min(right, top), max(left, bottom) + 30)
        with self.subTest("metallic and roughness"):
            self.assert_near(self.quadrants(2)[0], below[2])
        with self.subTest("emission"):
            lit, _, dark, _ = self.quadrants(3)
            self.assert_near(lit, below[3])
            self.assertLess(max(dark), 60)
        with self.subTest("alpha mask"):
            hole, solid = self.quadrants(4)[:2]
            self.assert_near(hole, self.color(5.9, 40))
            self.assertGreater(solid[2], max(solid[:2]) + 60)


if __name__ == "__main__":
    unittest.main()
