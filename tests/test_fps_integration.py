"""Play samples/fps_integration to its end in a real X11 window under Xvfb, and repeat a script of ticks in Workbench.

Needs Xvfb, a Vulkan driver that presents to it (Lavapipe does), build-pal, build-shaders, build-player and build-editor.
"""

import math
import os
from pathlib import Path
import queue
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "scripts"), str(ROOT / "tests")]

from malphas_ctl import advance_play  # noqa: E402
from package_project_player import build_project_player_bundle  # noqa: E402
from playtest_runner import _editor, wait_for_play_state  # noqa: E402
from project_build import _with_systems  # noqa: E402
from run_host import build_host_command  # noqa: E402
from test_playable_slice import (  # noqa: E402
    BUTTON_PRESS, BUTTON_RELEASE, FRAMES, HEIGHT, KEY_DOWN, KEY_ENTER, KEY_P, KEY_PRESS, KEY_RELEASE, KEY_W, WIDTH, X11, amber,
    pixels,
)
from visual_diff import write_png  # noqa: E402

SAMPLE = ROOT / "samples" / "fps_integration"
KEY_R, KEY_F, KEY_K, KEY_M = 27, 41, 45, 58
EIGHTH = 196  # Pixels of mouse motion that turn 45 degrees, at 0.004 rad each
TIMEOUT = 15.0  # For one answer of the Player
STARTUP = 60.0  # For its first frame, which waits for the pipelines


def red(image) -> int:
    """Pixels of the foes. Nothing else in the yard is as red, and a corpse is dark."""
    return len(pixels(image, lambda r, g, b: r > 150 and r > 1.8 * max(g, b)))


def standing(ask) -> tuple[list[list[float]], list[list[float]]]:
    """Places of the foes and of the corpses. Both start at the same height, but only a corpse has parts."""
    found, after = [], 0
    while after is not None:
        page = ask({"tool": "inspect_scene", "after": after})
        found += page["entities"]
        after = page["next_after"]
    shown = [item for item in found if not item["hidden"] and item["parent_id"]]  # All but the root of the scene
    wholes = {item["parent_id"] for item in shown}
    return ([item["pos"] for item in shown if item["pos"][1] == 0.9 and item["id"] not in wholes],
            [item["pos"] for item in shown if item["id"] in wholes and item["parent_id"] not in {i["id"] for i in shown}])


