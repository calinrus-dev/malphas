"""Contract tests for the complete Win64 Player ZIP archive gate (#225)."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import build_shaders  # noqa: E402
import package_dist  # noqa: E402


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
