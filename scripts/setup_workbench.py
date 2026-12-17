"""Prepare Malphas Workbench from a Linux checkout and optionally launch it."""

import argparse
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]


def git(*args: str) -> str:
    return subprocess.check_output(
        ["git", "--no-optional-locks", *args], cwd=ROOT, text=True,
    )


def needs_submodules() -> bool:
    if git("status", "--porcelain", "--ignore-submodules=none", "--", ".gitmodules", "deps"):
        raise ValueError("Local dependency changes. Inspect git status --ignore-submodules=none "
                         "and preserve your work or use a fresh clone.")
    missing = False
    for line in git("submodule", "status", "--recursive").splitlines():
        if line.startswith("-"):
            path = ROOT / line.split(" ", 1)[1]
            if path.is_symlink() or (path.exists() and (not path.is_dir() or any(path.iterdir()))):
                raise ValueError(f"{path} is occupied. Preserve its contents or use a fresh clone.")
            missing = True
        elif not line.startswith(" "):
            raise ValueError(f"Unexpected submodule revision: {line}. Review git submodule status --recursive.")
    return missing


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    project = parser.add_mutually_exclusive_group()
    project.add_argument("--new", type=Path, metavar="DIR", help="create a project in a new directory")
    project.add_argument("--project", type=Path, metavar="DIR", help="open a trusted project and load its native systems")
    parser.add_argument("--no-launch", action="store_true", help="build without opening a window")
    parser.add_argument("--check", "--dry-run", action="store_true",
                        help="check local prerequisites and print the plan without changing files")
    args = parser.parse_args()

    def run(*cmd: str) -> None:
        print("+", shlex.join(cmd), flush=True)
        if not args.check:
            subprocess.run(cmd, check=True, cwd=ROOT)

    if sys.platform != "linux":
        parser.error("Use a Linux checkout. See docs/SETUP.md for requirements.")
    for tool in ("git", "pixi"):
        if not shutil.which(tool):
            parser.error(f"{tool} missing from PATH. See docs/SETUP.md, then reopen your terminal.")
    if not (ROOT / ".git").exists() or Path(git("rev-parse", "--show-toplevel").strip()) != ROOT:
        parser.error("Run from a Git clone of Malphas Engine, not a source archive.")
    if not (ROOT / "pixi.lock").is_file():
        parser.error("Missing pixi.lock. Use the lockfile committed with this checkout.")

    folder = args.new or args.project
    if args.new and os.path.lexists(args.new):
        parser.error("Destination already exists. Choose a new directory or use --project for a trusted project.")
    if args.project and not (args.project / "malphas.project").is_file():
        parser.error("Choose a project directory containing malphas.project or use --new DIR.")
    destination = [str(folder.resolve())] if folder else []
    if destination and len(os.fsencode(destination[0])) > 240:
        parser.error("Choose a project path of at most 240 bytes, including the absolute parent path.")
    if not args.no_launch and not (os.environ.get("WAYLAND_DISPLAY") or os.environ.get("DISPLAY")):
        message = "No display detected. Run from a desktop terminal or use --no-launch."
        if not args.check:
            parser.error(message)
        print(message, file=sys.stderr)

    if needs_submodules():
        run("git", "submodule", "update", "--init", "--recursive", "--checkout")
        if not args.check and needs_submodules():
            parser.error("Some submodules are still missing. Inspect git submodule status --recursive.")
    run("pixi", "install", "--locked")
    for task in ("build-shaders", "build-editor", "build-pal"):
        run("pixi", "run", "--frozen", task)
    if args.new:
        run(sys.executable, "scripts/new_project.py", *destination)
    if not args.no_launch:
        run("pixi", "run", "--frozen", "--skip-deps", "project-editor", *destination)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except subprocess.CalledProcessError as error:
        print(f"Failed: {shlex.join(error.cmd)}. Check the first error above and see docs/SETUP.md.", file=sys.stderr)
        sys.exit(error.returncode)
    except (OSError, ValueError) as error:
        sys.exit(f"Setup failed: {error}")
