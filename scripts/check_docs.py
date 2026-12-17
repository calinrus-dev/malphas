#!/usr/bin/env python3
"""Check repository Markdown links, heading anchors and Pixi examples offline."""

import argparse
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
CODE = re.compile(r"(?<![\\`])(`+)(?!`)(.*?)\1(?!`)")
FENCE = re.compile(r"^\s*(`{3,}|~{3,})(.*)$")
SHELL = {"sh", "bash", "shell", "console", "zsh", "powershell", "pwsh"}
# These tools can be present in Pixi or on another target but absent on a CI host.
TOOLS = {"bash", "sh", "mojo", "python", "python3", "clang", "cc",
         "rustc", "slangc", "spirv-opt", "spirv-val"}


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
    return checked, errors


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
