"""Walk through `malphas new`, `cd`, `malphas play` and `malphas playtest` with the real CLI, compiler, host and Vulkan driver.

Needs build-pal, build-shaders, build-player and build-editor. Without them the test fails, because so does a person at this
point.
"""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

CLI = Path(__file__).resolve().parents[1] / "scripts" / "malphas_cli.py"
FRAMES = 90
HEADLESS = ("--headless-render", "--max-frames", str(FRAMES), "--width", "320", "--height", "180")
TICK = "def tick(mut world: World, keys: InputActionMap, dt: Float32):\n"
NO_SYSTEMS = "No systems library, so the code of this project does not run"


class UserJourney(unittest.TestCase):
    def run_here(self, *command: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(command, cwd=self.folder, capture_output=True, text=True, timeout=600)

    def malphas(self, *args: str, code: int = 0) -> subprocess.CompletedProcess[str]:
        run = self.run_here(sys.executable, str(CLI), *args)
        self.assertEqual(run.returncode, code, run.stdout + run.stderr)
        return run

    def play(self) -> str:
        """Plays a tick of the systems in every frame. Returns what the CLI said."""
        run = self.malphas("play", *HEADLESS)
        self.assertEqual((run.stdout.count("TICK\n"), run.stdout.count(NO_SYSTEMS)), (FRAMES, 0), run.stdout)
        return run.stderr

    def libraries(self) -> dict[Path, int]:
        return {file: file.stat().st_mtime_ns for file in self.folder.glob(".malphas/systems/*")}

    def playtest(self) -> None:
        """The sphere, entity 3, moves two units per second. The strict host fails if any of the 20 restarts leaks a page."""
        steps = [{"tool": "bind_role", "entity_id": 3, "role": "move"}, {"play": True}, {"ticks": 60, "keys": ["D"]},
                 {"expect": {"role": "move", "axis": "x", "delta": 2.0, "tolerance": 0.001}}, {"capture": "walk.png"},
                 {"restart": 20}, {"expect": {"role": "move", "axis": "x", "delta": 0.0, "errors": 0}}]
        (self.folder / "walk.json").write_text(json.dumps({"scene": "main", "steps": steps}), encoding="utf-8")
        result = json.loads(self.malphas("playtest", "walk.json", "--json").stdout)
        self.assertEqual((result["ok"], result["passed"], result["ticks"], result["console"]), (True, 7, 60, []))
        self.assertGreater((self.folder / "walk.png").stat().st_size, 1000)
        self.assertEqual(list(self.folder.glob("*.recovery")), [])

    def test_new_play_edit_and_break(self) -> None:
        directory = tempfile.TemporaryDirectory(prefix="malphas-journey-")
        self.addCleanup(directory.cleanup)
        self.folder = Path(directory.name)
        self.assertIn("malphas new <dir>", self.malphas("play", *HEADLESS, code=1).stderr)
        self.malphas("new", "my game")
        self.folder /= "my game"
        source, scene = self.folder / "systems" / "gameplay.mojo", self.folder / "main.mscene"
        code = source.read_text(encoding="utf-8")
        self.assertEqual(code.count(TICK), 1)
        code = code.replace(TICK, f'{TICK}    print("TICK")\n')
        source.write_text(code, encoding="utf-8")

        self.assertIn("Compiling the systems of my game", self.play())
        built = self.libraries()
        self.assertEqual(len(built), 1)
        self.assertNotIn("Compiling", self.play())
        self.assertEqual(self.libraries(), built)

        # The same host without the library says once that the game stands still.
        host = json.loads(self.malphas("play", "--dry-run", *HEADLESS).stdout)["command"]
        frozen = self.run_here(*host).stdout
        self.assertEqual((frozen.count("TICK"), frozen.count(NO_SYSTEMS)), (0, 1), frozen)

        report = json.loads(self.malphas("check", "--json").stdout)
        self.assertEqual(report, {"schema": 1, "ok": True, "generation": 1, "compile_s": 0.0, "diagnostics": []})
        self.playtest()
        authored = scene.read_bytes()
        scene.write_bytes(authored[:-64])
        self.assertIn("Cannot load the first scene", self.malphas("check", code=1).stderr)
        scene.write_bytes(authored)

        source.write_text(f"{code}    var yaw = yawn\n", encoding="utf-8")
        place = f"systems/gameplay.mojo:{code.count(chr(10)) + 1}:"
        self.assertIn(place, self.malphas("play", *HEADLESS, code=1).stderr)
        report = json.loads(self.malphas("build", "--json", code=1).stdout)
        self.assertEqual((report["ok"], report["generation"], len(report["diagnostics"])), (False, 1, 1))
        error = report["diagnostics"][0]
        self.assertEqual((f"{error['file']}:{error['line']}:", error["level"]), (place, "error"))
        self.assertIn("yawn", error["text"])


if __name__ == "__main__":
    unittest.main()
