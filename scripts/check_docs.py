#!/usr/bin/env python3
"""Check repository Markdown links, heading anchors and Pixi examples offline."""

import argparse
import ast
import html
import re
import shlex
import shutil
import sys
import tomllib
from pathlib import Path
from urllib.parse import unquote

# Single-line inline links, images and reference definitions used in the guides.
LINK = re.compile(
    r"(?:^ {0,3}\[[^\]]+\]:\s+|(?<!\\)\[[^\]]*\]\(\s*)"
    r"(?:<([^>]+)>|((?:[^\s()\\]|\\.|\([^()]*\))+))"
)
FRAGMENTS = "docs/changelog.d"
FRAGMENT_NAME = re.compile(r"[a-z0-9-]+\.(?:added|changed|deprecated|removed|fixed|security)\.md")
CODE = re.compile(r"(?<![\\`])(`+)(?!`)(.*?)\1(?!`)")
FENCE = re.compile(r"^\s*(`{3,}|~{3,})(.*)$")
SHELL = {"sh", "bash", "shell", "console", "zsh", "powershell", "pwsh"}
# These tools can be present in Pixi or on another target but absent on a CI host.
TOOLS = {"bash", "sh", "mojo", "python", "python3", "clang", "cc",
         "rustc", "slangc", "spirv-opt", "spirv-val"}
# History and historical check logs are excluded from live-truth DOCS-001 checks.
DOCS_TRUTH_EXCLUDED = frozenset({"CHANGELOG.md", "docs/MIGRATION.md"})
REPO_PATH_PREFIXES = (
    "packages/", "modules/", "runtime/", "pal/", "shaders/", "scripts/", "tests/",
    "samples/", "examples/", "docs/", "sdk/", "bench/", "assets/", ".github/",
)
GENERATED_PATH_PREFIXES = ("bench/.cache/", "bench/build/", "assets/shaders/")
PKG_COUNT_RE = re.compile(
    r"`?(\d+)(?:/\1)?`?\s+(?:standalone\s+(?:\.mojoc\s+|Mojo\s+(?:[\d.]+\s+)?)?|isolated\s+(?:Mojo\s+)?)packages\b"
    r"|Standalone Packages\s*\((\d+)"
    r"|\bAll\s+(\d+)\s+packages\b",
    re.IGNORECASE,
)
IO_TABLE_SIZE_RE = re.compile(r"\b(\d+)(?:-byte|\s*B)\s+(?:I/O|IO)\s+table\b", re.IGNORECASE)
ABI_STRUCT_SIZE_RE = re.compile(r"`(Malphas\w+)`\s*\((\d+)\s*(?:B|bytes?)\)")
MCP_COUNT_RE = re.compile(r"\b(\d+)\s+(?:stdio\s+)?MCP\s+tools?\b")
CLI_SHELL_RE = re.compile(r"(?:^|[;&|]\s*|\$\s+)malphas\s+([a-z][a-z0-9_-]*)\b")
CLI_INLINE_RE = re.compile(r"^malphas\s+([a-z][a-z0-9_-]*)\b")


