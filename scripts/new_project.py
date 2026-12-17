"""Create a Malphas project in a new directory without building Workbench."""

import argparse
from contextlib import ExitStack
from pathlib import Path


TEMPLATE = Path(__file__).resolve().parents[1] / "examples" / "project"
FILES = ("malphas.project", "main.mscene", "systems/__init__.mojo", "systems/gameplay.mojo")


def create_project(path: Path) -> None:
    contents = {name: (TEMPLATE / name).read_bytes() for name in FILES}
    with ExitStack() as cleanup:
        path.mkdir(parents=True)
        cleanup.callback(path.rmdir)
        for folder in ("assets", "systems"):
            (path / folder).mkdir()
            cleanup.callback((path / folder).rmdir)
        for name, data in contents.items():
            dest = path / name
            with dest.open("xb") as file:
                cleanup.callback(dest.unlink)
                file.write(data)
        cleanup.pop_all()


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("path", type=Path, help="New project directory")
    path = parser.parse_args().path
    try:
        create_project(path)
    except FileExistsError as error:
        parser.error(f"destination already exists: {error.filename}")
    except OSError as error:
        parser.error(str(error))
    print(f"Created {path / 'malphas.project'}")


if __name__ == "__main__":
    main()
