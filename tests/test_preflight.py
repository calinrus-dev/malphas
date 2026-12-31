"""Contract tests for scripts/preflight.py safe oracle runner and consumer verification."""

import contextlib
import io
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "tests"))

import preflight  # noqa: E402
import test_linux_packaging  # noqa: E402


def _git(cwd: Path, *args: str) -> None:
    identity = ("-c", "user.name=test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false")
    subprocess.run(["git", *identity, *args], cwd=cwd, check=True, capture_output=True)


def _commit(repo: Path, files: dict[str, str]) -> None:
    for rel, text in files.items():
        (repo / rel).parent.mkdir(parents=True, exist_ok=True)
        (repo / rel).write_text(text, encoding="utf-8")
    if not (repo / ".git").exists():
        _git(repo, "init", "-q")
    _git(repo, "add", ".")
    _git(repo, "commit", "-qm", "change")


def _case(body: str, header: str = "import app") -> str:
    return f"import unittest\n{header}\nclass T(unittest.TestCase):\n    def test_it(self):\n        {body}\n"


class PreflightOracleTest(unittest.TestCase):
    def test_safe_oracle_command_allowlist(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "pixi.toml").write_text('[tasks]\ntest-docs = "python3 scripts/check_docs.py"\n', encoding="utf-8")

            self.assertEqual(
                preflight.parse_safe_oracle_command("pixi run --frozen test-docs", root),
                ["pixi", "run", "--frozen", "test-docs"],
            )
            self.assertEqual(
                preflight.parse_safe_oracle_command("python3 -m unittest tests/test_foo.py", root)[-2:],
                ["unittest", "tests/test_foo.py"],
            )
            for native in (
                "mojo run -O3 --Werror -I packages -I deps/stolas/src tests/test_ecs_api.mojo",
                "python3 scripts/verify_abi.py --compile-pal",
                "pixi run test-docs",
            ):
                self.assertTrue(preflight.needs_native_job(preflight.parse_safe_oracle_command(native, root)), native)
            self.assertFalse(preflight.needs_native_job(["python3", "scripts/check_docs.py"]))
            self.assertEqual(
                preflight.parse_safe_oracle_command("python3 scripts/check_docs.py", root)[-1],
                "scripts/check_docs.py",
            )

            unsafe = [
                "pixi run test-docs; rm -rf /",
                "pixi run $(whoami)",
                "pixi run nonexistent-task",
                "python3 -c 'import os; os.system(\"id\")'",
                "python3 -m unittest ../escape.py",
                "python3 scripts/build_core.py",
                "python3 scripts/verify_abi.py --force",
                "python3 scripts/check_docs.py --root /",
                "mojo build tests/test_ecs_api.mojo",
                "mojo run packages/ecs/api.mojo",
                "mojo run -I ../other tests/test_ecs_api.mojo",
                "mojo run -I tests/test_ecs_api.mojo",
                "mojo run -Xlinker evil.so tests/test_ecs_api.mojo",
                "bash -c 'echo hi'",
                "",
            ]
            for cmd in unsafe:
                with self.subTest(unsafe=cmd):
                    with self.assertRaises(ValueError):
                        preflight.parse_safe_oracle_command(cmd, root)

    def test_oracle_rejects_test_that_passes_on_base_and_accepts_real_fix(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td) / "repo"
            (repo / "tests").mkdir(parents=True)
            (repo / "app.py").write_text("VALUE = 1\n", encoding="utf-8")
            (repo / "tests" / "test_val.py").write_text(
                "import unittest, app\nclass T(unittest.TestCase):\n    def test_ok(self):\n        self.assertEqual(app.VALUE, 1)\n",
                encoding="utf-8",
            )
            _git(repo, "init", "-q")
            _git(repo, "add", ".")
            _git(repo, "commit", "-qm", "base")

            # Case 1: tautological test that ALREADY passes on base must FAIL the oracle gate.
            (repo / "tests" / "test_val.py").write_text(
                "import unittest, app\nclass T(unittest.TestCase):\n    def test_ok(self):\n        self.assertGreaterEqual(app.VALUE, 1)\n",
                encoding="utf-8",
            )
            _git(repo, "commit", "-qam", "weak test")
            weak = preflight.run_oracle_check(repo, "HEAD~1", "python3 -m unittest tests/test_val.py")
            self.assertFalse(weak["ok"])
            self.assertEqual(weak["reason"], "oracle_passed_on_base")

            # Case 2: real fix whose test fails on base and passes on HEAD must PASS.
            (repo / "app.py").write_text("VALUE = 2\n", encoding="utf-8")
            (repo / "tests" / "test_val.py").write_text(
                "import unittest, app\nclass T(unittest.TestCase):\n    def test_ok(self):\n        self.assertEqual(app.VALUE, 2)\n",
                encoding="utf-8",
            )
            _git(repo, "commit", "-qam", "real fix")
            strong = preflight.run_oracle_check(repo, "HEAD~2", "python3 -m unittest tests/test_val.py")
            self.assertTrue(strong["ok"], strong)
            self.assertEqual(strong["reason"], "ok")
            self.assertEqual((strong["base_clean"], strong["head_rc"], strong["head_tests"]), (0, 0, 1))
            self.assertNotEqual(strong["base_rc"], 0)
            self.assertFalse((repo / "build" / "oracle").exists())
            self.assertEqual(subprocess.check_output(["git", "worktree", "list"], cwd=repo, text=True).count("\n"), 1)

    def check(self, base: dict[str, str], head: dict[str, str], command: str = "python3 -m unittest tests/test_val.py") -> dict:
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _commit(repo, base)
            _commit(repo, head)
            return preflight.run_oracle_check(repo, "HEAD~1", command)

    def test_a_base_that_cannot_run_is_not_a_failing_test(self):
        cases = {
            "syntax error on the clean base": ("base_clean_failed", {"app.py": "VALUE = (\n", "tests/test_val.py": _case("pass")}, _case("self.assertEqual(app.VALUE, 2)")),
            "module that the PR does not add": ("base_environment_broken", {"app.py": "import vendored\n"}, _case("self.assertEqual(app.VALUE, 2)")),
            "tool that is not installed": ("base_environment_broken", {"app.py": "VALUE = 'absent-tool'\n"},
                                           _case("app.VALUE == 2 or subprocess.run([app.VALUE])", "import app, subprocess")),
        }
        for name, (reason, base, test) in cases.items():
            with self.subTest(name):
                result = self.check(base, {"app.py": "VALUE = 2\n", "tests/test_val.py": test})
                self.assertEqual((result["ok"], result["reason"]), (False, reason), result)

    def test_a_module_added_by_the_pr_may_be_missing_on_the_base(self):
        head = {"extra.py": "VALUE = 1\n", "tests/test_val.py": _case("self.assertEqual(extra.VALUE, 1)", "import extra")}
        result = self.check({"app.py": ""}, head)
        self.assertEqual((result["reason"], result["base_clean"]), ("ok", "new test file"), result)

    def test_mojo_build_errors_count_only_for_names_of_the_pr(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _commit(repo, {"packages/ecs/api.mojo": "def spawn():\n    pass\n"})
            _commit(repo, {"packages/ecs/api.mojo": "def spawn():\n    pass\ndef despawn_all():\n    pass\n"})
            for message, broken in (
                ("unable to locate module 'ui'", True),
                ("package 'ecs' does not contain 'spawn'", True),
                ("package 'ecs' does not contain 'despawn_all'", False),
            ):
                run = preflight.OracleRun(1, f"/r/tests/test_a.mojo:1:6: error: {message}\n/bin/mojo: error: failed to parse the module\n")
                self.assertEqual(bool(preflight.broken_environment(run, repo, "HEAD~1")), broken, message)
            raised = preflight.OracleRun(1, "Unhandled exception: x\n/bin/mojo: error: execution exited with a non-zero result: 1\n")
            self.assertEqual(preflight.broken_environment(raised, repo, "HEAD~1"), "")

    def test_head_must_run_the_test_that_failed_on_the_base(self):
        task = {"pixi.toml": '[tasks]\ncheck = "python3 tests/suite.py"\nall = { depends-on = ["check"] }\n'}
        failing = "import app, sys\nif app.VALUE == 1: sys.exit('1 tests run: 0 passed , 1 failed , 0 skipped')\n"
        old = {"app.py": "VALUE = 1\n", "tests/test_val.py": _case("pass"), "tests/suite.py": "print('PASS SUITE')\n", **task}
        path = "import sys; sys.path.insert(0, '.')\n"
        for output, reason in (
            ("Ran 0 tests in 0.000s", "head_ran_no_tests"),
            ("Summary [ 0.0 ] 0 tests run: 0 passed , 0 failed , 0 skipped", "head_ran_no_tests"),
            ("no checks", "head_ran_no_tests"),
            ("PASS OTHER\nSKIP GPU checks (no Vulkan)", "head_skipped_tests"),
            ("Summary [ 0.1 ] 3 tests run: 3 passed , 0 failed , 0 skipped", "ok"),
        ):
            with self.subTest(output):
                suite = f"{path}{failing}print({output!r})\n"
                result = self.check(old, {"app.py": "VALUE = 2\n", "tests/suite.py": suite}, "pixi run --frozen all")
                self.assertEqual((result["ok"], result["reason"]), (reason == "ok", reason), result)

        fails = "self.assertEqual(app.VALUE, 2)"
        other = "\n        self.skipTest('no device')\n    def test_other(self):\n        pass"
        for before, value, after, reason in (
            ("pass", 2, f"{fails}{other}", "head_skipped_tests"),
            (f"pass{other}", 2, f"{fails}{other}", "head_skipped_tests"),
            ("self.skipTest('no device')", 2, fails, "base_clean_ran_no_tests"),
            ("pass", 3, fails, "oracle_failed_on_head"),
        ):
            with self.subTest(before=before, after=after, value=value):
                base = {**old, "tests/test_val.py": _case(before)}
                result = self.check(base, {"app.py": f"VALUE = {value}\n", "tests/test_val.py": _case(after)})
                self.assertEqual(result["reason"], reason, result)

    def test_changed_test_drivers_are_laid_over_the_base(self):
        driver = "scripts/test_app.py"
        header = "import sys; sys.path.insert(0, '.'); import app\n"
        passes, strong = f"{header}print('App passed')\n", f"{header}assert app.VALUE == 2\nprint('App passed')\n"
        base = {"app.py": "VALUE = 1\n", driver: passes, "pixi.toml": f'[tasks]\ncheck = "python3 {driver}"\n'}
        for name, before, head, reason, clean in (
            ("strong", passes, {driver: strong}, "ok", 0),
            ("weak", passes, {driver: f"{passes}# Edited.\n"}, "oracle_passed_on_base", 0),
            ("silent on the base", header, {driver: strong}, "base_clean_ran_no_tests", 0),
            ("new driver beside it", passes, {driver: f"{strong}import test_extra\n", "scripts/test_extra.py": ""}, "ok", 0),
            ("absent module named only by the driver", passes,
             {driver: f"{header}if app.VALUE == 1: import vendored\nprint('App passed')\n"}, "base_environment_broken", 0),
            ("absent name in a new driver", passes,
             {driver: f"{header}if app.VALUE == 1: from test_zz import absent_name\nprint('App passed')\n", "scripts/test_zz.py": ""},
             "base_environment_broken", 0),
        ):
            with self.subTest(name), tempfile.TemporaryDirectory() as td:
                repo = Path(td)
                _commit(repo, {**base, driver: before})
                _commit(repo, {"app.py": "VALUE = 2\n", **head})
                result = preflight.run_oracle_check(repo, "HEAD~1", "pixi run --frozen check")
                self.assertEqual((result["reason"], result["base_clean"]), (reason, clean), result)
                self.assertIn(driver, result["overlaid_tests"])

    def test_a_renamed_test_driver_is_no_evidence(self):
        for driver in ("scripts/test_app.py", "scripts/test_my-app.py", "scripts/test_app.v.py"):
            with self.subTest(driver), tempfile.TemporaryDirectory() as td:
                repo, renamed = Path(td), "scripts/test_other.py"
                _commit(repo, {driver: "print('App passed')\n", "pixi.toml": f'[tasks]\ncheck = "python3 {driver}"\n'})
                _git(repo, "mv", driver, renamed)
                _commit(repo, {"pixi.toml": f'[tasks]\ncheck = "python3 {renamed}"\n'})
                result = preflight.run_oracle_check(repo, "HEAD~1", "pixi run --frozen check")
                self.assertEqual((result["reason"], result["base_clean"]), ("base_environment_broken", 0), result)
                self.assertEqual(result["overlaid_tests"], sorted([driver, renamed]))

    def test_missing_driver_is_recognized_with_either_quote(self):
        for quoted, broken in (
            ("'/tmp/obrien/scripts/test_app.py'", True),
            ("'scripts/test_my-app.v.py'", True),
            ("\"/tmp/o'brien/scripts/test_app.py\"", True),
            ("\"/tmp/o'brien/scripts/test_my-app.v.py\"", True),
            ("\"/tmp/o'brien/scripts/other.py\"", False),
            ("\"/tmp/o'brien/scripts/test_d/x.py\"", False),
            ("\"/tmp/obrien/scripts/test_app.py'", False),
            ("'/tmp/obrien/scripts/test_app.py\"", False),
            ("'/tmp/a' and '/tmp/scripts/test_foo.py'", False),
            (repr("/tmp/a'b\"c/scripts/test_app.py"), True),
            (repr("/tmp/scripts/test_a'b\"c.py"), True),
            (r"'/tmp/a\\' and '/tmp/scripts/test_foo.py'", False),
        ):
            with self.subTest(quoted):
                line = f"python3: can't open file {quoted}: [Errno 2] No such file or directory"
                run = preflight.OracleRun(2, f"{line}\n")
                self.assertEqual(preflight.broken_environment(run, ROOT, "HEAD"), line if broken else "")

    def test_missing_tool_or_dependency_is_recognized_with_either_quote(self):
        for quoted, broken in (
            ("'clang'", True),
            ("'/tmp/obrien/deps/stolas/src/ui.mojo'", True),
            ("\"/tmp/o'brien/deps/stolas/src/ui.mojo\"", True),
            ("\"/tmp/obrien/deps/stolas/src/ui.mojo'", False),
            ("'/tmp/obrien/deps/stolas/src/ui.mojo\"", False),
            ("'/tmp/a' -> '/tmp/deps/stolas/src/ui.mojo'", False),
            ("\"/tmp/o'brien/a\" -> \"/tmp/o'brien/deps/stolas/src/ui.mojo\"", False),
            ("\"/tmp/o'brien/src/app.py\"", False),
            ("'/a/deps/x' -> '/b'", False),
            ('"/a/deps/x" -> "/b"', False),
            (repr("/tmp/a'b\"c/deps/stolas/src/ui.mojo"), True),
            (repr("/tmp/a'b\"c/src/app.py"), False),
            (r"'/a\\' -> '/b/deps/x'", False),
            (r"'/a/d\'e/deps/x' -> '/b'", False),
        ):
            with self.subTest(quoted):
                line = f"FileNotFoundError: [Errno 2] No such file or directory: {quoted}"
                run = preflight.OracleRun(1, f"{line}\n")
                self.assertEqual(preflight.broken_environment(run, ROOT, "HEAD"), line if broken else "")

    def test_a_nested_file_under_scripts_is_present_on_the_base(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _commit(repo, {"app.py": "", "scripts/test_d/vendored.py": "", "scripts/test_extra.py": ""})
            _commit(repo, {"app.py": "import vendored, test_extra\n"})
            self.assertFalse(preflight._new_in_pr(repo, "HEAD~1", "vendored"))
            self.assertTrue(preflight._new_in_pr(repo, "HEAD~1", "test_extra"))
            run = preflight.OracleRun(1, "ModuleNotFoundError: No module named 'vendored'\n")
            self.assertIn("vendored", preflight.broken_environment(run, repo, "HEAD~1"))

    def test_gates_and_suites_of_the_pr_are_not_laid_over_the_base(self):
        for gate in sorted(preflight.SAFE_GATE_SCRIPTS | preflight.SAFE_SUITE_SCRIPTS.keys()):
            with self.subTest(gate):
                base = {gate: "print('PASS GATE')\n", "scripts/test_app.py": "", "pixi.toml": f'[tasks]\ncheck = "python3 {gate}"\n'}
                head = {gate: "import app\nprint('PASS GATE')\n", "scripts/test_app.py": "# Edited.\n", "scripts/app.py": "", "scripts/test_d/x.py": ""}
                result = self.check(base, head, "pixi run --frozen check")
                self.assertEqual((result["reason"], result["overlaid_tests"]), ("oracle_passed_on_base", ["scripts/test_app.py"]), result)
                if gate in preflight.SAFE_GATE_SCRIPTS:
                    result = self.check(base, head, f"python3 {gate}")
                    self.assertEqual((result["reason"], result["overlaid_tests"]), ("oracle_passed_on_base", []), result)

    def test_a_timeout_on_the_base_ends_its_children_and_is_no_evidence(self):
        hangs = _case("app.VALUE == 2 or subprocess.run(['sleep', '60'])", "import app, subprocess")
        started = time.monotonic()
        with patch.object(preflight, "ORACLE_TIMEOUT_S", 1):
            result = self.check({"app.py": "VALUE = 1\n"}, {"app.py": "VALUE = 2\n", "tests/test_val.py": hangs})
        self.assertEqual((result["reason"], result["base_rc"]), ("base_environment_broken", 124), result)
        self.assertLess(time.monotonic() - started, 30)

    def test_base_has_its_own_submodule_commit(self):
        with tempfile.TemporaryDirectory() as td:
            lib, repo = Path(td) / "lib", Path(td) / "repo"
            _commit(lib, {"value.py": "VALUE = 1\n"})
            header = "import sys; sys.path.insert(0, 'deps/lib'); import value"
            repo.mkdir()
            _git(repo, "init", "-q")
            _git(repo, "-c", "protocol.file.allow=always", "submodule", "add", "-q", f"file://{lib}", "deps/lib")
            _commit(repo, {"tests/test_val.py": _case("self.assertEqual(value.VALUE, 1)", header)})
            _commit(repo / "deps/lib", {"value.py": "VALUE = 2\n"})
            _commit(repo, {"tests/test_val.py": _case("self.assertEqual(value.VALUE, 2)", header),
                           "tests/test_build_tools.py": _case("self.assertEqual(value.VALUE, 2)", header)})
            result = preflight.run_oracle_check(repo, "HEAD~1", "python3 -m unittest tests/test_val.py")
            self.assertEqual((result["reason"], result["base_clean"]), ("ok", 0), result)

            _git(repo, "submodule", "deinit", "-q", "-f", "deps/lib")
            for test, message in (("val", "submodules not initialized: deps/lib"), ("build_tools", "No module named 'value'")):
                result = preflight.run_oracle_check(repo, "HEAD~1", f"python3 -m unittest tests/test_{test}.py")
                self.assertEqual(result["reason"], "base_environment_broken", result)
                self.assertIn(message, result["detail"])

    def test_shallow_submodule_bump_fetches_base_commit_without_alternates(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lib, repo, clone = root / "lib", root / "repo", root / "clone"
            _commit(lib, {"value.py": "VALUE = 1\n"})
            header = "import sys; sys.path.insert(0, 'deps/lib'); import value"
            repo.mkdir()
            _git(repo, "init", "-q")
            _git(repo, "-c", "protocol.file.allow=always", "submodule", "add", "-q", f"file://{lib}", "deps/lib")
            _commit(repo, {"tests/test_val.py": _case("self.assertEqual(value.VALUE, 1)", header)})
            for v in (2, 3, 4):
                _commit(lib, {"value.py": f"VALUE = {v}\n"})
            _git(repo / "deps/lib", "fetch", "-q", "origin")
            _git(repo / "deps/lib", "checkout", "-q", "origin/HEAD")
            _commit(repo, {"tests/test_val.py": _case("self.assertEqual(value.VALUE, 4)", header)})

            # Clone shallowly with depth=2 on both superproject and submodule so the base submodule SHA is absent locally.
            _git(root, "-c", "protocol.file.allow=always", "clone", "-q", "--depth=2", "--recurse-submodules",
                 "--shallow-submodules", f"file://{repo}", str(clone))
            base_sha = preflight._git(clone, "ls-tree", "HEAD~1", "deps/lib").split()[2]
            self.assertNotEqual(
                subprocess.run(["git", "cat-file", "-e", f"{base_sha}^{{commit}}"], cwd=clone / "deps/lib", capture_output=True).returncode,
                0,
            )
            with patch.dict(os.environ, {"GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "protocol.file.allow", "GIT_CONFIG_VALUE_0": "always"}):
                result = preflight.run_oracle_check(clone, "HEAD~1", "python3 -m unittest tests/test_val.py")
            self.assertEqual((result["reason"], result["base_clean"]), ("ok", 0), result)

    def test_static_assertion_and_new_test_file_with_platform_skip(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _commit(repo, {"packages/x.py": "VAL = 1\n"})
            _commit(repo, {
                "packages/x.py": "VAL = 2\n",
                "tests/test_new_mod.py": (
                    "import unittest\nfrom packages import x\n"
                    "class T(unittest.TestCase):\n"
                    "    def test_real(self): self.assertEqual(x.VAL, 2)\n"
                    "    @unittest.skip('win32 only')\n"
                    "    def test_other_os(self): pass\n"
                ),
            })
            res = preflight.run_oracle_check(repo, "HEAD~1", "python3 -m unittest tests/test_new_mod.py")
            self.assertEqual((res["reason"], res["base_clean"]), ("ok", "new test file"), res)
            static_fail = preflight.OracleRun(1, "pal/a.c:10:1: error: static assertion failed: bad size\n")
            self.assertEqual(preflight.broken_environment(static_fail, repo, "HEAD~1"), "")
            mixed_fail = preflight.OracleRun(
                1, "FAILED (failures=2, errors=1)\nFileNotFoundError: [Errno 2] No such file or directory: 'pixi'\n"
            )
            self.assertEqual(preflight.broken_environment(mixed_fail, repo, "HEAD~1"), "")

    def test_live_suites_fail_in_strict_runs_and_skip_elsewhere(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            for folder in ("scripts", "tests"):
                shutil.copytree(ROOT / folder, root / folder, ignore=shutil.ignore_patterns("__pycache__", "golden"))
            for test in ("visual_regression.LiveHeadlessVulkanTests", "glb_textures.GlbTextureTests", "text_latin1.LiveTextTests"):
                command = [sys.executable, "-m", "unittest", f"tests.test_{test}"]
                for strict in ({"CI": "true"}, {"MALPHAS_STRICT": "1"}, {}):
                    with self.subTest(test, strict=strict):
                        env = {k: v for k, v in os.environ.items() if k not in ("CI", "MALPHAS_STRICT")} | strict
                        run = subprocess.run(command, cwd=root, env=env, capture_output=True, text=True, check=False)
                        self.assertIn("not built" if strict else "OK (skipped=", run.stderr)
                        self.assertEqual(run.returncode, int(bool(strict)), run.stderr)
            host = root / "host"
            host.write_text("#!/bin/sh\necho VK_RC=-9\n", encoding="utf-8")
            host.chmod(0o755)
            with patch.dict(os.environ, {"CI": "true"}), self.assertRaisesRegex(AssertionError, "No Vulkan device"):
                test_linux_packaging._has_vulkan_gpu(host, dict(os.environ), root)
            with patch.dict(os.environ, {"CI": "", "MALPHAS_STRICT": ""}):
                self.assertFalse(test_linux_packaging._has_vulkan_gpu(host, dict(os.environ), root))

    def test_a_product_change_needs_an_oracle_or_a_reason(self):
        python, native = "Oracle: python3 -m unittest tests/test_preflight.py", "Oracle: `pixi run --frozen check`"
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td)
            _commit(repo, {"pixi.toml": '[tasks]\ncheck = "true"\n', "README.md": "a\n"})
            _commit(repo, {"README.md": "b\n"})
            _commit(repo, {"packages/a.mojo": "pass\n"})
            for base, title, body, job in (
                ("HEAD~1", "fix(a): b", "Text.", None),
                ("HEAD~1", "feat: b", "<!-- Oracle: none (reason in a comment) -->", None),
                ("HEAD~1", "perf: b", "Oracle:\n- I ran it by hand\n", None),
                ("HEAD~1", "fix: b", "Oracle: none", None),
                ("HEAD~1", "fix: b", "Oracle: none (<reason>)", None),
                ("HEAD~1", "fix: b", "Oracle: make test", None),
                ("HEAD~1", "refactor: b", "Oracle: pixi run absent-task", None),
                ("HEAD~1", "fix: b", f"{python}\n{native}\n", None),
                ("HEAD~1", "fix: b", "Oracle: none (deletes an unused header)\r\n", "none"),
                ("HEAD~1", "refactor: b", "Text.", "none"),
                ("HEAD~2", "docs: b", "Text.", "none"),
                ("HEAD~1", "fix: b", f"Text.\r\n{python}\r\nMore.\r\n", "python"),
                ("HEAD~1", "fix: b", native, "native"),
            ):
                with self.subTest(title=title, body=body):
                    plan = preflight.plan_oracle(repo, base, title, body)
                    self.assertEqual(None if plan["error"] else plan["job"], job, plan)

            output = repo / "github_output"
            for body, rc, written in (("Text.", 1, ""), (native, 0, "oracle=native\n")):
                env = {"PR_TITLE": "fix: b", "PR_BODY": body, "GITHUB_OUTPUT": str(output)}
                output.write_text("", encoding="utf-8")
                with patch.dict(os.environ, env), contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                    self.assertEqual(preflight.main(["--root", str(repo), "--base", "HEAD~1", "--pr-oracle", "python"]), rc)
                self.assertEqual(output.read_text(encoding="utf-8"), written)

    def test_extract_oracle_and_consumer_from_pr_body(self):
        body = (
            "Fix bug.\n\n"
            "Oracle: python3 -m unittest tests/test_contribution_docs.py\n"
            "Consumer: packages/physics/world.mojo:PhysicsWorld\n"
            "Scope-exception: split would leave half-wired ABI\n"
        )
        self.assertEqual(preflight.extract_oracle_command(body), "python3 -m unittest tests/test_contribution_docs.py")
        self.assertEqual(preflight.extract_consumers(body), ["packages/physics/world.mojo:PhysicsWorld"])
        self.assertEqual(preflight.extract_scope_exception(body), "split would leave half-wired ABI")
        self.assertIsNone(preflight.extract_oracle_command("Oracle:\n- prose bullet without command\n"))

    def test_pr_governance_scope_and_consumer_gates(self):
        with tempfile.TemporaryDirectory() as td:
            repo = Path(td) / "repo"
            (repo / "packages" / "demo").mkdir(parents=True)
            (repo / "runtime" / "player").mkdir(parents=True)
            (repo / "tests").mkdir(parents=True)
            (repo / "docs").mkdir(parents=True)
            (repo / "packages" / "demo" / "a.mojo").write_text("def helper():\n    pass\n", encoding="utf-8")
            (repo / "runtime" / "player" / "entry_player.mojo").write_text(
                "from demo.a import helper\ndef main():\n    helper()\n", encoding="utf-8"
            )
            _git(repo, "init", "-q")
            _git(repo, "add", ".")
            _git(repo, "commit", "-qm", "base")

            # Add 700 lines of tests and docs (ignored by SCOPE-001) + orphan function without touching helper.
            (repo / "tests" / "test_big.py").write_text("\n".join(f"x_{i} = {i}" for i in range(400)) + "\n", encoding="utf-8")
            (repo / "docs" / "NOTES.md").write_text("\n".join(f"line {i}" for i in range(400)) + "\n", encoding="utf-8")
            (repo / "packages" / "demo" / "a.mojo").write_text(
                "def helper():\n    pass\ndef orphan():\n    pass\n", encoding="utf-8"
            )
            _git(repo, "add", ".")
            _git(repo, "commit", "-qam", "feat small product + big tests")

            # Missing Consumer: on feat touching Mojo fails.
            miss = preflight.check_pr_governance(repo, "HEAD~1", "feat(demo): add helper", "Summary.", max_product_lines=10)
            self.assertFalse(miss["ok"])
            self.assertEqual(miss["product_added_lines"], 2)
            self.assertTrue(any("CONSUMER-001" in e for e in miss["errors"]), miss)

            # Orphan Consumer: fails.
            bad_c = preflight.check_pr_governance(
                repo, "HEAD~1", "feat(demo): add orphan", "Consumer: packages/demo/a.mojo:orphan\n", max_product_lines=10
            )
            self.assertFalse(bad_c["ok"])
            self.assertTrue(any("CONSUMER-001" in e for e in bad_c["errors"]), bad_c)

            # Citing an untouched existing product symbol on feat fails.
            stale_c = preflight.check_pr_governance(
                repo, "HEAD~1", "feat(demo): add orphan", "Consumer: packages/demo/a.mojo:helper\n", max_product_lines=10
            )
            self.assertFalse(stale_c["ok"])
            self.assertTrue(any("CONSUMER-001" in e for e in stale_c["errors"]), stale_c)

            # A workflow is a consumer of tooling, and does not stand in for the symbol that a Mojo feat adds.
            _commit(repo, {".github/workflows/ci.yml": "jobs:\n"})
            for title, accepted in (("fix(ci): run gate", True), ("feat(demo): add orphan", False)):
                ci = preflight.check_pr_governance(repo, "HEAD~2", title, "Consumer: .github/workflows/ci.yml\n", max_product_lines=10)
                self.assertEqual(ci["ok"], accepted, ci)

            # Wiring a touched product function passes (tests and docs do not trip SCOPE-001).
            (repo / "packages" / "demo" / "a.mojo").write_text(
                "def helper():\n    wired()\ndef wired():\n    pass\n", encoding="utf-8"
            )
            _git(repo, "commit", "-qam", "wire new product symbol")
            ok_c = preflight.check_pr_governance(
                repo, "HEAD~1", "feat(demo): wire symbol", "Consumer: packages/demo/a.mojo:wired\n", max_product_lines=10
            )
            self.assertTrue(ok_c["ok"], ok_c)

            # Empty Scope-exception: must not swallow the next line.
            self.assertIsNone(preflight.extract_scope_exception("Scope-exception:\n## Next Heading\n"))

            # Exceeding product cap without Scope-exception fails; with Scope-exception passes.
            (repo / "packages" / "demo" / "a.mojo").write_text(
                "def helper():\n" + "".join(f"    var v{i} = {i}\n" for i in range(20)), encoding="utf-8"
            )
            _git(repo, "commit", "-qam", "big product")
            over = preflight.check_pr_governance(
                repo, "HEAD~1", "fix(demo): grow helper", "Summary.", max_product_lines=10
            )
            self.assertFalse(over["ok"])
            self.assertTrue(any("SCOPE-001" in e for e in over["errors"]), over)

            exc = preflight.check_pr_governance(
                repo, "HEAD~1", "fix(demo): grow helper", "Scope-exception: single atomic state change\n", max_product_lines=10
            )
            self.assertTrue(exc["ok"], exc)


if __name__ == "__main__":
    unittest.main()
