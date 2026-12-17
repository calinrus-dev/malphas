"""Serve Workbench update requests over a private Linux socket owned by the launcher."""

import json
import os
from pathlib import Path
import socket
import subprocess
import sys


UPDATE = Path(__file__).with_name("update.py")
CHECK, APPLY = b"\x01", b"\x02"


def failure(message: str) -> dict:
    print(message, file=sys.stderr, flush=True)
    return {"status": "error", "warnings": [message], "changes": []}


def invoke(folder: Path | None = None, apply: bool = False) -> dict:
    if folder is None and os.environ.get("MALPHAS_OFFLINE") == "1":
        return {"status": "offline", "warnings": [], "changes": []}
    args = [sys.executable, str(UPDATE), "--json"]
    if folder is not None:
        args += ["--project", str(folder)]
        if apply:
            args.append("--apply")
    if not UPDATE.is_file():
        return failure("Missing scripts/update.py. Check the engine installation.")
    try:
        job = subprocess.run(args, cwd=UPDATE.parent.parent, capture_output=True, text=True,
                             errors="replace", timeout=None if apply else 20)
        if job.stderr:
            print(job.stderr, file=sys.stderr, flush=True)
        result = json.loads(job.stdout)
        if (not isinstance(result, dict) or result.get("status") not in
                ("current", "available", "updated", "manual", "error")
                or not all(isinstance(result.get(k), list) and all(isinstance(s, str) for s in result[k])
                           for k in ("warnings", "changes"))):
            return failure("Unexpected update response. Check the terminal.")
        print("Project systems" if folder else "Engine", result["status"], file=sys.stderr, flush=True)
        for detail in result["changes"] + result["warnings"]:
            print(detail, file=sys.stderr, flush=True)
        if result.get("backup"):
            print("Backup", result["backup"], file=sys.stderr, flush=True)
        if job.returncode and result["status"] in ("current", "updated", "available"):
            return failure("Update command failed. Check the terminal.")
        return result
    except subprocess.TimeoutExpired:
        return failure("Update check timed out. Try again later.")
    except (OSError, ValueError) as error:
        return failure(f"Update check failed. {error}")


def packet(project: dict, engine: dict) -> bytes:
    """Fixed-size ProjectUpdateResult shared with the Linux host."""
    status = project["status"]
    release = engine["status"]
    if release == "manual" and "latest" in engine and engine["latest"] is None:
        release = "unpublished"
    available = status == "available"
    notice = (status in ("manual", "error") or release in ("manual", "error")
              or bool(project["warnings"] or (release != "unpublished" and engine["warnings"])))
    versions = f"{engine.get('current') or '?'} -> {engine.get('latest') or '?'}"
    rows = [
        f"Project systems   {status}",
        " | ".join(project["changes"]),
        " | ".join(project["warnings"]),
        f"Engine   {release}" + (f"   {versions}" if engine.get("latest") else ""),
        " | ".join(engine["warnings"]),
    ]
    data = bytes((available, 2 if release == "available" else int(notice)))
    for row in rows:
        text = " ".join(row.split()).encode("ascii", "replace")
        if len(text) > 76:
            text = text[:73] + b"..."
        data += text.ljust(80, b"\0")
    return data


def serve(channel: socket.socket, folder: Path) -> None:
    """The first request is read-only. Only a separate Apply click can change the project."""
    request = CHECK
    try:
        while request:
            if request == CHECK:
                project = invoke(folder)
                engine = invoke()
            elif request == APPLY and project["status"] == "available":
                project = invoke(folder, apply=True)
            channel.sendall(packet(project, engine))
            request = channel.recv(1)
    except OSError:
        return  # The editor exited while a check was in progress.
