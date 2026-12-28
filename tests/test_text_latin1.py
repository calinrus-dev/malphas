"""Latin-1 text in the font of the HUD, in a live Player and in a live Workbench."""

from __future__ import annotations

import os
from pathlib import Path
import re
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
WIDTH, HEIGHT, PIXEL = 640, 360, 8  # PIXEL is the size of a font pixel in the HUD.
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
    draw_text_ascii(list, "{TEXT}\\n{"?" * len(TEXT)}", 0.0, 0.0, {PIXEL}.0, rgba8(255, 255, 255))
    overlay.count = list.count
'''


def font() -> dict[str, int]:
    """The bitmaps of packages/hud/font.mojo by character."""
    source = (ROOT / "packages" / "hud" / "font.mojo").read_text(encoding="utf-8")
    table = source.partition("] = [")[2].partition("\n]")[0]
    return dict(zip(map(chr, (*range(32, 127), *range(160, 256))), (int(bits, 16) for bits in re.findall("0x[0-9A-F]+", table))))


class FontTests(unittest.TestCase):
    def test_every_latin1_character_has_its_own_bitmap(self) -> None:
        glyphs = font()
        self.assertEqual(len(glyphs), 95 + 96)
        self.assertEqual(glyphs.pop("\xa0"), glyphs[" "])
        self.assertEqual(len(set(glyphs.values())), len(glyphs))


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
        image = self.render(sys.executable, str(ROOT / "scripts" / "malphas_cli.py"), "play", str(project), "--")

        def shown(line: int, column: int) -> int:
            """The bits of a glyph, from the centers of its cells."""
            bits = 0
            for cell in range(35):
                x = (column * 6 + cell % 5) * PIXEL + PIXEL // 2
                y = (line * 9 + cell // 5) * PIXEL + PIXEL // 2
                bits |= (image.data[(y * WIDTH + x) * 3] > 128) << cell
            return bits

        accents, marks = ([shown(line, i) for i in range(len(TEXT))] for line in range(2))
        glyphs = font()
        self.assertEqual(marks, [glyphs["?"]] * len(TEXT))
        self.assertNotIn(glyphs["?"], accents)
        self.assertEqual(accents, [glyphs[c] for c in TEXT])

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
