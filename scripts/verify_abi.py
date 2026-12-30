#!/usr/bin/env python3
"""Static ABI/isolation auditor and native C11 PAL + White-Furnace gate runner."""

from __future__ import annotations

import argparse
import functools
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
from collections.abc import Callable
from concurrent.futures import Future, ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import build_core  # noqa: E402
from api_surface import verify_header_rules  # noqa: E402


def verify_editor_isolation() -> None:
    runtime_files = [
        *(ROOT / "packages").rglob("*.mojo"),
        *(ROOT / "modules").rglob("*.mojo"),
        *(ROOT / "runtime" / "abi").glob("*.mojo"),
        *(ROOT / "runtime" / "player").glob("*.mojo"),
        *(ROOT / "deps" / "stolas" / "src" / "ui").glob("*.mojo"),
        *(ROOT / "deps" / "phoenix" / "src" / "phx_audio").glob("*.mojo"),
    ]
    for path in runtime_files:
        text = path.read_text(encoding="utf-8")
        if re.search(r"\bfrom\s+(?:editor|workbench)\b|\bimport\s+(?:editor|workbench)\b", text):
            raise AssertionError(f"Workbench isolation violated in {path.relative_to(ROOT)}")


def verify_ir_scrubber() -> None:
    sample_ir = (
        'target datalayout = "e-m:e-p270:32:32-p271:32:32-p272:64:64-i64:64-i128:128-f80:128-n8:16:32:64-S128"\n'
        'target triple = "x86_64-unknown-linux-gnu"\n'
        "define i32 @malphas_tick(ptr %0) {\n  call void @llvm.x86.sse2.pause()\n"
        "  call void @llvm.x86.sse.stmxcsr(ptr %0)\n  call void @llvm.x86.sse.ldmxcsr(ptr %0)\n  ret i32 0\n}\n"
        "declare void @llvm.x86.sse2.pause()\n"
        "declare void @llvm.x86.sse.stmxcsr(ptr) #0\ndeclare void @llvm.x86.sse.ldmxcsr(ptr) #0\n"
    )
    out = build_core.scrub_llvm_ir_for_win64(sample_ir)
    assert 'target triple = "x86_64-pc-windows-msvc"' in out
    assert "m:w-" in out and "m:e" not in out
    out = build_core.scrub_llvm_ir_for_android_arm64(sample_ir)
    assert 'target triple = "aarch64-unknown-linux-android31"' in out
    assert "x86" not in out and out.count("@llvm.aarch64.hint(i32") == 2
    assert "call void @store_float_mode(ptr %0)" in out and "call void @load_float_mode(ptr %0)" in out


def find_msvc_vcvars64() -> Path | None:
    if os.name != "nt":
        return None
    vswhere = Path(os.environ.get("ProgramFiles(x86)", r"C:\Program Files (x86)")) / "Microsoft Visual Studio" / "Installer" / "vswhere.exe"
    if not vswhere.exists():
        return None
    res = subprocess.run(
        [
            str(vswhere),
            "-latest",
            "-products", "*",
            "-requires", "Microsoft.VisualStudio.Component.VC.Tools.x86.x64",
            "-property", "installationPath",
        ],
        capture_output=True,
        text=True,
        check=False,
    )
    inst = res.stdout.strip()
    if not inst:
        return None
    vcvars = Path(inst) / "VC" / "Auxiliary" / "Build" / "vcvars64.bat"
    return vcvars if vcvars.exists() else None


def capture(cmd: list[str]) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, capture_output=True, text=True)


def compiler_pool() -> ThreadPoolExecutor:
    return ThreadPoolExecutor(getattr(os, "process_cpu_count", os.cpu_count)())


def report(cmd: list[str], jobs: list[Future[subprocess.CompletedProcess[str] | None]]) -> None:
    """Prints what the jobs that make up `cmd` wrote, in their order, and raises if one failed."""
    results = [res for job in jobs if (res := job.result())]
    for res in results:
        print(res.stdout, end="", flush=True)
        print(res.stderr, end="", file=sys.stderr)
    for res in results:
        if res.returncode:
            raise subprocess.CalledProcessError(res.returncode, cmd)


class GateQueue:
    """Compiles in parallel. `finish` reports and runs each step alone, in the order queued."""

    def __init__(self, obj_dir: Path) -> None:
        self.obj_dir = obj_dir
        self.pool = compiler_pool()
        self.steps: list[Callable[[], object]] = []
        self.built: set[str] = set()
        self.ran: set[str] = set()

    def compile(self, cmd: list[str]) -> None:
        """Splits a compile-and-link command (flags, sources, libraries, `-o` output) into one job per source."""
        self.built.add(Path(cmd[-1]).name)
        obj_dir = self.obj_dir / Path(cmd[-1]).name
        obj_dir.mkdir(parents=True, exist_ok=True)
        objects = {arg: str(obj_dir / f"{Path(arg).stem}.o") for arg in cmd if arg.endswith(".c")}
        flags = [arg for arg in cmd[:cmd.index(next(iter(objects)))] if not arg.startswith(("-Wl,", "-rdynamic", "-shared"))]
        compiles = [self.pool.submit(capture, [*flags, "-c", src, "-o", obj]) for src, obj in objects.items()]
        link = [objects.get(arg, arg) for arg in cmd]
        # The pool starts jobs in order, so a link never waits for a source that has no thread.
        linked = self.pool.submit(lambda: None if any(job.result().returncode for job in compiles) else capture(link))
        self.then(report, cmd, [*compiles, linked])

    def run(self, cmd: list[str], **kwargs: object) -> None:
        self.ran.add(Path(cmd[0]).name)
        self.then(subprocess.run, cmd, **kwargs)

    def then(self, step: Callable[..., object], *args: object, **kwargs: object) -> None:
        self.steps.append(functools.partial(step, *args, **kwargs))

    def finish(self) -> None:
        idle = sorted(
            name for name in self.built - self.ran
            if name.startswith("test_") and not name.endswith((".so", ".dylib", ".o", ".dll"))
        )
        if idle:
            self.pool.shutdown(cancel_futures=True)
            raise SystemExit(f"EXEC-001 compiled but never run: {', '.join(idle)}")
        try:
            for step in self.steps:
                step()
        finally:
            self.pool.shutdown(cancel_futures=True)


