"""Launch Workbench, optionally with one trusted project's Mojo systems."""

import argparse
import hashlib
import os
from pathlib import Path
import platform
import socket
import subprocess
import sys
import tempfile
from threading import Thread

from build_core import build_project_systems, host_core_ext, host_core_lib
from project_update import _scene_pack, read_manifest
from workbench_updates import serve


ROOT = Path(__file__).resolve().parents[1]


def editor_command(system: str | None = None) -> list[str]:
    return [
        "./build/verify/pal_posix",
        "--core",
        str(host_core_lib("editor", system=system)),
        "--shaders",
        "build/shaders",
        "--pak",
        "@builtin",
    ]


EDITOR = editor_command()


def staged_library(stage: Path, generation: int) -> Path:
    """The path that project_refresh in pal/pal_project.h loads."""
    return stage / f"systems-{generation}{host_core_ext()}"


def build(stage: Path, generation: int) -> None:
    try:
        job = build_project_systems(stage, staged_library(stage, generation))
        output = job.stderr or job.stdout
        if output:
            print(output, file=sys.stderr, flush=True)
        status = 0 if job.returncode == 0 else -1
    except OSError as error:
        status, output = -1, str(error)
    message = next((line.partition("error:")[2].strip() for line in output.splitlines()
                    if "error:" in line), "Check the compiler output in the terminal")
    pending = stage / "pending"
    pending.write_text(f"{generation} {status}\n{message[:79]}\n", encoding="ascii", errors="replace")
    pending.replace(stage / "ready")


def fingerprint(source: Path) -> bytes | None:
    digest = hashlib.sha256()
    try:
        for path in sorted(source.rglob("*.mojo")):
            digest.update(os.fsencode(path.relative_to(source)))
            digest.update(b"\0")
            digest.update(hashlib.sha256(path.read_bytes()).digest())
    except OSError:
        return None  # The editor may be replacing a file atomically.
    return digest.digest()


def rebuild_until_exit(editor: subprocess.Popen, stage: Path, current: bytes | None) -> int:
    """Builds the systems again whenever their sources change. Returns the exit code of the editor."""
    generation = 1
    try:
        while True:
            try:
                return editor.wait(timeout=0.4)
            except subprocess.TimeoutExpired:
                updated = fingerprint(stage / "game_systems")
                if updated is not None and updated != current:
                    current = updated
                    generation += 1
                    build(stage, generation)
    finally:
        if editor.poll() is None:
            editor.terminate()


def run_editor(folder: Path, stage: Path, scene_pack: str | None) -> int:
    current = fingerprint(stage / "game_systems")
    build(stage, 1)
    cmd = [*EDITOR, "--project", str(folder), "--systems-stage", str(stage)]
    if scene_pack:
        cmd += ["--pak", str(folder / scene_pack)]  # The host keeps the last one.
    if platform.system() == "Darwin":  # Its local sockets have no SOCK_SEQPACKET, so the update panel stays out.
        with subprocess.Popen(cmd, cwd=ROOT) as editor:
            return rebuild_until_exit(editor, stage, current)
    launcher, native = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    cmd += ["--updates-fd", str(native.fileno())]
    with launcher, native, subprocess.Popen(cmd, cwd=ROOT, pass_fds=(native.fileno(),)) as editor:
        native.close()
        worker = Thread(target=serve, args=(launcher, folder))
        worker.start()
        try:
            return rebuild_until_exit(editor, stage, current)
        finally:
            worker.join()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", nargs="?", type=Path, help="Trusted project folder to open and compile")
    args = parser.parse_args()
    if args.project is None:
        return subprocess.call(EDITOR, cwd=ROOT)
    folder = args.project.resolve()
    if len(os.fsencode(folder)) > 240:
        parser.error("project path exceeds 240 bytes")
    try:
        fields = read_manifest(folder / "malphas.project")
    except (OSError, ValueError) as error:
        parser.error(str(error))
    with tempfile.TemporaryDirectory(prefix="malphas-") as directory:
        stage = Path(directory)
        (stage / "game_systems").symlink_to(folder / fields["systems"], target_is_directory=True)
        return run_editor(folder, stage, _scene_pack(fields))


if __name__ == "__main__":
    raise SystemExit(main())
