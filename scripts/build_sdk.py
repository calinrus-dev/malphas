#!/usr/bin/env python3
"""Builds standalone C11 ABI SDK shared libraries (ecs, physics, nav) and verifies C11/Python/Rust consumers."""

from __future__ import annotations

import argparse
import os
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
from build_core import check_linux_linkage, check_symbol_whitelist, host_link_flags, require_llvm, strip_freestanding_abort_io  # noqa: E402

ENGINE_VERSION = "0.11.0"

SDK_LIBS: tuple[tuple[str, str, str], ...] = (
    ("malphas_ecs", "sdk/capi/malphas_ecs_capi.mojo", "malphas_ecs.h"),
    ("malphas_physics", "sdk/capi/malphas_physics_capi.mojo", "malphas_physics.h"),
    ("malphas_nav", "sdk/capi/malphas_nav.mojo", "malphas_nav.h"),
)


def _run(cmd: list[str], env: dict[str, str] | None = None, cwd: Path | None = None) -> None:
    print("+", " ".join(cmd))
    subprocess.run(cmd, env=env, cwd=str(cwd) if cwd else None, check=True)


def declared_symbols(header: Path) -> list[str]:
    """Function names a public header declares with its `*_API` marker."""
    return re.findall(r"^[A-Z]+_API\b[^;(]*?\b(\w+)\s*\(", header.read_text(encoding="utf-8"), re.MULTILINE)


def check_export_list(mojo_entry: Path, header: Path) -> list[str]:
    """The header and the entry file's `@export` names must be the same set."""
    declared = declared_symbols(header)
    exported = re.findall(r'^@export\("(\w+)"\)', mojo_entry.read_text(encoding="utf-8"), re.MULTILINE)
    if sorted(declared) != sorted(exported) or len(set(declared)) != len(declared):
        raise RuntimeError(
            f"{header.name} and {mojo_entry.name} disagree: "
            f"header only {sorted(set(declared) - set(exported))}, export only {sorted(set(exported) - set(declared))}"
        )
    return sorted(declared)


_RUST_TYPES = {
    "void": "c_void", "char": "u8", "float": "f32", "int32_t": "i32", "uint32_t": "u32", "uint64_t": "u64",
    "MecsWorld": "c_void", "MphysWorld": "c_void", "MnavGrid": "c_void", "MnavCrowd": "c_void",
}


def _rust_type(c_type: str) -> str:
    """Rust spelling of a parameter or result type used by the public headers."""
    const = c_type.startswith("const ")
    base, *stars = c_type.removeprefix("const ").strip().split("*")
    base = base.strip()
    if base.endswith("Fn"):
        return "*const c_void"
    name = _RUST_TYPES.get(base, base)
    return ("*const " if const else "*mut ") * len(stars) + name


def rust_bindings(headers: list[Path]) -> str:
    """`extern` declarations for the Rust SDK test, taken from the headers so they cannot drift."""
    lines = ['extern "C" {']
    for header in headers:
        text = re.sub(r"/\*.*?\*/", "", header.read_text(encoding="utf-8"), flags=re.S)
        for result, name, params in re.findall(
            r"^[A-Z]+_API\s+([^;(]*?)\b(\w+)\s*\(([^)]*)\)\s*;", text, re.M | re.S
        ):
            args = [p.strip().rsplit(maxsplit=1) for p in params.split(",") if p.strip() != "void"]
            typed = ", ".join(f"r#{arg}: {_rust_type(kind)}" for kind, arg in args)
            tail = "" if result.strip() == "void" else f" -> {_rust_type(result.strip())}"
            lines.append(f"    fn {name}({typed}){tail};")
    return "\n".join([*lines, "}", ""])


