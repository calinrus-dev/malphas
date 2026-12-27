#!/usr/bin/env python3
"""
malphas_ctl.py — Bilingual Human + Agent CLI for Malphas.

Zero third-party dependencies (Python 3.11+ stdlib only):
  - Live IPC control over $MALPHAS_AI_IPC (scene, ECS, spatial vision, RAM checkpoints, file rollback)
  - On-demand viewport screenshot (PPM -> lossless PNG via stdlib zlib/struct)
  - Non-destructive Git checkpoints under refs/malphas/checkpoints/* via temp GIT_INDEX_FILE
  - Isolated tmux agent arena on dedicated socket `-L malphas-arena` (never touches default tmux)
"""

from __future__ import annotations

import argparse
import binascii
import json
import os
import re
import shutil
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from collections.abc import Callable, Iterable
from pathlib import Path
from typing import Any


ARENA_SOCKET = "malphas-arena"
STALL_S = 5.0


def _discover_ipc(explicit: str | None) -> str:
    if explicit:
        return explicit
    env = os.environ.get("MALPHAS_AI_IPC")
    if env:
        return env
    candidates: list[str] = []
    xdg = os.environ.get("XDG_RUNTIME_DIR")
    if xdg:
        candidates.append(os.path.join(xdg, "malphas-ai.sock"))
    candidates.append(f"/tmp/malphas-ai-{os.getuid()}.sock")
    for c in candidates:
        if os.path.exists(c):
            return c
    return candidates[0]


def _ipc_request(sock_path: str, payload: dict[str, Any], timeout_s: float = 5.0) -> dict[str, Any]:
    try:
        info = os.lstat(sock_path)
    except OSError:
        raise SystemExit(
            f"error: Malphas IPC socket not found at {sock_path}\n"
            f"hint: launch the editor (`pixi run run-editor`) or pass --ipc / set MALPHAS_AI_IPC."
        ) from None
    if not stat.S_ISSOCK(info.st_mode) or info.st_uid != os.getuid():
        raise SystemExit(f"error: {sock_path} is not a socket owned by this user")
    raw = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(timeout_s)
        s.connect(sock_path)
        if hasattr(socket, "SO_PEERCRED"):
            peer = s.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, struct.calcsize("3i"))
            if struct.unpack("3i", peer)[1] != os.getuid():
                raise SystemExit(f"error: {sock_path} is served by another user")
        s.sendall(raw)
        chunks: list[bytes] = []
        while True:
            data = s.recv(4096)
            if not data:
                break
            chunks.append(data)
            if b"\n" in data:
                break
    text = b"".join(chunks).decode("utf-8", errors="replace").strip()
    if not text:
        return {"ok": False, "error": "empty_ipc_reply"}
    try:
        reply = json.loads(text)
    except (ValueError, RecursionError):
        reply = None
    return reply if isinstance(reply, dict) else {"ok": False, "error": "invalid_json_reply", "raw": text}


def advance_play(ask: Callable[[dict[str, Any]], dict[str, Any]], ticks: int, keys: Iterable[str] = ()) -> dict[str, Any]:
    """Hold `keys` for `ticks` Play ticks. Return the final play state, or the error reply.

    The editor replies at once and runs one tick per frame, so this polls and fails after STALL_S without progress.
    """
    reply = ask({"tool": "play_step", "ticks": ticks, "keys": [key.upper() for key in keys]})
    left, deadline = ticks, time.monotonic() + STALL_S
    while reply.get("ok"):
        reply = ask({"tool": "play_state"})
        pending = reply.get("pending_ticks", 0)
        if not pending:
            break
        if pending < left:
            left, deadline = pending, time.monotonic() + STALL_S
        elif time.monotonic() > deadline:
            return {"ok": False, "tool": "play_step", "error": "play_stalled", "pending_ticks": pending}
        time.sleep(0.01)
    return reply


def _capture_path(reported: object) -> Path:
    """The editor names the capture file: accept only that name, ours, where only we can write."""
    path = Path(str(reported))
    if path.is_absolute() and re.fullmatch(r"malphas-vp-[0-9]+\.ppm", path.name):
        parent, info = os.stat(path.parent), os.lstat(path)
        uid = os.getuid()
        if parent.st_uid == uid and not parent.st_mode & 0o022 and stat.S_ISREG(info.st_mode) and info.st_uid == uid:
            return path
    raise ValueError(f"refusing capture path {str(path)!r}")


