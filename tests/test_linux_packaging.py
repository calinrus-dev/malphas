#!/usr/bin/env python3
"""End-to-end Linux PAL & packaging verification for issues #223, #224, and #230."""

from __future__ import annotations

import json
import os
import re
import shutil
import socket
import stat
import subprocess
import sys
import tarfile
import tempfile
import time
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
DIST_DIR = ROOT / "dist"
sys.path.insert(0, str(ROOT / "scripts"))
from build_core import check_linux_linkage  # noqa: E402
from live_requirements import is_strict  # noqa: E402


def _isolated_env(home: Path, extra: dict[str, str] | None = None) -> dict[str, str]:
    env = {
        "PATH": "/usr/bin:/bin",
        "HOME": str(home),
        "XDG_CACHE_HOME": str(home / "cache"),
        "XDG_RUNTIME_DIR": str(home / "run"),
    }
    # A software driver outside the default folders, and the switch that keeps ray tracing off on it.
    env |= {name: os.environ[name] for name in ("VK_ICD_FILENAMES", "MALPHAS_DISABLE_RT") if name in os.environ}
    (home / "cache").mkdir(parents=True, exist_ok=True)
    (home / "run").mkdir(parents=True, exist_ok=True)
    if extra:
        env.update(extra)
    return env


def _verify_ppm(path: Path, exp_w: int, exp_h: int) -> None:
    if not path.is_file():
        raise AssertionError(f"Expected screenshot at {path}, but file does not exist")
    data = path.read_bytes()
    m = re.match(rb"^P6\s+(\d+)\s+(\d+)\s+(\d+)\s", data)
    if not m:
        raise AssertionError(f"Invalid PPM P6 header in {path}")
    w, h, maxv = int(m.group(1)), int(m.group(2)), int(m.group(3))
    if (w, h, maxv) != (exp_w, exp_h, 255):
        raise AssertionError(f"Unexpected PPM dimensions {w}x{h} maxv={maxv} (expected {exp_w}x{exp_h} 255)")
    payload = data[m.end():]
    expected_bytes = exp_w * exp_h * 3
    if len(payload) != expected_bytes:
        raise AssertionError(f"Truncated PPM payload: {len(payload)} != {expected_bytes}")


def _ipc_call(sock_path: Path, payload: dict[str, Any], timeout_s: float = 10.0) -> dict[str, Any]:
    raw = (json.dumps(payload, separators=(",", ":")) + "\n").encode("utf-8")
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as s:
        s.settimeout(timeout_s)
        s.connect(str(sock_path))
        s.sendall(raw)
        chunks: list[bytes] = []
        while True:
            data = s.recv(4096)
            if not data:
                break
            chunks.append(data)
            if b"\n" in data:
                break
    return json.loads(b"".join(chunks).decode("utf-8").strip())


def _wait_ipc(sock_path: Path, proc: subprocess.Popen[str], timeout_s: float = 60.0) -> None:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            out, err = proc.communicate(timeout=2)
            raise AssertionError(f"Editor exited early (rc={proc.returncode})\nstdout={out}\nstderr={err}")
        if sock_path.exists():
            try:
                reply = _ipc_call(sock_path, {"tool": "inspect_scene"}, timeout_s=2.0)
                if reply.get("ok"):
                    return
            except OSError:
                pass
        time.sleep(0.05)
    proc.terminate()
    out, err = proc.communicate(timeout=5)
    raise AssertionError(f"Timed out waiting for IPC socket {sock_path}\nstdout={out}\nstderr={err}")


def _extract_tarball(tar_path: Path, dst: Path) -> Path:
    dst.mkdir(parents=True, exist_ok=True)
    with tarfile.open(tar_path, "r:gz") as tf:
        tf.extractall(dst, filter="data")
    roots = [p for p in dst.iterdir() if p.is_dir()]
    if len(roots) != 1:
        raise AssertionError(f"Expected 1 root dir in {tar_path.name}, found {roots}")
    return roots[0]


