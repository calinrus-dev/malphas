#!/usr/bin/env python3
"""Win64 relocatable player ZIP builder and verifier."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

_SCRIPTS_DIR = str(Path(__file__).resolve().parent)
if _SCRIPTS_DIR not in sys.path:
    sys.path.insert(0, _SCRIPTS_DIR)

from package_common import ENGINE_VERSION, ROOT, _capture, _sha256_file, _stage_engine_assets  # noqa: E402


def _required_win64_shaders() -> tuple[str, ...]:
    """Returns the required engine SPIR-V outputs declared in scripts/build_shaders.py."""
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

    # Letters outside the ANSI code page: the player has to open its core, shaders and assets from such a folder.
    with tempfile.TemporaryDirectory(prefix="malphas_żółć_") as td:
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
            "assets/acoustics/phoenix_fem_modal_72.bin",
            "assets/acoustics/phoenix_early_reflections.bin",
            *(f"assets/luts/{table.name}" for table in (ROOT / "assets" / "luts").iterdir()),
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
    _stage_engine_assets(stage)

    (stage / "run-player.bat").write_text(
        "@echo off\r\n"
        "setlocal\r\n"
        "\"%~dp0pal_win32.exe\" --core \"%~dp0malphas_core.dll\" "
        "--shaders \"%~dp0shaders\" --pak \"%~dp0assets\\showcase.mpak\" --resource-dir \"%~dp0.\" %*\r\n"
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
                # A fixed date: identical content must give identical bytes.
                entry = zipfile.ZipInfo(f"{bundle_name}/{p.relative_to(stage).as_posix()}", (1980, 1, 1, 0, 0, 0))
                entry.external_attr = 0o644 << 16
                zf.writestr(entry, p.read_bytes(), compress_type=zipfile.ZIP_DEFLATED)

    verify_win64_player_zip(zip_path, required_shaders=required_shaders, verify_runtime=verify_runtime)

    sz_kib = zip_path.stat().st_size // 1024
    rel_zip = zip_path.relative_to(root) if zip_path.is_relative_to(root) else zip_path
    print(f"PASS WIN64 ZIP | {rel_zip} ({sz_kib} KiB, core=True, shaders={len(required_shaders)}, showcase=True)")
    return zip_path