def run_sdk_tests(sdk_dir: Path, cc: str, env: dict[str, str]) -> None:
    """Source-tree tests of every export; each suite must call every declared function."""
    tests = ROOT / "sdk" / "tests"
    rpath_flag = f"-Wl,-rpath,{sdk_dir}"
    declared: list[str] = []
    for stem, c_test in (("ecs", "test_sdk_ecs.c"), ("physics", "test_sdk_physics.c"), ("nav", "test_sdk_nav.c")):
        symbols = declared_symbols(ROOT / "sdk" / "include" / f"malphas_{stem}.h")
        source = (tests / c_test).read_text(encoding="utf-8")
        missing = [name for name in symbols if not re.search(rf"\b{name}\s*\(", source)]
        if missing:
            raise RuntimeError(f"{c_test} never calls: {missing}")
        declared += symbols
        c_bin = sdk_dir / Path(c_test).stem
        _run([
            cc, *host_link_flags(cc), "-std=c11", "-O1", "-Wall", "-Wextra", "-Werror", "-Wpedantic",
            "-Wno-unused-function", "-I", str(ROOT / "sdk" / "include"), str(tests / c_test),
            "-L", str(sdk_dir), f"-lmalphas_{stem}", "-lm", rpath_flag, "-o", str(c_bin),
        ])
        _run([str(c_bin)], env=env, cwd=sdk_dir)
    _run([sys.executable, str(tests / "test_sdk.py"), str(sdk_dir)], env=env, cwd=sdk_dir)

    rustc = shutil.which("rustc")
    if not rustc:
        print("INFO SDK RUST | rustc not in PATH (skipping Rust export tests)")
        return
    source = (tests / "test_sdk.rs").read_text(encoding="utf-8")
    missing = [name for name in declared if not re.search(rf"\b{name}\s*\(", source)]
    if missing:
        raise RuntimeError(f"test_sdk.rs never calls: {missing}")
    ffi = sdk_dir / "sdk_ffi.rs"
    ffi.write_text(rust_bindings(sorted((ROOT / "sdk" / "include").glob("*.h"))), encoding="utf-8")
    rs_bin = sdk_dir / "test_sdk_exports_rust"
    _run([
        rustc, "-O", "--edition", "2021", "-D", "warnings", str(tests / "test_sdk.rs"),
        "-L", f"native={sdk_dir}", "-l", "dylib=malphas_ecs", "-l", "dylib=malphas_physics", "-l", "dylib=malphas_nav",
        "-C", f"link-arg={rpath_flag}", "-o", str(rs_bin),
    ], env=dict(env, SDK_FFI_RS=str(ffi)))
    _run([str(rs_bin)], env=env, cwd=sdk_dir)


def run_sdk_soak(sdk_dir: Path, cycles: int) -> None:
    """Repeat world lifetimes from C11 and Python in a copy of the SDK outside the repository."""
    cc = shutil.which("clang") or shutil.which("cc") or shutil.which("gcc")
    rustc = shutil.which("rustc")
    with tempfile.TemporaryDirectory(prefix="malphas-sdk-") as directory:
        stage = Path(directory).resolve()
        for sub in ("include", "examples", "tests"):
            shutil.copytree(ROOT / "sdk" / sub, stage / sub, ignore=shutil.ignore_patterns("__pycache__"))
        lib = stage / "lib"
        lib.mkdir()
        for name, _, _ in SDK_LIBS:
            shutil.copy2(sdk_dir / f"lib{name}{'.dylib' if platform.system() == 'Darwin' else '.so'}", lib)
        rpath_flag = f"-Wl,-rpath,{lib}"
        _run([
            cc, *host_link_flags(cc), "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-Wpedantic",
            "-I", "include", "tests/test_sdk_soak.c", "-L", "lib", "-lmalphas_ecs", "-lmalphas_physics", "-lmalphas_nav",
            "-lm", rpath_flag, "-o", "soak_c11",
        ], cwd=stage)
        _run([str(stage / "soak_c11"), str(cycles)], cwd=stage)
        _run([sys.executable, "tests/test_sdk_soak.py", str(lib), str(cycles)], cwd=stage)
        if not rustc:
            print("INFO SDK RUST | rustc not in PATH (skipping the staged Rust consumer)")
            return
        _run([
            rustc, "-O", "examples/example_rust.rs", "-L", "native=lib", "-l", "dylib=malphas_ecs",
            "-l", "dylib=malphas_physics", "-C", f"link-arg={rpath_flag}", "-o", "consumer_rust",
        ], cwd=stage)
        _run([str(stage / "consumer_rust")], cwd=stage)


def export_flags(out_dir: Path, lib_name: str, symbols: list[str]) -> list[str]:
    """Linker flags that keep every symbol outside `symbols` private."""
    if platform.system() == "Darwin":
        listing = out_dir / f"{lib_name}.exports"
        listing.write_text("".join(f"_{name}\n" for name in symbols), encoding="utf-8")
        return [f"-Wl,-exported_symbols_list,{listing}"]
    script = out_dir / f"{lib_name}.map"
    script.write_text("{ global: " + " ".join(f"{name};" for name in symbols) + " local: *; };\n", encoding="utf-8")
    return [f"-Wl,--version-script,{script}", f"-Wl,-soname,lib{lib_name}.so"]


