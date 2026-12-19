#!/usr/bin/env python3
"""Builds standalone C11 ABI SDK shared libraries (libmalphas_ecs, libmalphas_physics) and verifies C11/Python/Rust consumers."""

from __future__ import annotations

import argparse
import os
import platform
import shlex
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
from build_core import check_symbol_whitelist, strip_freestanding_abort_io  # noqa: E402

ENGINE_VERSION = "0.1.0"

SDK_LIBS: tuple[tuple[str, str, str], ...] = (
    ("malphas_ecs", "sdk/capi/malphas_ecs_capi.mojo", "malphas_ecs.h"),
    ("malphas_physics", "sdk/capi/malphas_physics_capi.mojo", "malphas_physics.h"),
)


def _run(cmd: list[str], env: dict[str, str] | None = None, cwd: Path | None = None) -> None:
    print("+", " ".join(cmd))
    subprocess.run(cmd, env=env, cwd=str(cwd) if cwd else None, check=True)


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
    for lib_name, mojo_rel, _hdr in SDK_LIBS:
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
        link_cmd = [cc, "-shared", "-fPIC", str(obj_path), str(shim_obj), "-lm", "-o", str(so_path)]
        if platform.system() != "Darwin":
            link_cmd.extend([f"-Wl,-soname,lib{lib_name}{ext}"])
        if target_flags and Path(cc).name == "clang":
            # The Pixi Clang configuration adds an absolute RPATH into its environment.
            link_cmd.insert(1, "--no-default-config")
        _run(link_cmd)
        size_kib = so_path.stat().st_size / 1024.0
        print(f"PASS SDK LIB | {so_path.relative_to(ROOT)} ({size_kib:.1f} KiB, freestanding whitelist OK)")
        built.append(so_path)

    _write_pc(out_dir / "pkgconfig", "malphas_ecs", "Malphas Planar SoA ECS C11 SDK", ROOT / "sdk" / "include", out_dir)
    _write_pc(out_dir / "pkgconfig", "malphas_physics", "Malphas SoA Rigid-Body Physics C11 SDK", ROOT / "sdk" / "include", out_dir)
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
    args = parser.parse_args()

    build_sdk(args.out)
    if args.test:
        run_sdk_consumers(args.out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
