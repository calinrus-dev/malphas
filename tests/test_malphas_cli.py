"""Tests for unified malphas CLI, multi-template scaffolding, pack delegation, and install.sh."""

from __future__ import annotations

import json
import os
import platform
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
SCRIPTS_DIR = ROOT / "scripts"
CLI = SCRIPTS_DIR / "malphas_cli.py"
INSTALL_SH = SCRIPTS_DIR / "install.sh"
INSTALL_PS1 = SCRIPTS_DIR / "install.ps1"
sys.path.insert(0, str(SCRIPTS_DIR))

import package_dist  # noqa: E402
from build_core import host_cpu_flags  # noqa: E402
from package_common import LAUNCHER_PROLOGUE  # noqa: E402


def _lib_ext() -> str:
    return ".dylib" if platform.system().lower() == "darwin" else ".so"


def _build_stub_shared_lib(out_path: Path, symbol_name: str) -> None:
    cc = shutil.which("cc") or shutil.which("clang") or shutil.which("gcc")
    if not cc:
        out_path.write_bytes(b"\x7fELFstub")
        return
    src = f"int {symbol_name}(void) {{ return 7; }}\n"
    res = subprocess.run(
        [cc, "-shared", "-fPIC", "-x", "c", "-", "-o", str(out_path)],
        input=src,
        text=True,
        capture_output=True,
        check=False,
    )
    if res.returncode != 0:
        raise RuntimeError(f"Failed compiling test shared library: {res.stderr}")


def _make_fake_build_dir(base: Path) -> Path:
    build_dir = base / "build"
    (build_dir / "verify").mkdir(parents=True, exist_ok=True)
    (build_dir / "host-editor").mkdir(parents=True, exist_ok=True)
    (build_dir / "host-player").mkdir(parents=True, exist_ok=True)
    (build_dir / "shaders").mkdir(parents=True, exist_ok=True)

    pal = build_dir / "verify" / "pal_posix"
    pal.write_text("#!/usr/bin/env sh\necho 'PASS PAL STUB'\n", encoding="utf-8")
    pal.chmod(0o755)

    ext = _lib_ext()
    _build_stub_shared_lib(build_dir / "host-editor" / f"libmalphas_core{ext}", "malphas_editor_stub")
    _build_stub_shared_lib(build_dir / "host-player" / f"libmalphas_core{ext}", "malphas_player_stub")

    spv_magic = b"\x03\x02\x23\x07" + b"\x00" * 28
    for i in range(24):
        (build_dir / "shaders" / f"pass_{i:02d}.spv").write_bytes(spv_magic)
    return build_dir


def _make_fake_release_bundle(base: Path) -> Path:
    bundle = base / "malphas-0.2.0-linux-x86_64"
    for sub in (
        "bin",
        "libexec",
        "lib",
        "share/malphas/shaders",
        "share/malphas/assets",
        "share/malphas/scripts",
    ):
        (bundle / sub).mkdir(parents=True, exist_ok=True)

    pal = bundle / "libexec" / "malphas_pal"
    pal.write_text("#!/usr/bin/env sh\necho \"PAL_ARGS:$*\"\n", encoding="utf-8")
    pal.chmod(0o755)

    ext = _lib_ext()
    (bundle / "lib" / f"libmalphas_editor{ext}").write_bytes(b"\x7fELFeditor")
    (bundle / "lib" / f"libmalphas_player{ext}").write_bytes(b"\x7fELFplayer")

    spv_magic = b"\x03\x02\x23\x07" + b"\x00" * 28
    for i in range(24):
        (bundle / "share" / "malphas" / "shaders" / f"pass_{i:02d}.spv").write_bytes(spv_magic)
    (bundle / "share" / "malphas" / "assets" / "showcase.mpak").write_bytes(b"MPAK0001" + b"\x00" * 64)

    shutil.copy2(CLI, bundle / "bin" / "malphas")
    (bundle / "bin" / "malphas").chmod(0o755)
    for script in ("new_project.py", "project_update.py"):
        shutil.copy2(SCRIPTS_DIR / script, bundle / "share" / "malphas" / "scripts" / script)
    shutil.copytree(ROOT / "examples" / "project", bundle / "share" / "malphas" / "templates" / "blank")

    for mode, lib_name in (("editor", f"libmalphas_editor{ext}"), ("player", f"libmalphas_player{ext}")):
        launcher = bundle / "bin" / f"malphas-{mode}"
        launcher.write_text(
            LAUNCHER_PROLOGUE +
            'export MALPHAS_RESOURCE_DIR="$ROOT/share/malphas"\n'
            f'exec "$ROOT/libexec/malphas_pal" --core "$ROOT/lib/{lib_name}" "$@"\n',
            encoding="utf-8",
        )
        launcher.chmod(0o755)

    for tool in ("malphas-baker", "malphas-ctl"):
        p = bundle / "bin" / tool
        p.write_text("#!/usr/bin/env sh\necho \"TOOL:" + tool + "\"\n", encoding="utf-8")
        p.chmod(0o755)

    shutil.copy2(INSTALL_SH, bundle / "install.sh")
    (bundle / "install.sh").chmod(0o755)
    (bundle / "manifest.json").write_text(json.dumps({"name": "malphas", "version": "0.2.0"}) + "\n", encoding="utf-8")
    return bundle