def _chmod_tree_ro(root: Path) -> None:
    for dirpath, _dirnames, filenames in os.walk(root, topdown=False):
        dp = Path(dirpath)
        for fn in filenames:
            fp = dp / fn
            mode = fp.stat().st_mode
            fp.chmod(mode & ~(stat.S_IWUSR | stat.S_IWGRP | stat.S_IWOTH))
        mode = dp.stat().st_mode
        dp.chmod(mode & ~(stat.S_IWUSR | stat.S_IWGRP | stat.S_IWOTH))


def _chmod_tree_rw(root: Path) -> None:
    for dirpath, _dirnames, filenames in os.walk(root, topdown=True):
        dp = Path(dirpath)
        dp.chmod(dp.stat().st_mode | stat.S_IWUSR | stat.S_IXUSR)
        for fn in filenames:
            fp = dp / fn
            fp.chmod(fp.stat().st_mode | stat.S_IWUSR)


def _has_vulkan_gpu(pal_bin: Path, env: dict[str, str], cwd: Path) -> bool:
    res = subprocess.run([str(pal_bin), "--headless-check"], cwd=cwd, env=env, text=True, capture_output=True, timeout=30)
    found = res.returncode == 0 and "VK_RC=0" in res.stdout
    assert found or not is_strict(), f"No Vulkan device for the checks that render. Install Lavapipe.\n{res.stdout}{res.stderr}"
    return found


def _link_commands(broot: Path, links: Path) -> Path:
    """Links every command of a bundle from another directory, as install.sh does."""
    links.mkdir()
    for command in (broot / "bin").iterdir():
        (links / command.name).symlink_to(command)
    return links