def check_host_exit(pal: Path, core: Path | None = None, leaky: Path | None = None) -> None:
    """Checks the exit code and message of a host that stops before its first frame. `core` runs without a display.
    Every run is strict about page leaks, and only `leaky` has one."""
    project = ["--project", "game", "--systems-stage", "stage", "--systems-lib", "lib"]
    cases = [(["--help"], 0, "usage: "), (["--no-such-option"], 2, "error: unknown option"),
             ([*project, "--headless-check"], 0, "PAL=")]
    if core:
        cases.append((["--core", str(core)], 3, "error: (Malphas requires Vulkan|cannot open a window)"))
        cases.append((["--check-player", "--core", str(core)], 0, "PASS PLAYER"))
    if leaky:
        cases.append((["--check-player", "--core", str(leaky)], 6, r"LEAK PAL PAGES \| live_allocs=1 live_bytes=4096 "))
    env = {key: value for key, value in os.environ.items() if key not in ("DISPLAY", "WAYLAND_DISPLAY")}
    env["MALPHAS_STRICT"] = "1"
    for args, code, message in cases:
        res = subprocess.run([str(pal), *args], env=env, capture_output=True, text=True, timeout=60)
        if res.returncode != code or not re.search(message, res.stderr if code else res.stdout):
            raise AssertionError(f"{pal.name} {args} exited with {res.returncode}, not {code}:\n{res.stdout}{res.stderr}")
    print(f"PASS HOST EXIT | {len(cases)} early exits report their reason")


def _pal_host_stamp(cc: str) -> dict:
    """Computes a content-hash stamp across PAL C/ObjC sources and headers."""
    h = hashlib.sha256()
    h.update(f"{platform.system()}:{platform.machine()}:{build_core._tool_version_line(cc)}\n".encode("utf-8"))
    roots = (
        ROOT / "pal",
        ROOT / "deps" / "stolas" / "pal",
        ROOT / "deps" / "phoenix" / "pal",
    )
    files: list[Path] = []
    for base in roots:
        if base.is_dir():
            for ext in ("*.c", "*.h", "*.m"):
                files.extend(base.glob(ext))
    files.append(ROOT / "scripts" / "verify_abi.py")
    for path in sorted(set(p for p in files if p.is_file())):
        h.update(path.relative_to(ROOT).as_posix().encode("utf-8"))
        h.update(b"\0")
        h.update(path.read_bytes())
        h.update(b"\0")
    return {"schema": 1, "digest": h.hexdigest()}


