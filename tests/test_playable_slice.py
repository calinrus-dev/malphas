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
import wave

ROOT = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(ROOT / "scripts"), str(ROOT / "samples" / "playable_slice")]

import build_sounds  # noqa: E402
from package_project_player import build_project_player_bundle  # noqa: E402
from visual_diff import PpmImage, compare_images, write_png  # noqa: E402

WIDTH, HEIGHT = 640, 360
FRAMES = ROOT / "build" / "visual-ci"
KEY_W, KEY_A, KEY_S, KEY_D, KEY_J, KEY_SHIFT, KEY_SPACE = 25, 38, 39, 40, 44, 50, 65  # X keycodes: evdev + 8.
KEY_P, KEY_ENTER, KEY_UP, KEY_DOWN = 33, 36, 111, 116
KEY_PRESS, KEY_RELEASE, BUTTON_PRESS, BUTTON_RELEASE, MOTION = 2, 3, 4, 5, 6
WALL_X, RADIUS, REST_Y = 4.8, 0.35, 0.915  # build_scene.py and CharacterConfig.humanoid().
PROBE, ARM = 0.22, 4.2  # SpringArmConfig.default().
PAD_X, SPAWN_X = 1.2, 0.0
POSTS = ((-4.1, -3.0), (0.0, -2.9), (4.1, -2.8))  # systems/drone.mojo, as (x, z).
DRONE_RADIUS, FOLLOW_DISTANCE, TOO_CLOSE = 0.29, 1.8, 1.2
PILLARS = ((-3.1, -3.4, -2.1, -2.4), (1.4, -3.0, 2.2, -2.2))  # build_scene.py, as (x0, z0, x1, z1).
SCORE, RESPAWN, STAMINA = (12, 12, 180, 56), (12, 290, 180, 314), (12, 328, 180, 348)  # HUD areas, as (x0, y0, x1, y1).
SCORE_TEXT = (12, 14, 180, 34)  # The first line of the score.
RESPAWN_BUTTON, RESPAWN_FILL = (320, 180), (248, 170, 270, 190)  # systems/menu.mojo: its middle, and left of its label.
TIMEOUT = 40.0  # For all the waits of one test, so the four tests stay under 160 s.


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

    def push_mouse(self, dx: int, dy: int) -> None:
        self._send(self.xtest, 2, struct.pack("<BBxxII8xhh8x", MOTION, 1, 0, 0, dx, dy))

    def move_mouse(self, x: int, y: int) -> None:
        self._send(self.xtest, 2, struct.pack("<BBxxII8xhh8x", MOTION, 0, 0, 0, x, y))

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


class Drone(NamedTuple):
    """A DRONE line of samples/playable_slice/systems/drone.mojo."""

    mode: str
    x: float
    z: float
    post: int
    turns: int


class Player:
    """The packaged Player, and the samples that it prints."""

    def __init__(self, launcher: Path, display: int) -> None:
        env = {k: v for k, v in os.environ.items() if k != "WAYLAND_DISPLAY"}
        env |= {"DISPLAY": f":{display}", "MALPHAS_BACKEND": "xcb", "MALPHAS_AUDIO_BACKEND": "null",
                "MALPHAS_SAVE_DIR": str(launcher.parents[2] / "saves"), "MALPHAS_STRICT": "1"}  # A leaked page fails the exit.
        self.process = subprocess.Popen(
            [launcher, "--width", str(WIDTH), "--height", str(HEIGHT)],
            env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
        )
        self.log: list[str] = []
        self.samples: list[Sample] = []
        self.bursts: list[str] = []
        self.cues: list[str] = []
        self.guard: list[tuple[str, str]] = []
        self.drones: list[Drone] = []
        self.menu: list[str] = []
        self.deadline = time.monotonic() + TIMEOUT
        self.unread: queue.Queue[str | None] = queue.Queue()
        threading.Thread(target=self._pump, daemon=True).start()

    def _pump(self) -> None:
        for line in self.process.stdout:
            self.unread.put(line)
        self.unread.put(None)

    def until(self, what: str, accept: Callable[[Sample], bool]) -> Sample:
        """The next sample that `accept` takes."""
        while not (self._read(what) == "PLAYER" and accept(self.samples[-1])):
            pass
        return self.samples[-1]

    def until_drone(self, what: str, accept: Callable[[Drone, float], bool]) -> Drone:
        """The drone once `accept` takes it and its distance to the player, asked whenever either of them reports."""
        while True:
            self._read(what)
            if self.drones and self.samples and accept(self.drones[-1], self.gap()):
                return self.drones[-1]

    def until_menu(self, state: str) -> None:
        """Reads up to the next MENU line, which has to say `state`."""
        while self._read(f"MENU {state}") != "MENU":
            pass
        if self.menu[-1] != state:
            raise AssertionError(f"the menu reported {self.menu[-1]!r} instead of {state!r}")

    def gap(self) -> float:
        return math.dist(self.drones[-1][1:3], (self.samples[-1].x, self.samples[-1].z))

    def _read(self, what: str) -> str:
        """Records the next line and returns its first word."""
        try:
            line = self.unread.get(timeout=max(self.deadline - time.monotonic(), 0.0))
        except queue.Empty:
            line = None
        if line is None:
            raise AssertionError(f"the Player never reported: {what}\n{''.join(self.log[-30:])}")
        self.log.append(line)
        kind, *fields = line.split() or [""]
        if kind == "BURST":
            self.bursts.append(fields[0])
        elif kind == "CUE":
            self.cues.append(fields[0])
        elif kind == "GUARD":
            self.guard.append((fields[0], fields[1]))
        elif kind == "DRONE":
            self.drones.append(Drone(fields[0], float(fields[1]), float(fields[2]), int(fields[3]), int(fields[4])))
        elif kind == "MENU":
            self.menu.append(" ".join(fields))
        elif kind == "PLAYER":
            gait, x, y, z, grounded, blocked, *camera, score, checkpoint = fields
            self.samples.append(Sample(
                gait, float(x), float(y), float(z), grounded == "1", blocked == "1", *map(float, camera),
                int(score), checkpoint == "1",
            ))
        return kind


