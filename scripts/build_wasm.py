#!/usr/bin/env python3
"""Builds build/wasm/malphas_core.wasm (ECS and physics C ABI) and runs its checks under Node.

Mojo has no WebAssembly backend, so the 32-bit RISC-V IR it emits is retargeted; see sdk/wasm/README.md.
"""

from __future__ import annotations

import argparse
import re
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
from build_core import _rewrite_cpu_attrs, host_link_flags, require_llvm, run_cmd, strip_freestanding_abort_io  # noqa: E402
from build_sdk import SDK_LIBS, check_export_list  # noqa: E402

WASM_DIR = ROOT / "sdk" / "wasm"
TRIPLE = "wasm32-unknown-unknown"
# Same pointer size and integer alignment as wasm32, so every size and offset Mojo folded still holds.
ILP32_LAYOUT = "e-m:e-p:32:32-i64:64-n32-S128"
CC_FLAGS = [f"--target={TRIPLE}", "-O3", "-msimd128", "-mbulk-memory"]
C_FLAGS = [*CC_FLAGS, "-std=c11", "-ffreestanding", "-Wall", "-Wextra", "-Werror"]
RUNTIME_EXPORTS = ["malphas_alloc", "malphas_free"]
# malphas_wasm_rt.c wraps these to reject capacities whose size overflows 32 bits.
CHECKED = ("mecs_world_create", "mphys_world_required_bytes", "mphys_world_create")


def require(tool: str) -> str:
    path = shutil.which(tool)
    if not path:
        raise SystemExit(f"error: {tool} not found; run inside the Pixi environment")
    return path


def wasm_datalayout(cc: list[str]) -> str:
    ir = subprocess.run(
        [*cc, f"--target={TRIPLE}", "-S", "-emit-llvm", "-x", "c", "-", "-o", "-"],
        input="int unused;", check=True, capture_output=True, text=True,
    ).stdout
    return re.search(r'target datalayout = "([^"]+)"', ir)[1]


def retarget_ir(ir: str, datalayout: str) -> str:
    """Turns freestanding riscv32 IR into wasm32 IR."""
    if f'target datalayout = "{ILP32_LAYOUT}"' not in ir:
        raise RuntimeError(f"Mojo no longer emits the {ILP32_LAYOUT} data layout; compare it with wasm32 before retargeting")
    if "@llvm.riscv." in ir:
        raise RuntimeError("RISC-V intrinsic in the IR")
    ir = _rewrite_cpu_attrs(strip_freestanding_abort_io(ir), "generic")
    ir = ir.replace(ILP32_LAYOUT, datalayout, 1)
    ir = re.sub(r'target triple = "[^"]+"', f'target triple = "{TRIPLE}"', ir, count=1)
    # WebAssembly has no fused multiply-add, and LLVM would call `fmaf` once per lane.
    ir = re.sub(r"@llvm\.fma\.((?:v\d+)?f32)\(", r"@llvm.fmuladd.\1(", ir)
    return re.sub(rf"@({'|'.join(CHECKED)})\(", r"@\1_unchecked(", ir)


def wasm32_header(text: str) -> str:
    """The public header as a wasm32 C client sees it: pointers in structs keep their 8-byte slots."""
    text = re.sub(r"/\*.*?\*/", "", text, flags=re.S)
    text = re.sub(r"^M\w+_STATIC_ASSERT\(sizeof\(void\*\) == 8\);\n", "", text, flags=re.M)

    def widen(match: re.Match[str]) -> str:
        fields = [field.strip() for field in match[2].split(";")[:-1]]
        # The field after a pointer needs the alignment too, or it would fill the upper half of the slot.
        wide = ["*" in field or "*" in before for before, field in zip(["", *fields], fields)]
        return match[1] + " ".join(f"_Alignas(8) {f};" if w else f"{f};" for f, w in zip(fields, wide)) + "}"

    text = re.sub(r"(typedef struct \w+ \{)(.*?)\}", widen, text, flags=re.S)
    # Mojo declares these addresses as UInt64, and WebAssembly checks signatures.
    text = text.replace("MecsAllocFn alloc_fn, MecsFreeFn free_fn);", "uint64_t alloc_fn, uint64_t free_fn);\n"
                        "#define mecs_world_create(n, a, f) mecs_world_create(n, (uintptr_t)(a), (uintptr_t)(f))")
    return re.sub(r"void\*(\s+mecs_slab_column\([^;]*;)", r"uint64_t\1\n"
                  r"#define mecs_slab_column(...) ((void*)(uintptr_t)mecs_slab_column(__VA_ARGS__))", text)


