#!/usr/bin/env python3
"""Single-command Malphas project packager with explicit debug & release build profiles."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path
from urllib.parse import quote

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

from malphas_baker import (  # noqa: E402
    MPAK_HEADER_BYTES,
    MPAK_KIND_MANIFEST,
    MPAK_KIND_MMAT,
    MPAK_KIND_MMESH,
    MPAK_KIND_MTEX,
    MPAK_MAGIC,
    MPAK_TOC_ENTRY_BYTES,
    MPAK_VERSION,
    compress_mpak_zstd,
    fnv1a_64,
    write_mpak,
)
from package_common import (  # noqa: E402
    ENGINE_VERSION,
    LAUNCHER_PROLOGUE,
    _assert_zero_editor_symbols,
    _check_bundle_dir,
    _capture,
    _make_executable,
    _replace_bundle_dir,
    _sha256_file,
    _stage_engine_assets,
    _write_tar_gz,
    _write_zip,
)
from build_core import build_project_systems, release_manifest, release_root  # noqa: E402
from project_update import _scene_pack, validate_project  # noqa: E402

PROFILES = ("debug", "release")
TARGETS = ("host", "win64")
FORBIDDEN_PATH_TOKENS = ("editor", "workbench")
# The Player opens packs, sounds and imported models by path, and nothing unpacks project.mpak.zst for it.
LOOSE_SUFFIXES = (".glb", ".mpak", ".wav")
# `--out` with one of these names an archive, not a directory. `pack` writes the first two.
ARCHIVE_SUFFIXES = (".tar.gz", ".zip")
OTHER_ARCHIVE_SUFFIXES = (".tar", ".tgz", ".gz", ".tbz2", ".tbz", ".bz2", ".txz", ".xz", ".tzst", ".zst", ".lz4", ".lzma", ".7z", ".rar")


def _mpak_kind_for_path(rel_posix: str) -> int:
    suffix = Path(rel_posix).suffix.lower()
    if suffix == ".mmesh":
        return MPAK_KIND_MMESH
    if suffix == ".mmat":
        return MPAK_KIND_MMAT
    if suffix in (".mtex", ".ktx2", ".png"):
        return MPAK_KIND_MTEX
    return MPAK_KIND_MANIFEST


def _check_no_editor_path(rel_posix: str) -> None:
    low = rel_posix.lower()
    for token in FORBIDDEN_PATH_TOKENS:
        if token in low:
            raise RuntimeError(f"Editor artifact leaked into packaged bundle: {rel_posix}")


def _compile_project_systems(
    project_dir: Path,
    systems_name: str,
    profile: str,
    out_lib: Path,
    target: str = "host",
) -> None:
    """Compiles trusted project Mojo systems with profile optimization (-O1 debug, -O3 release)."""
    opt_flag = "-O1" if profile == "debug" else "-O3"
    with tempfile.TemporaryDirectory(prefix="malphas_pack_sys_") as td:
        stage = Path(td)
        (stage / "game_systems").symlink_to(project_dir / systems_name, target_is_directory=True)
        built = stage / f"systems{out_lib.suffix}"
        res = build_project_systems(stage, built, opt_flag, target)
        if res.returncode != 0:
            detail = (res.stderr or res.stdout).strip()
            raise RuntimeError(f"Project systems build ({profile}, {opt_flag}) failed:\n{detail}")
        _assert_zero_editor_symbols(built.with_suffix(".obj") if target == "win64" else built)
        shutil.copy2(built, out_lib)


def _asset_files(project_dir: Path, assets_src: Path) -> list[Path]:
    """Files of the assets folder. A link that leaves the project is refused: it would ship a file nobody sees there."""
    files = sorted(p for p in assets_src.rglob("*") if p.is_file())
    for fpath in files:
        if not fpath.resolve().is_relative_to(project_dir):
            raise RuntimeError(f"{fpath.relative_to(project_dir)} links to {fpath.resolve()}, outside the project")
    return files


def _stage_project_assets_loose(project_dir: Path, fields: dict[str, str], proj_dst: Path) -> list[str]:
    """Stages loose project manifest, scenes, and assets for fast debug iteration."""
    staged: list[str] = []
    shutil.copy2(project_dir / "malphas.project", proj_dst / "malphas.project")
    staged.append("malphas.project")

    for scene_name in fields["scenes"].split(","):
        src = project_dir / f"{scene_name}.mscene"
        shutil.copy2(src, proj_dst / src.name)
        staged.append(src.name)

    assets_name = fields["assets"]
    assets_src = project_dir / assets_name
    assets_dst = proj_dst / assets_name
    assets_dst.mkdir(parents=True, exist_ok=True)
    if assets_src.is_dir():
        for fpath in _asset_files(project_dir, assets_src):
            rel = fpath.relative_to(project_dir).as_posix()
            _check_no_editor_path(rel)
            dst = proj_dst / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(fpath, dst)
            staged.append(rel)
    return staged


def _pack_project_mpak(
    project_dir: Path,
    fields: dict[str, str],
    out_zst: Path,
) -> dict[str, object] | None:
    """Packs project manifest, scenes, and assets into a verified MPAK0001 archive + compression."""
    entries: list[tuple[str, int, bytes]] = []
    entries.append(("malphas.project", MPAK_KIND_MANIFEST, (project_dir / "malphas.project").read_bytes()))

    scenes = fields["scenes"].split(",")
    for scene_name in scenes:
        src = project_dir / f"{scene_name}.mscene"
        entries.append((src.name, MPAK_KIND_MANIFEST, src.read_bytes()))

    assets_src = project_dir / fields["assets"]
    if assets_src.is_dir():
        for fpath in _asset_files(project_dir, assets_src):
            rel = fpath.relative_to(project_dir).as_posix()
            _check_no_editor_path(rel)
            if fpath.suffix.lower() in LOOSE_SUFFIXES:
                continue
            entries.append((rel, _mpak_kind_for_path(rel), fpath.read_bytes()))
    if len(entries) == 1 + len(scenes):
        return None  # no assets, and the manifest and scenes ship loose

    with tempfile.TemporaryDirectory(prefix="malphas_pack_mpak_") as td:
        raw_mpak = Path(td) / "project.mpak"
        write_mpak(entries, raw_mpak)
        raw_sha256 = _sha256_file(raw_mpak)
        raw_sz, cmp_sz, codec = compress_mpak_zstd(raw_mpak, out_zst)

    return {
        "mpak_path": "share/malphas/assets/project.mpak.zst",
        "mpak_codec": codec,
        "mpak_entries": len(entries),
        "mpak_raw_bytes": raw_sz,
        "mpak_compressed_bytes": cmp_sz,
        "mpak_compression_ratio": round(raw_sz / max(cmp_sz, 1), 3),
        "mpak_raw_sha256": raw_sha256,
    }


def _verify_mpak_bytes(raw: bytes) -> None:
    if len(raw) < MPAK_HEADER_BYTES:
        raise RuntimeError(f"Packed .mpak is truncated ({len(raw)} bytes)")
    magic, ver, _flags, count, _pad, toc_off, _data_off, total_sz, toc_csum, _rsv = struct.unpack_from(
        "<QIIIIQQQQQ", raw, 0
    )
    if magic != MPAK_MAGIC or ver != MPAK_VERSION:
        raise RuntimeError(f"Invalid MPAK header (magic=0x{magic:x}, ver={ver})")
    if total_sz != len(raw):
        raise RuntimeError(f"MPAK total_size mismatch ({total_sz} != {len(raw)})")
    toc_len = count * MPAK_TOC_ENTRY_BYTES
    calc_csum = fnv1a_64(raw[toc_off : toc_off + toc_len])
    if calc_csum != toc_csum:
        raise RuntimeError(f"MPAK TOC checksum mismatch (got 0x{calc_csum:x}, expected 0x{toc_csum:x})")


def _decompress_mpak(src_zst: Path, codec: str) -> bytes:
    if codec == "zstd":
        zstd_bin = shutil.which("zstd")
        if zstd_bin:
            with src_zst.open("rb") as fin:
                res = subprocess.run([zstd_bin, "-d", "-q", "-c"], stdin=fin, capture_output=True, check=True)
            return res.stdout
        from compression import zstd as py_zstd

        return py_zstd.decompress(src_zst.read_bytes())
    if codec == "zlib":
        return zlib.decompress(src_zst.read_bytes())
    raise RuntimeError(f"Unsupported mpak codec: {codec}")


def _save_name(project_name: str) -> str:
    """Names the folder for saved games, one per project, with ASCII that neither sh nor cmd.exe expands.

    Also escapes the device names and the last dot or space that Windows does not keep. At most 64 characters, because
    the host takes a save path of 240 bytes.
    """
    name = quote(project_name, safe=" ").replace("_", "_5F").replace("%", "_")
    name = re.sub(r"^(?=(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:[. ]|$)).|[. ]$",
                  lambda char: f"_{ord(char[0]):02X}", name, flags=re.IGNORECASE)
    # No escape starts with "_x", so a shortened name never equals a whole one.
    return name if len(name) <= 64 else f"{name[:46]}_x{hashlib.sha256(name.encode()).hexdigest()[:16]}"


def _write_win64_launcher(out_dir: Path, has_systems_lib: bool, fields: dict[str, str], project_name: str) -> None:
    """Writes the Player launcher for Windows. It keeps the folder of the caller, like run-player.bat."""
    scene_pack = _scene_pack(fields)
    share = r"%~dp0..\share\malphas"
    windows_pack = scene_pack.replace("/", "\\") if scene_pack else None
    words = [
        r'"%~dp0..\libexec\pal_win32.exe"',
        r'--core "%~dp0..\lib\libmalphas_player.dll"',
        rf'--shaders "{share}\shaders"',
        rf'--project "{share}\project"',
        *([r'--systems-lib "%~dp0..\lib\libmalphas_project_systems.dll"'] if has_systems_lib else []),
        rf'--pak "{share}\project\{windows_pack}"' if windows_pack else "--pak @builtin",
        f'--resource-dir "{share}"',
        f"--width {fields['width']} --height {fields['height']} %*",
    ]
    saves = rf"%LOCALAPPDATA%\malphas\{_save_name(project_name)}\saves"
    lines = (
        "@echo off",
        "setlocal",
        f'if not defined MALPHAS_SAVE_DIR mkdir "{saves}" 2>nul',
        f'if not defined MALPHAS_SAVE_DIR set "MALPHAS_SAVE_DIR={saves}"',
        " ".join(words),
        "exit /b %ERRORLEVEL%",
        "",
    )
    (out_dir / "bin" / "malphas-project-player.bat").write_bytes("\r\n".join(lines).encode("ascii"))


def _write_launcher(
    out_dir: Path, lib_ext: str, has_systems_lib: bool, fields: dict[str, str], project_name: str
) -> None:
    """Writes the Player launcher. The host keeps the last value of a repeated option, so the caller's own ones win."""
    launcher = out_dir / "bin" / "malphas-project-player"
    sys_line = (
        f'  --systems-lib "$ROOT/lib/libmalphas_project_systems{lib_ext}" \\\n'
        if has_systems_lib
        else ""
    )
    scene_pack = _scene_pack(fields)
    pak = f'"$ROOT/share/malphas/project/{scene_pack}"' if scene_pack else "@builtin"
    # The XDG specification ignores a relative XDG_DATA_HOME.
    data_home = "    DATA_HOME=\"$HOME/Library/Application Support\"\n" if lib_ext == ".dylib" else (
        '    case "${XDG_DATA_HOME:-}" in\n'
        '      /*) DATA_HOME="$XDG_DATA_HOME" ;;\n'
        '      *) DATA_HOME="$HOME/.local/share" ;;\n'
        '    esac\n'
    )
    launcher.write_text(
        LAUNCHER_PROLOGUE +
        'case "${MALPHAS_SAVE_DIR:-}" in\n'
        '  /*) ;;\n'
        '  ?*) export MALPHAS_SAVE_DIR="$PWD/$MALPHAS_SAVE_DIR" ;;\n'
        '  *) if [ -n "${HOME:-}" ]; then\n'
        f'{data_home}'
        f'    export MALPHAS_SAVE_DIR="$DATA_HOME/malphas/{_save_name(project_name)}/saves"\n'
        '    mkdir -p "$MALPHAS_SAVE_DIR" || true\n'
        '  fi ;;\n'
        'esac\n'
        'cd "$ROOT/share/malphas"\n'
        'exec "$ROOT/libexec/malphas_pal" \\\n'
        f'  --core "$ROOT/lib/libmalphas_player{lib_ext}" \\\n'
        '  --shaders "$ROOT/share/malphas/shaders" \\\n'
        '  --project "$ROOT/share/malphas/project" \\\n'
        f"{sys_line}"
        f"  --pak {pak} \\\n"
        f"  --width {fields['width']} --height {fields['height']} \\\n"
        '  "$@"\n',
        encoding="utf-8",
    )
    _make_executable(launcher)


