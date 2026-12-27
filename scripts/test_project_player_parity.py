"""Issue #213 verification: Workbench Play vs Player fixed-step parity + out-of-tree Player bundle."""

from __future__ import annotations

from pathlib import Path
import subprocess
import tempfile

from new_project import create_project
from package_project_player import build_project_player_bundle, verify_project_player_bundle
from project_editor import ROOT, build, staged_library


# The template with a HUD that leaves the screen on the right, two sounds and a push of the falling box in each tick. It asks
# for the pointer.
SYSTEMS = """
from audio import AUDIO_MAT_GLASS
from ecs import World
from foley import FoleyKind
from hud import HudDrawList, HudRect, rgba8
from input import InputActionMap
from math.vec import Vec3f
from scene.scene_state import scene_capture_pointer
from sim_runtime import sim_apply_impulse, sim_cues, sim_hud
from .gameplay import tick as tick_template

comptime FALLING_BOX: UInt64 = 4  # The fourth entity that the test authors.


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    tick_template(world, keys, dt)
    ref hud = sim_hud(world).value()[]
    var list = HudDrawList(hud.storage(), HudRect(0.0, 0.0, 9999.0, 9999.0))
    list.push(HudRect(8.0, 4.0, 20.0, 10.0), rgba8(10, 20, 30))
    list.push(HudRect(hud.width - 6.0, 4.0, 50.0, 10.0), rgba8(10, 20, 30))
    hud.count = list.count
    ref cues = sim_cues(world).value()[]
    _ = cues.play_foley(FoleyKind.pickup_chime, Vec3f(1.0, 1.0, 0.0), 0.5)
    _ = cues.strike(AUDIO_MAT_GLASS, Vec3f(0.0, 1.0, 0.0), 0.6)
    _ = sim_apply_impulse(world, FALLING_BOX, Vec3f(0.0, 0.0, -0.2))
    scene_capture_pointer(world, True)
"""


def main() -> None:
    with tempfile.TemporaryDirectory(prefix="malphas_parity_") as td:
        stage = Path(td)
        project = stage / "Parity Game"
        create_project(project)
        (project / "systems" / "__init__.mojo").write_text(SYSTEMS, encoding="utf-8")
        (stage / "game_systems").symlink_to(project / "systems", target_is_directory=True)
        broken = stage / "Broken Game"
        create_project(broken)
        (broken / "main.mscene").write_bytes(b"MSCENE01")
        build(stage, 1)
        ready = (stage / "ready").read_text(encoding="ascii").splitlines()
        if not ready or ready[0] != "1 0":
            raise RuntimeError(f"Systems build failed: {ready}")

        subprocess.run(
            [
                "mojo", "run", "-O0", "--Werror",
                "-I", "packages", "-I", "modules", "-I", "runtime", "-I", "tests",
                "-I", "deps/stolas/src", "-I", "deps/phoenix/src",
                "tests/test_project_play_player_parity.mojo",
                str(project),
                str(staged_library(stage, 1)),
                str(broken),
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
