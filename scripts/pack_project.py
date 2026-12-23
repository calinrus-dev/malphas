#!/usr/bin/env python3
"""Single-command Malphas project packager with explicit debug & release build profiles."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib
from pathlib import Path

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
    _assert_zero_editor_symbols,
    _clear_bundle_dir,
    _capture,
    _make_executable,
    _sha256_file,
    _stage_acoustics,
)
from build_core import host_cpu_flags  # noqa: E402
from project_update import _manifest as parse_project_manifest  # noqa: E402

PROFILES = ("debug", "release")
FORBIDDEN_PATH_TOKENS = ("editor", "workbench")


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


def _scene_pack(fields: dict[str, str]) -> str | None:
    """Project-relative path of the scene pack named by `pak=`."""
    return f"{fields['assets']}/{fields['pak']}.mpak" if "pak" in fields else None


def validate_project(project_dir: Path) -> dict[str, str]:
    """Validates malphas.project schema, declared scenes, assets folder, and systems folder."""
    if not project_dir.is_dir():
        raise FileNotFoundError(f"Project directory does not exist: {project_dir}")
    manifest_path = project_dir / "malphas.project"
    if not manifest_path.is_file():
        raise FileNotFoundError(f"Missing malphas.project in {project_dir}")

    fields = parse_project_manifest(manifest_path)
    if fields.get("schema") != "1":
        raise ValueError(f"Unsupported malphas.project schema={fields.get('schema')!r}; expected '1'")

    systems_dir = project_dir / fields["systems"]
    if not systems_dir.is_dir() or not (systems_dir / "__init__.mojo").is_file():
        raise FileNotFoundError(
            f"Missing systems package '{fields['systems']}/__init__.mojo' in {project_dir}"
        )

    assets_dir = project_dir / fields["assets"]
    if assets_dir.exists() and not assets_dir.is_dir():
        raise NotADirectoryError(f"Assets path '{fields['assets']}' is not a directory in {project_dir}")

    for scene_name in fields["scenes"].split(","):
        scene_file = project_dir / f"{scene_name}.mscene"
        if not scene_file.is_file() or scene_file.stat().st_size == 0:
            raise FileNotFoundError(f"Missing or empty scene '{scene_name}.mscene' in {project_dir}")

    pak = _scene_pack(fields)
    if pak and not (project_dir / pak).is_file():
        raise FileNotFoundError(f"Missing scene pack '{pak}' in {project_dir}")

    return fields


def _compile_project_systems(
    project_dir: Path,
    systems_name: str,
    profile: str,
    out_lib: Path,
) -> None:
    """Compiles trusted project Mojo systems with profile optimization (-O1 debug, -O3 release)."""
    mojo = shutil.which("mojo")
    if not mojo:
        raise RuntimeError("'mojo' compiler not found in PATH (required to build project systems)")

    opt_flag = "-O1" if profile == "debug" else "-O3"
    with tempfile.TemporaryDirectory(prefix="malphas_pack_sys_") as td:
        stage = Path(td)
        (stage / "game_systems").symlink_to(project_dir / systems_name, target_is_directory=True)
        built = stage / "systems.so"
        cmd = [
            mojo,
            "build",
            opt_flag,
            *host_cpu_flags(),
            "-I",
            str(stage),
            "-I",
            str(ROOT / "packages"),
            "-I",
            str(ROOT / "modules"),
            "-I",
            str(ROOT / "runtime"),
            "-I",
            str(ROOT / "deps" / "stolas" / "src"),
            "-I",
            str(ROOT / "deps" / "phoenix" / "src"),
            "--emit",
            "shared-lib",
            str(ROOT / "scripts" / "project_module.mojo"),
            "-o",
            str(built),
        ]
        res = subprocess.run(cmd, cwd=str(ROOT), capture_output=True, text=True, check=False)
        if res.returncode != 0:
            detail = (res.stderr or res.stdout).strip()
            raise RuntimeError(f"Project systems build ({profile}, {opt_flag}) failed:\n{detail}")
        _assert_zero_editor_symbols(built)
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
) -> dict[str, object]:
    """Packs project manifest, scenes, and assets into a verified MPAK0001 archive + compression."""
    entries: list[tuple[str, int, bytes]] = []
    entries.append(("malphas.project", MPAK_KIND_MANIFEST, (project_dir / "malphas.project").read_bytes()))

    for scene_name in fields["scenes"].split(","):
        src = project_dir / f"{scene_name}.mscene"
        entries.append((src.name, MPAK_KIND_MANIFEST, src.read_bytes()))

    assets_src = project_dir / fields["assets"]
    if assets_src.is_dir():
        for fpath in _asset_files(project_dir, assets_src):
            rel = fpath.relative_to(project_dir).as_posix()
            _check_no_editor_path(rel)
            if rel == _scene_pack(fields):
                continue  # ships loose: the launcher hands it to --pak as it is
            entries.append((rel, _mpak_kind_for_path(rel), fpath.read_bytes()))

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
            res = subprocess.run([zstd_bin, "-d", "-q", "-c", str(src_zst)], capture_output=True, check=True)
            return res.stdout
        from compression import zstd as py_zstd

        return py_zstd.decompress(src_zst.read_bytes())
    if codec == "zlib":
        return zlib.decompress(src_zst.read_bytes())
    raise RuntimeError(f"Unsupported mpak codec: {codec}")


def _write_launcher(
    out_dir: Path,
    profile: str,
    lib_ext: str,
    has_systems_lib: bool,
    mpak_meta: dict[str, object] | None,
    scene_pack: str | None,
) -> Path:
    launcher = out_dir / "bin" / "malphas-project-player"
    sys_line = (
        f'  --systems-lib "$ROOT/lib/libmalphas_project_systems{lib_ext}" \\\n'
        if has_systems_lib
        else ""
    )
    if scene_pack or profile == "debug" or mpak_meta is None:
        pak = f'"$ROOT/share/malphas/project/{scene_pack}"' if scene_pack else "@builtin"
        launcher.write_text(
            "#!/usr/bin/env sh\n"
            "set -eu\n"
            'ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"\n'
            'cd "$ROOT/share/malphas"\n'
            'exec "$ROOT/libexec/malphas_pal" \\\n'
            f'  --core "$ROOT/lib/libmalphas_player{lib_ext}" \\\n'
            '  --shaders "$ROOT/share/malphas/shaders" \\\n'
            '  --project "$ROOT/share/malphas/project" \\\n'
            f"{sys_line}"
            f'  --pak {pak} \\\n'
            '  "$@"\n',
            encoding="utf-8",
        )
    else:
        codec = str(mpak_meta["mpak_codec"])
        raw_sha = str(mpak_meta["mpak_raw_sha256"])
        decoder = "from compression import zstd as codec" if codec == "zstd" else "import zlib as codec"
        launcher.write_text(
            "#!/usr/bin/env sh\n"
            "set -eu\n"
            'ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"\n'
            'ZST="$ROOT/share/malphas/assets/project.mpak.zst"\n'
            f'CACHE_DIR="${{XDG_CACHE_HOME:-${{HOME:?}}/.cache}}/malphas-project-{raw_sha[:12]}"\n'
            'PAK="$CACHE_DIR/project.mpak"\n'
            'if [ ! -f "$PAK" ]; then\n'
            '  mkdir -p "$CACHE_DIR"\n'
            '  TMP_PAK="$PAK.$$"\n'
            f'  if [ "{codec}" = "zstd" ] && command -v zstd >/dev/null 2>&1; then\n'
            '    zstd -d -q -f "$ZST" -o "$TMP_PAK"\n'
            "  else\n"
            f'    python3 -c "{decoder}; import pathlib,sys; '
            'pathlib.Path(sys.argv[2]).write_bytes(codec.decompress(pathlib.Path(sys.argv[1]).read_bytes()))" '
            '"$ZST" "$TMP_PAK"\n'
            "  fi\n"
            '  mv -f "$TMP_PAK" "$PAK"\n'
            "fi\n"
            'cd "$ROOT/share/malphas"\n'
            'exec "$ROOT/libexec/malphas_pal" \\\n'
            f'  --core "$ROOT/lib/libmalphas_player{lib_ext}" \\\n'
            '  --shaders "$ROOT/share/malphas/shaders" \\\n'
            '  --project "$ROOT/share/malphas/project" \\\n'
            f"{sys_line}"
            '  --pak "$PAK" \\\n'
            '  "$@"\n',
            encoding="utf-8",
        )
    _make_executable(launcher)
    return launcher


def verify_packed_bundle(out_dir: Path) -> dict[str, object]:
    """Verifies SHA256SUMS, manifest.json, MANIFEST.txt, zero editor leakage, player core, shaders, and mpak."""
    manifest_json = out_dir / "manifest.json"
    manifest_txt = out_dir / "MANIFEST.txt"
    sums_path = out_dir / "SHA256SUMS"
    for req in (manifest_json, manifest_txt, sums_path):
        if not req.is_file() or req.stat().st_size == 0:
            raise RuntimeError(f"Missing or empty bundle metadata file: {req.name}")

    manifest = json.loads(manifest_json.read_text(encoding="utf-8"))
    for key in ("profile", "git_sha", "files", "sha256"):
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
    lib_ext = ".dylib" if platform.system().lower() == "darwin" else ".so"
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

    # For release profile, verify compressed .mpak.zst roundtrip & MPAK0001 integrity.
    if manifest["profile"] == "release":
        mpak_zst = out_dir / "share" / "malphas" / "assets" / "project.mpak.zst"
        if not mpak_zst.is_file() or mpak_zst.stat().st_size == 0:
            raise RuntimeError("Release bundle missing compressed project.mpak.zst")
        raw = _decompress_mpak(mpak_zst, str(manifest["mpak_codec"]))
        if hashlib.sha256(raw).hexdigest() != manifest["mpak_raw_sha256"]:
            raise RuntimeError("Release project.mpak.zst decompressed SHA-256 mismatch")
        _verify_mpak_bytes(raw)

    return manifest


def pack_project(
    project_dir: Path,
    profile: str,
    out_dir: Path,
    *,
    build_dir: Path | None = None,
    skip_systems_build: bool = False,
) -> dict[str, object]:
    """Packages a validated Malphas project using the selected build profile (`debug` or `release`)."""
    if profile not in PROFILES:
        raise ValueError(f"Unsupported profile {profile!r}; expected one of {PROFILES}")

    project_dir = project_dir.resolve()
    out_dir = out_dir.resolve()
    fields = validate_project(project_dir)

    sys_name = platform.system().lower()
    arch = platform.machine().lower()
    lib_ext = ".dylib" if sys_name == "darwin" else ".so"
    art_root = (build_dir.resolve() if build_dir is not None else (ROOT / "build"))

    pal_bin = art_root / "verify" / "pal_posix"
    player_lib = art_root / "host-player" / f"libmalphas_core{lib_ext}"
    shaders_dir = art_root / "shaders"
    for label, path in (("pal", pal_bin), ("player_lib", player_lib), ("shaders", shaders_dir)):
        if not path.exists():
            raise FileNotFoundError(f"Missing required runtime artifact '{label}' at {path}")
    if pal_bin.stat().st_size == 0:
        raise RuntimeError(f"PAL binary is empty: {pal_bin}")
    if player_lib.stat().st_size == 0:
        raise RuntimeError(f"Player core library is empty: {player_lib}")
    _assert_zero_editor_symbols(player_lib)

    spv_files = sorted(shaders_dir.glob("*.spv"))
    if not spv_files:
        raise FileNotFoundError(f"No compiled *.spv shaders found in {shaders_dir}")
    for spv in spv_files:
        if spv.stat().st_size == 0:
            raise RuntimeError(f"Shader file is empty: {spv}")

    _clear_bundle_dir(out_dir, project_dir)
    for sub in (
        "bin",
        "libexec",
        "lib",
        "share/malphas/shaders",
        "share/malphas/project",
        "share/malphas/assets",
    ):
        (out_dir / sub).mkdir(parents=True, exist_ok=True)
    _stage_acoustics(out_dir / "share" / "malphas")

    shutil.copy2(pal_bin, out_dir / "libexec" / "malphas_pal")
    _make_executable(out_dir / "libexec" / "malphas_pal")
    shutil.copy2(player_lib, out_dir / "lib" / f"libmalphas_player{lib_ext}")

    has_systems_lib = False
    if not skip_systems_build:
        _compile_project_systems(
            project_dir,
            fields["systems"],
            profile,
            out_dir / "lib" / f"libmalphas_project_systems{lib_ext}",
        )
        has_systems_lib = True

    for spv in spv_files:
        shutil.copy2(spv, out_dir / "share" / "malphas" / "shaders" / spv.name)

    proj_dst = out_dir / "share" / "malphas" / "project"
    mpak_meta: dict[str, object] | None = None
    if profile == "debug":
        asset_mode = "loose"
        _stage_project_assets_loose(project_dir, fields, proj_dst)
    else:
        asset_mode = "mpak"
        # Stage manifest & scenes for project metadata, plus packed compressed MPAK0001 archive.
        shutil.copy2(project_dir / "malphas.project", proj_dst / "malphas.project")
        for scene_name in fields["scenes"].split(","):
            src = project_dir / f"{scene_name}.mscene"
            shutil.copy2(src, proj_dst / src.name)
        pak = _scene_pack(fields)
        if pak:
            (proj_dst / fields["assets"]).mkdir()
            shutil.copy2(project_dir / pak, proj_dst / pak)
        mpak_meta = _pack_project_mpak(
            project_dir,
            fields,
            out_dir / "share" / "malphas" / "assets" / "project.mpak.zst",
        )

    _write_launcher(out_dir, profile, lib_ext, has_systems_lib, mpak_meta, _scene_pack(fields))

    payload_files: list[dict[str, object]] = []
    agg = hashlib.sha256()
    for fpath in sorted(p for p in out_dir.rglob("*") if p.is_file()):
        rel = fpath.relative_to(out_dir).as_posix()
        _check_no_editor_path(rel)
        digest = _sha256_file(fpath)
        payload_files.append({"path": rel, "size": fpath.stat().st_size, "sha256": digest})
        agg.update(f"{digest}  {rel}\n".encode("utf-8"))

    git_sha = _capture(["git", "-C", str(ROOT), "rev-parse", "--short", "HEAD"])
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


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project_dir", type=Path, help="Project directory containing malphas.project")
    parser.add_argument(
        "--profile",
        choices=PROFILES,
        required=True,
        help="Build profile: 'debug' (loose assets, fast O1) or 'release' (packed .mpak, O3, zero-editor)",
    )
    parser.add_argument("-o", "--out", type=Path, required=True, help="Output bundle directory")
    parser.add_argument(
        "--build-dir",
        type=Path,
        default=None,
        help="Override engine build directory containing verify/pal_posix, host-player/, and shaders/",
    )
    parser.add_argument(
        "--skip-systems-build",
        action="store_true",
        help="Skip compiling project Mojo systems (useful when testing packaging layout offline)",
    )
    args = parser.parse_args(argv)

    try:
        manifest = pack_project(
            args.project_dir,
            args.profile,
            args.out,
            build_dir=args.build_dir,
            skip_systems_build=args.skip_systems_build,
        )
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