# Each of these returns whether its checks that need a GPU ran.
def test_223_headless_render_and_failures(player_tar: Path) -> bool:
    with tempfile.TemporaryDirectory(prefix="malphas_223_") as td:
        tmp = Path(td)
        broot = _extract_tarball(player_tar, tmp / "install")
        env = _isolated_env(tmp / "home")
        launcher = _link_commands(broot, tmp / "user bin") / "malphas-player"
        pal_bin = broot / "libexec" / "malphas_pal"

        # --headless-check and --check-player without display must pass
        subprocess.run([str(launcher), "--headless-check"], cwd=tmp, env=env, check=True, timeout=30)
        chk = subprocess.run([str(launcher), "--check-player"], cwd=tmp, env=env, text=True, capture_output=True, check=True, timeout=30)
        assert "PASS PLAYER | init tick shutdown" in chk.stdout

        # Missing shader directory must exit nonzero and produce no capture
        bad_ppm = tmp / "missing_shaders.ppm"
        bad = subprocess.run(
            [
                str(launcher), "--headless-render", "--width", "960", "--height", "540",
                "--max-frames", "4", "--shaders", str(tmp / "no_such_shaders"),
                "--screenshot", str(bad_ppm),
            ],
            cwd=tmp, env=env, text=True, capture_output=True, timeout=60,
        )
        assert bad.returncode != 0, f"Expected nonzero exit for missing shaders, got 0\n{bad.stdout}"
        assert not bad_ppm.exists(), "Capture file must not exist when shaders are missing"
        assert "error:" in bad.stderr.lower()

        if not _has_vulkan_gpu(pal_bin, env, tmp):
            print("SKIP GPU-ONLY #223 checks (no Vulkan GPU detected)")
            return False

        # 1. Request 4 frames at 960x540 with shipped Player
        ok_ppm = tmp / "player_960x540.ppm"
        ok = subprocess.run(
            [
                str(launcher), "--headless-render", "--width", "960", "--height", "540",
                "--max-frames", "4", "--screenshot", str(ok_ppm),
            ],
            cwd=tmp, env=env, text=True, capture_output=True, timeout=60,
        )
        assert ok.returncode == 0, f"Expected exit 0\nstdout={ok.stdout}\nstderr={ok.stderr}"
        assert "rendered_frames=4" in ok.stdout, f"Expected 4 draws in stdout:\n{ok.stdout}"
        assert "lookup table" not in ok.stderr, f"Player did not find assets/luts/:\n{ok.stderr}"
        _verify_ppm(ok_ppm, 960, 540)

        # 2a. Inject draw failure on frame 2 -> nonzero exit, diagnostic, clean shutdown, no capture
        fail_draw_ppm = tmp / "fail_draw.ppm"
        fd_res = subprocess.run(
            [
                str(launcher), "--headless-render", "--width", "960", "--height", "540",
                "--max-frames", "4", "--screenshot", str(fail_draw_ppm),
            ],
            cwd=tmp,
            env=_isolated_env(tmp / "home", {"MALPHAS_TEST_FAIL_DRAW_FRAME": "2"}),
            text=True, capture_output=True, timeout=60,
        )
        assert fd_res.returncode != 0, f"Expected nonzero exit on injected draw failure:\n{fd_res.stdout}"
        assert "draw_frame failed" in fd_res.stderr, f"Missing draw diagnostic:\n{fd_res.stderr}"
        assert "WORKBENCH EXIT" in fd_res.stdout, "Expected clean shutdown summary after draw failure"
        assert not fail_draw_ppm.exists(), "Capture file must not exist after injected draw failure"

        # 2b. Inject failed screenshot write -> nonzero exit, diagnostic, clean shutdown
        unwritable_ppm = tmp / "no_such_dir" / "fail_write.ppm"
        fw_res = subprocess.run(
            [
                str(launcher), "--headless-render", "--width", "960", "--height", "540",
                "--max-frames", "4", "--screenshot", str(unwritable_ppm),
            ],
            cwd=tmp, env=env, text=True, capture_output=True, timeout=60,
        )
        assert fw_res.returncode != 0, f"Expected nonzero exit on failed screenshot write:\n{fw_res.stdout}"
        assert "screenshot" in fw_res.stderr.lower(), f"Missing screenshot diagnostic:\n{fw_res.stderr}"
        assert "WORKBENCH EXIT" in fw_res.stdout, "Expected clean shutdown summary after screenshot failure"
        assert not unwritable_ppm.exists()

        # Re-run --headless-check and --check-player without display after failures
        subprocess.run([str(launcher), "--headless-check"], cwd=tmp, env=env, check=True, timeout=30)
        subprocess.run([str(launcher), "--check-player"], cwd=tmp, env=env, check=True, timeout=30)
        print("PASS #223 | Player 960x540x4 capture, missing-shaders, injected draw/write failures, and no-display checks OK")
        return True


