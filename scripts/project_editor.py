"""Launch Linux Workbench, optionally with one trusted project's Mojo systems."""

import argparse
import hashlib
import os
from pathlib import Path
import re
import socket
import subprocess
import sys
import tempfile
from threading import Thread

from build_core import host_core_lib, host_cpu_flags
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


def build(stage: Path, generation: int) -> None:
    target = stage / f"systems-{generation}.so"
    cmd = ["mojo", "build", *host_cpu_flags(), "-I", str(stage), "-I", "packages", "-I", "modules", "-I", "runtime",
           "--emit", "shared-lib", "scripts/project_module.mojo", "-o", str(target)]
    try:
        job = subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, errors="replace")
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


def run_editor(folder: Path, stage: Path) -> int:
    source = stage / "game_systems"
    current = fingerprint(source)
    generation = 1
    build(stage, generation)
    cmd = [*EDITOR, "--project", str(folder), "--systems-stage", str(stage)]
    launcher, native = socket.socketpair(socket.AF_UNIX, socket.SOCK_SEQPACKET)
    cmd += ["--updates-fd", str(native.fileno())]
    with launcher, native, subprocess.Popen(cmd, cwd=ROOT, pass_fds=(native.fileno(),)) as editor:
        native.close()
        worker = Thread(target=serve, args=(launcher, folder))
        worker.start()
        try:
            while True:
                try:
                    return editor.wait(timeout=0.4)
                except subprocess.TimeoutExpired:
                    updated = fingerprint(source)
                    if updated is not None and updated != current:
                        current = updated
                        generation += 1
                        build(stage, generation)
        finally:
            if editor.poll() is None:
                editor.terminate()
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
    manifest = (folder / "malphas.project").read_text().splitlines()
    modules = [line[8:] for line in manifest if line.startswith("systems=")]
    if len(modules) != 1 or not re.fullmatch(r"[a-zA-Z0-9_-]{1,31}", modules[0]):
        parser.error("expected a systems folder name in malphas.project")
    with tempfile.TemporaryDirectory(prefix="malphas-") as directory:
        stage = Path(directory)
        (stage / "game_systems").symlink_to(folder / modules[0], target_is_directory=True)
        return run_editor(folder, stage)


if __name__ == "__main__":
    raise SystemExit(main())
