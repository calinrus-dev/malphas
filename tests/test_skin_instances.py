"""Two objects that share a skinned mesh show their own poses in Workbench and in the Player.

Needs build-pal, build-shaders, build-player and build-editor.
"""

from __future__ import annotations

import math
import os
import struct
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "scripts"), str(ROOT / "bench"), str(ROOT / "tests")]

from live_requirements import unavailable  # noqa: E402
from new_project import create_project  # noqa: E402
from playtest_runner import HOST_OPTIONS, _editor  # noqa: E402
from run_golden_master import RE_RT, RE_VALIDATION, SYNC_VALIDATION_ENV, VALIDATION_LAYER, has_validation_layer  # noqa: E402
from test_glb_textures import CORE, HOST, MISSING, SHADERS, pack_glb, surface  # noqa: E402
from visual_diff import PpmImage, compare_images, read_ppm  # noqa: E402

PLAYER = ROOT / "build" / "host-player" / "libmalphas_core.so"
WIDTH, HEIGHT = 320, 180
VIEW = (
    "--width", str(WIDTH), "--height", str(HEIGHT), "--hide-ui", "--no-local-lights", "--fixed-ev100", "0",
    "--sun", "0.5,0.5,0.7", "--cam-lookat", "0,1,9,0,1,0,40",
)
BEND = math.radians(60)


def box(half: float, bottom: float, top: float) -> tuple[list[tuple], list[tuple], list[int]]:
    """Positions, normals and indices of an upright box."""
    points, normals, indices = [], [], []
    for axis in range(3):
        for side in (-1, 1):
            first = len(points)
            for u, v in ((-1, -1), (side, -side), (1, 1), (-side, side)):
                corner = [0.0] * 3
                corner[axis], corner[axis - 2], corner[axis - 1] = side, u, v
                points.append((corner[0] * half, top if corner[1] > 0 else bottom, corner[2] * half))
                normals.append(tuple(side if i == axis else 0 for i in range(3)))
            indices += [first + i for i in (0, 1, 2, 0, 2, 3)]
    return points, normals, indices


