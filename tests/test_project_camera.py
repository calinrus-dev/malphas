"""Workbench Play and the Player draw a project through its scene camera, and C and Mojo agree on what they ask of the window."""

from pathlib import Path
import re
import sys
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))

import symbol_reach  # noqa: E402

CAMERA = ("modules/renderer/planner", "build_camera_from_component")
WINDOW_REQUESTS = ("POINTER_CAPTURE", "TOGGLE_FULLSCREEN")


class ProjectCameraTest(unittest.TestCase):
    def test_both_hosts_draw_the_scene_camera(self) -> None:
        """REACH-001 is content with either of them."""
        program = symbol_reach.Program(ROOT)
        for host in ("runtime/player/entry_player", "runtime/workbench/entry_editor"):
            with self.subTest(host):
                live, _ = program.trace_used({(host, "malphas_tick")})
                self.assertTrue(CAMERA in live, f"its tick does not reach {CAMERA[1]}")

    def test_frame_flags_have_one_value_in_c_and_mojo(self) -> None:
        header = (ROOT / "pal" / "malphas_abi.h").read_text(encoding="utf-8")
        mirror = (ROOT / "runtime" / "abi" / "constants.mojo").read_text(encoding="utf-8")
        in_c = {name: int(value) for name, value in re.findall(r"#define MALPHAS_FRAME_FLAG_(\w+)\s+(\d+)u", header)}
        in_mojo = dict(re.findall(r"comptime FRAME_FLAG_(\w+): UInt32 = (\d+)", mirror))
        in_mojo = {name.removesuffix("_OVERLAY"): int(value) for name, value in in_mojo.items()}
        self.assertEqual(in_c, in_mojo)
        self.assertLessEqual(set(WINDOW_REQUESTS), set(in_c))
        # Two flags live outside of the header: PROJECT_UPDATES_FLAG and CLOSE_AFTER_SAVE_AS.
        self.assertEqual(len({*in_c.values(), 32, 256}), len(in_c) + 2)


if __name__ == "__main__":
    unittest.main()
