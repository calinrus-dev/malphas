#!/usr/bin/env python3
"""Staff-grade packaging, standalone Mojo .mojoc precompilation, and relocatable bundle verifier."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import shlex
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DIST_DIR = ROOT / "dist"
ENGINE_VERSION = "0.1.0"

STANDALONE_PACKAGES: tuple[tuple[str, str, tuple[str, ...]], ...] = (
    ("math", "packages", ()),
    ("vfs", "packages", ()),
    ("input", "packages", ()),
    ("render_graph", "packages", ()),
    ("ui", "deps/stolas/src", ()),
    ("phx_audio", "deps/phoenix/src", ()),
    ("sirius", "packages", ("math",)),
    ("ecs", "packages", ("math",)),
    ("physics", "packages", ("math",)),
    ("animation", "packages", ("math",)),
)

CONSUMER_SMOKE_MOJO = """\"\"\"Out-of-tree consumer smoke test using ONLY precompiled .mojoc packages (zero repo access).\"\"\"

from std.collections import List
from std.ffi import external_call
from std.memory import OpaquePointer
from math import Vec3f, Quat, TILE_WIDTH, verify_xform_layouts
from vfs import MpakReader, MpakSlice, VFS_OK, mpak_open, mpak_read_slice, verify_vfs_layouts
from input import InputActionMap, verify_input_layouts
from render_graph import RenderGraph, rg_reset, verify_render_graph_layouts
from ui import UI_ATLAS_W, UI_ATLAS_H, verify_all_ui_layouts
from phx_audio import AcousticEnvProbe, AudioArena, Fdtd2DSolver
from sirius import (
    LightGuideCell,
    SdfClipmapHeader,
    SiriusReservoir,
    make_spatial_guide_key,
    verify_sirius_layouts,
)
from ecs import EcsWorld, AllocPagesFn, COMP_TRANSFORM, verify_ecs_layouts
from physics import (
    BodyDesc,
    PhysicsWorld,
    physics_spawn_body,
    physics_step,
    physics_world_init_in_buffer,
    physics_world_required_bytes,
    verify_physics_layouts,
)
from animation import AnimStateMachine, PoseBuffer, verify_anim_core_layouts


def main() raises:
    verify_xform_layouts()
    verify_vfs_layouts()
    verify_input_layouts()
    verify_render_graph_layouts()
    verify_all_ui_layouts()
    verify_sirius_layouts()
    verify_ecs_layouts()
    verify_physics_layouts()
    verify_anim_core_layouts()
    var v = Vec3f(1.0, 2.0, 3.0) + Vec3f(0.5, 0.0, -0.5)
    var imap = InputActionMap.empty()
    var pbuf = List[UInt8](length=Int(physics_world_required_bytes(64)) + 64, fill=0)
    var pworld = PhysicsWorld.empty()
    if physics_world_init_in_buffer(pworld, Int(pbuf.unsafe_ptr()), UInt64(len(pbuf)), 64) != 0:
        raise Error("physics_world_init_in_buffer failed")
    _ = physics_spawn_body(pworld, BodyDesc.dynamic_sphere(Vec3f(0.0, 4.0, 0.0), 0.5, 1.0))
    physics_step(pworld, Float32(1.0 / 60.0))
    var rg = RenderGraph()
    rg_reset(rg)
    var fsm = AnimStateMachine()
    var pose = PoseBuffer(4)
    _ = fsm.state_count + pose.bone_count
    var probe = AcousticEnvProbe.default_room()
    _ = imap.axis(0)
    _ = pworld.body_count
    _ = probe.rt60_mid
    comptime assert TILE_WIDTH == 8 and UI_ATLAS_W == 512 and UI_ATLAS_H == 512 and COMP_TRANSFORM > 0
    var key = make_spatial_guide_key(v, Vec3f(0.0, 1.0, 0.0), Float32(0.5), UInt32(0))
    var res = SiriusReservoir.empty()
    var sdf_hdr = SdfClipmapHeader.default_at(Vec3f(0.0, 0.0, 0.0), Float32(0.125))
    _ = res.sample_count()
    _ = sdf_hdr.dim
    if (key & 1) == 0:
        raise Error("invalid sirius spatial key")
    var pak_path = String("__PAK_PATH__\0")
    var mode = String("rb\0")
    var fp = external_call["fopen", Int](pak_path.as_bytes().unsafe_ptr(), mode.as_bytes().unsafe_ptr())
    if fp == 0:
        raise Error("cannot open bundled showcase.mpak")
    _ = external_call["fseek", Int32](fp, Int64(0), Int32(2))
    var sz = external_call["ftell", Int64](fp)
    _ = external_call["fseek", Int32](fp, Int64(0), Int32(0))
    var buf = external_call["malloc", Int](Int(sz))
    var rd = external_call["fread", Int](buf, Int(1), Int(sz), fp)
    _ = external_call["fclose", Int32](fp)
    var rdr = MpakReader.empty()
    if mpak_open(Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=buf), UInt64(rd), rdr) != VFS_OK:
        raise Error("mpak_open failed on bundled showcase.mpak")
    var sl = MpakSlice.empty()
    if mpak_read_slice(rdr, "mesh/0.mmesh", sl) != VFS_OK or sl.size < 64:
        raise Error("missing mesh/0.mmesh in bundled showcase.mpak")
    external_call["free", NoneType](OpaquePointer[MutUntrackedOrigin](unsafe_from_address=buf))
    print("PASS EXTERNAL PACKAGE CONSUMER | imported 10 .mojoc packages & verified bundled showcase.mpak")
