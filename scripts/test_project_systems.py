"""Load a newly generated project's shared object for the Play tick test."""

from pathlib import Path
import subprocess
import tempfile

from new_project import create_project
from project_editor import ROOT, build, fingerprint


def main() -> None:
    with tempfile.TemporaryDirectory() as directory:
        stage = Path(directory)
        project = stage / "Test Game"
        create_project(project)
        (stage / "game_systems").symlink_to(project / "systems", target_is_directory=True)
        source = stage / "game_systems"
        first = fingerprint(source)
        build(stage, 1)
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
                        "tests/test_project_systems.mojo", str(stage / "systems-1.so"),
                        str(stage / "systems-2.so")], cwd=ROOT, check=True)


if __name__ == "__main__":
    main()
