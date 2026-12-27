"""Captures a live headless Workbench through scripts/malphas_mcp.py, the IPC socket and the Vulkan renderer."""

from __future__ import annotations

import base64
import json
import os
import statistics
import struct
import subprocess
import sys
import tempfile
import time
import unittest
import zlib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HOST = ROOT / "build" / "verify" / "pal_posix"
CORE = ROOT / "build" / "host-editor" / "libmalphas_core.so"
SHADERS = ROOT / "build" / "shaders"
PAK = ROOT / "build" / "assets" / "showcase.mpak"
MISSING = [str(p.relative_to(ROOT)) for p in (HOST, CORE, SHADERS / "visibility_resolve.frag.spv", PAK) if not p.exists()]
WIDTH, HEIGHT = 640, 360


def _decode_png(data: bytes) -> tuple[int, int, bytes]:
    """Decodes the 8-bit RGB, filter 0 PNG that malphas_ctl.py writes."""
    pos, idat, size = 8, b"", (0, 0)
    while pos < len(data):
        length, kind = struct.unpack_from(">I4s", data, pos)
        body = data[pos + 8 : pos + 8 + length]
        if kind == b"IHDR":
            size = struct.unpack_from(">II", body)
        elif kind == b"IDAT":
            idat += body
        pos += 12 + length
    raw, stride = zlib.decompress(idat), size[0] * 3 + 1
    rows = [raw[y * stride : (y + 1) * stride] for y in range(size[1])]
    if any(row[0] for row in rows):
        raise ValueError("unexpected PNG filter")
    return size[0], size[1], b"".join(row[1:] for row in rows)


class _McpClient:
    def __init__(self, ipc: Path, session: str) -> None:
        self.session = session
        self.proc = subprocess.Popen(
            [sys.executable, str(ROOT / "scripts" / "malphas_mcp.py"), "--ipc", str(ipc), "--session-id", session],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
        )

    def send(self, name: str, **arguments: object) -> None:
        call = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": arguments}}
        self.proc.stdin.write(json.dumps(call) + "\n")
        self.proc.stdin.flush()

    def result(self) -> dict:
        return json.loads(self.proc.stdout.readline())["result"]

    def image(self) -> tuple[dict, int, int, bytes]:
        result = self.result()
        meta = json.loads(result["content"][0]["text"])
        if result["isError"]:
            raise AssertionError(meta)
        return meta, *_decode_png(base64.b64decode(result["content"][1]["data"]))

    def close(self) -> None:
        self.proc.stdin.close()
        self.proc.wait(10)
        self.proc.stdout.close()


@unittest.skipIf(MISSING, f"build first: {', '.join(MISSING)}")
class ViewportCaptureTests(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory(prefix="malphas-cap-")
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)
        self.ipc = self.dir / "ai.sock"
        env = {**os.environ, "XDG_RUNTIME_DIR": str(self.dir), "MALPHAS_AUDIO_BACKEND": "null", "MALPHAS_STRICT": "1"}
        with open(self.dir / "host.log", "wb") as log:
            self.host = subprocess.Popen(
                [str(HOST), "--core", str(CORE), "--shaders", str(SHADERS), "--pak", str(PAK), "--headless-render",
                 "--width", str(WIDTH), "--height", str(HEIGHT), "--max-frames", "4000000000", "--ai-ipc", str(self.ipc)],
                cwd=self.dir, env=env, stdout=log, stderr=log,
            )
        self.addCleanup(self.host.wait)
        self.addCleanup(self.host.kill)
        deadline = time.monotonic() + 60
        while not self.ipc.exists():
            log_text = (self.dir / "host.log").read_text(errors="replace")
            if self.host.poll() is not None and "requires Vulkan" in log_text:
                self.skipTest("no Vulkan 1.3 device")
            if self.host.poll() is not None or time.monotonic() > deadline:
                self.fail(f"Workbench did not start:\n{log_text}")
            time.sleep(0.05)

    def _client(self, session: str) -> _McpClient:
        client = _McpClient(self.ipc, session)
        self.addCleanup(client.close)
        return client

    def _assert_rendered(self, rgb: bytes) -> None:
        luma = [(rgb[i] * 54 + rgb[i + 1] * 183 + rgb[i + 2] * 19) >> 8 for i in range(0, len(rgb), 3)]
        self.assertGreater(statistics.fmean(luma), 8.0)
        self.assertGreater(statistics.pstdev(luma), 5.0)

    def test_concurrent_sessions_read_their_own_live_frames(self) -> None:
        a, b = self._client("agent-a"), self._client("agent-b")
        a.send("malphas_capture_viewport", scope="window", max_w=160)
        b.send("malphas_capture_viewport", scope="viewport", max_w=96)
        meta_a, w_a, h_a, window = a.image()
        meta_b, w_b, h_b, viewport = b.image()

        self.assertEqual((meta_a["mcp_session_id"], meta_a["scope"]), ("agent-a", "window"))
        self.assertEqual((meta_b["mcp_session_id"], meta_b["scope"]), ("agent-b", "viewport"))
        self.assertEqual((w_a, h_a), (160, 160 * HEIGHT // WIDTH))
        self.assertEqual(w_b, 96)
        # The panels around the viewport give it another aspect ratio than the window.
        self.assertNotEqual(h_b, 96 * HEIGHT // WIDTH)
        for rgb in (window, viewport):
            self._assert_rendered(rgb)

        # The next capture shows an edit made after the first one.
        a.send("malphas_scene_command", tool="set_camera", args={"yaw": 2.5, "pitch": 0.9, "dist": 3.0})
        self.assertFalse(a.result()["isError"])
        b.send("malphas_capture_viewport", scope="viewport", max_w=96)
        _, w, h, moved = b.image()
        self.assertEqual((w, h), (w_b, h_b))
        self.assertGreater(statistics.fmean(abs(p - q) for p, q in zip(viewport, moved)), 2.0)

        # SIGTERM shuts the editor down cleanly. Strict mode fails the exit code on a page leak.
        self.assertIsNone(self.host.poll())
        self.host.terminate()
        code = self.host.wait(20)
        self.assertEqual(code, 0, (self.dir / "host.log").read_text(errors="replace"))
        self.assertEqual(list(self.dir.glob("malphas-vp-*")), [])


if __name__ == "__main__":
    unittest.main()
