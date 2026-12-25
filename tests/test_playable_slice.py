#!/usr/bin/env python3
"""Play samples/playable_slice in a real X11 window under Xvfb, with keys that the X server delivers.

Needs Xvfb, a Vulkan driver that presents to it (Lavapipe does), build-pal, build-shaders and build-player.
"""

from __future__ import annotations

import hashlib
import math
import os
from pathlib import Path
import queue
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from typing import Callable, NamedTuple
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

from package_project_player import build_project_player_bundle  # noqa: E402
from visual_diff import PpmImage, compare_images, write_png  # noqa: E402

WIDTH, HEIGHT = 640, 360
FRAMES = ROOT / "build" / "visual-ci"
KEY_W, KEY_A, KEY_S, KEY_D, KEY_J = 25, 38, 39, 40, 44  # X keycodes: evdev + 8.
KEY_PRESS, KEY_RELEASE, MOTION = 2, 3, 6
WALL_X, RADIUS, REST_Y = 4.8, 0.35, 0.915  # build_scene.py and CharacterConfig.humanoid().
PROBE, ARM = 0.22, 4.2  # SpringArmConfig.default().
PAD_X, SPAWN_X = 1.2, 0.0
TIMEOUT = 40.0  # For all the waits of one test, so the two tests stay under 90 s.


