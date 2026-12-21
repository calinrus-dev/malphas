#!/usr/bin/env python3
"""Cross-platform launcher for native POSIX host editor and Player libraries."""

from __future__ import annotations

import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
if str(ROOT / "scripts") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts"))

from build_core import host_core_lib  # noqa: E402


def parse_launch_args(argv: list[str]) -> tuple[str, list[str]]:
    if not argv:
        raise ValueError("missing entry; expected 'editor' or 'player'")
    if argv[0] in ("-h", "--help"):
        print("usage: run_host.py <editor|player> [pal_posix args...]")
        raise SystemExit(0)
    if argv[0] == "--entry":
        if len(argv) < 2 or argv[1] not in ("editor", "player"):
            raise ValueError("expected --entry editor|player")
        entry, rest = argv[1], list(argv[2:])
    elif argv[0] in ("editor", "player"):
        entry, rest = argv[0], list(argv[1:])
    else:
        raise ValueError(f"unsupported entry {argv[0]!r}; expected 'editor' or 'player'")
    if rest and rest[0] == "--":
        rest = rest[1:]
    return entry, rest


def build_host_command(
    entry: str,
    extra_args: list[str] | tuple[str, ...] = (),
    *,
    system: str | None = None,
    root: Path | None = None,
) -> list[str]:
    pal = str(root / "build" / "verify" / "pal_posix") if root is not None else "./build/verify/pal_posix"
    core = str(host_core_lib(entry, system=system, root=root))
    return [pal, "--core", core, *extra_args]


def main(argv: list[str] | None = None) -> int:
    raw = list(sys.argv[1:] if argv is None else argv)
    try:
        entry, extra_args = parse_launch_args(raw)
    except ValueError as exc:
        print(f"error: {exc}", file=sys.stderr)
        print("usage: run_host.py <editor|player> [pal_posix args...]", file=sys.stderr)
        return 2
    cmd = build_host_command(entry, extra_args)
    try:
        rc = subprocess.call(cmd, cwd=ROOT)
    except FileNotFoundError:
        print(f"error: host binary not found: {cmd[0]} (run `pixi run build-pal` first)", file=sys.stderr)
        return 1
    return (128 - rc) if rc < 0 else rc


if __name__ == "__main__":
    raise SystemExit(main())
