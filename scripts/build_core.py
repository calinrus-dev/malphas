#!/usr/bin/env python3
"""Cross-platform freestanding Mojo core builder & symbol gate for Malphas."""

from __future__ import annotations

import argparse
import platform
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

ALLOWED_UNDEF_PREFIXES = (
    "memcpy",
    "memset",
    "memmove",
    "llvm.",
    "sin",
    "cos",
    "sincos",
    "sinf",
    "cosf",
    "sincosf",
    "sqrtf",
    "atan2f",
    "exp2f",
    "log2f",
    "chkstk",
    "__chkstk",
    "fltused",
    "_fltused",
    "KGEN_CompilerRT_AlignedAlloc",
    "KGEN_CompilerRT_AlignedFree",
)

# Mojo 1.3 IR writes `f0x...` float literals, which older LLVM cannot parse.
MIN_LLVM = 23

ANDROID_AARCH64_DATALAYOUT = (
    "e-m:e-i8:8:32-i16:16:32-i64:64-i128:128-n32:64-S128-Fn32"
)


def host_cpu_flags() -> list[str]:
    """Shipped x86-64 code targets the SDK baseline, not the CPU of the machine that builds it."""
    return ["--target-cpu", "x86-64-v3"] if platform.machine() in ("x86_64", "AMD64") else []


def mojo_include_flags() -> list[str]:
    """Where the cores and the systems of a project find what they import."""
    folders = ("packages", "modules", "runtime", "deps/stolas/src", "deps/phoenix/src")
    return [flag for folder in folders for flag in ("-I", str(ROOT / folder))]


def build_project_systems(stage: Path, out_lib: Path, opt: str = "-O3") -> subprocess.CompletedProcess[str]:
    """Compiles the systems folder that `<stage>/game_systems` links to into the library that the hosts load.

    Every tool calls this, so a project that runs in Workbench also packs. pal/pal_project_build.h passes the same flags.
    """
    cmd = ["mojo", "build", opt, *host_cpu_flags(), "-I", str(stage), *mojo_include_flags(),
           "--emit", "shared-lib", str(ROOT / "scripts" / "project_module.mojo"), "-o", str(out_lib)]
    return subprocess.run(cmd, cwd=ROOT, capture_output=True, text=True, errors="replace")


def _rewrite_cpu_attrs(ir_text: str, cpu_name: str) -> str:
    """Rewrites host-specific target-cpu/target-features to portable baseline ISA for cross-target codegen."""
    ir_text = re.sub(r'"target-cpu"="[^"]*"', f'"target-cpu"="{cpu_name}"', ir_text)
    ir_text = re.sub(r'\s*"target-features"="[^"]*"', "", ir_text)
    ir_text = re.sub(r'\s*"tune-cpu"="[^"]*"', "", ir_text)
    ir_text = re.sub(r'attributes\s+(#\d+)\s*=\s*\{\s*\}', r'attributes \1 = { nounwind }', ir_text)
    return ir_text


def strip_freestanding_abort_io(ir_text: str) -> str:
    """Replaces Mojo 1.3 _abort_report stdio formatting with @llvm.trap() for freestanding cores/SDKs."""
    new_ir, nc = re.subn(r'call void @"std::os::os::_abort_report[^\n]*', "call void @llvm.trap()", ir_text)
    new_ir, nd = re.subn(
        r'define internal [^\n]*@"std::os::os::_abort_report[^\n]*\{.*?\n\}',
        "",
        new_ir,
        flags=re.S,
    )
    if (nc > 0 or nd > 0) and "declare void @llvm.trap()" not in new_ir:
        new_ir += "\ndeclare void @llvm.trap()\n"
    return new_ir


def require_llvm(tool: str) -> None:
    """Exit unless `tool` is clang or opt from LLVM 23 or later. gcc exits 0 on a `.ll` file and writes nothing."""
    lines = subprocess.check_output([tool, "--version"], text=True).splitlines()
    line = next((text for text in lines if re.search(r"(clang|LLVM) version", text)), lines[0]).strip()
    found = re.search(r"(?:clang|LLVM) version (\d+)", line)
    if not found or int(found[1]) < MIN_LLVM:
        raise SystemExit(f"error: Mojo 1.3 IR needs LLVM {MIN_LLVM} or later, found {line} at {tool}")


def _lower_ir_to_obj(
    cc: str,
    ir_path: Path,
    obj_path: Path,
    *,
    fast_isel: bool,
    extra_flags: list[str],
) -> None:
    """Lowers cleaned Mojo LLVM IR to an object file (FastISel for large editor modules)."""
    compile_in = ir_path
    opt = shutil.which("opt")
    if fast_isel and opt:
        bc_path = ir_path.with_suffix(".bc")
        run_cmd([
            opt,
            "-passes=module(globaldce),function(adce,simplifycfg),module(globaldce)",
            str(ir_path), "-o", str(bc_path),
        ])
        compile_in = bc_path
    opt_flag = "-O0" if fast_isel else "-O3"
    run_cmd([cc, *extra_flags, opt_flag, "-Wno-override-module", "-c", str(compile_in), "-o", str(obj_path)])


