"""Latin-1 text in the font of the HUD, in a live Player and in a live Workbench."""

from __future__ import annotations

import math
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "tests"))

from live_requirements import unavailable  # noqa: E402
from new_project import create_project  # noqa: E402
from visual_diff import PpmImage, read_ppm  # noqa: E402

BUILD = ROOT / "build"
HOST, SHADERS = BUILD / "verify" / "pal_posix", BUILD / "shaders"
PLAYER, WORKBENCH = (BUILD / f"host-{kind}" / "libmalphas_core.so" for kind in ("player", "editor"))
MISSING = [str(p.relative_to(ROOT)) for p in (HOST, SHADERS, PLAYER, WORKBENCH) if not p.exists()]
TEXT = "áéíóúñ¿¡"
ATLAS = ROOT / "deps" / "stolas" / "assets" / "ui_atlas.mui"
WIDTH, HEIGHT, PIXEL = 640, 360, 8  # PIXEL is the size of a font pixel in the HUD.
LEFT, TOP, LINE, CELL = 16, 32, 12 * PIXEL, 14 * PIXEL  # Start of the text, its line pitch and the quad of a letter.
STATUS_BAR = 27  # Rows at the bottom of the Workbench, with the folder of the project.
HUD_SYSTEMS = f'''"""Draws two lines of text on black."""

from ecs import World
from hud import HudDrawList, HudRect, draw_text_ascii, rgba8
from input import InputActionMap
from sim_runtime import sim_hud


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    var hud = sim_hud(world)
    if not hud:
        return
    ref overlay = hud.value()[]
    var area = HudRect(0.0, 0.0, overlay.width, overlay.height)
    var list = HudDrawList(overlay.storage(), area)
    list.push(area, rgba8(0, 0, 0))
    draw_text_ascii(list, "{TEXT}\\n{"?" * len(TEXT)}", {LEFT}.0, {TOP}.0, {PIXEL}.0, rgba8(255, 255, 255))
    overlay.count = list.count
'''


def font(table: str) -> dict[str, int]:
    """A table of packages/hud/font.mojo by character."""
    source = (ROOT / "packages" / "hud" / "font.mojo").read_text(encoding="utf-8")
    rows = source.partition(f"comptime {table}:")[2].partition("] = [")[2].partition("\n]")[0].splitlines()
    values = [int(word, 0) for row in rows for word in re.findall(r"\w+", row.partition("#")[0])]
    return dict(zip(map(chr, (*range(32, 127), *range(160, 256))), values, strict=True))


