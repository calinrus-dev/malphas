"""Build the systems of a project for `malphas play`, `build` and `check`. The libraries stay in `<project>/.malphas/systems`."""

from collections.abc import Callable
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
from typing import NamedTuple

from build_core import (
    ROOT, build_project_systems, host_core_ext, host_cpu_flags, mojo_include_flags, parse_diagnostics, project_paths,
    run_mojo,
)
from pack_project import validate_project
from project_editor import fingerprint
from project_update import read_manifest

KEPT_LIBRARIES = 4
REFUSED = "Incompatible project module"  # Logged by a Player from other engine sources, which goes on without the systems.


class Build(NamedTuple):
    library: Path | None  # None if there is an error.
    generation: int  # Of the library, or of the last good one after an error. Each compilation takes the next number.
    compile_s: float  # 0 if the library was already there.
    diagnostics: list[dict[str, str | int]]


def _key(systems: Path) -> str:
    """Changes with whatever can change the library: the project, the engine, the target, the options and the compiler."""
    digest = hashlib.sha256(repr((run_mojo("--version").stdout, host_cpu_flags())).encode())
    for file in ("build_core.py", "project_module.mojo"):
        digest.update((ROOT / "scripts" / file).read_bytes())
    for folder in (systems, *mojo_include_flags()[1::2]):
        digest.update(fingerprint(Path(folder)))
    return digest.hexdigest()[:16]


def _generation(library: Path) -> int:
    return int(library.name.partition("-")[0])


def build_systems(project: Path) -> Build:
    """Finds the library for the current sources of a project, or compiles it and prints what the compiler says."""
    systems = project / read_manifest(project / "malphas.project")["systems"]
    if not (systems / "__init__.mojo").is_file():
        raise FileNotFoundError(f"Missing {systems.name}/__init__.mojo in {project}")
    cache = project / ".malphas" / "systems"
    key = _key(systems)
    libraries = sorted(cache.glob(f"*-*{host_core_ext()}"), key=_generation)
    for library in libraries:
        if library.stem.endswith(f"-{key}"):
            return Build(library, _generation(library), 0.0, [])

    last = _generation(libraries[-1]) if libraries else 0
    print(f"Compiling the systems of {project.name}", file=sys.stderr, flush=True)
    with tempfile.TemporaryDirectory(prefix="malphas-") as directory:
        stage = Path(directory)
        (stage / "game_systems").symlink_to(systems, target_is_directory=True)
        start = time.monotonic()
        job = build_project_systems(stage, stage / "systems")
        compile_s = round(time.monotonic() - start, 3)
        output = project_paths(job.stderr or job.stdout, stage)
        print(output, end="", file=sys.stderr, flush=True)
        if job.returncode:
            return Build(None, last, compile_s, parse_diagnostics(output, stage))
        if _key(systems) != key:  # Saved during the build, so nobody knows which version the library has.
            return build_systems(project)
        cache.mkdir(parents=True, exist_ok=True)
        library = cache / f"{last + 1}-{key}{host_core_ext()}"
        partial = cache / stage.name
        shutil.copyfile(stage / "systems", partial)
        partial.replace(library)  # Another command never finds half a library.
    for old in libraries[:1 - KEPT_LIBRARIES]:
        old.unlink(missing_ok=True)
    return Build(library, last + 1, compile_s, parse_diagnostics(output, stage))


def _with_systems(command: list[str], library: Path) -> list[str]:
    """The option goes first because the host keeps the last value of a repeated one."""
    return [command[0], "--systems-lib", str(library), *command[1:]]


def play(project: Path, command: list[str], env: dict[str, str]) -> int:
    """Runs the Player with the systems of a project. Returns its exit code, or 1 if they do not compile."""
    library = build_systems(project).library
    return subprocess.call(_with_systems(command, library), env=env) if library else 1


def _check_player(command: list[str], env: dict[str, str], library: Path) -> None:
    """Raises ValueError if the Player cannot load the project or run a tick of its systems."""
    job = subprocess.run(_with_systems(command, library), env=env, capture_output=True, text=True, errors="replace")
    said = (job.stderr + job.stdout).splitlines() or [""]
    if job.returncode or REFUSED in said:
        raise ValueError(REFUSED if REFUSED in said else f"The Player ended with code {job.returncode}. {said[-1]}")


def report(project: Path, as_json: bool, launch: Callable[[], tuple[list[str], dict[str, str]]] | None = None) -> int:
    """Builds a project and prints the result. With `launch`, it checks the rest too: that gives the command of a Player."""
    build = Build(None, 0, 0.0, [])
    try:
        if launch:
            validate_project(project)
        build = build_systems(project)
        if launch and build.library:
            _check_player(*launch(), build.library)
    except (OSError, ValueError) as error:
        print(f"error: {error}", file=sys.stderr)
        problem = {"file": "", "line": 0, "col": 0, "level": "error", "text": str(error)}
        build = build._replace(library=None, diagnostics=[*build.diagnostics, problem])
    ok = build.library is not None
    if as_json:
        print(json.dumps({"schema": 1, "ok": ok, "generation": build.generation, "compile_s": build.compile_s,
                          "diagnostics": build.diagnostics}))
    elif ok:
        print(f"{'Built' if build.compile_s else 'Up to date:'} {build.library}")
    return int(not ok)