def verify_packed_bundle(out_dir: Path) -> dict[str, object]:
    """Verifies SHA256SUMS, manifest.json, MANIFEST.txt, zero editor leakage, player core, shaders, and mpak."""
    manifest_json = out_dir / "manifest.json"
    manifest_txt = out_dir / "MANIFEST.txt"
    sums_path = out_dir / "SHA256SUMS"
    for req in (manifest_json, manifest_txt, sums_path):
        if not req.is_file() or req.stat().st_size == 0:
            raise RuntimeError(f"Missing or empty bundle metadata file: {req.name}")

    manifest = json.loads(manifest_json.read_text(encoding="utf-8"))
    for key in ("profile", "platform", "git_sha", "files", "sha256"):
        if key not in manifest:
            raise RuntimeError(f"manifest.json missing required key: {key}")

    # Verify every single file under out_dir has zero editor leakage and is covered by SHA256SUMS.
    actual_files = sorted(
        p.relative_to(out_dir).as_posix()
        for p in out_dir.rglob("*")
        if p.is_file() and p.name != "SHA256SUMS"
    )
    for rel in actual_files:
        _check_no_editor_path(rel)

    checksum_map: dict[str, str] = {}
    for line in sums_path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        expected, rel = line.split("  ", 1)
        _check_no_editor_path(rel)
        target = out_dir / rel
        if not target.is_file():
            raise RuntimeError(f"SHA256SUMS references missing file: {rel}")
        actual = _sha256_file(target)
        if actual != expected:
            raise RuntimeError(f"SHA256 mismatch for {rel}: expected {expected}, got {actual}")
        checksum_map[rel] = actual

    if sorted(checksum_map.keys()) != actual_files:
        raise RuntimeError("SHA256SUMS does not match exact staged file inventory")

    # Verify non-empty Player core + zero editor symbols.
    system = str(manifest["platform"]).partition("-")[0]
    lib_ext = {"win64": ".dll", "darwin": ".dylib"}.get(system, ".so")
    player_lib = out_dir / "lib" / f"libmalphas_player{lib_ext}"
    if not player_lib.is_file() or player_lib.stat().st_size == 0:
        raise RuntimeError(f"Missing or empty Player core: {player_lib}")
    _assert_zero_editor_symbols(player_lib)

    sys_lib = out_dir / "lib" / f"libmalphas_project_systems{lib_ext}"
    if sys_lib.is_file():
        if sys_lib.stat().st_size == 0:
            raise RuntimeError(f"Empty project systems library: {sys_lib}")
        _assert_zero_editor_symbols(sys_lib)

    # Verify non-empty SPIR-V shaders.
    spv_files = sorted((out_dir / "share" / "malphas" / "shaders").glob("*.spv"))
    if not spv_files:
        raise RuntimeError("No SPIR-V shaders staged in bundle")
    for spv in spv_files:
        if spv.stat().st_size == 0:
            raise RuntimeError(f"Empty SPIR-V shader in bundle: {spv.name}")

    # Verify compressed .mpak.zst roundtrip & MPAK0001 integrity.
    if manifest["asset_mode"] == "mpak":
        mpak_zst = out_dir / "share" / "malphas" / "assets" / "project.mpak.zst"
        if not mpak_zst.is_file() or mpak_zst.stat().st_size == 0:
            raise RuntimeError("Release bundle missing compressed project.mpak.zst")
        raw = _decompress_mpak(mpak_zst, str(manifest["mpak_codec"]))
        if hashlib.sha256(raw).hexdigest() != manifest["mpak_raw_sha256"]:
            raise RuntimeError("Release project.mpak.zst decompressed SHA-256 mismatch")
        _verify_mpak_bytes(raw)

    return manifest