def _parse_ppm_p6(path: Path) -> tuple[int, int, bytes]:
    data = path.read_bytes()
    idx = 0
    n = len(data)
    tokens: list[bytes] = []
    while len(tokens) < 4 and idx < n:
        while idx < n and data[idx] in b" \t\r\n":
            idx += 1
        if idx < n and data[idx] == ord("#"):
            while idx < n and data[idx] != ord("\n"):
                idx += 1
            continue
        start = idx
        while idx < n and data[idx] not in b" \t\r\n#":
            idx += 1
        tokens.append(data[start:idx])
    if len(tokens) < 4 or tokens[0] != b"P6":
        raise ValueError("Unsupported PPM header (expected P6)")
    w = int(tokens[1])
    h = int(tokens[2])
    maxv = int(tokens[3])
    if w <= 0 or h <= 0 or maxv != 255:
        raise ValueError(f"Unsupported PPM dimensions/maxval: {w}x{h} max={maxv}")
    # Exactly one whitespace byte separates maxval from raw RGB pixels
    if idx < n and data[idx] in b" \t\r\n":
        idx += 1
    expected = w * h * 3
    pixels = data[idx : idx + expected]
    if len(pixels) != expected:
        raise ValueError(f"Truncated PPM pixel payload ({len(pixels)} != {expected})")
    return w, h, pixels


def _write_png_rgb(out_path: Path, w: int, h: int, rgb: bytes) -> None:
    def _chunk(tag: bytes, body: bytes) -> bytes:
        crc = binascii.crc32(tag + body) & 0xFFFFFFFF
        return struct.pack(">I", len(body)) + tag + body + struct.pack(">I", crc)

    stride = w * 3
    rows = bytearray()
    for y in range(h):
        rows.append(0)  # filter type 0 (None)
        rows.extend(rgb[y * stride : (y + 1) * stride])
    ihdr = struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)  # 8-bit RGB
    idat = zlib.compress(bytes(rows), level=6)
    png = b"\x89PNG\r\n\x1a\n" + _chunk(b"IHDR", ihdr) + _chunk(b"IDAT", idat) + _chunk(b"IEND", b"")
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(png)


def _emit(obj: dict[str, Any], as_json: bool) -> int:
    if as_json:
        print(json.dumps(obj, indent=2))
    else:
        print(json.dumps(obj, separators=(",", ":")))
    return 0 if obj.get("ok", True) else 1


def _print_spatial_pretty(res: dict[str, Any]) -> int:
    if not res.get("ok"):
        print(json.dumps(res))
        return 1
    grid = res.get("grid", [])
    vp = res.get("vp", [0, 0])
    print(f"Spatial View ({vp[0]}x{vp[1]} px) | 24x12 Z-Buffered Composition Grid:")
    print("+" + "-" * 24 + "+")
    for row in grid:
        print(f"|{row}|")
    print("+" + "-" * 24 + "+")
    objs = res.get("objects", [])
    if objs:
        print("Sym  ID   Name         Vis  Depth   Cov    ScreenRect[x0,y0,x1,y1]")
        for o in objs:
            r = o.get("rect", [0, 0, 0, 0])
            vis = "YES" if o.get("in_frustum") else "out"
            print(
                f" {o.get('sym', '?')}   {o.get('id', 0):<4} {str(o.get('name', '')):<12} {vis:<4} "
                f"{o.get('depth', 0):<7.3f} {o.get('cov', 0):<6.3f} "
                f"[{r[0]:.2f},{r[1]:.2f},{r[2]:.2f},{r[3]:.2f}]"
            )
    if res.get("truncated"):
        print("More entities are not listed.")
    return 0


def _git_run(repo: Path, args: list[str], env: dict[str, str] | None = None, check: bool = True) -> subprocess.CompletedProcess[str]:
    merged = os.environ.copy()
    if env:
        merged.update(env)
    return subprocess.run(
        ["git", "-C", str(repo), *args],
        env=merged,
        text=True,
        capture_output=True,
        check=check,
    )


