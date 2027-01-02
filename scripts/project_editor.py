"""Launch Workbench, optionally with one trusted project's Mojo systems."""

import argparse
from collections.abc import Sequence
from contextlib import suppress
import os
from pathlib import Path
import platform
import socket
import subprocess
import sys
import tempfile
from threading import Thread

from build_core import (
    build_project_systems, fingerprint, host_core_ext, host_core_lib, parse_diagnostics, project_paths, release_root,
)
from project_update import _scene_pack, read_manifest


ROOT = Path(__file__).resolve().parents[1]
FILE_OPTIONS = frozenset({
    "--ai-ipc", "--core", "--hdri", "--import", "--pak", "--resource-dir", "--screenshot", "--shaders",
})
MESSAGE_CHARS = 79  # ProjectIo.message in pal/pal_project.h, without its terminator.


def editor_command(system: str | None = None) -> list[str]:
    if release := release_root():
        return [str(release / "libexec" / "malphas_pal"), "--core", str(release / "lib" / f"libmalphas_editor{host_core_ext()}"),
                "--shaders", str(ROOT / "shaders"), "--pak", "@builtin"]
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


def console_message(output: str, stage: Path) -> str:
    """The first error as `<file>:<line>: <text>`. One that is too long loses the folder of the file, then its end."""
    for found in parse_diagnostics(output, stage):
        if found["level"] == "error":
            place = f"{found['file']}:{found['line']}: " if found["file"] else ""
            if len(place) + len(found["text"]) > MESSAGE_CHARS:
                place = place.rpartition("/")[2]
            return (place + found["text"])[:MESSAGE_CHARS]
    return ""


def build(stage: Path, generation: int) -> None:
    try:
        job = build_project_systems(stage, staged_library(stage, generation))
        status, output = 0 if job.returncode == 0 else -1, job.stderr or job.stdout
    except (OSError, ValueError) as error:
        status, output = -1, f"error: {error}"
    if output:
        print(project_paths(output, stage), file=sys.stderr, flush=True)
    pending = stage / "pending"
    pending.write_text(f"{generation} {status}\n{console_message(output, stage)}\n", encoding="ascii", errors="replace")
    pending.replace(stage / "ready")


def rebuild_until_exit(editor: subprocess.Popen, stage: Path) -> int:
    """Builds the systems at once, and again whenever their sources change. Returns the exit code of the editor."""
    current, generation = b"", 0
    try:
        while True:
            updated = current
            with suppress(OSError):  # The code editor may be replacing a file atomically.
                updated = fingerprint(stage / "game_systems")
            if updated != current:
                current = updated
                generation += 1
                build(stage, generation)
            with suppress(subprocess.TimeoutExpired):
                return editor.wait(timeout=0.4)
    finally:
        if editor.poll() is None:
            editor.terminate()


def run_editor(folder: Path, stage: Path, scene_pack: str | None, host_args: Sequence[str] = ()) -> int:
    cmd = [*EDITOR, "--project", str(folder), "--systems-stage", str(stage)]
    if scene_pack:
        cmd += ["--pak", str(folder / scene_pack)]  # The host keeps the last one.
    cmd += [os.path.abspath(arg) if option in FILE_OPTIONS and arg != "@builtin" else arg
            for option, arg in zip(["", *host_args], host_args)]
    if release_root():  # It can be read-only, so the project keeps the layout. The update panel needs a Git checkout.
        with subprocess.Popen(cmd, cwd=folder, env={**os.environ, "MALPHAS_RESOURCE_DIR": str(ROOT)}) as editor:
            return rebuild_until_exit(editor, stage)
    # The host runs in the checkout, which has the font of Workbench and keeps its layout.
    if platform.system() == "Darwin":  # Its local sockets have no SOCK_SEQPACKET, so the update panel stays out.
        with subprocess.Popen(cmd, cwd=ROOT) as editor:
            return rebuild_until_exit(editor, stage)
    from workbench_updates import serve

    launcher, native = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    cmd += ["--updates-fd", str(native.fileno())]
    with launcher, native, subprocess.Popen(cmd, cwd=ROOT, pass_fds=(native.fileno(),)) as editor:
        native.close()
        worker = Thread(target=serve, args=(launcher, folder))
        worker.start()
        try:
            return rebuild_until_exit(editor, stage)
        finally:
            worker.join()


def open_project(folder: Path, host_args: Sequence[str] = ()) -> int:
    """Opens a project in Workbench, which shows its scene while the systems compile. Returns the exit code of the host."""
    if len(os.fsencode(folder)) > 240:
        raise ValueError("project path exceeds 240 bytes")
    fields = read_manifest(folder / "malphas.project")
    with tempfile.TemporaryDirectory(prefix="malphas-") as directory:
        stage = Path(directory)
        (stage / "game_systems").symlink_to(folder / fields["systems"], target_is_directory=True)
        return run_editor(folder, stage, _scene_pack(fields), host_args)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", nargs="?", type=Path, help="Trusted project folder to open and compile")
    args = parser.parse_args()
    if args.project is None:
        return subprocess.call(EDITOR, cwd=ROOT)
    try:
        return open_project(args.project.resolve())
    except (OSError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    raise SystemExit(main())
