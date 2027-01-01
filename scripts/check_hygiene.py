#!/usr/bin/env python3
"""Standalone stdlib-only static architecture & hygiene gate for Malphas."""

from __future__ import annotations

import argparse
import functools
import json
import re
import sys
from dataclasses import dataclass
from graphlib import CycleError, TopologicalSorter
from pathlib import Path

from check_docs import check_docs

ROOT = Path(__file__).resolve().parent.parent

MOJO_SOURCE_ROOTS: tuple[str, ...] = ("packages", "modules", "runtime")

# Strict unidirectional dependency graph across packages/, modules/, and runtime/.
# std.* imports (except forbidden freestanding modules) are handled separately.
LAYER_ALLOWED_DEPS: dict[str, frozenset[str]] = {
    # packages/ (Layer 0 & Layer 1 — zero ABI, zero modules, zero runtime)
    "math": frozenset({"math"}),
    "vfs": frozenset({"vfs"}),
    "input": frozenset({"input"}),
    "ui": frozenset({"ui"}),
    "phx_audio": frozenset({"phx_audio"}),
    "ecs": frozenset({"math", "ecs"}),
    "sirius": frozenset({"math", "sirius"}),
    "physics": frozenset({"math", "physics"}),
    "animation": frozenset({"math", "animation"}),
    "nav": frozenset({"math", "nav"}),
    "hud": frozenset({"math", "hud"}),
    "tween": frozenset({"math", "tween"}),
    "foley": frozenset({"math", "foley"}),
    "behavior": frozenset({"math", "behavior"}),
    "net": frozenset({"math", "net"}),
    "procgen": frozenset({"math", "procgen"}),
    # runtime/abi (Host binary ABI mirror)
    "abi": frozenset({"abi"}),
    # modules/ (Opt-in engine modules — zero workbench dependency)
    "scene": frozenset({"math", "ecs", "scene"}),
    "audio": frozenset({"abi", "math", "phx_audio", "foley", "audio"}),
    "renderer": frozenset({"abi", "math", "ecs", "sirius", "scene", "renderer"}),
    "gameplay": frozenset({"math", "nav", "physics", "gameplay"}),
    "anim_runtime": frozenset({"abi", "math", "ecs", "animation", "scene", "anim_runtime"}),
    "sim_runtime": frozenset({"abi", "math", "ecs", "vfs", "input", "physics", "hud", "foley", "audio", "scene", "renderer", "anim_runtime", "sim_runtime"}),
    "hud_overlay": frozenset({"abi", "math", "hud", "ui", "hud_overlay"}),
    # runtime/player & runtime/workbench
    "player": frozenset({"abi", "math", "ecs", "vfs", "input", "audio", "physics", "animation", "sirius", "scene", "renderer", "anim_runtime", "sim_runtime", "hud_overlay", "player"}),
    "workbench": frozenset({"abi", "math", "ecs", "vfs", "input", "audio", "physics", "animation", "ui", "sirius", "scene", "renderer", "anim_runtime", "sim_runtime", "hud_overlay", "workbench"}),
}

# Host code that the systems of a project never import. They draw with `hud` and sound through `sim_runtime`.
PROJECT_FORBIDDEN_DEPS = frozenset({"ui", "phx_audio", "player", "workbench"})

