"""End-to-end stdio JSON-RPC 2.0 tests for scripts/malphas_mcp.py over live Unix IPC."""

from __future__ import annotations

import base64
import json
import socket
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MCP_SCRIPT = ROOT / "scripts" / "malphas_mcp.py"


class _MockIpcServer:
    def __init__(self, sock_path: Path, ppm_path: Path) -> None:
        self.sock_path = sock_path
        self.ppm_path = ppm_path
        self.received: list[dict] = []
        self._stop = threading.Event()
        self._srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self._srv.bind(str(sock_path))
        self._srv.listen(8)
        self._srv.settimeout(0.2)
        self._thread = threading.Thread(target=self._loop, daemon=True)
        self._thread.start()

    def _loop(self) -> None:
        while not self._stop.is_set():
            try:
                conn, _ = self._srv.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with conn:
                data = b""
                while b"\n" not in data:
                    chunk = conn.recv(4096)
                    if not chunk:
                        break
                    data += chunk
                req = json.loads(data.decode("utf-8").strip())
                self.received.append(req)
                tool = req.get("tool")
                if req.get("action") == "status":
                    reply = {"ok": True, "state": "idle", "writes_locked": True}
                elif tool == "capture_viewport":
                    # Write a valid 4x2 P6 PPM for the MCP server to encode as PNG
                    self.ppm_path.write_bytes(b"P6\n4 2\n255\n" + bytes([20, 120, 220] * 8))
                    reply = {"ok": True, "path": str(self.ppm_path), "w": 4, "h": 2}
                elif tool == "write_file":
                    reply = {
                        "ok": False,
                        "error": "writes_locked",
                        "approval_required": True,
                        "pending_id": 7,
                        "path": req.get("path"),
                        "diff": "--- a\n+++ b\n",
                    }
                else:
                    reply = {"ok": True, "echo_tool": tool, "session_id": req.get("session_id")}
                conn.sendall((json.dumps(reply) + "\n").encode("utf-8"))

    def close(self) -> None:
        self._stop.set()
        self._srv.close()
        self._thread.join(timeout=2.0)


def _rpc_roundtrip(ipc_path: Path, messages: list[dict], session_id: str | None = None) -> list[dict]:
    cmd = [sys.executable, str(MCP_SCRIPT), "--ipc", str(ipc_path)]
    if session_id:
        cmd.extend(["--session-id", session_id])
    raw_in = "".join(json.dumps(m) + "\n" for m in messages).encode("utf-8")
    proc = subprocess.run(cmd, input=raw_in, capture_output=True, check=True, timeout=10)
    return [json.loads(line) for line in proc.stdout.decode("utf-8").splitlines() if line.strip()]


class MalphasMcpTests(unittest.TestCase):
    def test_mcp_handshake_capture_png_locked_write_and_session_isolation(self) -> None:
        with tempfile.TemporaryDirectory(prefix="malphas-mcp-test-") as td:
            sock_path = Path(td) / "malphas.sock"
            ppm_path = Path(td) / "vp.ppm"
            srv = _MockIpcServer(sock_path, ppm_path)
            try:
                replies = _rpc_roundtrip(
                    sock_path,
                    [
                        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}},
                        {"jsonrpc": "2.0", "method": "notifications/initialized"},
                        {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
                        {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "malphas_status", "arguments": {}}},
                        {
                            "jsonrpc": "2.0",
                            "id": 4,
                            "method": "tools/call",
                            "params": {"name": "malphas_capture_viewport", "arguments": {"scope": "viewport", "max_w": 320}},
                        },
                        {
                            "jsonrpc": "2.0",
                            "id": 5,
                            "method": "tools/call",
                            "params": {"name": "malphas_workspace_write", "arguments": {"path": "scripts/run_host.py", "content": "x"}},
                        },
                        {
                            "jsonrpc": "2.0",
                            "id": 6,
                            "method": "tools/call",
                            "params": {"name": "malphas_scene_command", "arguments": {"tool": "write_file", "args": {"path": "a"}}},
                        },
                    ],
                    session_id="client-alpha",
                )
                self.assertEqual(len(replies), 6)
                self.assertEqual(replies[0]["result"]["serverInfo"]["name"], "malphas-mcp")
                tool_names = {t["name"] for t in replies[1]["result"]["tools"]}
                self.assertIn("malphas_capture_viewport", tool_names)
                self.assertIn("malphas_workspace_write", tool_names)

                status_body = json.loads(replies[2]["result"]["content"][0]["text"])
                self.assertEqual(status_body["mcp_session_id"], "client-alpha")

                # Viewport capture returns real PNG image block and deletes temp PPM
                cap_content = replies[3]["result"]["content"]
                self.assertEqual(cap_content[1]["type"], "image")
                self.assertEqual(cap_content[1]["mimeType"], "image/png")
                png_bytes = base64.b64decode(cap_content[1]["data"])
                self.assertTrue(png_bytes.startswith(b"\x89PNG\r\n\x1a\n"))
                self.assertFalse(ppm_path.exists())

                # Locked workspace write returns diff + pending_id and flags isError=True
                wr_res = replies[4]["result"]
                self.assertTrue(wr_res["isError"])
                wr_body = json.loads(wr_res["content"][0]["text"])
                self.assertEqual(wr_body["error"], "writes_locked")
                self.assertEqual(wr_body["pending_id"], 7)

                # Scene command refuses to proxy disk write tools
                self.assertTrue(replies[5]["result"]["isError"])

                # Second distinct client gets its own session_id tag
                _ = _rpc_roundtrip(
                    sock_path,
                    [{"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": "malphas_status", "arguments": {}}}],
                    session_id="client-beta",
                )
                seen_sessions = {r.get("session_id") for r in srv.received}
                self.assertEqual(seen_sessions, {"client-alpha", "client-beta"})
            finally:
                srv.close()


if __name__ == "__main__":
    unittest.main()
