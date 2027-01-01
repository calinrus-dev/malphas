"""Exercise the standalone project generator without a built editor."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "new_project.py"


class NewProject(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def cli(self, destination):
        return subprocess.run([sys.executable, "-I", SCRIPT, destination], cwd=self.root,
                              text=True, capture_output=True)

    def test_scaffold(self):
        name = "games/Arcade Café"
        result = self.cli(name)
        self.assertEqual(result.returncode, 0, result.stderr)
        project = self.root / name
        self.assertEqual((project / "malphas.project").read_bytes(),
                         b"schema=1\nscenes=main\nassets=assets\nsystems=systems\nwidth=1280\nheight=720\n")
        self.assertTrue((project / "systems" / "__init__.mojo").is_file())
        self.assertTrue((project / "systems" / "gameplay.mojo").is_file())
        self.assertIn("from systems import tick", (project / "tests" / "test_gameplay.mojo").read_text(encoding="utf-8"))
        # `malphas update` owns the recorded files, and the test belongs to the project.
        recorded = json.loads((project / ".malphas-template.json").read_text(encoding="utf-8"))["files"]
        self.assertEqual(set(recorded), {"systems/__init__.mojo", "systems/gameplay.mojo"})
        self.assertEqual(list((project / "assets").iterdir()), [])
        scene = (project / "main.mscene").read_bytes()
        self.assertEqual(scene[:8], b"MSCENE01")
        self.assertEqual(scene, (ROOT / "examples" / "project" / "main.mscene").read_bytes())

    def test_existing_paths_are_untouched(self):
        project = self.root / "game"
        project.mkdir()
        scene = project / "main.mscene"
        scene.write_bytes(b"edited")
        link = self.root / "link"
        link.symlink_to(project, target_is_directory=True)
        for target in (project, scene, link):
            with self.subTest(path=target):
                result = self.cli(target)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("already exists", result.stderr)
        self.assertEqual(list(project.iterdir()), [scene])
        self.assertEqual(scene.read_bytes(), b"edited")
