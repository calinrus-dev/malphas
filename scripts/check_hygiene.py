#!/usr/bin/env python3
"""Standalone stdlib-only static architecture & hygiene gate for Malphas Engine."""

from __future__ import annotations

import argparse
import re
import sys
from dataclasses import dataclass
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

MOJO_SOURCE_ROOTS: tuple[str, ...] = ("packages", "modules", "runtime")

# Strict unidirectional dependency graph across packages/, modules/, and runtime/.
# std.* imports (except forbidden freestanding modules) are handled separately.
LAYER_ALLOWED_DEPS: dict[str, frozenset[str]] = {
    # packages/ (Layer 0 & Layer 1 — zero ABI, zero modules, zero runtime)
    "math": frozenset({"math"}),
    "vfs": frozenset({"vfs"}),
    "input": frozenset({"input"}),
    "render_graph": frozenset({"render_graph"}),
    "ui": frozenset({"ui"}),
    "phx_audio": frozenset({"phx_audio"}),
    "ecs": frozenset({"math", "ecs"}),
    "sirius": frozenset({"math", "sirius"}),
    "physics": frozenset({"math", "physics"}),
    "animation": frozenset({"math", "animation"}),
    # runtime/abi (Host binary ABI mirror)
    "abi": frozenset({"abi"}),
    # modules/ (Opt-in engine modules — zero workbench dependency)
    "scene": frozenset({"math", "ecs", "scene"}),
    "audio": frozenset({"abi", "math", "phx_audio", "audio"}),
    "renderer": frozenset({"abi", "math", "ecs", "sirius", "render_graph", "scene", "renderer"}),
    "anim_runtime": frozenset({"abi", "math", "ecs", "animation", "scene", "anim_runtime"}),
    # runtime/player & runtime/workbench
    "player": frozenset({"abi", "math", "ecs", "vfs", "input", "audio", "phx_audio", "physics", "animation", "render_graph", "ui", "sirius", "scene", "renderer", "anim_runtime", "player"}),
    "workbench": frozenset({"abi", "math", "ecs", "vfs", "input", "audio", "phx_audio", "physics", "animation", "render_graph", "ui", "sirius", "scene", "renderer", "anim_runtime", "workbench"}),
}

# Tokens are split so this file never matches its own rules.
LEGACY_GI_RE = re.compile("sol" + "ari|ser" + "ius", re.IGNORECASE)
NOMENCLATURE_DIRS: tuple[str, ...] = ("packages", "modules", "runtime", "sdk", "pal", "shaders", "scripts", "docs", "tests", ".github")
NOMENCLATURE_ROOT_FILES: tuple[str, ...] = (
    "AGENTS.md", "CONTRIBUTING.md", "README.md", "bench/README.md", "bench/RESULTS.md", "bench/run_all.py",
)
# No-versioning rules apply everywhere except .github/. External versions such as
# `Vulkan 1.3`, `SPIR-V 1.5`, `Mojo 1.2`, `glTF 2.0`, `Flecs v4.2.0`, and `Bevy 0.20.1`
# never match because each rule requires an engine subsystem prefix or a devlog label.
VERSIONING_DIRS: tuple[str, ...] = ("packages", "modules", "runtime", "sdk", "pal", "shaders", "scripts", "docs", "tests")
VERSIONING_RULES: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("internal version label", re.compile(
        r"\b(?:malphas|ecs|snapshot|planar|sirius|rcpg|ui|vfs|pal|rhi|workbench|editor|engine|scene|archive|mpak|mscene)"
        r"[\s_-]*v\d+\b",
        re.IGNORECASE,
    )),
    ("versioned identifier suffix", re.compile(r"\b[A-Za-z][A-Za-z0-9]*_v\d+\b")),
    ("devlog milestone label", re.compile(r"(?<![A-Za-z])pha" + r"se[\s_-]*(?:0|1[a-c])(?![0-9A-Za-z])", re.IGNORECASE)),
    ("devlog codename", re.compile(r"\bnext[\s-]gen\b|\bvan" + r"guard\b", re.IGNORECASE)),
    ("Rust ecosystem term (use Mojo package)", re.compile(r"\bcra" + r"te(?:s(?!\.io\b))?\b", re.IGNORECASE)),
)
NOMENCLATURE_SKIP_SUFFIXES: frozenset[str] = frozenset({
    ".pyc", ".pyo", ".spv", ".o", ".obj", ".so", ".dylib", ".dll", ".exe", ".png", ".ppm",
})

FREESTANDING_FORBIDDEN: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("Python interop import", re.compile(r"(?:^|\s)(?:from|import)\s+(?:std\.)?python\b")),
    ("Python runtime call", re.compile(r"\bPython\.(?:import_module|evaluate|add_to_path)\b")),
    ("OS stdlib import", re.compile(r"(?:^|\s)(?:from|import)\s+(?:std\.)?(?:os|pathlib|io|subprocess)\b")),
    ("Unmanaged FFI external_call", re.compile(r"\bexternal_call\b")),
    ("Mojo coroutine parallelize", re.compile(r"\bparallelize\b")),
)

