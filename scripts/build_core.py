#!/usr/bin/env python3
"""Cross-platform freestanding Mojo core builder & symbol gate for Malphas."""

from __future__ import annotations

import argparse
import concurrent.futures
import hashlib
import json
import os
import platform
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MOJO_SOURCE_FOLDERS = ("packages", "modules", "runtime", "deps/stolas/src", "deps/phoenix/src")

# How the compiler reports a problem in a source file.
DIAGNOSTIC = re.compile(r"^([^:\n]+):(\d+):(\d+): (error|warning|note): (.*)$", re.MULTILINE)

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

CORE_EXPORTS = ("malphas_init", "malphas_tick", "malphas_reload", "malphas_shutdown")
SYSTEMS_EXPORTS = ("malphas_reload", "malphas_system_tick")

# Parts of the editor IR at -O3. At most four compile at once, which bounds memory.
EDITOR_SPLIT_PARTS = 12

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
    return [flag for folder in MOJO_SOURCE_FOLDERS for flag in ("-I", str(ROOT / folder))]


def fingerprint(source: Path) -> bytes:
    digest = hashlib.sha256()
    for path in sorted(source.rglob("*.mojo")):
        digest.update(os.fsencode(path.relative_to(source)))
        digest.update(b"\0")
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.digest()


def release_root() -> Path | None:
    """The folder of the release that keeps these scripts in `share/malphas`. None in a checkout."""
    if ROOT.parts[-2:] != ("share", "malphas") or not (ROOT.parents[1] / "manifest.json").is_file():
        return None
    return ROOT.parents[1]


def release_manifest() -> dict | None:
    """What a release records about its own build. None in a checkout."""
    release = release_root()
    return json.loads((release / "manifest.json").read_text(encoding="utf-8")) if release else None


def release_mojo_version() -> str | None:
    """The compiler that built the cores of a release. None in a checkout."""
    manifest = release_manifest()
    return manifest["mojo_version"] if manifest else None


def resolve_mojo_executable(root: Path = ROOT) -> list[str]:
    mojo = shutil.which("mojo")
    if mojo:
        return [mojo]
    pixi = shutil.which("pixi")
    if not pixi:
        candidate = Path.home() / ".pixi" / "bin" / "pixi"
        if candidate.is_file() and os.access(candidate, os.X_OK):
            pixi = str(candidate)
    if pixi:
        return [pixi, "run", "--manifest-path", str(root / "pixi.toml"), "mojo"]
    version = release_mojo_version()
    if version:
        raise FileNotFoundError(f"this release compiles the systems of a project with {version}, but found neither mojo nor pixi "
                                "on PATH. Install Pixi from https://pixi.sh, which downloads that version on the first build, "
                                "or put that mojo on PATH.")
    raise FileNotFoundError("found neither mojo nor pixi on PATH. Install Pixi from https://pixi.sh and run "
                            f"`pixi install --locked` in {root}.")


