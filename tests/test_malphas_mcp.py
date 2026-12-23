"""End-to-end stdio JSON-RPC 2.0 tests for scripts/malphas_mcp.py over live Unix IPC."""

from __future__ import annotations

import base64
import ctypes
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock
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
            ppm_path = Path(td) / "malphas-vp-1.ppm"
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


def _call(rid: object, name: str, arguments: object) -> dict:
    return {"jsonrpc": "2.0", "id": rid, "method": "tools/call", "params": {"name": name, "arguments": arguments}}


class MalphasMcpHardeningTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="malphas-mcp-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def _mock(self, ppm_path: Path) -> Path:
        sock_path = self.tmp / "s.sock"
        srv = _MockIpcServer(sock_path, ppm_path)
        self.addCleanup(srv.close)
        self.srv = srv
        return sock_path

    def test_capture_leaves_files_the_client_did_not_ask_for(self) -> None:
        shared = self.tmp / "shared"
        shared.mkdir()
        shared.chmod(0o777)
        for victim in (self.tmp / "notes.txt", shared / "malphas-vp-1.ppm"):
            sock_path = self._mock(victim)
            reply = _rpc_roundtrip(sock_path, [_call(1, "malphas_capture_viewport", {})])[0]
            self.assertTrue(reply["result"]["isError"], victim)
            self.assertTrue(victim.exists(), victim)
            self.srv.close()
            sock_path.unlink()

    def test_socket_of_another_user_is_refused(self) -> None:
        sys.path.insert(0, str(ROOT / "scripts"))
        import malphas_ctl

        sock_path = self._mock(self.tmp / "malphas-vp-1.ppm")
        with mock.patch.object(malphas_ctl.os, "getuid", return_value=os.getuid() + 1):
            with self.assertRaises(SystemExit):
                malphas_ctl._ipc_request(str(sock_path), {"action": "status"})
        self.assertEqual(self.srv.received, [])

    def test_scene_command_forwards_only_editor_arguments(self) -> None:
        sock_path = self._mock(self.tmp / "malphas-vp-1.ppm")
        rejected = [
            {"tool": "undo", "args": {"action": "prompt", "text": "x"}},
            {"tool": "undo", "args": {"nested": {"action": "status"}}},
            {"tool": "undo", "args": {"session_id": "other"}},
            {"tool": "reject_write"},
        ]
        replies = _rpc_roundtrip(sock_path, [_call(i, "malphas_scene_command", a) for i, a in enumerate(rejected)])
        self.assertEqual(self.srv.received, [])
        for reply in replies:
            self.assertTrue("error" in reply or reply["result"]["isError"], reply)
        _rpc_roundtrip(sock_path, [_call(1, "malphas_scene_command", {"tool": "set_animation", "args": {"action": 1}})])
        self.assertEqual(self.srv.received[-1]["action"], 1)

    def test_scene_argument_list_covers_the_editor_parser(self) -> None:
        sys.path.insert(0, str(ROOT / "scripts"))
        import malphas_mcp

        reader = re.compile(r'(?:_json_get_\w+|_json_find_val_start|find_argument|parse_opt_bool_arg|_resolve_entity_arg)\([^"\n]*"(\w+)"')
        read = set()
        for name in ("ai_bridge.mojo", "documents.mojo", "tool_args.mojo"):
            read.update(reader.findall((ROOT / "runtime" / "workbench" / name).read_text(encoding="utf-8")))
        self.assertGreater(len(read), 30)
        self.assertEqual(read - {"tool"} - malphas_mcp.SCENE_ARG_KEYS, set())

    def test_malformed_requests_get_an_error_and_the_server_survives(self) -> None:
        bad = [
            json.dumps(_call(1, "malphas_capture_viewport", {"max_w": "x"})),
            json.dumps([{"jsonrpc": "2.0", "id": 1, "method": "ping"}]),
            json.dumps(_call(1, "malphas_scene_command", {"tool": "undo", "args": [1]})),
            json.dumps(_call(1, "malphas_workspace_read", {})),
            json.dumps(_call(1, "malphas_checkpoint_restore", {"id": None})),
            json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": [1]}),
            json.dumps({"jsonrpc": "2.0", "id": 1}),
            "null",
            "[" * 20000,
            "Content-Length: -1",
            "Content-Length: x",
        ]
        for line in bad:
            raw = (line + "\n\n" + json.dumps({"jsonrpc": "2.0", "id": 99, "method": "ping"}) + "\n").encode()
            proc = subprocess.run(
                [sys.executable, str(MCP_SCRIPT), "--ipc", str(self.tmp / "none")],
                input=raw, capture_output=True, timeout=10,
            )
            replies = [json.loads(r) for r in proc.stdout.decode().splitlines() if r.startswith("{")]
            self.assertEqual(proc.returncode, 0, line[:60])
            self.assertIn("error", replies[0] if replies else {}, line[:60])
            self.assertEqual(replies[-1].get("id"), 99, line[:60])

    def test_null_params_notifications_and_oversized_frames(self) -> None:
        note = {"jsonrpc": "2.0", "method": "notifications/progress", "params": [1]}
        body = json.dumps({"jsonrpc": "2.0", "id": 2, "method": "ping", "pad": "x" * (1 << 20)})
        raw = (
            json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/list", "params": None}) + "\n"
            + json.dumps(_call(3, "malphas_status", None)) + "\n"
            + json.dumps(note) + "\n"
            + f"Content-Length: {len(body)}\r\n\r\n{body}"
            + json.dumps({"jsonrpc": "2.0", "id": 99, "method": "ping"}) + "\n"
        ).encode()
        proc = subprocess.run(
            [sys.executable, str(MCP_SCRIPT), "--ipc", str(self.tmp / "none")],
            input=raw, capture_output=True, timeout=10,
        )
        replies = [json.loads(r) for r in proc.stdout.decode().splitlines()]
        # The notification gets no reply. The skipped frame gets one error and none of its bytes run.
        self.assertEqual([r["id"] for r in replies], [1, 3, None, 99])
        self.assertEqual(["error" in r for r in replies], [False, False, True, False])