def crop(image: PpmImage, area: tuple[int, int, int, int]) -> PpmImage:
    x0, y0, x1, y1 = area
    rows = (image.data[(y * image.width + x0) * 3:(y * image.width + x1) * 3] for y in range(y0, y1))
    return PpmImage(x1 - x0, y1 - y0, 255, b"".join(rows))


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


def turned(image: PpmImage) -> PpmImage:
    """The image with rows and columns swapped, so that a column of `pixels` is a row of `image`."""
    w, h, data = image.width, image.height, image.data
    return PpmImage(h, w, 255, b"".join(data[(y * w + x) * 3:(y * w + x) * 3 + 3] for x in range(w) for y in range(h)))


def blue(image: PpmImage) -> list[int]:
    """Columns of the drone."""
    return pixels(image, lambda r, g, b: b > 140 and b > 1.5 * max(r, g))


def amber(image: PpmImage) -> int:
    """HUD color of what the player has collected."""
    return len(pixels(image, lambda r, g, b: r > 220 and 0.7 * r < g < 0.85 * r and 0.3 * r < b < 0.5 * r))


def green(image: PpmImage) -> list[int]:
    """Columns in the HUD color of the stamina bar and of a checkpoint that is active."""
    return pixels(image, lambda r, g, b: g > 180 and 0.45 * g < r < 0.65 * g and 0.4 * g < b < 0.6 * g)