def _extract_source_facts(root: Path) -> dict:
    """Derives live counts, ABI sizes, CLI subcommands, and MCP tool names from repository sources."""
    facts: dict = {"package_count": None, "abi_sizes": {}, "cli_commands": set(), "mcp_tools": set()}

    pkg_dist = root / "scripts/package_dist.py"
    if pkg_dist.is_file():
        tree = ast.parse(pkg_dist.read_text(encoding="utf-8"))
        for node in ast.walk(tree):
            if isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name) and node.target.id == "STANDALONE_PACKAGES":
                if isinstance(node.value, (ast.Tuple, ast.List)):
                    facts["package_count"] = len(node.value.elts)
            elif isinstance(node, ast.Assign) and isinstance(node.value, (ast.Tuple, ast.List)):
                if any(isinstance(t, ast.Name) and t.id == "STANDALONE_PACKAGES" for t in node.targets):
                    facts["package_count"] = len(node.value.elts)

    abi_header = root / "pal/malphas_abi.h"
    if abi_header.is_file():
        abi_text = abi_header.read_text(encoding="utf-8")
        facts["abi_sizes"] = {m[1]: int(m[2]) for m in re.finditer(r"sizeof\((\w+)\)\s*==\s*(\d+)", abi_text)}

    cli_file = root / "scripts/malphas_cli.py"
    if cli_file.is_file():
        cli_tree = ast.parse(cli_file.read_text(encoding="utf-8"))
        for node in ast.walk(cli_tree):
            if isinstance(node, ast.FunctionDef) and node.name == "build_parser":
                for sub in ast.walk(node):
                    if isinstance(sub, ast.Call) and isinstance(sub.func, ast.Attribute) and sub.func.attr == "add_parser":
                        if sub.args and isinstance(sub.args[0], ast.Constant) and isinstance(sub.args[0].value, str):
                            facts["cli_commands"].add(sub.args[0].value)
                    elif isinstance(sub, ast.For) and isinstance(sub.iter, (ast.Tuple, ast.List)):
                        for elt in sub.iter.elts:
                            if isinstance(elt, ast.Tuple) and elt.elts and isinstance(elt.elts[0], ast.Constant):
                                if isinstance(elt.elts[0].value, str):
                                    facts["cli_commands"].add(elt.elts[0].value)

    mcp_file = root / "scripts/malphas_mcp.py"
    if mcp_file.is_file():
        mcp_tree = ast.parse(mcp_file.read_text(encoding="utf-8"))
        for node in ast.walk(mcp_tree):
            value = None
            if isinstance(node, ast.AnnAssign) and isinstance(node.target, ast.Name) and node.target.id == "TOOLS":
                value = node.value
            elif isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id == "TOOLS" for t in node.targets):
                value = node.value
            if isinstance(value, (ast.List, ast.Tuple)):
                for elt in value.elts:
                    if isinstance(elt, ast.Dict):
                        for k, v in zip(elt.keys, elt.values):
                            if isinstance(k, ast.Constant) and k.value == "name" and isinstance(v, ast.Constant):
                                if isinstance(v.value, str):
                                    facts["mcp_tools"].add(v.value)
    return facts


def check_docs_truth(root: Path, docs: dict[Path, tuple[set[str], list, list]]) -> tuple[int, list[str]]:
    """DOCS-001: check package counts, ABI sizes, CLI commands, MCP tool counts, and backticked repo paths."""
    facts = _extract_source_facts(root)
    pkg_count: int | None = facts["package_count"]
    abi_sizes: dict[str, int] = facts["abi_sizes"]
    cli_cmds: set[str] = facts["cli_commands"]
    mcp_tools: set[str] = facts["mcp_tools"]
    checked, errors = 0, []

    for path in docs:
        rel = path.relative_to(root).as_posix()
        if rel in DOCS_TRUTH_EXCLUDED or rel.startswith(("docs/migration.d/", f"{FRAGMENTS}/", "bench/checks/")):
            continue
        fence = ""
        shell = False
        text = path.read_text(encoding="utf-8")
        text = re.sub(r"<!--.*?-->", lambda m: "\n" * m[0].count("\n"), text, flags=re.S)
        for lineno, raw in enumerate(text.splitlines(), 1):
            marker = FENCE.match(raw)
            if fence:
                if marker and marker[1].startswith(fence) and not marker[2].strip():
                    fence = ""
                elif shell:
                    if cli_cmds:
                        for cm in CLI_SHELL_RE.finditer(raw):
                            checked += 1
                            if cm[1] not in cli_cmds:
                                errors.append(f"DOCS-001 {rel}:{lineno}: unknown CLI command `malphas {cm[1]}`")
                    if pkg_count is not None:
                        for pm in PKG_COUNT_RE.finditer(raw):
                            val = int(pm[1] or pm[2] or pm[3])
                            if val > 10:
                                checked += 1
                                if val != pkg_count:
                                    errors.append(f"DOCS-001 {rel}:{lineno}: package count {val} does not match STANDALONE_PACKAGES ({pkg_count})")
                continue
            if marker:
                fence = marker[1]
                shell = marker[2].strip().lower() in SHELL
                continue
            if raw.lstrip().startswith("| `v0."):
                continue
            if pkg_count is not None:
                for pm in PKG_COUNT_RE.finditer(raw):
                    val = int(pm[1] or pm[2] or pm[3])
                    if val > 10:
                        checked += 1
                        if val != pkg_count:
                            errors.append(f"DOCS-001 {rel}:{lineno}: package count {val} does not match STANDALONE_PACKAGES ({pkg_count})")
            if "MalphasHostIoTable" in abi_sizes:
                for im in IO_TABLE_SIZE_RE.finditer(raw):
                    checked += 1
                    expected = abi_sizes["MalphasHostIoTable"]
                    if int(im[1]) != expected:
                        errors.append(f"DOCS-001 {rel}:{lineno}: I/O table size {im[1]} bytes does not match pal/malphas_abi.h ({expected} bytes)")
            if abi_sizes:
                for sm in ABI_STRUCT_SIZE_RE.finditer(raw):
                    if sm[1] in abi_sizes:
                        checked += 1
                        if int(sm[2]) != abi_sizes[sm[1]]:
                            errors.append(f"DOCS-001 {rel}:{lineno}: `{sm[1]}` size {sm[2]} bytes does not match pal/malphas_abi.h ({abi_sizes[sm[1]]} bytes)")
            if mcp_tools:
                for mm in MCP_COUNT_RE.finditer(raw):
                    checked += 1
                    if int(mm[1]) != len(mcp_tools):
                        errors.append(f"DOCS-001 {rel}:{lineno}: MCP tool count {mm[1]} does not match TOOLS ({len(mcp_tools)})")
            for span in CODE.finditer(raw):
                code = span[2].strip()
                if cli_cmds:
                    cm = CLI_INLINE_RE.match(code)
                    if cm:
                        checked += 1
                        if cm[1] not in cli_cmds:
                            errors.append(f"DOCS-001 {rel}:{lineno}: unknown CLI command `malphas {cm[1]}`")
                # Skip markdown link labels like [`bench/PHYSICS`](bench/PHYSICS.md); their link target is checked separately.
                if span.start() > 0 and raw[span.start() - 1] == "[" and raw[span.end():span.end() + 2] == "](":
                    continue
                if code.startswith(REPO_PATH_PREFIXES) and not code.startswith(GENERATED_PATH_PREFIXES):
                    if not any(ch in code for ch in "*<>[]{}()$ \t:,\"'"):
                        cand_str, _, frag = code.partition("#")
                        cand = root / cand_str.rstrip("/")
                        checked += 1
                        if not cand.exists():
                            errors.append(f"DOCS-001 {rel}:{lineno}: backticked path `{code}` does not exist")
                        elif frag and cand.resolve() in docs and unquote(frag) not in docs[cand.resolve()][0]:
                            errors.append(f"DOCS-001 {rel}:{lineno}: unknown heading anchor in `{code}`")

    maturity = root / "docs/maturity.json"
    if pkg_count is not None and maturity.is_file():
        for lineno, raw in enumerate(maturity.read_text(encoding="utf-8").splitlines(), 1):
            for pm in re.finditer(r"Standalone Packages\s*\((\d+)\)", raw):
                checked += 1
                if int(pm[1]) != pkg_count:
                    errors.append(f"DOCS-001 docs/maturity.json:{lineno}: package count {pm[1]} does not match STANDALONE_PACKAGES ({pkg_count})")

    return checked, errors


