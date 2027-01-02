#!/usr/bin/env python3
"""Shared stdlib constants and archive primitives for Malphas packaging scripts."""

from __future__ import annotations

import gzip
import hashlib
import shutil
import stat
import subprocess
import tarfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DIST_DIR = ROOT / "dist"
ENGINE_VERSION = "0.11.0"
NOTICES = "THIRD_PARTY_NOTICES.md"  # In the root of a checkout, and in share/malphas of a release

# Start of every POSIX launcher. `$0` may be a link, like the ones install.sh creates. A relative link can sit in a
# directory that is a link too, so `cd` needs -P to resolve its `..`.
LAUNCHER_PROLOGUE = """\
#!/usr/bin/env sh
set -eu
SCRIPT="$0"
while [ -L "$SCRIPT" ]; do
  LINK="$(readlink "$SCRIPT")"
  case "$LINK" in
    /*) SCRIPT="$LINK" ;;
    *) SCRIPT="$(dirname -- "$SCRIPT")/$LINK" ;;
  esac
done
ROOT="$(CDPATH= cd -P -- "$(dirname -- "$SCRIPT")/.." && pwd)"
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


def _check_bundle_dir(out_dir: Path, project_dir: Path) -> None:
    """Refuse an output path that is neither free, nor an empty directory, nor an earlier project bundle."""
    if not out_dir.exists():
        return
    if not out_dir.is_dir():
        raise ValueError(f"Refusing to replace {out_dir}: it is not a directory.")
    bundle_entries = {"bin", "libexec", "lib", "share", "manifest.json", "MANIFEST.txt", "SHA256SUMS"}
    earlier_bundle = any((out_dir / "libexec" / pal).is_file() for pal in ("malphas_pal", "pal_win32.exe")) and \
        {p.name for p in out_dir.iterdir()} <= bundle_entries
    holds_files = any(p.is_symlink() or not p.is_dir() for p in out_dir.rglob("*"))
    if project_dir.is_relative_to(out_dir) or (holds_files and not earlier_bundle):
        raise ValueError(f"Refusing to delete {out_dir}: it is not an earlier project bundle. "
                         "Choose an empty or new output directory.")


def _clear_bundle_dir(out_dir: Path, project_dir: Path) -> None:
    """Remove an earlier project bundle. Refuse to delete any other directory."""
    _check_bundle_dir(out_dir, project_dir)
    if out_dir.exists():
        shutil.rmtree(out_dir)


def _replace_bundle_dir(staged: Path, out_dir: Path, project_dir: Path) -> None:
    """Move `staged` to `out_dir`. An earlier bundle stays beside `staged`, and comes back if the move fails."""
    _check_bundle_dir(out_dir, project_dir)  # Again, because the build gave time to put files there.
    earlier = staged.with_name("earlier")
    try:
        if out_dir.exists():
            out_dir.rename(earlier)
        staged.rename(out_dir)
    except BaseException:
        if earlier.exists() and not out_dir.exists():
            try:
                earlier.rename(out_dir)
            except BaseException:
                shutil.copytree(earlier, staged.parent.parent / f"{out_dir.name}.backup", symlinks=True, dirs_exist_ok=True)
                raise
        raise


def _anonymous(member: tarfile.TarInfo) -> tarfile.TarInfo:
    member.uid = member.gid = member.mtime = 0
    member.uname = member.gname = ""
    member.mode = 0o755 if member.isdir() or member.mode & stat.S_IXUSR else 0o644
    return member


def _write_tar_gz(tar_path: Path, entries: list[tuple[Path, str]]) -> None:
    """Archive without builder names or file times, so identical content gives identical bytes."""
    with tar_path.open("wb") as raw, gzip.GzipFile(filename="", mode="wb", fileobj=raw, mtime=0) as packed, \
            tarfile.open(fileobj=packed, mode="w") as tf:
        for path, name in entries:
            tf.add(path, arcname=name, filter=_anonymous)


def _write_zip(zip_path: Path, folder: Path) -> None:
    """Archives a folder under its own name. Like `_write_tar_gz`, identical content gives identical bytes."""
    with zipfile.ZipFile(zip_path, "w") as zf:
        for path in sorted(p for p in folder.rglob("*") if p.is_file()):
            entry = zipfile.ZipInfo(path.relative_to(folder.parent).as_posix(), (1980, 1, 1, 0, 0, 0))
            entry.external_attr = 0o644 << 16
            zf.writestr(entry, path.read_bytes(), compress_type=zipfile.ZIP_DEFLATED)


def _declared_spv_files(shaders_dir: Path) -> list[Path]:
    """Returns only the runtime SPIR-V files declared in build_shaders.TARGETS, excluding test probes."""
    from build_shaders import TARGETS

    declared = sorted({target[3] for target in TARGETS})
    missing = [name for name in declared if not (shaders_dir / name).is_file()]
    if missing:
        raise RuntimeError(f"Missing compiled SPIR-V shaders in {shaders_dir}: {', '.join(missing[:8])}")
    return [shaders_dir / name for name in declared]


def _ui_atlas() -> Path | None:
    """The font atlas of a release or of a checkout. None in a checkout without its submodules."""
    places = (ROOT / "assets" / "ui_atlas.mui", ROOT / "deps" / "stolas" / "assets" / "ui_atlas.mui")
    return next((path for path in places if path.is_file()), None)


def _stage_engine_assets(share_dir: Path) -> None:
    """Copies the acoustic banks, sampling tables and font atlas that the engine reads from `assets/`, and the license
    that has to go with every copy of the font."""
    dst = share_dir / "assets" / "acoustics"
    dst.mkdir(parents=True, exist_ok=True)
    for name in ("phoenix_fem_modal_72.bin", "phoenix_early_reflections.bin"):
        shutil.copy2(ROOT / "assets" / "acoustics" / name, dst / name)
    luts = share_dir / "assets" / "luts"
    luts.mkdir()  # copytree would keep the mode of a read-only release, and the next pack could not delete the folder.
    for table in (ROOT / "assets" / "luts").iterdir():
        shutil.copy2(table, luts / table.name)
    if atlas := _ui_atlas():
        shutil.copy2(atlas, share_dir / "assets" / atlas.name)
        shutil.copy2(ROOT / NOTICES, share_dir / NOTICES)


def _make_executable(path: Path) -> None:
    mode = path.stat().st_mode
    path.chmod(mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _assert_zero_editor_symbols(player_lib: Path) -> None:
    """Verifies with llvm-nm that the player shared library links zero runtime/workbench/ symbols."""
    # A DLL has no symbol table, and a release ships it without its .obj. This finds only editor code that left a source path.
    if player_lib.suffix == ".dll":
        if b"runtime/workbench/" in player_lib.read_bytes():
            raise RuntimeError(f"Editor code leaked into player shipping library: {player_lib.name}")
        return
    nm_bin = shutil.which("llvm-nm") or shutil.which("nm")
    if not nm_bin:
        raise RuntimeError("llvm-nm / nm not found; cannot check the Player library for editor symbols")
    res = subprocess.run([nm_bin, "-C", str(player_lib)], text=True, capture_output=True, check=True)
    for line in res.stdout.splitlines():
        low = line.lower()
        if "editor::" in low or "workbench" in low:
            raise RuntimeError(f"Editor symbol leaked into player shipping library: {line.strip()}")