def _cmd_git_checkpoint(repo: Path, label: str, as_json: bool) -> int:
    # Verify inside a git repository
    top = _git_run(repo, ["rev-parse", "--show-toplevel"], check=False)
    if top.returncode != 0:
        return _emit({"ok": False, "error": "not_a_git_repo", "detail": top.stderr.strip()}, as_json)
    root = Path(top.stdout.strip())
    git_dir = Path(_git_run(root, ["rev-parse", "--git-dir"]).stdout.strip())
    if not git_dir.is_absolute():
        git_dir = root / git_dir

    safe_lbl = re.sub(r"[^A-Za-z0-9._-]+", "-", label.strip() or "snap").strip("-") or "snap"
    ts = time.strftime("%Y%m%d-%H%M%S", time.gmtime())
    ref = f"refs/malphas/checkpoints/{safe_lbl}-{ts}"

    head_p = _git_run(root, ["rev-parse", "--verify", "HEAD"], check=False)
    head_sha = head_p.stdout.strip() if head_p.returncode == 0 else ""

    # Use an isolated temporary GIT_INDEX_FILE so the user's real index, working tree, and stash are NEVER touched
    with tempfile.TemporaryDirectory(prefix="malphas-git-idx-") as td:
        tmp_idx = os.path.join(td, "index")
        real_idx = git_dir / "index"
        if real_idx.exists():
            shutil.copy2(real_idx, tmp_idx)
        idx_env = {"GIT_INDEX_FILE": tmp_idx}
        _git_run(root, ["add", "-A"], env=idx_env)
        tree_sha = _git_run(root, ["write-tree"], env=idx_env).stdout.strip()

    commit_args = ["commit-tree", tree_sha, "-m", f"malphas checkpoint: {safe_lbl} ({ts}Z)"]
    if head_sha:
        commit_args[2:2] = ["-p", head_sha]
    commit_sha = _git_run(root, commit_args).stdout.strip()
    _git_run(root, ["update-ref", ref, commit_sha])
    return _emit({"ok": True, "ref": ref, "commit": commit_sha, "tree": tree_sha, "parent": head_sha}, as_json)


def _cmd_git_checkpoints(repo: Path, as_json: bool) -> int:
    p = _git_run(
        repo,
        [
            "for-each-ref",
            "--sort=-creatordate",
            "--format=%(refname)\t%(objectname:short)\t%(creatordate:iso8601)\t%(subject)",
            "refs/malphas/checkpoints",
        ],
        check=False,
    )
    if p.returncode != 0:
        return _emit({"ok": False, "error": p.stderr.strip()}, as_json)
    items = []
    for line in p.stdout.splitlines():
        parts = line.split("\t", 3)
        if len(parts) == 4:
            items.append({"ref": parts[0], "commit": parts[1], "date": parts[2], "subject": parts[3]})
    if as_json:
        return _emit({"ok": True, "checkpoints": items}, True)
    if not items:
        print("No Malphas Git checkpoints found under refs/malphas/checkpoints/*")
        return 0
    for it in items:
        print(f"{it['commit']}  {it['date']}  {it['ref']}  ({it['subject']})")
    return 0