def compile_and_run_c_gates(*, host_only: bool = False, force: bool = False) -> bool:
    build_dir = ROOT / "build" / "verify"
    build_dir.mkdir(parents=True, exist_ok=True)
    stolas_pal = ROOT / "deps" / "stolas" / "pal"
    phoenix_pal = ROOT / "deps" / "phoenix" / "pal"

    cc = shutil.which("clang") or shutil.which("gcc") or shutil.which("cc")
    if os.name == "nt" and shutil.which("cl"):
        exe_test = build_dir / "test_abi_and_furnace.exe"
        exe_alloc = build_dir / "test_vk_alloc.exe"
        exe_render = build_dir / "test_vk_render_gates.exe"
        exe_rt = build_dir / "test_vk_rt.exe"
        exe_watcher = build_dir / "test_pal_watcher.exe"
        exe_audio = build_dir / "test_pal_audio.exe"
        exe_stream = build_dir / "test_pal_stream.exe"
        exe_win32_gates = build_dir / "test_win32_pal_gates.exe"
        exe_pal = build_dir / "pal_win32.exe"
        subprocess.run(
            [
                "cl", "/nologo", "/std:c11", "/W4", "/WX", "/O2",
                f"/I{ROOT / 'pal'}",
                f"/I{stolas_pal}",
                str(ROOT / "tests" / "test_abi_and_furnace.c"),
                str(stolas_pal / "stolas_kgen_shim.c"),
                str(ROOT / "pal" / "vk_bootstrap.c"),
                f"/Fe:{exe_test}",
                f"/Fo:{build_dir}\\",
            ],
            check=True,
        )
        subprocess.run(
            [
                "cl", "/nologo", "/std:c11", "/W4", "/WX", "/O2", "/DMALPHAS_RG_STANDALONE",
                f"/I{ROOT / 'pal'}",
                f"/I{stolas_pal}",
                str(ROOT / "tests" / "test_vk_alloc.c"),
                str(stolas_pal / "stolas_vk_alloc.c"),
                str(ROOT / "pal" / "vk_graph.c"),
                str(ROOT / "pal" / "vk_mesh.c"),
                str(ROOT / "pal" / "vk_tex.c"),
                str(ROOT / "pal" / "pal_bench.c"),
                f"/Fe:{exe_alloc}",
                f"/Fo:{build_dir}\\",
            ],
            check=True,
        )
        subprocess.run(
            [
                "cl", "/nologo", "/std:c11", "/experimental:c11atomics", "/W4", "/WX", "/O2",
                "/D_CRT_SECURE_NO_WARNINGS",
                f"/I{ROOT / 'pal'}",
                f"/I{stolas_pal}",
                f"/I{phoenix_pal}",
                str(ROOT / "tests" / "test_pal_audio.c"),
                str(ROOT / "pal" / "pal_audio.c"),
                str(stolas_pal / "stolas_os.c"),
                str(stolas_pal / "stolas_jobs.c"),
                str(phoenix_pal / "phx_audio_io.c"),
                str(phoenix_pal / "phx_audio_backends.c"),
                str(phoenix_pal / "phx_vk_fdtd.c"),
                f"/Fe:{exe_audio}",
                f"/Fo:{build_dir}\\",
            ],
            check=True,
        )
        subprocess.run(
            [
                "cl", "/nologo", "/std:c11", "/experimental:c11atomics", "/W4", "/WX", "/O2",
                "/D_CRT_SECURE_NO_WARNINGS",
                f"/I{ROOT / 'pal'}",
                f"/I{stolas_pal}",
                f"/I{phoenix_pal}",
                str(ROOT / "pal" / "pal_win32.c"),
                str(ROOT / "pal" / "pal_watcher.c"),
                str(ROOT / "pal" / "pal_bench.c"),
                str(ROOT / "pal" / "pal_ai.c"),
                str(ROOT / "pal" / "pal_ai_tools.c"),
                str(ROOT / "pal" / "pal_audio.c"),
                str(ROOT / "pal" / "pal_stream.c"),
                str(stolas_pal / "stolas_os.c"),
                str(stolas_pal / "stolas_jobs.c"),
                str(stolas_pal / "stolas_gamepad.c"),
                str(stolas_pal / "stolas_kgen_shim.c"),
                str(phoenix_pal / "phx_audio_io.c"),
                str(phoenix_pal / "phx_audio_backends.c"),
                str(phoenix_pal / "phx_vk_fdtd.c"),
                str(ROOT / "pal" / "vk_bootstrap.c"),
                str(stolas_pal / "stolas_vk_alloc.c"),
                str(ROOT / "pal" / "vk_graph.c"),
                str(ROOT / "pal" / "vk_hiz.c"),
                str(ROOT / "pal" / "vk_device.c"),
                str(ROOT / "pal" / "vk_swapchain.c"),
                str(ROOT / "pal" / "vk_win32.c"),
                str(ROOT / "pal" / "vk_surfaces.c"),
                str(ROOT / "pal" / "vk_capture.c"),
                str(ROOT / "pal" / "vk_mesh.c"),
                str(ROOT / "pal" / "vk_mesh_import.c"), str(ROOT / "pal" / "pal_glb.c"),
                str(ROOT / "pal" / "pal_png.c"), str(ROOT / "pal" / "pal_jpeg.c"),
                str(ROOT / "pal" / "vk_tex.c"),
                str(ROOT / "pal" / "vk_rt.c"),
                str(ROOT / "pal" / "vk_sirius.c"),
                str(ROOT / "pal" / "vk_post.c"),
                str(ROOT / "pal" / "vk_specular.c"),
                str(ROOT / "pal" / "vk_ibl.c"),
                str(ROOT / "pal" / "vk_skin.c"),
                str(ROOT / "pal" / "vk_skin_instances.c"),
                str(ROOT / "pal" / "vk_taa_post.c"),
                str(ROOT / "pal" / "vk_swarm.c"),
                str(ROOT / "pal" / "vk_particles.c"),
                str(ROOT / "pal" / "vk_pipelines.c"),
                str(ROOT / "pal" / "vk_renderer.c"),
                str(ROOT / "pal" / "vk_frame_passes.c"),
                "user32.lib", "shell32.lib",
                f"/Fe:{exe_pal}",
                f"/Fo:{build_dir}\\",
                "/link", "/MANIFEST:EMBED", f"/MANIFESTINPUT:{ROOT / 'pal' / 'pal_win32.manifest'}",
            ],
            check=True,
        )
        subprocess.run(
            [
                "cl", "/nologo", "/std:c11", "/W4", "/WX", "/O2", "/DMALPHAS_RG_STANDALONE",
                "/D_CRT_SECURE_NO_WARNINGS",
                f"/I{ROOT / 'pal'}",
                f"/I{stolas_pal}",
                str(ROOT / "tests" / "test_pal_stream.c"),
                str(ROOT / "pal" / "pal_stream.c"),
                str(ROOT / "pal" / "vk_mesh.c"),
                f"/Fe:{exe_stream}",
                f"/Fo:{build_dir}\\",
            ],
            check=True,
        )
        subprocess.run(
            [
                "cl", "/nologo", "/std:c11", "/W4", "/WX", "/O2", "/D_CRT_SECURE_NO_WARNINGS",
                f"/I{ROOT / 'pal'}",
                f"/I{stolas_pal}",
                str(ROOT / "tests" / "test_vk_render_gates.c"),
                str(stolas_pal / "stolas_vk_alloc.c"),
                str(ROOT / "pal" / "vk_graph.c"),
                str(ROOT / "pal" / "vk_sirius.c"),
                str(ROOT / "pal" / "vk_swarm.c"),
                f"/Fe:{exe_render}",
                f"/Fo:{build_dir}\\",
            ],
            check=True,
        )
        subprocess.run(
            [
                "cl", "/nologo", "/std:c11", "/W4", "/WX", "/O2", "/D_CRT_SECURE_NO_WARNINGS",
                f"/I{ROOT / 'pal'}",
                f"/I{stolas_pal}",
                str(ROOT / "tests" / "test_vk_rt.c"),
                str(ROOT / "pal" / "vk_rt.c"),
                f"/Fe:{exe_rt}",
                f"/Fo:{build_dir}\\",
            ],
            check=True,
        )
        subprocess.run(
            [
                "cl", "/nologo", "/std:c11", "/W4", "/WX", "/O2", "/D_CRT_SECURE_NO_WARNINGS",
                f"/I{ROOT / 'pal'}",
                str(ROOT / "tests" / "test_pal_watcher.c"),
                str(ROOT / "pal" / "pal_watcher.c"),
                f"/Fe:{exe_watcher}",
                f"/Fo:{build_dir}\\",
            ],
            check=True,
        )
        subprocess.run(
            [
                "cl", "/nologo", "/std:c11", "/W4", "/WX", "/O2", "/D_CRT_SECURE_NO_WARNINGS",
                f"/I{ROOT / 'pal'}",
                f"/I{stolas_pal}",
                str(ROOT / "tests" / "test_win32_pal_gates.c"),
                str(ROOT / "pal" / "pal_bench.c"),
                f"/Fe:{exe_win32_gates}",
                f"/Fo:{build_dir}\\",
            ],
            check=True,
        )
        subprocess.run([str(exe_test)], check=True)
        subprocess.run([str(exe_alloc)], check=True)
        subprocess.run([str(exe_render)], check=True)
        subprocess.run([str(exe_rt)], check=True)
        subprocess.run([str(exe_watcher)], check=True)
        subprocess.run([str(exe_audio)], check=True)
        subprocess.run([str(exe_stream)], check=True)
        subprocess.run([str(exe_win32_gates)], check=True)
        subprocess.run([str(exe_pal), "--headless-check"], check=True)
        check_host_exit(exe_pal)
        return True

    vcvars = find_msvc_vcvars64()
    if vcvars is not None:
        exe_test = build_dir / "test_abi_and_furnace.exe"
        exe_alloc = build_dir / "test_vk_alloc.exe"
        exe_render = build_dir / "test_vk_render_gates.exe"
        exe_rt = build_dir / "test_vk_rt.exe"
        exe_watcher = build_dir / "test_pal_watcher.exe"
        exe_audio = build_dir / "test_pal_audio.exe"
        exe_stream = build_dir / "test_pal_stream.exe"
        exe_win32_gates = build_dir / "test_win32_pal_gates.exe"
        exe_pal = build_dir / "pal_win32.exe"
        batch = build_dir / "compile_msvc.cmd"
        batch.write_text(
            "@echo off\r\n"
            f'call "{vcvars}" >nul || exit /b 1\r\n'
            f'cl /nologo /std:c11 /W4 /WX /O2 /I"{ROOT / "pal"}" /I"{stolas_pal}" '
            f'"{ROOT / "tests" / "test_abi_and_furnace.c"}" '
            f'"{stolas_pal / "stolas_kgen_shim.c"}" '
            f'"{ROOT / "pal" / "vk_bootstrap.c"}" '
            f'/Fe:"{exe_test}" /Fo:"{build_dir}\\\\" || exit /b 1\r\n'
            f'cl /nologo /std:c11 /W4 /WX /O2 /DMALPHAS_RG_STANDALONE /I"{ROOT / "pal"}" /I"{stolas_pal}" '
            f'"{ROOT / "tests" / "test_vk_alloc.c"}" '
            f'"{stolas_pal / "stolas_vk_alloc.c"}" '
            f'"{ROOT / "pal" / "vk_graph.c"}" '
            f'"{ROOT / "pal" / "vk_mesh.c"}" '
            f'"{ROOT / "pal" / "vk_tex.c"}" '
            f'"{ROOT / "pal" / "pal_bench.c"}" '
            f'/Fe:"{exe_alloc}" /Fo:"{build_dir}\\\\" || exit /b 1\r\n'
            f'cl /nologo /std:c11 /experimental:c11atomics /W4 /WX /O2 /D_CRT_SECURE_NO_WARNINGS '
            f'/I"{ROOT / "pal"}" /I"{stolas_pal}" /I"{phoenix_pal}" '
            f'"{ROOT / "tests" / "test_pal_audio.c"}" '
            f'"{ROOT / "pal" / "pal_audio.c"}" '
            f'"{stolas_pal / "stolas_os.c"}" '
            f'"{stolas_pal / "stolas_jobs.c"}" '
            f'"{phoenix_pal / "phx_audio_io.c"}" '
            f'"{phoenix_pal / "phx_audio_backends.c"}" '
            f'"{phoenix_pal / "phx_vk_fdtd.c"}" '
            f'/Fe:"{exe_audio}" /Fo:"{build_dir}\\\\" || exit /b 1\r\n'
            f'cl /nologo /std:c11 /experimental:c11atomics /W4 /WX /O2 /D_CRT_SECURE_NO_WARNINGS '
            f'/I"{ROOT / "pal"}" /I"{stolas_pal}" /I"{phoenix_pal}" '
            f'"{ROOT / "pal" / "pal_win32.c"}" '
            f'"{ROOT / "pal" / "pal_watcher.c"}" '
            f'"{ROOT / "pal" / "pal_bench.c"}" '
            f'"{ROOT / "pal" / "pal_ai.c"}" '
            f'"{ROOT / "pal" / "pal_ai_tools.c"}" '
            f'"{ROOT / "pal" / "pal_audio.c"}" '
            f'"{ROOT / "pal" / "pal_stream.c"}" '
            f'"{stolas_pal / "stolas_os.c"}" '
            f'"{stolas_pal / "stolas_jobs.c"}" '
            f'"{stolas_pal / "stolas_gamepad.c"}" '
            f'"{stolas_pal / "stolas_kgen_shim.c"}" '
            f'"{phoenix_pal / "phx_audio_io.c"}" '
            f'"{phoenix_pal / "phx_audio_backends.c"}" '
            f'"{phoenix_pal / "phx_vk_fdtd.c"}" '
            f'"{ROOT / "pal" / "vk_bootstrap.c"}" '
            f'"{stolas_pal / "stolas_vk_alloc.c"}" '
            f'"{ROOT / "pal" / "vk_graph.c"}" '
            f'"{ROOT / "pal" / "vk_hiz.c"}" '
            f'"{ROOT / "pal" / "vk_device.c"}" '
            f'"{ROOT / "pal" / "vk_swapchain.c"}" '
            f'"{ROOT / "pal" / "vk_win32.c"}" '
            f'"{ROOT / "pal" / "vk_surfaces.c"}" '
            f'"{ROOT / "pal" / "vk_capture.c"}" '
            f'"{ROOT / "pal" / "vk_mesh.c"}" '
            f'"{ROOT / "pal" / "vk_mesh_import.c"}" "{ROOT / "pal" / "pal_glb.c"}" '
            f'"{ROOT / "pal" / "pal_png.c"}" "{ROOT / "pal" / "pal_jpeg.c"}" '
            f'"{ROOT / "pal" / "vk_tex.c"}" '
            f'"{ROOT / "pal" / "vk_rt.c"}" '
            f'"{ROOT / "pal" / "vk_sirius.c"}" '
            f'"{ROOT / "pal" / "vk_post.c"}" '
            f'"{ROOT / "pal" / "vk_specular.c"}" '
            f'"{ROOT / "pal" / "vk_ibl.c"}" '
            f'"{ROOT / "pal" / "vk_skin.c"}" '
            f'"{ROOT / "pal" / "vk_skin_instances.c"}" '
            f'"{ROOT / "pal" / "vk_taa_post.c"}" '
            f'"{ROOT / "pal" / "vk_swarm.c"}" '
            f'"{ROOT / "pal" / "vk_particles.c"}" '
            f'"{ROOT / "pal" / "vk_pipelines.c"}" '
            f'"{ROOT / "pal" / "vk_renderer.c"}" '
            f'"{ROOT / "pal" / "vk_frame_passes.c"}" user32.lib shell32.lib '
            f'/Fe:"{exe_pal}" /Fo:"{build_dir}\\\\" '
            f'/link /MANIFEST:EMBED /MANIFESTINPUT:"{ROOT / "pal" / "pal_win32.manifest"}" || exit /b 1\r\n'
            f'cl /nologo /std:c11 /W4 /WX /O2 /DMALPHAS_RG_STANDALONE /D_CRT_SECURE_NO_WARNINGS '
            f'/I"{ROOT / "pal"}" /I"{stolas_pal}" '
            f'"{ROOT / "tests" / "test_pal_stream.c"}" '
            f'"{ROOT / "pal" / "pal_stream.c"}" '
            f'"{ROOT / "pal" / "vk_mesh.c"}" '
            f'/Fe:"{exe_stream}" /Fo:"{build_dir}\\\\" || exit /b 1\r\n'
            f'cl /nologo /std:c11 /W4 /WX /O2 /D_CRT_SECURE_NO_WARNINGS '
            f'/I"{ROOT / "pal"}" /I"{stolas_pal}" '
            f'"{ROOT / "tests" / "test_vk_render_gates.c"}" '
            f'"{stolas_pal / "stolas_vk_alloc.c"}" '
            f'"{ROOT / "pal" / "vk_graph.c"}" '
            f'"{ROOT / "pal" / "vk_sirius.c"}" '
            f'"{ROOT / "pal" / "vk_swarm.c"}" '
            f'/Fe:"{exe_render}" /Fo:"{build_dir}\\\\" || exit /b 1\r\n'
            f'cl /nologo /std:c11 /W4 /WX /O2 /D_CRT_SECURE_NO_WARNINGS '
            f'/I"{ROOT / "pal"}" /I"{stolas_pal}" '
            f'"{ROOT / "tests" / "test_vk_rt.c"}" '
            f'"{ROOT / "pal" / "vk_rt.c"}" '
            f'/Fe:"{exe_rt}" /Fo:"{build_dir}\\\\" || exit /b 1\r\n'
            f'cl /nologo /std:c11 /W4 /WX /O2 /D_CRT_SECURE_NO_WARNINGS '
            f'/I"{ROOT / "pal"}" '
            f'"{ROOT / "tests" / "test_pal_watcher.c"}" '
            f'"{ROOT / "pal" / "pal_watcher.c"}" '
            f'/Fe:"{exe_watcher}" /Fo:"{build_dir}\\\\" || exit /b 1\r\n'
            f'cl /nologo /std:c11 /W4 /WX /O2 /D_CRT_SECURE_NO_WARNINGS '
            f'/I"{ROOT / "pal"}" /I"{stolas_pal}" '
            f'"{ROOT / "tests" / "test_win32_pal_gates.c"}" '
            f'"{ROOT / "pal" / "pal_bench.c"}" '
            f'/Fe:"{exe_win32_gates}" /Fo:"{build_dir}\\\\" || exit /b 1\r\n',
            encoding="utf-8",
        )
        subprocess.run(["cmd.exe", "/d", "/c", str(batch)], check=True)
        subprocess.run([str(exe_test)], check=True)
        subprocess.run([str(exe_alloc)], check=True)
        subprocess.run([str(exe_render)], check=True)
        subprocess.run([str(exe_rt)], check=True)
        subprocess.run([str(exe_watcher)], check=True)
        subprocess.run([str(exe_audio)], check=True)
        subprocess.run([str(exe_stream)], check=True)
        subprocess.run([str(exe_win32_gates)], check=True)
        subprocess.run([str(exe_pal), "--headless-check"], check=True)
        check_host_exit(exe_pal)
        return True

    if cc is not None and os.name != "nt":
        exe_pal = build_dir / "pal_posix"
        stamp_path = build_dir / "pal_host_stamp.json"
        host_stamp = _pal_host_stamp(cc)
        if host_only and not force and exe_pal.is_file() and stamp_path.is_file():
            try:
                saved = json.loads(stamp_path.read_text(encoding="utf-8"))
            except (OSError, json.JSONDecodeError):
                saved = {}
            if saved.get("digest") == host_stamp["digest"] and saved.get("output_size") == exe_pal.stat().st_size:
                print("PASS PAL CACHE | pal_posix up to date (0 compilers)")
                return True
        gates = GateQueue(build_dir / "objects")
        exe_test = build_dir / "test_abi_and_furnace"
        exe_alloc = build_dir / "test_vk_alloc"
        exe_mesh = build_dir / "test_vk_mesh"
        exe_render = build_dir / "test_vk_render_gates"
        exe_watcher = build_dir / "test_pal_watcher"
        exe_audio = build_dir / "test_pal_audio"
        exe_stream = build_dir / "test_pal_stream"
        exe_win32_gates = build_dir / "test_win32_pal_gates"
        exe_sandbox = build_dir / "test_pal_sandbox"
        exe_stress = build_dir / "test_pal_stress"
        extra_libs = ["-lm"] if platform.system() == "Darwin" else ["-lm", "-ldl", "-lpthread"]
        darwin_pal_objs: list[str] = []
        darwin_link_flags: list[str] = []
        if platform.system() == "Darwin":
            macos_obj = build_dir / "stolas_macos.o"
            subprocess.run(
                [
                    cc, "-ObjC", "-fobjc-arc", "-Wall", "-Wextra", "-Werror", "-O2", "-c",
                    f"-I{stolas_pal}",
                    str(stolas_pal / "stolas_macos.m"),
                    "-o", str(macos_obj),
                ],
                check=True,
            )
            darwin_pal_objs.append(str(macos_obj))
            darwin_link_flags.extend(["-framework", "Cocoa", "-framework", "QuartzCore"])
        if not host_only:
            gates.compile(
                [
                    cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
                    f"-I{ROOT / 'pal'}",
                    f"-I{stolas_pal}",
                    str(ROOT / "tests" / "test_abi_and_furnace.c"),
                    str(stolas_pal / "stolas_kgen_shim.c"),
                    str(ROOT / "pal" / "vk_bootstrap.c"),
                    *extra_libs,
                    "-o", str(exe_test),
                ],
            )
        gates.compile(
            [
                cc, *build_core.host_link_flags(cc), "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
                f"-I{ROOT / 'pal'}",
                f"-I{stolas_pal}",
                f"-I{phoenix_pal}",
                str(ROOT / "pal" / "pal_posix.c"),
                str(ROOT / "pal" / "pal_watcher.c"),
                str(ROOT / "pal" / "pal_macos_win.c"),
                str(ROOT / "pal" / "pal_bench.c"),
                str(ROOT / "pal" / "pal_ai.c"),
                str(ROOT / "pal" / "pal_ai_tools.c"),
                str(ROOT / "pal" / "pal_audio.c"),
                str(ROOT / "pal" / "pal_stream.c"),
                str(stolas_pal / "stolas_os.c"),
                str(stolas_pal / "stolas_jobs.c"),
                str(stolas_pal / "stolas_gamepad.c"),
                str(stolas_pal / "stolas_xcb.c"),
                str(ROOT / "pal" / "pal_wayland.c"),
                str(stolas_pal / "stolas_kgen_shim.c"),
                str(phoenix_pal / "phx_audio_io.c"),
                str(phoenix_pal / "phx_audio_backends.c"),
                str(phoenix_pal / "phx_vk_fdtd.c"),
                str(ROOT / "pal" / "vk_bootstrap.c"),
                str(stolas_pal / "stolas_vk_alloc.c"),
                str(ROOT / "pal" / "vk_graph.c"),
                str(ROOT / "pal" / "vk_hiz.c"),
                str(ROOT / "pal" / "vk_device.c"),
                str(ROOT / "pal" / "vk_swapchain.c"),
                str(ROOT / "pal" / "vk_win32.c"),
                str(ROOT / "pal" / "vk_surfaces.c"),
                str(ROOT / "pal" / "vk_capture.c"),
                str(ROOT / "pal" / "vk_mesh.c"),
                str(ROOT / "pal" / "vk_mesh_import.c"), str(ROOT / "pal" / "pal_glb.c"),
                str(ROOT / "pal" / "pal_png.c"), str(ROOT / "pal" / "pal_jpeg.c"),
                str(ROOT / "pal" / "vk_tex.c"),
                str(ROOT / "pal" / "vk_rt.c"),
                str(ROOT / "pal" / "vk_sirius.c"),
                str(ROOT / "pal" / "vk_post.c"),
                str(ROOT / "pal" / "vk_specular.c"),
                str(ROOT / "pal" / "vk_ibl.c"),
                str(ROOT / "pal" / "vk_skin.c"),
                str(ROOT / "pal" / "vk_skin_instances.c"),
                str(ROOT / "pal" / "vk_taa_post.c"),
                str(ROOT / "pal" / "vk_swarm.c"),
                str(ROOT / "pal" / "vk_particles.c"),
                str(ROOT / "pal" / "vk_pipelines.c"),
                str(ROOT / "pal" / "vk_renderer.c"),
                str(ROOT / "pal" / "vk_frame_passes.c"),
                *darwin_pal_objs,
                *darwin_link_flags,
                *extra_libs,
                "-o", str(exe_pal),
            ],
        )
        if host_only:
            if platform.system() == "Linux":
                gates.then(build_core.check_linux_linkage, exe_pal)
            gates.finish()
            stamp_path.write_text(
                json.dumps({**host_stamp, "output_size": exe_pal.stat().st_size}, indent=2, sort_keys=True) + "\n",
                encoding="utf-8",
            )
            print("PASS PAL HOST | built pal_posix (--host-only)")
            return True
        if platform.system() == "Linux":
            from build_android_pal import ANDROID_C_SOURCES

            exe_android = build_dir / "test_android_lifecycle"
            gates.compile([
                cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-rdynamic",
                "-Wl,--wrap=malphas_vk_probe,--wrap=pal_audio_attach",
                f"-I{ROOT / 'pal'}", f"-I{stolas_pal}", f"-I{phoenix_pal}", f"-I{ROOT / 'tests'}",
                str(ROOT / "tests" / "test_android_lifecycle.c"),
                *[str(p) for p in ANDROID_C_SOURCES if p.name != "pal_android.c"],
                *extra_libs, "-o", str(exe_android),
            ])
            gates.run([str(exe_android)], env=dict(os.environ, MALPHAS_MAX_THREADS="1"), check=True)

        stress_flags = (
            ["-fsanitize=address,undefined", "-fno-sanitize-recover=all", "-fno-omit-frame-pointer"]
            if platform.system() == "Linux"
            else []
        )
        exe_macos_loop = build_dir / "test_macos_loop"
        gates.compile([
            cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
            *stress_flags,
            f"-I{ROOT / 'pal'}",
            f"-I{stolas_pal}",
            str(ROOT / "tests" / "test_macos_loop.c"),
            str(ROOT / "pal" / "pal_bench.c"),
            *extra_libs,
            "-o", str(exe_macos_loop),
        ])
        gates.run([str(exe_macos_loop)], check=True)
        gates.compile(
            [
                cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2", "-DMALPHAS_RG_STANDALONE",
                *stress_flags,
                f"-I{ROOT / 'pal'}",
                f"-I{stolas_pal}",
                str(ROOT / "tests" / "test_vk_alloc.c"),
                str(stolas_pal / "stolas_vk_alloc.c"),
                str(ROOT / "pal" / "vk_graph.c"),
                str(ROOT / "pal" / "vk_mesh.c"),
                str(ROOT / "pal" / "vk_tex.c"),
                str(ROOT / "pal" / "pal_bench.c"),
                *extra_libs,
                "-o", str(exe_alloc),
            ],
        )
        gates.compile(
            [
                cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
                *stress_flags,
                f"-I{ROOT / 'pal'}",
                f"-I{stolas_pal}",
                f"-I{phoenix_pal}",
                str(ROOT / "tests" / "test_pal_audio.c"),
                str(ROOT / "pal" / "pal_audio.c"),
                str(stolas_pal / "stolas_os.c"),
                str(stolas_pal / "stolas_jobs.c"),
                str(phoenix_pal / "phx_audio_io.c"),
                str(phoenix_pal / "phx_audio_backends.c"),
                str(phoenix_pal / "phx_vk_fdtd.c"),
                *extra_libs,
                "-o", str(exe_audio),
            ],
        )
        gates.compile(
            [
                cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
                *stress_flags,
                f"-I{ROOT / 'pal'}",
                f"-I{stolas_pal}",
                str(ROOT / "tests" / "test_pal_stress.c"),
                str(ROOT / "pal" / "pal_ai.c"),
                str(ROOT / "pal" / "pal_ai_tools.c"),
                str(stolas_pal / "stolas_jobs.c"),
                str(stolas_pal / "stolas_gamepad.c"),
                str(stolas_pal / "stolas_kgen_shim.c"),
                *extra_libs,
                "-o", str(exe_stress),
            ],
        )
        gates.compile(
            [
                cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2", "-DMALPHAS_RG_STANDALONE",
                *stress_flags,
                f"-I{ROOT / 'pal'}",
                f"-I{stolas_pal}",
                str(ROOT / "tests" / "test_pal_stream.c"),
                str(ROOT / "pal" / "pal_stream.c"),
                str(ROOT / "pal" / "vk_mesh.c"),
                *extra_libs,
                "-o", str(exe_stream),
            ],
        )
        gates.compile(
            [
                cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
                *stress_flags,
                f"-I{ROOT / 'pal'}",
                f"-I{stolas_pal}",
                str(ROOT / "tests" / "test_vk_mesh.c"),
                str(ROOT / "pal" / "vk_mesh_import.c"), str(ROOT / "pal" / "pal_glb.c"),
                str(ROOT / "pal" / "pal_png.c"), str(ROOT / "pal" / "pal_jpeg.c"),
                *extra_libs,
                "-o", str(exe_mesh),
            ],
        )
        gates.compile(
            [
                cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
                *stress_flags,
                f"-I{ROOT / 'pal'}",
                f"-I{stolas_pal}",
                str(ROOT / "tests" / "test_vk_render_gates.c"),
                str(stolas_pal / "stolas_vk_alloc.c"),
                str(ROOT / "pal" / "vk_graph.c"),
                str(ROOT / "pal" / "vk_sirius.c"),
                str(ROOT / "pal" / "vk_swarm.c"),
                *extra_libs,
                "-o", str(exe_render),
            ],
        )
        gates.compile([
            cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
            *stress_flags,
            f"-I{ROOT / 'pal'}",
            str(ROOT / "tests" / "test_pal_watcher.c"),
            str(ROOT / "pal" / "pal_watcher.c"),
            *extra_libs,
            "-o", str(exe_watcher),
        ])
        gates.compile(
            [
                cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
                *stress_flags,
                f"-I{ROOT / 'pal'}",
                f"-I{stolas_pal}",
                str(ROOT / "tests" / "test_win32_pal_gates.c"),
                str(ROOT / "pal" / "pal_bench.c"),
                *extra_libs,
                "-o", str(exe_win32_gates),
            ],
        )
        exe_taa = build_dir / "test_vk_taa_post"
        gates.compile([
            cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
            *stress_flags,
            f"-I{ROOT / 'pal'}",
            f"-I{stolas_pal}",
            str(ROOT / "tests" / "test_vk_taa_post.c"),
            str(stolas_pal / "stolas_vk_alloc.c"),
            *extra_libs,
            "-o", str(exe_taa),
        ])
        for exe in (exe_test, exe_alloc, exe_mesh, exe_render, exe_taa, exe_watcher, exe_win32_gates):
            gates.run([str(exe)], check=True)
        for fallback in ({}, {"MALPHAS_DISABLE_IO_URING": "1"}):
            gates.run([str(exe_stream)], env={**os.environ, **fallback}, check=True)
        if sys.platform == "linux":
            exe_xcb = build_dir / "test_pal_xcb"
            gates.compile([
                cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
                *stress_flags,
                f"-I{ROOT / 'pal'}",
                f"-I{stolas_pal}",
                str(ROOT / "tests" / "test_pal_xcb.c"),
                "-o", str(exe_xcb),
            ])
            gates.run([str(exe_xcb)], check=True)
        exe_rt = build_dir / "test_vk_rt"
        gates.compile(
            [
                cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
                *stress_flags,
                f"-I{ROOT / 'pal'}",
                f"-I{stolas_pal}",
                str(ROOT / "tests" / "test_vk_rt.c"),
                str(ROOT / "pal" / "vk_rt.c"),
                *extra_libs,
                "-o", str(exe_rt),
            ],
        )
        gates.run([str(exe_rt)], check=True)
        exe_omm = build_dir / "test_vk_omm_gate"
        gates.compile([
            cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
            *stress_flags,
            f"-I{ROOT / 'pal'}",
            f"-I{stolas_pal}",
            str(ROOT / "tests" / "test_vk_omm_gate.c"),
            *extra_libs,
            "-o", str(exe_omm),
        ])
        gates.run([str(exe_omm)], check=True)
        exe_glb = build_dir / "test_pal_glb"
        gates.compile([
            cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
            *stress_flags,
            f"-I{ROOT / 'pal'}",
            str(ROOT / "tests" / "test_pal_glb.c"),
            str(ROOT / "pal" / "pal_glb.c"),
            *extra_libs,
            "-o", str(exe_glb),
        ])
        gates.run([str(exe_glb)], cwd=ROOT, check=True)
        exe_image = build_dir / "test_pal_image"
        gates.compile([
            cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2",
            *stress_flags,
            f"-I{ROOT / 'pal'}",
            str(ROOT / "tests" / "test_pal_image.c"),
            str(ROOT / "pal" / "pal_png.c"), str(ROOT / "pal" / "pal_jpeg.c"),
            *extra_libs,
            "-o", str(exe_image),
        ])
        gates.run([str(exe_image)], check=True)
        exe_mutations = build_dir / "test_asset_mutations"
        gates.compile([
            cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2", "-DMALPHAS_RG_STANDALONE",
            *stress_flags,
            f"-I{ROOT / 'pal'}",
            f"-I{stolas_pal}",
            f"-I{phoenix_pal}",
            str(ROOT / "tests" / "test_asset_mutations.c"),
            str(ROOT / "pal" / "vk_mesh.c"),
            str(ROOT / "pal" / "vk_tex.c"),
            str(stolas_pal / "stolas_vk_alloc.c"),
            *extra_libs,
            "-o", str(exe_mutations),
        ])
        gates.run([str(exe_mutations)], check=True)
        fixtures = [build_dir / f"pal_reload_fixture_{version}.so" for version in (1, 2)]
        for version, fixture in zip((1, 2), fixtures):
            gates.compile([cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-shared", "-fPIC", f"-DFIXTURE_VERSION={version}",
                           f"-I{ROOT / 'pal'}", f"-I{stolas_pal}", str(ROOT / "tests" / "test_pal_sandbox.c"), "-o", str(fixture)])
        gates.compile(
            [
                cc, "-std=c11", "-Wall", "-Wextra", "-Werror", "-Wpedantic", "-Wno-unused-function", "-O2",
                *stress_flags,
                f"-I{ROOT / 'pal'}",
                f"-I{stolas_pal}",
                str(ROOT / "tests" / "test_pal_sandbox.c"),
                str(ROOT / "pal" / "pal_ai_tools.c"),
                *extra_libs,
                "-o", str(exe_sandbox),
            ],
        )
        gates.run([str(exe_sandbox), *map(str, fixtures)], check=True)
        audio_env = dict(os.environ)
        # System libdbus / PipeWire / Vulkan ICD drivers keep process-lifetime caches after dlclose()
        audio_env["ASAN_OPTIONS"] = (
            f"{audio_env['ASAN_OPTIONS']}:detect_leaks=0"
            if audio_env.get("ASAN_OPTIONS")
            else "detect_leaks=0"
        )
        gates.run([str(exe_audio)], env=audio_env, check=True)
        if platform.system() == "Linux":
            gates.then(build_core.check_linux_linkage, exe_pal)
        gates.run([str(exe_pal), "--headless-check"], check=True)
        gates.then(check_host_exit, exe_pal, *(fixtures if platform.system() == "Linux" else ()))
        gates.run([str(exe_stress)], check=True)
        gates.finish()
        stamp_path.write_text(
            json.dumps({**host_stamp, "output_size": exe_pal.stat().st_size}, indent=2, sort_keys=True) + "\n",
            encoding="utf-8",
        )
        return True

    return False


