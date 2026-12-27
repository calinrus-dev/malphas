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
        )
        self.assertEqual(preflight.extract_oracle_command(body), "python3 -m unittest tests/test_contribution_docs.py")
        self.assertEqual(preflight.extract_consumers(body), ["packages/physics/world.mojo:PhysicsWorld"])
        self.assertIsNone(preflight.extract_oracle_command("Oracle:\n- prose bullet without command\n"))


if __name__ == "__main__":
    unittest.main()