# Tokens are split so this file never matches its own rules.
LEGACY_GI_RE = re.compile("sol" + "ari|ser" + "ius", re.IGNORECASE)
LEGACY_GI_TRIGGER = re.compile("sol" + "ari|ser" + "ius")
NOMENCLATURE_DIRS: tuple[str, ...] = ("packages", "modules", "runtime", "sdk", "pal", "shaders", "scripts", "docs", "tests", "examples", "samples", ".github")
NOMENCLATURE_ROOT_FILES: tuple[str, ...] = (
    "AGENTS.md", "CONTRIBUTING.md", "README.md", "bench/README.md", "bench/RESULTS.md", "bench/run_all.py",
)
# No-versioning rules apply everywhere except .github/. External versions such as
# `Vulkan 1.3`, `SPIR-V 1.5`, `Mojo 1.3`, `glTF 2.0`, `Flecs v4.2.0`, and `Bevy 0.20.1`
# never match because each rule requires an engine subsystem prefix or a devlog label.
# The last field matches wherever the rule can in `fold_case` text. It is case-sensitive, so `re`
# skips through a clean file far faster than with the rule itself.
VERSIONING_DIRS: tuple[str, ...] = ("packages", "modules", "runtime", "sdk", "pal", "shaders", "scripts", "docs", "tests", "examples", "samples")
VERSIONING_RULES: tuple[tuple[str, re.Pattern[str], re.Pattern[str]], ...] = (
    ("internal version label", re.compile(
        r"\b(?:malphas|ecs|snapshot|planar|sirius|rcpg|ui|vfs|pal|rhi|workbench|editor|engine|scene|archive|mpak|mscene|"
        + "sche" + "ma|taxo" + "nomy|matu" + "rity)"
        r"[\s_-]*v\d+\b",
        re.IGNORECASE,
    ), re.compile(r"v\d")),
    ("versioned identifier suffix", re.compile(r"\b[A-Za-z][A-Za-z0-9]*_v\d+\b"), re.compile(r"_v\d")),
    ("devlog milestone label", re.compile(r"(?<![A-Za-z0-9_])pha" + r"se[\s_-]*[0-9]+[a-z]?(?![0-9A-Za-z_])", re.IGNORECASE), re.compile("pha" + "se")),
    ("devlog codename", re.compile(r"\bnext[\s-]gen\b|\bvan" + r"guard\b", re.IGNORECASE), re.compile(r"next[\s-]gen|van" + "guard")),
    ("marketing buzzword", re.compile(
        r"\b(?:pro" + r"be|evid" + r"ence)[\s-]+certi" + r"fied\b|"
        r"\b(?:world|produc" + r"tion|enter" + r"prise)[\s-]+(?:cl" + r"ass|gr" + r"ade)\b|"
        r"\bbat" + r"tle[\s-]+tes" + r"ted\b|\bzero[\s-]+compro" + r"mise\b",
        re.IGNORECASE,
    ), re.compile("certi" + "fied|cl" + "ass|gr" + "ade|tes" + "ted|compro" + "mise")),
    ("Rust ecosystem term (use Mojo package)", re.compile(r"\bcra" + r"te(?:s(?!\.io\b))?\b", re.IGNORECASE), re.compile("cra" + "te")),
)
OPAQUE_CODE_DIRS: frozenset[str] = frozenset({"packages", "modules", "runtime", "pal", "shaders", "scripts", "examples", "samples"})
OPAQUE_CODE_SUFFIXES: frozenset[str] = frozenset({".mojo", ".c", ".h", ".m", ".slang", ".py"})
OPAQUE_TRIGGER = re.compile("hel" + "per|ut" + "il|m" + "gr|mana" + "ger|mi" + "sc")
OPAQUE_PASCAL_RE = re.compile(
    r"\b[A-Za-z0-9_]*(?:Hel" + r"per|Hel" + r"pers|Ut" + r"il|Ut" + r"ils|M" + r"gr|Mana" + r"ger|Mi" + r"sc)(?![a-z])"
)
OPAQUE_DECL_RE = re.compile(
    r"\b(?:def|fn|struct|class|typedef|enum)\s+(?:[A-Za-z0-9_]*_)?(?:hel" + r"per|hel" + r"pers|ut" + r"il|ut" + r"ils|m" + r"gr|mana" + r"ger|mi" + r"sc)(?:_[A-Za-z0-9_]*)?\b"
)
OPAQUE_CALL_DECL_RE = re.compile(
    r"\b[a-z][a-z0-9_]*_(?:hel" + r"per|hel" + r"pers|ut" + r"il|ut" + r"ils|m" + r"gr|mana" + r"ger|mi" + r"sc)(?:_[a-z0-9_]+)?\s*\("
)
SAFE_USER_MOJO_DIRS: tuple[str, ...] = ("examples", "samples")
SAFE_USER_FORBIDDEN: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("untracked mutable origin", re.compile(r"\bMutUntracked" + r"Origin\b")),
    ("raw address pointer escape", re.compile(r"\bunsafe_from_" + r"address\b")),
)
# What the systems library of a project compiles. Packed for Windows, it links without the runtime behind these names.
WINDOWS_PACK_SOURCES: tuple[str, ...] = (
    "samples/*/systems/**/*.mojo", "examples/*/systems/**/*.mojo",
    "modules/gameplay/**/*.mojo", "modules/scene/**/*.mojo", "modules/sim_runtime/**/*.mojo",
)
WINDOWS_PACK_FORBIDDEN = re.compile(r"\b(?:List|Dict|String|tan)\b")
ECS_PUBLIC_API_FILES: tuple[str, ...] = (
    "packages/ecs/handle.mojo",
    "packages/ecs/views.mojo",
    "packages/ecs/api.mojo",
)
ECS_PUBLIC_SIG_FORBIDDEN: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("untracked mutable origin in public signature", re.compile(r"\bMutUntracked" + r"Origin\b")),
)
# Per-directory budgets for pointers created via unsafe_from_address. Lower with every site removed.
RAW_ADDRESS_BUDGETS: dict[str, int] = {
    "packages/animation": 7,
    "packages/behavior": 0,
    "packages/ecs": 44,
    "packages/foley": 0,
    "packages/hud": 0,
    "packages/input": 0,
    "packages/math": 0,
    "packages/nav": 0,
    "packages/net": 0,
    "packages/physics": 51,
    "packages/procgen": 0,
    "packages/sirius": 0,
    "packages/tween": 0,
    "packages/vfs": 2,
    "modules/anim_runtime": 7,
    "modules/audio": 13,
    "modules/gameplay": 0,
    "modules/hud_overlay": 2,
    "modules/renderer": 2,
    "modules/scene": 5,
    "modules/sim_runtime": 3,
    "runtime/abi": 5,
    "runtime/player": 3,
    "runtime/workbench": 14,
    "sdk": 38,
}
ECS_RAW_ADDRESS_BUDGET = RAW_ADDRESS_BUDGETS["packages/ecs"]
WORKBENCH_RAW_ADDRESS_BUDGET = RAW_ADDRESS_BUDGETS["runtime/workbench"]
# Known import cycles that predate the repo-wide graphlib check. Lower as cycles are broken; never raise.
IMPORT_CYCLE_ALLOWED: dict[str, int] = {}
RAW_ADDRESS_RE = re.compile(r"\bunsafe_from_" + r"address\b")
SAFE_API_TEST_FILES: tuple[str, ...] = ("tests/test_ecs_api.mojo",)
SAFE_API_TEST_FORBIDDEN: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("untracked mutable origin", re.compile(r"\bMutUntracked" + r"Origin\b")),
    ("raw address pointer escape", re.compile(r"\bunsafe_from_" + r"address\b")),
    ("raw pointer offset escape", re.compile(r"\bunsafe_" + r"offset\b")),
    ("raw pointer load escape", re.compile(r"\bunsafe_" + r"load\b")),
    ("raw pointer store escape", re.compile(r"\bunsafe_" + r"store\b")),
)
BENCH_SAFE_KERNEL_FILES: tuple[str, ...] = ("bench/malphas/bench_malphas_lib.mojo",)
BENCH_KERNEL_FORBIDDEN: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("untracked/any origin", re.compile(r"\b(?:Mut|Imm|Immut)(?:Untracked|Any)" + r"Origin\b")),
    ("raw pointer escape", re.compile(
        r"\b(?:Unsafe" + r"Pointer|unsafe_from_" + r"address|unsafe_" + r"offset|"
        r"unsafe_" + r"load|unsafe_" + r"store|unsafe_" + r"bitcast|unsafe_" + r"ptr)\b"
    )),
    ("built-in COMP_* shortcut", re.compile(
        r"\bCOMP_(?:TRANSFORM|VELOCITY|WORLD|RENDER|HIERARCHY|DATA|PREFAB|DISABLED)\b"
    )),
    ("built-in COL_* shortcut", re.compile(
        r"\bCOL_(?:LOCAL|VEL|WORLD|SCALE|YAW|PACKED_META|GPU_SLOT|DATA)[A-Z0-9_]*\b"
    )),
    ("internal slab bypass", re.compile(
        r"\bslab_(?:header|col_|mark_|ptrs_ptr|slot_|tile_|blob_|cold_|fma_|scale_|prefetch_)[A-Za-z0-9_]*\b"
    )),
    ("hardcoded engine benchmark kernel", re.compile(
        r"\b(?:system_integrate_velocity_parallel|renderer\.planner)\b"
    )),
)
ECS_FORBIDDEN_LEAK_RE = re.compile(
    r"\b(?:"
    + "cam_" + "yaw|cam_" + "pitch|cam_" + "dist|cam_" + "target_[A-Za-z0-9_]*|"
    + "sim_" + "running|sim_" + "time|"
    + "PREFAB_" + "MONOLITH|_animate_" + "demo_slabs|INTEGRATE_" + "DEMO|"
    + "active_gpu_" + "count|gpu_slot_" + "owners_ptr|synced_" + "entities_ptr|ecs_any_" + "editor_dirty"
    + r")\b"
)
MOJO_DEF_START_RE = re.compile(r"^\s*(?:def|fn)\s+")
NOMENCLATURE_SKIP_SUFFIXES: frozenset[str] = frozenset({
    ".pyc", ".pyo", ".spv", ".o", ".obj", ".so", ".dylib", ".dll", ".exe", ".png", ".ppm",
})