def atlas_ink(atlas: bytes, letter: str, u: float, v: float) -> bool:
    """Whether a letter covers more than half of a pixel in `fs_ui`, from (u, v) in its quad. For the pinned R8 atlas."""
    side = struct.unpack_from("<I", atlas, 12)[0]
    code = ord(letter)
    cell = code - 32 if code < 127 else code
    # A UV stays half a texel of the 512-texel layout inside of its cell. The sampler blends the four nearest texels.
    x = (cell % 16 + (0.5 + 31.0 * u) / 32.0) * side / 16 - 0.5
    y = (cell // 16 + (0.5 + 31.0 * v) / 32.0) * side / 16 - 0.5
    column, row = int(x), int(y)
    fx, fy = x - column, y - row
    at = 416 + row * side + column
    upper = atlas[at] * (1.0 - fx) + atlas[at + 1] * fx
    lower = atlas[at + side] * (1.0 - fx) + atlas[at + side + 1] * fx
    return upper * (1.0 - fy) + lower * fy > 0.492 * 255.0


class FontTests(unittest.TestCase):
    def test_every_latin1_character_has_its_own_bitmap(self) -> None:
        glyphs = font("_GLYPHS")
        self.assertEqual(glyphs.pop("\xa0"), glyphs[" "])
        self.assertEqual(len(set(glyphs.values())), len(glyphs))

    def test_advances_are_those_of_the_font_atlas(self) -> None:
        if not ATLAS.is_file():
            unavailable("no deps/stolas/assets/ui_atlas.mui")
        header = ATLAS.read_bytes()[:416]
        self.assertEqual((header[:8], *struct.unpack_from("<5I", header, 8)), (b"MUIA0001", 1, 1024, 1024, 64, 1))
        baked = struct.unpack_from("<96f", header, 32)
        latin1 = (ROOT / "deps" / "stolas" / "src" / "ui" / "latin1.mojo").read_text(encoding="utf-8")
        bases = re.search(r'def latin1_base.*?_byte_at\("([^"]+)"', latin1, re.DOTALL)[1]
        self.assertEqual(len(bases), 96)
        letters = [*map(chr, range(32, 127)), *bases]
        expected = [round(baked[ord(letter) - 32] * 160.0) for letter in letters]
        self.assertEqual(list(font("_ADVANCES").values()), expected)


class LiveTextTests(unittest.TestCase):
    def setUp(self) -> None:
        if MISSING:
            unavailable(f"not built: {', '.join(MISSING)}")
        tmp = tempfile.TemporaryDirectory(prefix="malphas-text-")
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.env = {**os.environ, "XDG_RUNTIME_DIR": tmp.name, "MALPHAS_AUDIO_BACKEND": "null", "MALPHAS_STRICT": "1"}

    def render(self, *command: str) -> PpmImage:
        shot = self.dir / "shot.ppm"
        shot.unlink(missing_ok=True)
        run = subprocess.run(
            [*command, "--headless-render", "--width", str(WIDTH), "--height", str(HEIGHT), "--max-frames", "3",
             "--screenshot", str(shot)],
            cwd=self.dir, env=self.env, capture_output=True, text=True, timeout=300, check=False,
        )
        if run.returncode != 0 and "requires Vulkan" in run.stdout + run.stderr:
            unavailable("no Vulkan 1.3 device")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        return read_ppm(shot)

    def test_player_hud_draws_each_character(self) -> None:
        project = self.dir / "game"
        create_project(project)
        (project / "systems" / "__init__.mojo").write_text('"""HUD text."""\n\nfrom .gameplay import tick\n', encoding="utf-8")
        (project / "systems" / "gameplay.mojo").write_text(HUD_SYSTEMS, encoding="utf-8")
        # The Player runs in `self.dir`, so it finds the atlas of the checkout only through the resource folder.
        image = self.render(sys.executable, str(ROOT / "scripts" / "malphas_cli.py"), "play", str(project), "--")
        atlas, advances = ATLAS.read_bytes(), font("_ADVANCES")

        def differences(line: int, pen: float, width: float) -> dict[str, float]:
            """By letter, the share of pixels between two pen positions that differ from its atlas cell."""
            left, top = LEFT + pen + (width - CELL) / 2, TOP + line * LINE - CELL / 4
            pixels = [(x, y) for y in range(TOP + line * LINE - 3 * PIXEL, TOP + line * LINE + 9 * PIXEL)
                      for x in range(math.ceil(LEFT + pen), int(LEFT + pen + width))]
            lit = [image.data[(y * WIDTH + x) * 3] > 128 for x, y in pixels]
            places = [((x + 0.5 - left) / CELL, (y + 0.5 - top) / CELL) for x, y in pixels]
            return {letter: sum(atlas_ink(atlas, letter, u, v) != on for (u, v), on in zip(places, lit)) / len(lit)
                    for letter in f"{TEXT}?"}

        for line, text in enumerate((TEXT, "?" * len(TEXT))):
            pen = 0.0
            for letter in text:
                width = advances[letter] / 16 * PIXEL
                by_letter = differences(line, pen, width)
                with self.subTest(line=line, letter=letter):
                    self.assertLess(by_letter[letter], 0.03)
                    self.assertEqual(min(by_letter, key=by_letter.get), letter)
                pen += width

    def test_workbench_draws_the_name_of_a_folder(self) -> None:
        def bar(name: str) -> bytes:
            project = self.dir / name
            if not project.exists():
                create_project(project)
            command = [str(HOST), "--core", str(WORKBENCH), "--shaders", str(SHADERS), "--pak", "@builtin"]
            return self.render(*command, "--project", str(project)).data[-STATUS_BAR * WIDTH * 3:]

        def changed(one: bytes, other: bytes) -> int:
            return sum(abs(a - b) > 64 for a, b in zip(one[1::3], other[1::3]))

        # An unsupported character is drawn as a box. The accents leave the letters and their widths as they are.
        for atlas in ("embedded", "ui_atlas.mui"):
            with self.subTest(atlas=atlas):
                if atlas != "embedded":  # The host reads it from here, as in a package.
                    (self.dir / "assets").symlink_to(ROOT / "deps" / "stolas" / "assets", target_is_directory=True)
                accents, letters, marks, boxes = (bar(name) for name in (TEXT[:6], "aeioun", "?" * 6, "\u0100" * 6))
                near, *far = (changed(accents, other) for other in (letters, marks, boxes))
                print(f"TEXT | {atlas} letters={near} marks={far[0]} boxes={far[1]} pixels")
                self.assertGreater(near, 0)
                self.assertGreater(min(far), 2 * near)


if __name__ == "__main__":
    unittest.main()