def check_exported_symbols(lib: Path, symbols: list[str]) -> None:
    nm = shutil.which("llvm-nm") or shutil.which("nm")
    if not nm:
        raise RuntimeError("llvm-nm / nm not found; cannot verify exported symbols")
    darwin = platform.system() == "Darwin"
    args = [nm, "-g", "-U", str(lib)] if darwin else [nm, "-D", "--defined-only", str(lib)]
    listed = subprocess.run(args, check=True, capture_output=True, text=True).stdout
    found = sorted({line.split()[-1][1 if darwin else 0:] for line in listed.splitlines() if line.strip()})
    if found != symbols:
        raise RuntimeError(
            f"{lib.name} exports differ from its header: extra {sorted(set(found) - set(symbols))}, "
            f"missing {sorted(set(symbols) - set(found))}"
        )


def _write_pc(pc_dir: Path, lib_name: str, desc: str, inc_dir: Path, lib_dir: Path) -> None:
    pc_dir.mkdir(parents=True, exist_ok=True)
    pc_name = lib_name.replace("_", "-")
    (pc_dir / f"{pc_name}.pc").write_text(
        f"prefix={lib_dir.parent}\n"
        f"libdir={lib_dir}\n"
        f"includedir={inc_dir}\n\n"
        f"Name: {pc_name}\n"
        f"Description: {desc}\n"
        f"Version: {ENGINE_VERSION}\n"
        f"Libs: -L${{libdir}} -l{lib_name} -lm\n"
        f"Cflags: -I${{includedir}}\n",
        encoding="utf-8",
    )


def build_sdk(out_dir: Path, *, target_flags: tuple[str, ...] = ()) -> list[Path]:
    mojo = shutil.which("mojo")
    cc = shutil.which("clang") or shutil.which("cc") or shutil.which("gcc")
    if not mojo or not cc:
        raise RuntimeError("Both 'mojo' and a C11 compiler ('clang'/'cc') are required to build sdk/")
    require_llvm(cc)

    out_dir.mkdir(parents=True, exist_ok=True)
    ext = ".dylib" if platform.system() == "Darwin" else ".so"
    stolas_pal = ROOT / "deps" / "stolas" / "pal"

    shim_obj = out_dir / "stolas_kgen_shim.o"
    _run([
        cc, "-std=c11", "-O2", "-fPIC", "-Wall", "-Wextra", "-Werror",
        "-I", str(stolas_pal),
        "-c", str(stolas_pal / "stolas_kgen_shim.c"),
        "-o", str(shim_obj),
    ])

    built: list[Path] = []
    for lib_name, mojo_rel, hdr in SDK_LIBS:
        symbols = check_export_list(ROOT / mojo_rel, ROOT / "sdk" / "include" / hdr)
        ir_path = out_dir / f"{lib_name}.ll"
        clean_ir = out_dir / f"{lib_name}.clean.ll"
        obj_path = out_dir / f"{lib_name}.o"
        so_path = out_dir / f"lib{lib_name}{ext}"
        _run([
            mojo, "build", *target_flags,
            "-I", str(ROOT / "packages"),
            "-D", "ASSERT=none",
            "--emit", "llvm",
            str(ROOT / mojo_rel),
            "-o", str(ir_path),
        ])
        clean_ir.write_text(strip_freestanding_abort_io(ir_path.read_text(encoding="utf-8")), encoding="utf-8")
        c_compile = [cc, "-O3", "-fPIC", "-Wno-override-module", "-c", str(clean_ir), "-o", str(obj_path)]
        for idx, flag in enumerate(target_flags):
            if flag == "--march" and idx + 1 < len(target_flags):
                c_compile.insert(1, f"-march={target_flags[idx + 1]}")
        _run(c_compile)
        check_symbol_whitelist(obj_path)
        _run([
            cc, *host_link_flags(cc), "-shared", "-fPIC", str(obj_path), str(shim_obj), "-lm",
            *export_flags(out_dir, lib_name, symbols), "-o", str(so_path),
        ])
        check_exported_symbols(so_path, symbols)
        if platform.system() == "Linux":
            check_linux_linkage(so_path)
        size_kib = so_path.stat().st_size / 1024.0
        print(f"PASS SDK LIB | {so_path.relative_to(ROOT)} ({size_kib:.1f} KiB, freestanding whitelist OK)")
        built.append(so_path)

    _write_pc(out_dir / "pkgconfig", "malphas_ecs", "Malphas Planar SoA ECS C11 SDK", ROOT / "sdk" / "include", out_dir)
    _write_pc(out_dir / "pkgconfig", "malphas_physics", "Malphas SoA Rigid-Body Physics C11 SDK", ROOT / "sdk" / "include", out_dir)
    _write_pc(out_dir / "pkgconfig", "malphas_nav", "Malphas Grid Navigation and Crowd C11 SDK", ROOT / "sdk" / "include", out_dir)
    return built