def _run_document_roundtrip(editor_bin: Path, work_dir: Path, env: dict[str, str], doc_name: str) -> None:
    work_dir.mkdir(parents=True, exist_ok=True)
    sock1 = Path(env["XDG_RUNTIME_DIR"]) / f"rt1_{os.getpid()}.sock"
    sock2 = Path(env["XDG_RUNTIME_DIR"]) / f"rt2_{os.getpid()}.sock"
    for sp in (sock1, sock2):
        if sp.exists():
            sp.unlink()

    # Process 1: save doc, mutate transform of first entity, save again
    p1 = subprocess.Popen(
        [
            str(editor_bin), "--headless-render", "--width", "640", "--height", "360",
            "--max-frames", "2000", "--ai-ipc", str(sock1),
        ],
        cwd=work_dir, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    try:
        _wait_ipc(sock1, p1)
        scene = _ipc_call(sock1, {"tool": "inspect_scene"})
        entities = scene.get("entities", [])
        assert entities, f"No entities in default scene: {scene}"
        target_eid = entities[0]["id"]
        r_move = _ipc_call(sock1, {"tool": "set_transform", "entity_id": target_eid, "x": 3.25, "y": 4.5, "z": -1.75})
        assert r_move.get("ok"), f"set_transform failed: {r_move}"
        r_save = _ipc_call(sock1, {"tool": "save_scene", "name": doc_name})
        assert r_save.get("ok"), f"save_scene failed: {r_save}"
    finally:
        p1.terminate()
        p1.wait(timeout=10)

    saved_file = work_dir / f"{doc_name}.mscene"
    assert saved_file.is_file(), f"Expected saved document at {saved_file}"

    # Process 2: separate process opens document and verifies mutated transform persisted
    p2 = subprocess.Popen(
        [
            str(editor_bin), "--headless-render", "--width", "640", "--height", "360",
            "--max-frames", "2000", "--ai-ipc", str(sock2),
        ],
        cwd=work_dir, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    )
    try:
        _wait_ipc(sock2, p2)
        r_load = _ipc_call(sock2, {"tool": "load_scene", "name": doc_name})
        assert r_load.get("ok"), f"load_scene failed: {r_load}"
        scene2 = _ipc_call(sock2, {"tool": "inspect_scene"})
        match = [e for e in scene2.get("entities", []) if e["id"] == target_eid]
        assert match, f"Entity {target_eid} missing after reopen: {scene2}"
        pos = match[0].get("pos") or match[0].get("world")
        assert pos is not None, f"Entity payload missing coordinates: {match[0]}"
        assert abs(pos[0] - 3.25) < 0.01 and abs(pos[1] - 4.5) < 0.01 and abs(pos[2] - (-1.75)) < 0.01, (
            f"Transform did not persist across separate process: {match[0]}"
        )
    finally:
        p2.terminate()
        p2.wait(timeout=10)


def test_224_relocatable_editor_and_spaces(engine_tar: Path, sdk_tar: Path | None) -> bool:
    with tempfile.TemporaryDirectory(prefix="malphas_224_") as td:
        tmp = Path(td)
        # Extract into a path containing spaces
        broot = _extract_tarball(engine_tar, tmp / "malphas install dir")
        env = _isolated_env(tmp / "user home")

        # 1. Inspect NEEDED and RPATH/RUNPATH across all ELF binaries
        for binary in [broot / "libexec" / "malphas_pal", *sorted((broot / "lib").glob("*.so"))]:
            check_linux_linkage(binary)

        if sdk_tar and sdk_tar.is_file():
            sdk_root = _extract_tarball(sdk_tar, tmp / "sdk extract")
            for lib in sorted((sdk_root / "lib").glob("*.so")):
                check_linux_linkage(lib)

        links = _link_commands(broot, tmp / "user bin")
        editor_bin = links / "malphas-editor"
        player_bin = links / "malphas-player"
        for command in (editor_bin, player_bin):
            subprocess.run([str(command), "--headless-check"], cwd=tmp, env=env, check=True, timeout=30)
        blank = broot / "share" / "malphas" / "templates" / "blank"
        plan = subprocess.run(
            [sys.executable, str(links / "malphas"), "play", str(blank), "--dry-run"],
            cwd=tmp, env=env, text=True, capture_output=True, check=True, timeout=30,
        )
        assert '"--width", "1280", "--height", "720"' in plan.stdout, f"Manifest not applied:\n{plan.stdout}"

        if not _has_vulkan_gpu(broot / "libexec" / "malphas_pal", env, tmp):
            print("SKIP GPU-ONLY #224 checks (no Vulkan GPU detected)")
            return False

        # Run packaged editor & player for 8 1280x720 frames in stripped environment
        ed_ppm = tmp / "editor_1280x720.ppm"
        pl_ppm = tmp / "player_1280x720.ppm"
        for label, bin_p, ppm_p in (("editor", editor_bin, ed_ppm), ("player", player_bin, pl_ppm)):
            res = subprocess.run(
                [
                    str(bin_p), "--headless-render", "--width", "1280", "--height", "720",
                    "--max-frames", "8", "--screenshot", str(ppm_p),
                ],
                cwd=tmp, env=env, text=True, capture_output=True, timeout=90,
            )
            assert res.returncode == 0, f"{label} failed (rc={res.returncode})\n{res.stdout}\n{res.stderr}"
            assert "rendered_frames=8" in res.stdout, f"{label} did not draw 8 frames:\n{res.stdout}"
            assert "lookup table" not in res.stderr, f"{label} did not find assets/luts/:\n{res.stderr}"
            _verify_ppm(ppm_p, 1280, 720)

        # 2. Separate-process document roundtrip in plain path and path with spaces
        _run_document_roundtrip(editor_bin, tmp / "work_plain", env, "doc_plain")
        _run_document_roundtrip(editor_bin, tmp / "work with spaces", env, "doc_spaces")
        print("PASS #224 | Zero-RPATH/NEEDED, 1280x720x8 editor+player captures, spaces & cross-process roundtrip OK")
        return True


def test_230_readonly_install_and_document_saves(engine_tar: Path) -> bool:
    with tempfile.TemporaryDirectory(prefix="malphas_230_") as td:
        tmp = Path(td)
        env = _isolated_env(tmp / "home")
        install_first = _extract_tarball(engine_tar, tmp / "app_first")
        if not _has_vulkan_gpu(install_first / "libexec" / "malphas_pal", env, tmp):
            print("SKIP GPU-ONLY #230 checks (no Vulkan GPU detected)")
            return False

        shipped = set(install_first.rglob("*.mscene"))
        _chmod_tree_ro(install_first)
        work = tmp / "user_docs"
        work.mkdir()
        sock = Path(env["XDG_RUNTIME_DIR"]) / f"ro1_{os.getpid()}.sock"

        # 1. Save new document from writable CWD with read-only application resources
        p1 = subprocess.Popen(
            [
                str(install_first / "bin" / "malphas-editor"), "--headless-render",
                "--width", "640", "--height", "360", "--max-frames", "2000",
                "--ai-ipc", str(sock),
            ],
            cwd=work, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        try:
            _wait_ipc(sock, p1)
            r_save = _ipc_call(sock, {"tool": "save_scene", "name": "user_scene"})
            assert r_save.get("ok"), f"Save failed with read-only install dir: {r_save}"
        finally:
            p1.terminate()
            p1.wait(timeout=10)

        doc_path = work / "user_scene.mscene"
        assert doc_path.is_file(), f"Document not saved outside installation at {doc_path}"
        assert set(install_first.rglob("*.mscene")) == shipped, "Document must never be written inside install dir"
        saved_first = doc_path.read_bytes()

        # 2a. Replace application directory, reopen document, save again -> byte-for-byte identical
        _chmod_tree_rw(install_first)
        shutil.rmtree(tmp / "app_first")
        install_next = _extract_tarball(engine_tar, tmp / "app_next")
        _chmod_tree_ro(install_next)

        sock2 = Path(env["XDG_RUNTIME_DIR"]) / f"ro2_{os.getpid()}.sock"
        p2 = subprocess.Popen(
            [
                str(install_next / "bin" / "malphas-editor"), "--headless-render",
                "--width", "640", "--height", "360", "--max-frames", "2000",
                "--ai-ipc", str(sock2),
            ],
            cwd=work, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        try:
            _wait_ipc(sock2, p2)
            r_load = _ipc_call(sock2, {"tool": "load_scene", "name": "user_scene"})
            assert r_load.get("ok"), f"Reopen failed after replacing app dir: {r_load}"
            r_save2 = _ipc_call(sock2, {"tool": "save_scene"})
            assert r_save2.get("ok"), f"Second save failed: {r_save2}"
        finally:
            p2.terminate()
            p2.wait(timeout=10)

        saved_second = doc_path.read_bytes()
        assert saved_second == saved_first, f"Second save differed ({len(saved_first)} vs {len(saved_second)} bytes)"

        # 2b. Explicit project saves inside the project root (not work or install dir)
        proj_dir = tmp / "my_project"
        proj_dir.mkdir(parents=True)
        (proj_dir / "malphas.project").write_text(
            "schema=1\nscenes=main\nassets=assets\nsystems=systems\nwidth=1280\nheight=720\n",
            encoding="utf-8",
        )
        (proj_dir / "main.mscene").write_bytes(saved_first)
        sock3 = Path(env["XDG_RUNTIME_DIR"]) / f"ro3_{os.getpid()}.sock"
        p3 = subprocess.Popen(
            [
                str(install_next / "bin" / "malphas-editor"), "--headless-render",
                "--pak", "builtin", "--width", "640", "--height", "360", "--max-frames", "2000",
                "--ai-ipc", str(sock3),
            ],
            cwd=work, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        try:
            _wait_ipc(sock3, p3)
            r_op = _ipc_call(sock3, {"tool": "open_project", "path": str(proj_dir)})
            assert r_op.get("ok"), f"open_project failed: {r_op}"
            r_ps = _ipc_call(sock3, {"tool": "save_scene", "name": "proj_doc"})
            assert r_ps.get("ok"), f"project save_scene failed: {r_ps}"
        finally:
            p3.terminate()
            p3.wait(timeout=10)

        assert (proj_dir / "proj_doc.mscene").is_file()
        assert not (work / "proj_doc.mscene").exists()

        # 2c. Unwritable destination fails cleanly without crashing or creating files
        ro_dest = tmp / "unwritable_dir"
        ro_dest.mkdir()
        ro_dest.chmod(stat.S_IRUSR | stat.S_IXUSR)
        sock4 = Path(env["XDG_RUNTIME_DIR"]) / f"ro4_{os.getpid()}.sock"
        p4 = subprocess.Popen(
            [
                str(install_next / "bin" / "malphas-editor"), "--headless-render",
                "--width", "640", "--height", "360", "--max-frames", "2000",
                "--ai-ipc", str(sock4),
            ],
            cwd=ro_dest, env=env, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        )
        try:
            _wait_ipc(sock4, p4)
            r_fail = _ipc_call(sock4, {"tool": "save_scene", "name": "blocked"})
            assert not r_fail.get("ok"), f"Expected save to fail in unwritable directory: {r_fail}"
        finally:
            p4.terminate()
            p4.wait(timeout=10)
            ro_dest.chmod(stat.S_IRWXU)
            _chmod_tree_rw(install_next)

        assert not (ro_dest / "blocked.mscene").exists()
        print("PASS #230 | Read-only install save outside app dir, app replacement byte-for-byte roundtrip, project & unwritable checks OK")
        return True


def main() -> int:
    engine_tars = sorted(DIST_DIR.glob("malphas-[0-9]*-linux-*.tar.gz"))
    player_tars = sorted(DIST_DIR.glob("malphas-player-*-linux-*.tar.gz"))
    sdk_tars = sorted(DIST_DIR.glob("malphas-sdk-*-linux-*.tar.gz"))
    if not engine_tars or not player_tars:
        raise RuntimeError(f"Missing Linux dist tarballs in {DIST_DIR}; run package_dist.py --bundle --player-bundle first")
    gpu_ran = {
        "#223": test_223_headless_render_and_failures(player_tars[-1]),
        "#224": test_224_relocatable_editor_and_spaces(engine_tars[-1], sdk_tars[-1] if sdk_tars else None),
        "#230": test_230_readonly_install_and_document_saves(engine_tars[-1]),
    }
    skipped = [issue for issue, ran in gpu_ran.items() if not ran]
    if skipped:
        print(f"PASS CPU CHECKS ONLY | GPU checks skipped for {', '.join(skipped)} (no Vulkan GPU detected)")
    else:
        print("PASS ALL LINUX PAL & PACKAGING GATES (#223, #224, #230)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