def run_mojo(*args: str, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
    """Runs the compiler, also from a shell without the pixi environment, and captures what it prints."""
    cmd = resolve_mojo_executable()
    env = dict(os.environ)
    # The compiler finds its library through MODULAR_HOME, which only an activated environment sets.
    prefix = Path(cmd[0]).resolve().parent.parent
    home = prefix / "share" / "max"
    if home.is_dir():
        env.setdefault("MODULAR_HOME", str(home))
    if not shutil.which("cc", path=env.get("PATH")):
        clang = prefix / "bin" / "clang"
        driver = str(clang) if clang.is_file() else shutil.which("clang", path=env.get("PATH"))
        if driver:
            env.setdefault("MODULAR_MOJO_MAX_LINKER_DRIVER", driver)
    return subprocess.run([*cmd, *args], cwd=cwd or ROOT, env=env, capture_output=True, text=True, errors="replace")


def mojo_version() -> str:
    """The version of the compiler. A release refuses any other than its own, whose systems its Player can load."""
    job = run_mojo("--version")
    found = " ".join((job.stdout or job.stderr).split())
    if job.returncode:
        raise ValueError(f"mojo --version failed (exit {job.returncode}): {found or 'no output'}")
    expected = release_mojo_version()
    if expected and found != expected:
        raise ValueError(f"this release needs the Mojo that built it, {expected}, but found {found or 'no version'}. "
                         "Install that version, or take the other off PATH and let pixi provide it.")
    return found


def build_project_systems(stage: Path, out_lib: Path, opt: str = "-O3", target: str = "host") -> subprocess.CompletedProcess[str]:
    """Compiles the systems folder that `<stage>/game_systems` links to into the library that the hosts load.

    Every tool calls this, so a project that runs in Workbench also packs. Raises ValueError if a release finds another Mojo.
    For `win64`, clang and lld link the IR as they do for the Win64 cores.
    """
    clang = shutil.which("clang") if target == "win64" else None
    if clang:
        require_llvm(clang)
    elif target == "win64":
        raise FileNotFoundError(f"Win64 systems need clang {MIN_LLVM} or later and lld on PATH")
    if release_root():
        mojo_version()
    emit = ("-D", "ASSERT=none", "--emit", "llvm") if clang else ("--emit", "shared-lib")
    built = out_lib.with_suffix(".ll") if clang else out_lib
    job = run_mojo("build", opt, *host_cpu_flags(), "-I", str(stage), *mojo_include_flags(),
                   *emit, str(ROOT / "scripts" / "project_module.mojo"), "-o", str(built))
    if job.returncode and "error:" not in job.stderr + job.stdout:  # The system killed it, for example without memory.
        job.stderr += f"error: mojo exited with code {job.returncode}\n"
    if clang and not job.returncode:
        try:
            link_win64_dll(clang, built, out_lib, SYSTEMS_EXPORTS, opt_level=opt)
        except (RuntimeError, subprocess.CalledProcessError) as exc:  # the symbol check, or clang and lld
            raise RuntimeError(
                f"Win64 project systems did not link: {exc}\nThey cannot call runtime or libc symbols that the freestanding "
                "shim lacks, such as heap allocation, tanf, powf, fmodf or atan2f."
            ) from exc
    return job


def project_paths(output: str, stage: Path) -> str:
    """Compiler output that names each file from the folder of the project, or from the checkout if the engine owns it."""
    systems = (stage / "game_systems").resolve()
    for folder in (stage / "game_systems", systems):
        output = output.replace(f"{folder}/", f"{systems.name}/")
    return output.replace(f"{ROOT}/", "")


def parse_diagnostics(output: str, stage: Path) -> list[dict[str, str | int]]:
    """The problems in compiler output, in order. An error without a place in a file counts only if no other has one."""
    found: list[dict[str, str | int]] = [
        {"file": file, "line": int(line), "col": int(col), "level": level, "text": text}
        for file, line, col, level, text in DIAGNOSTIC.findall(project_paths(output, stage))
    ]
    if not any(problem["level"] == "error" for problem in found):
        found += [{"file": "", "line": 0, "col": 0, "level": "error", "text": text}
                  for text in re.findall(r"error: (.*)", output)]
    return found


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
    opt_level: str = "-O3",
    split_opt: bool = False,
) -> list[Path]:
    """Lowers cleaned Mojo LLVM IR to one or more object files. FastISel and `split_opt` compile llvm-split parts in parallel."""
    split = fast_isel or split_opt
    compile_in = ir_path
    opt = shutil.which("opt")
    if split and opt:
        bc_path = ir_path.with_suffix(".bc")
        run_cmd([
            opt,
            "-passes=module(globaldce),function(adce,simplifycfg),module(globaldce)",
            str(ir_path), "-o", str(bc_path),
        ])
        compile_in = bc_path
    opt_flag = "-O0" if fast_isel else opt_level
    lsplit = shutil.which("llvm-split") if split else None
    if lsplit and compile_in.suffix == ".bc":
        workers = min(12, max(2, os.cpu_count() or 4)) if fast_isel else min(4, os.cpu_count() or 1)
        part_count = workers if fast_isel else EDITOR_SPLIT_PARTS
        split_dir = obj_path.parent / "split"
        if split_dir.exists():
            shutil.rmtree(split_dir)
        split_dir.mkdir(parents=True, exist_ok=True)
        run_cmd([lsplit, "-j", str(part_count), "-o", str(split_dir / "part"), str(compile_in)])
        parts = sorted(split_dir.glob("part*"))
        if parts:
            obj_ext = obj_path.suffix or ".o"
            def _compile_part(part: Path) -> Path:
                out = part.with_suffix(obj_ext)
                subprocess.run(
                    [cc, *extra_flags, "-x", "ir", opt_flag, "-Wno-override-module", "-c", str(part), "-o", str(out)],
                    check=True,
                )
                return out
            print(f"+ {cc} (x{len(parts)} parallel {opt_flag} split lowering)")
            with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
                return list(pool.map(_compile_part, parts))
    run_cmd([cc, *extra_flags, opt_flag, "-Wno-override-module", "-c", str(compile_in), "-o", str(obj_path)])
    return [obj_path]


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


