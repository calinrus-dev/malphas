#!/usr/bin/env python3
"""Package a Malphas project with the zero-editor standalone Player into a relocatable bundle."""

from __future__ import annotations

import argparse
import json
import os
import platform
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

from package_common import (ENGINE_VERSION, _assert_zero_editor_symbols, _clear_bundle_dir,  # noqa: E402
                            _make_executable, _sha256_file, _stage_acoustics)
from project_editor import build as build_project_systems  # noqa: E402
from pack_project import _scene_pack, validate_project  # noqa: E402


def build_project_player_bundle(project_dir: Path, out_dir: Path) -> Path:
    """Packages project data + compiled systems + zero-editor Player into a standalone directory."""
    project_dir = project_dir.resolve()
    out_dir = out_dir.resolve()
    fields = validate_project(project_dir)
    scene_pack = _scene_pack(fields)
    pak = f"$ROOT/share/malphas/project/{scene_pack}" if scene_pack else "@builtin"
    sys_name = platform.system().lower()
    arch = platform.machine().lower()
    lib_ext = ".dylib" if sys_name == "darwin" else ".so"

    pal_bin = ROOT / "build" / "verify" / "pal_posix"
    player_lib = ROOT / "build" / "host-player" / f"libmalphas_core{lib_ext}"
    shaders_dir = ROOT / "build" / "shaders"
    for label, path in (("pal", pal_bin), ("player_lib", player_lib), ("shaders", shaders_dir)):
        if not path.exists():
            raise RuntimeError(f"Missing required Player artifact '{label}' at {path}")

    _assert_zero_editor_symbols(player_lib)
    spv_files = sorted(shaders_dir.glob("*.spv"))
    if len(spv_files) < 22:
        raise RuntimeError(f"Expected >= 22 SPIR-V shaders, found {len(spv_files)}")

    # Compile project systems into an isolated shared library (zero editor symbols).
    with tempfile.TemporaryDirectory(prefix="malphas_proj_sys_") as td:
        stage = Path(td)
        (stage / "game_systems").symlink_to(project_dir / fields["systems"], target_is_directory=True)
        build_project_systems(stage, 1)
        ready = (stage / "ready").read_text(encoding="ascii").splitlines()
        if not ready or ready[0] != "1 0":
            raise RuntimeError(f"Project systems build failed: {ready}")
        built_sys = stage / "systems-1.so"
        _assert_zero_editor_symbols(built_sys)

        # The earlier bundle is replaced only once the project compiles.
        _clear_bundle_dir(out_dir, project_dir)
        for sub in ("bin", "libexec", "lib", "share/malphas/shaders", "share/malphas/project"):
            (out_dir / sub).mkdir(parents=True, exist_ok=True)
        _stage_acoustics(out_dir / "share" / "malphas")
        shutil.copy2(built_sys, out_dir / "lib" / f"libmalphas_project_systems{lib_ext}")

    shutil.copy2(pal_bin, out_dir / "libexec" / "malphas_pal")
    _make_executable(out_dir / "libexec" / "malphas_pal")
    shutil.copy2(player_lib, out_dir / "lib" / f"libmalphas_player{lib_ext}")

    for spv in spv_files:
        shutil.copy2(spv, out_dir / "share" / "malphas" / "shaders" / spv.name)

    proj_dst = out_dir / "share" / "malphas" / "project"
    shutil.copy2(project_dir / "malphas.project", proj_dst / "malphas.project")
    for mscene in sorted(project_dir.glob("*.mscene")):
        shutil.copy2(mscene, proj_dst / mscene.name)
    assets_src = project_dir / fields["assets"]
    if assets_src.is_dir():
        shutil.copytree(assets_src, proj_dst / fields["assets"], dirs_exist_ok=True)

    launcher = out_dir / "bin" / "malphas-project-player"
    launcher.write_text(
        "#!/usr/bin/env sh\n"
        "set -eu\n"
        'ROOT="$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)"\n'
        'cd "$ROOT/share/malphas"\n'
        f'exec "$ROOT/libexec/malphas_pal" \\\n'
        f'  --core "$ROOT/lib/libmalphas_player{lib_ext}" \\\n'
        '  --shaders "$ROOT/share/malphas/shaders" \\\n'
        '  --project "$ROOT/share/malphas/project" \\\n'
        f'  --systems-lib "$ROOT/lib/libmalphas_project_systems{lib_ext}" \\\n'
        f'  --pak "{pak}" \\\n'
        '  "$@"\n',
        encoding="utf-8",
    )
    _make_executable(launcher)

    manifest = {
        "name": project_dir.name,
        "bundle_type": "project-player",
        "version": ENGINE_VERSION,
        "platform": f"{sys_name}-{arch}",
        "editor_bytes": 0,
        "shader_count": len(spv_files),
    }
    (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    checksum_lines: list[str] = []
    for fpath in sorted(p for p in out_dir.rglob("*") if p.is_file() and p.name != "SHA256SUMS"):
        rel = fpath.relative_to(out_dir).as_posix()
        if "editor" in rel.lower():
            raise RuntimeError(f"Editor artifact leaked into project Player bundle: {rel}")
        checksum_lines.append(f"{_sha256_file(fpath)}  {rel}")
    (out_dir / "SHA256SUMS").write_text("\n".join(checksum_lines) + "\n", encoding="utf-8")
    return out_dir


def verify_project_player_bundle(bundle_dir: Path) -> None:
    """Copies bundle to an isolated temp dir outside the checkout, verifies symbols & boots it."""
    with tempfile.TemporaryDirectory(prefix="malphas_proj_player_verify_") as td:
        tmp = Path(td)
        isolated = tmp / "extracted-player"
        shutil.copytree(bundle_dir, isolated)
        for line in (isolated / "SHA256SUMS").read_text(encoding="utf-8").splitlines():
            expected, rel = line.split("  ", 1)
            if _sha256_file(isolated / rel) != expected:
                raise RuntimeError(f"Project Player SHA256 mismatch for {rel}")
        lib_ext = ".dylib" if platform.system().lower() == "darwin" else ".so"
        _assert_zero_editor_symbols(isolated / "lib" / f"libmalphas_player{lib_ext}")
        _assert_zero_editor_symbols(isolated / "lib" / f"libmalphas_project_systems{lib_ext}")
        env = {"PATH": os.environ["PATH"], "HOME": str(tmp), "MALPHAS_AUDIO_BACKEND": "null"}
        launcher = str(isolated / "bin" / "malphas-project-player")
        res = subprocess.run([launcher, "--check-player"], cwd=tmp, env=env, text=True,
                             stdout=subprocess.PIPE, timeout=60, check=True)
        if "PASS PLAYER | init tick shutdown" not in res.stdout.splitlines():
            raise RuntimeError(f"Project Player did not complete lifecycle:\n{res.stdout}")
        subprocess.run([launcher, "--headless-check"], cwd=tmp, env=env, timeout=60, check=True)
        print(f"PASS PROJECT PLAYER BUNDLE | isolated outside checkout ({isolated.name}), 0 editor symbols")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("project", type=Path, help="Project directory containing malphas.project")
    parser.add_argument("-o", "--out", type=Path, required=True, help="Output bundle directory")
    parser.add_argument("--verify", action="store_true", help="Verify extracted bundle outside checkout")
    args = parser.parse_args()
    bundle = build_project_player_bundle(args.project, args.out)
    if args.verify:
        verify_project_player_bundle(bundle)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
