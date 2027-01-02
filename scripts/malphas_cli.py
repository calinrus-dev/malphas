#!/usr/bin/env python3
"""Unified pure-stdlib CLI for Malphas: doctor, new, dev, play, build, check, test, playtest, pack."""

from __future__ import annotations

import argparse
import ast
import ctypes.util
import json
import os
import platform
import re
import shutil
import subprocess
import sys
from functools import partial
from itertools import islice
from pathlib import Path
from typing import Any


ENGINE_VERSION = "0.11.0"
MIN_SHADERS = 22
TEMPLATES = ("blank", "third-person")
PROFILES = ("debug", "release")

# Options of `dev` and `play` without a value, first those of this parser and then those of the host. Any other option
# takes the next word, which is then not the project directory.
LAUNCH_SWITCHES = frozenset({
    "--demo", "--dry-run", "-h", "--help",
    "--ai-open", "--check-player", "--fullscreen", "--guides-overlay", "--headless-check", "--headless-render",
    "--hide-ui", "--no-local-lights", "--no-sun", "--outdoor-sky",
})

SOFTWARE_ICD_TOKENS = ("lvp", "lavapipe", "llvmpipe", "swiftshader", "softpipe", "cpu")


def _lib_ext(sys_name: str | None = None) -> str:
    name = (sys_name or platform.system()).lower()
    if name == "darwin":
        return ".dylib"
    if name == "windows":
        return ".dll"
    return ".so"


def _is_installed_bundle(root: Path) -> bool:
    return (root / "libexec" / "malphas_pal").is_file() or (
        (root / "manifest.json").is_file() and (root / "share" / "malphas").is_dir()
    )


def _is_source_tree(root: Path) -> bool:
    return (root / "pixi.toml").is_file() and (root / "scripts").is_dir()


def discover_engine_root(override: Path | None = None) -> tuple[Path, str]:
    """Discovers either an installed release bundle or a source checkout root."""
    candidates: list[Path] = []
    if override is not None:
        candidates.append(override.expanduser().resolve())
    env_home = os.environ.get("MALPHAS_HOME")
    if env_home:
        candidates.append(Path(env_home).expanduser().resolve())

    script_path = Path(__file__).resolve()
    candidates.append(script_path.parents[1])
    candidates.append(Path.cwd().resolve())

    for cand in candidates:
        if _is_installed_bundle(cand):
            return cand, "bundle"
        if _is_source_tree(cand):
            return cand, "source"
    return script_path.parents[1], "unknown"


def _resolve_scripts_dir(root: Path, mod_name: str) -> Path | None:
    own = Path(__file__).resolve()
    for cand in (
        root / "scripts",
        root / "share" / "malphas" / "scripts",
        own.parent,
        own.parents[1] / "share" / "malphas" / "scripts",
    ):
        if (cand / f"{mod_name}.py").is_file():
            return cand
    return None


def _resolve_runtime_paths(root: Path, mode: str) -> dict[str, Path | None]:
    sys_name = platform.system().lower()
    ext = _lib_ext(sys_name)

    if mode == "bundle":
        pal = root / "libexec" / ("pal_win32.exe" if sys_name == "windows" else "malphas_pal")
        editor_lib = root / "lib" / f"libmalphas_editor{ext}"
        player_lib = root / "lib" / f"libmalphas_player{ext}"
        shaders = root / "share" / "malphas" / "shaders"
        showcase = root / "share" / "malphas" / "assets" / "showcase.mpak"
        resource_dir = root / "share" / "malphas"
    else:
        pal_name = "pal_win32.exe" if sys_name == "windows" else "pal_posix"
        pal = root / "build" / "verify" / pal_name
        editor_lib = root / "build" / "host-editor" / f"libmalphas_core{ext}"
        player_lib = root / "build" / "host-player" / f"libmalphas_core{ext}"
        shaders = root / "build" / "shaders"
        showcase = root / "build" / "assets" / "showcase.mpak"
        resource_dir = root

    return {
        "pal": pal if pal.is_file() else None,
        "pal_expected": pal,
        "editor_lib": editor_lib if editor_lib.is_file() else None,
        "editor_expected": editor_lib,
        "player_lib": player_lib if player_lib.is_file() else None,
        "player_expected": player_lib,
        "shaders": shaders if shaders.is_dir() else None,
        "shaders_expected": shaders,
        "showcase_pak": showcase if showcase.is_file() else None,
        "resource_dir": resource_dir,
    }


def _find_tool(name: str, root: Path) -> str | None:
    pixi_bin = root / ".pixi" / "envs" / "default" / "bin"
    search_path = os.environ.get("PATH", "")
    if pixi_bin.is_dir():
        search_path = f"{pixi_bin}{os.pathsep}{search_path}" if search_path else str(pixi_bin)
    return shutil.which(name, path=search_path)