IMPORT_FROM_RE = re.compile(r"^\s*from\s+(\.+[A-Za-z0-9_.]*|[A-Za-z_][A-Za-z0-9_.]*)\s+import\b")
IMPORT_PLAIN_RE = re.compile(r"^\s*import\s+(.+)$")
MD_LINK_RE = re.compile(r"!?\[[^\]]*\]\(([^)]+)\)")
INLINE_CODE_RE = re.compile(r"`[^`]*`")


@dataclass(frozen=True)
class FileSizeEntry:
    rel_path: str
    lines: int


def strip_mojo_comments_and_strings(text: str) -> str:
    """Replaces Mojo comments and string literals with spaces while preserving line numbers."""
    out: list[str] = []
    n = len(text)
    i = 0
    while i < n:
        ch = text[i]
        if ch == "#":
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if text[i : i + 3] in ('"""', "'''"):
            quote = text[i : i + 3]
            out.append("   ")
            i += 3
            while i < n:
                if text[i : i + 3] == quote:
                    out.append("   ")
                    i += 3
                    break
                if text[i] == "\\" and i + 1 < n:
                    out.append(" ")
                    out.append("\n" if text[i + 1] == "\n" else " ")
                    i += 2
                    continue
                out.append("\n" if text[i] == "\n" else " ")
                i += 1
            continue
        if ch in ('"', "'"):
            quote = ch
            out.append(" ")
            i += 1
            while i < n:
                c = text[i]
                if c == "\\" and i + 1 < n:
                    out.append(" ")
                    out.append("\n" if text[i + 1] == "\n" else " ")
                    i += 2
                    continue
                if c == quote:
                    out.append(" ")
                    i += 1
                    break
                if c == "\n":
                    out.append("\n")
                    i += 1
                    break
                out.append(" ")
                i += 1
            continue
        out.append(ch)
        i += 1
    return "".join(out)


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
    pkgs = set(LAYER_ALLOWED_DEPS.keys())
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


def check_import_layering(root: Path, mojo_files: list[Path]) -> tuple[list[str], list[str]]:
    engine_pkgs = discover_engine_packages(root)
    warnings: list[str] = []
    failures: list[str] = []

    for path in mojo_files:
        rel = path.relative_to(root).as_posix()
        layer = source_layer(root, path)
        allowed = LAYER_ALLOWED_DEPS.get(layer)
        if allowed is None:
            warnings.append(f"{rel}: unregistered Mojo layer '{layer}' (add to LAYER_ALLOWED_DEPS)")

        cleaned = strip_mojo_comments_and_strings(path.read_text(encoding="utf-8"))
        for lineno, line in enumerate(cleaned.splitlines(), start=1):
            imported_mods: list[str] = []
            m_from = IMPORT_FROM_RE.match(line)
            if m_from:
                imported_mods.append(m_from.group(1))
            else:
                m_imp = IMPORT_PLAIN_RE.match(line)
                if m_imp:
                    for part in m_imp.group(1).split(","):
                        tok = part.strip().split()
                        if tok:
                            imported_mods.append(tok[0])

            for mod in imported_mods:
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


def check_freestanding_core(root: Path, mojo_files: list[Path]) -> list[str]:
    failures: list[str] = []
    for path in mojo_files:
        rel = path.relative_to(root).as_posix()
        cleaned = strip_mojo_comments_and_strings(path.read_text(encoding="utf-8"))
        for lineno, line in enumerate(cleaned.splitlines(), start=1):
            for label, pattern in FREESTANDING_FORBIDDEN:
                if pattern.search(line):
                    failures.append(f"{rel}:{lineno}: freestanding violation ({label})")
    return failures


def extract_markdown_links(md_path: Path) -> list[tuple[int, str]]:
    links: list[tuple[int, str]] = []
    in_fence = False
    fence_marker = ""
    for lineno, raw_line in enumerate(md_path.read_text(encoding="utf-8").splitlines(), start=1):
        stripped = raw_line.lstrip()
        if not in_fence:
            if stripped.startswith("```") or stripped.startswith("~~~"):
                fence_marker = stripped[:3]
                in_fence = True
                continue
        else:
            if stripped.startswith(fence_marker):
                in_fence = False
                fence_marker = ""
            continue

        line_no_code = INLINE_CODE_RE.sub("", raw_line)
        for match in MD_LINK_RE.finditer(line_no_code):
            raw_target = match.group(1).strip()
            if not raw_target:
                continue
            # Strip optional markdown link title: path "title"
            if raw_target.startswith("<") and ">" in raw_target:
                target = raw_target[1 : raw_target.index(">")].strip()
            else:
                target = raw_target.split()[0].strip()
            links.append((lineno, target))
    return links