def run_sdk_consumers(sdk_dir: Path, *, installed: bool = False) -> None:
    sdk_dir = sdk_dir.resolve()
    examples = (sdk_dir.parent if installed else ROOT / "sdk") / "examples"
    cc = shutil.which("clang") or shutil.which("cc") or shutil.which("gcc")
    if not cc:
        raise RuntimeError("C11 compiler required for SDK consumer test")

    env = os.environ.copy()
    ld_key = "DYLD_LIBRARY_PATH" if platform.system() == "Darwin" else "LD_LIBRARY_PATH"
    env[ld_key] = f"{sdk_dir}:{env.get(ld_key, '')}".rstrip(":")

    if not installed:
        run_sdk_tests(sdk_dir, cc, env)

    # 1. Pure C11 consumer (mandatory gate)
    c_bin = sdk_dir / "test_sdk_c11"
    rpath_flag = f"-Wl,-rpath,{sdk_dir}"
    flags = ["-I", str(ROOT / "sdk" / "include"), "-L", str(sdk_dir), "-lmalphas_ecs", "-lmalphas_physics", "-lm"]
    if installed:
        # Keep a system installation from masking a broken archive.
        flags = shlex.split(subprocess.check_output(
            ["pkg-config", "--cflags", "--libs", "malphas-ecs", "malphas-physics"],
            env=dict(env, PKG_CONFIG_PATH="", PKG_CONFIG_LIBDIR=str(sdk_dir / "pkgconfig")), text=True,
        ))
    _run([
        cc, "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-Wpedantic",
        str(examples / "test_sdk_c11.c"), *flags, rpath_flag,
        "-o", str(c_bin),
    ])
    _run([str(c_bin)], env=env, cwd=sdk_dir)

    # 2. Python ctypes (+ NumPy zero-copy if available) consumer
    _run([sys.executable, str(examples / "example_numpy_zerocopy.py"), str(sdk_dir)], env=env, cwd=sdk_dir)

    # 3. Rust extern "C" consumer (verified automatically whenever rustc is available)
    rustc = shutil.which("rustc")
    if installed and not rustc:
        raise RuntimeError("rustc is required to verify the standalone SDK archive")
    if rustc:
        rs_bin = sdk_dir / "test_sdk_rust"
        _run([
            rustc, "-O",
            str(examples / "example_rust.rs"),
            "-L", f"native={sdk_dir}",
            "-l", "dylib=malphas_ecs",
            "-l", "dylib=malphas_physics",
            "-C", f"link-arg={rpath_flag}",
            "-o", str(rs_bin),
        ])
        _run([str(rs_bin)], env=env, cwd=sdk_dir)
    else:
        print("INFO SDK RUST | rustc not in PATH (skipping optional Rust smoke binary)")


def main() -> int:
    parser = argparse.ArgumentParser(description="Build & verify Malphas C11 ABI SDK shared libraries.")
    parser.add_argument("--out", type=Path, default=ROOT / "build" / "sdk", help="Output directory")
    parser.add_argument("--test", action="store_true", help="Compile and execute C11, Python, and Rust consumers")
    parser.add_argument("--soak", type=int, nargs="?", const=2000, metavar="CYCLES",
                        help="Repeat world lifetimes from a staged copy (default 2000 cycles; --test runs 200)")
    args = parser.parse_args()
    if args.soak is not None and args.soak < 10:
        parser.error("--soak needs at least 10 cycles")

    build_sdk(args.out)
    if args.test:
        run_sdk_consumers(args.out)
    if args.test or args.soak:
        run_sdk_soak(args.out, args.soak or 200)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
