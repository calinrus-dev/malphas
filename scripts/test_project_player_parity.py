"""Issue #213 verification: Workbench Play vs Player fixed-step parity + out-of-tree Player bundle."""

from __future__ import annotations

from pathlib import Path
import subprocess
import tempfile

from new_project import create_project
from package_project_player import build_project_player_bundle, verify_project_player_bundle
from project_editor import ROOT, build


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="malphas_parity_") as td:
        stage = Path(td)
        project = stage / "Parity Game"
        create_project(project)
        (stage / "game_systems").symlink_to(project / "systems", target_is_directory=True)
        build(stage, 1)
        ready = (stage / "ready").read_text(encoding="ascii").splitlines()
        if not ready or ready[0] != "1 0":
            raise RuntimeError(f"Systems build failed: {ready}")

        subprocess.run(
            [
                "mojo", "run", "-O0",
                "-I", "packages", "-I", "modules", "-I", "runtime", "-I", "tests",
                "-I", "deps/stolas/src", "-I", "deps/phoenix/src",
                "tests/test_project_play_player_parity.mojo",
                str(project),
                str(stage / "systems-1.so"),
            ],
            cwd=ROOT,
            check=True,
        )

        # If host Player & PAL binaries exist (e.g., local verify or dist), also package & boot outside checkout.
        if (ROOT / "build" / "verify" / "pal_posix").is_file() and (ROOT / "build" / "host-player" / "libmalphas_core.so").is_file() and (ROOT / "build" / "shaders").is_dir():
            bundle = build_project_player_bundle(project, stage / "bundle")
            verify_project_player_bundle(bundle)


if __name__ == "__main__":
    main()
