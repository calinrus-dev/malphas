"""Launch Linux Workbench, optionally with one trusted project's Mojo systems."""

import argparse
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
EDITOR = ["./build/verify/pal_posix", "--core", "build/host-editor/libmalphas_core.so",
          "--shaders", "build/shaders", "--pak", "@builtin"]


def build(stage: Path, generation: int) -> None:
    target = stage / f"systems-{generation}.so"
    cmd = ["mojo", "build", "-I", str(stage), "-I", "packages", "-I", "runtime",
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
        build(stage, 1)
        return subprocess.call([*EDITOR, "--project", str(folder), "--systems-stage", directory], cwd=ROOT)


if __name__ == "__main__":
    raise SystemExit(main())