class TestMalphasCLI(unittest.TestCase):
    def setUp(self) -> None:
        td = tempfile.TemporaryDirectory(prefix="malphas_cli_test_")
        self.addCleanup(td.cleanup)
        self.tmp = Path(td.name)

    def _run_cli(self, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        run_env = os.environ.copy() if env is None else env
        return subprocess.run(
            [sys.executable, str(CLI), *args],
            cwd=str(self.tmp),
            env=run_env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_doctor_json_source_and_missing_tools(self) -> None:
        # Run with stripped PATH to confirm doctor never crashes on missing external tools.
        minimal_env = {"PATH": "", "HOME": str(self.tmp)}
        res = self._run_cli("doctor", "--json", env=minimal_env)
        # Should always emit valid JSON regardless of host Vulkan presence.
        data = json.loads(res.stdout)
        self.assertEqual(data["schema"], 1)
        self.assertEqual(data["mode"], "source")
        self.assertIn("environment", data)
        self.assertIn("vulkan", data)
        self.assertIn("shaders", data)
        self.assertIn("artifacts", data)
        self.assertIn("toolchain", data)
        check_ids = {c["id"] for c in data["checks"]}
        self.assertTrue({"platform", "vulkan", "shaders", "pal", "editor_lib", "player_lib", "toolchain"} <= check_ids)
        for check in data["checks"]:
            self.assertIn(check["status"], ("ok", "warn", "fail"))

    def test_doctor_json_installed_bundle(self) -> None:
        bundle = _make_fake_release_bundle(self.tmp)
        res = self._run_cli("--engine-root", str(bundle), "doctor", "--json")
        data = json.loads(res.stdout)
        self.assertEqual(data["mode"], "bundle")
        self.assertEqual(data["shaders"]["count"], 24)
        self.assertTrue(data["artifacts"]["pal"].endswith("libexec/malphas_pal"))
        self.assertIsNotNone(data["artifacts"]["editor_lib"])
        self.assertIsNotNone(data["artifacts"]["player_lib"])
        by_id = {c["id"]: c for c in data["checks"]}
        self.assertEqual(by_id["pal_probe"]["status"], "ok")
        self.assertEqual(by_id["abi_player"]["status"], "ok")

    def test_doctor_fails_when_player_core_abi_mismatches_pal(self) -> None:
        bundle = _make_fake_release_bundle(self.tmp)
        pal = bundle / "libexec" / "malphas_pal"
        pal.write_text(
            "#!/usr/bin/env sh\n"
            "if [ \"$1\" = \"--check-player\" ]; then echo 'error: malphas_init failed' >&2; exit 2; fi\n"
            "echo 'ABI=2 VK_RC=0'\n",
            encoding="utf-8",
        )
        pal.chmod(0o755)
        res = self._run_cli("--engine-root", str(bundle), "doctor", "--json")
        data = json.loads(res.stdout)
        self.assertFalse(data["ok"])
        by_id = {c["id"]: c for c in data["checks"]}
        self.assertEqual(by_id["pal_probe"]["status"], "ok")
        self.assertEqual(by_id["abi_player"]["status"], "fail")
        self.assertIn("build-player", by_id["abi_player"]["hint"])

    def test_new_templates_blank_third_person(self) -> None:
        for template, expected_token in (
            ("blank", "MoveWithInput"),
            ("third-person", "SpringArmCamera"),
        ):
            with self.subTest(template=template):
                dest = self.tmp / f"proj_{template}"
                res = self._run_cli("new", str(dest), "--template", template)
                self.assertEqual(res.returncode, 0, res.stderr)
                manifest = (dest / "malphas.project").read_text(encoding="utf-8")
                self.assertIn("schema=1", manifest)
                self.assertIn("scenes=main", manifest)
                self.assertEqual((dest / "main.mscene").read_bytes()[:8], b"MSCENE01")
                self.assertTrue((dest / "assets").is_dir())
                self.assertTrue((dest / ".malphas-template.json").is_file())
                self.assertIn("malphas play", (dest / "README.md").read_text(encoding="utf-8"))
                self.assertIn(".malphas/", (dest / ".gitignore").read_text(encoding="utf-8").splitlines())
                gameplay = (dest / "systems" / "gameplay.mojo").read_text(encoding="utf-8")
                self.assertIn(expected_token, gameplay)
                self.assertIn("def tick(", gameplay)
                if template == "third-person":
                    self.assertIn("sim_runtime", gameplay)

    def test_dev_and_play_discovery_and_arg_forwarding(self) -> None:
        proj = self.tmp / "my_game"
        self.assertEqual(self._run_cli("new", str(proj), "--template", "third-person").returncode, 0)

        # 1. Installed bundle discovery
        bundle = _make_fake_release_bundle(self.tmp)
        for subcmd, expected_lib in (("dev", f"libmalphas_editor{_lib_ext()}"), ("play", f"libmalphas_player{_lib_ext()}")):
            res = self._run_cli(
                "--engine-root",
                str(bundle),
                subcmd,
                str(proj),
                "--dry-run",
                "--headless-check",
                "--width",
                "640",
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            payload = json.loads(res.stdout)
            cmd = payload["command"]
            self.assertEqual(payload["mode"], "bundle")
            self.assertTrue(cmd[0].endswith("libexec/malphas_pal"))
            self.assertIn(str(bundle / "lib" / expected_lib), cmd)
            self.assertIn("--project", cmd)
            self.assertIn(str(proj.resolve()), cmd)
            self.assertIn("--headless-check", cmd)
            self.assertIn("--width", cmd)
            self.assertIn("640", cmd)

        # 2. Explicit `--` passthrough without project_dir must not bind flags to project_dir.
        res_sep = self._run_cli("--engine-root", str(bundle), "dev", "--demo", "--dry-run", "--", "--headless-check", "--width", "800")
        self.assertEqual(res_sep.returncode, 0, res_sep.stderr)
        sep_cmd = json.loads(res_sep.stdout)["command"]
        self.assertNotIn("--project", sep_cmd)
        self.assertIn("--headless-check", sep_cmd)
        self.assertIn("--width", sep_cmd)
        self.assertIn("800", sep_cmd)

        # 3. Source build-tree discovery
        fake_repo = self.tmp / "fake_repo"
        (fake_repo / "scripts").mkdir(parents=True)
        (fake_repo / "pixi.toml").write_text("[workspace]\nname = 'malphas'\n", encoding="utf-8")
        _make_fake_build_dir(fake_repo)
        res_src = self._run_cli("--engine-root", str(fake_repo), "play", "--demo", "--dry-run", "--check-player")
        self.assertEqual(res_src.returncode, 0, res_src.stderr)
        src_cmd = json.loads(res_src.stdout)["command"]
        self.assertTrue(src_cmd[0].endswith("build/verify/pal_posix"))
        self.assertIn(str(fake_repo / "build" / "host-player" / f"libmalphas_core{_lib_ext()}"), src_cmd)
        self.assertIn("--check-player", src_cmd)

    def test_value_of_a_host_option_is_not_the_project(self) -> None:
        proj = self.tmp / "my game"
        self.assertEqual(self._run_cli("new", str(proj)).returncode, 0)
        bundle, opened = _make_fake_release_bundle(self.tmp), str(proj.resolve())
        for words, project, forwarded in (
            (["--demo", "--max-frames", "60"], None, ["--max-frames", "60"]),
            (["--max-frames", "60", str(proj)], opened, ["--max-frames", "60"]),
            (["--headless-check", str(proj), "--pick-at", "-5,3"], opened, ["--pick-at", "-5,3", "--headless-check"]),
            (["--fullscreen", str(proj)], opened, ["--fullscreen"]),
        ):
            with self.subTest(words=words):
                res = self._run_cli("--engine-root", str(bundle), "play", "--dry-run", *words)
                self.assertEqual(res.returncode, 0, res.stderr)
                cmd = json.loads(res.stdout)["command"]
                self.assertEqual(cmd[cmd.index("--project") + 1] if "--project" in cmd else None, project)
                self.assertEqual(cmd[-len(forwarded):], forwarded)

    def test_launch_opens_the_current_project_and_the_showcase_only_on_demand(self) -> None:
        engine, proj = ("--engine-root", str(_make_fake_release_bundle(self.tmp))), self.tmp / "my game"
        self.assertEqual(self._run_cli("new", str(proj)).returncode, 0)
        self.assertEqual(self._run_cli(*engine, "play", "--demo", str(proj)).returncode, 2)
        with self.subTest("a release without the engine sources"):
            for action in ("dev", "play", "pack"):
                lost = self._run_cli(*engine, action, str(proj))
                self.assertEqual((lost.returncode, lost.stdout), (1, ""))
                self.assertIn(f"cannot compile the systems of a project for `malphas {action}`", lost.stderr)
        for action in ("dev", "play"):
            with self.subTest(action=action):
                lost = self._run_cli(*engine, action)
                self.assertEqual((lost.returncode, lost.stdout), (1, ""))
                for hint in (str(self.tmp.resolve()), f"malphas {action} <dir>", "malphas new <dir>", "--demo"):
                    self.assertIn(hint, lost.stderr)
                self.assertRegex(self._run_cli(*engine, action, "--demo").stdout, r"^PAL_ARGS:(?!.*--project).*showcase\.mpak")
        here = subprocess.run([sys.executable, str(CLI), *engine, "dev", "--dry-run"], cwd=proj, capture_output=True, text=True, check=True)
        self.assertIn(str(proj.resolve()), json.loads(here.stdout)["command"])

    def _stub_checkout(self, host: str, compiler: str) -> tuple[Path, dict[str, str]]:
        """A checkout with shell stubs for the host and the compiler, and an environment with that compiler on PATH."""
        repo = self.tmp / "engine"
        shutil.copytree(SCRIPTS_DIR, repo / "scripts")
        (repo / "pixi.toml").touch()
        for stub, body in ((_make_fake_build_dir(repo) / "verify" / "pal_posix", host), (repo / "mojo", compiler)):
            stub.write_text(f"#!/bin/sh\n{body}\n", encoding="utf-8")
            stub.chmod(0o755)
        return repo, {**os.environ, "MALPHAS_OFFLINE": "1", "PATH": f"{repo}:{os.environ['PATH']}"}

    @unittest.skipUnless(sys.platform == "linux", "only the Linux host has an IPC socket")
    def test_playtest_runs_a_script_against_the_host(self) -> None:
        """The mock host of tests/test_playtest_runner.py moves the role `move` two units per second."""
        host = Path(__file__).resolve().with_name("test_playtest_runner.py")
        repo, env = self._stub_checkout(f'exec "{sys.executable}" "{host}" "$@"', '[ "$1" = --version ] && exit; for out; do :; done; : > "$out"')
        proj, script = self.tmp / "my game", self.tmp / "walk.json"
        self.assertEqual(self._run_cli("new", str(proj)).returncode, 0)
        steps = [{"tool": "bind_role", "entity_id": 3, "role": "move"}, {"play": True}, {"ticks": 60, "keys": ["D"]}]
        for delta, code, passed in ((2.0, 0, 4), (1.0, 1, 3)):
            expect = {"expect": {"role": "move", "axis": "x", "delta": delta, "tolerance": 0.05}}
            script.write_text(json.dumps({"scene": "main", "steps": [*steps, expect]}), encoding="utf-8")
            res = self._run_cli("--engine-root", str(repo), "playtest", str(script), str(proj), "--json", env=env)
            self.assertEqual(res.returncode, code, res.stderr)
            result = json.loads(res.stdout)
            self.assertEqual((result["ok"], result["passed"], result["ticks"]), (code == 0, passed, 60), result)
        self.assertIn("error: step 4: `move` moved 2.0000 along x, expected 1.0000", res.stderr)
        lost = self._run_cli("--engine-root", str(repo), "playtest", str(script), env=env)
        self.assertEqual((lost.returncode, lost.stdout), (1, ""))
        self.assertIn("malphas.project", lost.stderr)

    @unittest.skipIf(os.name == "nt", "shell stubs need a POSIX host")
    def test_dev_opens_the_host_while_the_systems_compile(self) -> None:
        """The launcher of a checkout with shell stubs. The compiler fails unless the host opens within 20 s."""
        proj, opened = self.tmp / "my game", self.tmp / "opened"
        repo, env = self._stub_checkout(
            'echo "PAL_ARGS:$*"; echo Incompatible project module; : > "$OPENED"',
            '[ "$1" = --version ] && exit; for i in $(seq 200); do [ -e "$OPENED" ] || sleep 0.1; done\n'
            '[ -e "$OPENED" ] || exit 1; for out; do :; done; : > "$out"',
        )
        env["OPENED"] = str(opened)
        self.assertEqual(self._run_cli("new", str(proj)).returncode, 0)
        dev = self._run_cli("--engine-root", str(repo), "dev", str(proj), "--width", "9", "--screenshot", "a.ppm", env=env)
        self.assertEqual(dev.returncode, 0, dev.stderr)
        self.assertNotIn("mojo exited", dev.stderr)
        self.assertRegex(dev.stdout, rf"--project {proj.resolve()} --systems-stage \S+ --width 9 --screenshot {self.tmp.resolve()}/a.ppm")
        # A Player from other engine sources loads the project, but refuses its systems.
        check = json.loads(self._run_cli("--engine-root", str(repo), "check", str(proj), "--json", env=env).stdout)
        self.assertEqual((check["ok"], check["generation"]), (False, 1))
        self.assertEqual([found["text"] for found in check["diagnostics"]], ["Incompatible project module"])

    @unittest.skipIf(os.name == "nt", "shell stubs need a POSIX host")
    def test_test_runs_the_tests_of_a_project_in_order(self) -> None:
        """The stub compiler logs its folder and arguments, and fails as the text of each test file says."""
        proj, log = self.tmp / "my game", self.tmp / "mojo.log"
        repo, env = self._stub_checkout("exit 9", (
            '[ "$1" = --version ] && echo Mojo stub && exit\n'
            'echo "$PWD" >> "$MOJO_LOG"; printf "%s\\n" "$@" >> "$MOJO_LOG"; ls "$4" >> "$MOJO_LOG"\n'
            'for file; do :; done\n'
            'if grep -q broken "$file"; then echo "$4/systems/gameplay.mojo:3:5: error: broken" >&2; exit 1; fi\n'
            'if grep -q wrong "$file"; then\n'
            '  echo "  At $file:7:9: AssertionError: wrong"; echo "error: execution exited with 1" >&2; exit 1\n'
            'fi\n'
            'if grep -q silent "$file"; then exit 3; fi\n'
            'echo "error: only text"'))
        env["MOJO_LOG"] = str(log)
        self.assertEqual(self._run_cli("new", str(proj)).returncode, 0)
        (proj / "audio").mkdir()  # On the include path it would hide the engine module.

        def run(*args: str, code: int) -> subprocess.CompletedProcess[str]:
            log.unlink(missing_ok=True)
            job = self._run_cli("--engine-root", str(repo), "test", str(proj), *args, env=env)
            self.assertEqual(job.returncode, code, job.stderr)
            return job

        job = run(code=0)
        self.assertRegex(job.stdout, r"\APASS tests/test_gameplay\.mojo \(\d+\.\d s\)\n1 passed, 0 failed\n\Z")
        cwd, command, opt, *rest = log.read_text(encoding="utf-8").splitlines()
        self.assertEqual((cwd, command, opt), (str(proj.resolve()), "run", "-O3"))
        includes = [value for option, value in zip(rest, rest[1:]) if option == "-I"]
        engine = [str(repo.resolve() / name) for name in ("packages", "modules", "runtime", "deps/stolas/src", "deps/phoenix/src")]
        self.assertEqual(includes[1:], engine)
        self.assertEqual(rest[2 * len(includes):-2], host_cpu_flags())  # As `malphas build` does.
        self.assertEqual(rest[-2:], [str(proj.resolve() / "tests" / "test_gameplay.mojo"), "systems"])
        self.assertFalse(Path(includes[0]).exists())

        for name in ("broken", "silent", "wrong"):
            (proj / "tests" / f"test_{name}.mojo").write_text(f"# {name}\n", encoding="utf-8")
        result = json.loads(run("--json", code=1).stdout)
        self.assertEqual({key: result[key] for key in ("schema", "ok", "passed", "failed")},
                         {"schema": 1, "ok": False, "passed": 1, "failed": 3})
        self.assertEqual([(test["file"], test["ok"]) for test in result["tests"]], [
            ("tests/test_broken.mojo", False), ("tests/test_gameplay.mojo", True), ("tests/test_silent.mojo", False),
            ("tests/test_wrong.mojo", False)])
        self.assertEqual([test["diagnostics"] for test in result["tests"]], [
            [{"file": "systems/gameplay.mojo", "line": 3, "col": 5, "level": "error", "text": "broken"}],
            [],
            [{"file": "", "line": 0, "col": 0, "level": "error", "text": "mojo exited with code 3"}],
            [{"file": "tests/test_wrong.mojo", "line": 7, "col": 9, "level": "error", "text": "AssertionError: wrong"}]])

        for only in ("gameplay", "test_gameplay", "test_gameplay.mojo"):
            one = json.loads(run("--only", only, "--profile", "debug", "--json", code=0).stdout)
            self.assertEqual([test["file"] for test in one["tests"]], ["tests/test_gameplay.mojo"])
            self.assertEqual(log.read_text(encoding="utf-8").splitlines()[2], "-O1")
        self.assertIn("No tests/test_lost.mojo", run("--only", "lost", code=1).stderr)
        run("--profile", "fast", code=2)

        manifest = proj / "malphas.project"
        fields = manifest.read_text(encoding="ascii")
        (repo / "modules" / "audio").mkdir(parents=True)
        manifest.write_text(fields.replace("systems=systems", "systems=audio"), encoding="ascii")
        self.assertRegex(run(code=1).stderr, r"\Aerror: systems=audio hides the engine module `audio` .*\n\Z")
        self.assertFalse(log.exists())
        manifest.write_text(fields, encoding="ascii")

        env |= {"PATH": str(self.tmp), "HOME": str(self.tmp)}
        job = run("--json", code=1)
        self.assertIn("neither mojo nor pixi", job.stderr)
        self.assertEqual(json.loads(job.stdout), {"schema": 1, "ok": False, "passed": 0, "failed": 0, "tests": []})
        shutil.rmtree(proj / "tests")
        self.assertIn("No tests/test_*.mojo", run(code=1).stderr)

    def test_launch_follows_the_project_manifest(self) -> None:
        proj = self.tmp / "my game"
        self.assertEqual(self._run_cli("new", str(proj)).returncode, 0)
        manifest = proj / "malphas.project"
        fields = "schema=1\nscenes=main\nassets=content\nsystems=systems\nwidth=1920\nheight=1080\npak=level\n"
        manifest.write_text(fields, encoding="ascii")
        # The installed CLI, with MALPHAS_HOME at an older bundle that has no manifest reader.
        malphas = _make_fake_release_bundle(self.tmp) / "bin" / "malphas"
        older = _make_fake_release_bundle(self.tmp / "older")
        (older / "share" / "malphas" / "scripts" / "project_update.py").unlink()

        def launch(*args: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run([sys.executable, str(malphas), *args, "--dry-run"], capture_output=True, text=True,
                                  env={**os.environ, "MALPHAS_HOME": str(older)}, check=False)

        def options(*args: str) -> dict[str, str]:
            """The host keeps the last value of a repeated option, as `dict` does."""
            cmd = json.loads(launch(*args).stdout)["command"]
            self.assertTrue(cmd[0].startswith(str(older.resolve())))
            return dict(zip(cmd[1::2], cmd[2::2], strict=True))

        level = str(proj.resolve() / "content" / "level.mpak")
        dev, play = options("dev", str(proj)), options("play", str(proj))
        self.assertEqual((dev["--pak"], play["--pak"]), (level, level))
        self.assertEqual((play["--width"], play["--height"]), ("1920", "1080"))
        self.assertNotIn("--width", dev)
        play = options("play", str(proj), "--width", "640", "--pak", "@builtin")
        self.assertEqual((play["--width"], play["--height"], play["--pak"]), ("640", "1080", "@builtin"))

        for old, new, message in (("=1920", "=0", "Invalid width"), ("=1\n", "=2\n", "Unsupported schema")):
            manifest.write_text(fields.replace(old, new), encoding="ascii")
            res = launch("play", str(proj))
            self.assertEqual(res.returncode, 1)
            self.assertIn(f"error: {message} in {manifest.resolve()}", res.stderr)

    @unittest.skipUnless(shutil.which("llvm-nm") or shutil.which("nm"), "the symbol gate needs llvm-nm or nm")
    def test_pack_delegation_debug_and_release(self) -> None:
        proj = self.tmp / "pack_game"
        res_new = self._run_cli("new", str(proj), "--template", "third-person")
        self.assertEqual(res_new.returncode, 0, res_new.stderr)
        (proj / "assets" / "palette.json").write_text('{"palette": [0, 255]}\n', encoding="utf-8")
        fake_build = _make_fake_build_dir(self.tmp)

        for profile in ("debug", "release"):
            with self.subTest(profile=profile):
                out_dir = self.tmp / f"packed-{profile}"
                res = self._run_cli(
                    "pack",
                    str(proj),
                    "--profile",
                    profile,
                    "--out",
                    str(out_dir),
                    "--build-dir",
                    str(fake_build),
                    "--skip-systems-build",
                )
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertIn(f"PASS PACK PROJECT | profile={profile}", res.stdout)
                manifest = json.loads((out_dir / "manifest.json").read_text(encoding="utf-8"))
                self.assertEqual(manifest["profile"], profile)
                self.assertEqual(manifest["editor_bytes"], 0)
                sums = (out_dir / "SHA256SUMS").read_text(encoding="utf-8")
                self.assertIn("  share/malphas/assets/luts/sampling_energy_manifest.json\n", sums)

        for name in ("verify/pal_win32.exe", "win64-player/malphas_core.dll"):
            (fake_build / name).parent.mkdir(exist_ok=True)
            (fake_build / name).write_bytes(b"MZ-stub")
        res = self._run_cli("pack", str(proj), "--target", "win64", "--build-dir", str(fake_build), "--skip-systems-build")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertTrue((proj / "dist" / "pack_game-release-win64" / "libexec" / "pal_win32.exe").is_file())

    @unittest.skipIf(os.name == "nt", "shell stubs need a POSIX host")
    @unittest.skipUnless(shutil.which("cc") and (shutil.which("llvm-nm") or shutil.which("nm")), "needs cc and nm")
    def test_new_check_build_and_pack_from_a_release_without_a_checkout(self) -> None:
        bundle = _make_fake_release_bundle(self.tmp.resolve() / "apps")
        share, ext = bundle / "share" / "malphas", _lib_ext()
        shutil.rmtree(share / "scripts")
        try:
            package_dist._stage_project_build(share)
        except FileNotFoundError as exc:
            self.fail(f"_stage_project_build failed without submodules: {exc}")
        package_dist._stage_engine_assets(share)
        _build_stub_shared_lib(bundle / "lib" / f"libmalphas_player{ext}", "malphas_player_stub")
        (bundle / "manifest.json").write_text(json.dumps({"git_sha": "abc1234", "mojo_version": "Mojo stub"}), encoding="utf-8")
        tools, home = self.tmp / "tools", self.tmp / "home"
        tools.mkdir()
        home.mkdir()
        _build_stub_shared_lib(tools / "systems", "malphas_systems_stub")
        mojo = tools / "mojo"
        mojo.write_text('#!/bin/sh\n[ "$1" = --version ] && echo "Mojo stub" && exit\n[ "$1" = run ] && exit\nfor out; do :; done\n'
                        f'cp "{tools / "systems"}" "$out"\n', encoding="utf-8")
        mojo.chmod(0o755)
        nm = Path(shutil.which("llvm-nm") or shutil.which("nm"))
        (tools / nm.name).symlink_to(nm)
        env = {"PATH": f"{tools}:/usr/bin:/bin", "HOME": str(home)}

        def malphas(cwd: Path, *args: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run([sys.executable, str(bundle / "bin" / "malphas"), *args], cwd=cwd, env=env,
                                  capture_output=True, text=True, check=False)

        game = self.tmp / "my game"
        for cwd, *args in ((self.tmp, "new", "my game"), (game, "check"), (game, "build"), (game, "test"), (game, "pack"),
                           (game, "pack", "--profile", "debug"), (game, "pack", "--profile", "release", "."),
                           (game, "pack", "-o", "../game.tar.gz")):
            job = malphas(cwd, *args)
            self.assertEqual(job.returncode, 0, f"{args}\n{job.stdout}{job.stderr}")
        self.assertTrue((self.tmp / "game.tar.gz").is_file())
        self.assertEqual(malphas(game, "pack", "-o", "game.tgz").returncode, 2)
        mojo.write_text("#!/bin/sh\necho Mojo other\n", encoding="utf-8")
        other = malphas(game, "test")
        self.assertEqual((other.returncode, other.stdout), (1, ""))
        self.assertIn("Mojo stub, but found Mojo other", other.stderr)
        win64 = malphas(game, "pack", "--target", "win64")
        self.assertEqual(win64.returncode, 1)
        self.assertIn(str(share / "cross" / "pal_win32.exe"), win64.stderr)  # It read the project in the current folder.
        self.assertEqual({path.name for path in (game / "dist").iterdir()}, {"my game-release", "my game-debug"})

        packed = self.tmp / "packed"
        shutil.move(game / "dist" / "my game-release", packed)
        shutil.rmtree(bundle)
        run = subprocess.run([str(packed / "bin" / "malphas-project-player"), "--max-frames", "1"], cwd=home,
                             env={"PATH": "/usr/bin:/bin", "HOME": str(home)}, capture_output=True, text=True, check=False)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn(f"--systems-lib {packed.resolve()}/lib/libmalphas_project_systems{ext}", run.stdout)

    @unittest.skipIf(os.name == "nt", "POSIX shell installer test")
    def test_install_sh_install_and_uninstall_roundtrip(self) -> None:
        bundle = _make_fake_release_bundle(self.tmp)
        prefix = self.tmp / "user_prefix"
        (prefix / "bin").mkdir(parents=True)
        unrelated = prefix / "bin" / "keep-me"
        unrelated.write_text("#!/usr/bin/env sh\necho ok\n", encoding="utf-8")

        # Install into temporary PREFIX
        inst = subprocess.run(
            ["sh", str(bundle / "install.sh"), "--prefix", str(prefix)],
            cwd=str(bundle),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(inst.returncode, 0, inst.stderr)

        expected_tools = ("malphas", "malphas-editor", "malphas-player", "malphas-baker", "malphas-ctl")
        for tool in expected_tools:
            link = prefix / "bin" / tool
            self.assertTrue(link.is_symlink(), f"Expected symlink {link}")
            self.assertTrue(link.resolve().is_file(), f"Broken symlink {link}")
            self.assertTrue(os.access(link, os.X_OK), f"Symlink target not executable: {link}")

        # Exercise symlinked `malphas doctor --json`, `malphas new`, and `malphas-player`
        doc = subprocess.run(
            [str(prefix / "bin" / "malphas"), "doctor", "--json"],
            cwd=str(self.tmp),
            capture_output=True,
            text=True,
            check=False,
        )
        doc_json = json.loads(doc.stdout)
        self.assertEqual(doc_json["mode"], "bundle")
        self.assertEqual(doc_json["shaders"]["count"], 24)

        installed_proj = self.tmp / "from_installed_cli"
        mk = subprocess.run(
            [str(prefix / "bin" / "malphas"), "new", str(installed_proj), "--template", "third-person"],
            cwd=str(self.tmp),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(mk.returncode, 0, mk.stderr)
        self.assertTrue((installed_proj / "malphas.project").is_file())

        player_run = subprocess.run(
            [str(prefix / "bin" / "malphas-player"), "--headless-check"],
            cwd=str(self.tmp),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(player_run.returncode, 0, player_run.stderr)
        self.assertIn("PAL_ARGS:--core", player_run.stdout)
        self.assertIn("--headless-check", player_run.stdout)

        # Uninstall cleanly and verify unrelated user files remain intact
        uninst = subprocess.run(
            ["sh", str(bundle / "install.sh"), "--prefix", str(prefix), "--uninstall"],
            cwd=str(self.tmp),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(uninst.returncode, 0, uninst.stderr)
        for tool in expected_tools:
            self.assertFalse((prefix / "bin" / tool).exists())
            self.assertFalse((prefix / "bin" / tool).is_symlink())
        self.assertFalse((prefix / "lib" / "malphas").exists())
        self.assertTrue(unrelated.is_file())

    @unittest.skipIf(os.name == "nt", "POSIX shell installer test")
    def test_install_sh_relative_prefix_creates_valid_symlinks(self) -> None:
        bundle = _make_fake_release_bundle(self.tmp)
        inst = subprocess.run(
            ["sh", str(bundle / "install.sh"), "--prefix", "./rel_prefix"],
            cwd=str(self.tmp),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(inst.returncode, 0, inst.stderr)

        prefix = self.tmp / "rel_prefix"
        for tool in ("malphas", "malphas-editor", "malphas-player", "malphas-baker", "malphas-ctl"):
            link = prefix / "bin" / tool
            self.assertTrue(link.is_symlink(), f"Expected symlink {link}")
            self.assertTrue(link.resolve().is_file(), f"Broken symlink with relative --prefix: {link} -> {os.readlink(link)}")
            self.assertTrue(os.access(link, os.X_OK))

        doc = subprocess.run(
            [str(prefix / "bin" / "malphas"), "doctor", "--json"],
            cwd=str(self.tmp),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(json.loads(doc.stdout)["mode"], "bundle")

        uninst = subprocess.run(
            ["sh", str(bundle / "install.sh"), "--prefix", "./rel_prefix", "--uninstall"],
            cwd=str(self.tmp),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(uninst.returncode, 0, uninst.stderr)
        self.assertFalse((prefix / "bin" / "malphas").exists())
        self.assertFalse((prefix / "lib" / "malphas").exists())

    def test_install_ps1_present_and_well_formed(self) -> None:
        self.assertTrue(INSTALL_PS1.is_file())
        text = INSTALL_PS1.read_text(encoding="utf-8")
        for required in ("-Prefix", "-ZipPath", "-Uninstall", "Expand-Archive", "SHA256SUMS", "pal_win32.exe", "malphas-player.cmd"):
            self.assertIn(required, text)
        # Ensure uninstall does not unconditionally recursively delete a shared $Prefix.
        self.assertNotIn("Remove-Item -LiteralPath $Prefix -Recurse -Force", text)


if __name__ == "__main__":
    unittest.main()
