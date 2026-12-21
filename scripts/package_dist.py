#!/usr/bin/env python3
"""Staff-grade packaging, standalone Mojo .mojoc precompilation, and relocatable bundle verifier."""

from __future__ import annotations

import argparse
import json
import os
import platform
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

_SCRIPTS_DIR = str(Path(__file__).resolve().parent)
if _SCRIPTS_DIR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR)

from package_common import (  # noqa: E402
    DIST_DIR,
    ENGINE_VERSION,
    ROOT,
    _assert_zero_editor_symbols,
    _capture,
    _make_executable,
    _run,
    _sha256_file,
)
from package_win64 import (  # noqa: E402
    _required_win64_shaders,
    _verify_ppm_image,
    build_win64_player_zip,
    verify_win64_player_zip,
)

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
        "vk_mesh.h", "vk_tex.h", "vk_rt.h", "vk_sirius.h", "vk_swarm.h", "vk_bootstrap.h", "vk_types.h", "vk_types_cmd.h",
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
    shutil.copytree(
        ROOT / "scripts" / "baker",
        scripts_stage / "baker",
        ignore=shutil.ignore_patterns("__pycache__", "*.pyc"),
    )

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