FREESTANDING_FORBIDDEN: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("Python interop import", re.compile(r"(?:^|\s)(?:from|import)\s+(?:std\.)?python\b")),
    ("Python runtime call", re.compile(r"\bPython\.(?:import_module|evaluate|add_to_path)\b")),
    ("OS stdlib import", re.compile(r"(?:^|\s)(?:from|import)\s+(?:std\.)?(?:os|pathlib|io|subprocess)\b")),
    ("Unmanaged FFI external_call", re.compile(r"\bexternal_call\b")),
    ("Mojo coroutine parallelize", re.compile(r"\bparallelize\b")),
    ("builtin open()", re.compile(r"(?<![\w.])(?<!def )open\(")),
)
FREESTANDING_TRIGGER = re.compile(
    r"(?:from|import)\s+(?:std\.)?(?:python|os|pathlib|io|subprocess)\b|Python\.|external_call|parallelize|open\("
)
ENGINE_CODE_DIRS: frozenset[str] = frozenset({"packages", "modules", "runtime", "pal"})
VERSIONED_STEM_RE = re.compile(r"_(?:v\d+|new|old)$")

IMPORT_FROM_RE = re.compile(r"^\s*from\s+(\.+[A-Za-z0-9_.]*|[A-Za-z_][A-Za-z0-9_.]*)\s+import\b")
IMPORT_PLAIN_RE = re.compile(r"^\s*import\s+(.+)$")
# `from workbench import state` and `from . import state` name the module after `import`.
WORKBENCH_PACKAGE_IMPORT_RE = re.compile(r"^\s*from\s+(?:workbench|\.)\s+import\s+(\([^)]*\)|.+)", re.MULTILINE)


@dataclass(frozen=True)
class FileSizeEntry:
    rel_path: str
    lines: int


METRICS_AREA_ORDER: dict[str, int] = {
    "packages": 0,
    "modules": 1,
    "runtime": 2,
    "pal": 3,
    "shaders": 4,
}


@dataclass(frozen=True)
class ModuleMetrics:
    module: str
    files: int
    total_lines: int
    code_lines: int

    @property
    def mean_lines_per_file(self) -> float:
        return self.total_lines / self.files if self.files else 0.0

    @property
    def code_density_pct(self) -> float:
        return (100.0 * self.code_lines / self.total_lines) if self.total_lines else 0.0

    def to_dict(self) -> dict[str, object]:
        return {
            "module": self.module,
            "files": self.files,
            "total_lines": self.total_lines,
            "code_lines": self.code_lines,
            "mean_lines_per_file": round(self.mean_lines_per_file, 1),
            "code_density_pct": round(self.code_density_pct, 1),
        }


# An unterminated literal ends with its line, an unterminated block at the end of the file.
_QUOTED = r""""(?:[^"\\\n]+|\\.)*+(?:["\n]|\\?\Z)|'(?:[^'\\\n]+|\\.)*+(?:['\n]|\\?\Z)"""
_TRIPLE = (
    r'''"""(?:[^"\\]+|\\.|"(?!""))*+(?:"""|\\?\Z)'''
    r"""|'''(?:[^'\\]+|\\.|'(?!''))*+(?:'''|\\?\Z)"""
)
_BLOCK_COMMENT = r"/\*.*?(?:\*/|\Z)"
MOJO_TOKEN_RE = re.compile(rf"#[^\n]*|{_TRIPLE}|{_QUOTED}", re.DOTALL)
C_TOKEN_RE = re.compile(rf"//[^\n]*|{_BLOCK_COMMENT}|{_QUOTED}", re.DOTALL)
NON_NEWLINE_RE = re.compile(r"[^\n]")