def scrub_llvm_ir_for_win64(ir_text: str) -> str:
    """Rewrites freestanding x86_64 LLVM IR from Linux host triple to Win64 COFF."""
    if "@__gxx_personality" in ir_text:
        raise RuntimeError("Forbidden Itanium EH personality found in freestanding IR")

    ir_text = strip_freestanding_abort_io(ir_text)
    if "@KGEN_CompilerRT_AlignedAlloc" not in ir_text and "@KGEN_CompilerRT_AlignedFree" in ir_text:
        ir_text = re.sub(
            r'declare\s+void\s+@KGEN_CompilerRT_AlignedFree\([^\n]*',
            'define internal void @KGEN_CompilerRT_AlignedFree(ptr %0) { ret void }',
            ir_text,
        )
    ir_text = _rewrite_cpu_attrs(ir_text, "x86-64-v3")
    ir_text = re.sub(
        r'target triple\s*=\s*"[^"]+"',
        'target triple = "x86_64-pc-windows-msvc"',
        ir_text,
        count=1,
    )

    def _patch_datalayout(match: re.Match[str]) -> str:
        dl = match.group(1).replace("m:e", "m:w").replace("m:o", "m:w")
        return f'target datalayout = "{dl}"'

    ir_text = re.sub(
        r'target datalayout\s*=\s*"([^"]+)"',
        _patch_datalayout,
        ir_text,
        count=1,
    )
    return ir_text


# The x86 float mode in terms of the ARM one. Bit 15 of MXCSR (flush to zero) is bit 24 of FPCR, whose other bits stay.
ARM64_FLOAT_MODE_IR = """
define internal void @store_float_mode(ptr %out) alwaysinline nounwind {
  %fpcr = call i64 @llvm.aarch64.get.fpcr()
  %shifted = lshr i64 %fpcr, 9
  %flush = and i64 %shifted, 32768
  %mode = trunc i64 %flush to i32
  store i32 %mode, ptr %out, align 4
  ret void
}
define internal void @load_float_mode(ptr %in) alwaysinline nounwind {
  %mode = load i32, ptr %in, align 4
  %wide = zext i32 %mode to i64
  %shifted = shl i64 %wide, 9
  %flush = and i64 %shifted, 16777216
  %fpcr = call i64 @llvm.aarch64.get.fpcr()
  %rest = and i64 %fpcr, -16777217
  %next = or i64 %rest, %flush
  call void @llvm.aarch64.set.fpcr(i64 %next)
  ret void
}
declare i64 @llvm.aarch64.get.fpcr()
declare void @llvm.aarch64.set.fpcr(i64)
"""


def scrub_llvm_ir_for_android_arm64(ir_text: str) -> str:
    """Rewrites freestanding LLVM IR to clean portable aarch64-linux-android31 without host x86 attributes."""
    if "@__gxx_personality" in ir_text:
        raise RuntimeError("Forbidden Itanium EH personality found in freestanding IR")

    ir_text = strip_freestanding_abort_io(ir_text)
    ir_text = _rewrite_cpu_attrs(ir_text, "generic")
    # The IR comes from an x86 host, which has already chosen its own hint for a spinning thread.
    ir_text = ir_text.replace("call void @llvm.x86.sse2.pause()", "call void @llvm.aarch64.hint(i32 1)")
    ir_text = ir_text.replace("declare void @llvm.x86.sse2.pause()", "declare void @llvm.aarch64.hint(i32 immarg)")
    if "@llvm.x86.sse.ldmxcsr" in ir_text:
        ir_text = re.sub(r"declare void @llvm\.x86\.sse\.(?:st|ld)mxcsr\([^\n]*\n", "", ir_text)
        ir_text = ir_text.replace("@llvm.x86.sse.stmxcsr(", "@store_float_mode(")
        ir_text = ir_text.replace("@llvm.x86.sse.ldmxcsr(", "@load_float_mode(") + ARM64_FLOAT_MODE_IR
    ir_text = re.sub(
        r'target triple\s*=\s*"[^"]+"',
        'target triple = "aarch64-unknown-linux-android31"',
        ir_text,
        count=1,
    )
    ir_text = re.sub(
        r'target datalayout\s*=\s*"[^"]+"',
        f'target datalayout = "{ANDROID_AARCH64_DATALAYOUT}"',
        ir_text,
        count=1,
    )
    return ir_text