def _how_to_get(label: str, win64: bool, in_release: bool) -> str:
    """Where a missing input of `pack_project` comes from. Only MSVC on Windows builds the Windows host."""
    if win64 and label == "pal":
        archive = f"malphas-player-{ENGINE_VERSION}-win64-x86_64.zip"
        if in_release:
            return (f"This archive has no Windows host. Copy pal_win32.exe to that path from {archive} of the same release "
                    "(https://github.com/calinrus-dev/malphas/releases). If the release has no such file, build pal_win32.exe on "
                    f"Windows from the v{ENGINE_VERSION} tag with `python3 scripts/verify_abi.py --compile-pal`. You can also pass "
                    "--build-dir with a folder that holds verify/pal_win32.exe, win64-player/malphas_core.dll and shaders/.")
        return ("Build it on Windows with `python3 scripts/verify_abi.py --compile-pal`, or copy pal_win32.exe from "
                f"{archive} if it has the same revision as the core.")
    if in_release:
        return "The release is incomplete: extract its archive again."
    task = {"pal": "build-pal", "player_lib": "build-win64-player" if win64 else "build-player", "shaders": "build-shaders"}[label]
    return f"Build it with `pixi run {task}` in a source checkout."


def pack_project(
    project_dir: Path,
    profile: str,
    out_dir: Path,
    *,
    build_dir: Path | None = None,
    skip_systems_build: bool = False,
    target: str = "host",
) -> dict[str, object]:
    """Packages a project with the `debug` or `release` profile. An earlier bundle stays until the new one is verified."""
    if profile not in PROFILES:
        raise ValueError(f"Unsupported profile {profile!r}; expected one of {PROFILES}")

    project_dir = project_dir.resolve()
    out_dir = out_dir.resolve()
    fields = validate_project(project_dir)
    assets_dir = (project_dir / fields["assets"]).resolve()
    if out_dir.is_relative_to(assets_dir):
        raise ValueError(f"Refusing to pack into {out_dir}: output directory must not be inside assets ({assets_dir}).")
    _check_bundle_dir(out_dir, project_dir)
    missing_parents: list[Path] = []
    cur = out_dir.parent
    while not cur.exists():
        missing_parents.append(cur)
        if cur == cur.parent:
            break
        cur = cur.parent
    out_dir.parent.mkdir(parents=True, exist_ok=True)
    try:
        with tempfile.TemporaryDirectory(prefix=".malphas-pack-", dir=out_dir.parent) as td:
            staged = Path(td) / "bundle"
            manifest = _write_bundle(project_dir, fields, profile, staged, build_dir, skip_systems_build, target)
            _replace_bundle_dir(staged, out_dir, project_dir)
    except BaseException:
        for created in missing_parents:
            try:
                created.rmdir()
            except OSError:
                break
        raise
    return manifest