def check_changelog_fragments(root: Path) -> list[str]:
    """Requires each fragment to name its section and hold only list items, so that a release can join them."""
    errors = []
    for path in sorted((root / FRAGMENTS).glob("*")):
        if path.name == "_TEMPLATE.md":
            continue
        source = path.relative_to(root).as_posix()
        if not FRAGMENT_NAME.fullmatch(path.name):
            errors.append(f"{source}:1: name it <slug>.<added|changed|deprecated|removed|fixed|security>.md")
            continue
        text = path.read_text(encoding="utf-8")
        if not re.match(r"- [^\s<]", text) or not text.endswith("\n"):
            errors.append(f"{source}:1: start with a filled '- ' list item and end with a newline")
        errors.extend(f"{source}:{line}: only list items and their indented lines can be joined"
                      for line, raw in enumerate(text.splitlines()[1:], 2) if not raw.startswith(("- ", "  ")))
    return errors


def commands(example: str):
    """Read command positions only. Never run examples or interpret their arguments."""
    if "pixi" not in example:
        return
    try:
        lexer = shlex.shlex(example.rstrip("\\"), posix=True, punctuation_chars=";&|")
        lexer.whitespace_split = True
        words = list(lexer)
    except ValueError:
        return
    for i, word in enumerate(words):
        if word != "pixi" or (i and words[i - 1] not in {"$", "&&", "||", ";", "|"}):
            continue
        if i + 1 == len(words) or words[i + 1] != "run":
            continue
        args = iter(words[i + 2:])
        for arg in args:
            if arg in {"-e", "--environment"}:
                next(args, None)
            elif arg in {"-m", "--manifest-path"} or arg.startswith("--manifest-path="):
                break
            elif not arg.startswith("-"):
                if re.fullmatch(r"[\w][\w.-]*", arg):
                    yield arg
                break


def heading(text: str, anchors: set[str]) -> None:
    text = re.sub(r"\s+#+\s*$", "", text)
    text = re.sub(r"\[([^\]]+)\]\([^)]*\)|<[^>]+>", r"\1", text)
    text = re.sub(r"(?<!\w)(_+)(.+?)\1(?!\w)", r"\2", text)
    slug = re.sub(r"[^\w -]", "", html.unescape(text).lower().strip()).replace(" ", "-")
    name = slug
    suffix = 0
    while name in anchors:
        suffix += 1
        name = f"{slug}-{suffix}"
    anchors.add(name)


