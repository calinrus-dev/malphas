#!/usr/bin/env python3
"""Cross-platform freestanding Mojo core builder & symbol gate for Malphas Engine."""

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
    "sinf",
    "cosf",
    "sincosf",
    "sqrtf",
    "atan2f",
    "exp2f",
    "log2f",
    "__chkstk",
    "_fltused",
    "KGEN_CompilerRT_AlignedAlloc",
    "KGEN_CompilerRT_AlignedFree",
)


def scrub_llvm_ir_for_win64(ir_text: str) -> str:
    """Rewrites freestanding x86_64 LLVM IR from Linux host triple to Win64 COFF."""
    if "@__gxx_personality" in ir_text:
        raise RuntimeError("Forbidden Itanium EH personality found in freestanding IR")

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


ALLOWED_WEAK_CRT_SYMBOLS = frozenset({
    "_ITM_deregisterTMCloneTable",
    "_ITM_registerTMCloneTable",
    "__cxa_finalize",
    "__gmon_start__",
    "dyld_stub_binder",
})


def check_symbol_whitelist(obj_path: Path) -> None:
    nm = shutil.which("llvm-nm") or shutil.which("nm")
    if not nm:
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
        if not sym.startswith(ALLOWED_UNDEF_PREFIXES):
            violations.append(raw_sym)
    if violations:
        raise RuntimeError(f"Non-freestanding undefined symbols in {obj_path.name}: {violations}")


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

    entry_file = ROOT / "src" / f"entry_{args.entry}.mojo"
    build_dir = ROOT / "build" / f"{args.target}-{args.entry}"
    build_dir.mkdir(parents=True, exist_ok=True)

    if args.target == "host":
        ext = ".dylib" if platform.system() == "Darwin" else ".so"
        out_lib = build_dir / f"libmalphas_core{ext}"
        run_cmd([mojo, "build", "-I", str(ROOT / "src"), "--emit", "shared-lib", str(entry_file), "-o", str(out_lib)])
        check_symbol_whitelist(out_lib)
        return 0

    clang = shutil.which("clang")
    if not clang:
        print("error: 'clang' + 'lld' required for cross-target lowering.", file=sys.stderr)
        return 1

    ir_file = build_dir / "malphas_core.ll"
    run_cmd([mojo, "build", "-I", str(ROOT / "src"), "--emit", "llvm", str(entry_file), "-o", str(ir_file)])

    if args.target == "win64":
        win_ir = build_dir / "malphas_core.win64.ll"
        win_ir.write_text(scrub_llvm_ir_for_win64(ir_file.read_text(encoding="utf-8")), encoding="utf-8")

        obj_file = build_dir / "malphas_core.obj"
        shim_obj = build_dir / "kgen_rt_shim.obj"
        out_dll = build_dir / "malphas_core.dll"

        run_cmd([clang, "--target=x86_64-pc-windows-msvc", "-O3", "-fno-stack-protector", "-c", str(win_ir), "-o", str(obj_file)])
        check_symbol_whitelist(obj_file)
        run_cmd([clang, "--target=x86_64-pc-windows-msvc", "-O3", "-I", str(ROOT / "pal"), "-c", str(ROOT / "pal" / "kgen_rt_shim.c"), "-o", str(shim_obj)])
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
        obj_file = build_dir / "malphas_core_android.o"
        run_cmd([clang, "--target=aarch64-linux-android31", "-O3", "-fPIC", "-fno-stack-protector", "-c", str(ir_file), "-o", str(obj_file)])
        check_symbol_whitelist(obj_file)
        return 0

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