def stamina_bar(image: PpmImage) -> int:
    """Length of the bar in the HUD."""
    return len(set(green(crop(image, STAMINA))))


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
        self.assertIn("theme", self.player.cues)
        # The host logs a clip or a font atlas that the bundle lacks or that it cannot decode.
        log = [*self.player.log, *iter(self.player.unread.get, None)]
        self.assertEqual([line for line in log if "sound clip" in line or "ui_atlas" in line], [])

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
        noise = compare_images(idle, still)
        moving = self.capture_until("walk", lambda image: teal(image) > 1.2 * teal(idle)
                                    and compare_images(idle, image).mae > max(3.0, 3.0 * noise.mae))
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

        x11.key(KEY_PRESS, KEY_SPACE)
        player.until("a jump", lambda s: s.gait == "jump")
        x11.key(KEY_RELEASE, KEY_SPACE)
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
        self.assertLessEqual({"footstep", "jump", "land", "wall_thud", "pickup_chime", "pad"}, set(player.cues))

        # Between the letters, at 214, and the panel, below 74. The distance field of the font atlas has soft edges all
        # around a letter: 329 pixels. The 5x7 fallback has a few as well, because fractional advances put the sides of its
        # cells inside of a pixel.
        soft = len(pixels(crop(idle, SCORE_TEXT), lambda r, g, b: 110 < min(r, g, b) < 190))
        print(f"HUD soft edge pixels {soft}")
        self.assertGreater(soft, 250)

        # The HUD counts the beacon and names the pad once each of them is reached.
        pips = [amber(crop(image, SCORE)) for image in (idle, after, wall)]
        pad_label = [len(green(crop(image, RESPAWN))) for image in (idle, wall)]
        print(f"HUD amber pixels {pips}, pad label {pad_label}")
        self.assertEqual(pips[0], 0)
        self.assertGreater(min(pips[1:]), 30)
        self.assertEqual(pad_label[0], 0)
        self.assertGreater(pad_label[1], 100)

        columns = [violet(image) for image in (moving, burst, after)]
        print(f"violet pixels {[len(c) for c in columns]}, burst {min(columns[1])}..{max(columns[1])}, "
              f"dust {len(warm_dust(wall))} -> {len(warm_dust(dust))}")
        self.assertGreater(len(columns[1]), 2.0 * len(columns[2]))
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
        x11.key(BUTTON_PRESS, 1)  # The click captures the pointer, in the middle of the window.
        x11.key(BUTTON_RELEASE, 1)
        time.sleep(0.5)
        for _ in range(49):  # A quarter to the left, 0.004 rad per pixel. A free pointer stops at the edge after 320.
            x11.push_mouse(-8, 0)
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

    def test_menu_with_pointer_and_keyboard(self) -> None:
        x11, player = self.x11, self.player
        self.start()

        def press_until(keycode: int, state: str) -> None:
            # Hold until the menu reports the transition so a slow frame cannot swallow a level-polled key.
            x11.key(KEY_PRESS, keycode)
            try:
                player.until_menu(state)
            finally:
                x11.key(KEY_RELEASE, keycode)

        x11.key(KEY_PRESS, KEY_D)
        player.until("the checkpoint", lambda s: s.checkpoint)
        player.until("a step past the pad", lambda s: s.x > PAD_X + 0.4)
        x11.key(KEY_RELEASE, KEY_D)
        away = player.until("a stop", lambda s: s.gait == "idle")
        press_until(KEY_P, "open")
        player.until_menu("focus 1")
        x11.move_mouse(20, 20)
        time.sleep(0.5)
        plain = sum(crop(self.capture("menu"), RESPAWN_FILL).data)
        x11.move_mouse(*RESPAWN_BUTTON)
        player.until_menu("focus 2")
        self.capture_until("menu_hover", lambda image: sum(crop(image, RESPAWN_FILL).data) > 1.2 * plain)
        x11.key(BUTTON_PRESS, 1)
        time.sleep(0.1)
        x11.key(BUTTON_RELEASE, 1)
        player.until_menu("respawn")
        back = player.until("a respawn", lambda s: abs(s.x - PAD_X) < 0.05)
        player.until("a landing on the pad", lambda s: s.gait == "idle" and s.grounded)

        time.sleep(0.5)
        press_until(KEY_P, "open")
        player.until_menu("focus 1")
        paused = len(player.samples)
        x11.key(KEY_PRESS, KEY_D)
        time.sleep(0.5)
        x11.key(KEY_RELEASE, KEY_D)
        press_until(KEY_DOWN, "focus 2")
        press_until(KEY_UP, "focus 1")
        self.assertEqual(len(player.samples), paused)
        press_until(KEY_ENTER, "resume")
        x11.key(KEY_PRESS, KEY_D)
        player.until("a step after the menu", lambda s: s.gait == "walk")
        played = player.until("a pickup", lambda s: s.score == 1)
        x11.key(KEY_RELEASE, KEY_D)

        press_until(KEY_P, "open")
        player.until_menu("focus 1")
        press_until(KEY_UP, "focus 4")  # From the first button to the last one.
        time.sleep(0.5)  # Let Lavapipe process the key release before pressing KEY_UP again.
        press_until(KEY_UP, "focus 3")  # Move up to NEW GAME.
        press_until(KEY_ENTER, "new game")
        fresh = player.until("a landing after the new game", lambda s: s.gait == "idle" and s.grounded)
        self.finish()

        print(away, back, played, fresh, sep="\n")
        self.assertTrue(played.checkpoint)
        self.assertAlmostEqual(fresh.x, SPAWN_X, delta=0.01)
        self.assertEqual((fresh.score, fresh.checkpoint), (0, False))
        self.assertEqual(player.bursts.count("checkpoint"), 2)
        self.assertNotIn("jump", [s.gait for s in player.samples])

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

    def test_beacon_tween_drone_patrol_chase_and_evade(self) -> None:
        x11, player = self.x11, self.player
        self.start()
        player.until("a camera at rest", lambda s: s.trauma == 0.0)
        time.sleep(1.0)  # The arm still follows the fall for a moment, which moves the beacon on screen.
        views = [x11.screenshot(self.window)]
        # A whole bob takes 2.4 s and a whole pulse 1.6 s. The slice counts at most 0.25 s for a frame.
        end = time.monotonic() + 2.5
        while time.monotonic() < end or len(views) < 12:
            time.sleep(0.05)
            view = x11.screenshot(self.window)
            if view.data != views[-1].data:
                views.append(view)
        # Only beacon_0 is there, in front of the teal wall. Its core is too bright for `violet`.
        beacon = [pixels(turned(crop(view, (490, 130, 640, 290))), lambda r, g, b: min(r, b) > 200) for view in views]
        rows = [sum(at) / len(at) for at in beacon]
        sizes = [len(at) for at in beacon]
        rest = self.capture("patrol")

        player.until_drone("a patrol past both pillars", lambda drone, _: drone.post == 0)
        patrol = list(player.drones)
        x11.key(KEY_PRESS, KEY_W)
        player.until_drone("a chase", lambda drone, _: drone.mode == "chase")
        x11.key(KEY_RELEASE, KEY_W)
        near = player.until_drone("a drone close behind", lambda _, gap: gap < FOLLOW_DISTANCE + 0.2)
        near_gap = player.gap()
        self.capture("chase")

        toward = KEY_D if near.x > player.samples[-1].x else KEY_A
        x11.key(KEY_PRESS, toward)
        flee = player.until_drone("an evasion", lambda drone, _: drone.mode == "evade")
        x11.key(KEY_RELEASE, toward)
        away = player.until_drone("the end of the evasion", lambda drone, _: drone.mode != "evade")
        away_gap = player.gap()

        x11.key(KEY_PRESS, KEY_SHIFT)
        x11.key(KEY_PRESS, KEY_S)
        player.until("a run", lambda s: s.gait == "run")
        tired = self.capture_until("stamina", lambda image: 0 < stamina_bar(image) < 0.8 * stamina_bar(rest))
        x11.key(KEY_RELEASE, KEY_S)
        x11.key(KEY_RELEASE, KEY_SHIFT)
        self.finish()

        travel = max(rows) - min(rows)
        between = {row for row in rows if 0.2 * travel < row - min(rows) < 0.8 * travel}
        print("beacon rows", " ".join(f"{row:.1f}" for row in rows))
        print(f"beacon rows {min(rows):.1f}..{max(rows):.1f}, {len(between)} positions between, pixels {min(sizes)}..{max(sizes)}")
        self.assertGreater(travel, 12.0)
        self.assertGreater(len(between), 1)  # It glides from end to end, a frame at a time.
        self.assertGreater(max(sizes), 1.3 * min(sizes))

        print("patrol", " ".join(f"({d.x:.2f},{d.z:.2f})" for d in patrol))
        self.assertGreater(max(d.turns for d in patrol), 1)
        self.assertLess(min(d.x for d in patrol), PILLARS[0][0])
        self.assertGreater(max(d.x for d in patrol), PILLARS[1][2])
        for (x0, z0, x1, z1), (a, b) in zip(PILLARS, zip(POSTS, POSTS[1:])):
            middle = a[1] + (b[1] - a[1]) * ((x0 + x1) / 2 - a[0]) / (b[0] - a[0])
            self.assertTrue(z0 < middle < z1, "the straight line between the posts has to cross the pillar")
        for drone in player.drones:
            self.assertLess(max(abs(drone.x), abs(drone.z)), WALL_X - DRONE_RADIUS + 0.01, drone)
            for x0, z0, x1, z1 in PILLARS:
                outside = math.hypot(max(x0 - drone.x, drone.x - x1, 0.0), max(z0 - drone.z, drone.z - z1, 0.0))
                self.assertGreater(outside, DRONE_RADIUS - 0.01, drone)
        sightings = [sum(at) / len(at) for at in map(blue, views[::3]) if len(at) > 40]  # A pillar can hide it.
        print("drone columns", " ".join(f"{column:.0f}" for column in sightings))
        self.assertGreater(max(sightings) - min(sightings), 40)

        self.assertLessEqual({("halts", "patrol"), ("starts", "chase"), ("starts", "evade"), ("halts", "evade")}, set(player.guard))
        self.assertLessEqual({"alert", "siren", "calm"}, set(player.cues))
        print(f"chase {near} at {near_gap:.2f} m, evade {flee}, away {away} at {away_gap:.2f} m")
        self.assertGreater(near_gap, TOO_CLOSE)
        self.assertGreater(away_gap, FOLLOW_DISTANCE)

        print(f"stamina bar {stamina_bar(rest)} -> {stamina_bar(tired)} pixels")


class SoundsTest(unittest.TestCase):
    def test_wavs_match_build_sounds(self) -> None:
        for name, samples in build_sounds.loops().items():
            with self.subTest(name), wave.open(str(build_sounds.ASSETS / name)) as wav:
                self.assertEqual((wav.getnchannels(), wav.getsampwidth(), wav.getframerate()), (1, 2, build_sounds.RATE))
                self.assertEqual(wav.readframes(wav.getnframes()), struct.pack(f"<{len(samples)}h", *samples))


if __name__ == "__main__":
    unittest.main()
