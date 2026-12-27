"""Compile every project template, then play the blank and the third-person one."""

from pathlib import Path
import subprocess
import tempfile

from build_core import build_project_systems
from new_project import TEMPLATES, create_project
from project_editor import ROOT, build, fingerprint, staged_library


def scaffold(stage: Path, template: str) -> Path:
    """Creates a project and builds its systems as generation 1."""
    project = stage / "Test Game"
    create_project(project, template)
    (stage / "game_systems").symlink_to(project / "systems", target_is_directory=True)
    job = build_project_systems(stage, staged_library(stage, 1))
    if job.returncode != 0:
        raise AssertionError(f"The systems of the {template} template do not compile:\n{job.stderr or job.stdout}")
    return project


def play_blank(stage: Path, project: Path) -> None:
    """Rebuilds after a saved edit and reloads the module during Play."""
    source = stage / "game_systems"
    first = fingerprint(source)
    gameplay = source / "gameplay.mojo"
    code = gameplay.read_text()
    gameplay.write_text(code.replace("var step = 2 * dt", "var step = -2 * dt"))
    if fingerprint(source) == first:
        raise AssertionError("A saved movement edit was ignored")
    build(stage, 2)
    if (stage / "ready").read_text().splitlines()[0] != "2 0":
        raise AssertionError("Build did not publish the edited module")
    gameplay.write_text(code)
    subprocess.run(["mojo", "run", "-I", "packages", "-I", "modules", "-I", str(project),
                    "tests/test_project_systems.mojo", str(staged_library(stage, 1)),
                    str(staged_library(stage, 2))], cwd=ROOT, check=True)


def play_third_person(stage: Path, project: Path) -> None:
    subprocess.run(["mojo", "run", "-I", "packages", "-I", "modules", "-I", "runtime", "-I", "deps/phoenix/src",
                    "tests/test_project_third_person.mojo", str(staged_library(stage, 1)),
                    str(project / "main.mscene")], cwd=ROOT, check=True)


def main() -> None:
    play = {"blank": play_blank, "third-person": play_third_person}
    for template in TEMPLATES:
        with tempfile.TemporaryDirectory() as directory:
            stage = Path(directory)
            project = scaffold(stage, template)
            if template in play:
                play[template](stage, project)


if __name__ == "__main__":
    main()