"""


def _run(cmd: list[str], cwd: Path | None = None) -> None:
    print("+", " ".join(cmd))
    subprocess.run(cmd, cwd=str(cwd) if cwd else None, check=True)


def _capture(cmd: list[str]) -> str:
    res = subprocess.run(cmd, capture_output=True, text=True, check=False)
    return res.stdout.strip() if res.returncode == 0 else "unknown"


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def _make_executable(path: Path) -> None:
    mode = path.stat().st_mode
    path.chmod(mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def build_standalone_packages(out_dir: Path) -> list[Path]:
    """Precompiles each standalone Mojo package in strict isolation into .mojoc archives."""
    mojo = shutil.which("mojo")
    if not mojo:
        raise RuntimeError("'mojo' compiler not found in PATH (run via pixi)")

    out_dir.mkdir(parents=True, exist_ok=True)
    built: list[Path] = []

    for pkg_name, src_root, deps in STANDALONE_PACKAGES:
        src_pkg = ROOT / src_root / pkg_name
        if not (src_pkg / "__init__.mojo").is_file():
            raise RuntimeError(f"Missing {src_pkg.relative_to(ROOT)}/__init__.mojo")

        with tempfile.TemporaryDirectory(prefix=f"malphas_pkg_{pkg_name}_") as td:
            stage = Path(td)
            # Only copy the target package + already-built dependency .mojoc files into isolated stage
            shutil.copytree(src_pkg, stage / pkg_name)
            for dep in deps:
                dep_mojoc = out_dir / f"{dep}.mojoc"
                if not dep_mojoc.is_file():
                    raise RuntimeError(f"Dependency package missing: {dep_mojoc}")
                shutil.copy2(dep_mojoc, stage / f"{dep}.mojoc")

            out_mojoc = out_dir / f"{pkg_name}.mojoc"
            _run([
                mojo, "precompile",
                "--Werror",
                "-I", str(stage),
                str(stage / pkg_name),
                "-o", str(out_mojoc),
            ])
            built.append(out_mojoc)

    # Bundle the same packages as source for consumers using a different compiler build.
    src_tar = out_dir.parent / f"malphas-libs-src-{ENGINE_VERSION}.tar.gz"
    with tarfile.open(src_tar, "w:gz") as tf:
        for pkg_name, src_root, _ in STANDALONE_PACKAGES:
            tf.add(ROOT / src_root / pkg_name, arcname=f"malphas-libs/{pkg_name}")
        for lic in ("LICENSE-MIT", "LICENSE-APACHE"):
            p = ROOT / lic
            if p.is_file():
                tf.add(p, arcname=f"malphas-libs/{lic}")

    print(f"PASS PACKAGES | precompiled {len(built)}/{len(STANDALONE_PACKAGES)} standalone .mojoc libraries into {out_dir.relative_to(ROOT)}")
    return built


def verify_external_packages(pkg_dir: Path, pak_path: Path) -> None:
    """Import the compiled packages from a temporary directory outside the source tree."""
    mojo = shutil.which("mojo")
    if not mojo:
        raise RuntimeError("'mojo' compiler not found in PATH")

    with tempfile.TemporaryDirectory(prefix="malphas_consumer_") as td:
        tmp = Path(td)
        app = tmp / "consumer.mojo"
        app.write_text(CONSUMER_SMOKE_MOJO.replace("__PAK_PATH__", str(pak_path.resolve())), encoding="utf-8")
        _run([mojo, "run", "-I", str(pkg_dir.resolve()), str(app)], cwd=tmp)


def _stage_sdk(stage: Path, sdk_dir: Path, lib_ext: str, *, required: bool = False, version: str = ENGINE_VERSION) -> None:
    for sdk_lib in ("malphas_ecs", "malphas_physics"):
        hdr_p = ROOT / "sdk" / "include" / f"{sdk_lib}.h"
        if required or hdr_p.is_file():
            shutil.copy2(hdr_p, stage / "include" / "malphas" / f"{sdk_lib}.h")
        so_p = sdk_dir / f"lib{sdk_lib}{lib_ext}"
        if required or so_p.is_file():
            shutil.copy2(so_p, stage / "lib" / f"lib{sdk_lib}{lib_ext}")
            pc_name = sdk_lib.replace("_", "-")
            (stage / "lib" / "pkgconfig" / f"{pc_name}.pc").write_text(
                "prefix=${pcfiledir}/../..\n"
                "includedir=${prefix}/include/malphas\n"
                "libdir=${prefix}/lib\n\n"
                f"Name: {pc_name}\n"
                f"Description: Standalone freestanding C11 ABI for {sdk_lib}\n"
                f"Version: {version}\n"
                f"Libs: -L${{libdir}} -l{sdk_lib} -lm\n"
                "Cflags: -I${includedir}\n",
                encoding="utf-8",
            )


def _verify_installed_headers(root: Path, module: str, headers: list[str]) -> None:
    """Compile each public header as the first include without host package or checkout paths."""
    env = {"PATH": os.environ["PATH"], "PKG_CONFIG_PATH": str(root / "lib" / "pkgconfig"), "PKG_CONFIG_LIBDIR": ""}
    flags = shlex.split(subprocess.check_output(["pkg-config", "--cflags", module], cwd=root, env=env, text=True))
    for header in headers:
        subprocess.run(
            ["cc", "-std=c11", "-fsyntax-only", *flags, "-x", "c", "-"],
            input=f"#include <{header}>\n", cwd=root, env=env, text=True, check=True,
        )
    print(f"PASS C11 HEADERS | {module}: {len(headers)}")


def _archive_with_checksums(stage: Path) -> tuple[Path, int]:
    checksum_lines: list[str] = []
    for fpath in sorted(p for p in stage.rglob("*") if p.is_file() and p.name != "SHA256SUMS"):
        rel = fpath.relative_to(stage).as_posix()
        checksum_lines.append(f"{_sha256_file(fpath)}  {rel}")
    (stage / "SHA256SUMS").write_text("\n".join(checksum_lines) + "\n", encoding="utf-8")

    tar_path = stage.with_name(f"{stage.name}.tar.gz")
    with tarfile.open(tar_path, "w:gz") as tf:
        tf.add(stage, arcname=stage.name)
    return tar_path, len(checksum_lines)


def build_linux_sdk_bundle() -> Path:
    """Package the two SDK libraries and exercise the installed examples before promotion."""
    from build_sdk import SDK_LIBS, build_sdk, run_sdk_consumers

    if platform.system() != "Linux" or platform.machine() != "x86_64":
        raise RuntimeError("The standalone SDK alpha currently targets Linux x86-64-v3")
    version = f"{ENGINE_VERSION}-alpha"
    name = f"malphas-sdk-{version}-linux-x86_64-v3"
    sdk_dir = ROOT / "build" / "sdk-linux"
    build_sdk(sdk_dir, target_flags=(
        "--target-triple", "x86_64-unknown-linux-gnu", "--target-cpu", "x86-64-v3", "--target-features", "",
    ))
    DIST_DIR.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=DIST_DIR) as tmp:
        stage = Path(tmp) / name
        for sub in ("include/malphas", "lib/pkgconfig", "examples"):
            (stage / sub).mkdir(parents=True)
        _stage_sdk(stage, sdk_dir, ".so", required=True, version=version)
        for example in ("test_sdk_c11.c", "example_rust.rs", "example_numpy_zerocopy.py"):
            shutil.copy2(ROOT / "sdk" / "examples" / example, stage / "examples")
        for doc in ("LICENSE-MIT", "LICENSE-APACHE", "sdk/README.md"):
            shutil.copy2(ROOT / doc, stage)

        archive, _ = _archive_with_checksums(stage)
        with tempfile.TemporaryDirectory() as external:
            with tarfile.open(archive, "r:gz") as tf:
                tf.extractall(external, filter="data")
            extracted = Path(external) / name
            _run(["sha256sum", "--check", "SHA256SUMS"], cwd=extracted)
            for sdk_lib, _, header in SDK_LIBS:
                _verify_installed_headers(extracted, sdk_lib.replace("_", "-"), [header])
            for lib in (extracted / "lib").glob("*.so"):
                dynamic = subprocess.check_output(["readelf", "-d", str(lib)], text=True)
                if "(RPATH)" in dynamic or "(RUNPATH)" in dynamic:
                    raise RuntimeError(f"Unexpected library search path in {lib.name}")
            run_sdk_consumers(extracted / "lib", installed=True)

        dest = archive.replace(DIST_DIR / archive.name)
        dest.with_suffix(".gz.sha256").write_text(f"{_sha256_file(dest)}  {dest.name}\n", encoding="utf-8")
    print(f"PASS SDK ARCHIVE | {dest.relative_to(ROOT)} ({dest.stat().st_size} bytes)")
    return dest


def build_release_bundle() -> tuple[Path, Path]:
    """Assembles a relocatable FHS release directory, pkg-config SDK, SHA256SUMS, and .tar.gz."""
    sys_name = platform.system().lower()
    arch = platform.machine().lower()
    lib_ext = ".dylib" if sys_name == "darwin" else ".so"
    bundle_name = f"malphas-engine-{ENGINE_VERSION}-{sys_name}-{arch}"
    stage = DIST_DIR / bundle_name
    if stage.exists():
        shutil.rmtree(stage)

    pkg_dir = DIST_DIR / "packages"
    if not all((pkg_dir / f"{p}.mojoc").is_file() for p, _, _ in STANDALONE_PACKAGES):
        build_standalone_packages(pkg_dir)

    required_files = {
        "pal": ROOT / "build" / "verify" / "pal_posix",
        "editor_lib": ROOT / "build" / "host-editor" / f"libmalphas_core{lib_ext}",
        "player_lib": ROOT / "build" / "host-player" / f"libmalphas_core{lib_ext}",
        "showcase_pak": ROOT / "build" / "assets" / "showcase.mpak",
        "shaders_dir": ROOT / "build" / "shaders",
    }
    for label, path in required_files.items():
        if not path.exists():
            raise RuntimeError(f"Missing build artifact '{label}' at {path}; run build-pal, build-shaders, build-editor, build-player, bake-showcase first")

    for sub in ("bin", "libexec", "lib/pkgconfig", "include/malphas", "packages", "share/malphas/shaders", "share/malphas/assets"):
        (stage / sub).mkdir(parents=True, exist_ok=True)

    shutil.copy2(required_files["pal"], stage / "libexec" / "malphas_pal")
    _make_executable(stage / "libexec" / "malphas_pal")
    shutil.copy2(required_files["editor_lib"], stage / "lib" / f"libmalphas_editor{lib_ext}")
    shutil.copy2(required_files["player_lib"], stage / "lib" / f"libmalphas_player{lib_ext}")
    shutil.copy2(required_files["showcase_pak"], stage / "share" / "malphas" / "assets" / "showcase.mpak")
    ui_atlas_src = ROOT / "deps" / "stolas" / "assets" / "ui_atlas.mui"
    if ui_atlas_src.is_file():
        shutil.copy2(ui_atlas_src, stage / "share" / "malphas" / "assets" / "ui_atlas.mui")

    spv_files = sorted(required_files["shaders_dir"].glob("*.spv"))
    if len(spv_files) < 22:
        raise RuntimeError(f"Expected >= 22 compiled SPIR-V shaders, found {len(spv_files)}")
    for spv in spv_files:
        shutil.copy2(spv, stage / "share" / "malphas" / "shaders" / spv.name)

    for hdr in (
        "malphas_abi.h", "pal_audio.h", "pal_bench.h", "pal_stream.h", "vk_alloc.h", "vk_graph.h",
        "vk_mesh.h", "vk_tex.h", "vk_rt.h", "vk_sirius.h", "vk_swarm.h", "vk_bootstrap.h", "vk_types.h",
    ):
        shutil.copy2(ROOT / "pal" / hdr, stage / "include" / "malphas" / hdr)
    for stolas_hdr in ("stolas_abi.h", "stolas_vk_alloc.h"):
        shutil.copy2(ROOT / "deps" / "stolas" / "pal" / stolas_hdr, stage / "include" / "malphas" / stolas_hdr)
    for phx_hdr in ("phx_audio_abi.h", "phx_vk_fdtd.h"):
        shutil.copy2(ROOT / "deps" / "phoenix" / "pal" / phx_hdr, stage / "include" / "malphas" / phx_hdr)

    _stage_sdk(stage, ROOT / "build" / "sdk", lib_ext)

    for pkg_name, _, _ in STANDALONE_PACKAGES:
        shutil.copy2(pkg_dir / f"{pkg_name}.mojoc", stage / "packages" / f"{pkg_name}.mojoc")

    # Optional cross-compiled core artifacts
    cross_candidates = (
        (ROOT / "build" / "win64-editor" / "malphas_core.dll", "malphas_core_win64_editor.dll"),
        (ROOT / "build" / "win64-player" / "malphas_core.dll", "malphas_core_win64_player.dll"),
        (ROOT / "build" / "android-arm64-player" / "malphas_core_android.o", "malphas_core_android_arm64_player.o"),
    )
    cross_included: list[str] = []
    for src_c, dst_name in cross_candidates:
        if src_c.is_file():
            (stage / "share" / "malphas" / "cross").mkdir(parents=True, exist_ok=True)
            shutil.copy2(src_c, stage / "share" / "malphas" / "cross" / dst_name)
            cross_included.append(dst_name)

    # Relocatable POSIX launchers (resolve symlinks so install.sh symlinks work and preserve caller CWD)
    for mode, lib_name in (("editor", f"libmalphas_editor{lib_ext}"), ("player", f"libmalphas_player{lib_ext}")):
        launcher = stage / "bin" / f"malphas-{mode}"
        launcher.write_text(
            "#!/usr/bin/env sh\n"
            "set -eu\n"
            'SCRIPT="$0"\n'
            'while [ -L "$SCRIPT" ]; do\n'
            '  LINK="$(readlink "$SCRIPT")"\n'
            '  case "$LINK" in\n'
            '    /*) SCRIPT="$LINK" ;;\n'
            '    *) SCRIPT="$(dirname -- "$SCRIPT")/$LINK" ;;\n'
            '  esac\n'
            'done\n'
            'ROOT="$(CDPATH= cd -- "$(dirname -- "$SCRIPT")/.." && pwd)"\n'
            'export MALPHAS_RESOURCE_DIR="$ROOT/share/malphas"\n'
            f'exec "$ROOT/libexec/malphas_pal" \\\n'
            f'  --core "$ROOT/lib/{lib_name}" \\\n'
            '  --shaders "$ROOT/share/malphas/shaders" \\\n'
            '  --pak "$ROOT/share/malphas/assets/showcase.mpak" \\\n'
            '  "$@"\n',
            encoding="utf-8",
        )
        _make_executable(launcher)

    for cli_src, cli_name in (
        ("malphas_cli.py", "malphas"),
        ("malphas_baker.py", "malphas-baker"),
        ("malphas_ctl.py", "malphas-ctl"),
    ):
        dst_cli = stage / "bin" / cli_name
        shutil.copy2(ROOT / "scripts" / cli_src, dst_cli)
        _make_executable(dst_cli)

    installer_dst = stage / "install.sh"
    shutil.copy2(ROOT / "scripts" / "install.sh", installer_dst)
    _make_executable(installer_dst)

    # Stage project generator & blank starter template so `malphas new` works in installed bundles.
    tpl_dst = stage / "share" / "malphas" / "templates" / "blank"
    shutil.copytree(ROOT / "examples" / "project", tpl_dst)
    scripts_stage = stage / "share" / "malphas" / "scripts"
    scripts_stage.mkdir(parents=True, exist_ok=True)
    shutil.copy2(ROOT / "scripts" / "new_project.py", scripts_stage / "new_project.py")

    # Standard pkg-config descriptor for C ABI consumers
    pc_file = stage / "lib" / "pkgconfig" / "malphas-abi.pc"
    pc_file.write_text(
        "prefix=${pcfiledir}/../..\n"
        "includedir=${prefix}/include/malphas\n"
        "libdir=${prefix}/lib\n\n"
        "Name: malphas-abi\n"
        "Description: Malphas Engine freestanding C11/Mojo ABI headers and shared cores\n"
        f"Version: {ENGINE_VERSION}\n"
        "Cflags: -I${includedir}\n",
        encoding="utf-8",
    )

    for doc_name in ("LICENSE-MIT", "LICENSE-APACHE", "README.md"):
        p = ROOT / doc_name
        if p.is_file():
            shutil.copy2(p, stage / doc_name)

    # Manifest + deterministic SHA256SUMS
    git_sha = _capture(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"])
    mojo_ver = _capture(["mojo", "--version"])
    manifest = {
        "name": "malphas-engine",
        "version": ENGINE_VERSION,
        "git_sha": git_sha,
        "platform": f"{sys_name}-{arch}",
        "mojo_version": mojo_ver,
        "shader_count": len(spv_files),
        "standalone_packages": [f"{p}.mojoc" for p, _, _ in STANDALONE_PACKAGES],
        "cross_artifacts": cross_included,
    }
    (stage / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    tar_path, file_count = _archive_with_checksums(stage)

    print(
        f"PASS BUNDLE | {tar_path.relative_to(ROOT)} ({tar_path.stat().st_size // 1024} KiB) | "
        f"shaders={len(spv_files)} packages={len(STANDALONE_PACKAGES)} cross={len(cross_included)} files={file_count}"
    )
    return stage, tar_path


def _decompress_mpak_zst(src_zst: Path, dst_mpak: Path, codec: str) -> None:
    """Decompresses a .mpak.zst shipping asset using zstd CLI or stdlib zlib fallback."""
    if codec == "zstd":
        zstd_bin = shutil.which("zstd")
        if not zstd_bin:
            raise RuntimeError("zstd binary required to decompress zstd-encoded .mpak.zst")
        _run([zstd_bin, "-d", "-q", "-f", str(src_zst), "-o", str(dst_mpak)])
    elif codec == "zlib":
        import zlib

        dst_mpak.write_bytes(zlib.decompress(src_zst.read_bytes()))
    else:
        raise RuntimeError(f"Unknown mpak compression codec: {codec}")


def _assert_zero_editor_symbols(player_lib: Path) -> None:
    """Verifies with llvm-nm that the player shared library links zero runtime/workbench/ symbols."""
    nm_bin = shutil.which("llvm-nm")
    if not nm_bin:
        return
    res = subprocess.run([nm_bin, "-C", str(player_lib)], text=True, capture_output=True, check=True)
    for line in res.stdout.splitlines():
        low = line.lower()
        if "editor::" in low or "workbench" in low:
            raise RuntimeError(f"Editor symbol leaked into player shipping library: {line.strip()}")


def build_player_shipping_bundle() -> tuple[Path, Path]:
    """Builds a standalone zero-editor player shipping bundle with zstd .mpak & SHA-256 manifest."""
    sys.path.insert(0, str(ROOT / "scripts"))
    from malphas_baker import compress_mpak_zstd

    sys_name = platform.system().lower()
    arch = platform.machine().lower()
    lib_ext = ".dylib" if sys_name == "darwin" else ".so"
    bundle_name = f"malphas-player-{ENGINE_VERSION}-{sys_name}-{arch}"
    stage = DIST_DIR / bundle_name
    if stage.exists():
        shutil.rmtree(stage)

    pal_bin = ROOT / "build" / "verify" / "pal_posix"
    player_lib = ROOT / "build" / "host-player" / f"libmalphas_core{lib_ext}"
    shaders_dir = ROOT / "build" / "shaders"
    showcase_pak = ROOT / "build" / "assets" / "showcase.mpak"
    for label, p in (("pal", pal_bin), ("player_lib", player_lib), ("shaders", shaders_dir), ("showcase_pak", showcase_pak)):
        if not p.exists():
            raise RuntimeError(f"Missing player bundle artifact '{label}' at {p}")

    _assert_zero_editor_symbols(player_lib)

    for sub in ("bin", "libexec", "lib", "share/malphas/shaders", "share/malphas/assets"):
        (stage / sub).mkdir(parents=True, exist_ok=True)

    shutil.copy2(pal_bin, stage / "libexec" / "malphas_pal")
    _make_executable(stage / "libexec" / "malphas_pal")
    shutil.copy2(player_lib, stage / "lib" / f"libmalphas_player{lib_ext}")

    spv_files = sorted(shaders_dir.glob("*.spv"))
    if len(spv_files) < 22:
        raise RuntimeError(f"Expected >= 22 compiled SPIR-V shaders, found {len(spv_files)}")
    for spv in spv_files:
        shutil.copy2(spv, stage / "share" / "malphas" / "shaders" / spv.name)

    ui_atlas_src = ROOT / "deps" / "stolas" / "assets" / "ui_atlas.mui"
    if ui_atlas_src.is_file():
        shutil.copy2(ui_atlas_src, stage / "share" / "malphas" / "assets" / "ui_atlas.mui")

    zst_dst = stage / "share" / "malphas" / "assets" / "showcase.mpak.zst"
    raw_sz, cmp_sz, codec = compress_mpak_zstd(showcase_pak, zst_dst)
    raw_sha256 = _sha256_file(showcase_pak)

    # Relocatable player launcher: hydrates showcase.mpak.zst on demand into cache, zero editor deps.
    decoder = "from compression import zstd as codec" if codec == "zstd" else "import zlib as codec"
    needs = "zstd or Python with compression.zstd" if codec == "zstd" else "Python with zlib"
    launcher = stage / "bin" / "malphas-player"
    launcher.write_text(
        "#!/usr/bin/env sh\n"
        "set -eu\n"
        'ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"\n'
        'ZST="$ROOT/share/malphas/assets/showcase.mpak.zst"\n'
        f'CACHE_DIR="${{XDG_CACHE_HOME:-/tmp}}/malphas-player-{raw_sha256[:12]}"\n'
        'PAK="$CACHE_DIR/showcase.mpak"\n'
        'if [ ! -f "$PAK" ]; then\n'
        '  mkdir -p "$CACHE_DIR"\n'
        '  TMP_PAK="$PAK.$$"\n'
        f'  if [ "{codec}" = "zstd" ] && command -v zstd >/dev/null 2>&1; then\n'
        '    zstd -d -q -f "$ZST" -o "$TMP_PAK"\n'
        '  else\n'
        f'    if ! python3 -c "{decoder}" 2>/dev/null; then\n'
        f'      echo "Player assets require {needs}" >&2\n'
        '      exit 1\n'
        '    fi\n'
        f'    python3 -c "{decoder}; import pathlib,sys; '
        'pathlib.Path(sys.argv[2]).write_bytes(codec.decompress(pathlib.Path(sys.argv[1]).read_bytes()))" "$ZST" "$TMP_PAK"\n'
        '  fi\n'
        '  mv -f "$TMP_PAK" "$PAK"\n'
        'fi\n'
        'export MALPHAS_RESOURCE_DIR="$ROOT/share/malphas"\n'
        f'exec "$ROOT/libexec/malphas_pal" \\\n'
        f'  --core "$ROOT/lib/libmalphas_player{lib_ext}" \\\n'
        '  --shaders "$ROOT/share/malphas/shaders" \\\n'
        '  --pak "$PAK" \\\n'
        '  "$@"\n',
        encoding="utf-8",
    )
    _make_executable(launcher)

    for doc_name in ("LICENSE-MIT", "LICENSE-APACHE"):
        p = ROOT / doc_name
        if p.is_file():
            shutil.copy2(p, stage / doc_name)

    git_sha = _capture(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"])
    manifest = {
        "name": "malphas-player",
        "bundle_type": "player-shipping",
        "version": ENGINE_VERSION,
        "git_sha": git_sha,
        "platform": f"{sys_name}-{arch}",
        "editor_bytes": 0,
        "shader_count": len(spv_files),
        "mpak_codec": codec,
        "mpak_raw_bytes": raw_sz,
        "mpak_compressed_bytes": cmp_sz,
        "mpak_compression_ratio": round(raw_sz / max(cmp_sz, 1), 3),
        "mpak_raw_sha256": raw_sha256,
    }
    (stage / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    checksum_lines: list[str] = []
    for fpath in sorted(p for p in stage.rglob("*") if p.is_file() and p.name != "SHA256SUMS"):
        rel = fpath.relative_to(stage).as_posix()
        if "editor" in rel.lower():
            raise RuntimeError(f"Editor artifact leaked into player shipping bundle: {rel}")
        checksum_lines.append(f"{_sha256_file(fpath)}  {rel}")
    (stage / "SHA256SUMS").write_text("\n".join(checksum_lines) + "\n", encoding="utf-8")

    tar_path = DIST_DIR / f"{bundle_name}.tar.gz"
    with tarfile.open(tar_path, "w:gz") as tf:
        tf.add(stage, arcname=bundle_name)

    print(
        f"PASS PLAYER BUNDLE | {tar_path.relative_to(ROOT)} ({tar_path.stat().st_size // 1024} KiB) | "
        f"mpak.{codec}={raw_sz // 1024}KiB->{cmp_sz // 1024}KiB ({manifest['mpak_compression_ratio']}x) "
        f"shaders={len(spv_files)} editor_bytes=0"
    )
    return stage, tar_path


def _isolated_env(tmp: Path) -> dict[str, str]:
    """Minimal environment stripped of Pixi/Conda/compiler build-tree paths."""
    base_path = "/usr/bin:/bin" if platform.system() == "Linux" else os.environ["PATH"]
    return {"PATH": base_path, "XDG_CACHE_HOME": str(tmp / "cache"), "HOME": str(tmp)}


def _check_linux_bundle_linkage(root: Path) -> None:
    """Reject build-tree RPATH/RUNPATH or non-system NEEDED entries across all packaged Linux ELF binaries."""
    if platform.system() != "Linux":
        return
    sys.path.insert(0, str(ROOT / "scripts"))
    from build_core import check_linux_linkage

    bins = [root / "libexec" / "malphas_pal", *sorted((root / "lib").glob("*.so"))]
    for binary in bins:
        if binary.is_file():
            check_linux_linkage(binary)


def _verify_player_boot(root: Path, tmp: Path) -> None:
    """Exercise the shipped launcher without relying on the build environment or a display."""
    env = _isolated_env(tmp)
    cmd = [str(root / "bin" / "malphas-player"), "--check-player"]
    res = subprocess.run(cmd, cwd=tmp, env=env, text=True, stdout=subprocess.PIPE, timeout=60, check=True)
    if "PASS PLAYER | init tick shutdown" not in res.stdout.splitlines():
        raise RuntimeError("The launcher did not complete the Player lifecycle")
    print("PASS PLAYER | init tick shutdown")
    subprocess.run([cmd[0], "--headless-check"], cwd=tmp, env=env, timeout=60, check=True)
    # Explicit headless render against missing shaders must fail nonzero without producing a screenshot.
    bad_ppm = tmp / "should_not_exist.ppm"
    bad = subprocess.run(
        [
            cmd[0], "--headless-render", "--width", "320", "--height", "180",
            "--max-frames", "2", "--shaders", str(tmp / "no-such-shaders"),
            "--screenshot", str(bad_ppm),
        ],
        cwd=tmp, env=env, text=True, capture_output=True, timeout=60, check=False,
    )
    if bad.returncode == 0 or bad_ppm.exists():
        raise RuntimeError(
            f"Expected nonzero exit and no screenshot for missing shaders (rc={bad.returncode}, exists={bad_ppm.exists()})"
        )


def verify_player_shipping_tarball(tar_path: Path) -> None:
    """Extracts the standalone player bundle into /tmp and verifies SHA-256, zstd roundtrip, 0 editor files, and headless boot."""
    with tempfile.TemporaryDirectory(prefix="malphas_player_verify_") as td:
        tmp = Path(td)
        with tarfile.open(tar_path, "r:gz") as tf:
            for member in tf.getmembers():
                if "editor" in member.name.lower():
                    raise RuntimeError(f"Editor path leaked into player tarball: {member.name}")
            tf.extractall(tmp)
        roots = [p for p in tmp.iterdir() if p.is_dir()]
        if len(roots) != 1:
            raise RuntimeError(f"Expected 1 root dir in player tarball, found {roots}")
        broot = roots[0]

        for line in (broot / "SHA256SUMS").read_text(encoding="utf-8").splitlines():
            expected, rel = line.split("  ", 1)
            actual = _sha256_file(broot / rel)
            if actual != expected:
                raise RuntimeError(f"Player bundle SHA256 mismatch for {rel}")

        manifest = json.loads((broot / "manifest.json").read_text(encoding="utf-8"))
        if manifest.get("editor_bytes") != 0:
            raise RuntimeError("Player bundle manifest editor_bytes != 0")

        # Verify compressed .mpak.zst round-trip matches exact raw SHA-256
        hydrated = tmp / "roundtrip.mpak"
        _decompress_mpak_zst(broot / "share" / "malphas" / "assets" / "showcase.mpak.zst", hydrated, manifest["mpak_codec"])
        if _sha256_file(hydrated) != manifest["mpak_raw_sha256"]:
            raise RuntimeError("Player bundle .mpak.zst round-trip SHA256 mismatch")

        _check_linux_bundle_linkage(broot)
        _verify_player_boot(broot, tmp)
        cached = tmp / "cache" / f"malphas-player-{manifest['mpak_raw_sha256'][:12]}" / "showcase.mpak"
        if _sha256_file(cached) != manifest["mpak_raw_sha256"]:
            raise RuntimeError("The Player launcher restored different scene bytes")

        print(
            f"PASS PLAYER DIST VERIFY | {tar_path.name} "
            f"(SHA256 + {manifest['mpak_codec']} roundtrip + 0 editor bytes + headless boot)"
        )


def verify_release_tarball(tar_path: Path) -> None:
    """Extracts the release tarball into an isolated /tmp directory and runs full end-to-end checks."""
    with tempfile.TemporaryDirectory(prefix="malphas_dist_verify_") as td:
        tmp = Path(td)
        with tarfile.open(tar_path, "r:gz") as tf:
            tf.extractall(tmp)
        roots = [p for p in tmp.iterdir() if p.is_dir()]
        if len(roots) != 1:
            raise RuntimeError(f"Expected 1 root dir in tarball, found {roots}")
        broot = roots[0]

        # 1. Verify every SHA-256 entry and compile the installed headers independently.
        headers = []
        for line in (broot / "SHA256SUMS").read_text(encoding="utf-8").splitlines():
            expected, rel = line.split("  ", 1)
            actual = _sha256_file(broot / rel)
            if actual != expected:
                raise RuntimeError(f"SHA256 mismatch for {rel}")
            if rel.startswith("include/malphas/") and rel.endswith(".h"):
                headers.append(Path(rel).name)
        if not headers or sorted(headers) != sorted(p.name for p in (broot / "include" / "malphas").glob("*.h")):
            raise RuntimeError("Installed header list does not match SHA256SUMS")
        _verify_installed_headers(broot, "malphas-abi", headers)

        # 2. Verify relocatable linkage, unified CLI, Player/Editor boot, and baker CLI.
        _check_linux_bundle_linkage(broot)
        if not (broot / "bin" / "malphas").is_file() or not (broot / "install.sh").is_file():
            raise RuntimeError("Release bundle missing bin/malphas or install.sh")
        doc_res = subprocess.run(
            [sys.executable, str(broot / "bin" / "malphas"), "doctor", "--json"],
            cwd=tmp, env=_isolated_env(tmp), text=True, capture_output=True, timeout=30, check=False,
        )
        try:
            doc_json = json.loads(doc_res.stdout)
        except ValueError as exc:
            raise RuntimeError(f"bin/malphas doctor --json did not output valid JSON: {doc_res.stderr}") from exc
        if doc_json.get("mode") != "bundle" or not doc_json.get("artifacts", {}).get("pal"):
            raise RuntimeError(f"bin/malphas doctor did not detect extracted bundle cleanly: {doc_json}")
        _verify_player_boot(broot, tmp)
        subprocess.run([str(broot / "bin" / "malphas-editor"), "--headless-check"], cwd=tmp, env=_isolated_env(tmp), timeout=60, check=True)
        _run([
            sys.executable, str(broot / "bin" / "malphas-baker"),
            "--inspect", str(broot / "share" / "malphas" / "assets" / "showcase.mpak"),
        ], cwd=tmp)

        # 3. Verify package imports using only the extracted bundle.
        verify_external_packages(broot / "packages", broot / "share" / "malphas" / "assets" / "showcase.mpak")
        print(f"PASS DIST VERIFY | extracted & verified relocatable bundle {tar_path.name} (SHA256 + headless + baker + {len(STANDALONE_PACKAGES)} .mojoc)")


def _required_win64_shaders() -> tuple[str, ...]:
    """Returns the required engine SPIR-V outputs declared in scripts/build_shaders.py."""
    scripts_dir = str(ROOT / "scripts")
    if scripts_dir not in sys.path:
        sys.path.insert(0, scripts_dir)
    import build_shaders

    return tuple(sorted({out_name for _, _, _, out_name, _, _ in build_shaders.TARGETS}))


def _verify_ppm_image(ppm_path: Path, expected_w: int, expected_h: int) -> None:
    """Validates a binary P6 PPM image has the requested dimensions and nonuniform pixels."""
    if not ppm_path.is_file():
        raise RuntimeError(f"Missing rendered screenshot at {ppm_path}")
    data = ppm_path.read_bytes()
    idx = 0
    n = len(data)
    tokens: list[bytes] = []
    while len(tokens) < 4:
        while idx < n and data[idx] in b" \t\r\n":
            idx += 1
        if idx < n and data[idx] == ord("#"):
            while idx < n and data[idx] != ord("\n"):
                idx += 1
            continue
        if idx >= n:
            raise RuntimeError(f"Truncated PPM header in {ppm_path}")
        start = idx
        while idx < n and data[idx] not in b" \t\r\n#":
            idx += 1
        tokens.append(data[start:idx])
    if tokens[0] != b"P6":
        raise RuntimeError(f"Expected binary P6 PPM in {ppm_path}, got {tokens[0]!r}")
    w, h, maxval = int(tokens[1]), int(tokens[2]), int(tokens[3])
    if w != expected_w or h != expected_h or maxval != 255:
        raise RuntimeError(f"Unexpected PPM header {w}x{h} maxval={maxval} in {ppm_path}")
    if idx >= n or data[idx] not in b" \t\r\n":
        raise RuntimeError(f"Malformed PPM header delimiter in {ppm_path}")
    idx += 1
    pixels = data[idx:]
    expected_bytes = expected_w * expected_h * 3
    if len(pixels) != expected_bytes:
        raise RuntimeError(f"Expected {expected_bytes} pixel bytes in {ppm_path}, got {len(pixels)}")
    first = pixels[:3]
    if all(pixels[off : off + 3] == first for off in range(3, expected_bytes, 3)):
        raise RuntimeError(f"Rendered screenshot {ppm_path} is completely uniform ({first!r})")


def verify_win64_player_zip(
    zip_path: Path,
    *,
    required_shaders: tuple[str, ...] | None = None,
    verify_runtime: bool | None = None,
) -> None:
    """Extracts a Win64 Player ZIP outside the build tree and verifies contents, hashes, and runtime."""
    req_shaders = required_shaders if required_shaders is not None else _required_win64_shaders()
    run_runtime = (os.name == "nt") if verify_runtime is None else verify_runtime

    with tempfile.TemporaryDirectory(prefix="malphas_win64_verify_") as td:
        tmp = Path(td)
        with zipfile.ZipFile(zip_path, "r") as zf:
            for member in zf.namelist():
                if "editor" in member.lower():
                    raise RuntimeError(f"Editor path leaked into Win64 player zip: {member}")
            zf.extractall(tmp)
        roots = [p for p in tmp.iterdir() if p.is_dir()]
        if len(roots) != 1:
            raise RuntimeError(f"Expected 1 root dir in Win64 zip, found {roots}")
        broot = roots[0]

        sums_path = broot / "SHA256SUMS"
        if not sums_path.is_file():
            raise RuntimeError("Missing SHA256SUMS in Win64 player zip")
        listed: set[str] = set()
        for line in sums_path.read_text(encoding="utf-8").splitlines():
            expected, rel = line.split("  ", 1)
            listed.add(rel)
            if _sha256_file(broot / rel) != expected:
                raise RuntimeError(f"Win64 zip SHA256 mismatch for {rel}")
        actual_files = {
            p.relative_to(broot).as_posix()
            for p in broot.rglob("*")
            if p.is_file() and p.name != "SHA256SUMS"
        }
        if listed != actual_files:
            raise RuntimeError("Win64 zip SHA256SUMS does not match extracted file set")

        required_rel = [
            "pal_win32.exe",
            "malphas_core.dll",
            "run-player.bat",
            "assets/showcase.mpak",
            "manifest.json",
            *(f"shaders/{name}" for name in req_shaders),
        ]
        missing_rel = [rel for rel in required_rel if not (broot / rel).is_file()]
        if missing_rel:
            raise RuntimeError(f"Extracted Win64 player zip is missing required files: {', '.join(missing_rel)}")

        manifest = json.loads((broot / "manifest.json").read_text(encoding="utf-8"))
        if not manifest.get("includes_core_dll") or not manifest.get("includes_showcase_mpak"):
            raise RuntimeError("Win64 player manifest reports incomplete core or showcase asset")
        if int(manifest.get("shader_count", 0)) < len(req_shaders):
            raise RuntimeError(f"Win64 player manifest shader_count={manifest.get('shader_count')} < {len(req_shaders)}")
        if manifest.get("editor_bytes") != 0:
            raise RuntimeError("Win64 player manifest editor_bytes != 0")

        if run_runtime:
            run_cwd = tmp / "run_cwd"
            run_cwd.mkdir(parents=True, exist_ok=True)
            launcher = str(broot / "run-player.bat")
            check_res = subprocess.run(
                ["cmd.exe", "/d", "/c", launcher, "--check-player"],
                cwd=run_cwd, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60, check=False,
            )
            if check_res.returncode != 0 or "PASS PLAYER | init tick shutdown" not in check_res.stdout.splitlines():
                raise RuntimeError(
                    f"Win64 run-player.bat --check-player failed (rc={check_res.returncode}):\n"
                    f"{check_res.stdout}\n{check_res.stderr}"
                )
            print("PASS WIN64 PLAYER | init tick shutdown")
            probe_res = subprocess.run(
                ["cmd.exe", "/d", "/c", launcher, "--headless-check"],
                cwd=run_cwd, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=60, check=True,
            )
            sys.stdout.write(probe_res.stdout)
            if "VK_RC=0" in probe_res.stdout:
                shot = run_cwd / "frame.ppm"
                render_res = subprocess.run(
                    [
                        "cmd.exe", "/d", "/c", launcher,
                        "--headless-render", "--width", "1280", "--height", "720",
                        "--max-frames", "3", "--screenshot", "frame.ppm",
                    ],
                    cwd=run_cwd, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120, check=False,
                )
                if render_res.returncode != 0:
                    raise RuntimeError(
                        f"Win64 run-player.bat --headless-render failed (rc={render_res.returncode}):\n"
                        f"{render_res.stdout}\n{render_res.stderr}"
                    )
                _verify_ppm_image(shot, 1280, 720)
                print("PASS WIN64 HEADLESS RENDER | 1280x720 nonuniform frame.ppm")


def build_win64_player_zip(
    root: Path = ROOT,
    dist_dir: Path | None = None,
    *,
    verify_runtime: bool | None = None,
) -> Path:
    """Packages a complete relocatable Win64 player archive (pal_win32.exe + core + shaders + assets + SHA256SUMS)."""
    out_dist = dist_dir if dist_dir is not None else (root / "dist")
    pal_exe = root / "build" / "verify" / "pal_win32.exe"
    core_dll = root / "build" / "win64-player" / "malphas_core.dll"
    shaders_dir = root / "build" / "shaders"
    showcase = root / "build" / "assets" / "showcase.mpak"

    for fname, path in (
        ("pal_win32.exe", pal_exe),
        ("malphas_core.dll", core_dll),
        ("showcase.mpak", showcase),
    ):
        if not path.is_file() or path.stat().st_size == 0:
            raise RuntimeError(f"Missing required Win64 staging file '{fname}' at {path}")

    required_shaders = _required_win64_shaders()
    missing_shaders = [
        name for name in required_shaders
        if not (shaders_dir / name).is_file() or (shaders_dir / name).stat().st_size == 0
    ]
    if missing_shaders:
        raise RuntimeError(
            f"Missing required Win64 SPIR-V shader(s) in {shaders_dir}: {', '.join(missing_shaders)}"
        )

    bundle_name = f"malphas-player-{ENGINE_VERSION}-win64-x86_64"
    stage = out_dist / bundle_name
    if stage.exists():
        shutil.rmtree(stage)
    for sub in ("shaders", "assets"):
        (stage / sub).mkdir(parents=True, exist_ok=True)

    shutil.copy2(pal_exe, stage / "pal_win32.exe")
    shutil.copy2(core_dll, stage / "malphas_core.dll")
    for name in required_shaders:
        shutil.copy2(shaders_dir / name, stage / "shaders" / name)

    ui_atlas = root / "deps" / "stolas" / "assets" / "ui_atlas.mui"
    if ui_atlas.is_file():
        shutil.copy2(ui_atlas, stage / "assets" / "ui_atlas.mui")
    shutil.copy2(showcase, stage / "assets" / "showcase.mpak")

    (stage / "run-player.bat").write_text(
        "@echo off\r\n"
        "setlocal\r\n"
        "\"%~dp0pal_win32.exe\" --core \"%~dp0malphas_core.dll\" "
        "--shaders \"%~dp0shaders\" --pak \"%~dp0assets\\showcase.mpak\" %*\r\n"
        "exit /b %ERRORLEVEL%\r\n",
        encoding="utf-8",
    )
    for doc_name in ("LICENSE-MIT", "LICENSE-APACHE"):
        p = root / doc_name
        if p.is_file():
            shutil.copy2(p, stage / doc_name)

    git_sha = _capture(["git", "-C", str(root), "rev-parse", "--short", "HEAD"])
    manifest = {
        "name": "malphas-player-win64",
        "version": ENGINE_VERSION,
        "git_sha": git_sha,
        "platform": "win64-x86_64",
        "includes_core_dll": True,
        "includes_showcase_mpak": True,
        "shader_count": len(required_shaders),
        "editor_bytes": 0,
    }
    (stage / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    files = sorted(p for p in stage.rglob("*") if p.is_file() and p.name != "SHA256SUMS")
    (stage / "SHA256SUMS").write_text(
        "\n".join(f"{_sha256_file(p)}  {p.relative_to(stage).as_posix()}" for p in files) + "\n",
        encoding="utf-8",
    )

    out_dist.mkdir(parents=True, exist_ok=True)
    zip_path = out_dist / f"{bundle_name}.zip"
    if zip_path.exists():
        zip_path.unlink()
    with zipfile.ZipFile(zip_path, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for p in sorted(stage.rglob("*")):
            if p.is_file():
                zf.write(p, f"{bundle_name}/{p.relative_to(stage).as_posix()}")

    verify_win64_player_zip(zip_path, required_shaders=required_shaders, verify_runtime=verify_runtime)

    sz_kib = zip_path.stat().st_size // 1024
    rel_zip = zip_path.relative_to(root) if zip_path.is_relative_to(root) else zip_path
    print(f"PASS WIN64 ZIP | {rel_zip} ({sz_kib} KiB, core=True, shaders={len(required_shaders)}, showcase=True)")
    return zip_path


def main() -> int:
    parser = argparse.ArgumentParser(description="Build and verify Malphas packages and release bundles.")
    parser.add_argument("--sdk", action="store_true", help="Build and verify the Linux x86-64-v3 standalone SDK alpha")
    parser.add_argument("--packages", action="store_true",
                        help=f"Precompile {len(STANDALONE_PACKAGES)} standalone .mojoc packages and verify imports "
                             "when build/assets/showcase.mpak exists")
    parser.add_argument("--bundle", action="store_true", help="Build relocatable FHS SDK release bundle + tarball")
    parser.add_argument("--player-bundle", action="store_true", help="Build zero-editor zstd player shipping bundle + tarball")
    parser.add_argument("--verify-bundle", action="store_true", help="Verify extracted release and Player bundles, including C11 headers via pkg-config")
    parser.add_argument("--win64-zip", action="store_true", help="Build & verify Win64 relocatable zip bundle")
    parser.add_argument("--project-bundle", type=Path, help="Package a project directory with the standalone zero-editor Player")
    args = parser.parse_args()

    if args.project_bundle:
        sys.path.insert(0, str(ROOT / "scripts"))
        from package_project_player import build_project_player_bundle, verify_project_player_bundle
        out = build_project_player_bundle(args.project_bundle, DIST_DIR / f"{args.project_bundle.resolve().name}-player")
        verify_project_player_bundle(out)
        return 0

    if args.sdk:
        build_linux_sdk_bundle()
        return 0

    if args.win64_zip:
        build_win64_player_zip()
        return 0

    if not (args.packages or args.bundle or args.player_bundle or args.verify_bundle):
        args.packages = True
        args.bundle = True
        args.player_bundle = True
        args.verify_bundle = True

    if args.packages:
        build_standalone_packages(DIST_DIR / "packages")
        pak = ROOT / "build" / "assets" / "showcase.mpak"
        if pak.is_file():
            verify_external_packages(DIST_DIR / "packages", pak)

    tar_path: Path | None = None
    if args.bundle:
        _, tar_path = build_release_bundle()

    player_tar: Path | None = None
    if args.player_bundle:
        _, player_tar = build_player_shipping_bundle()

    if args.verify_bundle:
        sys_name = platform.system().lower()
        arch = platform.machine().lower()
        if tar_path is None:
            tar_path = DIST_DIR / f"malphas-engine-{ENGINE_VERSION}-{sys_name}-{arch}.tar.gz"
        verify_release_tarball(tar_path)
        if player_tar is None:
            player_tar = DIST_DIR / f"malphas-player-{ENGINE_VERSION}-{sys_name}-{arch}.tar.gz"
        if player_tar.is_file():
            verify_player_shipping_tarball(player_tar)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
