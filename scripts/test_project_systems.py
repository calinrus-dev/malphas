"""Load a newly generated project's shared object for the Play tick test."""

from pathlib import Path
import subprocess
import tempfile

from new_project import create_project
from project_editor import ROOT, build


def main() -> None:
    with tempfile.TemporaryDirectory() as directory:
        stage = Path(directory)
        project = stage / "Test Game"
        create_project(project)
        (stage / "game_systems").symlink_to(project / "systems", target_is_directory=True)
        build(stage, 1)
        subprocess.run(["mojo", "run", "-I", "packages", "-I", str(project),
                        "tests/test_project_systems.mojo", str(stage / "systems-1.so")], cwd=ROOT, check=True)


if __name__ == "__main__":
    main()