def _blank(match: re.Match[str]) -> str:
    return NON_NEWLINE_RE.sub(" ", match[0])


@functools.cache
def strip_mojo_comments_and_strings(text: str) -> str:
    """Replaces Mojo comments and string literals with spaces while preserving line numbers."""
    return MOJO_TOKEN_RE.sub(_blank, text)


def strip_c_comments_and_strings(text: str) -> str:
    """Replaces C/ObjC/Slang comments and string literals with spaces while preserving line numbers."""
    return C_TOKEN_RE.sub(_blank, text)


def fold_case(text: str) -> str:
    """Lowercases `text` and the three non-ASCII letters that re.IGNORECASE equates with `i` and `s`."""
    return text.replace("\u0130", "i").replace("\u0131", "i").replace("\u017f", "s").lower()


def collect_source_files(root: Path) -> tuple[list[Path], list[Path], list[Path]]:
    mojo_files: list[Path] = []
    for mroot in MOJO_SOURCE_ROOTS:
        d = root / mroot
        if d.is_dir():
            mojo_files.extend(sorted(d.rglob("*.mojo")))
    pal_dir = root / "pal"
    pal_files: list[Path] = []
    if pal_dir.is_dir():
        pal_files = sorted([*pal_dir.rglob("*.c"), *pal_dir.rglob("*.h"), *pal_dir.rglob("*.m")])
    sh_dir = root / "shaders"
    shader_files = sorted(sh_dir.rglob("*.slang")) if sh_dir.is_dir() else []
    return mojo_files, pal_files, shader_files


def check_file_sizes(
    root: Path,
    files: list[Path],
    warn_lines: int,
    max_lines: int,
) -> tuple[list[FileSizeEntry], list[FileSizeEntry], list[FileSizeEntry]]:
    entries: list[FileSizeEntry] = []
    warnings: list[FileSizeEntry] = []
    failures: list[FileSizeEntry] = []
    for path in files:
        count = len(path.read_text(encoding="utf-8").splitlines())
        entry = FileSizeEntry(path.relative_to(root).as_posix(), count)
        entries.append(entry)
        if count > max_lines:
            failures.append(entry)
        elif count > warn_lines:
            warnings.append(entry)
    entries.sort(key=lambda e: (-e.lines, e.rel_path))
    return entries, warnings, failures


def _mojo_root_for(root: Path, path: Path) -> Path:
    for mroot in MOJO_SOURCE_ROOTS:
        cand = root / mroot
        try:
            path.relative_to(cand)
            return cand
        except ValueError:
            pass
    return root


def source_layer(root: Path, path: Path) -> str:
    rel = path.relative_to(_mojo_root_for(root, path))
    if len(rel.parts) >= 2:
        return rel.parts[0]
    return rel.stem


def discover_engine_packages(root: Path) -> set[str]:
    # A root in the import path, as in `from modules.scene import X`, names no layer and is never allowed.
    pkgs = {*LAYER_ALLOWED_DEPS, *MOJO_SOURCE_ROOTS, "pal"}
    for mroot in MOJO_SOURCE_ROOTS:
        src_dir = root / mroot
        if src_dir.is_dir():
            for child in src_dir.iterdir():
                if child.is_dir() and not child.name.startswith("."):
                    pkgs.add(child.name)
                elif child.is_file() and child.suffix == ".mojo":
                    pkgs.add(child.stem)
    return pkgs


def resolve_import_top(root: Path, file_path: Path, mod: str) -> str:
    if not mod.startswith("."):
        return mod.split(".")[0]
    dots = len(mod) - len(mod.lstrip("."))
    rest = mod[dots:]
    src_root = _mojo_root_for(root, file_path)
    cur_dir = file_path.parent
    for _ in range(dots - 1):
        if cur_dir == src_root:
            break
        cur_dir = cur_dir.parent
    if cur_dir == src_root:
        return rest.split(".")[0] if rest else ""
    rel = cur_dir.relative_to(src_root)
    return rel.parts[0]


def _imports(path: Path) -> list[tuple[int, str]]:
    """Line and module of each import in a Mojo file."""
    found: list[tuple[int, str]] = []
    cleaned = strip_mojo_comments_and_strings(path.read_text(encoding="utf-8"))
    for lineno, line in enumerate(cleaned.splitlines(), start=1):
        if "import" not in line:
            continue
        if m_from := IMPORT_FROM_RE.match(line):
            found.append((lineno, m_from.group(1)))
        elif m_imp := IMPORT_PLAIN_RE.match(line):
            found += ((lineno, part.split()[0]) for part in m_imp.group(1).split(",") if part.strip())
    return found


def check_project_imports(root: Path) -> list[str]:
    """Keeps host code out of the projects in samples/ and examples/, as a project outside of the repository would be."""
    return [
        f"{path.relative_to(root).as_posix()}:{lineno}: a project cannot import '{mod}'"
        for dname in SAFE_USER_MOJO_DIRS for path in sorted((root / dname).rglob("*.mojo"))
        for lineno, mod in _imports(path) if mod.split(".")[0] in PROJECT_FORBIDDEN_DEPS
    ]


def check_windows_pack_sources(root: Path) -> list[str]:
    """Rejects heap types and `tan`, which only the link of a project packed for Windows would find."""
    return [
        f"{path.relative_to(root).as_posix()}:{lineno}: '{match[0]}' does not link in a project packed for Windows"
        for pattern in WINDOWS_PACK_SOURCES for path in sorted(root.glob(pattern))
        for lineno, line in enumerate(strip_mojo_comments_and_strings(path.read_text(encoding="utf-8")).splitlines(), start=1)
        if (match := WINDOWS_PACK_FORBIDDEN.search(line))
    ]


