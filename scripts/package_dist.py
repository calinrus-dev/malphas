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
from concurrent.futures import Future, ThreadPoolExecutor
from pathlib import Path

_SCRIPTS_DIR = str(Path(__file__).resolve().parent)
if _SCRIPTS_DIR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR)

from build_core import MOJO_SOURCE_FOLDERS  # noqa: E402
from package_common import (  # noqa: E402
    DIST_DIR,
    ENGINE_VERSION,
    LAUNCHER_PROLOGUE,
    ROOT,
    _assert_zero_editor_symbols,
    _capture,
    _declared_spv_files,
    _make_executable,
    _run,
    _sha256_file,
    _stage_engine_assets,
    _write_tar_gz,
)
from package_dist_smoke import CONSUMER_SMOKE_MOJO  # noqa: E402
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
    ("ui", "deps/stolas/src", ()),
    ("phx_audio", "deps/phoenix/src", ()),
    ("sirius", "packages", ("math",)),
    ("ecs", "packages", ("math",)),
    ("physics", "packages", ("math",)),
    ("animation", "packages", ("math",)),
    ("nav", "packages", ("math",)),
    ("hud", "packages", ("math",)),
    ("tween", "packages", ("math",)),
    ("foley", "packages", ("math",)),
    ("behavior", "packages", ("math",)),
    ("net", "packages", ("math",)),
    ("procgen", "packages", ("math",)),
)


def build_standalone_packages(out_dir: Path) -> list[Path]:
    """Precompiles each standalone Mojo package in strict isolation into .mojoc archives."""
    mojo = shutil.which("mojo")
    if not mojo:
        raise RuntimeError("'mojo' compiler not found in PATH (run via pixi)")

    out_dir.mkdir(parents=True, exist_ok=True)
    jobs: dict[str, Future[subprocess.CompletedProcess[str]]] = {}

    def precompile(pkg_name: str, src_root: str, deps: tuple[str, ...]) -> subprocess.CompletedProcess[str]:
        for dep in deps:
            jobs[dep].result().check_returncode()
        src_pkg = ROOT / src_root / pkg_name
        if not (src_pkg / "__init__.mojo").is_file():
            raise RuntimeError(f"Missing {src_pkg.relative_to(ROOT)}/__init__.mojo")

        with tempfile.TemporaryDirectory(prefix=f"malphas_pkg_{pkg_name}_") as td:
            stage = Path(td)
            # Only copy the target package + already-built dependency .mojoc files into isolated stage
            shutil.copytree(src_pkg, stage / pkg_name)
            for dep in deps:
                shutil.copy2(out_dir / f"{dep}.mojoc", stage / f"{dep}.mojoc")

            return subprocess.run([
                mojo, "precompile",
                "--Werror",
                "-I", str(stage),
                str(stage / pkg_name),
                "-o", str(out_dir / f"{pkg_name}.mojoc"),
            ], capture_output=True, text=True)

    with ThreadPoolExecutor(getattr(os, "process_cpu_count", os.cpu_count)()) as pool:
        # Dependencies come first in the table, so a package never waits for one that has no thread.
        for package in STANDALONE_PACKAGES:
            jobs[package[0]] = pool.submit(precompile, *package)
        try:
            for job in jobs.values():
                res = job.result()
                print("+", " ".join(res.args))
                print(res.stdout, end="", flush=True)
                print(res.stderr, end="", file=sys.stderr)
                res.check_returncode()
        finally:
            pool.shutdown(cancel_futures=True)
    built = [out_dir / f"{pkg_name}.mojoc" for pkg_name in jobs]
    # Bundle the same packages as source for consumers using a different compiler build.
    src_tar = out_dir.parent / f"malphas-libs-src-{ENGINE_VERSION}.tar.gz"
    sources = [(ROOT / src_root / pkg_name, f"malphas-libs/{pkg_name}") for pkg_name, src_root, _ in STANDALONE_PACKAGES]
    sources += [(ROOT / lic, f"malphas-libs/{lic}") for lic in ("LICENSE-MIT", "LICENSE-APACHE") if (ROOT / lic).is_file()]
    _write_tar_gz(src_tar, sources)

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
    for sdk_lib in ("malphas_ecs", "malphas_physics", "malphas_nav"):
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
    _write_tar_gz(tar_path, [(stage, stage.name)])
    return tar_path, len(checksum_lines)


def build_linux_sdk_bundle() -> Path:
    """Package the SDK libraries and exercise the installed examples before promotion."""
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


def _stage_project_build(share: Path) -> None:
    """Copies what the project commands of `malphas` read, in the layout of a checkout so that the scripts find it."""
    for folder in MOJO_SOURCE_FOLDERS:
        base = ROOT / ("runtime/abi" if folder == "runtime" else folder)  # Projects never import a host entry point.
        for source in base.rglob("*.mojo"):
            target = share / source.relative_to(ROOT)
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, target)
    (share / "scripts").mkdir()
    for script in (
        "new_project.py", "project_update.py", "project_build.py", "build_core.py", "project_module.mojo", "project_editor.py",
        "playtest_runner.py", "malphas_ctl.py", "pack_project.py", "package_common.py", "malphas_baker.py",
    ):
        shutil.copy2(ROOT / "scripts" / script, share / "scripts" / script)
    shim = share / "deps" / "stolas" / "pal" / "stolas_kgen_shim.c"  # `malphas pack --target win64` links it.
    shim.parent.mkdir()
    shutil.copy2(ROOT / "deps" / "stolas" / "pal" / shim.name, shim)
    for name in ("pixi.toml", "pixi.lock"):  # Pixi installs the pinned compiler from these if PATH has none.
        shutil.copy2(ROOT / name, share / name)


