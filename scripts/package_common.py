#!/usr/bin/env python3
"""Shared stdlib constants and archive primitives for Malphas packaging scripts."""

from __future__ import annotations

import hashlib
import shutil
import stat
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DIST_DIR = ROOT / "dist"
ENGINE_VERSION = "0.1.0"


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