ALLOWED_WEAK_CRT_SYMBOLS = frozenset({
    "_ITM_deregisterTMCloneTable",
    "_ITM_registerTMCloneTable",
    "__cxa_finalize",
    "__gmon_start__",
    "dyld_stub_binder",
})


def check_symbol_whitelist(obj_path: Path, require_tool: bool = True) -> None:
    nm = shutil.which("llvm-nm") or shutil.which("nm")
    if not nm:
        if require_tool:
            raise RuntimeError("llvm-nm / nm not found; cannot verify freestanding symbol whitelist")
        return
    res = subprocess.run([nm, "-u", str(obj_path)], check=True, capture_output=True, text=True)
    violations: list[str] = []
    for raw_line in res.stdout.splitlines():
        parts = raw_line.strip().split()
        if not parts:
            continue
        sym_type = parts[0] if len(parts) >= 2 else "U"
        raw_sym = parts[-1].split("@")[0]
        if raw_sym in ("U", "w"):
            continue
        if sym_type == "w" and raw_sym in ALLOWED_WEAK_CRT_SYMBOLS:
            continue
        sym = raw_sym.lstrip("_")
        if not (raw_sym.startswith(ALLOWED_UNDEF_PREFIXES) or sym.startswith(ALLOWED_UNDEF_PREFIXES)):
            violations.append(raw_sym)
    if violations:
        raise RuntimeError(f"Non-freestanding undefined symbols in {obj_path.name}: {violations}")


def host_core_ext(system: str | None = None) -> str:
    """Return the native shared library suffix for the target host OS."""
    return ".dylib" if (system or platform.system()) == "Darwin" else ".so"


def host_core_lib(entry: str, *, system: str | None = None, root: Path | None = None) -> Path:
    """Return the build path for the native host editor or Player shared library."""
    if entry not in ("editor", "player"):
        raise ValueError(f"Unsupported host core entry: {entry!r}")
    rel = Path("build") / f"host-{entry}" / f"libmalphas_core{host_core_ext(system)}"
    return (root / rel) if root is not None else rel


def host_link_flags(cc: str) -> list[str]:
    # The Pixi Clang configuration injects an absolute RPATH into the build environment.
    return ["--no-default-config"] if platform.system() == "Linux" and Path(cc).name == "clang" else []


def check_linux_linkage(binary: Path) -> None:
    """Check the final ELF since unused runtime dependencies can pass the symbol gate."""
    readelf = shutil.which("llvm-readelf") or shutil.which("readelf")
    if not readelf:
        raise RuntimeError("llvm-readelf / readelf required for Linux linkage checks")
    dynamic = subprocess.check_output([readelf, "-d", str(binary)], text=True)
    if "(RPATH)" in dynamic or "(RUNPATH)" in dynamic:
        raise RuntimeError(f"Unexpected library search path in {binary.name}")
    needed = set(re.findall(r"\(NEEDED\).*?\[([^\]]+)\]", dynamic))
    extra = needed - {"libc.so.6", "libm.so.6", "libdl.so.2", "libpthread.so.0"}
    if extra:
        raise RuntimeError(f"Unexpected Linux dependencies in {binary.name}: {sorted(extra)}")