def _tool_version(executable: str, args: tuple[str, ...] = ("--version",)) -> str:
    try:
        res = subprocess.run(
            [executable, *args],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        out = (res.stdout or res.stderr).strip()
        return out.splitlines()[0] if out else "unknown"
    except (OSError, subprocess.SubprocessError):
        return "unknown"


def _probe_vulkan(root: Path) -> dict[str, Any]:
    sys_name = platform.system().lower()
    loader_path: str | None = None

    if sys_name == "linux":
        loader_path = ctypes.util.find_library("vulkan")
        if not loader_path:
            for cand in (
                "/usr/lib/libvulkan.so.1",
                "/usr/lib64/libvulkan.so.1",
                "/usr/lib/x86_64-linux-gnu/libvulkan.so.1",
                "/usr/lib/aarch64-linux-gnu/libvulkan.so.1",
                "/lib/x86_64-linux-gnu/libvulkan.so.1",
            ):
                if Path(cand).is_file():
                    loader_path = cand
                    break
    elif sys_name == "darwin":
        loader_path = ctypes.util.find_library("vulkan") or ctypes.util.find_library("MoltenVK")
        if not loader_path:
            for cand in (
                "/opt/homebrew/lib/libvulkan.1.dylib",
                "/usr/local/lib/libvulkan.1.dylib",
                "/opt/homebrew/lib/libMoltenVK.dylib",
            ):
                if Path(cand).is_file():
                    loader_path = cand
                    break
    elif sys_name == "windows":
        loader_path = ctypes.util.find_library("vulkan-1")
        if not loader_path:
            sys32 = Path(os.environ.get("SystemRoot", r"C:\Windows")) / "System32" / "vulkan-1.dll"
            if sys32.is_file():
                loader_path = str(sys32)

    icd_files: list[Path] = []
    seen: set[str] = set()

    def _add_icd(p: Path) -> None:
        key = str(p)
        if key not in seen and p.is_file():
            seen.add(key)
            icd_files.append(p)

    for env_var in ("VK_DRIVER_FILES", "VK_ICD_FILENAMES"):
        raw = os.environ.get(env_var, "")
        for entry in raw.split(os.pathsep):
            entry = entry.strip()
            if not entry:
                continue
            p = Path(entry)
            if p.is_file():
                _add_icd(p)
            elif p.is_dir():
                for child in sorted(p.glob("*.json")):
                    _add_icd(child)

    search_dirs: list[Path] = []
    if sys_name in ("linux", "darwin"):
        search_dirs.extend([
            Path("/etc/vulkan/icd.d"),
            Path("/usr/share/vulkan/icd.d"),
            Path("/usr/local/share/vulkan/icd.d"),
            Path("/opt/homebrew/share/vulkan/icd.d"),
            Path.home() / ".local" / "share" / "vulkan" / "icd.d",
        ])
        xdg_data = os.environ.get("XDG_DATA_HOME")
        if xdg_data:
            search_dirs.append(Path(xdg_data) / "vulkan" / "icd.d")
        conda_prefix = os.environ.get("CONDA_PREFIX")
        if conda_prefix:
            search_dirs.append(Path(conda_prefix) / "share" / "vulkan" / "icd.d")

    for d in search_dirs:
        if d.is_dir():
            try:
                for child in sorted(d.glob("*.json")):
                    _add_icd(child)
            except OSError:
                pass

    hardware_icds: list[str] = []
    software_icds: list[str] = []
    for icd in icd_files:
        label = icd.name
        lib_path = ""
        try:
            data = json.loads(icd.read_text(encoding="utf-8"))
            if isinstance(data, dict) and isinstance(data.get("ICD"), dict):
                lib_path = str(data["ICD"].get("library_path", ""))
        except (OSError, ValueError):
            pass
        combined = f"{label} {lib_path}".lower()
        if any(tok in combined for tok in SOFTWARE_ICD_TOKENS):
            software_icds.append(str(icd))
        else:
            hardware_icds.append(str(icd))

    vulkaninfo_bin = _find_tool("vulkaninfo", root)
    vulkaninfo_devices: list[str] = []
    if vulkaninfo_bin:
        try:
            res = subprocess.run(
                [vulkaninfo_bin, "--summary"],
                capture_output=True,
                text=True,
                timeout=5,
                check=False,
            )
            if res.returncode == 0:
                for line in res.stdout.splitlines():
                    stripped = line.strip()
                    if stripped.startswith("deviceName"):
                        _, _, val = stripped.partition("=")
                        if val.strip():
                            vulkaninfo_devices.append(val.strip())
        except (OSError, subprocess.SubprocessError):
            pass

    return {
        "loader_found": loader_path is not None,
        "loader": loader_path,
        "hardware_icds": hardware_icds,
        "software_icds": software_icds,
        "lavapipe_available": any("lvp" in s.lower() or "lavapipe" in s.lower() for s in software_icds),
        "devices": vulkaninfo_devices,
    }


def collect_doctor_report(engine_root: Path | None = None) -> dict[str, Any]:
    """Collects structured diagnostics for OS, Vulkan, shaders, host runtime, and toolchains."""
    root, mode = discover_engine_root(engine_root)
    paths = _resolve_runtime_paths(root, mode)
    sys_name = platform.system()
    arch = platform.machine()
    py_ver = platform.python_version()
    display = os.environ.get("WAYLAND_DISPLAY") or os.environ.get("DISPLAY") or ""

    checks: list[dict[str, str]] = []

    def add_check(check_id: str, name: str, status: str, detail: str, hint: str = "") -> None:
        checks.append({
            "id": check_id,
            "name": name,
            "status": status,
            "detail": detail,
            "hint": hint,
        })

    # 1. OS / Architecture & Python
    py_ok = sys.version_info >= (3, 11)
    disp_note = f"display={display}" if display else "headless (no WAYLAND_DISPLAY/DISPLAY)"
    add_check(
        "platform",
        "OS / Architecture",
        "ok" if py_ok else "fail",
        f"{sys_name} {arch} | Python {py_ver} | {disp_note}",
        "" if py_ok else "Install Python 3.11 or newer.",
    )

    # 2. Vulkan Loader & ICDs
    vk = _probe_vulkan(root)
    hw_count = len(vk["hardware_icds"])
    sw_count = len(vk["software_icds"])
    if vk["loader_found"] and hw_count > 0:
        dev_tail = f" | devices: {', '.join(vk['devices'][:3])}" if vk["devices"] else ""
        lvp_tail = " (+ Lavapipe fallback)" if vk["lavapipe_available"] else ""
        add_check(
            "vulkan",
            "Vulkan Loader & ICDs",
            "ok",
            f"loader={vk['loader']} | hardware_icds={hw_count} software_icds={sw_count}{lvp_tail}{dev_tail}",
        )
    elif vk["loader_found"] and sw_count > 0:
        add_check(
            "vulkan",
            "Vulkan Loader & ICDs",
            "warn",
            f"loader={vk['loader']} | software-only ICDs={sw_count} (Lavapipe={vk['lavapipe_available']})",
            "Hardware Vulkan driver not detected; headless/Lavapipe works, install GPU Vulkan ICD for interactive performance.",
        )
    elif vk["loader_found"]:
        add_check(
            "vulkan",
            "Vulkan Loader & ICDs",
            "warn",
            f"loader={vk['loader']} | 0 ICD manifests found in standard paths",
            "Install a Vulkan GPU driver or Mesa Lavapipe (vulkan-mesa-layers / mesa-vulkan-drivers).",
        )
    else:
        add_check(
            "vulkan",
            "Vulkan Loader & ICDs",
            "fail",
            "Vulkan loader library not found",
            "Install libvulkan1 / vulkan-loader (Linux), Vulkan SDK / MoltenVK (macOS), or GPU Vulkan driver (Windows).",
        )

    # 3. Compiled Shaders
    shaders_dir = paths["shaders"]
    spv_count = len(list(shaders_dir.glob("*.spv"))) if shaders_dir is not None else 0
    expected_shaders = MIN_SHADERS
    build_shaders_py = root / "scripts" / "build_shaders.py"
    if mode == "source" and build_shaders_py.is_file():
        try:
            tree = ast.parse(build_shaders_py.read_text(encoding="utf-8"))
            for node in ast.walk(tree):
                if isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id == "TARGETS" for t in node.targets):
                    if isinstance(node.value, (ast.Tuple, ast.List)) and len(node.value.elts) >= MIN_SHADERS:
                        expected_shaders = len(node.value.elts)
                        break
        except (OSError, SyntaxError):
            pass
    if spv_count >= expected_shaders:
        add_check(
            "shaders",
            "Compiled SPIR-V Shaders",
            "ok",
            f"{spv_count}/{expected_shaders} shaders in {shaders_dir}",
        )
    elif spv_count > 0:
        add_check(
            "shaders",
            "Compiled SPIR-V Shaders",
            "warn" if mode == "source" else "fail",
            f"{spv_count}/{expected_shaders} shaders found in {shaders_dir} (incomplete or stale)",
            "Run `pixi run build-shaders` from the engine checkout." if mode == "source" else "Re-extract the Malphas release archive.",
        )
    elif mode == "bundle":
        add_check(
            "shaders",
            "Compiled SPIR-V Shaders",
            "fail",
            f"{spv_count} shaders found (expected >= {expected_shaders}) in {paths['shaders_expected']}",
            "Re-extract the Malphas release archive or run install.sh again.",
        )
    else:
        add_check(
            "shaders",
            "Compiled SPIR-V Shaders",
            "warn",
            f"{spv_count} shaders found in {paths['shaders_expected']} (not built yet)",
            "Run `pixi run build-shaders` from the engine checkout.",
        )

    # 4. Host PAL & Core Libraries (+ live --headless-check and --check-player ABI verification)
    artifact_specs = (
        ("pal", "Host PAL Binary", "pal", "pal_expected", "pixi run build-pal"),
        ("editor_lib", "Editor Core Library", "editor_lib", "editor_expected", "pixi run build-editor"),
        ("player_lib", "Player Core Library", "player_lib", "player_expected", "pixi run build-player"),
    )
    for check_id, label, key, exp_key, build_hint in artifact_specs:
        found = paths[key]
        if found is not None:
            size_kib = found.stat().st_size // 1024
            add_check(check_id, label, "ok", f"{found} ({size_kib} KiB)")
        elif mode == "bundle":
            add_check(
                check_id,
                label,
                "fail",
                f"Missing {paths[exp_key]}",
                "Release bundle is incomplete; re-download or reinstall with install.sh.",
            )
        else:
            add_check(
                check_id,
                label,
                "warn",
                f"Not built yet ({paths[exp_key]})",
                f"Run `{build_hint}` from the engine checkout.",
            )

    pal_bin = paths["pal"]
    player_lib = paths["player_lib"]
    if pal_bin is not None:
        probe = subprocess.run([str(pal_bin), "--headless-check"], capture_output=True, text=True, timeout=10, check=False)
        probe_out = " ".join((probe.stdout + " " + probe.stderr).split())
        if probe.returncode == 0:
            add_check("pal_probe", "PAL Headless Vulkan Probe", "ok", probe_out[:120] or "ok")
        else:
            add_check(
                "pal_probe",
                "PAL Headless Vulkan Probe",
                "fail",
                f"exit={probe.returncode}: {probe_out[:120]}",
                "Check Vulkan ICDs or rebuild PAL with `pixi run build-pal`.",
            )
        if player_lib is not None:
            abi_res = subprocess.run(
                [str(pal_bin), "--check-player", str(player_lib)],
                capture_output=True, text=True, timeout=10, check=False,
            )
            abi_out = " ".join((abi_res.stdout + " " + abi_res.stderr).split())
            if abi_res.returncode == 0:
                add_check("abi_player", "Player Core ABI Compatibility", "ok", abi_out[:120] or "ok")
            else:
                add_check(
                    "abi_player",
                    "Player Core ABI Compatibility",
                    "fail",
                    f"exit={abi_res.returncode}: {abi_out[:120]}",
                    "Player core is incompatible with the host PAL ABI. Rebuild with `pixi run build-player`.",
                )

    if mode == "source" and paths["editor_lib"] is not None:
        stamp_path = paths["editor_lib"].parent / "build_stamp.json"
        abi_hdr = root / "pal" / "malphas_abi.h"
        if stamp_path.is_file() and abi_hdr.is_file():
            m_abi = re.search(r"#define\s+MALPHAS_ABI_VERSION\s+(\d+)", abi_hdr.read_text(encoding="utf-8"))
            want_abi = int(m_abi[1]) if m_abi else 0
            try:
                saved_abi = int(json.loads(stamp_path.read_text(encoding="utf-8")).get("abi_version", 0))
            except (OSError, ValueError, json.JSONDecodeError):
                saved_abi = 0
            if want_abi and saved_abi and saved_abi != want_abi:
                add_check(
                    "abi_editor",
                    "Editor Core ABI Compatibility",
                    "fail",
                    f"editor built for ABI {saved_abi}, header is ABI {want_abi}",
                    "Rebuild editor core with `pixi run build-editor`.",
                )

    # 4b. CPU x86-64-v3 feature flags (Linux x86_64)
    if sys_name == "Linux" and arch in ("x86_64", "amd64") and Path("/proc/cpuinfo").is_file():
        cpuinfo = Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="ignore")
        m_flags = re.search(r"^flags\s*:\s*(.+)$", cpuinfo, re.MULTILINE)
        if m_flags:
            flags = set(m_flags[1].split())
            missing_isa = [f for f in ("avx2", "fma", "bmi2") if f not in flags]
            if missing_isa:
                add_check(
                    "cpu_isa",
                    "CPU x86-64-v3 ISA",
                    "fail",
                    f"missing CPU flags: {', '.join(missing_isa)}",
                    "Malphas x86-64 cores require AVX2, FMA, and BMI2.",
                )
            else:
                add_check("cpu_isa", "CPU x86-64-v3 ISA", "ok", "avx2, fma, bmi2 present")

    # 4c. Submodule health (source checkout)
    if mode == "source" and (root / ".gitmodules").is_file() and shutil.which("git"):
        sm = subprocess.run(["git", "-C", str(root), "submodule", "status"], capture_output=True, text=True, check=False)
        if sm.returncode == 0 and sm.stdout.strip():
            uninit = [l.split()[1] for l in sm.stdout.splitlines() if l.startswith("-") and len(l.split()) >= 2]
            dirty = [l.split()[1] for l in sm.stdout.splitlines() if l.startswith("+") and len(l.split()) >= 2]
            if uninit:
                add_check(
                    "submodules",
                    "Git Submodules",
                    "fail",
                    f"uninitialized: {', '.join(uninit)}",
                    "Run `git submodule update --init --recursive`.",
                )
            elif dirty:
                add_check(
                    "submodules",
                    "Git Submodules",
                    "warn",
                    f"revision differs from HEAD: {', '.join(dirty)}",
                    "Check `git submodule status` or run `git submodule update --recursive`.",
                )
            else:
                add_check("submodules", "Git Submodules", "ok", "all submodules initialized and aligned")

    # 5. Toolchain availability (relevant in source tree; optional in installed bundle)
    mojo_bin = _find_tool("mojo", root)
    cc_bin = _find_tool("clang", root) or _find_tool("cc", root) or _find_tool("gcc", root)
    slangc_bin = _find_tool("slangc", root)
    spirv_val_bin = _find_tool("spirv-val", root)
    pixi_bin = _find_tool("pixi", root)

    toolchain_info = {
        "mojo": {"path": mojo_bin, "version": _tool_version(mojo_bin) if mojo_bin else None},
        "c11": {"path": cc_bin, "version": _tool_version(cc_bin) if cc_bin else None},
        "slangc": {"path": slangc_bin, "version": _tool_version(slangc_bin, ("-v",)) if slangc_bin else None},
        "spirv_val": {"path": spirv_val_bin},
        "pixi": {"path": pixi_bin, "version": _tool_version(pixi_bin) if pixi_bin else None},
    }

    if mode == "source":
        if mojo_bin and cc_bin:
            add_check(
                "toolchain",
                "Mojo & C11 Toolchain",
                "ok",
                f"mojo={toolchain_info['mojo']['version']} | cc={Path(cc_bin).name}"
                + (f" | slangc={Path(slangc_bin).name}" if slangc_bin else " | slangc=missing"),
                "" if slangc_bin else "Run `pixi install --locked` to get pinned slangc.",
            )
        else:
            missing_tools = [t for t, p in (("mojo", mojo_bin), ("C11 compiler", cc_bin)) if not p]
            add_check(
                "toolchain",
                "Mojo & C11 Toolchain",
                "warn",
                f"Missing in PATH: {', '.join(missing_tools)}",
                "Run `pixi install --locked` and use `pixi run ...` (or add `.pixi/envs/default/bin` to PATH).",
            )
    else:
        detail_parts = [
            f"mojo={'found' if mojo_bin else 'not installed (optional)'}",
            f"cc={Path(cc_bin).name if cc_bin else 'not installed (optional)'}",
        ]
        add_check(
            "toolchain",
            "Optional Dev Toolchain",
            "ok",
            " | ".join(detail_parts),
        )

    counts = {
        "ok": sum(1 for c in checks if c["status"] == "ok"),
        "warn": sum(1 for c in checks if c["status"] == "warn"),
        "fail": sum(1 for c in checks if c["status"] == "fail"),
    }

    return {
        "schema": 1,
        "engine_version": ENGINE_VERSION,
        "mode": mode,
        "engine_root": str(root),
        "ok": counts["fail"] == 0,
        "summary": counts,
        "environment": {
            "os": sys_name,
            "arch": arch,
            "python": py_ver,
            "display": display or None,
        },
        "vulkan": vk,
        "shaders": {
            "dir": str(shaders_dir) if shaders_dir is not None else str(paths["shaders_expected"]),
            "count": spv_count,
        },
        "artifacts": {
            "pal": str(paths["pal"]) if paths["pal"] is not None else None,
            "editor_lib": str(paths["editor_lib"]) if paths["editor_lib"] is not None else None,
            "player_lib": str(paths["player_lib"]) if paths["player_lib"] is not None else None,
            "showcase_pak": str(paths["showcase_pak"]) if paths["showcase_pak"] is not None else None,
        },
        "toolchain": toolchain_info,
        "checks": checks,
    }


