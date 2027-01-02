"""Playtest scripts: validation, expectation math and runs against a mock host process over IPC.

Run with `--ai-ipc`, this file is the mock host: a Workbench with the starter project open.
"""

from __future__ import annotations

from contextlib import redirect_stderr, redirect_stdout
import io
import json
import os
from pathlib import Path
import signal
import socket
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

START_X = 1.35


class FakeEditor:
    """D and A move the role `move` along X at two units per second. Each `play_state` request runs up to 100 ticks."""

    def __init__(self, folder: Path) -> None:
        self.folder, self.requests = folder, []
        self.playing, self.x, self.speed, self.pending, self.errors = False, START_X, 0.0, 0, 0
        self.roles: set[str] = set()
        self.tape = {"mode": "idle", "ticks": 0, "mismatch_tick": 0}
        self.ending, self.disk_full = "replayed", False

    def ask(self, request: dict) -> dict:
        self.requests.append(request)
        tool, done = request["tool"], {"ok": True, "tool": request["tool"]}
        if tool == "play_replay" and request["name"] == "other":
            return {"ok": False, "tool": tool, "error": "command_failed", "detail": "The recording started from another scene"}
        if tool == "play_replay":
            self.playing, self.x, self.tape = True, START_X, {"mode": "replaying", "ticks": 0, "mismatch_tick": 0}
        elif tool == "play_record":
            self.playing, self.x, self.tape = True, START_X, {"mode": "recording", "ticks": 0, "mismatch_tick": 0}
        elif tool == "play_toggle" and self.tape["mode"] == "replaying":
            self.pending, self.speed = 120, 2.0
        elif tool in ("play_toggle", "play_stop"):
            if self.tape["mode"] == "recording" and self.disk_full:
                done["detail"] = "The recording was not written"
            self.playing, self.x, self.pending = tool == "play_toggle", START_X, 0
        elif tool == "play_step":
            if not self.playing:
                return {"ok": False, "tool": tool, "error": "not_playing"}
            self.pending, self.speed = request["ticks"], 2.0 * (("D" in request["keys"]) - ("A" in request["keys"]))
        elif tool == "play_state":
            ran = min(self.pending, 100)
            self.pending -= ran
            self.x += ran * self.speed / 60
            if self.tape["mode"] == "replaying" and ran:
                self.tape["ticks"] += ran
                if not self.pending:
                    self.tape |= {"mode": self.ending, "mismatch_tick": 120 if self.ending == "diverged" else 0}
            done["tape"] = dict(self.tape)
            wanted = {request["role"]} if "role" in request else self.roles
            roles = [{"role": role, "entity_id": 3, "position": [round(self.x, 4), 0.65, 0.0]} for role in wanted & self.roles]
            done |= {"pending_ticks": self.pending, "systems_status": "Systems ready", "error_count": self.errors, "roles": roles}
        elif tool == "bind_role":
            self.roles.add(request["role"])
        elif tool == "load_scene":
            done["ok"] = request["name"] == "main"
        elif tool == "read_log":
            done["lines"] = [{"line": 0, "time_s": 0.0, "level": "error", "text": "gameplay.mojo:51: no such thing"}]
        elif tool == "capture_viewport":
            shot = self.folder / "malphas-vp-1.ppm"
            shot.write_bytes(b"P6\n2 1\n255\n" + bytes(6))
            done["path"] = str(shot)
        else:
            return {"ok": False, "error": "unknown_or_malformed_tool"}
        return done


