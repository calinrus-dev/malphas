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
KEY_D, KEY_J = 40, 44  # X keycodes: evdev + 8.
KEY_PRESS, KEY_RELEASE = 2, 3
WALL_X, RADIUS, REST_Y = 4.8, 0.35, 0.915  # build_scene.py and CharacterConfig.humanoid().
TIMEOUT = 90.0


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
    camera_x: float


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
        self.unread: queue.Queue[str | None] = queue.Queue()
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self) -> None:
        for line in self.process.stdout:
            self.unread.put(line)
        self.unread.put(None)

    def until(self, what: str, accept: Callable[[Sample], bool]) -> Sample:
        """The next sample that `accept` takes."""
        deadline = time.monotonic() + TIMEOUT
        while True:
            try:
                line = self.unread.get(timeout=max(deadline - time.monotonic(), 0.0))
            except queue.Empty:
                line = None
            if line is None:
                raise AssertionError(f"the Player never reported: {what}\n{''.join(self.log[-30:])}")
            self.log.append(line)
            if line.startswith("PLAYER "):
                gait, x, y, z, grounded, blocked, camera_x = line.split()[1:]
                sample = Sample(gait, float(x), float(y), float(z), grounded == "1", blocked == "1", float(camera_x))
                self.samples.append(sample)
                if accept(sample):
                    return sample


def pixels(image: PpmImage, accept: Callable[[int, int, int], bool]) -> list[int]:
    """The column of each pixel whose color `accept` takes."""
    data = image.data
    return [i // 3 % image.width for i in range(0, len(data), 3) if accept(data[i], data[i + 1], data[i + 2])]


class PlayableSliceTest(unittest.TestCase):
    def setUp(self) -> None:
        FRAMES.mkdir(parents=True, exist_ok=True)
        directory = tempfile.TemporaryDirectory(prefix="malphas-slice-")
        self.addCleanup(directory.cleanup)
        bundle = build_project_player_bundle(ROOT / "samples" / "playable_slice", Path(directory.name) / "slice")

        ready, server_end = os.pipe()
        server = subprocess.Popen(
            ["Xvfb", "-displayfd", str(server_end), "-screen", "0", f"{WIDTH}x{HEIGHT}x24", "-nolisten", "tcp"],
            pass_fds=[server_end], stderr=subprocess.DEVNULL,
        )
        self.addCleanup(server.wait)
        self.addCleanup(server.terminate)
        os.close(server_end)
        with os.fdopen(ready) as pipe:
            display = int(pipe.readline())
        self.x11 = X11(display)
        self.addCleanup(self.x11.sock.close)
        self.player = Player(bundle / "bin" / "malphas-project-player", display)
        self.addCleanup(self.player.process.stdout.close)
        self.addCleanup(self.player.process.wait)
        self.addCleanup(self.player.process.kill)

    def capture(self, name: str) -> PpmImage:
        image = self.x11.screenshot(self.window)
        write_png(FRAMES / f"slice_{name}.png", image)
        print(f"FRAME {name} sha256={hashlib.sha256(image.data).hexdigest()[:16]}")
        return image

    def test_walk_into_wall_and_jump(self) -> None:
        x11, player = self.x11, self.player
        start = player.until("a landing after the spawn", lambda s: s.gait == "idle" and s.grounded)
        self.assertIn("fall", [s.gait for s in player.samples])
        self.window = x11.window()
        x11.focus(self.window)
        time.sleep(1.0)  # Let the camera and the temporal filters settle.
        idle = self.capture("idle")
        time.sleep(0.5)
        still = self.capture("still")

        x11.key(KEY_PRESS, KEY_D)
        walking = player.until("a step to the right", lambda s: s.gait == "walk" and s.x > 2.0)
        moving = self.capture("walk")
        touch = player.until("contact with the wall", lambda s: s.blocked)
        time.sleep(1.5)  # Keep pushing.
        wall = self.capture("wall")
        x11.key(KEY_RELEASE, KEY_D)
        stopped = player.until("a stop", lambda s: s.gait == "idle")

        x11.key(KEY_PRESS, KEY_J)
        player.until("a jump", lambda s: s.gait == "jump")
        x11.key(KEY_RELEASE, KEY_J)
        apex = player.until("the top of the jump", lambda s: s.gait == "fall")
        landed = player.until("a landing after the jump", lambda s: s.gait == "idle" and s.grounded)
        x11.close_window(self.window)
        self.assertEqual(player.process.wait(TIMEOUT), 0)

        for name, sample in dict(start=start, walking=walking, touch=touch, stopped=stopped, apex=apex, landed=landed).items():
            print(f"{name:8} {sample}")
        self.assertTrue(all(math.isfinite(v) for s in player.samples for v in (s.x, s.y, s.z, s.camera_x)))
        for resting in (start, stopped, landed):
            self.assertAlmostEqual(resting.y, REST_Y, delta=0.005)
        self.assertAlmostEqual(start.x, 0.0, delta=0.01)
        self.assertGreater(apex.y, REST_Y + 0.5)
        self.assertLess(max(s.x for s in player.samples), WALL_X - RADIUS + 0.001)
        self.assertAlmostEqual(stopped.x, WALL_X - RADIUS, delta=0.05)
        self.assertAlmostEqual(stopped.x, touch.x, delta=0.03)
        self.assertGreater(walking.camera_x, 1.5)
        self.assertAlmostEqual(stopped.camera_x, stopped.x, delta=0.1)

        noise = compare_images(idle, still)
        for name, pair in {"idle-walk": (idle, moving), "walk-wall": (moving, wall)}.items():
            change = compare_images(*pair)
            print(f"{name} MAE={change.mae:.2f} PSNR={change.psnr:.1f} dB (still: MAE={noise.mae:.3f} PSNR={noise.psnr:.1f} dB)")
            self.assertGreater(change.mae, max(3.0, 3.0 * noise.mae))
        teal = [len(pixels(image, lambda r, g, b: g > 60 and g > 1.6 * r)) for image in (idle, moving, wall)]
        print(f"teal wall pixels {teal}")
        self.assertLess(teal[0] * 1.2, teal[1])
        self.assertLess(teal[1] * 1.2, teal[2])
        for image in (idle, wall):  # The camera keeps the orange avatar in the middle of the view.
            columns = pixels(image, lambda r, g, b: r > 150 and r > 3 * b)
            self.assertGreater(len(columns), 2000)
            self.assertAlmostEqual(sum(columns) / len(columns), WIDTH / 2, delta=WIDTH * 0.06)


if __name__ == "__main__":
    unittest.main()