def _supports_color() -> bool:
    if os.environ.get("NO_COLOR") is not None:
        return False
    return sys.stdout.isatty()


def _format_doctor_text(report: dict[str, Any]) -> str:
    use_color = _supports_color()
    colors = {
        "ok": "\033[32m",
        "warn": "\033[33m",
        "fail": "\033[31m",
        "reset": "\033[0m",
        "bold": "\033[1m",
    }

    def paint(status: str, label: str) -> str:
        if not use_color:
            return label
        return f"{colors[status]}{label}{colors['reset']}"

    lines = [
        f"Malphas Doctor (v{report['engine_version']}) — mode={report['mode']} root={report['engine_root']}",
        "",
    ]
    for check in report["checks"]:
        tag = paint(check["status"], f"[{check['status'].upper():4s}]")
        lines.append(f"  {tag} {check['name']}: {check['detail']}")
        if check["hint"]:
            lines.append(f"         -> {check['hint']}")

    s = report["summary"]
    overall = "ok" if s["fail"] == 0 and s["warn"] == 0 else ("warn" if s["fail"] == 0 else "fail")
    lines.append("")
    lines.append(
        paint(overall, f"Summary: {s['ok']} ok, {s['warn']} warn, {s['fail']} fail")
    )
    return "\n".join(lines)