def check_symbol_whitelist(obj_paths: Path | list[Path], require_tool: bool = True) -> None:
    nm = shutil.which("llvm-nm") or shutil.which("nm")
    if not nm:
        if require_tool:
            raise RuntimeError("llvm-nm / nm not found; cannot verify freestanding symbol whitelist")
        return
    paths = [obj_paths] if isinstance(obj_paths, Path) else list(obj_paths)
    defined: set[str] = set()
    if len(paths) > 1:
        for obj_path in paths:
            res = subprocess.run([nm, "--defined-only", str(obj_path)], check=True, capture_output=True, text=True)
            for raw_line in res.stdout.splitlines():
                parts = raw_line.strip().split()
                if parts:
                    defined.add(parts[-1].split("@")[0])
    violations: list[str] = []
    for obj_path in paths:
        res = subprocess.run([nm, "-u", str(obj_path)], check=True, capture_output=True, text=True)
        for raw_line in res.stdout.splitlines():
            parts = raw_line.strip().split()
            if not parts:
                continue
            sym_type = parts[0] if len(parts) >= 2 else "U"
            raw_sym = parts[-1].split("@")[0]
            if raw_sym in ("U", "w") or raw_sym in defined:
                continue
            if sym_type == "w" and raw_sym in ALLOWED_WEAK_CRT_SYMBOLS:
                continue
            sym = raw_sym.lstrip("_")
            if not (raw_sym.startswith(ALLOWED_UNDEF_PREFIXES) or sym.startswith(ALLOWED_UNDEF_PREFIXES)):
                violations.append(f"{obj_path.name}:{raw_sym}")
    if violations:
        raise RuntimeError(f"Non-freestanding undefined symbols: {violations}")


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


def _read_abi_version(root: Path) -> int:
    header = root / "pal" / "malphas_abi.h"
    if not header.is_file():
        return 0
    match = re.search(r"#define\s+MALPHAS_ABI_VERSION\s+(\d+)", header.read_text(encoding="utf-8"))
    return int(match[1]) if match else 0


def _tool_version_line(tool: str) -> str:
    res = subprocess.run([tool, "--version"], capture_output=True, text=True, check=False)
    text = (res.stdout or res.stderr).strip()
    return text.splitlines()[0] if text else ""


def compute_core_stamp(root: Path, target: str, entry: str, mojo: str, cc: str, *, fast_isel: bool = False) -> dict:
    """Computes a deterministic content-hash stamp for host core builds."""
    opt_mode = "fast-isel" if fast_isel else "O3"
    h = hashlib.sha256()
    h.update(f"{target}:{entry}:{opt_mode}:{platform.system()}:{platform.machine()}\n".encode("utf-8"))
    h.update(f"mojo={_tool_version_line(mojo)}\ncc={_tool_version_line(cc)}\n".encode("utf-8"))
    roots = ["packages", "modules", "runtime/abi", "deps/stolas/src", "deps/phoenix/src"]
    roots.append("runtime/workbench" if entry == "editor" else "runtime/player")
    extra_files = [
        root / "pal" / "malphas_abi.h",
        root / "deps" / "stolas" / "pal" / "stolas_kgen_shim.c",
        root / "scripts" / "build_core.py",
    ]
    seen: list[Path] = []
    for rel in roots:
        base = root / rel
        if base.is_dir():
            seen.extend(sorted(base.rglob("*.mojo")))
    for path in extra_files:
        if path.is_file():
            seen.append(path)
    for path in seen:
        rel = path.relative_to(root).as_posix()
        h.update(rel.encode("utf-8"))
        h.update(b"\0")
        h.update(path.read_bytes())
        h.update(b"\0")
    return {
        "schema": 1,
        "target": target,
        "entry": entry,
        "opt_mode": opt_mode,
        "abi_version": _read_abi_version(root),
        "digest": h.hexdigest(),
    }