def model() -> bytes:
    """A cube, and a bar of 0.3 x 2 m whose upper half bends to the left in clip 0 and to the right in clip 1. Each clip holds
    one pose, so an image does not depend on its time."""
    cube, lower, upper = box(0.5, -0.5, 0.5), box(0.15, 0, 1), box(0.15, 1, 2)
    count = len(lower[0])
    bar = (lower[0] + upper[0], lower[1] + upper[1], lower[2] + [count + i for i in upper[2]])
    parts: list[bytes] = []
    accessors: list[dict] = []

    def add(kind: str, code: str, component: int, values: list) -> int:
        flat = [x for value in values for x in (value if isinstance(value, tuple) else (value,))]
        parts.append(struct.pack(f"<{len(flat)}{code}", *flat))
        accessors.append({"bufferView": len(parts) - 1, "componentType": component, "count": len(values), "type": kind})
        return len(parts) - 1

    meshes = []
    for points, normals, indices in (cube, bar):
        attributes = {"POSITION": add("VEC3", "f", 5126, points), "NORMAL": add("VEC3", "f", 5126, normals)}
        meshes.append({"primitives": [{"attributes": attributes, "indices": add("SCALAR", "H", 5123, indices), "material": 0}]})
    attributes["JOINTS_0"] = add("VEC4", "H", 5123, [(i // count, 0, 0, 0) for i in range(2 * count)])
    attributes["WEIGHTS_0"] = add("VEC4", "f", 5126, [(1, 0, 0, 0)] * (2 * count))
    inverse = add("MAT4", "f", 5126, [(1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, -y, 0, 1) for y in range(2)])
    times = add("SCALAR", "f", 5126, [0, 1])
    turns = [add("VEC4", "f", 5126, [(0, 0, math.sin(a / 2), math.cos(a / 2))] * 2) for a in (BEND, -BEND)]
    return pack_glb({
        "scene": 0, "scenes": [{"nodes": [0, 1, 2]}],
        "nodes": [{"mesh": 0}, {"mesh": 1, "skin": 0}, {"children": [3]}, {"translation": [0, 1, 0]}],
        "skins": [{"joints": [2, 3], "inverseBindMatrices": inverse}],
        "animations": [
            {"channels": [{"sampler": 0, "target": {"node": 3, "path": "rotation"}}], "samplers": [{"input": times, "output": turn}]}
            for turn in turns
        ],
        "meshes": meshes, "materials": [surface()], "accessors": accessors,
    }, parts)


def smooth(image: PpmImage) -> PpmImage:
    """The mean of each 4x4 pixels. Two hosts stop at different subpixel offsets of the temporal filter, which moves the edges."""
    data = bytes(
        sum(image.data[((y + j) * WIDTH + x + i) * 3 + c] for j in range(4) for i in range(4)) // 16
        for y in range(0, HEIGHT, 4) for x in range(0, WIDTH, 4) for c in range(3)
    )
    return PpmImage(WIDTH // 4, HEIGHT // 4, 255, data)


class SkinInstanceTests(unittest.TestCase):
    def setUp(self) -> None:
        if MISSING or not PLAYER.exists():
            unavailable("build the PAL, the shaders and both cores first")
        directory = tempfile.TemporaryDirectory(prefix="malphas-skin-")
        self.addCleanup(directory.cleanup)
        self.folder = Path(directory.name)
        self.pak = self.folder / "bars.mpak"
        (self.folder / "bars.glb").write_bytes(model())
        subprocess.run(
            [sys.executable, str(ROOT / "scripts" / "malphas_baker.py"), "--in", str(self.folder / "bars.glb"), "--out", str(self.pak)],
            check=True, capture_output=True,
        )
        create_project(self.folder / "game")

    def command(self, core: Path, *options: str) -> list[str]:
        host = [str(HOST), "--core", str(core), "--shaders", str(SHADERS), "--pak", str(self.pak)]
        return [*host, *options, *VIEW]

    def save(self, right_clip: int, blend: bool = False) -> PpmImage:
        """Saves a red bar on each side, and returns how Workbench shows them. Without a project, as it opens one only on the
        built-in meshes. The left one plays clip 0. As it comes last, it drives the slot when the scene loads,
        and the right one is the instance."""
        with _editor(self.command(CORE, *HOST_OPTIONS), dict(os.environ), self.folder) as ask:
            def send(tool: str, **arguments: object) -> dict:
                reply = ask({"tool": tool, **arguments})
                self.assertTrue(reply.get("ok"), f"{tool}: {reply}")
                return reply

            while not all(ask({"tool": "play_state"}).get("ok") for _ in range(3)):
                pass
            while len(objects := send("inspect_scene")["entities"]) > 1:  # Deleting one takes its children with it.
                send("delete_entity", entity_id=objects[-1]["id"])
            for x in (2, -2):
                send("spawn_primitive", kind="second", x=x, y=0, z=0)
                bar = send("inspect_scene")["selected"]
                send("set_transform", entity_id=bar, scale=1)
                send("set_color", entity_id=bar, target="albedo", hex="#e01008")
                send("add_animation", entity_id=bar)
                if x > 0:  # Now it is the only one, so the slot is its own.
                    send("set_animation", slot=0, action=1, value=right_clip, blend=0)
                if blend and x > 0:
                    send("add_coverage", entity_id=bar)
                    send("set_coverage", entity_id=bar, field="mode", value="blend")
            send("set_selection", entity_id=0)
            send("save_scene")
            for _ in range(8):  # Each reply takes a frame.
                send("play_state")
            shot = Path(send("capture_viewport", scope="viewport", max_w=WIDTH)["path"])
        (self.folder / "scene.mscene").replace(self.folder / "game" / "main.mscene")
        self.addCleanup(shot.unlink)
        return read_ppm(shot)

    def play(self, **extra: str) -> PpmImage:
        """The last of 16 frames of the Player on the saved scene."""
        env = {**os.environ, "XDG_RUNTIME_DIR": str(self.folder), "MALPHAS_AUDIO_BACKEND": "null", "MALPHAS_STRICT": "1", **extra}
        if extra:
            env.pop("MALPHAS_DISABLE_RT", None)  # The workflow sets it for every other test.
        options = ("--project", "game", "--headless-render", "--max-frames", "16", "--screenshot", "out.ppm")
        run = subprocess.run(self.command(PLAYER, *options), cwd=self.folder, env=env, capture_output=True, text=True, timeout=600, check=False)
        self.log = run.stdout + run.stderr
        self.assertEqual(run.returncode, 0, self.log)
        return read_ppm(self.folder / "out.ppm")

    def bends(self, image: PpmImage) -> list[float]:
        """How far the top of the bar in each half of the image lies to the right of its foot, in pixels."""
        found = []
        for left in (0, WIDTH // 2):
            red = []
            for y in range(HEIGHT):
                for x in range(left, left + WIDTH // 2):
                    r, g, b = image.data[(y * WIDTH + x) * 3 : (y * WIDTH + x) * 3 + 3]
                    if r > max(g, b) + 50:
                        red.append((y, x))
            self.assertGreater(len(red), 200, "no bar")
            top, foot = red[0][0], red[-1][0]
            quarter = (foot - top) // 4
            sides = [[x for y, x in red if y <= top + quarter], [x for y, x in red if y >= foot - quarter]]
            found.append(sum(sides[0]) / len(sides[0]) - sum(sides[1]) / len(sides[1]))
        return found

    def assert_bends(self, image: PpmImage, *signs: int) -> None:
        bends = self.bends(image)
        for bend, sign in zip(bends, signs):
            self.assertGreater(bend * sign, 5, bends)

    def test_each_object_shows_its_own_clip(self) -> None:
        workbench = self.save(1)
        player = self.play()
        self.assert_bends(player, -1, 1)
        self.assertGreater(compare_images(smooth(workbench), smooth(player)).psnr, 40)
        with self.subTest("ray query"):
            if not has_validation_layer():
                unavailable(f"{VALIDATION_LAYER} not installed")
            image = self.play(MALPHAS_GPU_TELEMETRY="1", **SYNC_VALIDATION_ENV)
            self.assertEqual([(rt, int(blas) > 0) for rt, blas in RE_RT.findall(self.log)], [("1", True)], self.log)
            self.assertEqual(RE_VALIDATION.findall(self.log), [])
            self.assert_bends(image, -1, 1)

    def test_the_same_clip_bends_both_to_one_side(self) -> None:
        self.save(0)
        self.assert_bends(self.play(), -1, -1)

    def test_a_translucent_instance_shows_its_own_clip(self) -> None:
        self.save(1, blend=True)
        self.assert_bends(self.play(), -1, 1)


if __name__ == "__main__":
    unittest.main()
