"""End-to-end tests for scripts/pack_project.py across debug and release profiles."""

from __future__ import annotations

import hashlib
import json
import os
import platform
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS_DIR = ROOT / "scripts"
sys.path.insert(0, str(SCRIPTS_DIR))

import new_project  # noqa: E402
import pack_project  # noqa: E402


def _lib_ext() -> str:
    return ".dylib" if platform.system().lower() == "darwin" else ".so"


def _build_stub_shared_lib(out_path: Path, symbol_name: str) -> None:
    """Compiles a minimal real shared library so llvm-nm symbol gates run authentically."""
    cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
    if not cc:
        out_path.write_bytes(b"\x7fELFstub")
        return
    src = f"int {symbol_name}(void) {{ return 42; }}\n"
    res = subprocess.run(
        [cc, "-shared", "-fPIC", "-x", "c", "-", "-o", str(out_path)],
        input=src,
        text=True,
        capture_output=True,
        check=False,
    )
    if res.returncode != 0:
        raise RuntimeError(f"Failed compiling test shared library: {res.stderr}")


def _make_fake_build_dir(base: Path, *, player_symbol: str = "malphas_player_tick_stub") -> Path:
    build_dir = base / "build"
    (build_dir / "verify").mkdir(parents=True, exist_ok=True)
    (build_dir / "host-player").mkdir(parents=True, exist_ok=True)
    (build_dir / "shaders").mkdir(parents=True, exist_ok=True)

    pal = build_dir / "verify" / "pal_posix"
    pal.write_text("#!/usr/bin/env sh\necho 'PASS PLAYER | init tick shutdown'\n", encoding="utf-8")
    pal.chmod(0o755)

    player_lib = build_dir / "host-player" / f"libmalphas_core{_lib_ext()}"
    _build_stub_shared_lib(player_lib, player_symbol)

    # Emit minimal non-empty SPIR-V shader files (SPIR-V little-endian magic 0x07230203).
    spv_magic = b"\x03\x02\x23\x07" + b"\x00" * 28
    for i in range(4):
        (build_dir / "shaders" / f"pass_{i:02d}.spv").write_bytes(spv_magic)
    return build_dir