def cmd_doctor(args: argparse.Namespace) -> int:
    report = collect_doctor_report(args.engine_root)
    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print(_format_doctor_text(report))
    return 0 if report["ok"] else 1


def _import_script_module(root: Path, mod_name: str):
    scripts_dir = _resolve_scripts_dir(root, mod_name)
    if scripts_dir is None:
        return None
    sdir = str(scripts_dir)
    if sdir not in sys.path:
        sys.path.insert(0, sdir)
    return __import__(mod_name)


def _checkout_script(args: argparse.Namespace, mod_name: str):
    """A script of the engine. Exits with the reason if the release does not ship it and there is no checkout."""
    mod = _import_script_module(discover_engine_root(args.engine_root)[0], mod_name)
    if mod is None:
        sys.exit(f"error: `malphas {args.command}` requires scripts/{mod_name}.py from a Malphas source checkout "
                 "(set MALPHAS_HOME to your engine checkout).")
    return mod


def _engine_script(args: argparse.Namespace, mod_name: str):
    """A script that builds systems, from the engine that runs them. Its hosts refuse those of other engine sources."""
    root, mode = discover_engine_root(args.engine_root)
    if mode == "bundle" and not (root / "share" / "malphas" / "scripts" / f"{mod_name}.py").is_file():
        sys.exit(f"error: the release in {root} cannot compile the systems of a project for `malphas {args.command}`. "
                 "Install a newer release, or set MALPHAS_HOME to a source checkout.")
    return _checkout_script(args, mod_name)


