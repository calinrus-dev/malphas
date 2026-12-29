"""Go from one scene of a project to another and quit in Workbench Play and in the Player."""

from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
MANIFEST = "schema=1\nscenes={}\nassets=assets\nsystems=systems\nwidth=1280\nheight=720\n"


class SceneFlowTest(unittest.TestCase):
    def test_play_and_player(self) -> None:
        with tempfile.TemporaryDirectory(prefix="malphas_flow_") as directory:
            flow, direct = Path(directory) / "Flow Game", Path(directory) / "Direct Game"
            for folder, scenes in ((flow, "alpha,beta,broken,lost"), (direct, "beta")):
                folder.mkdir()
                (folder / "malphas.project").write_text(MANIFEST.format(scenes), encoding="ascii")
            (flow / "broken.mscene").write_bytes(b"MSCENE01")
            job = subprocess.run(
                ["mojo", "run", "-O0", "--Werror", "-I", "packages", "-I", "modules", "-I", "runtime", "-I", "tests",
                 "-I", "samples/playable_slice",
                 "-I", "deps/stolas/src", "-I", "deps/phoenix/src", "tests/test_scene_flow.mojo", str(flow), str(direct)],
                cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            self.assertEqual(job.returncode, 0, job.stdout)
            self.assertIn("PASS SCENE FLOW", job.stdout)


if __name__ == "__main__":
    unittest.main()
