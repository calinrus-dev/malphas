"""Exercise the setup CLI offline, with local stand-ins for Git and Pixi."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
TOOL = """from pathlib import Path
import json, os, sys
name, args = Path(sys.argv[0]).name, sys.argv[1:]
if name == 'git' and args[0] == '--no-optional-locks':
    if args[1] == 'rev-parse':
        print(Path.cwd())
    elif args[1] == 'status':
        print(os.getenv('CHANGES', ''), end='')
    else:
        prefix = ' ' if Path('ready').exists() else '-'
        print(os.getenv('REVISION', prefix) + 'abc deps/stolas')
else:
    with open('actions', 'a') as log:
        print(json.dumps([name, *args]), file=log)
    if name == 'git':
        Path('ready').touch()
    if args[-1] == os.getenv('FAIL_AT'):
        sys.exit(7)
"""


@unittest.skipUnless(sys.platform == "linux", "Linux launcher")
class SetupWorkbench(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.cwd = Path(temp.name).resolve()
        self.repo = self.cwd / "engine"
        for folder in (".git", "scripts", "bin"):
            (self.repo / folder).mkdir(parents=True)
        for script in ("setup_workbench.py", "new_project.py"):
            shutil.copy(ROOT / "scripts" / script, self.repo / "scripts")
        shutil.copytree(ROOT / "examples/project", self.repo / "examples/project")
        (self.repo / "pixi.lock").touch()
        (self.repo / "bin/python3").symlink_to(sys.executable)
        for name in ("git", "pixi"):
            tool = self.repo / "bin" / name
            tool.write_text("#!/usr/bin/env python3\n" + TOOL)
            tool.chmod(0o755)
        self.actions = self.repo / "actions"

    def cli(self, *args, **env):
        return subprocess.run(
            [sys.executable, "-I", self.repo / "scripts/setup_workbench.py", *args],
            cwd=self.cwd, env={"PATH": str(self.repo / "bin"), "DISPLAY": ":1", **env},
            capture_output=True, text=True,
        )

    def test_check_has_no_side_effects(self):
        before = set(self.cwd.rglob("*"))
        result = self.cli("--check", "--new", "My Game", DISPLAY="")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("pixi install --locked", result.stdout)
        self.assertIn("--no-launch", result.stderr)
        self.assertEqual(set(self.cwd.rglob("*")), before)

    def test_create_build_and_reopen_from_another_directory(self):
        result = self.cli("--new", "My Game", "--no-launch", DISPLAY="")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = [json.loads(line) for line in self.actions.read_text().splitlines()]
        self.assertEqual(calls, [
            ["git", "submodule", "update", "--init", "--recursive", "--checkout"],
            ["pixi", "install", "--locked"],
            *[["pixi", "run", "--frozen", step] for step in ("build-shaders", "build-editor", "build-pal")],
        ])
        scene = self.cwd / "My Game/main.mscene"
        self.assertEqual(scene.read_bytes()[:8], b"MSCENE01")
        scene.write_bytes(b"edited")
        self.actions.unlink()
        self.assertNotEqual(self.cli("--new", "My Game").returncode, 0)
        self.assertFalse(self.actions.exists())
        result = self.cli("--project", "My Game")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = [json.loads(line) for line in self.actions.read_text().splitlines()]
        self.assertEqual(calls[0], ["pixi", "install", "--locked"])
        self.assertEqual(calls[-1][-2:], ["project-editor", str(scene.parent)])
        self.assertEqual(scene.read_bytes(), b"edited")

    def test_stop_before_writing(self):
        for env, reason in (({"CHANGES": " M deps/stolas"}, "dependency changes"),
                            ({"REVISION": "+"}, "submodule revision"),
                            ({"DISPLAY": ""}, "--no-launch")):
            with self.subTest(env=env):
                result = self.cli(**env)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(reason, result.stderr)
                self.assertFalse(self.actions.exists())
        path = self.repo / "deps/stolas"
        path.mkdir(parents=True)
        (path / "local").touch()
        self.assertIn("occupied", self.cli().stderr)
        self.assertFalse(self.actions.exists())

    def test_bad_inputs_do_not_install_anything(self):
        for args, reason in ((["--project", "missing"], "malphas.project"),
                             (["--new", "x" * 240], "240 bytes"),
                             (["--new", "a", "--project", "b"], "not allowed")):
            with self.subTest(args=args):
                result = self.cli(*args)
                self.assertEqual(result.returncode, 2)
                self.assertIn(reason, result.stderr)
        (self.repo / "bin/pixi").unlink()
        self.assertIn("pixi missing", self.cli().stderr)
        self.assertFalse(self.actions.exists())

    def test_build_failure_preserves_exit_code_and_allows_retry(self):
        result = self.cli("--new", "Game", FAIL_AT="build-editor")
        self.assertEqual(result.returncode, 7)
        self.assertIn("build-editor", result.stderr)
        self.assertFalse((self.cwd / "Game").exists())
        self.assertNotIn("project-editor", self.actions.read_text())
        self.assertEqual(self.cli().returncode, 0)
        self.assertEqual(json.loads(self.actions.read_text().splitlines()[-1])[-1], "project-editor")
