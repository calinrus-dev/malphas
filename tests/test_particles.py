"""Live renders of GPU particles. Nothing else gives light in the scene, so every lit pixel is a particle."""

from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPTS_DIR = ROOT / "scripts"
sys.path.insert(0, str(SCRIPTS_DIR))
sys.path.insert(0, str(ROOT / "tests"))

from test_visual_regression import _find_lavapipe_icd, _lit_floor, _live_render_assets
from visual_diff import read_ppm

WIDTH, HEIGHT = 640, 360


def _render(tmp: str, env: dict[str, str], frames: int, burst: int) -> tuple[int, float]:
    """Count of lit pixels and how far they spread from their center, in pixels."""
    pal, core, shaders, _ = _live_render_assets()
    shot = Path(tmp) / "shot.ppm"
    proc = subprocess.run(
        [
            str(pal), "--core", str(core), "--shaders", str(shaders), "--headless-render", "--pak", f"{tmp}/dark.mpak",
            "--width", str(WIDTH), "--height", str(HEIGHT), "--max-frames", str(frames), "--swarm", "0", "--hide-ui",
            "--no-sun", "--no-local-lights", "--hdri", f"{tmp}/night.hdr", "--fixed-ev100", "0",
            "--cam-lookat", "0,2,8,0,1.8,0,50", "--particles", str(burst), "--screenshot", str(shot),
        ],
        env={**os.environ, **env}, capture_output=True, text=True, timeout=180, check=False,
    )
    if proc.returncode != 0:
        raise AssertionError(f"render failed:\n{proc.stdout}\n{proc.stderr}")
    red = read_ppm(shot).data[0::3]
    lit = [divmod(i, WIDTH) for i, value in enumerate(red) if value > 128]
    if not lit:
        return 0, 0.0
    y0, x0 = (sum(axis) / len(lit) for axis in zip(*lit))
    return len(lit), (sum((y - y0) ** 2 + (x - x0) ** 2 for y, x in lit) / len(lit)) ** 0.5


class LiveParticleTests(unittest.TestCase):
    def test_burst_is_drawn_and_spreads(self) -> None:
        if _live_render_assets() is None:
            self.skipTest("live headless Vulkan artifacts not present in build/")
        # Every driver of the machine: the default one with and without ray tracing, then Lavapipe.
        envs = [{}] if "MALPHAS_DISABLE_RT" in os.environ else [{}, {"MALPHAS_DISABLE_RT": "1"}]
        icd = _find_lavapipe_icd()
        if icd is not None and "VK_ICD_FILENAMES" not in os.environ:
            envs.append({"VK_ICD_FILENAMES": str(icd), "MALPHAS_DISABLE_RT": "1"})
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "night.hdr").write_bytes(b"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n-Y 4 +X 8\n" + bytes(4 * 8 * 4))
            (Path(tmp) / "dark.gltf").write_text(_lit_floor(-1.0, False, 0.0), encoding="utf-8")
            subprocess.run([
                sys.executable, str(SCRIPTS_DIR / "malphas_baker.py"), "--instanced",
                "--in", f"{tmp}/dark.gltf", "--out", f"{tmp}/dark.mpak",
            ], check=True, capture_output=True)
            for env in envs:
                with self.subTest(env=env):
                    self.assertEqual(_render(tmp, env, 8, 0)[0], 0, "the scene is lit without particles")
                    count, early = _render(tmp, env, 8, 4000)
                    self.assertGreater(count, 20)
                    # Particles move in real time: 60 frames are a few ms on a fast GPU, and 480 outlive them on a slow CPU.
                    for frames in (60, 480):
                        count, late = _render(tmp, env, frames, 4000)
                        if late > 2.0 * early:
                            break
                    print(f"PARTICLES | {env or 'default'} frames=8->{frames} lit={count} spread={early:.1f}->{late:.1f} px")
                    self.assertGreater(count, 20)
                    self.assertGreater(late, 2.0 * early, "the burst does not move")


if __name__ == "__main__":
    unittest.main()
