"""Contract tests for the complete Win64 Player ZIP archive gate (#225)."""

from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import build_shaders  # noqa: E402
import new_project  # noqa: E402
import pack_project  # noqa: E402
import package_dist  # noqa: E402

ATLAS = ROOT / "deps" / "stolas" / "assets" / "ui_atlas.mui"  # Contribution checks run without the submodules.


def _stage_complete_win64_inputs(root: Path) -> None:
    """Populates a minimal complete staging tree for build_win64_player_zip."""
    (root / "build" / "verify").mkdir(parents=True, exist_ok=True)
    (root / "build" / "win64-player").mkdir(parents=True, exist_ok=True)
    (root / "build" / "shaders").mkdir(parents=True, exist_ok=True)
    (root / "build" / "assets").mkdir(parents=True, exist_ok=True)

    (root / "build" / "verify" / "pal_win32.exe").write_bytes(b"MZ-pal-win32-stub")
    (root / "build" / "win64-player" / "malphas_core.dll").write_bytes(b"MZ-player-core-stub")
    (root / "build" / "assets" / "showcase.mpak").write_bytes(b"MPAK-showcase-stub")
    for _, _, _, out_name, _, _ in build_shaders.TARGETS:
        (root / "build" / "shaders" / out_name).write_bytes(b"\x03\x02\x23\x07spv-stub")


