"""Exercise the launcher protocol without the network or a graphics driver."""

import contextlib
import io
import json
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
from threading import Thread
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import new_project
import project_editor
import workbench_updates as updates


def result(status, **extra):
    return {"status": status, "warnings": [], "changes": [], **extra}


@unittest.skipUnless(sys.platform == "linux", "The project launcher uses Linux local sockets")
class WorkbenchUpdates(unittest.TestCase):
    def test_launcher_passes_socket_and_preserves_scene(self):
        # Stand in for the native window and exercise the real launcher and offline updater.
        client = """
import socket, sys
from pathlib import Path
channel = socket.socket(fileno=int(sys.argv[sys.argv.index("--updates-fd") + 1]))
channel.settimeout(5)
first = channel.recv(1024)
assert first[0] == 1 and b"offline" in first
project = Path(sys.argv[sys.argv.index("--project") + 1])
assert Path(sys.argv[sys.argv.index("--pak") + 1]) == project / "assets/level.mpak"
assert (project / "systems/gameplay.mojo").read_bytes().startswith(b"# previous")
channel.sendall(bytes([2]))
assert b"updated" in channel.recv(1024)
channel.sendall(bytes([1]))
assert b"current" in channel.recv(1024)
"""
        with tempfile.TemporaryDirectory() as temp, patch.dict("os.environ", MALPHAS_OFFLINE="1"), \
                patch.object(project_editor, "EDITOR", [sys.executable, "-c", client]), \
                patch.object(project_editor, "build"), contextlib.redirect_stderr(io.StringIO()) as terminal:
            game = Path(temp) / "Test Game"
            new_project.create_project(game)
            with (game / "malphas.project").open("a") as manifest:
                manifest.write("pak=level\n")
            scene = (game / "main.mscene").read_bytes()
            source = game / "systems/gameplay.mojo"
            current = source.read_bytes()
            prior = b"# previous\n" + current
            source.write_bytes(prior)
            hashes = new_project.system_hashes({k: (game / k).read_bytes() for k in new_project.SYSTEM_FILES})
            (game / new_project.BASELINE).write_bytes(new_project.template_baseline(hashes))
            with patch.object(sys, "argv", ["project_editor.py", str(game)]):
                self.assertEqual(project_editor.main(), 0)
            self.assertEqual((game / "main.mscene").read_bytes(), scene)
            self.assertEqual(source.read_bytes(), current)
            backup = next(game.glob(".malphas-backup-*"))
            self.assertIn(str(backup), terminal.getvalue())
            self.assertEqual((backup / "systems/gameplay.mojo").read_bytes(), prior)

    def test_no_release_is_informational(self):
        missing = result("manual", latest=None, warnings=["No stable release found."])
        data = updates.packet(result("available"), missing)
        self.assertIn(b"unpublished", data)
        self.assertEqual(data[:2], bytes([1, 0]))
        self.assertEqual(updates.packet(result("manual"), missing)[:2], bytes([0, 1]))

    def test_explicit_project_apply_and_recheck(self):
        folder = Path("Demo Game")
        launcher, native = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
        native.settimeout(3)
        responses = [
            result("available", changes=["systems/gameplay.mojo"]),
            result("available", current="1.0", latest="1.1"),
            result("updated"), result("manual", warnings=["Local edit " + "x" * 100]), result("offline"),
        ]
        with launcher, patch.object(updates, "invoke", side_effect=responses) as invoke:
            worker = Thread(target=updates.serve, args=(launcher, folder))
            worker.start()
            with native:
                first = native.recv(1024)
                self.assertEqual(len(first), 402)
                self.assertEqual(first[:2], b"\x01\x02")
                self.assertIn(b"systems/gameplay.mojo", first)
                self.assertIn(b"1.0 -> 1.1", first)
                self.assertEqual(invoke.call_count, 2)
                native.sendall(updates.APPLY)
                applied = native.recv(1024)
                self.assertIn(b"updated", applied)
                invoke.assert_called_with(folder, apply=True)
                native.sendall(updates.CHECK)
                manual = native.recv(1024)
                self.assertEqual(manual[:2], b"\x00\x01")
                self.assertIn(b"Local edit", manual)
                self.assertIn(b"...\0", manual)
                native.sendall(updates.APPLY)
                self.assertEqual(native.recv(1024), manual)
                self.assertEqual(invoke.call_count, 5)
            worker.join(timeout=3)
            self.assertFalse(worker.is_alive())

    def test_offline_skips_only_the_remote_check(self):
        with patch.dict("os.environ", MALPHAS_OFFLINE="1"), patch.object(updates, "UPDATE", Path(__file__)), \
                patch("subprocess.run") as run:
            self.assertEqual(updates.invoke()["status"], "offline")
            run.assert_not_called()
            run.return_value = subprocess.CompletedProcess([], 0, json.dumps(result("current")), "")
            self.assertEqual(updates.invoke(Path("Demo Game"))["status"], "current")
            self.assertEqual(run.call_args.args[0][-2:], ["--project", "Demo Game"])
            self.assertNotIn("--apply", run.call_args.args[0])

    def test_update_failure_never_enables_apply(self):
        with contextlib.redirect_stderr(io.StringIO()), patch.dict("os.environ", MALPHAS_OFFLINE="0"), \
                patch.object(updates, "UPDATE", Path(__file__)), patch("subprocess.run") as run:
            run.side_effect = [subprocess.TimeoutExpired("release", 20),
                               subprocess.CompletedProcess([], 0, "invalid response", ""),
                               subprocess.CompletedProcess([], 1, json.dumps(result("available")), "")]
            for _ in range(3):
                self.assertEqual(updates.invoke()["status"], "error")
            with patch.object(updates, "UPDATE", Path(__file__) / "missing"):
                self.assertEqual(updates.invoke(Path("project"))["status"], "error")
