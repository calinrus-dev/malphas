"""Save and load a running game in Workbench Play and in the Player, also from another process."""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = "schema=1\nscenes={}\nassets=assets\nsystems=systems\nwidth=1280\nheight=720\n"


class SaveGameTest(unittest.TestCase):
    def test_play_player_and_other_processes(self) -> None:
        self.run_suite("tests/test_savegame.mojo", "round", ("fresh", "refused", "failed", "after", "pointer"))

    def test_goes_on_as_the_saved_game(self) -> None:
        self.run_suite("tests/test_savegame_exact.mojo", "save", ("load", "stacks", "orphan", "damaged", "damaged-physics"))

    def run_suite(self, source: str, writer: str, parts: tuple[str, ...]) -> None:
        with tempfile.TemporaryDirectory(prefix="malphas_save_") as directory:
            suite, first = Path(directory) / "suite", Path(directory) / writer
            job = subprocess.run(
                ["mojo", "build", "-O0", "--Werror", "-I", "packages", "-I", "modules", "-I", "runtime", "-I", "tests",
                 "-I", "deps/stolas/src", "-I", "deps/phoenix/src", "-Xlinker", "--allow-shlib-undefined",
                 source, "-o", str(suite)],
                cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            self.assertEqual(job.returncode, 0, job.stdout)
            (first / "Save Game").mkdir(parents=True)
            (first / "saves").mkdir()
            (first / "Save Game" / "malphas.project").write_text(MANIFEST.format("alpha,beta"), encoding="ascii")

            def play(part: str) -> subprocess.CompletedProcess:
                """Each part has its own copy of the project and of the game that the first part saved."""
                folder = Path(directory) / part
                if part != writer:
                    shutil.copytree(first, folder)
                other = folder / "Other Scene"  # The same project, which opens its other scene
                shutil.copytree(folder / "Save Game", other)
                (other / "malphas.project").write_text(MANIFEST.format("beta,alpha"), encoding="ascii")
                return subprocess.run(
                    [str(suite), str(folder / "Save Game"), str(other), str(folder / "saves"), part],
                    cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)

            self.check(writer, play(writer))
            shutil.rmtree(first / "Other Scene")
            with ThreadPoolExecutor(len(parts)) as pool:
                for part, job in zip(parts, pool.map(play, parts)):
                    self.check(part, job)

    def check(self, part: str, job: subprocess.CompletedProcess) -> None:
        with self.subTest(part):
            self.assertEqual(job.returncode, 0, job.stdout)
            self.assertIn(f"PASS SAVEGAME {part}", job.stdout)


if __name__ == "__main__":
    unittest.main()