def check_import_layering(root: Path, mojo_files: list[Path]) -> tuple[list[str], list[str]]:
    engine_pkgs = discover_engine_packages(root)
    warnings: list[str] = []
    failures: list[str] = []

    for path in mojo_files:
        rel = path.relative_to(root).as_posix()
        layer = source_layer(root, path)
        allowed = LAYER_ALLOWED_DEPS.get(layer)
        if allowed is None:
            failures.append(f"{rel}: unregistered Mojo layer '{layer}' (add to LAYER_ALLOWED_DEPS)")

        for lineno, mod in _imports(path):
            top = resolve_import_top(root, path, mod)
            if not top or top not in engine_pkgs:
                continue
            if allowed is not None:
                if top not in allowed:
                    failures.append(
                        f"{rel}:{lineno}: layer '{layer}' forbids importing '{mod}' (package '{top}')"
                    )
            elif top in ("editor", "entry_editor", "entry_player"):
                failures.append(
                    f"{rel}:{lineno}: runtime layer '{layer}' forbids importing '{mod}'"
                )
    return warnings, failures


def _find_import_cycles(directory: Path, pkg: str) -> list[list[str]]:
    sources = {path.stem: path for path in sorted(directory.glob("*.mojo")) if path.name != "__init__.mojo"}
    if not sources:
        return []
    pkg_re = re.compile(rf"^\s*from\s+(?:{re.escape(pkg)}|\.)\s+import\s+(\([^)]*\)|.+)", re.MULTILINE)
    graph: dict[str, list[str]] = {}
    for name, path in sources.items():
        targets = [mod.lstrip(".").removeprefix(f"{pkg}.").split(".")[0] for _, mod in _imports(path)]
        cleaned = strip_mojo_comments_and_strings(path.read_text(encoding="utf-8"))
        for names in pkg_re.findall(cleaned):
            targets += (part.split()[0] for part in names.strip("()").split(",") if part.strip())
        graph[name] = sorted((sources.keys() & targets) - {name})
    cycles: list[list[str]] = []
    while True:
        try:
            TopologicalSorter(graph).prepare()
            return cycles
        except CycleError as error:
            cycle = list(reversed(error.args[1]))
            cycles.append(cycle)
            a, b = cycle[0], cycle[1]
            if b in graph.get(a, []):
                graph[a].remove(b)
            elif a in graph.get(b, []):
                graph[b].remove(a)
            else:
                return cycles


def check_import_cycles(root: Path, allowed: dict[str, int] = IMPORT_CYCLE_ALLOWED) -> list[str]:
    """Rejects import cycles inside every package, module and runtime root, allowing only grandfathered counts."""
    failures: list[str] = []
    for top in MOJO_SOURCE_ROOTS:
        base = root / top
        if not base.is_dir():
            continue
        for directory in sorted(p for p in base.iterdir() if p.is_dir()):
            rel = directory.relative_to(root).as_posix()
            cycles = _find_import_cycles(directory, directory.name)
            budget = allowed.get(rel, 0)
            if len(cycles) > budget:
                sample = " -> ".join(cycles[0])
                hint = "Move what they share to a leaf module"
                if rel == "runtime/workbench":
                    hint = "Move what they share to command_types or state_types"
                failures.append(f"{rel}: {len(cycles)} import cycle(s), budget {budget} ({sample}). {hint}")
            elif len(cycles) < budget:
                failures.append(
                    f"{rel}: {len(cycles)} import cycle(s), budget {budget}: lower IMPORT_CYCLE_ALLOWED[{rel!r}] to {len(cycles)}"
                )
    return failures


def check_workbench_import_cycles(root: Path) -> list[str]:
    """Rejects import cycles between the modules of runtime/workbench/, and prints one in import order."""
    directory = root / "runtime/workbench"
    if not directory.is_dir():
        return []
    cycles = _find_import_cycles(directory, "workbench")
    if not cycles:
        return []
    return [
        f"runtime/workbench: import cycle {' -> '.join(cycles[0])}. "
        "Move what they share to command_types or state_types"
    ]


def check_freestanding_core(root: Path, mojo_files: list[Path]) -> list[str]:
    failures: list[str] = []
    for path in mojo_files:
        rel = path.relative_to(root).as_posix()
        cleaned = strip_mojo_comments_and_strings(path.read_text(encoding="utf-8"))
        if not FREESTANDING_TRIGGER.search(cleaned):
            continue
        for lineno, line in enumerate(cleaned.splitlines(), start=1):
            for label, pattern in FREESTANDING_FORBIDDEN:
                if pattern.search(line):
                    failures.append(f"{rel}:{lineno}: freestanding violation ({label})")
    return failures


def _iter_mojo_sig_lines(cleaned: str) -> list[tuple[int, str]]:
    """Returns (lineno, signature_slice) entries for every Mojo def/fn header."""
    out: list[tuple[int, str]] = []
    in_sig = False
    depth = 0
    for lineno, line in enumerate(cleaned.splitlines(), start=1):
        if not in_sig:
            if not MOJO_DEF_START_RE.match(line):
                continue
            in_sig = True
            depth = 0
        end_idx: int | None = None
        for idx, ch in enumerate(line):
            if ch in "([":
                depth += 1
            elif ch in ")]":
                if depth > 0:
                    depth -= 1
            elif ch == ":" and depth == 0:
                end_idx = idx
                break
        if end_idx is not None:
            out.append((lineno, line[: end_idx + 1]))
            in_sig = False
            depth = 0
        else:
            out.append((lineno, line))
    return out