def _cmd_git_restore(repo: Path, ref: str, rel_path: str, as_json: bool) -> int:
    norm = Path(rel_path)
    if norm.is_absolute() or ".." in norm.parts or ".git" in [p.lower() for p in norm.parts]:
        return _emit({"ok": False, "error": "invalid_relative_path"}, as_json)
    top = Path(_git_run(repo, ["rev-parse", "--show-toplevel"]).stdout.strip())
    proc = subprocess.run(
        ["git", "-C", str(top), "show", f"{ref}:{norm.as_posix()}"],
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        return _emit({"ok": False, "error": proc.stderr.decode("utf-8", errors="replace").strip()}, as_json)
    dst = top / norm
    dst.parent.mkdir(parents=True, exist_ok=True)
    tmp = dst.with_name(dst.name + ".malphas.tmp")
    tmp.write_bytes(proc.stdout)
    os.replace(tmp, dst)
    return _emit({"ok": True, "restored": norm.as_posix(), "ref": ref, "bytes": len(proc.stdout)}, as_json)


def _require_tmux() -> str:
    path = shutil.which("tmux")
    if not path:
        raise SystemExit(
            "error: `tmux` is not installed in PATH.\n"
            "install: `sudo pacman -S tmux` (Arch) or `sudo apt install tmux` (Debian/Ubuntu), "
            "then re-run `pixi run ctl arena start`."
        )
    return path


def _cmd_arena(args: argparse.Namespace, ipc_path: str, repo: Path) -> int:
    tmux = _require_tmux()
    sess = args.session
    act = args.arena_cmd
    if act == "start":
        chk = subprocess.run([tmux, "-L", ARENA_SOCKET, "has-session", "-t", sess], capture_output=True)
        if chk.returncode != 0:
            subprocess.run(
                [
                    tmux, "-L", ARENA_SOCKET, "new-session", "-d", "-s", sess, "-n", "hub",
                    "-c", str(repo), "-e", f"MALPHAS_AI_IPC={ipc_path}",
                ],
                check=True,
            )
            subprocess.run(
                [tmux, "-L", ARENA_SOCKET, "set-option", "-t", sess, "status-right", f"Malphas Arena | {ipc_path}"],
                check=False,
            )
        return _emit({"ok": True, "socket": ARENA_SOCKET, "session": sess, "ipc": ipc_path}, args.json)
    if act == "spawn":
        agent = args.agent
        wname = args.name or agent
        cmd_map = {
            "shell": [],
            "codex": ["codex"],
            "claude": ["claude"],
            "antigravity": ["agy"],
        }
        argv = cmd_map[agent]
        if args.cmd:
            argv = ["bash", "-lc", args.cmd]
        chk = subprocess.run([tmux, "-L", ARENA_SOCKET, "has-session", "-t", sess], capture_output=True)
        if chk.returncode != 0:
            subprocess.run(
                [
                    tmux, "-L", ARENA_SOCKET, "new-session", "-d", "-s", sess, "-n", wname,
                    "-c", str(repo), "-e", f"MALPHAS_AI_IPC={ipc_path}", *argv,
                ],
                check=True,
            )
        else:
            subprocess.run(
                [
                    tmux, "-L", ARENA_SOCKET, "new-window", "-t", sess, "-n", wname,
                    "-c", str(repo), "-e", f"MALPHAS_AI_IPC={ipc_path}", *argv,
                ],
                check=True,
            )
        return _emit({"ok": True, "socket": ARENA_SOCKET, "session": sess, "window": wname, "ipc": ipc_path}, args.json)
    if act == "status":
        p = subprocess.run(
            [tmux, "-L", ARENA_SOCKET, "list-windows", "-a", "-F", "#{session_name}:#{window_index} #{window_name} (#{pane_current_command})"],
            text=True, capture_output=True,
        )
        if p.returncode != 0:
            return _emit({"ok": False, "socket": ARENA_SOCKET, "running": False}, args.json)
        wins = [ln for ln in p.stdout.splitlines() if ln.strip()]
        if args.json:
            return _emit({"ok": True, "socket": ARENA_SOCKET, "windows": wins}, True)
        for w in wins:
            print(w)
        return 0
    if act == "attach":
        os.execvp(tmux, [tmux, "-L", ARENA_SOCKET, "attach-session", "-t", sess])
    if act == "kill":
        p = subprocess.run([tmux, "-L", ARENA_SOCKET, "kill-server"], capture_output=True, text=True)
        return _emit({"ok": p.returncode == 0, "socket": ARENA_SOCKET, "stopped": True}, args.json)
    return 1


def _print_help_agent() -> int:
    print(
        """Malphas — Bilingual Human + Agent CLI (`pixi run ctl`)

Every mutating command passes through the exact same 64B `EditorCommand` bus as UI clicks:
  - Automatic un-evictable Slot 0 RAM checkpoint (`auto:pre-agent`) before first agent mutation
  - `writes_locked` kill-switch blocks agent mutations while keeping `inspect`, `spatial`, `screenshot` active
  - Sandboxed workspace file writes auto-snapshot previous bytes in RAM (`file rollback`)

Core Commands:
  pixi run ctl status                         # IPC / worker / lock telemetry
  pixi run ctl inspect                        # First scene page, selection, camera and theme
  pixi run ctl inspect --after 24 --limit 12  # Pass next_after as --after until it is null
  pixi run ctl spatial                        # 24x12 CPU z-buffered ASCII map + normalized screen rects
  pixi run ctl screenshot --out /tmp/vp.png   # On-demand GPU viewport capture (<=640px PNG, 0ms idle cost)
  pixi run ctl spawn amber --x 1.5 --y 1.0    # Spawn entity via bilingual command bus
  pixi run ctl transform --id 2 --x -1.0      # Move / scale / rotate entity (NaN/Inf rejected)
  pixi run ctl checkpoint save before-lighting
  pixi run ctl checkpoint list
  pixi run ctl checkpoint restore 0           # Instant rollback to un-evictable Slot 0 (auto:pre-agent)
  pixi run ctl undo | redo
  pixi run ctl file history | file rollback
  pixi run ctl git-checkpoint pre-refactor    # Non-destructive Git snapshot (refs/malphas/checkpoints/*)
  pixi run ctl arena start|spawn|status|kill  # Isolated tmux server (`-L malphas-arena`)"""
    )
    return 0


def _scene_cursor(value: str) -> int:
    if not re.fullmatch(r"0|[1-9][0-9]{0,9}", value) or int(value) > 0xFFFFFFFF:
        raise argparse.ArgumentTypeError("expected an unsigned 32-bit entity index")
    return int(value)


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(prog="malphas_ctl.py", description="Bilingual Human + Agent CLI for Malphas")
    p.add_argument("--ipc", default=None, help="Unix socket path (default: $MALPHAS_AI_IPC or XDG runtime socket)")
    p.add_argument("--repo", default=".", help="Repository path for git/arena commands")
    p.add_argument("--json", action="store_true", help="Pretty-print raw JSON output")
    sub = p.add_subparsers(dest="cmd", required=True)

    sub.add_parser("status")
    inspect = sub.add_parser("inspect")
    inspect.add_argument("--after", type=_scene_cursor, help="Exclusive entity index from next_after")
    inspect.add_argument("--limit", type=int, choices=range(1, 25), metavar="N", help="Page size from 1 to 24")
    sub.add_parser("spatial")
    sub.add_parser("undo")
    sub.add_parser("redo")
    sub.add_parser("help-agent")

    pr = sub.add_parser("prompt")
    pr.add_argument("text")
    pr.add_argument("--steer", action="store_true")

    sc = sub.add_parser("screenshot")
    sc.add_argument("--scope", choices=["viewport", "window"], default="viewport")
    sc.add_argument("--max-w", type=int, default=640)
    sc.add_argument("--out", default=None, help="Output PNG path (default: /tmp/malphas-vp.png)")
    sc.add_argument("--keep-ppm", action="store_true")

    raw = sub.add_parser("cmd")
    raw.add_argument("json_str", help="Raw tool JSON object")

    sp = sub.add_parser("spawn")
    sp.add_argument("prefab", nargs="?", default="amber", choices=["amber", "emerald", "monolith", "pedestal"])
    sp.add_argument("--x", type=float, default=None)
    sp.add_argument("--y", type=float, default=None)
    sp.add_argument("--z", type=float, default=None)
    sp.add_argument("--scale", type=float, default=None)

    tr = sub.add_parser("transform")
    tr.add_argument("--id", type=int, default=None)
    tr.add_argument("--x", type=float, default=None)
    tr.add_argument("--y", type=float, default=None)
    tr.add_argument("--z", type=float, default=None)
    tr.add_argument("--scale", type=float, default=None)
    tr.add_argument("--yaw", type=float, default=None)

    dl = sub.add_parser("delete")
    dl.add_argument("--id", type=int, default=None)

    sl = sub.add_parser("select")
    sl.add_argument("entity_id", type=int)

    vs = sub.add_parser("visibility")
    vs.add_argument("--id", type=int, default=None)
    vs.add_argument("--visible", type=int, choices=[0, 1], required=True)

    cm = sub.add_parser("camera")
    cm.add_argument("--yaw", type=float, default=None)
    cm.add_argument("--pitch", type=float, default=None)
    cm.add_argument("--dist", type=float, default=None)

    vw = sub.add_parser("view")
    vw.add_argument("mode", choices=["3d", "2d", "ui"])

    th = sub.add_parser("theme")
    th.add_argument("--light", type=int, choices=[0, 1], default=None)
    th.add_argument("--accent", default=None)

    cp = sub.add_parser("checkpoint")
    cp_sub = cp.add_subparsers(dest="cp_cmd", required=True)
    cp_s = cp_sub.add_parser("save")
    cp_s.add_argument("label", nargs="?", default="agent")
    cp_sub.add_parser("list")
    cp_r = cp_sub.add_parser("restore")
    cp_r.add_argument("id", type=int, help="Checkpoint ID (0 = un-evictable auto:pre-agent)")

    fl = sub.add_parser("file")
    fl_sub = fl.add_subparsers(dest="file_cmd", required=True)
    fl_rd = fl_sub.add_parser("read")
    fl_rd.add_argument("path")
    fl_wr = fl_sub.add_parser("write")
    fl_wr.add_argument("path")
    fl_wr.add_argument("--content", default=None)
    fl_wr.add_argument("--from-file", default=None)
    fl_ls = fl_sub.add_parser("list")
    fl_ls.add_argument("path", nargs="?", default=".")
    fl_hi = fl_sub.add_parser("history")
    fl_hi.add_argument("path", nargs="?", default=None)
    fl_rb = fl_sub.add_parser("rollback")
    fl_rb.add_argument("--id", type=int, default=None)
    fl_rb.add_argument("--path", default=None)

    sub.add_parser("git-status")
    gd = sub.add_parser("git-diff")
    gd.add_argument("path", nargs="?", default=None)
    gl = sub.add_parser("git-log")
    gl.add_argument("-n", type=int, default=10)
    gc = sub.add_parser("git-checkpoint")
    gc.add_argument("label", nargs="?", default="snap")
    sub.add_parser("git-checkpoints")
    gr = sub.add_parser("git-restore")
    gr.add_argument("ref")
    gr.add_argument("path")

    ar = sub.add_parser("arena")
    ar.add_argument("--session", default="malphas")
    ar_sub = ar.add_subparsers(dest="arena_cmd", required=True)
    ar_sub.add_parser("start")
    ar_sp = ar_sub.add_parser("spawn")
    ar_sp.add_argument("agent", choices=["shell", "codex", "claude", "antigravity"])
    ar_sp.add_argument("--name", default=None)
    ar_sp.add_argument("--cmd", default=None)
    ar_sub.add_parser("status")
    ar_sub.add_parser("attach")
    ar_sub.add_parser("kill")
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    repo = Path(args.repo).resolve()
    ipc = _discover_ipc(args.ipc)

    if args.cmd == "help-agent":
        return _print_help_agent()
    if args.cmd == "git-status":
        p = _git_run(repo, ["status", "--short", "--branch"], check=False)
        print(p.stdout, end="")
        return p.returncode
    if args.cmd == "git-diff":
        a = ["diff", "--", args.path] if args.path else ["diff"]
        p = _git_run(repo, a, check=False)
        print(p.stdout, end="")
        return p.returncode
    if args.cmd == "git-log":
        p = _git_run(repo, ["log", "--oneline", f"-n{args.n}"], check=False)
        print(p.stdout, end="")
        return p.returncode
    if args.cmd == "git-checkpoint":
        return _cmd_git_checkpoint(repo, args.label, args.json)
    if args.cmd == "git-checkpoints":
        return _cmd_git_checkpoints(repo, args.json)
    if args.cmd == "git-restore":
        return _cmd_git_restore(repo, args.ref, args.path, args.json)
    if args.cmd == "arena":
        return _cmd_arena(args, ipc, repo)

    # IPC Commands
    if args.cmd == "status":
        return _emit(_ipc_request(ipc, {"action": "status"}), args.json)
    if args.cmd == "prompt":
        return _emit(
            _ipc_request(ipc, {"action": "prompt", "text": args.text, "mode": "steer" if args.steer else "queue"}),
            args.json,
        )
    if args.cmd == "inspect":
        page = {"tool": "inspect_scene"}
        for key in ("after", "limit"):
            if getattr(args, key) is not None:
                page[key] = getattr(args, key)
        return _emit(_ipc_request(ipc, page), args.json)
    if args.cmd == "spatial":
        res = _ipc_request(ipc, {"tool": "spatial_view"})
        return _emit(res, True) if args.json else _print_spatial_pretty(res)
    if args.cmd == "screenshot":
        res = _ipc_request(
            ipc, {"tool": "capture_viewport", "scope": args.scope, "max_w": int(args.max_w)}, timeout_s=6.0
        )
        if not res.get("ok"):
            return _emit(res, args.json)
        ppm_path = _capture_path(res["path"])
        out_png = Path(args.out) if args.out else ppm_path.with_suffix(".png")
        w, h, rgb = _parse_ppm_p6(ppm_path)
        _write_png_rgb(out_png, w, h, rgb)
        if not args.keep_ppm:
            try:
                ppm_path.unlink()
            except OSError:
                pass
        return _emit({"ok": True, "path": str(out_png.resolve()), "w": w, "h": h, "format": "png"}, args.json)
    if args.cmd == "cmd":
        payload = json.loads(args.json_str)
        return _emit(_ipc_request(ipc, payload), args.json)
    if args.cmd == "spawn":
        q: dict[str, Any] = {"tool": "spawn_entity", "prefab": args.prefab}
        for k in ("x", "y", "z", "scale"):
            v = getattr(args, k)
            if v is not None:
                q[k] = v
        return _emit(_ipc_request(ipc, q), args.json)
    if args.cmd == "transform":
        q = {"tool": "set_transform"}
        if args.id is not None:
            q["entity_id"] = args.id
        for k in ("x", "y", "z", "scale", "yaw"):
            v = getattr(args, k)
            if v is not None:
                q[k] = v
        return _emit(_ipc_request(ipc, q), args.json)
    if args.cmd == "delete":
        q = {"tool": "delete_entity"}
        if args.id is not None:
            q["entity_id"] = args.id
        return _emit(_ipc_request(ipc, q), args.json)
    if args.cmd == "select":
        return _emit(_ipc_request(ipc, {"tool": "set_selection", "entity_id": args.entity_id}), args.json)
    if args.cmd == "visibility":
        q = {"tool": "set_visibility", "visible": args.visible}
        if args.id is not None:
            q["entity_id"] = args.id
        return _emit(_ipc_request(ipc, q), args.json)
    if args.cmd == "camera":
        q = {"tool": "set_camera"}
        for k in ("yaw", "pitch", "dist"):
            v = getattr(args, k)
            if v is not None:
                q[k] = v
        return _emit(_ipc_request(ipc, q), args.json)
    if args.cmd == "view":
        return _emit(_ipc_request(ipc, {"tool": "set_view_mode", "mode": args.mode}), args.json)
    if args.cmd == "theme":
        q = {"tool": "set_theme"}
        if args.light is not None:
            q["light"] = args.light
        if args.accent is not None:
            q["accent_hex"] = args.accent
        return _emit(_ipc_request(ipc, q), args.json)
    if args.cmd in ("undo", "redo"):
        return _emit(_ipc_request(ipc, {"tool": args.cmd}), args.json)
    if args.cmd == "checkpoint":
        if args.cp_cmd == "save":
            return _emit(_ipc_request(ipc, {"tool": "checkpoint_save", "label": args.label}), args.json)
        if args.cp_cmd == "list":
            return _emit(_ipc_request(ipc, {"tool": "checkpoint_list"}), args.json)
        if args.cp_cmd == "restore":
            return _emit(_ipc_request(ipc, {"tool": "checkpoint_restore", "id": args.id}), args.json)
    if args.cmd == "file":
        if args.file_cmd == "read":
            return _emit(_ipc_request(ipc, {"tool": "read_file", "path": args.path}), args.json)
        if args.file_cmd == "write":
            content = Path(args.from_file).read_text(encoding="utf-8") if args.from_file else (args.content or "")
            return _emit(_ipc_request(ipc, {"tool": "write_file", "path": args.path, "content": content}), args.json)
        if args.file_cmd == "list":
            return _emit(_ipc_request(ipc, {"tool": "list_files", "path": args.path}), args.json)
        if args.file_cmd == "history":
            q = {"tool": "file_history"}
            if args.path:
                q["path"] = args.path
            return _emit(_ipc_request(ipc, q), args.json)
        if args.file_cmd == "rollback":
            q = {"tool": "file_rollback"}
            if args.id is not None:
                q["snap_id"] = args.id
            if args.path:
                q["path"] = args.path
            return _emit(_ipc_request(ipc, q), args.json)
    return 1


if __name__ == "__main__":
    sys.exit(main())
