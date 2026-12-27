"""Contract tests for scripts/preflight.py safe oracle runner and consumer verification."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

import preflight  # noqa: E402


def _git(cwd: Path, *args: str) -> None:
    identity = ("-c", "user.name=test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false")
    subprocess.run(["git", *identity, *args], cwd=cwd, check=True, capture_output=True)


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
            self.assertNotEqual(strong["base_rc"], 0)
            self.assertEqual(strong["head_rc"], 0)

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