class Win64ZipPackagingTest(unittest.TestCase):
    def test_complete_staging_produces_verified_zip_and_clean_launcher(self) -> None:
        with tempfile.TemporaryDirectory(prefix="malphas_win64_ok_") as td:
            root = Path(td)
            _stage_complete_win64_inputs(root)
            zip_path = package_dist.build_win64_player_zip(root=root, verify_runtime=False)
            self.assertTrue(zip_path.is_file())

            with zipfile.ZipFile(zip_path, "r") as zf:
                names = set(zf.namelist())
                prefix = f"malphas-player-{package_dist.ENGINE_VERSION}-win64-x86_64"
                self.assertIn(f"{prefix}/pal_win32.exe", names)
                self.assertIn(f"{prefix}/malphas_core.dll", names)
                self.assertIn(f"{prefix}/assets/showcase.mpak", names)
                self.assertIn(f"{prefix}/assets/acoustics/phoenix_fem_modal_72.bin", names)
                self.assertIn(f"{prefix}/assets/acoustics/phoenix_early_reflections.bin", names)
                sums = zf.read(f"{prefix}/SHA256SUMS").decode("utf-8").splitlines()
                tables = json.loads(zf.read(f"{prefix}/assets/luts/sampling_energy_manifest.json"))["assets"]
                for name, table in tables.items():
                    self.assertIn(f"{table['sha256']}  assets/luts/{name}", sums)
                if ATLAS.is_file():
                    self.assertIn(f"{hashlib.sha256(ATLAS.read_bytes()).hexdigest()}  assets/ui_atlas.mui", sums)
                    self.assertIn(f"{prefix}/THIRD_PARTY_NOTICES.md", names)
                self.assertIn(f"{prefix}/shaders/visibility_resolve.frag.spv", names)
                self.assertIn(f"{prefix}/SHA256SUMS", names)

                manifest = json.loads(zf.read(f"{prefix}/manifest.json").decode("utf-8"))
                self.assertTrue(manifest["includes_core_dll"])
                self.assertTrue(manifest["includes_showcase_mpak"])
                self.assertEqual(manifest["shader_count"], len(build_shaders.TARGETS))
                self.assertEqual(manifest["editor_bytes"], 0)

                bat = zf.read(f"{prefix}/run-player.bat").decode("utf-8")
                self.assertIn('"%~dp0pal_win32.exe"', bat)
                self.assertIn('--core "%~dp0malphas_core.dll"', bat)
                self.assertIn('--shaders "%~dp0shaders"', bat)
                self.assertIn('--pak "%~dp0assets\\showcase.mpak"', bat)
                self.assertIn('--resource-dir "%~dp0."', bat)
                self.assertIn("%*", bat)
                self.assertIn("exit /b %ERRORLEVEL%", bat)
                # Launcher must not cd into %~dp0 so relative --screenshot paths stay in caller CWD.
                self.assertNotIn("cd /d", bat.lower())

    def test_file_times_do_not_change_the_zip_bytes(self) -> None:
        archives = []
        with tempfile.TemporaryDirectory(prefix="malphas_win64_repro_") as td:
            for stamp in (1_000_000_000, 1_500_000_000):
                root = Path(td) / str(stamp)
                _stage_complete_win64_inputs(root)
                for path in (root / "build").rglob("*"):
                    os.utime(path, (stamp, stamp))
                archives.append(package_dist.build_win64_player_zip(root=root, verify_runtime=False).read_bytes())
        self.assertEqual(*archives)

    def test_missing_required_staging_inputs_fail_naming_each_file(self) -> None:
        cases = (
            ("malphas_core.dll", Path("build/win64-player/malphas_core.dll")),
            ("visibility_resolve.frag.spv", Path("build/shaders/visibility_resolve.frag.spv")),
            ("showcase.mpak", Path("build/assets/showcase.mpak")),
            ("pal_win32.exe", Path("build/verify/pal_win32.exe")),
        )
        for expected_name, rel_path in cases:
            with self.subTest(missing=expected_name):
                with tempfile.TemporaryDirectory(prefix="malphas_win64_missing_") as td:
                    root = Path(td)
                    _stage_complete_win64_inputs(root)
                    (root / rel_path).unlink()
                    with self.assertRaises(RuntimeError) as ctx:
                        package_dist.build_win64_player_zip(root=root, verify_runtime=False)
                    self.assertIn(expected_name, str(ctx.exception))

    def test_empty_required_staging_inputs_fail_naming_each_file(self) -> None:
        cases = (
            ("malphas_core.dll", Path("build/win64-player/malphas_core.dll")),
            ("visibility_resolve.frag.spv", Path("build/shaders/visibility_resolve.frag.spv")),
            ("showcase.mpak", Path("build/assets/showcase.mpak")),
        )
        for expected_name, rel_path in cases:
            with self.subTest(empty=expected_name):
                with tempfile.TemporaryDirectory(prefix="malphas_win64_empty_") as td:
                    root = Path(td)
                    _stage_complete_win64_inputs(root)
                    (root / rel_path).write_bytes(b"")
                    with self.assertRaises(RuntimeError) as ctx:
                        package_dist.build_win64_player_zip(root=root, verify_runtime=False)
                    self.assertIn(expected_name, str(ctx.exception))

    def test_ppm_image_verifier_accepts_nonuniform_and_rejects_uniform_or_wrong_size(self) -> None:
        with tempfile.TemporaryDirectory(prefix="malphas_ppm_") as td:
            tmp = Path(td)
            good = tmp / "good.ppm"
            pixels = bytearray(4 * 2 * 3)
            pixels[0:3] = b"\x10\x20\x30"
            pixels[3:6] = b"\x40\x50\x60"
            good.write_bytes(b"P6\n# rendered\n4 2\n255\n" + bytes(pixels))
            package_dist._verify_ppm_image(good, 4, 2)

            flat = tmp / "flat.ppm"
            flat.write_bytes(b"P6\n4 2\n255\n" + (b"\x11\x22\x33" * 8))
            with self.assertRaises(RuntimeError) as ctx_flat:
                package_dist._verify_ppm_image(flat, 4, 2)
            self.assertIn("uniform", str(ctx_flat.exception))

            wrong_size = tmp / "wrong.ppm"
            wrong_size.write_bytes(b"P6\n2 2\n255\n" + b"\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a\x0b\x0c")
            with self.assertRaises(RuntimeError):
                package_dist._verify_ppm_image(wrong_size, 4, 2)

    def test_ci_workflow_wires_win64_staging_inputs_to_windows_job(self) -> None:
        ci_text = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        self.assertIn("name: win64-player-inputs", ci_text)
        self.assertIn("build/win64-player/malphas_core.dll", ci_text)
        self.assertIn("build/shaders/*.spv", ci_text)
        self.assertIn("build/assets/showcase.mpak", ci_text)
        self.assertIn("needs: [contributions, verify-mojo-shaders-and-dist]", ci_text)
        self.assertIn("test_win64_zip.py", ci_text)


