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
        self.canned: dict[str, dict | list[dict]] = {}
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
                if tool in self.canned:
                    reply = self.canned[tool]
                    if isinstance(reply, list):  # One reply per request.
                        reply = reply.pop(0)
                elif req.get("action") == "status":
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


class MalphasMcpSessionTests(unittest.TestCase):
    """Several MCP sessions on one editor socket."""

    def setUp(self) -> None:
        sys.path.insert(0, str(ROOT / "scripts"))
        import malphas_mcp

        self.mcp = malphas_mcp
        self.tmp = Path(tempfile.mkdtemp(prefix="malphas-mcp-test-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.ppm = self.tmp / "malphas-vp-1.ppm"
        self.srv = _MockIpcServer(self.tmp / "s.sock", self.ppm)
        self.addCleanup(self.srv.close)
        self.a, self.b = self._session("a"), self._session("b")

    def _session(self, sid: str):
        return self.mcp.MalphasMcpSession(str(self.tmp / "s.sock"), session_id=sid)

    def _tool(self, session, name: str, /, **arguments: object) -> dict:
        reply = session.handle_message(_call(1, name, arguments))
        return json.loads(reply["result"]["content"][0]["text"]) if "result" in reply else reply

    def _scene(self, session, tool: str, **args: object) -> str:
        return self._tool(session, "malphas_scene_command", tool=tool, args=args).get("error", "ok")

    def test_undo_and_redo_stay_with_their_session(self) -> None:
        refused = "edit_of_another_session"
        steps = [
            (self.a, "undo", "ok"),  # No other session has edited yet
            (self.a, "spawn_entity", "ok"),
            (self.b, "undo", refused),
            (self.b, "set_selection", "ok"),
            (self.b, "undo", refused),
            (self.b, "spawn_entity", "ok"),
            (self.a, "undo", refused),
            (self.b, "undo", "ok"),
            (self.b, "undo", refused),
            (self.a, "redo", refused),
            (self.a, "undo", "ok"),
            (self.b, "redo", refused),
            (self.a, "redo", "ok"),
            (self.b, "redo", "ok"),
        ]
        for i, (session, tool, expected) in enumerate(steps):
            self.assertEqual(self._scene(session, tool), expected, (i, session.session_id, tool))
        sent = [(r["session_id"], r["tool"]) for r in self.srv.received]
        self.assertEqual(sent, [(s.session_id, t) for s, t, e in steps if e == "ok"])

    def test_edit_with_unknown_outcome_blocks_undo(self) -> None:
        self._scene(self.a, "spawn_entity")
        self._scene(self.b, "spawn_entity")
        self.srv.canned["set_color"] = {"ok": False, "error": "editor_tool_timeout"}
        self._scene(self.a, "set_color")
        for session in (self.a, self.b):
            self.assertEqual(self._scene(session, "undo"), "edit_of_another_session")
        self.srv.canned["set_color"] = {"ok": False, "tool": "set_color", "error": "writes_locked"}
        self._scene(self.b, "spawn_entity")
        self._scene(self.a, "set_color")
        self.assertEqual(self._scene(self.b, "undo"), "ok")

    def test_checkpoint_restore_keeps_later_edits_of_other_sessions(self) -> None:
        self._scene(self.a, "spawn_entity")
        self.srv.canned["checkpoint_save"] = {"ok": True, "checkpoint_id": 3}
        self._tool(self.b, "malphas_checkpoint_save")
        self._scene(self.b, "spawn_entity")
        self.assertTrue(self._tool(self.b, "malphas_checkpoint_restore", id=3)["ok"])
        for cid in (0, 3):  # `a` did not save 3, and 0 predates the edits of `b`
            self.assertEqual(self._tool(self.a, "malphas_checkpoint_restore", id=cid)["error"], "edit_of_another_session")
        self._scene(self.a, "spawn_entity")
        self.assertEqual(self._scene(self.b, "checkpoint_restore", id=3), "edit_of_another_session")

    def test_concurrent_sessions_record_the_order_the_editor_saw(self) -> None:
        def edit(sid: str) -> None:
            for _ in range(8):
                self._scene(self._session(sid), "spawn_entity")

        threads = [threading.Thread(target=edit, args=(f"c{i}",)) for i in range(4)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        log = json.loads((self.tmp / "s.sock.sessions").read_text(encoding="utf-8"))
        self.assertEqual(len(log["owners"]), 32)
        self.assertEqual(log["owners"], [r["session_id"] for r in self.srv.received])

    def test_status_reports_a_replaced_write_proposal(self) -> None:
        for session, pending_id in ((self.a, 7), (self.b, 8)):
            self.srv.canned["write_file"] = {"ok": False, "error": "writes_locked", "pending_id": pending_id}
            self._tool(session, "malphas_workspace_write", path="src/a.txt", content="x")
        for session, expected in ((self.a, (7, True)), (self.b, (8, False))):
            status = self._tool(session, "malphas_status")
            self.assertEqual((status["mcp_pending_id"], status["mcp_pending_replaced"]), expected)

    def test_failed_captures_return_an_error_and_leave_no_file(self) -> None:
        def frame(w: int, h: int, pixels: int) -> bytes:
            return b"P6\n%d %d\n255\n" % (w, h) + bytes(3 * pixels)

        path = {"ok": True, "path": str(self.ppm)}
        cases = [
            ({"ok": False, "error": "swapchain_capture_failed"}, None, "swapchain_capture_failed"),
            ({"ok": False, "error": "capture_timeout"}, None, "capture_timeout"),
            ({"ok": True}, None, "capture_without_frame"),
            ({**path, "w": 4, "h": 2}, None, "capture_decode_failed"),
            ({**path, "w": 4, "h": 2}, frame(4, 2, 7), "capture_decode_failed"),
            ({**path, "w": 0, "h": 0}, frame(0, 0, 0), "capture_decode_failed"),
            ({**path, "w": 4, "h": 2}, frame(2, 4, 8), "capture_decode_failed"),
            ({**path, "w": 65, "h": 1}, frame(65, 1, 65), "capture_decode_failed"),
        ]
        scratch = self.tmp / "scratch"
        scratch.mkdir()
        with mock.patch.object(tempfile, "tempdir", str(scratch)):
            for reply, data, error in cases:
                self.srv.canned["capture_viewport"] = reply
                if data is not None:
                    self.ppm.write_bytes(data)
                self.assertEqual(self._tool(self.a, "malphas_capture_viewport", max_w=64).get("error"), error, reply)
                self.assertFalse(self.ppm.exists(), reply)
            del self.srv.canned["capture_viewport"]
            self.assertEqual(self._tool(self.a, "malphas_capture_viewport", max_w=64)["w"], 4)
            self.assertEqual(list(scratch.iterdir()), [])
        sent = len(self.srv.received)
        for max_w in (63, 1281):
            self.assertEqual(self._tool(self.a, "malphas_capture_viewport", max_w=max_w)["error"]["code"], -32602)
        self.assertEqual(self._scene(self.a, "capture_viewport"), "disallowed_scene_tool")
        self.assertEqual(len(self.srv.received), sent)

    def test_paths_outside_the_workspace_and_secrets_are_not_sent(self) -> None:
        outside = ["", "/etc/passwd", "\\etc", "../x", "src/../../x", "src\\..\\x", "a\nb", "a" * 256]
        secret = [".env", "src/.ENV.local", ".git/config", "certs/server.PEM", "deploy.key", ".ssh/config", "x/id_ed25519"]
        for path in outside + secret:
            self.assertEqual(self._tool(self.a, "malphas_workspace_read", path=path).get("error"), "path_not_allowed", path)
            self.assertEqual(self._scene(self.a, "read_file", path=path), "path_not_allowed", path)
        for path in outside + secret + [".github/workflows/ci.yml", ".claude/settings.json", ".mcp.json"]:
            reply = self._tool(self.a, "malphas_workspace_write", path=path, content="x")
            self.assertEqual(reply.get("error"), "path_not_allowed", path)
        for tool in ("write_file", "write_file\0", "Write_file", ""):
            self.assertEqual(self._scene(self.a, tool, path="a.txt"), "disallowed_scene_tool", tool)
        self.assertEqual(self.srv.received, [])
        for path in ("src/env.txt", "docs/a..b.md", ".github/workflows/ci.yml"):
            self._tool(self.a, "malphas_workspace_read", path=path)
        self.assertEqual(len(self.srv.received), 3)

    def test_play_step_returns_the_state_after_its_last_tick(self) -> None:
        last = {"ok": True, "tick": 60, "pending_ticks": 0, "roles": [{"role": "move", "position": [3.35, 0.65, 0.0]}]}
        self.srv.canned["play_state"] = [{"ok": True, "tick": tick, "pending_ticks": 60 - tick} for tick in (1, 37)] + [last]
        self.assertEqual(self._tool(self.a, "malphas_play_step", ticks=60, keys=["d", "SPACE"]), last)
        sent = [{key: value for key, value in request.items() if key != "session_id"} for request in self.srv.received]
        self.assertEqual(sent, [{"tool": "play_step", "ticks": 60, "keys": ["D", "SPACE"]}, *[{"tool": "play_state"}] * 3])

        refused = {"ok": False, "tool": "play_step", "error": "not_playing"}
        self.srv.canned["play_step"] = refused
        self.srv.received.clear()
        self.assertEqual(self._tool(self.a, "malphas_play_step"), refused)
        for arguments in ({"ticks": 0}, {"ticks": 601}, {"ticks": "9"}, {"keys": "D"}, {"keys": [1]}, {"key": ["D"]}):
            self.assertEqual(self._tool(self.a, "malphas_play_step", **arguments)["error"]["code"], -32602, arguments)
        self.assertEqual([request["tool"] for request in self.srv.received], ["play_step"])

    def test_play_state_and_log_requests_reach_the_editor(self) -> None:
        self._tool(self.a, "malphas_play_state", role="move")
        self._tool(self.a, "malphas_read_log", offset=16, limit=64)
        self._scene(self.a, "play_toggle", paused=True)
        self._scene(self.a, "play_step", ticks=2, keys=["D"])
        sent = [{key: value for key, value in request.items() if key != "session_id"} for request in self.srv.received]
        self.assertEqual(sent, [
            {"tool": "play_state", "role": "move"}, {"tool": "read_log", "offset": 16, "limit": 64},
            {"tool": "play_toggle", "paused": True}, {"tool": "play_step", "ticks": 2, "keys": ["D"]},
        ])
        for limit in (0, 65):
            self.assertEqual(self._tool(self.a, "malphas_read_log", limit=limit)["error"]["code"], -32602)

    def test_recording_and_replay_reach_the_editor(self) -> None:
        self._tool(self.a, "malphas_play_record", name="walk")
        self._tool(self.a, "malphas_play_replay", name="walk", check=False, paused=True)
        self._scene(self.a, "play_replay", name="walk", check=False)
        sent = [{key: value for key, value in request.items() if key != "session_id"} for request in self.srv.received]
        self.assertEqual(sent, [
            {"tool": "play_record", "name": "walk"}, {"tool": "play_replay", "name": "walk", "check": False, "paused": True},
            {"tool": "play_replay", "name": "walk", "check": False},
        ])
        for name, arguments in (
            ("record", {}), ("record", {"name": "walk", "check": True}), ("record", {"name": True}),
            ("replay", {"name": "walk", "check": 1}), ("replay", {"name": "walk", "paused": "yes"}),
        ):
            self.assertEqual(self._tool(self.a, f"malphas_play_{name}", **arguments)["error"]["code"], -32602, arguments)

    def test_component_and_role_tools_reach_the_editor(self) -> None:
        steps = [
            ("add_component", {"entity_id": 3, "component": "Joint"}),
            ("set_field", {"entity_id": 3, "component": "Joint", "field": "target_entity", "value": 2}),
            ("bind_role", {"entity_id": 3, "role": "door"}),
            ("unbind_role", {"role": "door"}),
            ("remove_component", {"entity_id": 3, "component": "Joint"}),
            ("add_cue", {"entity_id": 7, "clip": 1, "time": 0.42, "kind": "custom", "name": "blow", "value": 10}),
        ]
        for tool, args in steps:
            self.assertEqual(self._scene(self.a, tool, **args), "ok", tool)
        self._tool(self.a, "malphas_inspect_entity", entity_id=3, component="Joint")
        sent = [{key: value for key, value in request.items() if key != "session_id"} for request in self.srv.received]
        self.assertEqual(sent, [
            *({"tool": tool, **args} for tool, args in steps), {"tool": "inspect_entity", "entity_id": 3, "component": "Joint"},
        ])
        for arguments in ({}, {"entity_id": 0}, {"entity_id": "3"}, {"entity_id": 3, "component": 7}):
            self.assertEqual(self._tool(self.a, "malphas_inspect_entity", **arguments)["error"]["code"], -32602, arguments)

        # Each edit is one step of the history, and a read is none: another session can undo none of them.
        log = json.loads((self.tmp / "s.sock.sessions").read_text(encoding="utf-8"))
        self.assertEqual(log["owners"], ["a"] * len(steps))
        self.assertEqual(self._scene(self.b, "undo"), "edit_of_another_session")

    def test_an_argument_cannot_replace_the_checked_tool(self) -> None:
        arguments = {"tool": "undo", "args": {"tool": "write_file", "path": "a.txt"}}
        self.assertTrue(self.a.call_tool("malphas_scene_command", arguments)["isError"])
        self.assertIn("error", self.a.handle_message(_call(1, "malphas_scene_command", arguments)))
        self.assertEqual(self.srv.received, [])

    def test_missing_editor_and_bad_session_ids(self) -> None:
        lost = self.mcp.MalphasMcpSession(str(self.tmp / "none.sock"))
        for name, arguments in (("malphas_capture_viewport", {}), ("malphas_scene_command", {"tool": "undo"})):
            self.assertEqual(self._tool(lost, name, **arguments)["error"], "ipc_unavailable")
        self.assertFalse((self.tmp / "none.sock.sessions").exists())
        for sid in ("", "a b", "x" * 65, "a\n"):
            proc = subprocess.run([sys.executable, str(MCP_SCRIPT), "--session-id", sid], input=b"", capture_output=True, timeout=10)
            self.assertEqual(proc.returncode, 2, sid)

    def test_history_tools_match_the_editor_parser(self) -> None:
        names = set()
        for name in ("ai_bridge.mojo", "scene_tools.mojo"):
            text = (ROOT / "runtime" / "workbench" / name).read_text(encoding="utf-8")
            names.update(re.findall(r'(?:bytes_eq\((?:tim, tlen|tool, length), |tool == )"(\w+)"', text))
        pal_tools = {"read_file", "list_files", "file_history"}
        self.assertEqual((self.mcp.HISTORY_TOOLS | self.mcp.VIEW_TOOLS) - names - pal_tools, set())
        may_edit = {"set_visibility", "set_animation", "new_scene", "open_project", "load_scene"}
        other = {"undo", "redo", "checkpoint_save"}
        self.assertEqual(names - self.mcp.HISTORY_TOOLS - self.mcp.VIEW_TOOLS, may_edit | other)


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
        cls.lib.pal_ai_poll_capture_req.restype = ctypes.c_uint32
        cls.lib.pal_ai_poll_capture_req.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_uint32)]
        cls.lib.pal_ai_complete_capture.argtypes = [ctypes.c_void_p, ctypes.c_uint32, ctypes.c_char_p] + [ctypes.c_uint32] * 3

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

    def _ticket(self, rt: int) -> tuple[int, int]:
        window = ctypes.c_uint32()
        deadline = time.monotonic() + 3
        while not (ticket := self.lib.pal_ai_poll_capture_req(rt, window)) and time.monotonic() < deadline:
            time.sleep(0.01)
        return ticket, window.value

    def test_capture_without_runtime_dir_uses_a_private_directory(self) -> None:
        saved = os.environ.pop("XDG_RUNTIME_DIR", None)
        if saved is not None:
            self.addCleanup(os.environ.__setitem__, "XDG_RUNTIME_DIR", saved)
        rt = self._start()
        replies: list[dict] = []
        client = threading.Thread(target=lambda: replies.append(self._ask({"tool": "capture_viewport"})))
        client.start()
        try:
            ticket, _ = self._ticket(rt)
            self.lib.pal_ai_complete_capture(rt, ticket, bytes(4 * 4 * 2), 4, 2, 1)
            client.join()
            path = Path(replies[0]["path"])
            self.addCleanup(path.unlink, True)
            parent = os.stat(path.parent)
            self.assertEqual((parent.st_uid, parent.st_mode & 0o077), (os.getuid(), 0))
        finally:
            client.join()
            self.lib.pal_ai_destroy(rt)

    def test_a_late_frame_does_not_answer_the_next_capture(self) -> None:
        with mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": str(self.ws)}):
            rt = self._start()
            replies: list[dict] = []
            request = {"tool": "capture_viewport", "scope": "window", "max_w": 64}
            client = threading.Thread(target=lambda: replies.append(self._ask(request)))
            client.start()
            try:
                ticket, window = self._ticket(rt)
                self.lib.pal_ai_complete_capture(rt, ticket - 1, bytes([9]) * (4 * 8 * 8), 8, 8, 0)
                self.assertEqual(self._ticket(rt), (ticket, 1))
                self.lib.pal_ai_complete_capture(rt, ticket, bytes([30, 20, 10, 255]) * (128 * 64), 128, 64, 1)
                client.join()
            finally:
                client.join()
                self.lib.pal_ai_destroy(rt)
        self.assertEqual((window, replies[0]["w"], replies[0]["h"]), (1, 64, 32))
        name = f"malphas-vp-{os.getpid()}{ticket:010d}.ppm"
        self.assertEqual(Path(replies[0]["path"]).name, name)
        self.assertEqual((self.ws / name).read_bytes(), b"P6\n64 32\n255\n" + bytes([10, 20, 30]) * (64 * 32))


if __name__ == "__main__":
    unittest.main()