def scan(path: Path):
    """Recognize ATX headings, local destinations and inline or fenced shell commands."""
    anchors, links, tasks = set(), [], []
    fence = ""
    shell = False
    after_blank = True
    text = path.read_text(encoding="utf-8")
    text = re.sub(r"<!--.*?-->", lambda m: "\n" * m[0].count("\n"), text, flags=re.S)
    for line, raw in enumerate(text.splitlines(), 1):
        marker = FENCE.match(raw)
        if fence:
            if marker and marker[1].startswith(fence) and not marker[2].strip():
                fence = ""
            elif shell:
                tasks.extend((line, name) for name in commands(raw))
            continue
        if marker:
            fence = marker[1]
            shell = marker[2].strip().lower() in SHELL
            continue
        # An indented literal starts after a blank line. Keep nested lists and HTML images.
        if after_blank and raw.startswith(("    ", "\t")):
            continue
        after_blank = not raw.strip()
        if after_blank:
            continue
        if title := re.match(r"^ {0,3}#{1,6}\s+(.+)", raw):
            heading(title[1], anchors)
        for span in CODE.finditer(raw):
            tasks.extend((line, name) for name in commands(span[2]))
        plain = CODE.sub("", raw)
        for link in LINK.finditer(plain):
            links.append((line, re.sub(r"\\([()])", r"\1", link[1] or link[2])))
        for tag in re.findall(r"<[A-Za-z][^>]*>", plain):
            for attr, _, value in re.findall(r"""\s(href|src|srcset|id|name)\s*=\s*(["'])(.*?)\2""", tag):
                if attr in {"name", "id"}:
                    anchors.add(value)
                elif attr == "srcset" and not value.startswith("data:"):
                    links.extend((line, item.split()[0]) for item in value.split(",") if item.strip())
                else:
                    links.append((line, value))
    return anchors, links, tasks


def check_docs(root: Path) -> tuple[int, list[str]]:
    root = root.resolve()
    with (root / "pixi.toml").open("rb") as stream:
        manifest = tomllib.load(stream)
    known = TOOLS.union(manifest.get("tasks", {}))
    files = list(root.glob("*.md"))
    for folder in ("docs", "bench", "sdk", ".github"):
        files.extend(p for p in (root / folder).rglob("*.md") if ".cache" not in p.relative_to(root).parts)
    docs = {path: scan(path) for path in sorted(files)}

    # A docs-only checkout may leave submodule directories absent or empty.
    missing = []
    modules = root / ".gitmodules"
    if modules.is_file():
        for name in re.findall(r"^\s*path\s*=\s*(.+)$", modules.read_text(encoding="utf-8"), re.M):
            folder = (root / name.strip()).resolve()
            if not folder.is_dir() or not any(folder.iterdir()):
                missing.append(folder)

    checked, errors = 0, []
    for path, (_, links, tasks) in docs.items():
        source = path.relative_to(root).as_posix()
        for line, target in links:
            if re.match(r"(?:[a-zA-Z][\w+.-]*:|//)", target):
                continue
            name, _, fragment = html.unescape(target).partition("#")
            name = unquote(name.partition("?")[0])
            base = root if name.startswith("/") else path.parent
            dest = (base / name.lstrip("/")).resolve() if name else path
            if any(dest.is_relative_to(folder) for folder in missing):
                continue
            checked += 1
            if not dest.exists():
                errors.append(f"{source}:{line}: broken local link '{target}'")
            elif fragment and dest in docs and unquote(fragment) not in docs[dest][0]:
                errors.append(f"{source}:{line}: unknown heading or anchor '{target}'")
        for line, name in tasks:
            checked += 1
            if name not in known and not shutil.which(name):
                errors.append(f"{source}:{line}: unknown Pixi task or executable '{name}'")
    truth_checked, truth_errors = check_docs_truth(root, docs)
    return checked + truth_checked, errors + truth_errors + check_changelog_fragments(root)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    try:
        checked, errors = check_docs(parser.parse_args().root)
    except (OSError, ValueError) as exc:
        print(exc, file=sys.stderr)
        return 1
    for error in errors:
        print(error, file=sys.stderr)
    print(f"Documentation: {checked} local links and Pixi commands checked, {len(errors)} errors")
    return int(bool(errors))


if __name__ == "__main__":
    sys.exit(main())
