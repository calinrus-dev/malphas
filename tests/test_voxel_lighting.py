"""The voxels of a project cast shadows and keep the sun and the sky out of a closed room, with and without ray query."""

from __future__ import annotations

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "tests"))

from live_requirements import unavailable  # noqa: E402
from new_project import create_project  # noqa: E402
from visual_diff import PpmImage, read_ppm  # noqa: E402

BUILD = ROOT / "build"
NEEDED = (BUILD / "verify" / "pal_posix", BUILD / "shaders", BUILD / "host-player" / "libmalphas_core.so")
MISSING = [str(path.relative_to(ROOT)) for path in NEEDED if not path.exists()]
WIDTH, HEIGHT = 160, 90
# A block of cells from x = 200 on, far from the objects of the starter scene. Cells that are not solid stay hidden.
SYSTEMS = '''"""Builds a block of voxels once."""

from abi.host import VoxelInstance32
from ecs import World
from input import InputActionMap
from sim_runtime import sim_configure_voxels, sim_write_voxels

comptime WIDE: Int = {wide}
comptime HIGH: Int = {high}
comptime DEEP: Int = {deep}


struct Built(Movable):
    var columns: Int

    def __init__(out self):
        self.columns = WIDE * DEEP


def tick(mut world: World, keys: InputActionMap, dt: Float32):
    if world.resource[Built]():
        return
    if not world.insert_resource(Built()):
        return
    if not sim_configure_voxels(world, WIDE * DEEP * HIGH):
        return
    for x in range(WIDE):
        for z in range(DEEP):
            var column = Array[VoxelInstance32, HIGH](fill=VoxelInstance32.empty())
            for y in range(HIGH):
                if {solid}:
                    column[y] = VoxelInstance32(
                        200.5 + Float32(x), 0.5 + Float32(y), 0.5 + Float32(z) - 0.5 * Float32(DEEP), 1.0, 0xFFCCCCCC, 0, 0, 0,
                    )
            _ = sim_write_voxels(world, (x * DEEP + z) * HIGH, Span(column))
'''


class VoxelLightingTests(unittest.TestCase):
    def setUp(self) -> None:
        if MISSING:
            unavailable(f"not built: {', '.join(MISSING)}")
        tmp = tempfile.TemporaryDirectory(prefix="malphas-voxels-")
        self.addCleanup(tmp.cleanup)
        self.dir = Path(tmp.name)

    def project(self, name: str, **block: object) -> Path:
        path = self.dir / name
        create_project(path)
        (path / "systems" / "__init__.mojo").write_text('"""Voxels."""\n\nfrom .gameplay import tick\n', encoding="utf-8")
        (path / "systems" / "gameplay.mojo").write_text(SYSTEMS.format(**block), encoding="utf-8")
        return path

    def render(self, project: Path, ray_query: bool, sky: int, sun: str, view: str) -> PpmImage:
        """A frame after the history has settled, under a sky of one radiance: 0 is night, and 128 is 1.0."""
        hdri, shot = self.dir / "sky.hdr", self.dir / "shot.ppm"
        hdri.write_bytes(b"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 4 +X 8\n" + bytes([sky, sky, sky, 129 if sky else 0]) * 32)
        shot.unlink(missing_ok=True)
        env = {**os.environ, "XDG_RUNTIME_DIR": str(self.dir), "MALPHAS_AUDIO_BACKEND": "null", "MALPHAS_STRICT": "1",
               "MALPHAS_GPU_TELEMETRY": "1"}
        env.pop("MALPHAS_DISABLE_RT", None)  # Visual CI sets it for every test.
        if not ray_query:
            env["MALPHAS_DISABLE_RT"] = "1"
        run = subprocess.run(
            [sys.executable, str(ROOT / "scripts" / "malphas_cli.py"), "play", str(project), "--",
             "--headless-render", "--width", str(WIDTH), "--height", str(HEIGHT), "--max-frames", "48", "--hide-ui",
             "--no-local-lights", "--fixed-ev100", "0", "--hdri", str(hdri), "--sun", sun, "--cam-lookat", view,
             "--screenshot", str(shot)],
            cwd=self.dir, env=env, capture_output=True, text=True, timeout=600, check=False,
        )
        if run.returncode != 0 and "requires Vulkan" in run.stdout + run.stderr:
            unavailable("no Vulkan 1.3 device")
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        output = run.stdout + run.stderr
        if ray_query and "rt=0(" in output:
            unavailable("Vulkan device did not activate ray query (rt=0)")
        self.assertIn("rt=1(" if ray_query else "rt=0(", output, output)
        return read_ppm(shot)

    def test_closed_room_stays_dark_under_sun_and_sky(self) -> None:
        # 6 x 3 x 6 m inside, with walls of one voxel.
        room = self.project(
            "room", wide=8, high=5, deep=8, solid="x == 0 or x == 7 or y == 0 or y == 4 or z == 0 or z == 7",
        )
        for ray_query in (False, True):
            for side, target in {"+x": "207,2.2,0.4", "-z": "204.4,2.2,-3"}.items():
                with self.subTest(ray_query=ray_query, side=side):
                    image = self.render(room, ray_query, 128, "0.5,0.7,0.5", f"204,2.5,0,{target},80")
                    mean = sum(image.data) / len(image.data)
                    print(f"VOXEL ROOM | ray_query={ray_query} {side} mean={mean:.2f}")
                    self.assertLess(mean, 2.0)

    def test_wall_darkens_the_ground_behind_it(self) -> None:
        # A wall of 4 m across the ground, from x = 212 to 213. The sun stands 45 degrees high on its +x side.
        yard = self.project("yard", wide=24, high=5, deep=16, solid="y == 0 or x == 12")
        for ray_query in (False, True):
            with self.subTest(ray_query=ray_query):
                image = self.render(yard, ray_query, 0, "0.7,0.7,0", "212.5,15,0.01,212.5,1,0,50")

                def ground(first: float, last: float) -> float:
                    """Mean of the ground between two distances from the camera along x, in the middle rows."""
                    scale = HEIGHT / 2 / (14.0 * 0.4663)  # pixels per metre, 14 m below the camera
                    columns = range(round(WIDTH / 2 + first * scale), round(WIDTH / 2 + last * scale))
                    values = [image.data[(y * WIDTH + x) * 3 + 1] for y in range(30, 60) for x in columns]
                    return sum(values) / len(values)

                shadow, sunlit = ground(-3.5, -1.5), ground(3.0, 5.0)
                print(f"VOXEL WALL | ray_query={ray_query} shadow={shadow:.1f} sunlit={sunlit:.1f}")
                self.assertGreater(sunlit, 40.0)
                self.assertLess(shadow, 0.5 * sunlit)


if __name__ == "__main__":
    unittest.main()
