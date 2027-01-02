"""Verify cross-platform native host core library resolution and launching (#228)."""

from __future__ import annotations

import json
import os
import platform
import re
import subprocess
import sys
import tempfile
import tomllib
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "scripts") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts"))

import build_core  # noqa: E402
import project_editor  # noqa: E402
import run_host  # noqa: E402


FAKE_PAL = """#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
core = Path(args[args.index("--core") + 1])
if not core.is_file():
    print(f"missing core: {core}", file=sys.stderr)
    sys.exit(1)
out = Path(os.environ["CAPTURE_JSON"])
out.write_text(json.dumps({"core": str(core), "args": args}), encoding="utf-8")
"""


class NativeCoreLaunchTests(unittest.TestCase):
    def test_host_core_extensions_and_paths(self) -> None:
        self.assertEqual(build_core.host_core_ext("Darwin"), ".dylib")
        self.assertEqual(build_core.host_core_ext("Linux"), ".so")

        self.assertEqual(
            build_core.host_core_lib("editor", system="Darwin"),
            Path("build/host-editor/libmalphas_core.dylib"),
        )
        self.assertEqual(
            build_core.host_core_lib("player", system="Darwin"),
            Path("build/host-player/libmalphas_core.dylib"),
        )
        self.assertEqual(
            build_core.host_core_lib("editor", system="Linux"),
            Path("build/host-editor/libmalphas_core.so"),
        )
        self.assertEqual(
            build_core.host_core_lib("player", system="Linux"),
            Path("build/host-player/libmalphas_core.so"),
        )
        with self.assertRaises(ValueError):
            build_core.host_core_lib("unknown", system="Darwin")

    def test_run_host_command_builder_and_arg_parsing(self) -> None:
        entry, rest = run_host.parse_launch_args(
            ["editor", "--shaders", "build/shaders", "--max-frames", "2"]
        )
        self.assertEqual(entry, "editor")
        self.assertEqual(rest, ["--shaders", "build/shaders", "--max-frames", "2"])

        entry, rest = run_host.parse_launch_args(["--entry", "player", "--", "--max-frames", "2"])
        self.assertEqual(entry, "player")
        self.assertEqual(rest, ["--max-frames", "2"])

        self.assertEqual(
            run_host.build_host_command("editor", ["--max-frames", "2"], system="Darwin"),
            [
                "./build/verify/pal_posix",
                "--core",
                "build/host-editor/libmalphas_core.dylib",
                "--max-frames",
                "2",
            ],
        )
        self.assertEqual(
            run_host.build_host_command("player", ["--max-frames", "2"], system="Darwin"),
            [
                "./build/verify/pal_posix",
                "--core",
                "build/host-player/libmalphas_core.dylib",
                "--max-frames",
                "2",
            ],
        )
        self.assertEqual(
            run_host.build_host_command("editor", ["--max-frames", "2"], system="Linux"),
            [
                "./build/verify/pal_posix",
                "--core",
                "build/host-editor/libmalphas_core.so",
                "--max-frames",
                "2",
            ],
        )
        self.assertEqual(
            run_host.build_host_command("player", ["--max-frames", "2"], system="Linux"),
            [
                "./build/verify/pal_posix",
                "--core",
                "build/host-player/libmalphas_core.so",
                "--max-frames",
                "2",
            ],
        )

    def test_project_editor_uses_native_core_suffix(self) -> None:
        darwin_cmd = project_editor.editor_command("Darwin")
        linux_cmd = project_editor.editor_command("Linux")
        self.assertIn("build/host-editor/libmalphas_core.dylib", darwin_cmd)
        self.assertIn("build/host-editor/libmalphas_core.so", linux_cmd)
        expected_ext = ".dylib" if platform.system() == "Darwin" else ".so"
        self.assertIn(f"build/host-editor/libmalphas_core{expected_ext}", project_editor.EDITOR)

    def test_darwin_project_launch(self) -> None:
        """The launcher and the host agree on the staged library, and the host gets no socket that macOS cannot create."""
        text = (ROOT / "pal" / "pal_project.h").read_text(encoding="utf-8")
        suffixes = re.findall(r'PAL_PROJECT_LIB_SUFFIX "(\.\w+)"', text)
        self.assertEqual(suffixes, [build_core.host_core_ext("Darwin"), build_core.host_core_ext("Linux")])

        with tempfile.TemporaryDirectory(prefix="malphas_darwin_") as td:
            stage, capture = Path(td), Path(td) / "args.json"
            (stage / "game_systems").mkdir()
            host = f"import json, sys; open({str(capture)!r}, 'w').write(json.dumps(sys.argv[1:])); sys.exit(7)"
            built = subprocess.CompletedProcess([], 0, "", "")
            with (
                mock.patch.object(platform, "system", return_value="Darwin"),
                mock.patch.object(project_editor, "EDITOR", [sys.executable, "-c", host]),
                mock.patch.object(project_editor, "build_project_systems", return_value=built) as compiler,
            ):
                self.assertEqual(project_editor.run_editor(Path("My Game"), stage, None), 7)
            compiler.assert_called_once_with(stage, stage / "systems-1.dylib")
            self.assertEqual(json.loads(capture.read_text(encoding="utf-8")),
                             ["--project", "My Game", "--systems-stage", str(stage)])

    def test_project_editor_resolves_paths_from_the_folder_of_the_caller(self) -> None:
        with tempfile.TemporaryDirectory(prefix="malphas_paths_") as td:
            stage, capture = Path(td), Path(td) / "args.json"
            (stage / "game_systems").mkdir()
            host = f"import json, sys; open({str(capture)!r}, 'w').write(json.dumps(sys.argv[5:]))"
            words = ["--core", "my.so", "--shaders", "spv", "--resource-dir", "data", "--pak", "@builtin", "--width", "640"]
            with (
                mock.patch.object(platform, "system", return_value="Darwin"),
                mock.patch.object(project_editor, "EDITOR", [sys.executable, "-c", host]),
                mock.patch.object(project_editor, "build_project_systems",
                                  return_value=subprocess.CompletedProcess([], 0, "", "")),
            ):
                self.assertEqual(project_editor.run_editor(Path("My Game"), stage, None, words), 0)
            here = Path.cwd()
            self.assertEqual(json.loads(capture.read_text(encoding="utf-8")), [
                "--core", str(here / "my.so"), "--shaders", str(here / "spv"), "--resource-dir", str(here / "data"),
                "--pak", "@builtin", "--width", "640"])

    def test_pixi_tasks_do_not_hardcode_linux_core_so(self) -> None:
        with (ROOT / "pixi.toml").open("rb") as fh:
            manifest = tomllib.load(fh)
        tasks = manifest["tasks"]
        for name, entry in (("run-editor", "editor"), ("run-player", "player")):
            cmd = tasks[name]["cmd"]
            self.assertNotIn("libmalphas_core.so", cmd, f"{name} must not hardcode .so")
            self.assertIn(f"scripts/run_host.py {entry}", cmd)

    def test_clean_darwin_and_linux_layouts_resolve_only_native_libs(self) -> None:
        for system, ext, forbidden_ext in (("Darwin", ".dylib", ".so"), ("Linux", ".so", ".dylib")):
            with tempfile.TemporaryDirectory(prefix=f"malphas_{system.lower()}_") as td:
                root = Path(td)
                pal = root / "build" / "verify" / "pal_posix"
                pal.parent.mkdir(parents=True)
                pal.write_text(FAKE_PAL, encoding="utf-8")
                pal.chmod(0o755)
                for entry in ("editor", "player"):
                    lib = root / "build" / f"host-{entry}" / f"libmalphas_core{ext}"
                    lib.parent.mkdir(parents=True)
                    lib.write_bytes(b"stub")
                    self.assertFalse((lib.parent / f"libmalphas_core{forbidden_ext}").exists())

                    capture = root / f"{entry}.json"
                    cmd = run_host.build_host_command(
                        entry,
                        ["--shaders", "build/shaders", "--max-frames", "2"],
                        system=system,
                        root=root,
                    )
                    res = subprocess.run(
                        cmd,
                        cwd=root,
                        env={**os.environ, "CAPTURE_JSON": str(capture)},
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    self.assertEqual(res.returncode, 0, res.stderr)
                    recorded = json.loads(capture.read_text(encoding="utf-8"))
                    self.assertTrue(
                        recorded["core"].endswith(f"build/host-{entry}/libmalphas_core{ext}"),
                        recorded["core"],
                    )
                    self.assertIn("--max-frames", recorded["args"])

    @unittest.skipUnless(platform.system() == "Linux", "Linux host smoke check")
    def test_linux_two_frame_smoke_if_built(self) -> None:
        pal = ROOT / "build" / "verify" / "pal_posix"
        shaders = ROOT / "build" / "shaders"
        editor_lib = build_core.host_core_lib("editor", system="Linux", root=ROOT)
        player_lib = build_core.host_core_lib("player", system="Linux", root=ROOT)
        if not (pal.is_file() and shaders.is_dir() and editor_lib.is_file() and player_lib.is_file()):
            self.skipTest("Linux host editor/player/shaders not built in this checkout")

        self.assertFalse(build_core.host_core_lib("editor", system="Darwin", root=ROOT).exists())
        self.assertFalse(build_core.host_core_lib("player", system="Darwin", root=ROOT).exists())

        probe = subprocess.run([str(pal), "--headless-check"], cwd=ROOT, capture_output=True, text=True, check=True)
        if "VK_RC=0" not in probe.stdout:
            # No Vulkan ICD available in this environment; still verify Player launch via run_host.py.
            res = subprocess.run(
                [sys.executable, "scripts/run_host.py", "player", "--check-player"],
                cwd=ROOT,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("PASS PLAYER", res.stdout)
            return

        pak = ROOT / "build" / "assets" / "showcase.mpak"
        pak_arg = str(pak) if pak.is_file() else "@builtin"
        for entry in ("editor", "player"):
            res = subprocess.run(
                [
                    sys.executable,
                    "scripts/run_host.py",
                    entry,
                    "--shaders",
                    "build/shaders",
                    "--pak",
                    pak_arg,
                    "--headless-render",
                    "--max-frames",
                    "2",
                ],
                cwd=ROOT,
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertIn("rendered_frames=2", res.stdout)


if __name__ == "__main__":
    unittest.main()