def serve(sock_path: str) -> int:
    """The mock host. FAKE_HOST injects a startup failure, a crash on the first step or a page leak."""
    fault = os.environ.get("FAKE_HOST", "")
    if fault == "start":
        print("error: Malphas requires Vulkan 1.3: no loader, driver or device found (vk_rc=-3)", file=sys.stderr)
        return 3
    if os.environ["MALPHAS_STRICT"] != "1" or not Path(sys.argv[sys.argv.index("--project") + 1], "malphas.project").is_file():
        return 9
    ended = []
    signal.signal(signal.SIGTERM, lambda *_: ended.append(True))
    editor = FakeEditor(Path(os.environ["XDG_RUNTIME_DIR"]))
    with socket.socket(socket.AF_UNIX) as server:
        server.bind(sock_path)
        server.listen()
        server.settimeout(0.05)
        while not ended:
            try:
                client, _ = server.accept()
            except TimeoutError:
                continue
            with client:
                request = json.loads(client.makefile().readline())
                if fault == "crash" and request["tool"] == "play_step":
                    os.kill(os.getpid(), signal.SIGKILL)
                client.sendall(json.dumps(editor.ask(request)).encode() + b"\n")
    if fault == "leak":
        print("LEAK PAL PAGES | live_allocs=1 live_bytes=4096 allocs=9 frees=8", file=sys.stderr, flush=True)
    print("WORKBENCH EXIT | backend=headless_vk")
    return 6 if fault == "leak" else 0


BIND = {"tool": "bind_role", "entity_id": 3, "role": "move"}


def moved(delta: float, tolerance: float = 0.05) -> dict:
    return {"expect": {"role": "move", "axis": "x", "delta": delta, "tolerance": tolerance}}


