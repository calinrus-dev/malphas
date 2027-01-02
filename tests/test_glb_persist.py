"""Imports a .glb into a project, then checks that Workbench and the Player show it and collide with it from the saved scene.

The reach test needs no build. The rest needs build-pal, build-shaders, build-player and build-editor.
"""

from __future__ import annotations

import io
import math
import os
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import wave
from collections.abc import Callable, Iterator
from contextlib import contextmanager
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "scripts"), str(ROOT / "tests")]

from live_requirements import unavailable  # noqa: E402
from malphas_ctl import _capture_path, advance_play  # noqa: E402
from new_project import create_project  # noqa: E402
from playtest_runner import HOST_OPTIONS, Ask, _editor  # noqa: E402
from project_build import _with_systems, build_systems  # noqa: E402
from symbol_reach import Program  # noqa: E402
from test_glb_textures import CORE, HOST, MISSING, SHADERS, pack_glb, png, surface  # noqa: E402
from visual_diff import PpmImage, compare_images, read_ppm  # noqa: E402

PLAYER = ROOT / "build" / "host-player" / "libmalphas_core.so"
COLLIDER_SYMBOLS = (
    "modules/sim_runtime/level_colliders.mojo:sim_register_level_hull",
    "modules/sim_runtime/level_colliders.mojo:sim_register_level_mesh",
    "modules/sim_runtime/level_colliders.mojo:sim_set_level_collider",
    "packages/physics/hull.mojo:physics_hull_build",
    "packages/physics/mesh.mojo:physics_mesh_build",
)
VIEW = (
    "--hide-ui", "--no-local-lights", "--fixed-ev100", "0", "--sun", "0.5,0.5,0.7", "--cam-lookat", "0,5,9,0.7,1.2,0,40",
)
SIZE = ("--width", "320", "--height", "180")
TICKS = 240
RADIUS = 0.5  # Of the sphere of Workbench
RED, GREEN, BLUE = (230, 40, 30), (40, 200, 40), (30, 60, 220)
COLORS = (RED, GREEN, BLUE, (230, 200, 40))
NAMES = ("Trough", 'Tile "\u00f1"')
Point = tuple[float, float, float]


def trough(width: float) -> list[list[Point]]:
    """Two slopes that meet at y = 0 and rise to 1 m at both ends. The box around them is full of air."""
    end = width / 2
    return [[(-end, 1, 1), (0, 0, 1), (0, 0, -1), (-end, 1, -1)], [(0, 0, 1), (end, 1, 1), (end, 1, -1), (0, 0, -1)]]


def tile() -> list[list[Point]]:
    """A box of 1 x 0.2 x 1 m."""
    corners = [(0.5 if i & 1 else -0.5, 0.1 if i & 2 else -0.1, 0.5 if i & 4 else -0.5) for i in range(8)]
    faces = ((0, 2, 3, 1), (4, 5, 7, 6), (0, 1, 5, 4), (2, 6, 7, 3), (0, 4, 6, 2), (1, 3, 7, 5))
    return [[corners[i] for i in face] for face in faces]


