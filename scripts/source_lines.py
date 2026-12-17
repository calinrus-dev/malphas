"""Classify repository source lines by lexical conventions, without building the tree."""

import io
import re
from pathlib import PurePosixPath


_LANGUAGES = {
    ".c": "C", ".h": "C Header", ".slang": "Slang", ".rs": "Rust",
    ".mojo": "Mojo", ".py": "Python", ".sh": "Shell", ".bash": "Shell",
    ".json": "JSON", ".yaml": "YAML", ".yml": "YAML", ".toml": "TOML",
    ".cmake": "CMake", ".project": "Malphas Project",
}


def language(path: str) -> str | None:
    """Select source and configuration files by name, independent of directory."""
    file = PurePosixPath(path)
    if file.name == "CMakeLists.txt":
        return "CMake"
    if file.name in {"package-lock.json", "npm-shrinkwrap.json", "pnpm-lock.yaml"}:
        return None
    if file.stem.endswith(".lock"):
        return None
    return _LANGUAGES.get(file.suffix.lower())


_C_TOKEN = re.compile(r"""//|/\*|["']""")
# Skip Rust labels and lifetimes while matching quoted characters and escapes.
_RUST_TOKEN = re.compile(r"""//|/\*|"|'(?=\\|.')""")
_HASH_TOKEN = re.compile(r"""#|"{3}|'{3}|["']""")
_QUOTE_END = {quote: re.compile(r"\\.|" + quote) for quote in ('"', "'", '"""', "'''")}


def _end(line: str, pos: int, closing: str) -> int:
    if closing == "*/":
        end = line.find(closing, pos)
        return end + 2 if end >= 0 else -1
    for match in _QUOTE_END[closing].finditer(line, pos):
        if match[0] == closing:
            return match.end()
    return -1


def count_lines(text: str, language: str) -> tuple[int, int, int]:
    """Return mutually exclusive code, comment and blank physical line counts.

    Whitespace-only lines are blank even inside blocks. Code wins on mixed
    lines. A leading triple quote in Python or Mojo denotes a docstring.
    Hash-prefixed lines include shebangs. This scanner does not interpret
    shell here-documents, YAML block scalars or nested Rust comments.
    """
    token = _C_TOKEN if language in {"C", "C Header", "Slang"} else _HASH_TOKEN
    if language == "Rust":
        token = _RUST_TOKEN
    code = comment = blank = 0
    closing = ""
    literal = False
    continued_comment = False
    for raw in io.StringIO(text, newline=None):
        line = raw.rstrip("\n")
        if continued_comment:
            continued_comment = line.endswith('\\')
            if line.strip():
                comment += 1
            else:
                blank += 1
            continue
        if not line.strip():
            blank += 1
            continue
        if language == "JSON":
            code += 1
            continue
        has_code = False
        pos = 0
        while pos < len(line):
            if closing:
                has_code |= literal
                pos = _end(line, pos, closing)
                if pos < 0:
                    multiline = language == "Shell" or (language == "Rust" and closing == '"')
                    if len(closing) == 1 and not multiline and not line.endswith("\\"):
                        closing = ""
                    break
                closing = ""
                continue

            match = token.search(line, pos)
            if not match:
                has_code |= bool(line[pos:].strip())
                break
            marker = match[0]
            prefix = line[pos:match.start()].strip()
            if marker in {"#", "//", "/*"}:
                has_code |= bool(prefix)
                if marker != "/*":
                    continued_comment = language in {"C", "C Header"} and line.endswith('\\')
                    break
                closing = "*/"
                literal = False
            else:
                closing = marker
                literal = not (language in {"Mojo", "Python"} and len(marker) == 3
                               and pos == 0 and prefix.lower() in {"", "u", "r"})
                has_code |= literal
            pos = match.end()
        if has_code:
            code += 1
        else:
            comment += 1
    return code, comment, blank