def _write_bundle(
    project_dir: Path,
    fields: dict[str, str],
    profile: str,
    out_dir: Path,
    build_dir: Path | None,
    skip_systems_build: bool,
    target: str,
) -> dict[str, object]:
    """Builds the systems, writes the bundle to the new directory `out_dir` and verifies it."""
    win64 = target == "win64"
    sys_name = "win64" if win64 else platform.system().lower()
    arch = "x86_64" if win64 else platform.machine().lower()
    lib_ext = ".dll" if win64 else ".dylib" if sys_name == "darwin" else ".so"
    pal_name = "pal_win32.exe" if win64 else "malphas_pal"
    release = release_root() if build_dir is None else None
    if release:
        pal_bin = ROOT / "cross" / pal_name if win64 else release / "libexec" / pal_name
        player_lib = ROOT / "cross" / "malphas_core_win64_player.dll" if win64 else \
            release / "lib" / f"libmalphas_player{lib_ext}"
        shaders_dir = ROOT / "shaders"
    else:
        art_root = build_dir.resolve() if build_dir is not None else ROOT / "build"
        pal_bin = art_root / "verify" / (pal_name if win64 else "pal_posix")
        player_lib = art_root / ("win64-player/malphas_core.dll" if win64 else f"host-player/libmalphas_core{lib_ext}")
        shaders_dir = art_root / "shaders"
    for label, path in (("pal", pal_bin), ("player_lib", player_lib), ("shaders", shaders_dir)):
        if not path.exists():
            raise FileNotFoundError(f"Missing required runtime artifact '{label}' at {path}. "
                                    f"{_how_to_get(label, win64, release is not None)}")
    if pal_bin.stat().st_size == 0:
        raise RuntimeError(f"PAL binary is empty: {pal_bin}")
    if player_lib.stat().st_size == 0:
        raise RuntimeError(f"Player core library is empty: {player_lib}")
    _assert_zero_editor_symbols(player_lib)
    player_obj = player_lib.with_suffix(".obj")  # Beside a Win64 core in a checkout, but not in a release.
    if player_obj.is_file():
        _assert_zero_editor_symbols(player_obj)

    spv_files = sorted(shaders_dir.glob("*.spv"))
    if not spv_files:
        raise FileNotFoundError(f"No compiled *.spv shaders found in {shaders_dir}")
    for spv in spv_files:
        if spv.stat().st_size == 0:
            raise RuntimeError(f"Shader file is empty: {spv}")

    built = release_manifest()
    git_sha = built["git_sha"] if built else _capture(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"])
    has_systems_lib = not skip_systems_build
    (out_dir / "lib").mkdir(parents=True)
    if has_systems_lib:
        systems_lib = out_dir / "lib" / f"libmalphas_project_systems{lib_ext}"
        _compile_project_systems(project_dir, fields["systems"], profile, systems_lib, target)
    for sub in (
        "bin",
        "libexec",
        "share/malphas/shaders",
        "share/malphas/project",
        "share/malphas/assets",
    ):
        (out_dir / sub).mkdir(parents=True, exist_ok=True)
    _stage_engine_assets(out_dir / "share" / "malphas")

    shutil.copy2(pal_bin, out_dir / "libexec" / pal_name)
    _make_executable(out_dir / "libexec" / pal_name)
    shutil.copy2(player_lib, out_dir / "lib" / f"libmalphas_player{lib_ext}")

    for spv in spv_files:
        shutil.copy2(spv, out_dir / "share" / "malphas" / "shaders" / spv.name)

    proj_dst = out_dir / "share" / "malphas" / "project"
    mpak_meta: dict[str, object] | None = None
    if profile == "debug":
        asset_mode = "loose"
        _stage_project_assets_loose(project_dir, fields, proj_dst)
    else:
        # Stage manifest & scenes for project metadata, plus packed compressed MPAK0001 archive.
        shutil.copy2(project_dir / "malphas.project", proj_dst / "malphas.project")
        for scene_name in fields["scenes"].split(","):
            src = project_dir / f"{scene_name}.mscene"
            shutil.copy2(src, proj_dst / src.name)
        for fpath in _asset_files(project_dir, project_dir / fields["assets"]):
            if fpath.suffix.lower() in LOOSE_SUFFIXES:
                dst = proj_dst / fpath.relative_to(project_dir)
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(fpath, dst)
        mpak_meta = _pack_project_mpak(
            project_dir,
            fields,
            out_dir / "share" / "malphas" / "assets" / "project.mpak.zst",
        )
        asset_mode = "mpak" if mpak_meta else "loose"

    if win64:
        _write_win64_launcher(out_dir, has_systems_lib, fields, project_dir.name)
    else:
        _write_launcher(out_dir, lib_ext, has_systems_lib, fields, project_dir.name)

    payload_files: list[dict[str, object]] = []
    agg = hashlib.sha256()
    for fpath in sorted(p for p in out_dir.rglob("*") if p.is_file()):
        rel = fpath.relative_to(out_dir).as_posix()
        _check_no_editor_path(rel)
        digest = _sha256_file(fpath)
        payload_files.append({"path": rel, "size": fpath.stat().st_size, "sha256": digest})
        agg.update(f"{digest}  {rel}\n".encode("utf-8"))

    manifest: dict[str, object] = {
        "name": project_dir.name,
        "bundle_type": "project-package",
        "profile": profile,
        "asset_mode": asset_mode,
        "opt_level": "O1" if profile == "debug" else "O3",
        "engine_version": ENGINE_VERSION,
        "git_sha": git_sha,
        "platform": f"{sys_name}-{arch}",
        "editor_bytes": 0,
        "shader_count": len(spv_files),
        "scenes": fields["scenes"].split(","),
        "systems_compiled": has_systems_lib,
        "sha256": agg.hexdigest(),
        "files": payload_files,
    }
    if mpak_meta is not None:
        manifest.update(mpak_meta)

    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    txt_lines = [
        f"Malphas Project Package ({profile})",
        f"project={project_dir.name}",
        f"profile={profile}",
        f"asset_mode={asset_mode}",
        f"opt_level={manifest['opt_level']}",
        f"engine_version={ENGINE_VERSION}",
        f"git_sha={git_sha}",
        f"platform={sys_name}-{arch}",
        f"shader_count={len(spv_files)}",
        "editor_bytes=0",
        f"payload_sha256={manifest['sha256']}",
    ]
    if mpak_meta is not None:
        txt_lines.append(
            f"mpak={mpak_meta['mpak_path']} codec={mpak_meta['mpak_codec']} "
            f"entries={mpak_meta['mpak_entries']} raw_bytes={mpak_meta['mpak_raw_bytes']} "
            f"compressed_bytes={mpak_meta['mpak_compressed_bytes']}"
        )
    txt_lines.append("files:")
    for entry in payload_files:
        txt_lines.append(f"  {entry['sha256']}  {entry['size']:>10d}  {entry['path']}")
    (out_dir / "MANIFEST.txt").write_text("\n".join(txt_lines) + "\n", encoding="utf-8")

    checksum_lines: list[str] = []
    for fpath in sorted(p for p in out_dir.rglob("*") if p.is_file() and p.name != "SHA256SUMS"):
        rel = fpath.relative_to(out_dir).as_posix()
        _check_no_editor_path(rel)
        checksum_lines.append(f"{_sha256_file(fpath)}  {rel}")
    (out_dir / "SHA256SUMS").write_text("\n".join(checksum_lines) + "\n", encoding="utf-8")

    return verify_packed_bundle(out_dir)


def pack_archive(project_dir: Path, profile: str, archive: Path, suffix: str, **options) -> dict[str, object]:
    """Packs and verifies a bundle beside `archive`, then replaces that file with the bundle under one top folder."""
    if archive.is_dir():  # v0.6.0 and earlier wrote a bundle directory with this name.
        raise ValueError(f"{archive} is a directory. Move it away or choose another name for the archive.")
    archive.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".malphas-pack-", dir=archive.parent) as td:
        bundle = Path(td) / archive.name[: -len(suffix)]
        manifest = pack_project(project_dir, profile, bundle, **options)
        staged = Path(td) / archive.name
        if suffix == ".zip":
            _write_zip(staged, bundle)
        else:
            _write_tar_gz(staged, [(bundle, bundle.name)])
        os.replace(staged, archive)
    return manifest


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project_dir", type=Path, help="Project directory containing malphas.project")
    parser.add_argument(
        "--profile",
        choices=PROFILES,
        required=True,
        help="Build profile: 'debug' (loose assets, fast O1) or 'release' (packed .mpak, O3, zero-editor)",
    )
    parser.add_argument("-o", "--out", type=Path, required=True,
                        help="Output bundle directory, or an archive: .tar.gz, or .zip with --target win64")
    parser.add_argument(
        "--build-dir",
        type=Path,
        default=None,
        help="Override engine build directory containing verify/, host-player/ or win64-player/, and shaders/",
    )
    parser.add_argument(
        "--target",
        choices=TARGETS,
        default="win64" if platform.system() == "Windows" else "host",
        help="Platform of the bundle. 'win64' cross-compiles the systems and needs a prebuilt pal_win32.exe",
    )
    parser.add_argument(
        "--skip-systems-build",
        action="store_true",
        help="Skip compiling project Mojo systems (useful when testing packaging layout offline)",
    )
    args = parser.parse_args(argv)
    name = args.out.name.lower()
    suffix = next((end for end in ARCHIVE_SUFFIXES if name.endswith(end)), None)
    stem = name[: -len(suffix)] if suffix else ""
    if (suffix and stem in ("", ".", "..")) or (suffix is None and name.endswith(OTHER_ARCHIVE_SUFFIXES)):
        parser.error(f"cannot write {args.out.name}: name the archive <name>.tar.gz, or <name>.zip with --target win64")
    if suffix == ".zip" and args.target != "win64":
        parser.error("a .zip archive needs --target win64. Use .tar.gz for this platform")

    options = {"build_dir": args.build_dir, "skip_systems_build": args.skip_systems_build, "target": args.target}
    try:
        if suffix:
            manifest = pack_archive(args.project_dir, args.profile, args.out, suffix, **options)
        else:
            manifest = pack_project(args.project_dir, args.profile, args.out, **options)
    except Exception as exc:
        print(f"FAIL PACK PROJECT | {exc}", file=sys.stderr)
        return 1

    print(
        f"PASS PACK PROJECT | profile={manifest['profile']} asset_mode={manifest['asset_mode']} "
        f"files={len(manifest['files'])} shaders={manifest['shader_count']} "
        f"editor_bytes=0 sha256={str(manifest['sha256'])[:12]} out={args.out}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