def check_safe_user_boundaries(root: Path) -> tuple[int, list[str]]:
    mojo_files: list[Path] = []
    for dname in SAFE_USER_MOJO_DIRS:
        base = root / dname
        if base.is_dir():
            mojo_files.extend(sorted(base.rglob("*.mojo")))
    failures: list[str] = []
    checked = 0
    for path in mojo_files:
        checked += 1
        rel = path.relative_to(root).as_posix()
        cleaned = strip_mojo_comments_and_strings(path.read_text(encoding="utf-8"))
        for lineno, line in enumerate(cleaned.splitlines(), start=1):
            for label, pattern in SAFE_USER_FORBIDDEN:
                if pattern.search(line):
                    failures.append(f"{rel}:{lineno}: safe user boundary violation ({label})")

    for rel in ECS_PUBLIC_API_FILES:
        path = root / rel
        if not path.is_file():
            continue
        checked += 1
        cleaned = strip_mojo_comments_and_strings(path.read_text(encoding="utf-8"))
        for lineno, sig_chunk in _iter_mojo_sig_lines(cleaned):
            for label, pattern in ECS_PUBLIC_SIG_FORBIDDEN:
                if pattern.search(sig_chunk):
                    failures.append(f"{rel}:{lineno}: public ECS API violation ({label})")

    for rel in SAFE_API_TEST_FILES:
        path = root / rel
        if not path.is_file():
            continue
        checked += 1
        cleaned = strip_mojo_comments_and_strings(path.read_text(encoding="utf-8"))
        for lineno, line in enumerate(cleaned.splitlines(), start=1):
            for label, pattern in SAFE_API_TEST_FORBIDDEN:
                if pattern.search(line):
                    failures.append(f"{rel}:{lineno}: safe API test violation ({label})")

    for rel in BENCH_SAFE_KERNEL_FILES:
        path = root / rel
        if not path.is_file():
            continue
        checked += 1
        cleaned = strip_mojo_comments_and_strings(path.read_text(encoding="utf-8"))
        for lineno, line in enumerate(cleaned.splitlines(), start=1):
            for label, pattern in BENCH_KERNEL_FORBIDDEN:
                match = pattern.search(line)
                if match:
                    failures.append(f"{rel}:{lineno}: benchmark anti-smoke violation ({label}: '{match.group(0)}')")

    ecs_dir = root / "packages" / "ecs"
    if ecs_dir.is_dir():
        for path in sorted(ecs_dir.rglob("*.mojo")):
            checked += 1
            rel = path.relative_to(root).as_posix()
            cleaned = strip_mojo_comments_and_strings(path.read_text(encoding="utf-8"))
            for lineno, line in enumerate(cleaned.splitlines(), start=1):
                match = ECS_FORBIDDEN_LEAK_RE.search(line)
                if match:
                    failures.append(f"{rel}:{lineno}: pure ECS violation (engine/demo identifier '{match.group(0)}')")

    return checked, failures


def _check_raw_addresses(root: Path, scope: str, constant: str, budget: int, accessors: str) -> list[str]:
    """Holds the number of raw-address pointers in `scope` at `budget`, which only goes down."""
    sources = sorted((root / scope).rglob("*.mojo"))
    count = sum(
        len(RAW_ADDRESS_RE.findall(strip_mojo_comments_and_strings(path.read_text(encoding="utf-8")))) for path in sources
    )
    if not sources or count == budget:
        return []
    advice = (
        f"derive the pointer from a typed accessor such as {accessors}" if count > budget else f"lower {constant} to {count}"
    )
    return [f"{scope}: {count} pointers made from a raw address, budget {budget}: {advice}"]


def check_raw_address_budgets(root: Path, budgets: dict[str, int] = RAW_ADDRESS_BUDGETS) -> list[str]:
    """Enforces per-directory unsafe_from_address budgets across packages/, modules/, runtime/ and sdk/."""
    scopes: list[str] = []
    for top in MOJO_SOURCE_ROOTS:
        base = root / top
        if base.is_dir():
            scopes.extend(sorted(p.relative_to(root).as_posix() for p in base.iterdir() if p.is_dir()))
    if (root / "sdk").is_dir():
        scopes.append("sdk")
    failures: list[str] = []
    for scope in scopes:
        budget = budgets.get(scope, 0)
        failures.extend(
            _check_raw_addresses(
                root, scope, f"RAW_ADDRESS_BUDGETS[{scope!r}]", budget, "a typed accessor or Span/Pointer",
            )
        )
    return failures


def check_ecs_raw_addresses(root: Path, budget: int = ECS_RAW_ADDRESS_BUDGET) -> list[str]:
    return _check_raw_addresses(
        root, "packages/ecs", "ECS_RAW_ADDRESS_BUDGET", budget, "slab_header, RowSite or RelationStore.edges",
    )


def check_workbench_raw_addresses(root: Path, budget: int = WORKBENCH_RAW_ADDRESS_BUDGET) -> list[str]:
    return _check_raw_addresses(
        root, "runtime/workbench", "WORKBENCH_RAW_ADDRESS_BUDGET", budget, "LabelText, text_span, FrameState.io_table or free_pages",
    )


