#!/usr/bin/env python3
"""
malphas_mcp.py — Native zero-dependency stdio MCP (Model Context Protocol) server for Malphas.

Bridges MCP JSON-RPC 2.0 clients directly to the running Malphas Workbench IPC socket
(`$MALPHAS_AI_IPC`) with per-client session IDs, reduced-res PNG viewport capture,
bilingual scene commands, Play ticks with held keys, Play state, Console pages, RAM checkpoints,
and locked-by-default diff-gated workspace writes.
"""

from __future__ import annotations

import argparse
import base64
import contextlib
import fnmatch
import json
import os
import re
import stat
import sys
import tempfile
import uuid
from pathlib import Path
from typing import Any, Iterator

if os.name == "posix":
    import fcntl

SCRIPTS_DIR = Path(__file__).resolve().parent
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

from malphas_ctl import _capture_path, _discover_ipc, _ipc_request, _parse_ppm_p6, _write_png_rgb, advance_play  # noqa: E402

MCP_PROTOCOL_VERSION = "2024-11-05"
SERVER_INFO = {"name": "malphas-mcp", "version": "0.10.0"}
MAX_FRAME_BYTES = 1 << 20

# Top-level arguments read by the Workbench command parser and the PAL read tools.
SCENE_ARG_KEYS = frozenset(
    """accent_hex action after axis blend bone check clip comp_id component confirm dist enabled entity_id field field_idx hex id
    keep_world keys kind label light limit max_w mode name offset ortho_zoom parent_id path paused pitch prefab role roll scale
    scope section slot target target_x target_y target_z ticks time value visible weight x y yaw z""".split()
)
# Writes and their approval stay with the editor's user.
BLOCKED_SCENE_TOOLS = ("write_file", "approve_write", "reject_write", "file_rollback", "capture_viewport")
# On success each of these adds exactly one entry to the editor's undo history.
HISTORY_TOOLS = frozenset(
    """add_animation add_camera add_collider add_component add_coverage add_cue add_environment add_light add_material align
    bind_role checkpoint_restore delete_entity distribute duplicate_entity group remove_component reparent set_color set_coverage
    set_field set_light set_rotation set_scene_choice set_transform spawn_child spawn_entity spawn_primitive toggle_data
    toggle_velocity unbind_role ungroup""".split()
)
# These never add one. Any other tool may or may not, so it ends the known history.
VIEW_TOOLS = frozenset(
    """checkpoint_list file_history focus_selected inspect_entity inspect_scene list_files play_state play_step play_stop play_toggle
    read_file read_log save_scene set_camera set_inspector_section set_material_preview set_scene_icons set_selection
    set_sirius_gi set_theme set_view_mode spatial_view play_record play_replay""".split()
)
# The editor may still run a request that ended with one of these.
UNCERTAIN_ERRORS = ("ipc_error", "editor_tool_timeout", "cancelled", "empty_ipc_reply", "invalid_json_reply")
MAX_OWNERS = 64
MAX_CAPTURE_HEIGHT = 16384
# Matched against every path segment, ignoring case.
SECRET_NAMES = (
    ".git", ".env*", ".ssh", ".aws", ".gnupg", ".netrc", "id_rsa", "id_ecdsa", "id_ed25519", "*.pem", "*.key", "*.p12",
    "*.pfx",
)
READ_ONLY_NAMES = (".github", ".claude", ".mcp.json")
_JSON_TYPES = {"boolean": bool, "integer": int, "string": str, "object": dict, "array": list}