class Game:
    """The packaged Player in its window, and the lines that it prints."""

    def __init__(self, test: unittest.TestCase, bundle: Path, saves: Path, display: int) -> None:
        self.test, self.log = test, []
        env = {k: v for k, v in os.environ.items() if k != "WAYLAND_DISPLAY"}
        env |= {"DISPLAY": f":{display}", "MALPHAS_BACKEND": "xcb", "MALPHAS_AUDIO_BACKEND": "null",
                "MALPHAS_SAVE_DIR": str(saves), "MALPHAS_STRICT": "1"}
        self.process = subprocess.Popen(
            [bundle / "bin" / "malphas-project-player", "--width", str(WIDTH), "--height", str(HEIGHT)],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        self.lines: queue.Queue[str] = queue.Queue()
        self.reader = threading.Thread(target=lambda: [self.lines.put(line) for line in self.process.stdout], daemon=True)
        self.reader.start()
        test.addCleanup(self.process.stdout.close)
        test.addCleanup(self.process.wait)
        test.addCleanup(self.process.kill)
        deadline = time.monotonic() + STARTUP
        self.until("MENU title", STARTUP)
        self.x11 = X11(display)
        test.addCleanup(self.x11.sock.close)
        self.window = self.x11.window()
        self.x11.focus(self.window)
        while not amber(self.x11.screenshot(self.window)):  # The title is printed before its first frame is drawn.
            test.assertLess(time.monotonic(), deadline, "the Player never drew the title")
            time.sleep(0.1)

    def until(self, start: str, timeout: float = TIMEOUT) -> str:
        """The next line that begins with `start`."""
        deadline = time.monotonic() + timeout
        while True:
            try:
                line = self.lines.get(timeout=max(deadline - time.monotonic(), 0.0)).strip()
            except queue.Empty:
                self.test.fail(f"the Player never printed {start!r}\n" + "\n".join(self.log[-30:]))
            self.log.append(line)
            if line.startswith(start):
                return line

    def tap(self, key: int, answer: str = "") -> str:
        """Holds a key until the game answers, or long enough for a frame to read it."""
        self.x11.key(KEY_PRESS, key)
        try:
            return self.until(answer) if answer else time.sleep(0.3) or ""
        finally:
            self.x11.key(KEY_RELEASE, key)
            time.sleep(0.2)

    def shoot(self) -> str:
        self.x11.key(BUTTON_PRESS, 1)
        try:
            return self.until("SHOT").removeprefix("SHOT ")
        finally:
            self.x11.key(BUTTON_RELEASE, 1)
            time.sleep(0.2)

    def turn(self, eighths: float) -> None:
        pixels = -round(eighths * EIGHTH)
        for i in range(28):
            self.x11.push_mouse(pixels * (i + 1) // 28 - pixels * i // 28, 0)
        time.sleep(0.4)

    def face(self, stand: list[float], at: list[float]) -> None:
        """Turns to a place from `stand`, which is x, z and yaw, and keeps its yaw up to date."""
        angle = math.remainder(math.atan2(stand[0] - at[0], stand[1] - at[1]) - stand[2], math.tau)
        self.turn(angle / (EIGHTH * 0.004))
        stand[2] += angle

    def next_wave(self) -> tuple[list[float], list[list[float]]]:
        """Where the player stands, as `face` takes it, and where each foe of the wave comes in."""
        count, *stand = self.until("WAVE").split()[2:]
        return [float(value) for value in stand], [
            [float(value) for value in self.until("FOE").split()[1:]] for _ in range(int(count))]

    def capture(self, name: str):
        time.sleep(0.5)  # Let the temporal filters settle.
        image = self.x11.screenshot(self.window)
        write_png(FRAMES / f"fps_{name}.png", image)
        return image


class FpsIntegrationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        FRAMES.mkdir(parents=True, exist_ok=True)
        directory = tempfile.TemporaryDirectory(prefix="malphas-fps-")
        cls.addClassCleanup(directory.cleanup)
        cls.folder = Path(directory.name)
        cls.bundle = build_project_player_bundle(SAMPLE, cls.folder / "bundle")

    def game(self, saves: str = "saves") -> Game:
        ready, server_end = os.pipe()
        server = subprocess.Popen(
            ["Xvfb", "-displayfd", str(server_end), "-screen", "0", f"{WIDTH}x{HEIGHT}x24", "-nolisten", "tcp"],
            pass_fds=[server_end], stderr=subprocess.DEVNULL)
        self.addCleanup(server.wait)
        self.addCleanup(server.terminate)
        os.close(server_end)
        with os.fdopen(ready) as pipe:
            return Game(self, self.bundle, self.folder / saves, int(pipe.readline()))

    def test_rebound_keys_survive_a_restart(self) -> None:
        saves = self.folder / "controls"
        saves.mkdir()
        game = self.game("controls")
        game.tap(KEY_DOWN, "MENU focus 2")
        game.tap(KEY_DOWN, "MENU focus 3")
        game.tap(KEY_ENTER, "MENU controls")
        game.tap(KEY_ENTER, "BIND 0")
        self.assertEqual(game.tap(KEY_K, "BOUND"), "BOUND 0 75 stored")
        game.tap(KEY_DOWN, "MENU focus 6")
        game.tap(KEY_DOWN, "MENU focus 7")
        game.tap(KEY_ENTER, "BIND 2")
        self.assertEqual(game.tap(KEY_M, "BOUND"), "BOUND 2 77 stored")
        game.capture("controls")
        game.tap(KEY_DOWN, "MENU focus 8")
        game.tap(KEY_ENTER, "MENU title")
        self.finish(game, close=True)
        self.assertEqual([file.name for file in saves.iterdir()], ["settings.mset"])

        game = self.game("controls")
        game.tap(KEY_DOWN, "MENU focus 2")
        game.tap(KEY_ENTER, "STATE")
        game.tap(KEY_F)  # Neither the old key nor the restart of the host acts.
        game.tap(KEY_R)
        self.assertEqual(game.tap(KEY_K, "SHOT"), "SHOT 2 2 0")
        game.tap(KEY_M, "MENU title")
        log = self.finish(game, close=True)
        self.assertEqual([line for line in log if line.startswith("SHOT")], ["SHOT 2 2 0"])
        self.assertEqual(log.count("MENU title"), 2)  # At the start and after M

    def test_player_finishes_the_game(self) -> None:
        saves = self.folder / "saves"
        saves.mkdir()
        game = self.game()
        game.tap(KEY_ENTER, "MENU LOAD FAILED")  # CONTINUE without a file
        game.tap(KEY_DOWN, "MENU focus 2")
        start = game.tap(KEY_ENTER, "STATE").split()
        self.assertEqual(start[1:], "1 0.0 0.915 8.0 0.0 0.0 100 0 1 2".split())
        before = red(game.capture("foes"))
        # Health of the foe after the shot, foes left and kills
        self.assertEqual([game.shoot() for _ in range(3)], ["2 2 0", "1 2 0", "0 1 1"])
        after = red(game.capture("one_down"))
        print(f"red pixels {before} -> {after}")
        self.assertGreater(before, 1000)
        self.assertLess(after, before / 2)
        self.assertEqual(game.shoot(), "none 1 1")
        game.turn(1)
        self.assertEqual(game.shoot(), "2 1 1")

        # Toward the second foe, which stays in the crosshair, and so far that no corpse lies between there and the exit.
        game.x11.key(KEY_PRESS, KEY_W)
        time.sleep(0.9)
        game.tap(KEY_W)
        game.tap(KEY_P, "MENU pause")
        game.tap(KEY_DOWN, "MENU focus 2")
        saved = game.tap(KEY_ENTER, "STATE")
        game.until("MENU SAVED")
        self.assertEqual([file.name for file in saves.iterdir()], ["slot1.msave"])
        self.assertEqual(saved.split()[7:], "100 1 1 1".split())
        self.assertNotEqual(saved.split()[2:5], start[2:5])
        game.tap(KEY_P, "MENU play")
        self.assertEqual([game.shoot() for _ in range(2)], ["1 1 1", "0 0 2"])
        game.tap(KEY_R, "MENU title")
        self.assertEqual(game.tap(KEY_ENTER, "STATE"), saved)
        self.assertIn("Cannot read slot1.msave", self.finish(game, close=True))

        game = self.game()
        self.assertEqual(game.tap(KEY_ENTER, "STATE"), saved)
        self.assertEqual([game.shoot() for _ in range(2)], ["1 1 1", "0 0 2"])
        stand, foes = game.next_wave()
        self.assertEqual(len(foes), 1)
        game.face(stand, foes[0])
        self.assertEqual([game.shoot() for _ in range(3)], ["2 1 2", "1 1 2", "0 0 3"])
        game.face(stand, [0.0, 0.0])  # The exit
        vault = game.tap(KEY_W, "STATE").split()
        self.assertEqual((vault[1:7], vault[8:]), ("2 0.0 0.915 8.0 0.0 0.0".split(), "3 1 3".split()))
        time.sleep(3.0)  # The foes come closer, so a late release of W no longer spoils the shots at 45 degrees.
        for left, turn in ((2, 0), (1, 1), (0, -2)):
            game.turn(turn)
            shots = [game.shoot().rpartition(" ")[0] for _ in range(3)]
            self.assertEqual(shots, [f"2 {left + 1}", f"1 {left + 1}", f"0 {left}"])
        stand, foes = game.next_wave()
        self.assertEqual(len(foes), 2)
        for foe in foes:
            game.face(stand, foe)
            self.assertEqual([game.shoot().split()[0] for _ in range(3)], ["2", "1", "0"])
        self.assertEqual(game.until("STATE").split()[8:], "8 2 0".split())
        game.until("WIN")
        game.until("MENU title")
        game.capture("win")
        game.tap(KEY_DOWN, "MENU focus 2")
        game.tap(KEY_DOWN, "MENU focus 3")
        game.tap(KEY_DOWN, "MENU focus 4")
        game.tap(KEY_ENTER)
        self.finish(game)

    def finish(self, game: Game, close: bool = False) -> list[str]:
        """Returns the log. A pipe holds back the lines of the host until the end, when a page leak changes the exit code."""
        if close:
            game.x11.close_window(game.window)
        code = game.process.wait(TIMEOUT)
        game.reader.join()
        log = game.log + [line.strip() for line in game.lines.queue]
        self.assertEqual(code, 0, "\n".join(log[-30:]))
        return log

    def play_ticks(self, name: str, turn: int, idle: int = 0, shots: int = 0) -> tuple[list[str], str]:
        def script(ask, step) -> None:
            for _ in range(shots):  # At the first foe, straight ahead
                step(2, "F")
                step(2)
            step(60, "W")
            step(turn, "LEFT")
            step(2, "F")
            step(100 - turn)
            if idle:
                step(idle)

        return self.play(name, script)

    def play(self, name: str, script) -> tuple[list[str], str]:
        """Plays a new game in a new Workbench. Returns the state hashes and what the game printed."""
        folder = self.folder / name
        project = folder / "game"
        project.mkdir(parents=True)
        for file in SAMPLE.glob("*.mscene"):
            (project / file.name).write_bytes(file.read_bytes())
        (project / "malphas.project").write_bytes((SAMPLE / "malphas.project").read_bytes())
        shutil.copytree(SAMPLE / "assets", project / "assets")
        command = build_host_command("editor", [
            "--shaders", str(ROOT / "build/shaders"), "--pak", str(project / "assets/foe.mpak"),
            "--project", str(project), "--headless-render", "--width", "320", "--height", "180", "--max-frames", "4294967295",
        ], root=ROOT)
        library = next((self.bundle / "lib").glob("libmalphas_project_systems*"))
        hashes = []
        env = {**os.environ, "MALPHAS_SAVE_DIR": str(folder)}
        with _editor(_with_systems(command, library), env, folder) as ask:
            def step(ticks: int, *keys: str) -> None:
                for done in range(0, ticks, 600):
                    reply = advance_play(ask, min(600, ticks - done), keys)
                    self.assertTrue(reply.get("ok"), reply)
                hashes.append(reply["state_hash"])

            wait_for_play_state(ask)
            reply = ask({"tool": "load_scene", "name": "yard"})
            self.assertTrue(reply.get("ok"), reply)
            wait_for_play_state(ask)
            reply = ask({"tool": "play_toggle", "paused": True})
            self.assertTrue(reply.get("ok"), reply)
            for keys in ((), ("DOWN",), (), ("ENTER",)):
                step(2, *keys)
            script(ask, step)
        return hashes[4:], (folder / "host.log").read_text(encoding="utf-8", errors="replace")

    def test_same_ticks_give_the_same_game(self) -> None:
        first, log = self.play_ticks("first", 31, shots=3)
        self.assertIn("SHOT 0 1 1", log)  # A death, which despawns the foe
        self.assertEqual(self.play_ticks("second", 31, shots=3)[0], first)
        other = self.play_ticks("other", 30, shots=3)[0]
        self.assertEqual(other[:7], first[:7])  # Three shots of two steps each and the walk, up to the turn
        self.assertNotEqual(other[-1], first[-1])  # The same number of ticks, one of them without the turn
        self.assertNotIn("DEAD", log)

    def test_a_dead_foe_falls_and_stays(self) -> None:
        def script(ask, step) -> None:
            def pelvis() -> list[float]:
                corpses = standing(ask)[1]
                self.assertEqual(len(corpses), 1)
                return corpses[0]

            for _ in range(3):  # At the first foe, straight ahead
                step(2, "F")
                step(2)
            self.assertGreater(pelvis()[1], 0.7)
            step(240)
            fallen = pelvis()
            self.assertLess(fallen[1], 0.45)
            step(60)
            self.assertLess(math.dist(pelvis(), fallen), 0.05)

        self.assertIn("SHOT 0 1 1", self.play("corpse", script)[1])

    def test_scenes_match_their_script(self) -> None:
        with subprocess.Popen([sys.executable, SAMPLE / "build_scenes.py", "--check"], stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, text=True, start_new_session=True) as run:
            try:
                output = run.communicate(timeout=120)[0]
            except BaseException:
                os.killpg(run.pid, signal.SIGKILL)  # The script and its editor
                raise
        self.assertEqual(run.returncode, 0, output)

    def test_foes_kill_an_idle_player(self) -> None:
        log = self.play_ticks("idle", 31, idle=900)[1].splitlines()
        dead = log.index("DEAD")
        self.assertEqual(log[dead - 1].split()[7:9], ["0", "0"])
        self.assertIn("MENU title", log[dead:])

    def test_a_foe_that_loses_the_player_walks_around_the_cover(self) -> None:
        """The player hides behind the cover of the yard, whose center is (3, 1) and whose sides are 1.5 m long."""
        def script(ask, step) -> None:
            def places() -> tuple[list[float], list[float]]:
                x, _, z = ask({"tool": "play_state", "role": "player"})["roles"][0]["position"]
                foes = standing(ask)[0]
                self.assertEqual(len(foes), 1)
                return [x, z], [foes[0][0], foes[0][2]]

            def in_cover(x: float, z: float) -> bool:
                return abs(x - 3) < 0.75 and abs(z - 1) < 0.75

            def hidden(player: list[float], foe: list[float]) -> bool:
                return any(in_cover(*(a + (b - a) * i / 200 for a, b in zip(player, foe))) for i in range(201))

            for _ in range(3):  # At the first foe, straight ahead
                step(2, "F")
                step(2)
            for key, there in (("D", lambda player, foe: player[0] > 5.2), ("W", hidden)):
                for _ in range(200):
                    if there(*places()):
                        break
                    step(2, key)
                self.assertTrue(there(*places()), key)
            step(20)
            player, foe = places()
            self.assertTrue(hidden(player, foe))
            self.assertGreater(math.dist(player, foe), 5)
            # inspect_scene rounds positions to 0.01 m (up to 0.007 m XZ diagonal error vs REACH = 1.6 m).
            for _ in range(120):
                if math.dist(player, foe) < 1.61:
                    break
                step(10)
                player, foe = places()
                self.assertFalse(in_cover(*foe), foe)
            self.assertLess(math.dist(player, foe), 1.61)

        self.play("cover", script)

    def test_a_blow_lands_on_the_cue_of_its_strike(self) -> None:
        """The nearest foe comes within reach and strikes. The blow lands 0.42 s later, on a player who is still there."""
        def script(ask, step, keys) -> None:
            def gap() -> float:
                x, _, z = ask({"tool": "play_state", "role": "player"})["roles"][0]["position"]
                return min(math.hypot(x - u, z - w) for u, _, w in standing(ask)[0])

            for _ in range(600):
                if gap() < 1.6:
                    break
                step(1)
            self.assertLess(gap(), 1.6)
            step(18)
            step(50, *keys)
            for pressed in (("P",), (), ("DOWN",), (), ("ENTER",), ()):  # SAVE prints the health.
                step(2, *pressed)

        for name, keys, health in (("stays", (), "90"), ("steps_back", ("S",), "100")):
            with self.subTest(name):
                log = self.play(name, lambda ask, step, keys=keys: script(ask, step, keys))[1].splitlines()
                states = [line.split() for line in log if line.startswith("STATE")]
                self.assertEqual((len(states), states[-1][7]), (2, health))


if __name__ == "__main__":
    unittest.main()