class Win64ProjectBundleTest(unittest.TestCase):
    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory(prefix="malphas_win64_pack_")
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        _stage_complete_win64_inputs(self.tmp)
        self.build = self.tmp / "build"
        self.project = self.tmp / "game"
        new_project.create_project(self.project)
        manifest = self.project / "malphas.project"
        manifest.write_bytes(manifest.read_bytes() + b"pak=level\n")
        (self.project / "assets").mkdir(exist_ok=True)
        (self.project / "assets" / "level.mpak").write_bytes(b"MPAK0001 level")
        (self.project / "assets" / "rules.json").write_text("{}", encoding="utf-8")
        self.out = self.tmp / "out"

    def _pack(self, profile: str = "release", **options: object) -> dict[str, object]:
        options = {"build_dir": self.build, "skip_systems_build": True, "target": "win64", **options}
        return pack_project.pack_project(self.project, profile, self.out, **options)

    def _files(self) -> set[str]:
        return {path.relative_to(self.out).as_posix() for path in self.out.rglob("*") if path.is_file()}

    def test_bundle_holds_the_windows_player_and_a_launcher_for_the_project(self) -> None:
        def systems(_stage: Path, out_lib: Path, _opt: str, target: str) -> subprocess.CompletedProcess[str]:
            self.assertEqual((target, out_lib.suffix), ("win64", ".dll"))
            for path in (out_lib, out_lib.with_suffix(".obj")):
                path.write_bytes(b"MZ-systems-stub")
            return subprocess.CompletedProcess([], 0, "", "")

        (self.build / "win64-player" / "malphas_core.obj").write_bytes(b"obj-stub")
        for profile in pack_project.PROFILES:
            with self.subTest(profile=profile), patch.object(pack_project, "build_project_systems", systems), \
                    patch.object(pack_project, "_assert_zero_editor_symbols") as symbols:
                manifest = self._pack(profile, skip_systems_build=False)
                self.assertLessEqual({"systems.obj", "malphas_core.obj"}, {call.args[0].name for call in symbols.call_args_list})
                self.assertEqual(manifest["platform"], "win64-x86_64")
                files = self._files()
                self.assertLessEqual({
                    "bin/malphas-project-player.bat", "libexec/pal_win32.exe", "lib/libmalphas_player.dll",
                    "lib/libmalphas_project_systems.dll", "share/malphas/project/main.mscene",
                    "share/malphas/project/assets/level.mpak", "share/malphas/shaders/visibility_resolve.frag.spv",
                    "share/malphas/assets/acoustics/phoenix_fem_modal_72.bin",
                }, files)
                for name in ("assets/ui_atlas.mui", "THIRD_PARTY_NOTICES.md"):
                    self.assertEqual(f"share/malphas/{name}" in files, ATLAS.is_file())
                self.assertFalse([name for name in files if name.endswith((".so", ".dylib", "/malphas_pal"))])

                raw = (self.out / "bin" / "malphas-project-player.bat").read_bytes()
                self.assertEqual(raw.count(b"\n"), raw.count(b"\r\n"))
                # Every path in the launcher must name something that the bundle holds.
                words = re.findall(r'(?:(--[a-z-]+) )?"%~dp0\.\.\\([^"]+)"', raw.decode("ascii"))
                self.assertEqual([option for option, _ in words], [
                    "", "--core", "--shaders", "--project", "--systems-lib", "--pak", "--resource-dir"])
                for option, path in words:
                    self.assertTrue((self.out / path.replace("\\", "/")).exists(), (option, path))
                saves = rb"%LOCALAPPDATA%\malphas\game\saves"
                self.assertIn(b'if not defined MALPHAS_SAVE_DIR set "MALPHAS_SAVE_DIR=' + saves + b'"\r\n', raw)
                self.assertIn(b"--width 1280 --height 720 %*\r\nexit /b %ERRORLEVEL%", raw)

    def test_launcher_creates_a_save_folder_that_cmd_does_not_expand(self) -> None:
        self.project = self.project.rename(self.tmp / "50%_ñ&co")
        self._pack()
        raw = (self.out / "bin" / "malphas-project-player.bat").read_bytes()
        saves = rb"%LOCALAPPDATA%\malphas\50_25_5F_C3_B1_26co\saves"
        self.assertIn(b'\r\nif not defined MALPHAS_SAVE_DIR mkdir "' + saves + b'" 2>nul\r\n', raw)

    def test_failures_keep_the_earlier_bundle(self) -> None:
        self._pack()
        before = {name: (self.out / name).read_bytes() for name in self._files()}

        def broken(*_args: object) -> subprocess.CompletedProcess[str]:
            return subprocess.CompletedProcess([], 1, "", "error: broken")

        with patch.object(pack_project, "build_project_systems", broken), self.assertRaisesRegex(RuntimeError, "broken"):
            self._pack(skip_systems_build=False)
        core = self.build / "win64-player" / "malphas_core.dll"
        core.write_bytes(b"MZ /src/runtime/workbench/state.mojo")
        with self.assertRaisesRegex(RuntimeError, "Editor code leaked"):
            self._pack()
        core.write_bytes(b"MZ-player-core-stub")
        (self.build / "verify" / "pal_win32.exe").unlink()
        with self.assertRaisesRegex(FileNotFoundError, "pal_win32.exe"):
            self._pack()
        self.assertEqual({name: (self.out / name).read_bytes() for name in self._files()}, before)

    def test_release_packs_with_its_cross_compiled_player(self) -> None:
        share = self.tmp / "release" / "share" / "malphas"
        (share / "cross").mkdir(parents=True)
        (self.build / "shaders").rename(share / "shaders")
        (self.build / "win64-player" / "malphas_core.dll").rename(share / "cross" / "malphas_core_win64_player.dll")
        with patch.object(pack_project, "ROOT", share), \
                patch.object(pack_project, "release_root", lambda: self.tmp / "release"), \
                patch.object(pack_project, "release_manifest", lambda: {"git_sha": "abc1234"}):
            with self.assertRaisesRegex(FileNotFoundError, "cross.pal_win32.exe.*malphas-player-.*-win64-x86_64.zip.*--build-dir"):
                self._pack(build_dir=None)
            (self.build / "verify" / "pal_win32.exe").rename(share / "cross" / "pal_win32.exe")
            self.assertEqual(self._pack(build_dir=None)["git_sha"], "abc1234")

    @unittest.skipUnless(os.name == "nt" and (ROOT / "build" / "verify" / "pal_win32.exe").is_file()
                         and (ROOT / "build" / "win64-player" / "malphas_core.dll").is_file(),
                         "needs Windows with the built PAL and the Win64 Player core")
    def test_launcher_starts_the_player_on_windows(self) -> None:
        self.out = self.tmp / "game żółć"
        self._pack(build_dir=ROOT / "build")
        result = subprocess.run(["cmd.exe", "/d", "/c", str(self.out / "bin" / "malphas-project-player.bat"), "--check-player"],
                                cwd=self.tmp, capture_output=True, text=True, timeout=60, check=False)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PASS PLAYER | init tick shutdown", result.stdout.splitlines())