def cmd_new(args: argparse.Namespace) -> int:
    root, _ = discover_engine_root(args.engine_root)
    mod = _import_script_module(root, "new_project")
    if mod is None:
        print(
            "error: could not locate project generator (scripts/new_project.py). "
            "Set MALPHAS_HOME to your Malphas install or engine checkout.",
            file=sys.stderr,
        )
        return 1
    try:
        mod.create_project(args.dir, template=args.template)
    except FileExistsError as exc:
        print(f"error: destination already exists: {exc.filename}", file=sys.stderr)
        return 2
    except (OSError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    print(f"Created {args.dir / 'malphas.project'} (template={args.template})")
    print(f"Next: malphas dev {args.dir}")
    return 0


def build_launch_command(
    action: str,
    project_dir: Path | None,
    extra_args: list[str],
    *,
    engine_root: Path | None = None,
) -> tuple[list[str], dict[str, str]]:
    """Resolves the host command and environment for `malphas dev` or `malphas play`."""
    root, mode = discover_engine_root(engine_root)
    paths = _resolve_runtime_paths(root, mode)
    is_editor = action == "dev"
    core_key = "editor_lib" if is_editor else "player_lib"
    exp_key = "editor_expected" if is_editor else "player_expected"
    build_task = "build-editor" if is_editor else "build-player"

    pal = paths["pal"]
    core = paths[core_key]
    shaders = paths["shaders"]
    missing: list[str] = []
    fix = "extract the release archive again" if mode == "bundle" else "run `pixi run {}`"
    if pal is None:
        missing.append(f"host binary ({paths['pal_expected']}) — {fix.format('build-pal')}")
    if core is None:
        missing.append(f"{'editor' if is_editor else 'player'} core ({paths[exp_key]}) — {fix.format(build_task)}")
    if shaders is None:
        missing.append(f"shaders directory ({paths['shaders_expected']}) — {fix.format('build-shaders')}")
    if missing:
        raise FileNotFoundError(
            "Missing runtime artifact(s):\n  - " + "\n  - ".join(missing) + "\nRun `malphas doctor` for details."
        )

    forwarded = list(extra_args)
    if forwarded and forwarded[0] == "--":
        forwarded = forwarded[1:]

    cmd = [str(pal), "--core", str(core), "--shaders", str(shaders)]

    has_pak_arg = "--pak" in forwarded
    if project_dir is not None:
        resolved_proj = project_dir.expanduser().resolve()
        manifest = resolved_proj / "malphas.project"
        if not manifest.is_file():
            raise FileNotFoundError(f"Missing malphas.project in {resolved_proj}. Name a project: `malphas {action} <dir>`. "
                                    "`malphas new <dir>` creates one, and --demo opens the built-in showcase.")
        project_update = _import_script_module(root, "project_update")
        fields = project_update.read_manifest(manifest)
        cmd.extend(["--project", str(resolved_proj)])
        if not is_editor:
            cmd.extend(["--width", fields["width"], "--height", fields["height"]])
        if not has_pak_arg:
            scene_pack = project_update._scene_pack(fields)
            cmd.extend(["--pak", str(resolved_proj / scene_pack) if scene_pack else "@builtin"])
    elif not has_pak_arg:
        showcase = paths["showcase_pak"]
        cmd.extend(["--pak", str(showcase) if showcase is not None else "@builtin"])

    cmd.extend(forwarded)

    env = dict(os.environ)
    env["MALPHAS_RESOURCE_DIR"] = str(paths["resource_dir"])
    return cmd, env


def _run_launch(action: str, args: argparse.Namespace, extra_args: list[str]) -> int:
    project = None if args.demo else args.project_dir.expanduser().resolve()
    mode = discover_engine_root(args.engine_root)[1]
    try:
        cmd, env = build_launch_command(action, project, extra_args, engine_root=args.engine_root)
        if args.dry_run:
            print(json.dumps({"command": cmd, "mode": mode}))
            return 0
        if project is not None and action == "play":
            rc = _engine_script(args, "project_build").play(project, cmd, env)
        elif project is None:
            rc = subprocess.call(cmd, env=env)
        else:
            rc = _engine_script(args, "project_editor").open_project(project, extra_args)
    except (OSError, ValueError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 1
    return (128 - rc) if rc < 0 else rc


def cmd_build(args: argparse.Namespace) -> int:
    """`malphas build`, and `malphas check`, which also has the Player load the project and run a tick."""
    project = args.project_dir.expanduser().resolve()
    launch = partial(build_launch_command, "play", project, ["--check-player"], engine_root=args.engine_root)
    return _engine_script(args, "project_build").report(project, args.json, launch if args.command == "check" else None)


def cmd_test(args: argparse.Namespace) -> int:
    project = args.project_dir.expanduser().resolve()
    return _engine_script(args, "project_build").run_tests(project, args.only, args.profile, args.json)


def cmd_playtest(args: argparse.Namespace) -> int:
    launch = partial(build_launch_command, "dev", engine_root=args.engine_root)
    project = args.project_dir.expanduser().resolve()
    return _engine_script(args, "playtest_runner").playtest(args.script, project, launch, args.json)


def cmd_pack(args: argparse.Namespace) -> int:
    mod = _engine_script(args, "pack_project")
    project_dir = args.project_dir.expanduser().resolve()
    out_dir = args.out
    if out_dir is None:
        out_dir = project_dir / "dist" / f"{project_dir.name}-{args.profile}{'-win64' if args.target == 'win64' else ''}"

    argv = [
        str(project_dir),
        "--profile",
        args.profile,
        "--out",
        str(out_dir),
    ]
    if args.build_dir is not None:
        argv.extend(["--build-dir", str(args.build_dir)])
    if args.target is not None:
        argv.extend(["--target", args.target])
    if args.skip_systems_build:
        argv.append("--skip-systems-build")
    return int(mod.main(argv))


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="malphas",
        description="Unified CLI for Malphas (doctor, new, dev, play, build, check, test, playtest, pack).",
    )
    parser.add_argument("--version", action="version", version=f"malphas {ENGINE_VERSION}")
    parser.add_argument(
        "--engine-root",
        type=Path,
        default=None,
        help="Override engine install bundle or source checkout root (default: auto-detect or MALPHAS_HOME)",
    )

    sub = parser.add_subparsers(dest="command", required=True)

    p_doc = sub.add_parser("doctor", help="Inspect OS/arch, Vulkan ICDs, shaders, runtime artifacts, and toolchains")
    p_doc.add_argument("--json", action="store_true", help="Emit machine-readable JSON diagnostics")

    p_new = sub.add_parser("new", help="Scaffold a ready-to-run external Malphas project")
    p_new.add_argument("dir", type=Path, help="Destination directory for the new project")
    p_new.add_argument(
        "--template",
        choices=TEMPLATES,
        default="blank",
        help="Starter project template: blank or third-person (default: blank)",
    )

    here = {"nargs": "?", "type": Path, "default": Path("."), "help": "Project directory (default: the current one)"}
    for name, help_text in (
        ("dev", "Open a project in Malphas Workbench and rebuild its systems after every save"),
        ("play", "Build the systems of a project and run it in Malphas Player (zero-editor runtime)"),
    ):
        p_run = sub.add_parser(name, help=help_text)
        target = p_run.add_mutually_exclusive_group()
        target.add_argument("project_dir", **here)
        target.add_argument("--demo", action="store_true", help="Open the built-in Sanctum showcase instead of a project")
        p_run.add_argument("--dry-run", action="store_true", help="Print the host command as JSON without building or running")

    for name, help_text in (
        ("build", "Compile the systems of a project, unless nothing changed since the last build"),
        ("check", "Build a project, then load its first scene and run one tick without a window"),
    ):
        p_build = sub.add_parser(name, help=help_text)
        p_build.add_argument("project_dir", **here)
        p_build.add_argument("--json", action="store_true", help="Print the result and the compiler diagnostics as JSON")

    p_test = sub.add_parser("test", help="Run tests/test_*.mojo of a project, one at a time and without a host")
    p_test.add_argument("project_dir", **here)
    p_test.add_argument("--only", metavar="NAME", help="Run one test, such as `gameplay` for tests/test_gameplay.mojo")
    p_test.add_argument("--profile", choices=PROFILES, default="release", help="Optimization: debug (O1) or release (O3, default)")
    p_test.add_argument("--json", action="store_true", help="Print the results and the diagnostics as JSON")

    p_playtest = sub.add_parser("playtest", help="Build a project and run a scripted playtest in a headless Workbench")
    p_playtest.add_argument("script", type=Path, help="JSON script with the steps to run")
    p_playtest.add_argument("project_dir", **here)
    p_playtest.add_argument("--json", action="store_true", help="Print the result as JSON")

    p_pack = sub.add_parser("pack", help="Package a project into a zero-editor debug or release Player bundle")
    p_pack.add_argument("project_dir", **here)
    p_pack.add_argument(
        "--profile",
        choices=PROFILES,
        default="release",
        help="Build profile: debug (loose assets, O1) or release (compressed .mpak, O3)",
    )
    p_pack.add_argument("-o", "--out", type=Path, default=None,
                        help="Output directory, .tar.gz or, for win64, .zip (default: dist/<project>-<profile> in the project)")
    p_pack.add_argument("--build-dir", type=Path, default=None, help="Override engine build directory")
    p_pack.add_argument("--target", choices=("host", "win64"), default=None, help="Platform of the bundle (default: this one)")
    p_pack.add_argument(
        "--skip-systems-build",
        action="store_true",
        help="Skip compiling project Mojo systems",
    )

    return parser


def _split_host_options(words: list[str]) -> tuple[list[str], list[str]]:
    """Takes out the host options with a value. Argparse would read that value as the project directory."""
    own: list[str] = []
    host: list[str] = []
    rest = iter(words)
    for word in rest:
        if word.startswith("-") and word not in LAUNCH_SWITCHES:
            host += [word, *islice(rest, 1)]
        else:
            own.append(word)
    return own, host


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    raw = list(sys.argv[1:] if argv is None else argv)

    # Split explicit `--` passthrough before parse_known_args so flags like
    # `malphas dev --dry-run -- --headless-check` never bind to optional `project_dir`.
    if "--" in raw:
        sep = raw.index("--")
        head, passthrough = raw[:sep], raw[sep + 1 :]
    else:
        head, passthrough = raw, []

    # For `dev` and `play`, forward unknown flags and `--` tail cleanly to `malphas_pal`.
    launch = next((i for i, tok in enumerate(head, 1) if tok in ("dev", "play")), 0)
    if launch:
        own, host = _split_host_options(head[launch:])
        args, extra = parser.parse_known_args([*head[:launch], *own])
        if args.command in ("dev", "play"):
            return _run_launch(args.command, args, [*host, *extra, *passthrough])
        # Another subcommand happened to have a positional arg named 'dev'/'play' (e.g. `malphas new dev`).
        args = parser.parse_args(raw)
    else:
        args = parser.parse_args(raw)

    if args.command == "doctor":
        return cmd_doctor(args)
    if args.command == "new":
        return cmd_new(args)
    if args.command in ("build", "check"):
        return cmd_build(args)
    if args.command == "test":
        return cmd_test(args)
    if args.command == "playtest":
        return cmd_playtest(args)
    if args.command == "pack":
        return cmd_pack(args)
    parser.error(f"unknown command: {args.command}")
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
