#!/usr/bin/env python3
"""
malphas_mcp.py — Native zero-dependency stdio MCP (Model Context Protocol) server for Malphas.

Bridges MCP JSON-RPC 2.0 clients directly to the running Malphas Workbench IPC socket
(`$MALPHAS_AI_IPC`) with per-client session IDs, reduced-res PNG viewport capture,
bilingual scene commands, RAM checkpoints, and locked-by-default diff-gated workspace writes.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import sys
import tempfile
import uuid
from pathlib import Path
from typing import Any

SCRIPTS_DIR = Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from malphas_ctl import _capture_path, _discover_ipc, _ipc_request, _parse_ppm_p6, _write_png_rgb  # noqa: E402

MCP_PROTOCOL_VERSION = "2024-11-05"
SERVER_INFO = {"name": "malphas-mcp", "version": "0.2.0"}
MAX_FRAME_BYTES = 1 << 20

# Top-level arguments read by the Workbench command parser and the PAL read tools.
SCENE_ARG_KEYS = frozenset(
    """accent_hex action after axis blend bone comp_id confirm dist enabled entity_id field field_idx hex id keep_world
    kind label light limit max_w mode name ortho_zoom parent_id path pitch prefab role roll scale scope section slot target
    target_x target_y target_z value visible weight x y yaw z""".split()
)
# Writes and their approval stay with the editor's user.
BLOCKED_SCENE_TOOLS = ("", "write_file", "approve_write", "reject_write", "file_rollback")
_JSON_TYPES = {"integer": int, "string": str, "object": dict}

TOOLS: list[dict[str, Any]] = [
    {
        "name": "malphas_status",
        "description": "Query live Malphas Workbench status, IPC health, and active MCP session ID.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "malphas_inspect_scene",
        "description": "List paginated entities in the active Malphas scene (id, parent, name, pos, editor_id).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "after": {"type": "integer", "minimum": 0},
                "limit": {"type": "integer", "minimum": 1, "maximum": 256},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "malphas_spatial_view",
        "description": "Return the 24x12 Z-buffered frustum composition grid and screen-space bounds of up to 24 entities, those in view first.",
        "inputSchema": {"type": "object", "properties": {}, "additionalProperties": False},
    },
    {
        "name": "malphas_capture_viewport",
        "description": "Capture a reduced-resolution PNG of the live Vulkan viewport or editor window.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "scope": {"type": "string", "enum": ["viewport", "window"], "default": "viewport"},
                "max_w": {"type": "integer", "minimum": 64, "maximum": 1280, "default": 640},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "malphas_scene_command",
        "description": "Execute a bilingual Workbench scene tool payload (e.g. spawn_entity, set_pos, set_color, set_light, undo, redo).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "tool": {"type": "string"},
                "args": {"type": "object", "default": {}},
            },
            "required": ["tool"],
            "additionalProperties": False,
        },
    },
    {
        "name": "malphas_checkpoint_save",
        "description": "Save a named RAM scene+camera checkpoint for instant rollback.",
        "inputSchema": {
            "type": "object",
            "properties": {"label": {"type": "string", "default": "mcp"}},
            "additionalProperties": False,
        },
    },
    {
        "name": "malphas_checkpoint_restore",
        "description": "Restore a previously saved RAM checkpoint by id (0 = auto:pre-agent).",
        "inputSchema": {
            "type": "object",
            "properties": {"id": {"type": "integer", "minimum": 0}},
            "required": ["id"],
            "additionalProperties": False,
        },
    },
    {
        "name": "malphas_workspace_read",
        "description": "Read a workspace file via the Malphas PAL sandbox.",
        "inputSchema": {
            "type": "object",
            "properties": {"path": {"type": "string"}},
            "required": ["path"],
            "additionalProperties": False,
        },
    },
    {
        "name": "malphas_workspace_write",
        "description": "Propose a workspace file write. Locked by default; returns a diff preview and pending_id for human approval.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string"},
                "content": {"type": "string"},
            },
            "required": ["path", "content"],
            "additionalProperties": False,
        },
    },
]


def _argument_error(name: str, arguments: dict[str, Any]) -> str | None:
    schema = next((t["inputSchema"] for t in TOOLS if t["name"] == name), None)
    if schema is None:
        return None
    properties = schema["properties"]
    for key in schema.get("required", ()):
        if key not in arguments:
            return f"missing argument: {key}"
    for key, value in arguments.items():
        if key not in properties:
            return f"unknown argument: {key}"
        kind = properties[key]["type"]
        if not isinstance(value, _JSON_TYPES[kind]) or isinstance(value, bool):
            return f"argument {key} must be of type {kind}"
        if value not in properties[key].get("enum", (value,)):
            return f"argument {key} is not an allowed value"
    if name == "malphas_scene_command":
        for key, value in arguments.get("args", {}).items():
            if key not in SCENE_ARG_KEYS or isinstance(value, (dict, list)):
                return f"unsupported scene argument: {key}"
        # `action` is the animation verb, a number; a string is an IPC control request.
        if isinstance(arguments.get("args", {}).get("action"), str):
            return "scene argument action must be a number"
    return None


class MalphasMcpSession:
    def __init__(self, ipc_path: str, session_id: str | None = None, timeout_s: float = 6.0) -> None:
        self.ipc_path = ipc_path
        self.session_id = session_id or f"mcp-{uuid.uuid4().hex[:12]}"
        self.timeout_s = timeout_s
        self.initialized = False

    def _call_ipc(self, payload: dict[str, Any]) -> dict[str, Any]:
        tagged = dict(payload)
        tagged.setdefault("session_id", self.session_id)
        try:
            return _ipc_request(self.ipc_path, tagged, timeout_s=self.timeout_s)
        except SystemExit as exc:
            return {"ok": False, "error": "ipc_unavailable", "detail": str(exc)}
        except OSError as exc:
            return {"ok": False, "error": "ipc_error", "detail": str(exc)}

    def call_tool(self, name: str, arguments: dict[str, Any]) -> dict[str, Any]:
        if name == "malphas_status":
            res = self._call_ipc({"action": "status"})
            res["mcp_session_id"] = self.session_id
            return self._text_result(res)
        if name == "malphas_inspect_scene":
            req: dict[str, Any] = {"tool": "inspect_scene"}
            if "after" in arguments:
                req["after"] = int(arguments["after"])
            if "limit" in arguments:
                req["limit"] = int(arguments["limit"])
            return self._text_result(self._call_ipc(req))
        if name == "malphas_spatial_view":
            return self._text_result(self._call_ipc({"tool": "spatial_view"}))
        if name == "malphas_capture_viewport":
            scope = arguments.get("scope", "viewport")
            max_w = max(64, min(1280, arguments.get("max_w", 640)))
            res = self._call_ipc({"tool": "capture_viewport", "scope": scope, "max_w": max_w})
            if not res.get("ok") or not res.get("path"):
                return self._text_result(res, is_error=True)
            ppm_path = None
            try:
                ppm_path = _capture_path(res["path"])
                w, h, rgb = _parse_ppm_p6(ppm_path)
                with tempfile.NamedTemporaryFile(suffix=".png", delete=False) as tf:
                    png_path = Path(tf.name)
                try:
                    _write_png_rgb(png_path, w, h, rgb)
                    b64 = base64.b64encode(png_path.read_bytes()).decode("ascii")
                finally:
                    png_path.unlink(missing_ok=True)
            except (OSError, ValueError) as exc:
                return self._text_result({"ok": False, "error": "capture_decode_failed", "detail": str(exc)}, is_error=True)
            finally:
                if ppm_path is not None:
                    ppm_path.unlink(missing_ok=True)
            meta = {"ok": True, "w": w, "h": h, "scope": scope, "mcp_session_id": self.session_id}
            return {
                "content": [
                    {"type": "text", "text": json.dumps(meta, separators=(",", ":"))},
                    {"type": "image", "data": b64, "mimeType": "image/png"},
                ],
                "isError": False,
            }
        if name == "malphas_scene_command":
            tool = str(arguments.get("tool", "")).strip()
            if tool in BLOCKED_SCENE_TOOLS:
                return self._text_result(
                    {"ok": False, "error": "disallowed_scene_tool", "tool": tool}, is_error=True
                )
            # `tool` goes first so that no argument can push it out of the PAL request buffer.
            return self._text_result(self._call_ipc({"tool": tool, **arguments.get("args", {})}))
        if name == "malphas_checkpoint_save":
            label = str(arguments.get("label", "mcp"))
            return self._text_result(self._call_ipc({"tool": "checkpoint_save", "label": label}))
        if name == "malphas_checkpoint_restore":
            cid = int(arguments["id"])
            return self._text_result(self._call_ipc({"tool": "checkpoint_restore", "id": cid}))
        if name == "malphas_workspace_read":
            return self._text_result(self._call_ipc({"tool": "read_file", "path": str(arguments["path"])}))
        if name == "malphas_workspace_write":
            return self._text_result(
                self._call_ipc(
                    {"tool": "write_file", "path": str(arguments["path"]), "content": str(arguments["content"])}
                )
            )
        return self._text_result({"ok": False, "error": "unknown_tool", "name": name}, is_error=True)

    @staticmethod
    def _text_result(obj: dict[str, Any], is_error: bool | None = None) -> dict[str, Any]:
        err = (not bool(obj.get("ok", True))) if is_error is None else is_error
        return {
            "content": [{"type": "text", "text": json.dumps(obj, separators=(",", ":"))}],
            "isError": err,
        }

    def handle_message(self, msg: Any) -> dict[str, Any] | None:
        if not isinstance(msg, dict):
            return self._rpc_error(None, -32600, "Request must be an object")
        method = msg.get("method")
        req_id = msg.get("id")
        params = msg.get("params")
        if params is None:
            params = {}
        if not isinstance(method, str):
            if "result" in msg or "error" in msg:
                return None
            return self._rpc_error(req_id, -32600, "Request needs a method name")
        if not isinstance(params, dict):
            return self._rpc_error(req_id, -32602, "Params must be an object") if "id" in msg else None
        if method == "notifications/initialized" or method == "notifications/cancelled":
            return None
        if method == "initialize":
            self.initialized = True
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "result": {
                    "protocolVersion": MCP_PROTOCOL_VERSION,
                    "capabilities": {"tools": {}},
                    "serverInfo": SERVER_INFO,
                },
            }
        if method == "ping":
            return {"jsonrpc": "2.0", "id": req_id, "result": {}}
        if method == "tools/list":
            return {"jsonrpc": "2.0", "id": req_id, "result": {"tools": TOOLS}}
        if method == "tools/call":
            tname = str(params.get("name", ""))
            targs = params.get("arguments")
            if targs is None:
                targs = {}
            if not isinstance(targs, dict):
                return self._rpc_error(req_id, -32602, "Tool arguments must be an object")
            invalid = _argument_error(tname, targs)
            if invalid:
                return self._rpc_error(req_id, -32602, invalid)
            return {"jsonrpc": "2.0", "id": req_id, "result": self.call_tool(tname, targs)}
        if req_id is None:
            return None
        return self._rpc_error(req_id, -32601, f"Method not found: {method}")

    @staticmethod
    def _rpc_error(req_id: Any, code: int, message: str) -> dict[str, Any]:
        return {"jsonrpc": "2.0", "id": req_id, "error": {"code": code, "message": message}}


def _read_message(stream: Any) -> tuple[Any, str]:
    line = stream.readline()
    if not line:
        return None, "eof"
    text = line.decode("utf-8", errors="replace").strip()
    if not text:
        return None, "blank"
    if text.lower().startswith("content-length:"):
        length = int(text.split(":", 1)[1].strip())
        while True:
            hdr = stream.readline()
            if not hdr or hdr in (b"\r\n", b"\n"):
                break
        if not 0 <= length <= MAX_FRAME_BYTES:
            # Skip the body, or its bytes would be read as the next requests.
            while length > 0 and (chunk := stream.read(min(length, 65536))):
                length -= len(chunk)
            raise ValueError("Content-Length out of range")
        body = stream.read(length)
        return json.loads(body.decode("utf-8")), "framed"
    return json.loads(text), "jsonl"


def _write_message(stream: Any, payload: dict[str, Any], mode: str) -> None:
    raw = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    if mode == "framed":
        header = f"Content-Length: {len(raw)}\r\n\r\n".encode("ascii")
        stream.write(header + raw)
    else:
        stream.write(raw + b"\n")
    stream.flush()


def serve_stdio(session: MalphasMcpSession, in_stream: Any, out_stream: Any) -> int:
    while True:
        try:
            msg, mode = _read_message(in_stream)
        except (ValueError, RecursionError) as exc:
            _write_message(out_stream, session._rpc_error(None, -32700, f"Parse error: {exc}"), "jsonl")
            continue
        if mode == "eof":
            return 0
        if mode == "blank":
            continue
        try:
            reply = session.handle_message(msg)
        except Exception as exc:  # one failing request must not end the session
            reply = session._rpc_error(msg.get("id"), -32603, f"Internal error: {type(exc).__name__}")
        if reply is not None:
            _write_message(out_stream, reply, mode)


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Native stdio MCP server for Malphas Workbench IPC.")
    ap.add_argument("--ipc", default=None, help="Explicit path to Malphas AI Unix IPC socket")
    ap.add_argument("--session-id", default=None, help="Optional explicit MCP client session ID")
    ap.add_argument("--timeout", type=float, default=6.0, help="IPC timeout in seconds")
    args = ap.parse_args(argv)
    session = MalphasMcpSession(_discover_ipc(args.ipc), session_id=args.session_id, timeout_s=args.timeout)
    return serve_stdio(session, sys.stdin.buffer, sys.stdout.buffer)


if __name__ == "__main__":
    raise SystemExit(main())