def check_markdown_links(root: Path) -> tuple[int, list[str]]:
    md_files: list[Path] = []
    for name in ("README.md", "CONTRIBUTING.md", "AGENTS.md"):
        p = root / name
        if p.is_file():
            md_files.append(p)
    docs_dir = root / "docs"
    if docs_dir.is_dir():
        md_files.extend(sorted(docs_dir.glob("*.md")))

    checked = 0
    failures: list[str] = []
    for md_path in md_files:
        rel_md = md_path.relative_to(root).as_posix()
        for lineno, target in extract_markdown_links(md_path):
            if target.startswith(("http://", "https://", "mailto:", "ftp://", "data:", "#")):
                continue
            path_part = target.split("#", 1)[0].split("?", 1)[0]
            if not path_part:
                continue
            checked += 1
            resolved = (md_path.parent / path_part).resolve()
            if not resolved.exists():
                failures.append(f"{rel_md}:{lineno}: broken local link -> '{target}'")
    return checked, failures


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
        versioned = rel.split("/", 1)[0] in VERSIONING_DIRS or rel in NOMENCLATURE_ROOT_FILES
        for lineno, line in enumerate(text.splitlines(), start=1):
            if LEGACY_GI_RE.search(line):
                failures.append(f"{rel}:{lineno}: legacy or misspelled GI name (use 'Sirius')")
            if not versioned:
                continue
            for label, pattern in VERSIONING_RULES:
                match = pattern.search(line)
                if match:
                    failures.append(f"{rel}:{lineno}: {label} '{match.group(0)}'")
    return len(files), failures


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Static hygiene gate: file-size budgets, import layering, freestanding core, doc links, and nomenclature."
    )
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root directory")
    parser.add_argument("--warn-lines", type=int, default=800, help="Soft line-count warning threshold (default: 800)")
    parser.add_argument("--max-lines", type=int, default=850, help="Hard line-count failure cap (default: 850)")
    args = parser.parse_args()

    root = args.root.resolve()
    mojo_files, pal_files, shader_files = collect_source_files(root)
    all_src_files = [*mojo_files, *pal_files, *shader_files]

    size_entries, size_warns, size_fails = check_file_sizes(
        root, all_src_files, args.warn_lines, args.max_lines
    )
    layer_warns, layer_fails = check_import_layering(root, mojo_files)
    freestanding_fails = check_freestanding_core(root, mojo_files)
    links_checked, link_fails = check_markdown_links(root)
    nomen_checked, nomen_fails = check_clean_nomenclature(root)

    print(f"=== [1/5] File-Size Budget (warn > {args.warn_lines}, fail > {args.max_lines}) ===")
    print(f"Scanned {len(mojo_files)} Mojo files (packages/modules/runtime), {len(pal_files)} C11 files in pal/, and {len(shader_files)} Slang shaders in shaders/.")
    print("Top 10 largest source files:")
    for rank, entry in enumerate(size_entries[:10], start=1):
        status = "FAIL" if entry.lines > args.max_lines else ("WARN" if entry.lines > args.warn_lines else "OK")
        print(f"  {rank:2d}. {entry.lines:5d} lines  [{status:4s}]  {entry.rel_path}")
    if len(size_fails) > 10:
        for entry in size_fails[10:]:
            print(f"      {entry.lines:5d} lines  [FAIL]  {entry.rel_path}")

    print("\n=== [2/5] Strict Unidirectional Import Layering (packages/ -> modules/ -> runtime/) ===")
    for w in layer_warns:
        print(f"  WARN: {w}")
    if layer_fails:
        for f in layer_fails:
            print(f"  FAIL: {f}")
    else:
        print(f"  OK: 0 layering violations across {len(mojo_files)} Mojo modules.")

    print("\n=== [3/5] Freestanding Core Checks (packages/, modules/, runtime/) ===")
    if freestanding_fails:
        for f in freestanding_fails:
            print(f"  FAIL: {f}")
    else:
        print(f"  OK: 0 Python/OS/parallelize violations across {len(mojo_files)} Mojo modules.")

    print("\n=== [4/5] Local Markdown Links (README.md, CONTRIBUTING.md, AGENTS.md, docs/*.md) ===")
    if link_fails:
        for f in link_fails:
            print(f"  FAIL: {f}")
    else:
        print(f"  OK: all {links_checked} local links resolve cleanly.")

    print("\n=== [5/5] Clean Nomenclature Gate (Sirius Naming, No Internal Versions or Devlog Labels) ===")
    if nomen_fails:
        for f in nomen_fails:
            print(f"  FAIL: {f}")
    else:
        print(f"  OK: 0 nomenclature or versioning hits across {nomen_checked} scanned files.")

    total_fails = (
        len(size_fails)
        + len(layer_fails)
        + len(freestanding_fails)
        + len(link_fails)
        + len(nomen_fails)
    )
    total_warns = len(size_warns) + len(layer_warns)
    print(
        f"\n{'PASS' if total_fails == 0 else 'FAIL'} HYGIENE GATE | "
        f"size_fails={len(size_fails)} size_warns={len(size_warns)} "
        f"layer_fails={len(layer_fails)} freestanding_fails={len(freestanding_fails)} "
        f"link_fails={len(link_fails)} nomenclature_fails={len(nomen_fails)} warnings={total_warns}"
    )
    return 0 if total_fails == 0 else 1


if __name__ == "__main__":
    raise SystemExit(main())
