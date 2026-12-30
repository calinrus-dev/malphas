#!/usr/bin/env python3
"""Cross-compiles the full Android ARM64 (API 31+) PAL + Vulkan 1.3 renderer shared library.

Auto-discovers the Android NDK (`ANDROID_NDK_LATEST_HOME`, `ANDROID_NDK_HOME`,
`ANDROID_NDK_ROOT`, or standard Linux/macOS SDK paths) and builds
`build/android-arm64-player/libmalphas_android_pal.so` with `-std=c11 -Wall -Wextra -Werror`.
When `build/android-arm64-player/malphas_core_android.o` is present (built via
`pixi run build-android`), links a self-contained `libmalphas_android_pal.so` and verifies
exported symbols with `llvm-nm`.
"""

from __future__ import annotations

import argparse
import os
import platform
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
STOLAS_PAL = ROOT / "deps" / "stolas" / "pal"
PHOENIX_PAL = ROOT / "deps" / "phoenix" / "pal"

ANDROID_C_SOURCES = (
    ROOT / "pal" / "pal_android.c",
    ROOT / "pal" / "pal_audio.c",
    ROOT / "pal" / "pal_bench.c",
    ROOT / "pal" / "pal_stream.c",
    STOLAS_PAL / "stolas_os.c",
    STOLAS_PAL / "stolas_jobs.c",
    STOLAS_PAL / "stolas_kgen_shim.c",
    STOLAS_PAL / "stolas_vk_alloc.c",
    PHOENIX_PAL / "phx_audio_io.c",
    PHOENIX_PAL / "phx_audio_backends.c",
    PHOENIX_PAL / "phx_vk_fdtd.c",
    ROOT / "pal" / "vk_bootstrap.c",
    ROOT / "pal" / "vk_graph.c",
    ROOT / "pal" / "vk_hiz.c",
    ROOT / "pal" / "vk_device.c",
    ROOT / "pal" / "vk_swapchain.c",
    ROOT / "pal" / "vk_surfaces.c",
    ROOT / "pal" / "vk_capture.c",
    ROOT / "pal" / "vk_mesh.c",
    ROOT / "pal" / "vk_tex.c",
    ROOT / "pal" / "vk_rt.c",
    ROOT / "pal" / "vk_sirius.c",
    ROOT / "pal" / "vk_post.c",
    ROOT / "pal" / "vk_specular.c",
    ROOT / "pal" / "vk_ibl.c",
    ROOT / "pal" / "vk_skin.c",
    ROOT / "pal" / "vk_skin_instances.c",
    ROOT / "pal" / "vk_taa_post.c",
    ROOT / "pal" / "vk_swarm.c",
    ROOT / "pal" / "vk_particles.c",
    ROOT / "pal" / "vk_pipelines.c",
    ROOT / "pal" / "vk_renderer.c",
    ROOT / "pal" / "vk_frame_passes.c",
)


def find_ndk_clang(api_level: int) -> Path | None:
    host_tag = "darwin-x86_64" if platform.system() == "Darwin" else "linux-x86_64"
    roots: list[Path] = []
    for env_key in ("ANDROID_NDK_LATEST_HOME", "ANDROID_NDK_HOME", "ANDROID_NDK_ROOT", "ANDROID_NDK"):
        val = os.environ.get(env_key)
        if val:
            roots.append(Path(val))
    sdk = os.environ.get("ANDROID_HOME") or os.environ.get("ANDROID_SDK_ROOT")
    if sdk:
        ndk_parent = Path(sdk) / "ndk"
        if ndk_parent.is_dir():
            roots.extend(sorted(ndk_parent.iterdir(), reverse=True))
    for std_dir in (Path("/usr/local/lib/android/sdk/ndk"), Path.home() / "Android" / "Sdk" / "ndk"):
        if std_dir.is_dir():
            roots.extend(sorted(std_dir.iterdir(), reverse=True))

    target = f"aarch64-linux-android{api_level}-clang"
    for r in roots:
        cand = r / "toolchains" / "llvm" / "prebuilt" / host_tag / "bin" / target
        if cand.is_file():
            return cand
    found = shutil.which(target)
    return Path(found) if found else None


def verify_page_alignment(readelf: Path, binary: Path) -> None:
    result = subprocess.run([str(readelf), "-lW", str(binary)], check=True, capture_output=True, text=True)
    loads = [line.split() for line in result.stdout.splitlines() if line.lstrip().startswith("LOAD ")]
    if not loads or any(int(segment[-1], 0) < 16384 for segment in loads):
        raise RuntimeError(f"{binary} requires 16 KiB alignment on every LOAD segment")


def main() -> int:
    ap = argparse.ArgumentParser(description="Build Android ARM64 NDK PAL + Vulkan 1.3 renderer.")
    ap.add_argument("--api", type=int, default=31, help="Android API level (default: 31)")
    ap.add_argument("--require-ndk", action="store_true", help="Fail if Android NDK is not installed")
    args = ap.parse_args()

    cc = find_ndk_clang(args.api)
    if cc is None:
        msg = f"Android NDK aarch64-linux-android{args.api}-clang not found."
        if args.require_ndk:
            print(f"error: {msg}", file=sys.stderr)
            return 1
        print(f"SKIP ANDROID PAL | {msg} (set ANDROID_NDK_HOME to enable)")
        return 0

    out_dir = ROOT / "build" / "android-arm64-player"
    out_dir.mkdir(parents=True, exist_ok=True)
    out_so = out_dir / "libmalphas_android_pal.so"

    cmd = [
        str(cc),
        "-std=c11", "-Wall", "-Wextra", "-Werror", "-O2", "-fPIC", "-shared",
        "-Wl,-z,max-page-size=16384", "-Wl,-z,common-page-size=16384",
        f"-I{ROOT / 'pal'}",
        f"-I{STOLAS_PAL}",
        f"-I{PHOENIX_PAL}",
        *[str(p) for p in ANDROID_C_SOURCES],
        "-llog", "-lm", "-ldl",
        "-o", str(out_so),
    ]
    core_obj = out_dir / "malphas_core_android.o"
    if core_obj.is_file():
        cmd.insert(-4, str(core_obj))

    subprocess.run(cmd, check=True)
    verify_page_alignment(cc.parent / "llvm-readelf", out_so)
    sz_kib = out_so.stat().st_size / 1024.0

    nm = shutil.which("llvm-nm") or str(cc.parent / "llvm-nm")
    res = subprocess.run([nm, "-D", "--defined-only", str(out_so)], capture_output=True, text=True, check=True)
    exports = {line.split()[-1] for line in res.stdout.splitlines() if line.strip()}
    required = {"malphas_android_create", "malphas_android_step", "malphas_android_destroy", "malphas_vk_renderer_create_android"}
    if core_obj.is_file():
        required.update(("malphas_init", "malphas_tick", "malphas_shutdown"))
    if missing := required - exports:
        print(f"error: missing Android exports: {', '.join(sorted(missing))}", file=sys.stderr)
        return 2

    mode = "PAL+CORE" if core_obj.is_file() else "PAL"
    print(f"PASS ANDROID ARM64 ({mode}) | {out_so.relative_to(ROOT)} ({sz_kib:.1f} KiB, API {args.api}, 0 warnings)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
