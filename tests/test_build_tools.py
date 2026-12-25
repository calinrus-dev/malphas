"""Shader cache recovery and single-CPU builds, with stub compilers in place of slangc and mojo."""

import contextlib
import faulthandler
import io
import os
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import build_shaders
import check_standalone_packages
import package_dist
import verify_abi

# Writes source + header as the module. MIDBUILD_EDIT replaces the header once it has been read.
SLANGC = """import os, sys
from pathlib import Path
args = sys.argv[1:]
src, out = Path(args[0]), Path(args[args.index("-o") + 1])
header = src.with_name("common.slang")
text = src.read_text() + header.read_text()
if "-depfile" in args:
    if "MIDBUILD_EDIT" in os.environ:
        header.write_text(os.environ["MIDBUILD_EDIT"])
    Path(args[args.index("-depfile") + 1]).write_text(f"{out}: {src} {header}\\n")
out.write_text(text)
"""
MOJO = """import sys
from pathlib import Path
if "-o" in sys.argv:
    Path(sys.argv[sys.argv.index("-o") + 1]).touch()
"""


class BuildToolsTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        for name, body in (("slangc", SLANGC), ("mojo", MOJO)):
            tool = self.root / "bin" / name
            tool.parent.mkdir(exist_ok=True)
            tool.write_text(f"#!{sys.executable}\n{body}", encoding="utf-8")
            tool.chmod(0o755)
        self.header = self.root / "shaders" / "common.slang"
        self.header.parent.mkdir()
        self.header.write_text("old", encoding="utf-8")
        targets = []
        for name in "abc":
            (self.root / "shaders" / f"{name}.slang").write_text(name, encoding="utf-8")
            targets.append((f"shaders/{name}.slang", "main", "compute", f"{name}.spv", (), False))
        self.out = self.root / "build" / "shaders"
        self.cache = self.root / "build" / "shaders.json"
        for patch in (
            mock.patch.multiple(build_shaders, ROOT=self.root, OUT_DIR=self.out, TARGETS=tuple(targets), PROBE_TARGETS=()),
            mock.patch.dict(os.environ, PATH=str(self.root / "bin")),
        ):
            patch.start()
            self.addCleanup(patch.stop)

    def build(self) -> str:
        with contextlib.redirect_stdout(io.StringIO()) as stdout:
            self.assertEqual(build_shaders.main(), 0)
        return stdout.getvalue()

    def modules(self) -> list[str]:
        return [path.read_text(encoding="utf-8") for path in sorted(self.out.glob("*.spv"))]

    def test_corrupt_shader_cache_rebuilds_every_module(self):
        self.build()
        valid = self.cache.read_bytes()
        for content in (b"", valid[:len(valid) // 2], valid[:-1], b"\0" * 64, b"\xff\xfe{"):
            with self.subTest(content=content[:16]):
                self.cache.write_bytes(content)
                self.assertIn("compiled 3 SPIR-V modules", self.build())
                self.assertIn("compiled 0 SPIR-V modules, kept 3", self.build())

    def test_header_edited_during_build_is_not_reused(self):
        with mock.patch.dict(os.environ, MIDBUILD_EDIT="new"):
            self.build()
        self.assertTrue(any(text.endswith("old") for text in self.modules()))
        self.build()
        self.assertEqual(self.modules(), ["anew", "bnew", "cnew"])
        self.assertIn("kept 3", self.build())

    def test_header_edited_while_hashing_is_not_reused(self):
        self.build()
        self.header.write_text("mid", encoding="utf-8")
        digest = build_shaders.Module._digest

        def edit_then_digest(module, deps):
            if module.dst.read_text(encoding="utf-8").endswith("mid"):
                self.header.write_text("new", encoding="utf-8")
            return digest(module, deps)

        with mock.patch.object(build_shaders.Module, "_digest", edit_then_digest):
            self.build()
        self.build()
        self.assertEqual(self.modules(), ["anew", "bnew", "cnew"])

    def test_one_worker_finishes_every_pool(self):
        for name, src_root, _ in package_dist.STANDALONE_PACKAGES:
            package = self.root / src_root / name
            package.mkdir(parents=True)
            (package / "__init__.mojo").touch()
        for spec in check_standalone_packages.PACKAGES:
            for test in filter(None, (spec.test_relpath, *spec.more_tests)):
                (self.root / test).parent.mkdir(parents=True, exist_ok=True)
                (self.root / test).touch()
        faulthandler.dump_traceback_later(120, exit=True)  # A deadlocked pool cannot be joined
        self.addCleanup(faulthandler.cancel_dump_traceback_later)
        with (
            mock.patch.object(os, "process_cpu_count", lambda: 1, create=True),
            mock.patch.object(package_dist, "ROOT", self.root),
            mock.patch.object(sys, "argv", ["check_standalone_packages.py", "--root", str(self.root)]),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            self.assertIn("compiled 3", self.build())
            built = package_dist.build_standalone_packages(self.root / "dist" / "packages")
            self.assertEqual([path.stem for path in built if path.is_file()], [name for name, *_ in package_dist.STANDALONE_PACKAGES])
            self.assertEqual(check_standalone_packages.main(), 0)
            self.link_and_run()

    def link_and_run(self) -> None:
        cc = shutil.which("cc", path=os.defpath)
        if cc is None:
            self.skipTest("no system C compiler")
        main, part, exe = (self.root / name for name in ("main.c", "part.c", "gate"))
        main.write_text("int part(void); int main(void) { return part(); }\n", encoding="utf-8")
        part.write_text("int part(void) { return 0; }\n", encoding="utf-8")
        with mock.patch.dict(os.environ, PATH=os.defpath):
            gates = verify_abi.GateQueue(self.root / "objects")
            for _ in range(2):
                gates.compile([cc, "-std=c11", str(main), str(part), "-o", str(exe)])
                gates.run([str(exe)], check=True)
            gates.finish()


if __name__ == "__main__":
    unittest.main()
