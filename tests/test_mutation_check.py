"""Mutants stay inside the diff, strong tests kill them, weak tests let them survive, and the checkout stays clean."""

import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

import mutation_check as mutation  # noqa: E402

BASE = "def untouched(a, b):\n    return a < b\n"
LOOKUP = """

def lookup(items, index):
    # index < 0 or index >= len(items) is out of range
    if index < 0 or index >= len(items):
        return None
    return items[index]
"""
STRONG = """from lookup import lookup
assert [lookup([5, 6], i) for i in (-1, 0, 1, 2)] == [None, 5, 6, None]
"""


def mutate(path: str, line: str) -> set[str]:
    strip = mutation.strip_mojo_comments_and_strings if path.endswith(mutation.INDENTED) else mutation.strip_c_comments_and_strings
    return {m.apply(line) for m in mutation.line_mutants(path, 1, line, strip(line))}


def is_running(pid: str) -> bool:
    """A killed child can stay as a zombie when nothing reaps it."""
    try:
        return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0] not in "ZX"
    except OSError:
        return False


class MutationTest(unittest.TestCase):
    def test_operators(self):
        cases = [
            ("a.py", "if a < b and c:", {"if a <= b and c:", "if a < b or c:"}),
            ("a.py", "if not items:", {"if not (not items):"}),
            ("a.py", 'if "a" in b:', {'if not ("a" in b):'}),
            ("a.py", "elif m := find(x[2:]):", {"elif not (m := find(x[2:])):"}),
            ("a.py", "names = {k: v for k in x if k}", set()),
            ("a.py", "return x[1:] + y", {"return x[0:] + y", "return x[1:] - y"}),
            ("a.py", 'log("a < b == 0")  # x or 1', set()),
            ("a.py", 'if __name__ == "__main__":', set()),
            ("a.mojo", "if ptr: return False", {"if not (ptr): return False", "if ptr: return True"}),
            ("a.mojo", "def f[T: Movable](x: T) -> Int:", set()),
            ("a.c", "if (!ptr) return;", {"if (!(!ptr)) return;", "if (!ptr) ;"}),
            ("a.c", "} else if (f(n)) {", {"} else if (!(f(n))) {"}),
            ("a.c", "if (n >= CAP || !p) {", {"if (n > CAP || !p) {", "if (n >= CAP && !p) {"}),
            ("a.c", "n += 1u << 0x10;", {"n -= 1u << 0x10;", "n += 0u << 0x10;"}),
            ("a.h", "#include <stdint.h>", set()),
            ("a.slang", "StructuredBuffer<float> v = w->x * 0.5;", set()),
            ("a.slang", "return a != b;", {"return a == b;"}),
        ]
        for path, line, expected in cases:
            with self.subTest(line):
                self.assertEqual(mutate(path, line), expected)

    def test_added_lines_follow_hunk_counts(self):
        diff = "--- a/x.c\n+++ b/x.c\n@@ -1 +1,2 @@\n--- a/old\n+++ b/fake.c\n+b\n@@ -9,2 +10,0 @@\n-c\n-d\n@@ -20,0 +19 @@\n+e\n"
        self.assertEqual(mutation.added_lines(diff), {"x.c": [1, 2, 19]})

    def test_selection_prefers_guards_and_spreads(self):
        body = "".join(f"n = n + {i + 2}\n" for i in range(30)) + "".join(f"if n < {i + 2}: n = m\n" for i in range(30))
        files = {"a.py": (body, list(range(1, 61)))}
        picked = mutation.select_mutants(files, 10)
        self.assertEqual([m.line for m in picked], list(range(31, 61, 3)))
        self.assertEqual(len(mutation.select_mutants(files, 40)), 40)


class EndToEndTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.git("init", "-q")
        self.commit({"lookup.py": BASE})
        self.commit({"lookup.py": BASE + LOOKUP, "test_lookup.py": STRONG})

    def git(self, *args: str) -> str:
        identity = ("-c", "user.name=test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false")
        return subprocess.run(["git", *identity, *args], cwd=self.root, check=True, capture_output=True, text=True).stdout

    def commit(self, files: dict[str, str]) -> None:
        for name, text in files.items():
            (self.root / name).write_text(text, encoding="utf-8")
        self.git("add", ".")
        self.git("commit", "-qm", "edit")

    def write_bytes(self, name: str, text: str) -> None:
        (self.root / name).write_bytes(text.encode())
        self.commit({})

    def check(self, command: str, *args: str) -> subprocess.CompletedProcess:
        result = subprocess.run(
            [sys.executable, str(ROOT / "scripts/mutation_check.py"), "--root", str(self.root), "--base", "HEAD^",
             "--test-cmd", command, *args],
            capture_output=True, text=True,
        )
        self.assertEqual(self.git("status", "--porcelain"), self.expected_status)
        return result

    expected_status = ""

    def test_strong_test_kills_every_mutant(self):
        result = self.check(f"{sys.executable} test_lookup.py", "--min-kill-rate", "100")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PASS MUTATION | killed=4 survived=0 timeout=0 not_run=0 rate=100.0%", result.stdout)

    def test_weak_test_lets_mutants_survive(self):
        weak = f"{sys.executable} -c 'import lookup; lookup.lookup([5], 0)'"
        result = self.check(weak)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("SURVIVED lookup.py:7: `>=` -> `>`", result.stdout)
        self.assertIn("+ if index < 0 or index > len(items):", result.stdout)
        self.assertNotIn("lookup.py:2:", result.stdout)

        result = self.check("true", "--min-kill-rate", "50")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("FAIL MUTATION | killed=0 survived=4 timeout=0 not_run=0 rate=0.0%", result.stdout)

    def test_time_limits(self):
        started = time.monotonic()
        result = self.check("grep -q ' index >= len(items):' lookup.py || sleep 30", "--timeout", "1")
        self.assertIn("killed=0 survived=3 timeout=1 not_run=0 rate=25.0%", result.stdout)
        result = self.check("sleep 0.4", "--jobs", "1", "--budget", "1.5", "--min-kill-rate", "1")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertRegex(result.stdout, r"killed=0 survived=[12] timeout=0 not_run=[23] rate=0\.0%")
        self.assertLess(time.monotonic() - started, 15)

    def test_hung_run_leaves_no_process(self):
        pids = self.root.parent / f"{self.root.name}.pids"
        self.addCleanup(pids.unlink, missing_ok=True)
        # The second child has its own session, so a signal to the group of the shell misses it.
        hang = f"(sleep 300 & echo $! >> {pids}; setsid sleep 300 & echo $! >> {pids}; wait)"
        result = self.check(f"grep -q 'if index < 0 ' lookup.py || {hang}", "--timeout", "1", "--max-mutants", "2")
        self.assertIn("killed=0 survived=1 timeout=1 not_run=0 rate=50.0%", result.stdout, result.stderr)
        alive = [pid for pid in pids.read_text().split() if is_running(pid)]
        self.assertEqual((len(pids.read_text().split()), alive), (2, []))

    def test_sigkill_from_outside_is_not_a_kill(self):
        killed = "grep -q ' index >= len(items):' lookup.py || "
        for command in ("kill -KILL $$", "sh -c 'kill -KILL $$'"):
            result = self.check(killed + command, "--min-kill-rate", "1")
            self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
            self.assertIn("killed=0 survived=3 timeout=0 not_run=1 rate=0.0%", result.stdout)

    def test_line_endings_are_kept(self):
        base = "TEXT = 'a\rb'\r\n"
        self.write_bytes("crlf.py", base)
        self.write_bytes("crlf.py", base + "def low(n):\r\n    return n < 5\r\n")
        only_lf = "import sys; d = open('crlf.py', 'rb').read(); sys.exit(d.count(b'\\r\\n') != 3 or d.count(b'\\r') != 4)"
        result = self.check(f'{sys.executable} -c "{only_lf}"')
        self.assertIn("SURVIVED crlf.py:3: `<` -> `<=`\n         - return n < 5\n         + return n <= 5\n", result.stdout, result.stderr)
        self.assertIn("survived=1 ", result.stdout)

    def test_symlinks_are_not_mutated(self):
        outside = self.root.parent / f"{self.root.name}-1 < 2.py"
        self.addCleanup(outside.unlink, missing_ok=True)
        outside.write_text("flag = 1 < 2\n", encoding="utf-8")
        (self.root / "link.py").symlink_to(outside)
        self.commit({"other.py": "value = 1 < 3\n"})
        result = self.check(f"grep -q '^flag = 1 < 2$' '{outside}'")
        self.assertNotIn("link.py", result.stdout)
        self.assertIn("SURVIVED other.py:1: `<` -> `<=`", result.stdout, result.stderr)
        self.assertEqual(outside.read_text(encoding="utf-8"), "flag = 1 < 2\n")

    def test_uncommitted_edits_are_kept_out_of_the_run(self):
        (self.root / "lookup.py").write_text("raise SystemExit(1)\n", encoding="utf-8")
        self.expected_status = " M lookup.py\n"
        result = self.check(f"{sys.executable} test_lookup.py")
        self.assertIn("killed=4", result.stdout, result.stderr)

    def test_submodules_and_environment_are_linked(self):
        for name in ("dep/lib", ".pixi/env"):
            (self.root / name).parent.mkdir()
            (self.root / name).touch()
        self.git("update-index", "--add", "--cacheinfo", f"160000,{self.git('rev-parse', 'HEAD').strip()},dep")
        self.git("commit", "-qm", "submodule")
        self.expected_status = "?? .pixi/\n"
        result = self.check("test -f dep/lib && test -f .pixi/env", "--base", "HEAD~2")
        self.assertIn("survived=4", result.stdout, result.stderr)

    def test_invalid_runs_are_errors(self):
        result = self.check("echo broken fixture; false")
        self.assertEqual(result.returncode, 2)
        self.assertIn("broken fixture", result.stderr)
        self.assertEqual(self.check("true", "--base", "missing").returncode, 2)
        result = self.check("false", "--base", "HEAD")
        self.assertEqual((result.returncode, "no mutable lines" in result.stdout), (0, True))


    def test_kill_run_skips_reaped_pid_and_matches_exact_env(self):
        dummy = subprocess.Popen([sys.executable, "-c", "pass"], start_new_session=True)
        dummy.wait(timeout=5)
        self.assertIsNotNone(dummy.returncode)

        marker = f"MUTATION_RUN_{uuid.uuid4().hex}"
        target = subprocess.Popen(
            ["sleep", "300"],
            env=os.environ | {marker: "1"},
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        decoy = subprocess.Popen(
            ["sleep", "300"],
            env=os.environ | {"FOO": f"{marker}=1"},
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        for proc in (target, decoy):
            def _cleanup(p=proc):
                if p.poll() is None:
                    try:
                        os.kill(p.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    p.wait(timeout=5)
            self.addCleanup(_cleanup)

        self.assertTrue(is_running(str(target.pid)))
        self.assertTrue(is_running(str(decoy.pid)))
        with mock.patch.object(mutation.os, "killpg") as killpg_mock:
            mutation.kill_run(dummy, marker)
            killpg_mock.assert_not_called()

        deadline = time.monotonic() + 2.0
        while is_running(str(target.pid)) and time.monotonic() < deadline:
            time.sleep(0.02)
        self.assertFalse(is_running(str(target.pid)))
        self.assertEqual(target.wait(timeout=5), -signal.SIGKILL)
        self.assertTrue(is_running(str(decoy.pid)))

if __name__ == "__main__":
    unittest.main()