def _tape_schema(**extra: dict[str, Any]) -> dict[str, Any]:
    properties = {"name": {"type": "string"}, "paused": {"type": "boolean", "default": False}, **extra}
    return {"type": "object", "properties": properties, "required": ["name"], "additionalProperties": False}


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
        "name": "malphas_inspect_entity",
        "description": "Read the roles and the components of one entity, or only `component`: names, ids and field values. During Play a "
        "Joint also reports its `travel`, the angle of a hinge in radians or the displacement of a slider in meters.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "entity_id": {"type": "integer", "minimum": 1},
                "component": {"type": "string"},
            },
            "required": ["entity_id"],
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
        "description": "Execute a bilingual Workbench scene tool payload (e.g. spawn_entity, set_transform, set_color, set_light, undo, "
        "redo). add_component and remove_component take a `component` such as Joint, AcousticMaterial or one of the project, and "
        "set_field takes `component`, `field` and `value`. bind_role and unbind_role take a `role`.",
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
        "name": "malphas_play_step",
        "description": "Advance Play by 1 to 600 ticks of 1/60 s with keys held, and return the final play state. Keys: letters, "
        "digits, SPACE, ENTER, TAB, LEFT, RIGHT, UP, DOWN, SHIFT, CTRL, ALT. A key named in consecutive calls stays held. "
        'Start Play with malphas_scene_command play_toggle, with {"paused": true} to begin at tick 0. A recording keeps the '
        "steps and their keys. A replay advances by steps without keys.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "ticks": {"type": "integer", "minimum": 1, "maximum": 600, "default": 1},
                "keys": {"type": "array", "items": {"type": "string"}, "default": []},
            },
            "additionalProperties": False,
        },
    },
    {
        "name": "malphas_play_record",
        "description": "Start Play in the open scene and record its input. play_stop writes `name`.mlrp in the project folder, in "
        "place of an older one. With `paused`, it waits at tick 0 for malphas_play_step or play_toggle.",
        "inputSchema": _tape_schema(),
    },
    {
        "name": "malphas_play_replay",
        "description": "Start Play in the open scene with the input of `name`.mlrp, at normal speed. Poll malphas_play_state until "
        "tape.mode is replayed or diverged. `check` compares the state hashes, which only hold for the build that recorded them.",
        "inputSchema": _tape_schema(check={"type": "boolean", "default": True}),
    },
    {
        "name": "malphas_play_state",
        "description": "Read the Play session: tick, systems generation and status, its recording or replay (`tape`), a hash of the "
        "world state, error count, and the position and velocity of the entity bound to `role`, or of every bound role.",
        "inputSchema": {
            "type": "object",
            "properties": {"role": {"type": "string"}},
            "additionalProperties": False,
        },
    },
    {
        "name": "malphas_read_log",
        "description": "Read Console lines: build errors, warnings and status messages. Returns the newest 16 by default, or up to "
        "`limit` lines from line `offset`. Pass next_offset as offset to continue.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "offset": {"type": "integer", "minimum": 0},
                "limit": {"type": "integer", "minimum": 1, "maximum": 64},
            },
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
        if not isinstance(value, _JSON_TYPES[kind]) or isinstance(value, bool) != (kind == "boolean"):
            return f"argument {key} must be of type {kind}"
        if kind == "array" and not all(isinstance(item, str) for item in value):
            return f"argument {key} must list strings"
        if value not in properties[key].get("enum", (value,)):
            return f"argument {key} is not an allowed value"
        if kind == "integer" and not properties[key].get("minimum", value) <= value <= properties[key].get("maximum", value):
            return f"argument {key} is out of range"
    if name == "malphas_scene_command":
        for key, value in arguments.get("args", {}).items():
            if key not in SCENE_ARG_KEYS or isinstance(value, dict) or (isinstance(value, list) and key != "keys"):
                return f"unsupported scene argument: {key}"
        # `action` is the animation verb, a number; a string is an IPC control request.
        if isinstance(arguments.get("args", {}).get("action"), str):
            return "scene argument action must be a number"
    return None


def _path_allowed(path: str, writing: bool = False) -> bool:
    """Lexical check. The PAL also resolves the path inside the workspace and refuses links."""
    if not path or path[0] in "/\\" or len(os.fsencode(path)) > 255 or any(ord(c) < 32 for c in path):
        return False
    denied = SECRET_NAMES + (READ_ONLY_NAMES if writing else ())
    return not any(
        seg == ".." or any(fnmatch.fnmatchcase(seg.lower(), name) for name in denied) for seg in re.split(r"[/\\]", path)
    )


def _session_id(value: str) -> str:
    if not re.fullmatch(r"[A-Za-z0-9._-]{1,64}", value):
        raise argparse.ArgumentTypeError("use 1 to 64 letters, digits, dots, dashes or underscores")
    return value


