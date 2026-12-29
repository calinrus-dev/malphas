"""Shader cache recovery and single-CPU builds, with stub compilers in place of slangc and mojo."""

import contextlib
import faulthandler
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import build_core
import build_shaders
import check_standalone_packages
import new_project
import pack_project
import package_dist
import project_build
import project_editor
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
# Its version is the library folder that it was given. MOJO_ERROR makes it fail. MOJO_EDIT is saved while it compiles.
MOJO = """import os, sys
from pathlib import Path
print(os.environ.get("MODULAR_HOME"))
if "--version" in sys.argv:
    sys.exit(0)
if "-o" in sys.argv and "MOJO_ERROR" not in os.environ:
    Path(sys.argv[sys.argv.index("-o") + 1]).touch()
    if "MOJO_EDIT" in os.environ:
        Path(os.environ["MOJO_EDIT"]).write_text("# edited")
sys.exit(os.environ.get("MOJO_ERROR"))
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

    def test_workbench_and_pack_compile_a_project_alike(self):
        commands = []

        def compiler(cmd, **_):
            commands.append(cmd)
            Path(cmd[-1]).touch()
            return subprocess.CompletedProcess(cmd, 0, "", "")

        with (
            mock.patch.object(build_core.subprocess, "run", compiler),
            mock.patch.object(pack_project.shutil, "which", lambda name, **_: name),
            mock.patch.object(pack_project, "_assert_zero_editor_symbols"),
        ):
            project_editor.build(self.root, 1)
            for profile in pack_project.PROFILES:
                pack_project._compile_project_systems(self.root, "systems", profile, self.root / "out.so")
        flags = []
        for cmd in commands:
            stage = str(Path(cmd[-1]).parent)
            flags.append([part.replace(stage, "STAGE") for part in cmd[3:-1]])
        self.assertEqual([cmd[2] for cmd in commands], ["-O3", "-O1", "-O3"])  # Workbench, debug and release.
        self.assertEqual(flags[0], flags[1])
        self.assertEqual(flags[0], flags[2])
        includes = [Path(b).relative_to(build_core.ROOT).as_posix() for a, b in zip(flags[0], flags[0][1:])
                    if a == "-I" and b != "STAGE"]
        self.assertEqual(includes, ["packages", "modules", "runtime", "deps/stolas/src", "deps/phoenix/src"])

    def test_console_gets_the_place_of_the_first_error(self):
        (systems := self.root / "my game" / "systems").mkdir(parents=True)
        (self.root / "game_systems").symlink_to(systems)
        long = "cannot implicitly convert 'SIMD[DType.float32, 8]' value to 'Float64' in argument"
        for output, message in (
            (f"Imported from {self.root}/game_systems/__init__.mojo:3:\n{self.root}/game_systems/gameplay.mojo:51:18: error: "
             "use of unknown declaration 'yawn'\nmojo: error: failed to parse",
             "systems/gameplay.mojo:51: use of unknown declaration 'yawn'"),
            (f"{systems}/ai/boss.mojo:7:1: error: {long}", f"boss.mojo:7: {long}"[:79]),
            (f"{systems}/ai/boss.mojo:7:1: warning: unused\nld: error: undefined symbol", "undefined symbol"),
            ("", "mojo exited with code 1"),
        ):
            with self.subTest(message=message), mock.patch.dict(os.environ, MOJO_ERROR=output), \
                    contextlib.redirect_stderr(io.StringIO()) as terminal:
                project_editor.build(self.root, 7)
                self.assertEqual((self.root / "ready").read_text(encoding="ascii"), f"7 -1\n{message}\n")
                self.assertNotIn(str(self.root), terminal.getvalue())

    def test_systems_compile_again_only_after_a_change(self):
        project, engine = self.root / "my game", self.root / "engine"
        new_project.create_project(project)
        engine.mkdir()
        source = project / "systems" / "gameplay.mojo"
        starter = source.read_text(encoding="utf-8")

        def build() -> project_build.Build:
            with contextlib.redirect_stderr(io.StringIO()):
                return project_build.build_systems(project)

        with mock.patch.object(project_build, "mojo_include_flags", lambda: ["-I", str(engine)]):
            first = build()
            self.assertGreater(first.compile_s, 0.0)
            self.assertEqual(build()[:3], (first.library, 1, 0.0))
            source.write_text("# another game", encoding="utf-8")
            self.assertEqual(build().generation, 2)
            (engine / "ecs.mojo").write_text("# another engine", encoding="utf-8")
            self.assertEqual(build().generation, 3)
            os.environ["MODULAR_HOME"] = "another compiler"
            self.assertEqual(build().generation, 4)

            source.write_text("# broken", encoding="utf-8")
            with mock.patch.dict(os.environ, MOJO_ERROR=f"{source}:1:2: error: broken"):
                failed = build()
            self.assertEqual((failed.library, failed.generation), (None, 4))
            self.assertEqual(failed.diagnostics, [
                {"file": "systems/gameplay.mojo", "line": 1, "col": 2, "level": "error", "text": "broken"}])
            source.write_text("# another game", encoding="utf-8")
            self.assertEqual((build().generation, build().compile_s), (4, 0.0))
            source.write_text(starter, encoding="utf-8")
            with mock.patch.dict(os.environ, MOJO_EDIT=str(source)):
                self.assertEqual(build().generation, 5)
            self.assertEqual(build().compile_s, 0.0)
            source.write_text(starter, encoding="utf-8")
            self.assertEqual(build().generation, 6)
            self.assertEqual({file.name[:2] for file in first.library.parent.iterdir()}, {"3-", "4-", "5-", "6-"})

    def test_compiler_on_path_finds_its_library(self):
        os.environ.pop("MODULAR_HOME", None)
        self.assertEqual(build_core.run_mojo("--version").stdout, "None\n")
        (library := self.root / "share" / "max").mkdir(parents=True)
        self.assertEqual(build_core.run_mojo("--version").stdout, f"{library}\n")
        with mock.patch.dict(os.environ, MODULAR_HOME="activated"):
            self.assertEqual(build_core.run_mojo("--version").stdout, "activated\n")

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

    def test_gate_queue_rejects_compiled_test_that_never_runs(self):
        cc = shutil.which("cc", path=os.defpath)
        if cc is None:
            self.skipTest("no system C compiler")
        src, exe = self.root / "test_idle.c", self.root / "test_idle"
        src.write_text("int main(void) { return 0; }\n", encoding="utf-8")
        with mock.patch.dict(os.environ, PATH=os.defpath):
            gates = verify_abi.GateQueue(self.root / "objects")
            gates.compile([cc, "-std=c11", str(src), "-o", str(exe)])
            with self.assertRaises(SystemExit) as err:
                gates.finish()
        self.assertIn("EXEC-001 compiled but never run: test_idle", str(err.exception))

    def test_declared_spv_files_excludes_probes_and_checks_missing(self):
        import build_shaders
        import package_common

        shaders = self.root / "declared_shaders"
        shaders.mkdir()
        for target in build_shaders.TARGETS:
            (shaders / target[3]).write_bytes(b"spv")
        (shaders / "guide_probe.comp.spv").write_bytes(b"probe")
        (shaders / "stray.spv").write_bytes(b"stray")
        names = [p.name for p in package_common._declared_spv_files(shaders)]
        self.assertEqual(len(names), len({t[3] for t in build_shaders.TARGETS}))
        self.assertNotIn("guide_probe.comp.spv", names)
        self.assertNotIn("stray.spv", names)
        (shaders / build_shaders.TARGETS[0][3]).unlink()
        with self.assertRaises(RuntimeError):
            package_common._declared_spv_files(shaders)

    def test_core_stamp_skips_unchanged_and_invalidates_on_edit(self):
        pkg = self.root / "packages" / "math"
        pkg.mkdir(parents=True)
        vec = pkg / "vec.mojo"
        vec.write_text("comptime X = 1\n", encoding="utf-8")
        abi = self.root / "pal" / "malphas_abi.h"
        abi.parent.mkdir(parents=True)
        abi.write_text("#define MALPHAS_ABI_VERSION 2u\n", encoding="utf-8")
        out_lib = self.root / "build" / "host-editor" / "libmalphas_core.so"
        out_lib.parent.mkdir(parents=True)
        out_lib.write_bytes(b"\x7fELFstub")
        stamp_path = out_lib.parent / "build_stamp.json"

        with mock.patch.object(build_core, "_tool_version_line", return_value="test 1.0"):
            s1 = build_core.compute_core_stamp(self.root, "host", "editor", "mojo", "clang")
            self.assertEqual(s1["abi_version"], 2)
            self.assertFalse(build_core._stamp_matches(stamp_path, out_lib, s1))
            stamp_path.write_text(
                json.dumps({**s1, "output_size": out_lib.stat().st_size}),
                encoding="utf-8",
            )
            self.assertTrue(build_core._stamp_matches(stamp_path, out_lib, s1))
            fast = build_core.compute_core_stamp(self.root, "host", "editor", "mojo", "clang", fast_isel=True)
            self.assertFalse(build_core._stamp_matches(stamp_path, out_lib, fast))

            vec.write_text("comptime X = 2\n", encoding="utf-8")
            s2 = build_core.compute_core_stamp(self.root, "host", "editor", "mojo", "clang")
            self.assertFalse(build_core._stamp_matches(stamp_path, out_lib, s2))

            abi.write_text("#define MALPHAS_ABI_VERSION 3u\n", encoding="utf-8")
            s3 = build_core.compute_core_stamp(self.root, "host", "editor", "mojo", "clang")
            self.assertEqual(s3["abi_version"], 3)
            self.assertNotEqual(s3["digest"], s2["digest"])

    def lower_with_stubs(self, tools: tuple[str, ...], **options) -> tuple[list[Path], list[list[str]], mock.Mock]:
        ir_path = self.root / "core.ll"
        ir_path.write_text("; ir\n", encoding="utf-8")
        calls: list[list[str]] = []

        def fake_run(cmd, *args, **kwargs):
            calls.append(list(cmd))
            out = Path(cmd[cmd.index("-o") + 1])
            if cmd[0] == "/fake/llvm-split":
                for i in range(int(cmd[cmd.index("-j") + 1])):
                    Path(f"{out}{i}").write_bytes(b"BC")
            else:
                out.write_bytes(b"OUT")
            return subprocess.CompletedProcess(cmd, 0)

        executor = build_core.concurrent.futures.ThreadPoolExecutor
        with (
            mock.patch.object(shutil, "which", side_effect=lambda k: f"/fake/{k}" if k in tools else None),
            mock.patch.object(subprocess, "run", side_effect=fake_run),
            mock.patch.object(os, "cpu_count", return_value=16),
            mock.patch.object(build_core.concurrent.futures, "ThreadPoolExecutor", side_effect=executor) as pool,
            contextlib.redirect_stdout(io.StringIO()),
        ):
            objs = build_core._lower_ir_to_obj("/fake/clang", ir_path, self.root / "core.o", extra_flags=["-fPIC"], **options)
        return objs, calls, pool

    def test_lower_ir_uses_llvm_split_when_available(self):
        tools = ("opt", "llvm-split")
        for options, level, workers in (
            ({"fast_isel": True}, "-O0", 12),
            ({"fast_isel": True, "split_opt": True}, "-O0", 12),
            ({"fast_isel": False, "split_opt": True}, "-O3", 4),
        ):
            with self.subTest(options=options):
                objs, calls, pool = self.lower_with_stubs(tools, **options)
                self.assertEqual([c[0] for c in calls[:2]], ["/fake/opt", "/fake/llvm-split"])
                clang_calls = calls[2:]
                self.assertEqual((len(objs), len(clang_calls)), (12, 12))
                self.assertTrue(all("-x" in c and "ir" in c and level in c for c in clang_calls))
                pool.assert_called_once_with(max_workers=workers)

    def test_lower_ir_compiles_one_object_without_split(self):
        for tools, split_opt in (((), True), (("opt",), True), (("llvm-split",), True), (("opt", "llvm-split"), False)):
            with self.subTest(tools=tools, split_opt=split_opt):
                objs, calls, pool = self.lower_with_stubs(tools, fast_isel=False, split_opt=split_opt)
                self.assertEqual(objs, [self.root / "core.o"])
                self.assertIn("-O3", calls[-1])
                pool.assert_not_called()

    def test_release_rejects_a_fast_isel_editor(self):
        lib = self.root / "libmalphas_core.so"
        lib.write_bytes(b"core")
        for name, stamp, accepted in (
            ("missing", None, False),
            ("corrupt", "{", False),
            ("fast-isel", json.dumps({"opt_mode": "fast-isel", "output_size": 4}), False),
            ("other size", json.dumps({"opt_mode": "O3", "output_size": 5}), False),
            ("optimized", json.dumps({"opt_mode": "O3", "output_size": 4}), True),
        ):
            with self.subTest(name):
                if stamp is not None:
                    (self.root / "build_stamp.json").write_text(stamp, encoding="utf-8")
                with contextlib.nullcontext() if accepted else self.assertRaisesRegex(RuntimeError, "pixi run build-editor"):
                    package_dist._require_optimized_editor(lib, "build-editor")

    def test_editor_build_is_optimized_unless_fast_isel(self):
        def fake_run(cmd, *args, **kwargs):
            if "-o" in cmd:
                Path(cmd[cmd.index("-o") + 1]).write_bytes(b"OUT")
            for arg in cmd:
                if arg.startswith("/OUT:"):
                    Path(arg[5:]).write_bytes(b"DLL!")
            return subprocess.CompletedProcess(cmd, 0, stdout="test 1.0", stderr="")

        libs = {"host": f"libmalphas_core{build_core.host_core_ext()}", "win64": "malphas_core.dll"}
        for target, lib in libs.items():
            for flags, fast_isel in (([], False), (["--fast-isel"], True)):
                with (
                    self.subTest(target=target, fast_isel=fast_isel),
                    mock.patch.object(build_core, "ROOT", self.root),
                    mock.patch.object(sys, "argv", ["build_core.py", "--target", target, "--entry", "editor", *flags]),
                    mock.patch.object(shutil, "which", side_effect=lambda tool: f"/fake/{tool}"),
                    mock.patch.object(subprocess, "run", side_effect=fake_run),
                    mock.patch.object(build_core, "require_llvm"),
                    mock.patch.object(build_core, "check_symbol_whitelist"),
                    mock.patch.object(build_core, "check_linux_linkage"),
                    mock.patch.object(build_core, "_lower_ir_to_obj", return_value=[self.root / "core.o"]) as lower,
                    contextlib.redirect_stdout(io.StringIO()),
                ):
                    self.assertEqual(build_core.main(), 0)
                    options = lower.call_args.kwargs
                    self.assertEqual((options["split_opt"], options["fast_isel"]), (True, fast_isel))
                    out = self.root / "build" / f"{target}-editor" / lib
                    stamp = json.loads(out.with_name("build_stamp.json").read_text(encoding="utf-8"))
                    self.assertEqual(stamp["opt_mode"], "fast-isel" if fast_isel else "O3")
                    self.assertEqual(stamp["output_size"], out.stat().st_size)

    def test_workbench_mojoc_cache_invalidates_on_math_edit_and_prunes_stale(self):
        import run_workbench_tests as rwt

        math_dir = self.root / "packages" / "math"
        ecs_dir = self.root / "packages" / "ecs"
        math_dir.mkdir(parents=True)
        ecs_dir.mkdir(parents=True)
        math_f = math_dir / "vec.mojo"
        ecs_f = ecs_dir / "world.mojo"
        math_f.write_text("comptime A = 1\n", encoding="utf-8")
        ecs_f.write_text("comptime B = 1\n", encoding="utf-8")
        cache = self.root / "build" / "mojoc"
        cache.mkdir(parents=True)
        stale = cache / "render_graph.mojoc"
        stale.write_bytes(b"stale")
        compiled: list[str] = []

        def fake_run(cmd, *args, **kwargs):
            if cmd[:2] == ["mojo", "precompile"]:
                out = Path(cmd[cmd.index("-o") + 1])
                compiled.append(out.stem)
                out.write_bytes(b"mojoc")
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        pkgs = (("math", math_dir), ("vfs", math_dir), ("input", math_dir), ("ecs", ecs_dir))
        with (
            mock.patch.object(rwt, "ROOT", self.root),
            mock.patch.object(rwt, "PRECOMPILE_PACKAGES", pkgs),
            mock.patch.object(rwt, "_mojo_version_stamp", return_value="Mojo 1.3.0"),
            mock.patch.object(subprocess, "run", side_effect=fake_run),
            contextlib.redirect_stdout(io.StringIO()),
        ):
            rwt.ensure_precompiled_packages(cache, jobs=1)
            self.assertFalse(stale.exists(), "stale render_graph.mojoc should be pruned")
            self.assertIn("math", compiled)
            self.assertIn("ecs", compiled)

            compiled.clear()
            rwt.ensure_precompiled_packages(cache, jobs=1)
            self.assertEqual(compiled, [])

            # Editing math MUST also invalidate ecs even though ecs itself did not change.
            math_f.write_text("comptime A = 2222\n", encoding="utf-8")
            rwt.ensure_precompiled_packages(cache, jobs=1)
            self.assertIn("math", compiled)
            self.assertIn("ecs", compiled)


if __name__ == "__main__":
    unittest.main()