def link(objects: list[Path], exports: list[str], out: Path, *flags: str) -> None:
    # A signature mismatch is only a warning by default, and traps when called.
    run_cmd([
        require("wasm-ld"), "--no-entry", "--fatal-warnings", "--stack-first", "-z", "stack-size=1048576", "--strip-all",
        *flags, *(f"--export={name}" for name in exports), *map(str, objects), "-o", str(out),
    ])


def build_wasm(out_dir: Path) -> Path:
    mojo, clang = require("mojo"), require("clang")
    require_llvm(clang)
    cc = [clang, *host_link_flags(clang)]
    out_dir.mkdir(parents=True, exist_ok=True)
    datalayout = wasm_datalayout(cc)

    def build_library(library: tuple[str, str, str]) -> tuple[Path, list[str]]:
        name, entry, header = library
        exports = check_export_list(ROOT / entry, ROOT / "sdk" / "include" / header)
        raw, ir, obj = (out_dir / f"{name}{suffix}" for suffix in (".riscv32.ll", ".wasm32.ll", ".o"))
        run_cmd([
            mojo, "build", "--target-triple", "riscv32-unknown-none-elf", "--target-cpu", "generic-rv32",
            "-I", str(ROOT / "packages"), "-D", "ASSERT=none", "--emit", "llvm", str(ROOT / entry), "-o", str(raw),
        ])
        ir.write_text(retarget_ir(raw.read_text(encoding="utf-8"), datalayout), encoding="utf-8")
        run_cmd([*cc, *CC_FLAGS, "-Wno-override-module", "-c", str(ir), "-o", str(obj)])
        return obj, exports

    runtime = out_dir / "malphas_wasm_rt.o"
    run_cmd([*cc, *C_FLAGS, "-c", str(WASM_DIR / "malphas_wasm_rt.c"), "-o", str(runtime)])
    objects, exports = [runtime], list(RUNTIME_EXPORTS)
    with ThreadPoolExecutor() as pool:
        for obj, names in pool.map(build_library, SDK_LIBS):
            objects.append(obj)
            exports += names

    core = out_dir / "malphas_core.wasm"
    link(objects, exports, core)
    print(f"PASS WASM CORE | {core} ({core.stat().st_size / 1024:.1f} KiB, {len(exports)} exports)")
    return core


def run_wasm_tests(out_dir: Path) -> None:
    """Runs the smoke client, then the unmodified C tests of every SDK export, inside WebAssembly."""
    node, clang = require("node"), require("clang")
    cc = [clang, *host_link_flags(clang)]
    run_cmd([node, str(WASM_DIR / "smoke.mjs"), str(out_dir / "malphas_core.wasm")])

    include = out_dir / "include"
    include.mkdir(exist_ok=True)
    for header in (ROOT / "sdk" / "include").glob("*.h"):
        (include / header.name).write_text(wasm32_header(header.read_text(encoding="utf-8")), encoding="utf-8")
    for name in ("math.h", "stdio.h", "stdlib.h", "string.h"):
        (include / name).write_text('#include "test_libc.h"\n', encoding="utf-8")
    objects = [out_dir / name for name in ("malphas_wasm_rt.o", "malphas_ecs.o", "malphas_physics.o")]

    def run_c_test(source: str) -> None:
        obj = out_dir / f"{Path(source).stem}.o"
        run_cmd([
            *cc, *C_FLAGS, "-Wno-unused-function", "-I", str(include), "-I", str(WASM_DIR),
            "-c", str(ROOT / "sdk" / source), "-o", str(obj),
        ])
        test = obj.with_suffix(".wasm")
        link([obj, *objects], ["main"], test, "--allow-undefined")
        run_cmd([node, str(WASM_DIR / "run_c_test.mjs"), str(test)])

    with ThreadPoolExecutor() as pool:
        list(pool.map(run_c_test, ("tests/test_sdk_ecs.c", "tests/test_sdk_physics.c", "examples/test_sdk_c11.c")))


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, default=ROOT / "build" / "wasm", help="Output directory")
    parser.add_argument("--test", action="store_true", help="Run the smoke client and the SDK C tests under Node")
    args = parser.parse_args()
    build_wasm(args.out)
    if args.test:
        run_wasm_tests(args.out)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