class PlaytestRunnerTests(unittest.TestCase):
    def setUp(self) -> None:
        import playtest_runner

        self.runner = playtest_runner
        directory = tempfile.TemporaryDirectory(prefix="malphas-playtest-")
        self.addCleanup(directory.cleanup)
        self.folder = Path(directory.name)
        self.project = self.folder / "my game"
        self.project.mkdir()
        for name in ("malphas.project", "main.mscene", "main.mscene.recovery"):
            (self.project / name).write_text(name, encoding="ascii")

    def script(self, *steps: dict, **fields: object) -> Path:
        path = self.folder / "walk.json"
        path.write_text(json.dumps({"steps": steps, **fields}), encoding="utf-8")
        return path

    def test_validation_names_the_invalid_step(self) -> None:
        play = {"play": True}
        for steps, message in (
            ((), "has no steps"),
            (({"jump": 1},), "step 1 needs exactly one of play, ticks, expect, restart, capture, tool"),
            ((play, {"ticks": 1, "restart": 1}), "step 2 needs exactly one of"),
            (({"play": 1},), "step 1: `play` takes true or false"),
            ((play, {"ticks": 0}), "step 2: `ticks` takes a positive integer"),
            ((play, {"ticks": True}), "step 2: `ticks` takes a positive integer"),
            ((play, {"ticks": 1, "keys": "D"}), "step 2: `keys` takes a list of key names"),
            ((play, {"ticks": 1, "key": ["D"]}), "step 2: `ticks` does not take `key`"),
            ((play, {"expect": {}}), "step 2: `expect` takes"),
            ((play, {"expect": {"role": "move", "axis": "w", "delta": 1}}), "step 2: `expect` takes"),
            ((play, {"expect": {"role": "move", "axis": "x"}}), "step 2: `expect` takes"),
            ((play, {"expect": {"errors": 0, "tolerance": 1}}), "step 2: `expect` takes"),
            ((play, moved(float("nan"))), "step 2: `expect` takes"),
            (({"capture": "walk.jpg"},), "step 1: `capture` takes the name of a .png file"),
            (({"ticks": 1},), 'step 1: `ticks` needs {"play": true} before it'),
            ((play, {"play": False}, moved(0)), 'step 3: `expect` needs {"play": true} before it'),
            (({"record": ""},), "step 1: `record` takes a name for the recording"),
            (({"replay": ""},),"step 1: `replay` takes the name of a recording"),
            (({"replay": "walk", "hashes": 1},), "step 1: `hashes` takes true or false"),
            (({"replay": "walk", "keys": ["D"]},), "step 1: `replay` does not take `keys`"),
        ):
            with self.subTest(steps=steps), self.assertRaises(ValueError) as caught:
                self.runner.load_script(self.script(*steps))
            self.assertIn(message, str(caught.exception))
        with self.assertRaisesRegex(ValueError, "optional `scene`"):
            self.runner.load_script(self.script(play, golden="walk.png"))
        good = [BIND, play, {"ticks": 9, "keys": ["D", "SPACE"]}, moved(0.3), {"expect": {"errors": 0}}, {"restart": 2}]
        self.assertEqual(self.runner.load_script(self.script(*good, scene="main"))["steps"], good)

    def test_expectations_measure_from_the_start_of_play(self) -> None:
        editor = FakeEditor(self.folder)
        steps = [BIND, {"play": True}, {"ticks": 60, "keys": ["d"]}, moved(2.0, 0.0001), {"ticks": 30, "keys": ["A"]}, moved(1.0),
                 {"restart": 3}, moved(0.0, 0), {"ticks": 1500, "keys": ["A"]}, moved(-50.0), {"expect": {"errors": 0}}]
        test = self.runner.Playtest(steps, editor.ask)
        for step in steps:
            test.run(step)
        self.assertEqual(test.ticks, 1590)
        sent = [request for request in editor.requests if request["tool"] != "play_state"]
        restart = [{"tool": "play_stop"}, {"tool": "play_toggle", "paused": True}]
        self.assertEqual(sent, [
            BIND, restart[1], {"tool": "play_step", "ticks": 60, "keys": ["D"]}, {"tool": "play_step", "ticks": 30, "keys": ["A"]},
            *restart * 3, *({"tool": "play_step", "ticks": ticks, "keys": ["A"]} for ticks in (600, 600, 300)),
        ])

        editor.errors = 2
        for step, message in ((moved(-49.9), "`move` moved -50.0000 along x, expected -49.9000 +/- 0.05"),
                              ({"expect": {"errors": 0}}, "the editor logged 2 errors, expected 0"),
                              ({"tool": "fly"}, "the editor refused fly: unknown_or_malformed_tool")):
            with self.assertRaises(ValueError) as caught:
                test.run(step)
            self.assertEqual(str(caught.exception), message)
        with self.assertRaisesRegex(ValueError, "no entity is bound to role `goal`.*bind_role"):
            test.position("goal")

    def test_a_replay_runs_to_its_end_before_the_next_step(self) -> None:
        editor = FakeEditor(self.folder)
        steps = [BIND, {"replay": "walk"}, moved(4.0), {"play": False}, {"replay": "walk", "hashes": True}]
        self.assertEqual(self.runner.load_script(self.script(*steps))["steps"], steps)
        test = self.runner.Playtest(steps, editor.ask)
        for step in steps:
            test.run(step)
        self.assertEqual(test.ticks, 240)
        sent = [request for request in editor.requests if request["tool"] == "play_replay"]
        self.assertEqual(sent, [
            {"tool": "play_replay", "name": "walk", "check": check, "paused": True} for check in (False, True)
        ])
        for ending, message in (
            ("diverged", "the replay of `walk` differs at tick 120"), ("idle", "the replay of `walk` ended early at tick 120"),
        ):
            editor.ending = ending
            with self.assertRaises(ValueError) as caught:
                test.run(steps[-1])
            self.assertEqual(str(caught.exception), message)
        editor.ending = "replaying"  # The host runs no more ticks.
        with mock.patch.object(self.runner, "STALL_S", 0.0), self.assertRaisesRegex(ValueError, "`walk` stalled at tick 120"):
            test.run(steps[-1])
        with self.assertRaises(ValueError) as caught:
            test.run({"replay": "other", "hashes": True})
        self.assertEqual(
            str(caught.exception), "the editor refused play_replay: command_failed (The recording started from another scene)"
        )

    def test_a_recording_takes_ticks_until_play_stops(self) -> None:
        editor = FakeEditor(self.folder)
        steps = [BIND, {"record": "walk"}, {"ticks": 60, "keys": ["D"]}, moved(2.0), {"play": False}]
        self.assertEqual(self.runner.load_script(self.script(*steps))["steps"], steps)
        test = self.runner.Playtest(steps, editor.ask)
        for step in steps:
            test.run(step)
        sent = [request for request in editor.requests if request["tool"] != "play_state"]
        self.assertEqual(sent, [
            BIND, {"tool": "play_record", "name": "walk", "paused": True}, {"tool": "play_step", "ticks": 60, "keys": ["D"]},
            {"tool": "play_stop"},
        ])
        test.run(steps[1])
        editor.disk_full = True
        with self.assertRaisesRegex(ValueError, "The recording was not written"):
            test.run(steps[-1])

    def test_stalled_ticks_time_out(self) -> None:
        import malphas_ctl

        frozen = {"ok": True, "pending_ticks": 5}
        with mock.patch.object(malphas_ctl, "STALL_S", 0.0):
            reply = malphas_ctl.advance_play(lambda request: frozen, 5)
        self.assertEqual((reply["ok"], reply["error"], reply["pending_ticks"]), (False, "play_stalled", 5))

    def playtest(self, *steps: dict, fault: str = "", built: bool = True) -> tuple[int, dict, str]:
        """Runs a script against the mock host. Returns the exit code, the JSON result and stderr."""
        from project_build import Build

        host = self.folder / "host"
        host.write_text(f'#!/bin/sh\nexec "{sys.executable}" "{Path(__file__).resolve()}" "$@"\n', encoding="utf-8")
        host.chmod(0o755)
        problem = {"file": "systems/gameplay.mojo", "line": 51, "col": 1, "level": "error", "text": "no such thing"}
        build = Build(self.folder / "lib.so", 1, 0.0, []) if built else Build(None, 0, 0.1, [problem])

        def launch(project: Path, options: list[str]) -> tuple[list[str], dict[str, str]]:
            return [str(host), "--project", str(project), *options], {**os.environ, "FAKE_HOST": fault}

        out, err = io.StringIO(), io.StringIO()
        with mock.patch.object(self.runner, "build_systems", return_value=build), redirect_stdout(out), redirect_stderr(err):
            code = self.runner.playtest(self.script(*steps), self.project, launch, as_json=True)
        return code, json.loads(out.getvalue()), err.getvalue()

    @unittest.skipUnless(sys.platform == "linux", "only the Linux host has an IPC socket")
    def test_run_against_a_host_process(self) -> None:
        before = {file: file.read_bytes() for file in self.project.iterdir()}
        picture = self.folder / "shots" / "walk.png"
        steps = [BIND, {"play": True}, {"ticks": 60, "keys": ["D"]}, moved(2.0), {"capture": str(picture)}, {"restart": 2}]
        code, result, err = self.playtest(*steps)
        self.assertEqual((code, err), (0, ""))
        self.assertEqual(result, {"schema": 1, "ok": True, "steps": 6, "passed": 6, "ticks": 60, "error": "", "diagnostics": [],
                                  "console": []})
        self.assertTrue(picture.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"))
        self.assertEqual({file: file.read_bytes() for file in self.project.iterdir()}, before)

        code, result, err = self.playtest(BIND, {"play": True}, {"ticks": 30, "keys": ["D"]}, moved(2.0))
        self.assertEqual((code, result["ok"], result["passed"], result["ticks"]), (1, False, 3, 30))
        self.assertEqual(result["error"], "step 4: `move` moved 1.0000 along x, expected 2.0000 +/- 0.05")
        self.assertEqual([line["text"] for line in result["console"]], ["gameplay.mojo:51: no such thing"])
        self.assertIn("Console error: gameplay.mojo:51", err)

    @unittest.skipUnless(sys.platform == "linux", "only the Linux host has an IPC socket")
    def test_host_failures_fail_the_run(self) -> None:
        steps = [BIND, {"play": True}, {"ticks": 60, "keys": ["D"]}, moved(2.0)]
        for fault, passed, message in (
            ("start", 0, "the editor did not start. error: Malphas requires Vulkan 1.3"),
            ("crash", 2, "step 3: the editor exited with code -9. "),
            ("leak", 4, "the editor exited with code 6. LEAK PAL PAGES | live_allocs=1 live_bytes=4096"),
        ):
            with self.subTest(fault=fault):
                code, result, _ = self.playtest(*steps, fault=fault)
                self.assertEqual((code, result["ok"], result["passed"]), (1, False, passed))
                self.assertIn(message, result["error"])
        code, result, _ = self.playtest(*steps, built=False)
        self.assertEqual((code, result["error"]), (1, "the project systems do not compile"))
        self.assertEqual(result["diagnostics"][0]["line"], 51)


if __name__ == "__main__":
    if "--ai-ipc" in sys.argv:
        sys.exit(serve(sys.argv[sys.argv.index("--ai-ipc") + 1]))
    unittest.main()