@unittest.skipUnless(os.name == "nt", "needs Windows PowerShell and the registry")
class InstallScriptTest(unittest.TestCase):
    def _run(self, *args: object) -> subprocess.CompletedProcess[str]:
        cmd = ["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", str(ROOT / "scripts" / "install.ps1")]
        # Below PowerShell 7 this variable makes Windows PowerShell load that version's modules.
        env = {name: value for name, value in os.environ.items() if name != "PSMODULEPATH"}
        return subprocess.run([*cmd, *map(str, args)], env=env, capture_output=True, text=True, check=False)

    def setUp(self) -> None:
        tmp = tempfile.TemporaryDirectory(prefix="malphas_install_")
        self.addCleanup(tmp.cleanup)
        self.prefix = Path(tmp.name) / "app"
        self.zip = Path(tmp.name) / "bundle.zip"
        with zipfile.ZipFile(self.zip, "w") as zf:
            zf.writestr("malphas/pal_win32.exe", b"MZ-stub")

    def test_foreign_runtime_folder_survives(self) -> None:
        notes = self.prefix / "runtime" / "notes.txt"
        notes.parent.mkdir(parents=True)
        notes.write_text("keep")
        for args in (("-ZipPath", self.zip), ("-Uninstall",)):
            result = self._run("-Prefix", self.prefix, *args)
            self.assertNotEqual(result.returncode, 0, args)
            self.assertIn("notaMalphasinstallation", "".join(result.stderr.split()))  # PowerShell wraps its errors
            self.assertEqual(notes.read_text(), "keep")

    def test_user_path_keeps_variables_and_separators(self) -> None:
        import winreg

        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment", 0, winreg.KEY_ALL_ACCESS) as key:
            try:
                saved = winreg.QueryValueEx(key, "Path")
            except FileNotFoundError:
                saved = None
                self.addCleanup(self._delete_path)
            else:
                self.addCleanup(self._write_path, *saved)
            for before in (r"%USERPROFILE%\bin", r"%USERPROFILE%\bin;C:\tools"):
                self._write_path(before, winreg.REG_EXPAND_SZ)
                for _ in range(2):  # the second run replaces the first
                    result = self._run("-Prefix", self.prefix, "-ZipPath", self.zip, "-AddToPath")
                    self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(winreg.QueryValueEx(key, "Path"), (rf"{before};{self.prefix}\bin", winreg.REG_EXPAND_SZ))
                result = self._run("-Prefix", self.prefix, "-Uninstall")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(winreg.QueryValueEx(key, "Path"), (before, winreg.REG_EXPAND_SZ))
                self.assertFalse(self.prefix.exists())

    @staticmethod
    def _write_path(value: str, kind: int) -> None:
        import winreg

        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment", 0, winreg.KEY_SET_VALUE) as key:
            winreg.SetValueEx(key, "Path", 0, kind, value)

    @staticmethod
    def _delete_path() -> None:
        import winreg

        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment", 0, winreg.KEY_SET_VALUE) as key:
            winreg.DeleteValue(key, "Path")


if __name__ == "__main__":
    unittest.main()