def _stamp_matches(stamp_path: Path, out_lib: Path, expected: dict) -> bool:
    if not out_lib.is_file() or not stamp_path.is_file():
        return False
    try:
        saved = json.loads(stamp_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        return False
    st = out_lib.stat()
    return (
        saved.get("digest") == expected["digest"]
        and saved.get("abi_version") == expected["abi_version"]
        and saved.get("output_size") == st.st_size
    )


def link_win64_dll(
    clang: str, ir_file: Path, out_dll: Path, exports: tuple[str, ...], *, fast_isel: bool = False, opt_level: str = "-O3",
    split_opt: bool = False,
) -> None:
    """Lowers Mojo IR from this host to a Win64 DLL without a C runtime. The object stays next to it as `<name>.obj`."""
    stolas_pal = ROOT / "deps" / "stolas" / "pal"
    win_ir = out_dll.with_suffix(".win64.ll")
    win_ir.write_text(scrub_llvm_ir_for_win64(ir_file.read_text(encoding="utf-8")), encoding="utf-8")
    shim_obj = out_dll.with_name("kgen_rt_shim.obj")
    win_objs = _lower_ir_to_obj(
        clang,
        win_ir,
        out_dll.with_suffix(".obj"),
        fast_isel=fast_isel,
        extra_flags=["--target=x86_64-pc-windows-msvc", "-fno-stack-protector"],
        opt_level=opt_level,
        split_opt=split_opt,
    )
    check_symbol_whitelist(win_objs)
    run_cmd([
        clang, "--target=x86_64-pc-windows-msvc", "-O2", "-ffreestanding",
        "-fno-builtin", "-fno-stack-protector", "-DSTOLAS_WIN64_FREESTANDING_DLL",
        "-I", str(stolas_pal),
        "-I", str(ROOT / "pal"),
        "-c", str(stolas_pal / "stolas_kgen_shim.c"), "-o", str(shim_obj),
    ])
    inputs = [*map(str, win_objs), str(shim_obj)]
    lld_link = shutil.which("lld-link")
    if lld_link:
        run_cmd([
            lld_link, "/DLL", "/NOENTRY", "/MACHINE:X64", *(f"/EXPORT:{name}" for name in exports),
            f"/OUT:{out_dll}", *inputs,
        ])
    else:
        run_cmd([
            clang, "--target=x86_64-pc-windows-msvc", "-fuse-ld=lld", "-shared", *inputs,
            "-Wl,/NOENTRY", *(f"-Wl,/EXPORT:{name}" for name in exports), "-o", str(out_dll),
        ])


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--target", choices=["host", "win64", "android-arm64"], default="host")
    parser.add_argument("--entry", choices=["editor", "player"], default="editor")
    parser.add_argument("--force", action="store_true", help="Rebuild even if content-hash stamp matches")
    parser.add_argument("--fast-isel", action="store_true", help="Lower a host or win64 editor at -O0 for fast local builds")
    args = parser.parse_args()
    if args.fast_isel and (args.entry != "editor" or args.target == "android-arm64"):
        parser.error("--fast-isel needs --entry editor and --target host or win64")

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
        stamp_path = build_dir / "build_stamp.json"
        expected_stamp = compute_core_stamp(ROOT, args.target, args.entry, mojo, cc, fast_isel=args.fast_isel)
        if not args.force and _stamp_matches(stamp_path, out_lib, expected_stamp):
            print(f"PASS CORE CACHE | host-{args.entry} up to date (abi={expected_stamp['abi_version']}, 0 compilers)")
            return 0
        require_llvm(cc)
        if args.entry == "editor" and (opt := shutil.which("opt")):
            require_llvm(opt)
        ir_file = build_dir / "malphas_core.ll"
        clean_ir = build_dir / "malphas_core.clean.ll"
        obj = build_dir / "malphas_core.o"
        run_cmd([mojo, "build", *host_cpu_flags(), *mojo_includes, "-D", "ASSERT=none", "--emit", "llvm", str(entry_file), "-o", str(ir_file)])
        clean_ir.write_text(strip_freestanding_abort_io(ir_file.read_text(encoding="utf-8")), encoding="utf-8")
        objs = _lower_ir_to_obj(
            cc, clean_ir, obj, fast_isel=args.fast_isel, extra_flags=["-fPIC"], split_opt=args.entry == "editor",
        )
        check_symbol_whitelist(objs)
        link_inputs = [str(o) for o in objs]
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
        final_stamp = {**expected_stamp, "output_size": out_lib.stat().st_size}
        stamp_path.write_text(json.dumps(final_stamp, indent=2, sort_keys=True) + "\n", encoding="utf-8")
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
        out_dll = build_dir / "malphas_core.dll"
        link_win64_dll(
            clang, ir_file, out_dll, CORE_EXPORTS,
            fast_isel=args.fast_isel, split_opt=args.entry == "editor",
        )
        # package_dist.py reads the mode and size. This target has no build cache.
        stamp = compute_core_stamp(ROOT, args.target, args.entry, mojo, clang, fast_isel=args.fast_isel)
        stamp["output_size"] = out_dll.stat().st_size
        (build_dir / "build_stamp.json").write_text(json.dumps(stamp, indent=2, sort_keys=True) + "\n", encoding="utf-8")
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