def check_clean_nomenclature(root: Path) -> tuple[int, list[str]]:
    files: list[Path] = []
    for dname in NOMENCLATURE_DIRS:
        base = root / dname
        if not base.is_dir():
            continue
        for p in sorted(base.rglob("*")):
            if not p.is_file():
                continue
            if "__pycache__" in p.parts or p.suffix.lower() in NOMENCLATURE_SKIP_SUFFIXES:
                continue
            files.append(p)
    for fname in NOMENCLATURE_ROOT_FILES:
        p = root / fname
        if p.is_file():
            files.append(p)

    failures: list[str] = []
    for path in files:
        rel = path.relative_to(root).as_posix()
        try:
            text = path.read_text(encoding="utf-8")
        except UnicodeDecodeError:
            continue
        top = rel.split("/", 1)[0]
        versioned = top in VERSIONING_DIRS or rel in NOMENCLATURE_ROOT_FILES
        if versioned and VERSIONED_STEM_RE.search(path.stem):
            failures.append(f"{rel}: versioned file name")
        if top in ENGINE_CODE_DIRS and path.suffix == ".py":
            failures.append(f"{rel}: Python source in engine code")
        folded = fold_case(text)
        legacy_gi = LEGACY_GI_TRIGGER.search(folded)
        rules = [rule for rule in VERSIONING_RULES if versioned and rule[2].search(folded)]
        lines = zip(text.splitlines(), folded.splitlines()) if legacy_gi or rules else ()
        for lineno, (line, folded_line) in enumerate(lines, start=1):
            if legacy_gi and LEGACY_GI_RE.search(line):
                failures.append(f"{rel}:{lineno}: legacy or misspelled GI name (use 'Sirius')")
            for label, pattern, trigger in rules:
                match = trigger.search(folded_line) and pattern.search(line)
                if match:
                    failures.append(f"{rel}:{lineno}: {label} '{match.group(0)}'")
        suffix = path.suffix.lower()
        if top in OPAQUE_CODE_DIRS and suffix in OPAQUE_CODE_SUFFIXES and OPAQUE_TRIGGER.search(folded):
            code_only = (
                strip_mojo_comments_and_strings(text)
                if suffix in {".mojo", ".py"}
                else strip_c_comments_and_strings(text)
            )
            for lineno, line in enumerate(code_only.splitlines(), start=1):
                for pattern in (OPAQUE_PASCAL_RE, OPAQUE_DECL_RE, OPAQUE_CALL_DECL_RE):
                    match = pattern.search(line)
                    if match:
                        failures.append(f"{rel}:{lineno}: opaque symbol name '{match.group(0).strip()}'")
                        break
    return len(files), failures


def module_area(root: Path, path: Path) -> str:
    rel = path.relative_to(root)
    if not rel.parts:
        return ""
    top = rel.parts[0]
    if top in MOJO_SOURCE_ROOTS and len(rel.parts) >= 3:
        return f"{top}/{rel.parts[1]}"
    return top


ESCAPE_RE = re.compile(r"\\(.)", re.DOTALL)


def _keep_code(text: str, token_re: re.Pattern[str]) -> str:
    """Drops comments and docstrings and keeps each line of a literal that has something besides blanks."""
    out: list[str] = []
    line = ""  # What `out` holds of the current line
    pos = 0
    for match in token_re.finditer(text):
        token = match[0]
        code = text[pos:match.start()]
        pos = match.end()
        line = (line + code).rpartition("\n")[2]
        if token.startswith("/*"):
            kept = "\n" * token.count("\n")
        elif token.startswith(("#", "//")):
            kept = ""
        elif token.startswith(('"""', "'''")) and token_re is MOJO_TOKEN_RE:
            kept = ESCAPE_RE.sub(lambda esc: "\n" if esc[1] == "\n" else "", token) if line.strip(" \t\r") else ""
        else:
            kept = ESCAPE_RE.sub(lambda esc: "\n" if esc[1] == "\n" else "x", token)
        line = (line + kept).rpartition("\n")[2]
        out += (code, kept)
    return "".join(out) + text[pos:]


def count_code_lines(text: str, suffix: str) -> tuple[int, int]:
    """Returns (total_lines, code_lines) for a source file."""
    normalized = text.replace("\r\n", "\n").replace("\r", "\n")
    total_lines = len(normalized.splitlines())
    if total_lines == 0:
        return 0, 0
    kept = _keep_code(normalized, MOJO_TOKEN_RE if suffix.lower() == ".mojo" else C_TOKEN_RE)
    return total_lines, sum(1 for line in kept.split("\n") if line.strip(" \t\r"))


def collect_code_metrics(
    root: Path,
    files: list[Path],
) -> tuple[list[ModuleMetrics], ModuleMetrics]:
    """Aggregates file count, total lines, and code lines per module/area."""
    buckets: dict[str, list[int]] = {}
    for path in files:
        area = module_area(root, path)
        total, code = count_code_lines(path.read_text(encoding="utf-8"), path.suffix)
        acc = buckets.get(area)
        if acc is None:
            buckets[area] = [1, total, code]
        else:
            acc[0] += 1
            acc[1] += total
            acc[2] += code

    ordered = sorted(
        buckets.items(),
        key=lambda item: (METRICS_AREA_ORDER.get(item[0].split("/", 1)[0], 99), item[0]),
    )
    modules = [
        ModuleMetrics(module=name, files=counts[0], total_lines=counts[1], code_lines=counts[2])
        for name, counts in ordered
    ]
    totals = ModuleMetrics(
        module="TOTAL",
        files=sum(m.files for m in modules),
        total_lines=sum(m.total_lines for m in modules),
        code_lines=sum(m.code_lines for m in modules),
    )
    return modules, totals


def build_metrics_payload(
    modules: list[ModuleMetrics],
    totals: ModuleMetrics,
) -> dict[str, object]:
    totals_dict = totals.to_dict()
    totals_dict.pop("module", None)
    return {
        "modules": [m.to_dict() for m in modules],
        "totals": totals_dict,
    }