@contextlib.contextmanager
def _journal(ipc_path: str) -> Iterator[dict[str, Any]]:
    """Edit order shared by the MCP servers of one editor, since the editor does not tell its agents apart.

    The lock is held across the IPC call so that the journal and the editor see the same order.
    """
    sock = os.lstat(ipc_path)
    editor = [sock.st_ino, sock.st_ctime_ns]
    fd = os.open(f"{ipc_path}.sessions", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    with open(fd, "r+", encoding="utf-8") as file:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
            raise PermissionError("session journal belongs to another user")
        fcntl.flock(fd, fcntl.LOCK_EX)
        try:
            state = json.load(file)
        except ValueError:
            state = {}
        if state.get("editor") != editor:
            state = {"editor": editor, "serial": 0, "last_edit": {}, "owners": [], "cursor": 0, "pending_id": 0}
        yield state
        file.seek(0)
        json.dump(state, file)
        file.truncate()


class MalphasMcpSession:
    def __init__(self, ipc_path: str, session_id: str | None = None, timeout_s: float = 6.0) -> None:
        self.ipc_path = ipc_path
        self.session_id = session_id or f"mcp-{uuid.uuid4().hex[:12]}"
        self.timeout_s = timeout_s
        self.initialized = False
        self.checkpoints: dict[tuple[Any, ...], int] = {}
        self.pending: tuple[list[int], int] | None = None

    def _call_ipc(self, payload: dict[str, Any]) -> dict[str, Any]:
        tagged = dict(payload)
        tagged.setdefault("session_id", self.session_id)
        try:
            return _ipc_request(self.ipc_path, tagged, timeout_s=self.timeout_s)
        except SystemExit as exc:
            return {"ok": False, "error": "ipc_unavailable", "detail": str(exc)}
        except OSError as exc:
            return {"ok": False, "error": "ipc_error", "detail": str(exc)}

    def _scene_request(self, payload: dict[str, Any]) -> dict[str, Any]:
        """Run a scene tool, refusing to revert what another MCP session did."""
        tool = payload["tool"]
        if tool in VIEW_TOOLS or not os.path.exists(self.ipc_path):
            return self._call_ipc(payload)
        with _journal(self.ipc_path) as log:
            owners, cursor = log["owners"], log["cursor"]
            others = [serial for sid, serial in log["last_edit"].items() if sid != self.session_id]
            if others and tool in ("undo", "redo"):
                step = cursor - 1 if tool == "undo" else cursor
                if not 0 <= step < len(owners) or owners[step] != self.session_id:
                    return {"ok": False, "tool": tool, "error": "edit_of_another_session"}
            if tool == "checkpoint_restore":
                saved = self.checkpoints.get((*log["editor"], payload.get("id")), 0)
                if any(serial > saved for serial in others):
                    return {"ok": False, "tool": tool, "error": "edit_of_another_session"}
            res = self._call_ipc(payload)
            uncertain = res.get("error") in UNCERTAIN_ERRORS
            if tool == "checkpoint_save":
                if res.get("ok"):
                    self.checkpoints[(*log["editor"], res.get("checkpoint_id"))] = log["serial"]
                return res
            if not res.get("ok") and not uncertain:
                return res
            log["serial"] += 1
            log["last_edit"][self.session_id] = log["serial"]
            if uncertain or tool not in HISTORY_TOOLS | {"undo", "redo"}:
                log["owners"], log["cursor"] = [], 0
            elif tool in HISTORY_TOOLS:
                log["owners"] = [*owners[:cursor], self.session_id][-MAX_OWNERS:]
                log["cursor"] = len(log["owners"])
            else:
                log["cursor"] = max(0, cursor - 1) if tool == "undo" else min(len(owners), cursor + 1)
            return res

    def _workspace_write(self, path: str, content: str) -> dict[str, Any]:
        payload = {"tool": "write_file", "path": path, "content": content}
        if not os.path.exists(self.ipc_path):
            return self._call_ipc(payload)
        with _journal(self.ipc_path) as log:
            res = self._call_ipc(payload)
            if res.get("pending_id"):
                log["pending_id"] = res["pending_id"]
                self.pending = (log["editor"], res["pending_id"])
            return res

    def _pending_status(self) -> dict[str, Any]:
        """The editor stages one write at a time, so a later proposal replaces this session's."""
        if self.pending is None or not os.path.exists(self.ipc_path):
            return {}
        with _journal(self.ipc_path) as log:
            current = self.pending == (log["editor"], log["pending_id"])
        return {"mcp_pending_id": self.pending[1], "mcp_pending_replaced": not current}

    def _capture(self, scope: str, max_w: int) -> dict[str, Any]:
        res = self._call_ipc({"tool": "capture_viewport", "scope": scope, "max_w": max_w})
        if not res.get("ok"):
            return self._text_result(res, is_error=True)
        if not res.get("path"):
            return self._text_result({"ok": False, "error": "capture_without_frame"}, is_error=True)
        ppm_path = None
        try:
            ppm_path = _capture_path(res["path"])
            if ppm_path.stat().st_size > 3 * max_w * MAX_CAPTURE_HEIGHT + 32:
                raise ValueError("capture file is too large")
            w, h, rgb = _parse_ppm_p6(ppm_path)
            if w > max_w or h > MAX_CAPTURE_HEIGHT or (w, h) != (res.get("w"), res.get("h")):
                raise ValueError(f"unexpected capture size {w}x{h}")
            with tempfile.NamedTemporaryFile(suffix=".png") as tf:
                _write_png_rgb(Path(tf.name), w, h, rgb)
                b64 = base64.b64encode(tf.read()).decode("ascii")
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

    def call_tool(self, name: str, arguments: dict[str, Any]) -> dict[str, Any]:
        try:
            return self._dispatch(name, arguments)
        except OSError as exc:
            return self._text_result({"ok": False, "error": "session_journal_unavailable", "detail": str(exc)})

    def _dispatch(self, name: str, arguments: dict[str, Any]) -> dict[str, Any]:
        if name == "malphas_status":
            res = self._call_ipc({"action": "status"})
            res["mcp_session_id"] = self.session_id
            res.update(self._pending_status())
            return self._text_result(res)
        if name == "malphas_inspect_scene":
            req: dict[str, Any] = {"tool": "inspect_scene"}
            if "after" in arguments:
                req["after"] = int(arguments["after"])
            if "limit" in arguments:
                req["limit"] = int(arguments["limit"])
            return self._text_result(self._call_ipc(req))
        if name == "malphas_inspect_entity":
            return self._text_result(self._call_ipc({"tool": "inspect_entity", **arguments}))
        if name == "malphas_spatial_view":
            return self._text_result(self._call_ipc({"tool": "spatial_view"}))
        if name == "malphas_capture_viewport":
            return self._capture(arguments.get("scope", "viewport"), arguments.get("max_w", 640))
        if name == "malphas_scene_command":
            tool = str(arguments.get("tool", "")).strip()
            args = arguments.get("args", {})
            if "tool" in args:  # It would replace the name checked below.
                return self._text_result({"ok": False, "error": "unsupported_scene_argument", "argument": "tool"})
            # The PAL unescapes the name, so only plain names compare the same on both sides.
            if tool in BLOCKED_SCENE_TOOLS or not re.fullmatch(r"[a-z0-9_]{1,47}", tool):
                return self._text_result(
                    {"ok": False, "error": "disallowed_scene_tool", "tool": tool}, is_error=True
                )
            # The path of open_project names a project, not a workspace file.
            if "path" in args and tool != "open_project" and not _path_allowed(str(args["path"])):
                return self._text_result({"ok": False, "error": "path_not_allowed"})
            # `tool` goes first so that no argument can push it out of the PAL request buffer.
            return self._text_result(self._scene_request({"tool": tool, **args}))
        if name == "malphas_play_step":
            return self._text_result(advance_play(self._call_ipc, arguments.get("ticks", 1), arguments.get("keys", ())))
        if name in ("malphas_play_record", "malphas_play_replay", "malphas_play_state", "malphas_read_log"):
            return self._text_result(self._call_ipc({"tool": name.removeprefix("malphas_"), **arguments}))
        if name == "malphas_checkpoint_save":
            label = str(arguments.get("label", "mcp"))
            return self._text_result(self._scene_request({"tool": "checkpoint_save", "label": label}))
        if name == "malphas_checkpoint_restore":
            cid = int(arguments["id"])
            return self._text_result(self._scene_request({"tool": "checkpoint_restore", "id": cid}))
        if name in ("malphas_workspace_read", "malphas_workspace_write"):
            path, writing = arguments["path"], name == "malphas_workspace_write"
            if not _path_allowed(path, writing):
                return self._text_result({"ok": False, "error": "path_not_allowed"})
            if writing:
                return self._text_result(self._workspace_write(path, arguments["content"]))
            return self._text_result(self._call_ipc({"tool": "read_file", "path": path}))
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
    ap.add_argument("--session-id", type=_session_id, default=None, help="Optional explicit MCP client session ID")
    ap.add_argument("--timeout", type=float, default=6.0, help="IPC timeout in seconds")
    args = ap.parse_args(argv)
    session = MalphasMcpSession(_discover_ipc(args.ipc), session_id=args.session_id, timeout_s=args.timeout)
    return serve_stdio(session, sys.stdin.buffer, sys.stdout.buffer)


if __name__ == "__main__":
    raise SystemExit(main())