def run_cmd(cmd: list[str]) -> None:
    print("+", " ".join(cmd))
    subprocess.run(cmd, check=True)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--target", choices=["host", "win64", "android-arm64"], default="host")
    parser.add_argument("--entry", choices=["editor", "player"], default="editor")
    args = parser.parse_args()

    mojo = shutil.which("mojo")
    if not mojo:
        print("error: 'mojo' compiler not found in PATH (run inside Linux/macOS/WSL2 pixi environment).", file=sys.stderr)
        return 1

    entry_file = (
        ROOT / "runtime" / "workbench" / "entry_editor.mojo"
        if args.entry == "editor"
        else ROOT / "runtime" / "player" / "entry_player.mojo"
    )
    stolas_pal = ROOT / "deps" / "stolas" / "pal"
    build_dir = ROOT / "build" / f"{args.target}-{args.entry}"
    build_dir.mkdir(parents=True, exist_ok=True)

    mojo_includes = mojo_include_flags()

    if args.target == "host":
        out_lib = build_dir / f"libmalphas_core{host_core_ext()}"
        cc = shutil.which("clang") or shutil.which("cc")
        if not cc:
            raise RuntimeError("A C compiler is required to link the host core")
        require_llvm(cc)
        if args.entry == "editor" and (opt := shutil.which("opt")):
            require_llvm(opt)
        ir_file = build_dir / "malphas_core.ll"
        clean_ir = build_dir / "malphas_core.clean.ll"
        obj = build_dir / "malphas_core.o"
        run_cmd([mojo, "build", *host_cpu_flags(), *mojo_includes, "-D", "ASSERT=none", "--emit", "llvm", str(entry_file), "-o", str(ir_file)])
        clean_ir.write_text(strip_freestanding_abort_io(ir_file.read_text(encoding="utf-8")), encoding="utf-8")
        _lower_ir_to_obj(cc, clean_ir, obj, fast_isel=(args.entry == "editor"), extra_flags=["-fPIC"])
        check_symbol_whitelist(obj)
        link_inputs = [str(obj)]
        if args.entry == "editor":
            shim_obj = build_dir / "stolas_kgen_shim.o"
            run_cmd([
                cc, "-std=c11", "-O2", "-fPIC", "-Wall", "-Wextra", "-Werror",
                "-I", str(stolas_pal), "-c", str(stolas_pal / "stolas_kgen_shim.c"), "-o", str(shim_obj),
            ])
            link_inputs.append(str(shim_obj))
        # A running host polls the core path, so publish only a complete library.
        staged = out_lib.with_name(f"{out_lib.name}.tmp")
        if platform.system() == "Linux":
            link = [cc, *host_link_flags(cc), "-shared", "-fPIC", "-Wl,-z,defs", *link_inputs, "-lm"]
        else:
            link = [cc, "-shared", "-fPIC", *link_inputs, "-lm"]
            if platform.system() == "Darwin":
                link.append(f"-Wl,-install_name,{out_lib}")
        try:
            run_cmd([*link, "-o", str(staged)])
            if platform.system() == "Linux":
                check_linux_linkage(staged)
            staged.replace(out_lib)
        finally:
            staged.unlink(missing_ok=True)
        return 0

    clang = shutil.which("clang")
    if not clang:
        print("error: 'clang' + 'lld' required for cross-target lowering.", file=sys.stderr)
        return 1
    require_llvm(clang)
    if args.entry == "editor" and args.target == "win64" and (opt := shutil.which("opt")):
        require_llvm(opt)

    ir_file = build_dir / "malphas_core.ll"
    run_cmd([
        mojo, "build",
        *mojo_includes,
        "-D", "ASSERT=none",
        "--emit", "llvm", str(entry_file), "-o", str(ir_file),
    ])

    if args.target == "win64":
        win_ir = build_dir / "malphas_core.win64.ll"
        win_ir.write_text(scrub_llvm_ir_for_win64(ir_file.read_text(encoding="utf-8")), encoding="utf-8")

        obj_file = build_dir / "malphas_core.obj"
        shim_obj = build_dir / "kgen_rt_shim.obj"
        out_dll = build_dir / "malphas_core.dll"

        _lower_ir_to_obj(
            clang,
            win_ir,
            obj_file,
            fast_isel=(args.entry == "editor"),
            extra_flags=["--target=x86_64-pc-windows-msvc", "-fno-stack-protector"],
        )
        check_symbol_whitelist(obj_file)
        run_cmd([
            clang, "--target=x86_64-pc-windows-msvc", "-O2", "-ffreestanding",
            "-fno-builtin", "-fno-stack-protector", "-DSTOLAS_WIN64_FREESTANDING_DLL",
            "-I", str(stolas_pal),
            "-I", str(ROOT / "pal"),
            "-c", str(stolas_pal / "stolas_kgen_shim.c"), "-o", str(shim_obj),
        ])
        lld_link = shutil.which("lld-link")
        if lld_link:
            run_cmd([
                lld_link, "/DLL", "/NOENTRY", "/MACHINE:X64",
                "/EXPORT:malphas_init",
                "/EXPORT:malphas_tick",
                "/EXPORT:malphas_reload",
                "/EXPORT:malphas_shutdown",
                f"/OUT:{out_dll}",
                str(obj_file), str(shim_obj),
            ])
        else:
            run_cmd([
                clang, "--target=x86_64-pc-windows-msvc", "-fuse-ld=lld", "-shared",
                str(obj_file), str(shim_obj),
                "-Wl,/NOENTRY",
                "-Wl,/EXPORT:malphas_init",
                "-Wl,/EXPORT:malphas_tick",
                "-Wl,/EXPORT:malphas_reload",
                "-Wl,/EXPORT:malphas_shutdown",
                "-o", str(out_dll),
            ])
        return 0

    if args.target == "android-arm64":
        arm_ir = build_dir / "malphas_core.android.ll"
        arm_ir.write_text(scrub_llvm_ir_for_android_arm64(ir_file.read_text(encoding="utf-8")), encoding="utf-8")
        obj_file = build_dir / "malphas_core_android.o"
        # Atomics in place: the outlined ones are calls into a compiler runtime that the core does not link.
        run_cmd([
            clang, "--target=aarch64-linux-android31", "-O3", "-fPIC", "-fno-stack-protector", "-mno-outline-atomics",
            "-Wno-override-module", "-c", str(arm_ir), "-o", str(obj_file),
        ])
        check_symbol_whitelist(obj_file)
        return 0

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