class TestPackProject(unittest.TestCase):
    def setUp(self) -> None:
        td = tempfile.TemporaryDirectory(prefix="malphas_test_pack_")
        self.addCleanup(td.cleanup)
        self.tmp = Path(td.name)
        self.project_dir = self.tmp / "sample_game"
        new_project.create_project(self.project_dir)
        # Add representative loose project assets to verify debug loose copy vs release .mpak packing.
        (self.project_dir / "assets" / "level_config.json").write_text(
            '{"gravity": -9.81, "spawn": [0, 1, 0]}\n', encoding="utf-8"
        )
        (self.project_dir / "assets" / "textures").mkdir(parents=True, exist_ok=True)
        (self.project_dir / "assets" / "textures" / "albedo.mtex").write_bytes(b"MTEX0001" + b"\xAB" * 512)
        self.build_dir = _make_fake_build_dir(self.tmp)

    def _run_cli(self, *args: str) -> subprocess.CompletedProcess[str]:
        cmd = [sys.executable, str(SCRIPTS_DIR / "pack_project.py"), *args]
        return subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True, check=False)

    def _assert_sha256sums_valid(self, out_dir: Path) -> dict[str, str]:
        sums_path = out_dir / "SHA256SUMS"
        self.assertTrue(sums_path.is_file())
        entries: dict[str, str] = {}
        for line in sums_path.read_text(encoding="utf-8").splitlines():
            digest, rel = line.split("  ", 1)
            self.assertNotIn("editor", rel.lower())
            self.assertNotIn("workbench", rel.lower())
            target = out_dir / rel
            self.assertTrue(target.is_file(), f"Missing file in SHA256SUMS: {rel}")
            actual = hashlib.sha256(target.read_bytes()).hexdigest()
            self.assertEqual(actual, digest, f"SHA256 mismatch for {rel}")
            entries[rel] = digest
        return entries

    def test_debug_profile_end_to_end(self) -> None:
        out_dir = self.tmp / "out-debug"
        res = self._run_cli(
            str(self.project_dir),
            "--profile",
            "debug",
            "--out",
            str(out_dir),
            "--build-dir",
            str(self.build_dir),
            "--skip-systems-build",
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("PASS PACK PROJECT | profile=debug", res.stdout)

        # Debug profile keeps loose assets on disk.
        self.assertTrue((out_dir / "share" / "malphas" / "project" / "malphas.project").is_file())
        self.assertTrue((out_dir / "share" / "malphas" / "project" / "main.mscene").is_file())
        self.assertTrue((out_dir / "share" / "malphas" / "project" / "assets" / "level_config.json").is_file())
        self.assertTrue((out_dir / "share" / "malphas" / "project" / "assets" / "textures" / "albedo.mtex").is_file())
        self.assertFalse((out_dir / "share" / "malphas" / "assets" / "project.mpak.zst").exists())

        manifest_txt = (out_dir / "MANIFEST.txt").read_text(encoding="utf-8")
        self.assertIn("profile=debug", manifest_txt)
        self.assertIn("asset_mode=loose", manifest_txt)
        self.assertIn("opt_level=O1", manifest_txt)
        self.assertIn("editor_bytes=0", manifest_txt)

        manifest = json.loads((out_dir / "manifest.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["profile"], "debug")
        self.assertEqual(manifest["asset_mode"], "loose")
        self.assertEqual(manifest["opt_level"], "O1")
        self.assertEqual(manifest["editor_bytes"], 0)
        self.assertEqual(manifest["shader_count"], 4)
        self.assertTrue(len(manifest["git_sha"]) >= 4)
        self.assertEqual(len(manifest["sha256"]), 64)
        self.assertGreater(len(manifest["files"]), 5)

        sums = self._assert_sha256sums_valid(out_dir)
        self.assertIn("manifest.json", sums)
        self.assertIn("MANIFEST.txt", sums)

    def test_release_profile_end_to_end_with_mpak(self) -> None:
        out_dir = self.tmp / "out-release"
        res = self._run_cli(
            str(self.project_dir),
            "--profile",
            "release",
            "--out",
            str(out_dir),
            "--build-dir",
            str(self.build_dir),
            "--skip-systems-build",
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("PASS PACK PROJECT | profile=release", res.stdout)

        # Release profile packs assets into compressed .mpak.zst rather than loose assets directory.
        mpak_zst = out_dir / "share" / "malphas" / "assets" / "project.mpak.zst"
        self.assertTrue(mpak_zst.is_file())
        self.assertGreater(mpak_zst.stat().st_size, 0)
        self.assertFalse((out_dir / "share" / "malphas" / "project" / "assets").exists())

        manifest_txt = (out_dir / "MANIFEST.txt").read_text(encoding="utf-8")
        self.assertIn("profile=release", manifest_txt)
        self.assertIn("asset_mode=mpak", manifest_txt)
        self.assertIn("opt_level=O3", manifest_txt)
        self.assertIn("editor_bytes=0", manifest_txt)
        self.assertIn("project.mpak.zst", manifest_txt)

        manifest = json.loads((out_dir / "manifest.json").read_text(encoding="utf-8"))
        self.assertEqual(manifest["profile"], "release")
        self.assertEqual(manifest["asset_mode"], "mpak")
        self.assertEqual(manifest["opt_level"], "O3")
        self.assertEqual(manifest["editor_bytes"], 0)
        self.assertEqual(manifest["mpak_entries"], 4)  # malphas.project + main.mscene + 2 assets
        self.assertEqual(len(manifest["mpak_raw_sha256"]), 64)
        self.assertEqual(len(manifest["sha256"]), 64)

        sums = self._assert_sha256sums_valid(out_dir)
        self.assertIn("share/malphas/assets/project.mpak.zst", sums)
        self.assertIn(f"lib/libmalphas_player{_lib_ext()}", sums)

        # Tampering with a file must fail verify_packed_bundle.
        mpak_zst.write_bytes(mpak_zst.read_bytes() + b"\x00")
        with self.assertRaisesRegex(RuntimeError, "SHA256 mismatch"):
            pack_project.verify_packed_bundle(out_dir)

    def test_missing_inputs_fail_cleanly(self) -> None:
        # 1. Missing project directory.
        res = self._run_cli(
            str(self.tmp / "nonexistent_proj"),
            "--profile",
            "release",
            "--out",
            str(self.tmp / "out-missing"),
            "--build-dir",
            str(self.build_dir),
            "--skip-systems-build",
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("does not exist", res.stderr)

        # 2. Missing malphas.project file.
        empty_proj = self.tmp / "empty_proj"
        empty_proj.mkdir()
        res2 = self._run_cli(
            str(empty_proj),
            "--profile",
            "debug",
            "--out",
            str(self.tmp / "out-no-manifest"),
            "--build-dir",
            str(self.build_dir),
            "--skip-systems-build",
        )
        self.assertNotEqual(res2.returncode, 0)
        self.assertIn("malphas.project", res2.stderr)

        # 3. Missing declared scene file.
        broken_proj = self.tmp / "broken_scene_proj"
        new_project.create_project(broken_proj)
        (broken_proj / "main.mscene").unlink()
        res3 = self._run_cli(
            str(broken_proj),
            "--profile",
            "release",
            "--out",
            str(self.tmp / "out-no-scene"),
            "--build-dir",
            str(self.build_dir),
            "--skip-systems-build",
        )
        self.assertNotEqual(res3.returncode, 0)
        self.assertIn("main.mscene", res3.stderr)

        # 4. Missing shaders directory / empty shaders.
        no_shader_build = _make_fake_build_dir(self.tmp / "no_shaders")
        for spv in (no_shader_build / "shaders").glob("*.spv"):
            spv.unlink()
        res4 = self._run_cli(
            str(self.project_dir),
            "--profile",
            "release",
            "--out",
            str(self.tmp / "out-no-shaders"),
            "--build-dir",
            str(no_shader_build),
            "--skip-systems-build",
        )
        self.assertNotEqual(res4.returncode, 0)
        self.assertIn("shaders", res4.stderr.lower())

    def test_zero_editor_leakage_gate(self) -> None:
        # 1. Editor filename inside project assets must be rejected.
        leak_proj = self.tmp / "leak_asset_proj"
        new_project.create_project(leak_proj)
        (leak_proj / "assets" / "workbench_panel.json").write_text("{}\n", encoding="utf-8")
        res_file = self._run_cli(
            str(leak_proj),
            "--profile",
            "release",
            "--out",
            str(self.tmp / "out-leak-file"),
            "--build-dir",
            str(self.build_dir),
            "--skip-systems-build",
        )
        self.assertNotEqual(res_file.returncode, 0)
        self.assertIn("Editor artifact leaked", res_file.stderr)

        # 2. Editor symbol in libmalphas_core must be rejected when llvm-nm is available.
        if shutil.which("llvm-nm") and (shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")):
            leak_build = _make_fake_build_dir(
                self.tmp / "leak_sym",
                player_symbol="malphas_workbench_inspector_draw",
            )
            res_sym = self._run_cli(
                str(self.project_dir),
                "--profile",
                "release",
                "--out",
                str(self.tmp / "out-leak-sym"),
                "--build-dir",
                str(leak_build),
                "--skip-systems-build",
            )
            self.assertNotEqual(res_sym.returncode, 0)
            self.assertIn("Editor symbol leaked", res_sym.stderr)


if __name__ == "__main__":
    unittest.main()