def model(
    *colors: tuple[int, int, int], z: float = 0, names: tuple[str, ...] = (), order: tuple[int, int] = (0, 1), width: float = 4,
) -> bytes:
    """The trough at a height of 1 m and the tile beside it, with a color per quarter of each quad. `order` is that of
    their nodes in the file, `names` those of the trough and the tile, and `width` that of the trough."""
    parts: list[bytes] = []
    accessors, meshes = [], []
    for quads in (trough(width), tile()):
        points, normals, indices = [], [], []
        for a, b, c, d in quads:
            u, v = [q - p for p, q in zip(a, b)], [q - p for p, q in zip(a, c)]
            normal = [u[k - 2] * v[k - 1] - u[k - 1] * v[k - 2] for k in range(3)]
            indices += [len(points) + i for i in (0, 1, 2, 0, 2, 3)]
            points += [a, b, c, d]
            normals += [n / math.hypot(*normal) for n in normal] * 4
        first, count = len(parts), len(points)
        parts += [
            struct.pack(f"<{3 * count}f", *(x for point in points for x in point)), struct.pack(f"<{3 * count}f", *normals),
            struct.pack(f"<{2 * count}f", *(0, 1, 1, 1, 1, 0, 0, 0) * len(quads)), struct.pack(f"<{len(indices)}H", *indices),
        ]
        accessors += [
            {"bufferView": first, "componentType": 5126, "count": count, "type": "VEC3"},
            {"bufferView": first + 1, "componentType": 5126, "count": count, "type": "VEC3"},
            {"bufferView": first + 2, "componentType": 5126, "count": count, "type": "VEC2"},
            {"bufferView": first + 3, "componentType": 5123, "count": len(indices), "type": "SCALAR"},
        ]
        attributes = {"POSITION": first, "NORMAL": first + 1, "TEXCOORD_0": first + 2}
        meshes.append({"primitives": [{"attributes": attributes, "indices": first + 3, "material": 0}]})
    parts.append(png(*colors))
    nodes = [{"mesh": 0, "translation": [0, 1, z]}, {"mesh": 1, "translation": [3.5, 1, z]}]
    for node, name in zip(nodes, names):
        node["name"] = name
    return pack_glb({
        "scene": 0, "scenes": [{"nodes": [0, 1]}],
        "nodes": [nodes[i] for i in order],
        "meshes": meshes, "materials": [surface(baseColorTexture={"index": 0})], "accessors": accessors,
        "textures": [{"source": 0}], "images": [{"bufferView": len(parts) - 1, "mimeType": "image/png"}],
    }, parts)


class GlbReachTests(unittest.TestCase):
    def test_a_product_builds_level_colliders(self) -> None:
        program = Program(ROOT)
        self.assertEqual({name: program.explain(name)[0] for name in COLLIDER_SYMBOLS}, dict.fromkeys(COLLIDER_SYMBOLS, "product"))