def run_tsan_gates(build_dir: Path, stream_source: Path = ROOT / "pal" / "pal_stream.c") -> None:
    """Runs the stream queue, job pool, asset watcher and WAV streamer under ThreadSanitizer. Raises on a data race.

    `tests/uring_peer.c` stands in for the kernel, whose side of the ring TSan does not see."""
    stolas_pal = ROOT / "deps" / "stolas" / "pal"
    phoenix_pal = ROOT / "deps" / "phoenix" / "pal"
    flags = [
        "clang", "-std=c11", "-Wall", "-Wextra", "-Werror", "-O1", "-g", "-fsanitize=thread",
        f"-I{ROOT / 'pal'}", f"-I{stolas_pal}",
    ]
    gates = GateQueue(build_dir / "objects")
    exe_stream = build_dir / "test_pal_stream"
    gates.compile([
        *flags, "-DMALPHAS_RG_STANDALONE", "-Wl,--wrap=syscall,--wrap=mmap",
        str(ROOT / "tests" / "test_pal_stream.c"),
        str(ROOT / "tests" / "uring_peer.c"),
        str(stream_source),
        str(ROOT / "pal" / "vk_mesh.c"),
        "-lm", "-lpthread", "-o", str(exe_stream),
    ])
    for fallback in ({}, {"MALPHAS_DISABLE_IO_URING": "1"}):
        gates.run([str(exe_stream)], env={**os.environ, **fallback}, check=True)
    exe_stress = build_dir / "test_pal_stress"
    gates.compile([
        *flags,
        str(ROOT / "tests" / "test_pal_stress.c"),
        str(ROOT / "pal" / "pal_ai.c"),
        str(ROOT / "pal" / "pal_ai_tools.c"),
        str(stolas_pal / "stolas_jobs.c"),
        str(stolas_pal / "stolas_gamepad.c"),
        str(stolas_pal / "stolas_kgen_shim.c"),
        "-lm", "-ldl", "-lpthread", "-o", str(exe_stress),
    ])
    gates.run([str(exe_stress)], check=True)
    exe_watcher = build_dir / "test_pal_watcher"
    gates.compile([
        *flags,
        str(ROOT / "tests" / "test_pal_watcher.c"),
        str(ROOT / "pal" / "pal_watcher.c"),
        "-lpthread", "-o", str(exe_watcher),
    ])
    gates.run([str(exe_watcher)], check=True)
    exe_wav = build_dir / "test_phx_audio_stream_tsan"
    gates.compile([
        *flags, f"-I{phoenix_pal}", "-Wl,--wrap=malloc",
        str(ROOT / "tests" / "test_phx_audio_stream_tsan.c"),
        str(phoenix_pal / "phx_audio_stream.c"),
        str(phoenix_pal / "phx_audio_io.c"),
        str(phoenix_pal / "phx_audio_backends.c"),
        str(stolas_pal / "stolas_os.c"), str(stolas_pal / "stolas_jobs.c"),
        "-lm", "-ldl", "-lpthread", "-o", str(exe_wav),
    ])
    gates.run([str(exe_wav)], check=True)
    gates.finish()
    print("PASS TSAN | stream queue (io_uring peer and POSIX workers), job pool, asset watcher, WAV streamer")


