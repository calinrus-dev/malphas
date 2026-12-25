"""The build scripts name a compiler that is too old, target a portable CPU and stay within free memory."""

import contextlib
import io
import os
import platform
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipIf(os.name == "nt", "shell stubs need a POSIX host")
class CompilerFloor(unittest.TestCase):
    def build(self, script: str, version: str) -> subprocess.CompletedProcess:
        with tempfile.TemporaryDirectory() as directory:
            stubs = {"mojo": "echo mojo ran; exit 3", "clang": f"echo '{version}'", "opt": f"echo '{version}'"}
            for name, body in stubs.items():
                stub = Path(directory) / name
                stub.write_text(f"#!/bin/sh\n{body}\n")
                stub.chmod(0o755)
            args = ["--out", str(Path(directory) / "sdk")] if script == "build_sdk.py" else ["--entry", "player"]
            return subprocess.run([sys.executable, str(ROOT / "scripts" / script), *args],
                                  env={**os.environ, "PATH": directory}, capture_output=True, text=True)

    def test_old_or_unknown_compilers_stop_before_mojo(self):
        cases = ["Ubuntu clang version 18.1.3 (1ubuntu1)", "clang version 22.1.8", "cc (GCC) 16.2.1"]
        for script in ["build_core.py", "build_sdk.py"]:
            for version in cases:
                with self.subTest(script=script, version=version):
                    result = self.build(script, version)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertNotIn("mojo ran", result.stdout)
                    self.assertEqual(len(result.stderr.strip().splitlines()), 1, result.stderr)
                    for part in ["LLVM 23 or later", version, "clang"]:
                        self.assertIn(part, result.stderr)

    def test_llvm_23_reaches_the_mojo_build(self):
        sys.path.insert(0, str(ROOT / "scripts"))
        from build_core import require_llvm

        for output in ["clang version 23.1.7", "LLVM (http://llvm.org/):\n  LLVM version 24.0.0"]:
            with self.subTest(output=output), tempfile.TemporaryDirectory() as directory:
                tool = Path(directory) / "tool"
                tool.write_text(f"#!/bin/sh\necho '{output}'\n")
                tool.chmod(0o755)
                require_llvm(str(tool))


@unittest.skipUnless(sys.platform == "linux" and platform.machine() == "x86_64", "Linux x86-64 link path")
class HostCore(unittest.TestCase):
    def test_portable_cpu_and_a_library_published_only_when_complete(self):
        sys.path.insert(0, str(ROOT / "scripts"))
        import build_core

        stubs = {
            "mojo": 'echo "$@" > "$STUB/mojo.args"; while [ "$1" != -o ]; do shift; done; : > "$2"',
            "clang": 'case "$1" in --version) echo "clang version 23.1.7"; exit;; esac\n'
                     'link=0; for a; do [ "$a" = -shared ] && link=1; [ "$p" = -o ] && out=$a; p=$a; done\n'
                     'printf partial > "$out"; [ $link = 0 ] || { [ ! -e "$STUB/fail" ] && printf new > "$out"; }',
            "llvm-nm": "true",
            "llvm-readelf": "true",
        }
        for fails in (True, False):
            with self.subTest(link_fails=fails), tempfile.TemporaryDirectory() as directory:
                stub = Path(directory)
                for name, body in stubs.items():
                    (stub / name).write_text(f"#!/bin/sh\n{body}\n")
                    (stub / name).chmod(0o755)
                if fails:
                    (stub / "fail").touch()
                core = build_core.host_core_lib("player", root=stub)
                core.parent.mkdir(parents=True)
                core.write_bytes(b"old")
                env = {"PATH": f"{stub}:/usr/bin:/bin", "STUB": str(stub)}
                with patch.dict(os.environ, env, clear=True), patch.object(build_core, "ROOT", stub), \
                        patch.object(sys, "argv", ["build_core", "--entry", "player"]), \
                        patch.object(build_core.shutil, "which", lambda name: str(stub / name)
                                     if (stub / name).exists() else None), \
                        contextlib.redirect_stdout(io.StringIO()):
                    if fails:
                        with self.assertRaises(subprocess.CalledProcessError):
                            build_core.main()
                    else:
                        self.assertEqual(build_core.main(), 0)
                self.assertEqual(core.read_bytes(), b"old" if fails else b"new")
                self.assertEqual(sorted(p.name for p in core.parent.glob("*.so*")), [core.name])
                self.assertIn("--target-cpu x86-64-v3", (stub / "mojo.args").read_text())


class WorkbenchShards(unittest.TestCase):
    def test_only_shards_that_fit_in_memory_run_together(self):
        with patch.object(sys, "path", [str(ROOT / "scripts"), *sys.path]):
            from run_workbench_tests import shards_in_memory
        with tempfile.TemporaryDirectory() as directory:
            meminfo = Path(directory) / "meminfo"
            self.assertEqual(shards_in_memory(4, meminfo), 4)
            for free_gib, shards, suites in ((3, 1, 1), (10, 1, 4), (15, 2, 7), (64, 4, 20)):
                meminfo.write_text(f"MemTotal: 65536000 kB\nMemAvailable:   {free_gib << 20} kB\n")
                self.assertEqual(shards_in_memory(4, meminfo), shards, free_gib)
                self.assertEqual(shards_in_memory(20, meminfo, mib=2100), suites, free_gib)
