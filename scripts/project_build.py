"""Build the systems of a project for `malphas play`, `build` and `check`, and run its tests for `malphas test`.

The libraries stay in `<project>/.malphas/systems`.
"""

from collections.abc import Callable
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
from typing import NamedTuple

from build_core import (
    MOJO_SOURCE_FOLDERS, ROOT, build_project_systems, fingerprint, host_core_ext, host_cpu_flags, mojo_include_flags,
    mojo_version, parse_diagnostics, project_paths, run_mojo,
)
from project_update import read_manifest, validate_project

KEPT_LIBRARIES = 4
REFUSED = "Incompatible project module"  # Logged by a Player from other engine sources, which goes on without the systems.
RAISED = re.compile(r"\bAt ([^:\n]+):(\d+):(\d+): (.*)")  # How std.testing reports a failed assertion.


class Build(NamedTuple):
    library: Path | None  # None if there is an error.
    generation: int  # Of the library, or of the last good one after an error. Each compilation takes the next number.
    compile_s: float  # 0 if the library was already there.
    diagnostics: list[dict[str, str | int]]


def _key(systems: Path) -> str:
    """Changes with whatever can change the library: the project, the engine, the target, the options and the compiler."""
    digest = hashlib.sha256(repr((mojo_version(), host_cpu_flags())).encode())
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


def _run_test(file: Path, project: Path, stage: Path, opt: str) -> dict:
    """Compiles and runs one test from the project folder and prints its output to stderr."""
    start = time.monotonic()
    job = run_mojo("run", opt, "-I", str(stage), *mojo_include_flags(), *host_cpu_flags(), str(file), cwd=project)
    seconds = round(time.monotonic() - start, 3)
    output = job.stderr + job.stdout
    for folder in (stage, project, ROOT):
        output = output.replace(f"{folder}/", "")
    print(output, end="", file=sys.stderr, flush=True)

    ok = job.returncode == 0
    found = parse_diagnostics(output, stage)
    raised = [] if ok else [
        {"file": path, "line": int(line), "col": int(col), "level": "error", "text": text}
        for path, line, col, text in dict.fromkeys(RAISED.findall(output))
    ]
    if ok or raised:  # An `error:` without a place is then text of the test, or only says that the program failed.
        found = [problem for problem in found if problem["file"]] + raised
    elif not any(problem["level"] == "error" for problem in found):
        found.append({"file": "", "line": 0, "col": 0, "level": "error", "text": f"mojo exited with code {job.returncode}"})
    return {"file": file.relative_to(project).as_posix(), "ok": ok, "seconds": seconds, "diagnostics": found}


def run_tests(project: Path, only: str | None, profile: str, as_json: bool) -> int:
    """Runs `tests/test_*.mojo` of a project one at a time. Returns 0 if there are tests and all of them pass."""
    files: list[Path] = []
    results: list[dict] = []
    try:
        systems = read_manifest(project / "malphas.project")["systems"]
        if any((ROOT / folder / name).exists() for folder in MOJO_SOURCE_FOLDERS for name in (systems, f"{systems}.mojo")):
            raise ValueError(f"systems={systems} hides the engine module `{systems}` from the tests. Rename that folder")
        files = [file for file in sorted((project / "tests").glob("test_*.mojo"))
                 if only in (None, file.name, file.stem, file.stem.removeprefix("test_"))]
        if not files:
            raise FileNotFoundError(f"No tests/test_{'*' if only is None else only}.mojo in {project}")
        mojo_version()
        with tempfile.TemporaryDirectory(prefix="malphas-") as directory:
            stage = Path(directory).resolve()
            # Not the project folder: a folder named `audio` there would hide the engine module.
            (stage / systems).symlink_to(project / systems, target_is_directory=True)
            for file in files:
                result = _run_test(file, project, stage, "-O1" if profile == "debug" else "-O3")
                results.append(result)
                if not as_json:
                    print(f"{'PASS' if result['ok'] else 'FAIL'} {result['file']} ({result['seconds']:.1f} s)", flush=True)
    except (OSError, ValueError) as error:
        print(f"error: {error}", file=sys.stderr)
    passed = sum(result["ok"] for result in results)
    ok = bool(files) and passed == len(files)
    if as_json:
        print(json.dumps({"schema": 1, "ok": ok, "passed": passed, "failed": len(results) - passed, "tests": results}))
    elif results:
        print(f"{passed} passed, {len(results) - passed} failed")
    return int(not ok)