def check_win32_syntax() -> bool:
    """Parse the `_WIN32` branches of pal/ with clang. Returns False when the host has no Win32 headers."""
    clang = shutil.which("clang")
    header_sets = (
        ("/usr/x86_64-w64-mingw32/include",),
        ("/usr/include/wine/windows", "/usr/include/wine/msvcrt"),
    )
    headers = next((dirs for dirs in header_sets if (Path(dirs[0]) / "windows.h").is_file()), None)
    if clang is None or headers is None:
        return False
    sources = [src for src in sorted((ROOT / "pal").glob("*.c")) if "_WIN32" in src.read_text(encoding="utf-8")]
    cmd = [
        clang, "-fsyntax-only", "--target=x86_64-w64-mingw32", "-std=c11",
        "-Werror=implicit-function-declaration", "-Werror=incompatible-pointer-types",
        *(arg for path in headers for arg in ("-isystem", path)),
        f"-I{ROOT / 'pal'}",
        f"-I{ROOT / 'deps' / 'stolas' / 'pal'}",
        f"-I{ROOT / 'deps' / 'phoenix' / 'pal'}",
    ]
    with compiler_pool() as pool:
        jobs = [pool.submit(capture, [*cmd, str(src)]) for src in sources]
    report([*cmd, *map(str, sources)], jobs)
    print(f"PASS WIN32 SYNTAX | {len(sources)} pal/*.c files parsed with {headers[0]}")
    return True


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--compile-pal", action="store_true", help="Fail if no native C11 compiler is found")
    parser.add_argument("--host-only", action="store_true", help="Compile only the host PAL binary (skip C gate test suites)")
    parser.add_argument("--force", action="store_true", help="Rebuild host PAL even if content-hash stamp matches")
    parser.add_argument("--require-win32-headers", action="store_true", help="Fail if the Win32 syntax check cannot run")
    parser.add_argument("--tsan", action="store_true", help="Run only the ThreadSanitizer gates (Linux, clang)")
    args = parser.parse_args()

    if args.tsan:
        run_tsan_gates(ROOT / "build" / "tsan")
        return 0
    if not args.host_only:
        verify_editor_isolation()
        verify_header_rules(ROOT)
        verify_ir_scrubber()
        print("PASS STATIC GATES | editor isolation, <=4-reg ABI contract, <stdint.h> portability, SDK struct sizes, Win64 IR scrubber")

        if os.name != "nt" and not check_win32_syntax():
            if args.require_win32_headers:
                print("error: --require-win32-headers needs clang and MinGW-w64 or Wine headers", file=sys.stderr)
                return 1
            print("SKIP WIN32 SYNTAX | clang with MinGW-w64 or Wine headers not found")

    compiled = compile_and_run_c_gates(host_only=args.host_only, force=args.force)
    if not compiled and args.compile_pal:
        print("error: --compile-pal requested but no C11 compiler found", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