class X11:
    """The few X11 requests that a player needs: find the window, focus it, press keys, look at it, close it."""

    def __init__(self, display: int) -> None:
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(TIMEOUT)
        self.sock.connect(f"/tmp/.X11-unix/X{display}")
        self.sock.sendall(struct.pack("<2sHHHHH", b"l\0", 11, 0, 0, 0, 0))
        status, _, _, _, words = struct.unpack("<BBHHH", self._read(8))
        setup = self._read(words * 4)
        if status != 1:
            raise RuntimeError(f"X server refused the connection: {setup!r}")
        vendor, formats = struct.unpack_from("<H", setup, 16)[0], setup[21]
        self.root = struct.unpack_from("<I", setup, 32 + (vendor + 3) // 4 * 4 + formats * 8)[0]
        self.xtest = self._ask(98, 0, struct.pack("<HH", 5, 0) + b"XTEST\0\0\0")[9]

    def _read(self, size: int) -> bytes:
        data = bytearray()
        while len(data) < size:
            part = self.sock.recv(size - len(data))
            if not part:
                raise RuntimeError("the X server closed the connection")
            data += part
        return bytes(data)

    def _send(self, opcode: int, detail: int, body: bytes) -> None:
        self.sock.sendall(struct.pack("<BBH", opcode, detail, 1 + len(body) // 4) + body)

    def _ask(self, opcode: int, detail: int, body: bytes = b"") -> bytes:
        self._send(opcode, detail, body)
        while (reply := self._read(32))[0] > 1:
            pass  # Every client gets a MappingNotify event, asked for or not.
        if reply[0] == 0:
            raise RuntimeError(f"X11 request {opcode} failed: error {reply[1]}, opcode {reply[10]}")
        return reply + self._read(struct.unpack_from("<I", reply, 4)[0] * 4)

    def window(self) -> int:
        tree = self._ask(15, 0, struct.pack("<I", self.root))
        if struct.unpack_from("<H", tree, 16)[0] != 1:
            raise RuntimeError("expected the Player to be the only window")
        return struct.unpack_from("<I", tree, 32)[0]

    def focus(self, window: int) -> None:
        self._send(42, 0, struct.pack("<II", window, 0))
        if struct.unpack_from("<I", self._ask(43, 0), 8)[0] != window:
            raise RuntimeError("the Player window did not take the focus")

    def key(self, kind: int, keycode: int) -> None:
        """XTEST FakeInput: the server handles it as a key of its keyboard and sends it to the focused window."""
        self._send(self.xtest, 2, struct.pack("<BBxxII8xhh8x", kind, keycode, 0, 0, 0, 0))

    def move_pointer(self, x: int, y: int) -> None:
        self._send(self.xtest, 2, struct.pack("<BBxxII8xhh8x", MOTION, 0, 0, self.root, x, y))

    def screenshot(self, window: int) -> PpmImage:
        reply = self._ask(73, 2, struct.pack("<IhhHHI", window, 0, 0, WIDTH, HEIGHT, 0xFFFFFFFF))
        bgrx = reply[32:32 + WIDTH * HEIGHT * 4]
        rgb = bytearray(WIDTH * HEIGHT * 3)
        rgb[0::3], rgb[1::3], rgb[2::3] = bgrx[2::4], bgrx[1::4], bgrx[0::4]
        return PpmImage(WIDTH, HEIGHT, 255, bytes(rgb))

    def close_window(self, window: int) -> None:
        """What a window manager sends when the user closes the window."""
        def atom(name: bytes) -> int:
            padded = name.ljust((len(name) + 3) // 4 * 4, b"\0")
            return struct.unpack_from("<I", self._ask(16, 0, struct.pack("<HH", len(name), 0) + padded), 8)[0]

        event = struct.pack("<BBHII5I", 33, 32, 0, window, atom(b"WM_PROTOCOLS"), atom(b"WM_DELETE_WINDOW"), 0, 0, 0, 0)
        self._send(25, 0, struct.pack("<II", window, 0) + event)


class Sample(NamedTuple):
    """A PLAYER line of samples/playable_slice/systems/character.mojo."""

    gait: str
    x: float
    y: float
    z: float
    grounded: bool
    blocked: bool
    eye_x: float
    eye_y: float
    eye_z: float
    yaw: float
    arm: float
    trauma: float
    shake: float
    score: int
    checkpoint: bool


class Player:
    """The packaged Player, and the samples that it prints."""

    def __init__(self, launcher: Path, display: int) -> None:
        env = {k: v for k, v in os.environ.items() if k != "WAYLAND_DISPLAY"}
        env |= {"DISPLAY": f":{display}", "MALPHAS_BACKEND": "xcb", "MALPHAS_AUDIO_BACKEND": "null"}
        self.process = subprocess.Popen(
            [launcher, "--width", str(WIDTH), "--height", str(HEIGHT)],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        self.log: list[str] = []
        self.samples: list[Sample] = []
        self.bursts: list[str] = []
        self.deadline = time.monotonic() + TIMEOUT
        self.unread: queue.Queue[str | None] = queue.Queue()
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self) -> None:
        for line in self.process.stdout:
            self.unread.put(line)
        self.unread.put(None)

    def until(self, what: str, accept: Callable[[Sample], bool]) -> Sample:
        """The next sample that `accept` takes."""
        while True:
            try:
                line = self.unread.get(timeout=max(self.deadline - time.monotonic(), 0.0))
            except queue.Empty:
                line = None
            if line is None:
                raise AssertionError(f"the Player never reported: {what}\n{''.join(self.log[-30:])}")
            self.log.append(line)
            if line.startswith("BURST "):
                self.bursts.append(line.split()[1])
            if line.startswith("PLAYER "):
                gait, x, y, z, grounded, blocked, *camera, score, checkpoint = line.split()[1:]
                sample = Sample(
                    gait, float(x), float(y), float(z), grounded == "1", blocked == "1", *map(float, camera),
                    int(score), checkpoint == "1",
                )
                self.samples.append(sample)
                if accept(sample):
                    return sample


def pixels(image: PpmImage, accept: Callable[[int, int, int], bool]) -> list[int]:
    """The column of each pixel whose color `accept` takes."""
    data = image.data
    return [i // 3 % image.width for i in range(0, len(data), 3) if accept(data[i], data[i + 1], data[i + 2])]


def teal(image: PpmImage) -> int:
    return len(pixels(image, lambda r, g, b: g > 45 and g > 1.6 * r and b > 0.8 * g))


def violet(image: PpmImage) -> list[int]:
    """Columns of the beacons and of the pickup burst. Nothing else in the room has their color."""
    return pixels(image, lambda r, g, b: min(r, b) > 110 and min(r, b) > 1.35 * g)


def warm_dust(image: PpmImage) -> list[int]:
    """Columns of the landing burst. The takeoff burst is bluish."""
    return pixels(image, lambda r, g, b: r > 190 and r >= b > 0.6 * r and g > 0.75 * r)


class PlayableSliceTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        FRAMES.mkdir(parents=True, exist_ok=True)
        directory = tempfile.TemporaryDirectory(prefix="malphas-slice-")
        cls.addClassCleanup(directory.cleanup)
        cls.bundle = build_project_player_bundle(ROOT / "samples" / "playable_slice", Path(directory.name) / "slice")

    def setUp(self) -> None:
        ready, server_end = os.pipe()
        self.server = server = subprocess.Popen(
            ["Xvfb", "-displayfd", str(server_end), "-screen", "0", f"{WIDTH}x{HEIGHT}x24", "-nolisten", "tcp"],
            pass_fds=[server_end], stderr=subprocess.DEVNULL,
        )
        self.addCleanup(server.wait)
        self.addCleanup(server.terminate)
        os.close(server_end)
        with os.fdopen(ready) as pipe:
            self.display = display = int(pipe.readline())
        self.x11 = X11(display)
        self.addCleanup(self.x11.sock.close)
        self.player = Player(self.bundle / "bin" / "malphas-project-player", display)
        self.addCleanup(self.player.process.stdout.close)
        self.addCleanup(self.player.process.wait)
        self.addCleanup(self.player.process.kill)

    def capture(self, name: str) -> PpmImage:
        image = self.x11.screenshot(self.window)
        write_png(FRAMES / f"slice_{name}.png", image)
        print(f"FRAME {name} sha256={hashlib.sha256(image.data).hexdigest()[:16]}")
        return image

    def capture_until(self, name: str, accept: Callable[[PpmImage], bool]) -> PpmImage:
        """The first window capture that `accept` takes."""
        while not accept(image := self.x11.screenshot(self.window)):
            self.assertLess(time.monotonic(), self.player.deadline, f"no capture showed: {name}")
        write_png(FRAMES / f"slice_{name}.png", image)
        return image

    def start(self) -> Sample:
        start = self.player.until("a landing after the spawn", lambda s: s.gait == "idle" and s.grounded)
        self.window = self.x11.window()
        self.x11.focus(self.window)
        return start

    def finish(self) -> None:
        self.x11.close_window(self.window)
        self.assertEqual(self.player.process.wait(max(self.player.deadline - time.monotonic(), 1.0)), 0)
        for s in self.player.samples:
            self.assertTrue(all(map(math.isfinite, s[1:4] + s[6:13])))

    def test_collect_beacon_hit_wall_and_jump(self) -> None:
        x11, player = self.x11, self.player
        start = self.start()
        self.assertIn("fall", [s.gait for s in player.samples])
        player.until("a camera at rest", lambda s: s.trauma == 0.0)
        time.sleep(1.0)  # Let the temporal filters settle.
        idle = self.capture("idle")
        time.sleep(0.5)
        still = self.capture("still")

        x11.key(KEY_PRESS, KEY_D)
        pad = player.until("the checkpoint", lambda s: s.checkpoint)
        walking = player.until("a step to the right", lambda s: s.gait == "walk" and s.x > 1.0)
        moving = self.capture("walk")
        pickup = player.until("a pickup", lambda s: s.score == 1)
        x11.key(KEY_RELEASE, KEY_D)
        burst = self.capture_until("pickup", lambda image: len(violet(image)) > 2000)
        after = self.capture_until("collected", lambda image: len(violet(image)) < 200)
        x11.key(KEY_PRESS, KEY_D)
        touch = player.until("contact with the wall", lambda s: s.blocked)
        time.sleep(1.5)  # Keep pushing.
        wall = self.capture("wall")
        x11.key(KEY_RELEASE, KEY_D)
        stopped = player.until("a stop", lambda s: s.gait == "idle" and s.trauma == 0.0)

        x11.key(KEY_PRESS, KEY_J)
        player.until("a jump", lambda s: s.gait == "jump")
        x11.key(KEY_RELEASE, KEY_J)
        apex = player.until("the top of the jump", lambda s: s.gait == "fall")
        impact = player.until("the impact", lambda s: s.gait == "land")
        dust = self.capture_until("landing", lambda image: len(warm_dust(image)) > len(warm_dust(wall)) + 100)
        landed = player.until("a camera at rest after the landing", lambda s: s.gait == "idle" and s.trauma == 0.0)
        self.finish()

        for name, sample in dict(
            start=start, pad=pad, walking=walking, pickup=pickup, touch=touch, stopped=stopped, apex=apex, impact=impact,
            landed=landed,
        ).items():
            print(f"{name:8} {sample}")
        for resting in (start, stopped, landed):
            self.assertAlmostEqual(resting.y, REST_Y, delta=0.005)
        self.assertAlmostEqual(start.x, SPAWN_X, delta=0.01)
        self.assertGreater(apex.y, REST_Y + 0.5)
        self.assertLess(max(s.x for s in player.samples), WALL_X - RADIUS + 0.001)
        self.assertAlmostEqual(stopped.x, WALL_X - RADIUS, delta=0.05)
        self.assertAlmostEqual(stopped.x, touch.x, delta=0.03)
        self.assertGreater(walking.eye_x, 1.0)
        self.assertLess(max(s.eye_x for s in player.samples), WALL_X - PROBE)
        self.assertEqual([s.score for s in player.samples if s.x < 2.0][-1], 0)

        # The wall and the landing shake the view, which comes back to rest on the yaw of the player.
        self.assertGreater(touch.trauma, 0.3)
        self.assertGreater(impact.trauma, 0.4)
        self.assertGreater(abs(impact.shake), 0.0005)
        for resting in (stopped, landed):
            self.assertAlmostEqual(resting.shake, 0.0, delta=1e-4)
        self.assertEqual({"footstep", "takeoff", "landing", "pickup", "checkpoint"}, set(player.bursts))
        self.assertEqual((player.bursts.count("pickup"), player.bursts.count("checkpoint")), (1, 1))

        columns = [violet(image) for image in (moving, burst, after)]
        print(f"violet pixels {[len(c) for c in columns]}, burst {min(columns[1])}..{max(columns[1])}, "
              f"dust {len(warm_dust(wall))} -> {len(warm_dust(dust))}")
        self.assertGreater(len(columns[1]), 2.0 * len(columns[2]))
        noise = compare_images(idle, still)
        for name, pair in {"idle-walk": (idle, moving), "walk-wall": (moving, wall)}.items():
            change = compare_images(*pair)
            print(f"{name} MAE={change.mae:.2f} PSNR={change.psnr:.1f} dB (still: MAE={noise.mae:.3f} PSNR={noise.psnr:.1f} dB)")
            self.assertGreater(change.mae, max(3.0, 3.0 * noise.mae))
        teals = [teal(image) for image in (idle, moving, wall)]
        print(f"teal wall pixels {teals}")
        self.assertLess(teals[0] * 1.2, teals[1])
        self.assertLess(teals[1] * 1.2, teals[2])
        for image in (idle, wall):  # The orange avatar stays near the middle, left of it by the shoulder offset.
            columns = pixels(image, lambda r, g, b: r > 150 and r > 3 * b)
            self.assertGreater(len(columns), 2000)
            self.assertAlmostEqual(sum(columns) / len(columns), WIDTH / 2, delta=WIDTH * 0.09)

    def test_camera_arm_against_wall_and_respawn(self) -> None:
        x11, player = self.x11, self.player
        self.start()
        for x in range(620, 226, -8):  # The mouse turns the camera a quarter to the left, 0.004 rad per pixel.
            x11.move_pointer(x, HEIGHT // 2)
        time.sleep(0.5)

        x11.key(KEY_PRESS, KEY_S)  # Toward the camera, which has the teal wall behind.
        player.until("contact with the wall", lambda s: s.blocked)
        x11.key(KEY_RELEASE, KEY_S)
        pinned = player.until("a stop at the wall", lambda s: s.gait == "idle" and s.trauma == 0.0)
        near = self.capture("arm_short")
        x11.key(KEY_PRESS, KEY_W)
        free = player.until("a full arm", lambda s: s.arm > ARM - 0.3)
        x11.key(KEY_RELEASE, KEY_W)
        far = self.capture("arm_long")
        turn = player.samples.index(min(player.samples, key=lambda s: s.arm))  # The camera settles just after `pinned`.
        approach, retreat = player.samples[:turn + 1], player.samples[turn:]

        x11.key(KEY_PRESS, KEY_A)  # Toward the low wall in front, over it and out of the room.
        player.until("contact with the low wall", lambda s: s.blocked and s.z > 4.0)
        inside = list(player.samples)
        x11.key(KEY_PRESS, KEY_J)
        back = player.until("a respawn", lambda s: s.z < 1.0)
        x11.key(KEY_RELEASE, KEY_J)
        x11.key(KEY_RELEASE, KEY_A)
        self.finish()

        print(pinned, free, back, sep="\n")
        print("arm", " ".join(f"{s.arm:.2f}" for s in approach + retreat), f"teal {teal(near)} {teal(far)}")
        self.assertAlmostEqual(pinned.yaw, math.pi / 2, delta=0.05)
        for s in inside:
            self.assertLess(max(abs(s.eye_x), -s.eye_z), WALL_X - PROBE + 0.001, s)
            self.assertGreater(s.eye_y, PROBE, s)
        self.assertLess(pinned.arm, 0.3)
        self.assertGreater(len(approach), 10)
        for path, sign in ((approach, -1), (retreat, 1)):
            steps = [sign * (b.arm - a.arm) for a, b in zip(path, path[1:])]
            self.assertGreater(min(steps), -0.03)
            self.assertLess(max(steps), 0.3)  # A line every 0.15 m: the arm never jumps.
        self.assertLess(teal(near), 200)  # From beyond the wall, the wall would fill the view.
        self.assertAlmostEqual(back.x, PAD_X, delta=0.05)
        self.assertEqual(player.bursts.count("checkpoint"), 2)

    def test_teardown_after_a_failed_assertion(self) -> None:
        """A test that fails with a key down leaves no Player, X server or display socket behind."""
        class Failing(PlayableSliceTest):
            def runTest(self) -> None:
                self.start()
                self.x11.key(KEY_PRESS, KEY_D)
                self.fail("on purpose")

        case, result = Failing(), unittest.TestResult()
        case.run(result)
        self.assertEqual([len(result.failures), len(result.errors)], [1, 0], result.errors)
        self.assertIn("on purpose", result.failures[0][1])
        self.assertNotIn(None, (case.player.process.returncode, case.server.returncode))
        self.assertFalse(Path(f"/tmp/.X11-unix/X{case.display}").exists())


if __name__ == "__main__":
    unittest.main()