def _require_optimized_editor(lib_path: Path, task: str) -> None:
    """Rejects an editor core unless the stamp next to it records -O3 and the size of this file."""
    try:
        stamp = json.loads((lib_path.parent / "build_stamp.json").read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as err:
        raise RuntimeError(f"{lib_path} has no readable build stamp; rebuild it (pixi run {task})") from err
    if stamp.get("opt_mode") != "O3" or stamp.get("output_size") != lib_path.stat().st_size:
        raise RuntimeError(f"{lib_path} does not match an -O3 build stamp; rebuild it without --fast-isel (pixi run {task})")


def build_release_bundle() -> tuple[Path, Path]:
    """Assembles a relocatable FHS release directory, pkg-config SDK, SHA256SUMS, and .tar.gz."""
    sys_name = platform.system().lower()
    arch = platform.machine().lower()
    lib_ext = ".dylib" if sys_name == "darwin" else ".so"
    bundle_name = f"malphas-{ENGINE_VERSION}-{sys_name}-{arch}"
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
    _require_optimized_editor(required_files["editor_lib"], "build-editor")
    win64_dll = ROOT / "build" / "win64-editor" / "malphas_core.dll"
    if win64_dll.is_file():
        _require_optimized_editor(win64_dll, "build-win64")

    for sub in ("bin", "libexec", "lib/pkgconfig", "include/malphas", "packages", "share/malphas/shaders", "share/malphas/assets"):
        (stage / sub).mkdir(parents=True, exist_ok=True)
    _stage_engine_assets(stage / "share" / "malphas")

    shutil.copy2(required_files["pal"], stage / "libexec" / "malphas_pal")
    _make_executable(stage / "libexec" / "malphas_pal")
    shutil.copy2(required_files["editor_lib"], stage / "lib" / f"libmalphas_editor{lib_ext}")
    shutil.copy2(required_files["player_lib"], stage / "lib" / f"libmalphas_player{lib_ext}")
    shutil.copy2(required_files["showcase_pak"], stage / "share" / "malphas" / "assets" / "showcase.mpak")
    ui_atlas_src = ROOT / "deps" / "stolas" / "assets" / "ui_atlas.mui"
    if ui_atlas_src.is_file():
        shutil.copy2(ui_atlas_src, stage / "share" / "malphas" / "assets" / "ui_atlas.mui")

    spv_files = _declared_spv_files(required_files["shaders_dir"])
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
        (win64_dll, "malphas_core_win64_editor.dll"),
        (ROOT / "build" / "win64-player" / "malphas_core.dll", "malphas_core_win64_player.dll"),
        (ROOT / "build" / "verify" / "pal_win32.exe", "pal_win32.exe"),
        (ROOT / "build" / "android-arm64-player" / "malphas_core_android.o", "malphas_core_android_arm64_player.o"),
    )
    cross_included: list[str] = []
    for src_c, dst_name in cross_candidates:
        if src_c.is_file():
            if dst_name == "malphas_core_win64_player.dll":
                _assert_zero_editor_symbols(src_c.with_suffix(".obj"))
            (stage / "share" / "malphas" / "cross").mkdir(parents=True, exist_ok=True)
            shutil.copy2(src_c, stage / "share" / "malphas" / "cross" / dst_name)
            cross_included.append(dst_name)

    # Relocatable POSIX launchers (preserve caller CWD)
    for mode, lib_name in (("editor", f"libmalphas_editor{lib_ext}"), ("player", f"libmalphas_player{lib_ext}")):
        launcher = stage / "bin" / f"malphas-{mode}"
        launcher.write_text(
            LAUNCHER_PROLOGUE +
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

    # Stage the project generator, builder, engine sources and blank template so the CLI works in installed bundles.
    tpl_dst = stage / "share" / "malphas" / "templates" / "blank"
    shutil.copytree(ROOT / "examples" / "project", tpl_dst)
    scripts_stage = stage / "share" / "malphas" / "scripts"
    _stage_project_build(stage / "share" / "malphas")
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
        "Description: Malphas freestanding C11/Mojo ABI headers and shared cores\n"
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
    mojo_ver = " ".join(subprocess.check_output(["mojo", "--version"], text=True).split())
    manifest = {
        "name": "malphas",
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
    _stage_engine_assets(stage / "share" / "malphas")

    shutil.copy2(pal_bin, stage / "libexec" / "malphas_pal")
    _make_executable(stage / "libexec" / "malphas_pal")
    shutil.copy2(player_lib, stage / "lib" / f"libmalphas_player{lib_ext}")

    spv_files = _declared_spv_files(shaders_dir)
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
        LAUNCHER_PROLOGUE +
        'ZST="$ROOT/share/malphas/assets/showcase.mpak.zst"\n'
        f'CACHE_DIR="${{XDG_CACHE_HOME:-${{HOME:?}}/.cache}}/malphas-player-{raw_sha256[:12]}"\n'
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
    _write_tar_gz(tar_path, [(stage, bundle_name)])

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
            tar_path = DIST_DIR / f"malphas-{ENGINE_VERSION}-{sys_name}-{arch}.tar.gz"
        verify_release_tarball(tar_path)
        if player_tar is None:
            player_tar = DIST_DIR / f"malphas-player-{ENGINE_VERSION}-{sys_name}-{arch}.tar.gz"
        if player_tar.is_file():
            verify_player_shipping_tarball(player_tar)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