@unittest.skipUnless(
    os.name == "posix" and shutil.which("cc") and (ROOT / "deps" / "stolas" / "pal" / "stolas_abi.h").is_file(),
    "needs a POSIX C compiler and the stolas submodule",
)
class MalphasPalIpcTests(unittest.TestCase):
    """Drives the real pal_ai.c IPC server inside a private temporary directory."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.build = Path(tempfile.mkdtemp(prefix="malphas-pal-ai-"))
        cls.addClassCleanup(shutil.rmtree, cls.build, True)
        lib = cls.build / "pal_ai.so"
        sources = [str(ROOT / "pal" / n) for n in ("pal_ai.c", "pal_ai_tools.c")]
        subprocess.run(["cc", "-std=gnu11", "-shared", "-fPIC", "-I", str(ROOT / "pal"), "-I", str(ROOT / "deps" / "stolas" / "pal"), "-o", str(lib), *sources, "-lpthread"], check=True)
        cls.lib = ctypes.CDLL(str(lib))
        cls.lib.pal_ai_create.restype = ctypes.c_void_p
        cls.lib.pal_ai_create.argtypes = [ctypes.c_char_p, ctypes.c_char_p]
        cls.lib.pal_ai_destroy.argtypes = [ctypes.c_void_p]
        cls.lib.pal_ai_poll_capture_req.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32, ctypes.c_void_p, ctypes.c_void_p]

    def setUp(self) -> None:
        self.ws = Path(tempfile.mkdtemp(prefix="ws-", dir=self.build))
        (self.ws / "a.txt").write_text("content-a", encoding="utf-8")
        self.sock_path = self.ws / "s.sock"

    def _start(self) -> int:
        rt = self.lib.pal_ai_create(str(self.ws).encode(), str(self.sock_path).encode())
        self.assertIsNotNone(rt)
        return rt

    def _ask(self, payload: object) -> dict:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
            s.settimeout(8)
            s.connect(str(self.sock_path))
            s.sendall((json.dumps(payload) + "\n").encode())
            data = b""
            while not data.endswith(b"\n"):
                chunk = s.recv(4096)
                if not chunk:
                    break
                data += chunk
        return json.loads(data)

    def test_tool_key_decides_the_route(self) -> None:
        rt = self._start()
        try:
            for extra in ({"action": "status"}, {"args": {"action": "status"}}):
                reply = self._ask({**extra, "tool": "read_file", "path": "a.txt"})
                self.assertEqual(reply.get("content"), "content-a", extra)
            self.assertIn("writes_locked", self._ask({"action": "status"}))
            long = self._ask({"tool": "read_file", "path": "a.txt", "pad": "x" * 5000})
            self.assertEqual(long.get("error"), "request_too_large")
        finally:
            self.lib.pal_ai_destroy(rt)

    def test_agent_writes_skip_protected_paths(self) -> None:
        for d in (".github/workflows", ".claude", "src"):
            (self.ws / d).mkdir(parents=True)
        (self.ws / "link").symlink_to(self.ws / ".claude")
        rt = self._start()
        try:
            configure = ctypes.CFUNCTYPE(ctypes.c_int32, ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32, ctypes.c_uint32)
            table = (ctypes.c_void_p * 8)()
            self.lib.pal_ai_fill_bridge(ctypes.c_void_p(rt), table)
            cfg = b'{"auto_approve":1}'
            configure(table[2])(table[0], cfg, len(cfg), 0)
            for path in (".env", ".env-prod", "src/.ENV.local", ".github/workflows/ci.yml", "./.claude/settings.json", "link/x.json", ".mcp.json"):
                reply = self._ask({"tool": "write_file", "path": path, "content": "x"})
                self.assertEqual(reply.get("error"), "protected_path", path)
                self.assertFalse((self.ws / path).exists(), path)
            self.assertTrue(self._ask({"tool": "write_file", "path": "src/env.txt", "content": "x"})["ok"])
        finally:
            self.lib.pal_ai_destroy(rt)

    def test_agent_reads_skip_env_files(self) -> None:
        (self.ws / "src").mkdir()
        (self.ws / ".github").mkdir()
        for path in (".env", "src/.ENV.local", ".github/ci.yml", "env.txt"):
            (self.ws / path).write_text("KEY=1", encoding="utf-8")
        (self.ws / "notes.txt").symlink_to(self.ws / ".env")
        rt = self._start()
        try:
            for path in (".env", "./src/.ENV.local"):
                reply = self._ask({"tool": "read_file", "path": path})
                self.assertEqual(reply, {"ok": False, "error": "protected_path"}, path)
            self.assertFalse(self._ask({"tool": "read_file", "path": "notes.txt"})["ok"])  # No link is followed
            for path in (".github/ci.yml", "env.txt"):
                self.assertEqual(self._ask({"tool": "read_file", "path": path})["content"], "KEY=1", path)
        finally:
            self.lib.pal_ai_destroy(rt)

    def test_slow_client_cannot_hold_the_server_or_its_exit(self) -> None:
        rt = self._start()
        slow = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.addCleanup(slow.close)
        slow.connect(str(self.sock_path))
        stop = threading.Event()

        def drip() -> None:
            try:
                while not stop.wait(0.4):
                    slow.send(b" ")
            except OSError:
                pass

        thread = threading.Thread(target=drip)
        thread.start()
        try:
            time.sleep(0.1)
            start = time.monotonic()
            self._ask({"action": "status"})
            self.assertLess(time.monotonic() - start, 2.5)
            second = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
            self.addCleanup(second.close)
            second.connect(str(self.sock_path))
            second.send(b" ")
            time.sleep(0.3)
            start = time.monotonic()
            self.lib.pal_ai_destroy(rt)
            self.assertLess(time.monotonic() - start, 0.5)
        finally:
            stop.set()
            thread.join()

    def test_second_editor_does_not_take_over_the_socket(self) -> None:
        first = self._start()
        second = self._start()
        try:
            self.lib.pal_ai_destroy(second)
            self.assertIn("writes_locked", self._ask({"action": "status"}))
        finally:
            self.lib.pal_ai_destroy(first)
        stale = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        stale.bind(str(self.sock_path))
        stale.close()
        third = self._start()
        try:
            self.assertIn("writes_locked", self._ask({"action": "status"}))
        finally:
            self.lib.pal_ai_destroy(third)

    def test_capture_without_runtime_dir_uses_a_private_directory(self) -> None:
        saved = os.environ.pop("XDG_RUNTIME_DIR", None)
        if saved is not None:
            self.addCleanup(os.environ.__setitem__, "XDG_RUNTIME_DIR", saved)
        rt = self._start()
        replies: list[dict] = []
        client = threading.Thread(target=lambda: replies.append(self._ask({"tool": "capture_viewport"})))
        client.start()
        try:
            path = ctypes.create_string_buffer(192)
            deadline = time.monotonic() + 3
            while not self.lib.pal_ai_poll_capture_req(rt, path, 192, None, None) and time.monotonic() < deadline:
                time.sleep(0.01)
            parent = os.stat(Path(path.value.decode()).parent)
            self.assertEqual((parent.st_uid, parent.st_mode & 0o077), (os.getuid(), 0))
        finally:
            client.join()
            self.lib.pal_ai_destroy(rt)


if __name__ == "__main__":
    unittest.main()