def format_metrics_table(modules: list[ModuleMetrics], totals: ModuleMetrics) -> str:
    name_width = max([len("Module"), *(len(m.module) for m in modules)])
    header = (
        f"  {'Module':<{name_width}}  {'Files':>5}  {'Total':>7}  {'Code':>7}  "
        f"{'Mean/File':>9}  {'Density':>7}"
    )
    divider = "  " + "-" * (len(header) - 2)
    rows = [header]
    for m in modules:
        rows.append(
            f"  {m.module:<{name_width}}  {m.files:5d}  {m.total_lines:7d}  {m.code_lines:7d}  "
            f"{m.mean_lines_per_file:9.1f}  {m.code_density_pct:6.1f}%"
        )
    rows.append(divider)
    rows.append(
        f"  {'TOTAL':<{name_width}}  {totals.files:5d}  {totals.total_lines:7d}  {totals.code_lines:7d}  "
        f"{totals.mean_lines_per_file:9.1f}  {totals.code_density_pct:6.1f}%"
    )
    return "\n".join(rows)


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Static hygiene gate: file-size budgets, import layering, freestanding core, doc links, nomenclature, and code metrics."
    )
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root directory")
    parser.add_argument("--warn-lines", type=int, default=800, help="Soft line-count warning threshold (default: 800)")
    parser.add_argument("--max-lines", type=int, default=850, help="Hard line-count failure cap (default: 850)")
    parser.add_argument(
        "--metrics-json",
        type=Path,
        default=None,
        help="Optional output path for machine-readable code line & density metrics JSON",
    )
    args = parser.parse_args()

    root = args.root.resolve()
    mojo_files, pal_files, shader_files = collect_source_files(root)
    all_src_files = [*mojo_files, *pal_files, *shader_files]

    size_entries, size_warns, size_fails = check_file_sizes(
        root, all_src_files, args.warn_lines, args.max_lines
    )
    layer_warns, layer_fails = check_import_layering(root, mojo_files)
    layer_fails += check_project_imports(root) + check_import_cycles(root)
    freestanding_fails = check_freestanding_core(root, mojo_files)
    boundary_checked, boundary_fails = check_safe_user_boundaries(root)
    boundary_fails += check_raw_address_budgets(root) + check_windows_pack_sources(root)
    links_checked, link_fails = check_docs(root)
    nomen_checked, nomen_fails = check_clean_nomenclature(root)
    module_metrics, total_metrics = collect_code_metrics(root, all_src_files)

    print(f"=== [1/6] File-Size Budget (warn > {args.warn_lines}, fail > {args.max_lines}) ===")
    print(f"Scanned {len(mojo_files)} Mojo files (packages/modules/runtime), {len(pal_files)} C11 files in pal/, and {len(shader_files)} Slang shaders in shaders/.")
    print("Top 10 largest source files:")
    for rank, entry in enumerate(size_entries[:10], start=1):
        status = "FAIL" if entry.lines > args.max_lines else ("WARN" if entry.lines > args.warn_lines else "OK")
        print(f"  {rank:2d}. {entry.lines:5d} lines  [{status:4s}]  {entry.rel_path}")
    if len(size_fails) > 10:
        for entry in size_fails[10:]:
            print(f"      {entry.lines:5d} lines  [FAIL]  {entry.rel_path}")

    print("\n=== [2/6] Strict Unidirectional Import Layering (packages/ -> modules/ -> runtime/) ===")
    for w in layer_warns:
        print(f"  WARN: {w}")
    if layer_fails:
        for f in layer_fails:
            print(f"  FAIL: {f}")
    else:
        print(f"  OK: 0 layering violations across {len(mojo_files)} Mojo modules.")

    print("\n=== [3/6] Freestanding Core, ECS Purity & Safe Boundary Checks ===")
    if freestanding_fails or boundary_fails:
        for f in (*freestanding_fails, *boundary_fails):
            print(f"  FAIL: {f}")
    else:
        print(
            f"  OK: 0 freestanding violations across {len(mojo_files)} Mojo modules; "
            f"0 boundary/ECS-purity violations across {boundary_checked} checked files."
        )

    print("\n=== [4/6] Documentation Links, Anchors and Pixi Examples ===")
    if link_fails:
        for f in link_fails:
            print(f"  FAIL: {f}")
    else:
        print(f"  OK: all {links_checked} local links and Pixi commands checked.")

    print("\n=== [5/6] Clean Nomenclature Gate (Sirius Naming, No Internal Versions or Devlog Labels) ===")
    if nomen_fails:
        for f in nomen_fails:
            print(f"  FAIL: {f}")
    else:
        print(f"  OK: 0 nomenclature or versioning hits across {nomen_checked} scanned files.")

    print("\n=== [6/6] Code Line & Density Metrics (Non-Blocking) ===")
    print(format_metrics_table(module_metrics, total_metrics))
    if args.metrics_json is not None:
        args.metrics_json.parent.mkdir(parents=True, exist_ok=True)
        args.metrics_json.write_text(
            json.dumps(build_metrics_payload(module_metrics, total_metrics), indent=2) + "\n",
            encoding="utf-8",
        )
        print(f"  Wrote metrics JSON: {args.metrics_json}")

    total_fails = (
        len(size_fails)
        + len(layer_fails)
        + len(freestanding_fails)
        + len(boundary_fails)
        + len(link_fails)
        + len(nomen_fails)
    )
    total_warns = len(size_warns) + len(layer_warns)
    print(
        f"\n{'PASS' if total_fails == 0 else 'FAIL'} HYGIENE GATE | "
        f"size_fails={len(size_fails)} size_warns={len(size_warns)} "
        f"layer_fails={len(layer_fails)} freestanding_fails={len(freestanding_fails)} "
        f"boundary_fails={len(boundary_fails)} link_fails={len(link_fails)} "
        f"nomenclature_fails={len(nomen_fails)} warnings={total_warns}"
    )
    return 0 if total_fails == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
