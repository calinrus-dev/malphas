"""End-to-end tests for scripts/pack_project.py across debug and release profiles."""

from __future__ import annotations

import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
SCRIPTS_DIR = ROOT / "scripts"
sys.path.insert(0, str(SCRIPTS_DIR))

import build_core  # noqa: E402
import new_project  # noqa: E402
import pack_project  # noqa: E402
import package_dist  # noqa: E402
import package_project_player  # noqa: E402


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
    pal.write_text("#!/usr/bin/env sh\nprintf '%s\\n' \"$@\"\n", encoding="utf-8")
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

    def _launch(self, launcher: Path, *args: str, path: str | None = None) -> dict[str, str]:
        """Runs a launcher through a relative link in a linked directory and returns the options the host stub got.

        By default PATH only has what a project launcher may use. The host keeps the last value of a repeated option.
        """
        base = Path(tempfile.mkdtemp(prefix="my links ", dir=self.tmp))
        links = base / "dot files" / "bin"
        links.mkdir(parents=True)
        (base / "bin").symlink_to(links)
        (links / "game").symlink_to(os.path.relpath(launcher, links))
        (base / "tools").mkdir()
        for tool in ("sh", "dirname", "readlink", "mkdir"):
            (base / "tools" / tool).symlink_to(shutil.which(tool))
        env = {"PATH": path or str(base / "tools"), "HOME": str(base)}
        res = subprocess.run([str(base / "bin" / "game"), *args], env=env, capture_output=True, text=True, check=False)
        self.assertEqual(res.returncode, 0, res.stderr)
        words = res.stdout.splitlines()
        return dict(zip(words[::2], words[1::2], strict=True))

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

    def test_release_keeps_the_files_that_the_player_opens_by_path(self) -> None:
        loose = self.project_dir / "assets" / "loose"
        loose.mkdir()
        for name in ("chair.glb", "door.wav", "steps.mpak"):
            (loose / name).write_bytes(name.encode())
        out_dir = self.tmp / "out-loose"
        manifest = pack_project.pack_project(
            self.project_dir, "release", out_dir, build_dir=self.build_dir, skip_systems_build=True)
        shipped = out_dir / "share" / "malphas" / "project" / "assets" / "loose"
        for name in ("chair.glb", "door.wav", "steps.mpak"):
            self.assertEqual((shipped / name).read_bytes(), name.encode())
        self.assertEqual(manifest["mpak_entries"], 4)  # As without them.

    def test_packed_game_starts_without_zstd_or_python(self) -> None:
        project = self.tmp / "my template"  # no assets and no `pak=`
        new_project.create_project(project)
        manifest = project / "malphas.project"
        manifest.write_bytes(manifest.read_bytes().replace(b"width=1280", b"width=1920"))
        for profile in pack_project.PROFILES:
            with self.subTest(profile=profile):
                out_dir = self.tmp / f"my {profile} game"
                pack_project.pack_project(project, profile, out_dir, build_dir=self.build_dir, skip_systems_build=True)
                self.assertEqual(list(out_dir.rglob("*.mpak*")), [])
                options = self._launch(out_dir / "bin" / "malphas-project-player", "--height", "600")
                self.assertEqual(options["--pak"], "@builtin")
                self.assertEqual((options["--width"], options["--height"]), ("1920", "600"))

    def test_launchers_choose_a_writable_save_folder_unless_the_caller_did(self) -> None:
        project = self.tmp / "my $game ñ"
        new_project.create_project(project)
        out_dir = self.tmp / "out-saves"
        (self.build_dir / "verify" / "pal_posix").write_text(
            "#!/usr/bin/env sh\nprintf '%s' \"${MALPHAS_SAVE_DIR-unset}\"\n", encoding="utf-8")
        pack_project.pack_project(project, "debug", out_dir, build_dir=self.build_dir, skip_systems_build=True)
        home = self.tmp / "my home"
        home.mkdir()
        blocked = self.tmp / "file"
        blocked.touch()
        data = home / ("Library/Application Support" if sys.platform == "darwin" else ".local/share")
        default = data / "malphas" / "my _24game _C3_B1" / "saves"
        xdg = self.tmp / "my data"
        in_xdg = default if sys.platform == "darwin" else xdg / default.relative_to(data)
        for env, expected in (
            ({"HOME": str(home)}, str(default)),
            ({"HOME": str(home), "MALPHAS_SAVE_DIR": ""}, str(default)),
            ({"HOME": str(home), "MALPHAS_SAVE_DIR": "/chosen"}, "/chosen"),
            ({"HOME": str(home), "MALPHAS_SAVE_DIR": "my saves"}, str(self.tmp.resolve() / "my saves")),
            ({"HOME": str(home), "XDG_DATA_HOME": str(xdg)}, str(in_xdg)),
            ({"HOME": str(home), "XDG_DATA_HOME": "my data"}, str(default)),
            ({"HOME": str(blocked), "XDG_DATA_HOME": ""}, str(blocked / default.relative_to(home))),
            ({}, "unset"),
        ):
            with self.subTest(env=env):
                res = subprocess.run([str(out_dir / "bin" / "malphas-project-player")],
                                     cwd=self.tmp, env={"PATH": os.environ["PATH"], **env}, capture_output=True, text=True,
                                     check=False)
                self.assertEqual((res.returncode, res.stdout), (0, expected), res.stderr)
        self.assertTrue(default.is_dir() and in_xdg.is_dir())

    def test_save_folder_names_are_distinct_and_valid_on_windows(self) -> None:
        for project, folder in (
            ("a b", "a b"), ("a$b", "a_24b"), ("a_24b", "a_5F24b"), ("con", "_63on"), ("LPT1.x", "_4CPT1.x"),
            ("console", "console"), ("com0", "com0"), ("game.", "game_2E"), ("n" * 64, "n" * 64),
        ):
            self.assertEqual(pack_project._save_name(project), folder)
        long_names = {pack_project._save_name("ñ" * 100 + end) for end in "ab"}
        self.assertEqual([len(name) for name in long_names], [64, 64])

    def _assert_engine_assets(self, bundle: Path) -> None:
        sums = self._assert_sha256sums_valid(bundle)
        names = ["acoustics/phoenix_fem_modal_72.bin", "acoustics/phoenix_early_reflections.bin"]
        names += [f"luts/{table.name}" for table in (ROOT / "assets" / "luts").iterdir()]
        for name in names:
            digest = hashlib.sha256((ROOT / "assets" / name).read_bytes()).hexdigest()
            self.assertEqual(sums.get(f"share/malphas/assets/{name}"), digest, name)
        atlas = hashlib.sha256((ROOT / "deps" / "stolas" / "assets" / "ui_atlas.mui").read_bytes()).hexdigest()
        self.assertEqual(sums.get("share/malphas/assets/ui_atlas.mui"), atlas)
        self.assertIn("share/malphas/THIRD_PARTY_NOTICES.md", sums)
        notices = (bundle / "share" / "malphas" / "THIRD_PARTY_NOTICES.md").read_text(encoding="utf-8")
        for text in ("Fira Sans Medium", "The Mozilla Foundation and Telefonica S.A.", "SIL OPEN FONT LICENSE Version 1.1",
                     "PERMISSION & CONDITIONS", "DISCLAIMER"):
            self.assertIn(text, notices)

    def test_packers_ship_engine_assets_and_the_named_scene_pack(self) -> None:
        manifest = self.project_dir / "malphas.project"
        manifest.write_bytes(manifest.read_bytes().replace(b"assets=assets", b"assets=content") + b"pak=level\n")
        (self.project_dir / "assets").rename(self.project_dir / "content")
        with self.assertRaisesRegex(FileNotFoundError, "level.mpak"):
            pack_project.validate_project(self.project_dir)
        (self.project_dir / "content" / "level.mpak").write_bytes(b"MPAK0001 level")

        def check(bundle: Path) -> None:
            self._assert_engine_assets(bundle)
            packed = Path(self._launch(bundle / "bin" / "malphas-project-player")["--pak"])
            self.assertEqual(packed, bundle.resolve() / "share" / "malphas" / "project" / "content" / "level.mpak")
            self.assertEqual(packed.read_bytes(), b"MPAK0001 level")

        for profile in pack_project.PROFILES:
            with self.subTest(profile=profile):
                out_dir = self.tmp / f"pak-{profile}"
                pack_project.pack_project(
                    self.project_dir, profile, out_dir, build_dir=self.build_dir, skip_systems_build=True)
                check(out_dir)

        def fake_systems(_stage: Path, out_lib: Path) -> subprocess.CompletedProcess[str]:
            _build_stub_shared_lib(out_lib, "malphas_systems_stub")
            return subprocess.CompletedProcess([], 0, "", "")

        import build_shaders

        for target in build_shaders.TARGETS:
            (self.build_dir / "shaders" / target[3]).write_bytes(b"\x03\x02\x23\x07")
        (self.build_dir / "shaders" / "guide_probe.comp.spv").write_bytes(b"\x03\x02\x23\x07")
        with self.subTest(packer="project-player"), \
                patch.object(package_project_player, "ROOT", self.tmp), \
                patch.object(package_project_player, "build_project_systems", fake_systems):
            bundle = package_project_player.build_project_player_bundle(self.project_dir, self.tmp / "player")
            check(bundle)
            self.assertFalse((bundle / "share" / "malphas" / "shaders" / "guide_probe.comp.spv").exists())

        def broken_systems(_stage: Path, _out_lib: Path) -> subprocess.CompletedProcess[str]:
            return subprocess.CompletedProcess([], 1, "", "broken")

        with self.subTest(packer="project-player, systems that do not compile"), \
                patch.object(package_project_player, "ROOT", self.tmp), \
                patch.object(package_project_player, "build_project_systems", broken_systems):
            with self.assertRaisesRegex(RuntimeError, "broken"):
                package_project_player.build_project_player_bundle(self.project_dir, self.tmp / "player")
            check(self.tmp / "player")  # the earlier bundle is still whole

        with self.subTest(packer="dist-player"), \
                patch.object(package_dist, "ROOT", self.tmp), \
                patch.object(package_dist, "DIST_DIR", self.tmp / "dist"):
            (self.build_dir / "assets").mkdir()
            (self.build_dir / "assets" / "showcase.mpak").write_bytes(b"MPAK0001 showcase")
            bundle = package_dist.build_player_shipping_bundle()[0]
            self._assert_engine_assets(bundle)
            options = self._launch(bundle / "bin" / "malphas-player", path=os.environ["PATH"])
            self.assertEqual(Path(options["--pak"]).read_bytes(), b"MPAK0001 showcase")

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

    def test_assets_that_link_outside_the_project_are_refused(self) -> None:
        private = self.tmp / "private.txt"
        private.write_text("not for the game", encoding="utf-8")
        assets = self.project_dir / "assets"
        (assets / "again.json").symlink_to(assets / "level_config.json")
        for profile in ("debug", "release"):
            pack = (str(self.project_dir), "--profile", profile, "--build-dir", str(self.build_dir), "--skip-systems-build")
            inside = self._run_cli(*pack, "--out", str(self.tmp / f"out-inside-{profile}"))
            self.assertEqual(inside.returncode, 0, msg=inside.stderr)
            (assets / "notes.txt").symlink_to(private)
            outside = self._run_cli(*pack, "--out", str(self.tmp / f"out-outside-{profile}"))
            self.assertNotEqual(outside.returncode, 0)
            self.assertIn("assets/notes.txt links to", outside.stderr)
            (assets / "notes.txt").unlink()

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

    @unittest.skipUnless(shutil.which("clang") and shutil.which("lld-link") and shutil.which("llvm-readobj"),
                         "needs clang, lld-link and llvm-readobj")
    def test_win64_systems_link_into_a_dll_with_the_two_entry_points(self) -> None:
        ir = """target datalayout = "e-m:e-i64:64-n8:16:32:64-S128"
target triple = "x86_64-unknown-linux-gnu"
declare float @sinf(float)
define i32 @malphas_reload(ptr %host, i64 %world) { ret i32 0 }
define i32 @malphas_system_tick(i64 %world, i64 %keys, i32 %dt, i64 %layout) {
  %x = bitcast i32 %dt to float
  %y = call float @sinf(float %x)
  %z = fptosi float %y to i32
  ret i32 %z
}
"""

        def mojo(*args: str) -> subprocess.CompletedProcess[str]:
            self.assertEqual(args[args.index("--emit") + 1], "llvm")
            Path(args[args.index("-o") + 1]).write_text(ir, encoding="utf-8")
            return subprocess.CompletedProcess([], 0, "", "")

        dll = self.tmp / "libmalphas_project_systems.dll"
        with patch.object(build_core, "run_mojo", mojo):
            pack_project._compile_project_systems(self.project_dir, "systems", "debug", dll, "win64")
        report = subprocess.check_output(["llvm-readobj", "--coff-exports", "--coff-imports", str(dll)], text=True)
        self.assertIn("Format: COFF-x86-64", report)
        self.assertEqual(re.findall(r"Name: (\S+)", report), ["malphas_reload", "malphas_system_tick"])  # and no imports

        dll.unlink()
        linked = ir
        for symbol in ("tanf", "atan2f"):  # The symbol check refuses the first and lld-link the second.
            ir = linked.replace("@sinf", f"@{symbol}")
            with self.subTest(symbol=symbol), patch.object(build_core, "run_mojo", mojo), \
                    self.assertRaisesRegex(RuntimeError, "freestanding shim lacks"):
                pack_project._compile_project_systems(self.project_dir, "systems", "debug", dll, "win64")
            self.assertFalse(dll.exists())

    def test_out_directory_that_is_not_a_bundle_is_left_alone(self) -> None:
        def pack(out_dir: Path) -> None:
            pack_project.pack_project(
                self.project_dir, "debug", out_dir, build_dir=self.build_dir, skip_systems_build=True)

        victim = self.tmp / "documents"
        (victim / "lib").mkdir(parents=True)
        (victim / "lib" / "notes.txt").write_text("keep", encoding="utf-8")
        # A second project parent, a user prefix and the project itself must all survive.
        for out_dir in (victim, self.project_dir, self.tmp):
            with self.subTest(out_dir=out_dir.name), self.assertRaisesRegex(ValueError, "Refusing"):
                pack(out_dir)
        self.assertEqual((victim / "lib" / "notes.txt").read_text(encoding="utf-8"), "keep")
        self.assertTrue((self.project_dir / "malphas.project").is_file())

        bundle = self.tmp / "bundle"
        bundle.mkdir()
        pack(bundle)
        (bundle / "manifest.json").unlink()  # an interrupted pack
        pack(bundle)
        self.assertTrue((bundle / "manifest.json").is_file())

    def test_bad_out_is_refused_before_the_systems_build(self) -> None:
        file = self.tmp / "file"
        file.write_text("keep", encoding="utf-8")
        victim = self.tmp / "documents"
        victim.mkdir()
        (victim / "notes.txt").write_text("keep", encoding="utf-8")
        with patch.object(pack_project, "_compile_project_systems") as build:
            for out_dir in (file, victim, self.project_dir, self.tmp):
                with self.subTest(out_dir=out_dir.name), self.assertRaisesRegex(ValueError, "Refusing"):
                    pack_project.pack_project(self.project_dir, "debug", out_dir, build_dir=self.build_dir)
        build.assert_not_called()
        self.assertEqual(file.read_text(encoding="utf-8"), "keep")

    def test_late_failure_keeps_the_earlier_bundle(self) -> None:
        out = self.tmp / "late"
        bundle = out / "bundle"

        def pack() -> None:
            pack_project.pack_project(self.project_dir, "release", bundle, build_dir=self.build_dir, skip_systems_build=True)

        pack()
        before = self._assert_sha256sums_valid(bundle)
        private = self.tmp / "private.txt"
        private.write_text("not for the game", encoding="utf-8")
        link = self.project_dir / "assets" / "notes.txt"
        link.symlink_to(private)
        with self.assertRaisesRegex(RuntimeError, "outside the project"):
            pack()
        link.unlink()
        with patch.object(pack_project, "verify_packed_bundle", side_effect=RuntimeError("damaged")), \
                self.assertRaisesRegex(RuntimeError, "damaged"):
            pack()

        rename = Path.rename

        def locked(path: Path, target: Path) -> Path:
            if path.name == "bundle" and target == bundle.resolve():
                raise PermissionError("in use")
            return rename(path, target)

        with patch.object(Path, "rename", locked), self.assertRaisesRegex(PermissionError, "in use"):
            pack()
        self.assertEqual(self._assert_sha256sums_valid(bundle), before)
        self.assertEqual([path.name for path in out.iterdir()], ["bundle"])

        (self.project_dir / "assets" / "level_config.json").write_text("{}\n", encoding="utf-8")
        pack()
        self.assertNotEqual(self._assert_sha256sums_valid(bundle), before)
        self.assertEqual([path.name for path in out.iterdir()], ["bundle"])

    def _pack_to(self, name: str, *args: str) -> subprocess.CompletedProcess[str]:
        return self._run_cli(str(self.project_dir), "--profile", "release", "--build-dir", str(self.build_dir),
                             "--skip-systems-build", "-o", str(self.tmp / "out" / name), *args)

    def test_archives_hold_one_verified_bundle(self) -> None:
        for name in ("verify/pal_win32.exe", "win64-player/malphas_core.dll"):
            (self.build_dir / name).parent.mkdir(exist_ok=True)
            (self.build_dir / name).write_bytes(b"MZ-stub")
        for name, args, host in (("game.tar.gz", (), "malphas_pal"), ("game.zip", ("--target", "win64"), "pal_win32.exe")):
            with self.subTest(name=name):
                archive = self.tmp / "out" / name
                written = []
                for _ in range(2):  # The second run replaces the file.
                    job = self._pack_to(name, *args)
                    self.assertEqual(job.returncode, 0, job.stderr)
                    written.append(archive.read_bytes())
                self.assertEqual(written[0], written[1])
                unpacked = self.tmp / f"unpacked {name}"
                shutil.unpack_archive(archive, unpacked, **({} if name.endswith(".zip") else {"filter": "data"}))
                self.assertEqual([path.name for path in unpacked.iterdir()], ["game"])
                pack_project.verify_packed_bundle(unpacked / "game")
                self.assertTrue((unpacked / "game" / "libexec" / host).is_file())
        self.assertTrue(os.access(self.tmp / "unpacked game.tar.gz" / "game" / "bin" / "malphas-project-player", os.X_OK))
        self.assertEqual({path.name for path in (self.tmp / "out").iterdir()}, {"game.tar.gz", "game.zip"})

        (self.project_dir / "main.mscene").unlink()
        self.assertEqual(self._pack_to("game.tar.gz").returncode, 1)
        self.assertTrue((self.tmp / "out" / "game.tar.gz").is_file())  # A failed pack keeps the earlier archive.
        self.assertEqual({path.name for path in (self.tmp / "out").iterdir()}, {"game.tar.gz", "game.zip"})

    def test_other_archive_names_are_usage_errors(self) -> None:
        for name in ("game.tgz", "game.tar", "game.tar.bz2", "game.tar.xz", "game.tzst", "game.tbz", "game.lz4", "game.lzma", "game.7z", "game.rar", ".tar.gz", "..tar.gz", "...tar.gz"):
            with self.subTest(name=name):
                job = self._pack_to(name)
                self.assertEqual(job.returncode, 2)
                self.assertIn("<name>.tar.gz, or <name>.zip with --target win64", job.stderr)
        job = self._pack_to("game.zip", "--target", "host")
        self.assertEqual(job.returncode, 2)
        self.assertIn("needs --target win64", job.stderr)
        self.assertFalse((self.tmp / "out").exists())

    def test_directory_with_the_name_of_an_archive_is_left_alone(self) -> None:
        earlier = self.tmp / "out" / "game.tar.gz"
        pack_project.pack_project(self.project_dir, "release", earlier, build_dir=self.build_dir, skip_systems_build=True)
        job = self._pack_to("game.tar.gz")
        self.assertEqual(job.returncode, 1)
        self.assertIn("is a directory", job.stderr)
        pack_project.verify_packed_bundle(earlier)

    def test_output_inside_assets_is_refused(self) -> None:
        inside = self.project_dir / "assets" / "bundle"
        with self.assertRaisesRegex(ValueError, "must not be inside assets"):
            pack_project.pack_project(self.project_dir, "release", inside, build_dir=self.build_dir, skip_systems_build=True)
        self.assertFalse(inside.exists())


if __name__ == "__main__":
    unittest.main()