class GlbPersistTests(unittest.TestCase):
    def setUp(self) -> None:
        if MISSING or not PLAYER.exists():
            unavailable("build the PAL, the shaders and both cores first")
        directory = tempfile.TemporaryDirectory(prefix="malphas-glb-")
        self.addCleanup(directory.cleanup)
        self.folder = Path(directory.name)
        self.game = self.folder / "game"
        create_project(self.game)
        (self.folder / "My model.glb").write_bytes(model(*COLORS))

    def command(self, core: Path, *options: str) -> list[str]:
        host = [str(HOST), "--core", str(core), "--shaders", str(SHADERS), "--pak", "@builtin"]
        return [*host, "--project", str(self.game), *options]

    @contextmanager
    def workbench(self, *options: str) -> Iterator[Ask]:
        """An editor of the project. It must close without an error and without a page leak."""
        with _editor(self.command(CORE, *HOST_OPTIONS, *SIZE, *options), dict(os.environ), self.folder) as ask:
            # Lavapipe compiles shaders in the first frames with the model. That can outlast the tool timeout of the editor.
            while not all(ask({"tool": "play_state"}).get("ok") for _ in range(3)):
                pass
            yield ask

    def render(self, core: Path, frames: int, lost: bool = False) -> PpmImage:
        """The last of some frames of the saved scene, which the Player spends playing. The scene loads its files in one
        rebuild of the mesh pool, after the one at startup."""
        command = self.command(core, "--headless-render", *SIZE, "--max-frames", str(frames), *VIEW, "--screenshot", "out.ppm")
        env = {**os.environ, "XDG_RUNTIME_DIR": str(self.folder), "MALPHAS_AUDIO_BACKEND": "null", "MALPHAS_STRICT": "1"}
        run = subprocess.run(command, cwd=self.folder, env=env, capture_output=True, text=True, timeout=300, check=False)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        self.assertEqual("cannot import" in run.stderr, lost, run.stderr)
        self.assertEqual(run.stderr.count("MESH POOL |"), 2, run.stderr)
        return read_ppm(self.folder / "out.ppm")

    def shows(self, image: PpmImage, channel: int) -> bool:
        """Whether a pixel is clearly red, green or blue."""
        colors = {image.data[i : i + 3] for i in range(0, len(image.data), 3)}
        return any(color[channel] > max(color[:channel] + color[channel + 1 :]) + 60 for color in colors)

    def assert_alike(self, image: PpmImage, reference: PpmImage) -> None:
        """40 dB is an RMS difference of 2.6 of 255 levels. It leaves room for the noise of two runs, and the model with its
        two objects swapped fails it, as `test_unnamed_nodes_follow_their_index` checks."""
        self.assertGreater(compare_images(image, reference).psnr, 40)

    def send(self, ask: Ask, tool: str, **arguments: object) -> dict:
        reply = ask({"tool": tool, **arguments})
        self.assertTrue(reply.get("ok"), f"{tool}: {reply}")
        return reply

    def fields(self, ask: Ask, entity: int, component: str) -> dict:
        return self.send(ask, "inspect_entity", entity_id=entity, component=component)["components"][0]

    def rest(self, ask: Ask, *entities: int) -> list[tuple[float, float]]:
        """The place across the trough and the height of some objects after four seconds of Play."""
        self.send(ask, "play_toggle", paused=True)
        self.assertTrue(advance_play(ask, TICKS).get("ok"))
        places = [self.fields(ask, entity, "WorldTransform")["fields"] for entity in entities]
        self.send(ask, "play_stop")
        return [(place["world_x"], place["world_y"]) for place in places]

    def assert_rests(self, place: tuple[float, float], x: float, y: float) -> None:
        self.assertLess(max(abs(place[0] - x), abs(place[1] - y)), 0.005, f"{place} and {(x, y)}")

    def test_an_imported_model_outlives_its_session(self) -> None:
        with self.workbench("--import", "My model.glb") as ask:
            for entity in (2, 3, 4):  # The objects of the starter scene
                self.send(ask, "delete_entity", entity_id=entity)
            models = [entity["id"] for entity in self.send(ask, "inspect_scene")["entities"] if entity["name"] == "Mesh"]
            self.assertEqual([self.fields(ask, entity, "MeshAssetRef")["file"] for entity in models], ["assets/My_model.glb"] * 2)
            self.send(ask, "spawn_primitive", kind="sphere", x=0.6, y=2.6, z=0)
            ball = self.send(ask, "inspect_scene")["selected"]
            self.send(ask, "save_scene")
        self.assertEqual([file.name for file in (self.game / "assets").iterdir()], ["My_model.glb"])
        (self.folder / "My model.glb").unlink()

        with self.subTest("the reopened scene and the Player show the same"):
            editor = self.render(CORE, 8)
            for channel in range(3):  # Red, green and blue quarters, not a gray box
                self.assertTrue(self.shows(editor, channel))
            self.assert_alike(self.render(PLAYER, 8), editor)

        trough_id, tile_id = models
        slope = math.atan(0.5)
        steep = math.atan(1.0)
        with self.workbench() as ask, self.subTest("Workbench plays on the surface of the model"):
            for entity in (ball, tile_id):
                self.send(ask, "toggle_velocity", entity_id=entity)
            fallen_ball, fallen_tile = self.rest(ask, ball, tile_id)
            self.assert_rests(fallen_ball, 0, 1 + RADIUS / math.cos(slope))
            self.assert_rests(fallen_tile, 3.5, 0.1)
            # Twice as tall and no wider, the trough goes down to 0.5 m.
            self.send(ask, "set_field", entity_id=trough_id, component="Render", field="scale_y", value=8)
            fallen_ball = self.rest(ask, ball)[0]
            self.assert_rests(fallen_ball, 0, 0.5 + RADIUS / math.cos(steep))
            self.send(ask, "save_scene")
        with self.subTest("the Player plays on it too"):
            played = self.render(PLAYER, TICKS)
            with self.workbench() as ask:  # The same scene, with everything where it has to end up
                for entity, x, y in ((ball, 0, 0.5 + RADIUS / math.cos(steep)), (tile_id, 3.5, 0.1)):
                    self.send(ask, "toggle_velocity", entity_id=entity)
                    self.send(ask, "set_transform", entity_id=entity, x=x, y=y, z=0)
                self.send(ask, "save_scene")
            self.assert_alike(played, self.render(PLAYER, TICKS))

    def lines(self, ask: Ask, text: str) -> int:
        """How many Console lines contain a text."""
        found, offset = 0, 0
        while True:
            page = self.send(ask, "read_log", offset=offset, limit=64)
            found += sum(text in line["text"] for line in page["lines"])
            offset = page.get("next_offset", page["total"])
            if offset >= page["total"] or not page["lines"]:
                return found

    def seen_within(self, seen: Callable[[], bool], seconds: float) -> bool:
        """The editor answers one request per frame, so a check that asks it waits for a frame."""
        deadline = time.monotonic() + seconds
        while not seen():
            if time.monotonic() > deadline:
                return False
        return True

    def wait_for(self, seen: Callable[[], bool], what: str) -> None:
        self.assertTrue(self.seen_within(seen, 60), f"timed out waiting for {what}")

    def still(self, ask: Ask) -> PpmImage:
        """A capture like the one before it. Exposure and temporal GI settle over the first frames."""
        last = self.capture(ask)

        def repeats() -> bool:
            nonlocal last
            for _ in range(4):  # Frames between captures, so that slow changes add up
                self.send(ask, "play_state")
            before, last = last, self.capture(ask)
            return compare_images(last, before).psnr > 40

        self.wait_for(repeats, "a still image")
        return last

    def capture(self, ask: Ask) -> PpmImage:
        shot = _capture_path(self.send(ask, "capture_viewport", scope="viewport", max_w=640)["path"])
        try:
            return read_ppm(shot)
        finally:
            shot.unlink()

    def shares(self, image: PpmImage) -> list[int]:
        """How many pixels are clearly red, green and blue."""
        counts = [0, 0, 0]
        for i in range(0, len(image.data), 3):
            pixel = image.data[i : i + 3]
            for channel in range(3):
                counts[channel] += pixel[channel] > max(pixel[:channel] + pixel[channel + 1 :]) + 60
        return counts

    def pool(self) -> str:
        """The last line that the host of the editor printed about its mesh pool."""
        return [line for line in (self.folder / "host.log").read_text().splitlines() if line.startswith("MESH POOL |")][-1]

    def place(self, ask: Ask, entity: int) -> tuple[float, float]:
        fields = self.fields(ask, entity, "WorldTransform")["fields"]
        return fields["world_x"], fields["world_y"]

    def test_an_open_scene_follows_its_file(self) -> None:
        def version(number: int, width: float = 4) -> bytes:
            blue = (BLUE[0], BLUE[1], BLUE[2] - number)
            return model(blue, blue, blue, blue, names=NAMES, order=(1, 0), width=width)

        def replace(ask: Ask, data: bytes, count: int) -> None:
            (self.folder / "next.glb").write_bytes(data)
            os.replace(self.folder / "next.glb", target)
            self.wait_for(lambda: self.lines(ask, "Reloaded assets/My_model.glb") == count, f"reload {count}")

        target = self.game / "assets" / "My_model.glb"
        (self.folder / "My model.glb").write_bytes(model(*COLORS, names=NAMES))
        with self.workbench("--import", "My model.glb") as ask:
            for entity in (2, 3, 4):  # The objects of the starter scene
                self.send(ask, "delete_entity", entity_id=entity)
            trough_id, tile_id = self.names(ask)
            self.send(ask, "spawn_primitive", kind="sphere", x=0.6, y=2.6, z=0)
            ball = self.send(ask, "inspect_scene")["selected"]
            self.send(ask, "toggle_velocity", entity_id=ball)
            self.send(ask, "set_selection", entity_id=0)  # Keep the gizmo out of the color checks.
            self.send(ask, "save_scene")
            reference, imported, home = self.still(ask), self.pool(), self.place(ask, tile_id)

            with self.subTest("half a file changes nothing"):
                new = version(0, width=6)
                target.write_bytes(new[: len(new) // 2])
                self.wait_for(lambda: self.lines(ask, "keeps its last version") > 0, "the refusal")
                self.assertEqual(self.lines(ask, "keeps its last version"), 1)
                self.assertEqual(self.pool(), imported)
                half = self.still(ask)
                self.assertGreater(min(self.shares(half)[:2]), 0)
                # Small steps between still captures can add up, so this bar is below theirs.
                self.assertGreater(compare_images(half, reference).psnr, 30)

            with self.subTest("a whole one shows, with the size of the file"):
                replace(ask, new, 1)
                before, after = (self.shares(image) for image in (reference, self.capture(ask)))
                self.assertGreater(min(before[:2]), 0)
                self.assertLess(after[0], before[0] / 4)
                self.assertLess(after[1], before[1] / 4)
                self.assertGreater(after[2], before[2])
                self.assertAlmostEqual(self.fields(ask, trough_id, "Render")["fields"]["scale_x"], 6, places=4)
                self.assertEqual(self.place(ask, tile_id), home)

            with self.subTest("undo keeps the new version"):
                self.send(ask, "set_transform", entity_id=tile_id, x=5, y=1, z=0)
                self.send(ask, "set_selection", entity_id=0)
                replace(ask, version(1, width=6), 2)
                self.send(ask, "undo")
                self.send(ask, "set_selection", entity_id=0)
                self.assertEqual(self.place(ask, tile_id), home)
                self.assertAlmostEqual(self.fields(ask, trough_id, "Render")["fields"]["scale_x"], 6, places=4)
                self.assertLess(self.shares(self.capture(ask))[0], before[0] / 4)

            with self.subTest("Play goes on with the new surface, and Stop shows it"):
                self.send(ask, "play_toggle", paused=True)
                replace(ask, version(2), 3)
                self.assertTrue(advance_play(ask, TICKS).get("ok"))
                x, y = self.place(ask, ball)
                self.assert_rests((x, y), 0, 1 + RADIUS / math.cos(math.atan(0.5)))
                self.send(ask, "play_stop")
                self.assertAlmostEqual(self.fields(ask, trough_id, "Render")["fields"]["scale_x"], 4, places=4)

            for number in range(3, 8):
                replace(ask, version(number), number + 1)
            self.assertEqual(self.pool(), imported)  # As many meshes and materials as after the import
            self.assertEqual(self.lines(ask, "keeps its last version"), 1)

    def test_the_player_follows_its_files(self) -> None:
        (self.folder / "My model.glb").write_bytes(model(*COLORS, names=NAMES))
        with self.workbench("--import", "My model.glb") as ask:
            self.send(ask, "save_scene")
        gameplay = self.game / "systems" / "gameplay.mojo"
        gameplay.write_text(
            "from ecs import World\nfrom input import InputActionMap\nfrom sim_runtime import sim_clips, sim_play_clip\n\n\n"
            "def tick(mut world: World, keys: InputActionMap, dt: Float32):\n"
            "    if sim_clips(world).value()[].plays == 0:\n"
            '        _ = sim_play_clip(world, "assets/tone.wav", looping=True)\n', encoding="utf-8")
        tone = self.game / "assets" / "tone.wav"

        def wave_file(cycle: int) -> bytes:
            out = io.BytesIO()
            with wave.open(out, "wb") as file:
                file.setnchannels(1)
                file.setsampwidth(2)
                file.setframerate(48000)
                file.writeframes(b"".join(struct.pack("<h", 8000 * (1 if i % cycle < cycle // 2 else -1)) for i in range(4800)))
            return out.getvalue()

        tone.write_bytes(wave_file(64))
        library = build_systems(self.game).library
        self.assertIsNotNone(library)
        command = _with_systems(self.command(PLAYER, "--headless-render", *SIZE, "--max-frames", "4294967295"), library)
        env = {**os.environ, "XDG_RUNTIME_DIR": str(self.folder), "MALPHAS_AUDIO_BACKEND": "null", "MALPHAS_STRICT": "1"}
        log = self.folder / "player.log"
        with log.open("wb") as out:
            host = subprocess.Popen(command, cwd=self.folder, env=env, stdout=out, stderr=out)
            try:
                def logged(text: str) -> bool:
                    time.sleep(0.05)  # The Player has no assistant socket, so nothing here follows its frames.
                    self.assertIsNone(host.poll(), log.read_text(errors="replace"))
                    return text in log.read_text(errors="replace")

                self.wait_for(lambda: logged("MESH POOL |"), "the first pool")
                # The Player reloads what changes after its first check, which Lavapipe can delay by seconds. So the model
                # changes until one version shows. Its reload takes several frames, and the first of them plays the clip.
                for blue in range(BLUE[2], BLUE[2] - 12, -1):
                    color = (*BLUE[:2], blue)
                    (self.folder / "next.glb").write_bytes(model(color, color, color, color, names=NAMES, width=6))
                    os.replace(self.folder / "next.glb", self.game / "assets" / "My_model.glb")
                    if self.seen_within(lambda: logged("Reloaded assets/My_model.glb"), 5):
                        break
                else:
                    self.fail("timed out waiting for the model")
                data = wave_file(48)
                tone.write_bytes(data[: len(data) // 2])
                self.wait_for(lambda: logged("assets/tone.wav keeps its last version"), "the refusal of the sound")
                tone.write_bytes(data)
                self.wait_for(lambda: logged("Reloaded assets/tone.wav"), "the sound")
                host.terminate()
                self.assertEqual(host.wait(20), 0, log.read_text(errors="replace"))
            finally:
                # Kill before leaving the block so a failed wait does not hang on `--max-frames 4294967295`.
                if host.poll() is None:
                    host.kill()
                host.wait()
        self.assertEqual(log.read_text(errors="replace").count("keeps its last version"), 1)

    def names(self, ask: Ask) -> dict[int, str]:
        """The names of the two objects of the model, by id. They are the last that the starter scene got."""
        return {entity["id"]: entity["name"] for entity in self.send(ask, "inspect_scene")["entities"][-2:]}

    def reordered(self, names: tuple[str, ...]) -> tuple[dict[int, str], PpmImage]:
        """Saves the model alone in the scene, then swaps the nodes of its file. Returns what the scene showed before."""
        (self.folder / "My model.glb").write_bytes(model(*COLORS, names=names))
        with self.workbench("--import", "My model.glb") as ask:
            for entity in (2, 3, 4):  # The objects of the starter scene
                self.send(ask, "delete_entity", entity_id=entity)
            shown = self.names(ask)
            self.send(ask, "save_scene")
        reference = self.render(CORE, 8)
        (self.game / "assets" / "My_model.glb").write_bytes(model(*COLORS, names=names, order=(1, 0)))
        return shown, reference

    def test_reordered_nodes_keep_their_objects(self) -> None:
        shown, reference = self.reordered(NAMES)
        self.assertEqual(tuple(shown.values()), NAMES)
        for core in (CORE, PLAYER):
            with self.subTest(core=core.parent.name):
                self.assert_alike(self.render(core, 8), reference)
        with self.workbench() as ask:
            self.assertEqual(self.names(ask), shown)

    def test_unnamed_nodes_follow_their_index(self) -> None:
        shown, reference = self.reordered(())
        self.assertEqual(tuple(shown.values()), ("Mesh", "Mesh"))
        self.assertLess(compare_images(self.render(CORE, 8), reference).psnr, 40)

    def test_a_scene_loads_its_files_in_one_rebuild(self) -> None:
        names = ("red.glb", "blue.glb", "green.glb")
        for name, color, z in zip(names, (RED, BLUE, GREEN), (-3, 0, 3)):
            (self.folder / name).write_bytes(model(color, color, color, color, z=z))
        with self.workbench(*(option for name in names for option in ("--import", name))) as ask:
            for entity in (2, 3, 4):  # The objects of the starter scene
                self.send(ask, "delete_entity", entity_id=entity)
            self.send(ask, "save_scene")
        self.assertEqual({file.name for file in (self.game / "assets").iterdir()}, set(names))
        (self.game / "assets" / "blue.glb").unlink()
        for core in (CORE, PLAYER):
            with self.subTest(core=core.parent.name):
                image = self.render(core, 8, lost=True)
                self.assertTrue(self.shows(image, 0) and self.shows(image, 1))


if __name__ == "__main__":
    unittest.main()
