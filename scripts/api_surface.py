"""Public API of the Mojo packages and the C SDK headers, and the breaking changes between two sets of sources.

A finding must be provable from the text. A symbol whose definition is outside its package counts by name only.
Parameter names, default values and trait lists are not compared. The fields of a Mojo struct count when callers pass
them to its constructor. They are storage when the struct has no `@fieldwise_init`, a private field or an `empty()`.
"""

from __future__ import annotations

import re
from collections.abc import Iterator
from pathlib import Path, PurePosixPath
from typing import NamedTuple

from check_hygiene import strip_c_comments_and_strings, strip_mojo_comments_and_strings

IDENT_RE = re.compile(r"[A-Za-z_]\w*")
TOKEN_RE = re.compile(r"\w+|->|\S")
IMPORT_RE = re.compile(r"from\s+(\.*)([\w.]*)\s+import\s+(.+)")
DEFINITION_RE = re.compile(r"(def|fn|struct|trait|enum|union|comptime|alias|var|case)\s+(\w+)\s*(.*)")
TYPE_VALUE_RE = re.compile(r"def\b.*|(?:\w+\.)*[A-Z]\w*[a-z]\w*(?:\[.*\])?")
C_AGGREGATE_RE = re.compile(r"\btypedef\s+(?:struct|union)\b[^{};]*\{")
C_NAME_RE = re.compile(r"\s*(\w+)\s*;")
C_DEFINE_RE = re.compile(r"^#\s*define\s+(\w+)[ \t]+(\S.*)$", re.MULTILINE)
C_DIRECTIVE_RE = re.compile(r"^[ \t]*#(?:[^\n]*\\\n)*[^\n]*", re.MULTILINE)
C_CONSTANT_RE = re.compile(r"[(\s]*[-+~]?[(\s]*\d[\w\s()+\-*<>|&~]*")
C_SIZE_RE = re.compile(r"\bsizeof\s*\(\s*(\w+)\s*\)\s*==\s*(\d+)")
C_NON_PORTABLE_RE = re.compile(r"\b(unsigned\s+long|long|bool|_Bool|wchar_t)\b")
C_ATTRIBUTE_RE = re.compile(r"\b__attribute__\s*\(\((?:[^()]|\([^()]*\))*\)\)|\b__declspec\s*\([^()]*\)|\[\[.*?\]\]")
C_PADDING_RE = re.compile(r"_*(?:pad|reserved)\w*")
C_QUALIFIERS = {"const", "volatile", "struct", "union", "enum"}
C_BASE_TYPES = {"void", "char", "short", "int", "long", "float", "double", "signed", "unsigned"}


class Param(NamedTuple):
    name: str
    convention: str
    type: str
    optional: bool = False


class Signature(NamedTuple):
    kind: str
    generics: tuple[Param, ...] = ()
    params: tuple[Param, ...] = ()
    result: str = ""


class Surface:
    """Signatures of a symbol under "" and of its public members under their names. Overloads share a name."""

    def __init__(self) -> None:
        self.members: dict[str, list[Signature]] = {}
        self.fields: list[Param] = []
        self.fieldwise = False

    def add(self, name: str, signature: Signature) -> None:
        self.members.setdefault(name, []).append(signature)

    def constructor(self) -> tuple[Param, ...]:
        """Returns the fields that callers pass by position, or nothing when they are storage."""
        internal = "empty" in self.members or any(field.name.startswith("_") for field in self.fields)
        return tuple(self.fields) if self.fieldwise and not internal else ()


def statements(text: str) -> Iterator[tuple[int, int, int, str]]:
    """Yields (first line, next line, indent, text) with bracketed continuations joined. Lines count from 0."""
    lines = strip_mojo_comments_and_strings(text).splitlines()
    i = 0
    while i < len(lines):
        start, depth = i, 0
        while i < len(lines):
            depth += sum(lines[i].count(c) for c in "([{") - sum(lines[i].count(c) for c in ")]}")
            i += 1
            if depth <= 0:
                break
        if lines[start].strip():
            indent = len(lines[start]) - len(lines[start].lstrip())
            yield start, i, indent, " ".join(" ".join(lines[start:i]).split())


def c_aggregates(text: str) -> Iterator[tuple[str, str]]:
    """Yields the name and text of each typedef struct or union, with nested ones as part of the text."""
    for match in C_AGGREGATE_RE.finditer(text):
        depth, end = 1, match.end()
        while depth and end < len(text):
            depth += (text[end] == "{") - (text[end] == "}")
            end += 1
        if name := C_NAME_RE.match(text, end):
            yield name[1], " ".join(text[match.start():end].split())


def split(text: str, separator: str, limit: int = -1) -> list[str]:
    """Splits at `separator` outside brackets."""
    parts, depth, start = [], 0, 0
    for i, char in enumerate(text):
        depth += (char in "([{") - (char in ")]}")
        if char == separator and depth <= 0 and limit != 0:
            parts.append(text[start:i].strip())
            start, limit = i + 1, limit - 1
    return [*parts, text[start:].strip()]


def bracketed(text: str, opening: str) -> tuple[str, str]:
    """Returns the contents of the bracket that starts `text` and what follows it."""
    text = text.lstrip()
    if not text.startswith(opening):
        return "", text
    depth = 0
    for i, char in enumerate(text):
        depth += (char in "([{") - (char in ")]}")
        if depth == 0:
            return text[1:i], text[i + 1:].lstrip()
    return text[1:], ""


def canonical(text: str, names: dict[str, str]) -> str:
    """Joins the tokens with single spaces and replaces parameter names by their position."""
    tokens = TOKEN_RE.findall(text)
    out: list[str] = []
    for i, token in enumerate(tokens):
        if token == "," and tokens[i + 1:i + 2] in (["]"], [")"]):
            continue
        member = i > 0 and tokens[i - 1] == "."
        key = f"Self.{token}" if member and i > 1 and tokens[i - 2] == "Self" else token
        out.append(names.get(key, token) if key != token or not member else token)
    return " ".join(out)


def parse_params(text: str, names: dict[str, str], prefix: str) -> tuple[Param, ...]:
    """Reads a Mojo parameter list, and adds its names to `names` first because types can refer to them."""
    raw = []
    for piece in filter(None, split(text, ",")):
        declaration, *default = split(piece, "=", 1)
        head, *annotation = split(declaration, ":", 1)
        words = TOKEN_RE.findall(head)
        name = words.pop() if words and IDENT_RE.fullmatch(words[-1]) else ""
        if name and name != "self":
            names[name] = f"{prefix}{len(raw)}"
        raw.append((name, [w for w in words if w != "read"], "".join(annotation), bool(default)))
    return tuple(Param(n, canonical(" ".join(c), names), canonical(t, names), d) for n, c, t, d in raw)


def parse_definition(kind: str, rest: str, owner: dict[str, str]) -> Signature:
    """Reads what follows the name in a definition. `owner` maps the parameters of the enclosing struct."""
    names = dict(owner)
    generics, rest = bracketed(rest, "[")
    compile_time = parse_params(generics, names, "$")
    if kind in {"def", "fn"}:
        inside, rest = bracketed(rest, "(")
        params = parse_params(inside, names, "%")
        result = canonical(re.split(r"\bwhere\b", split(rest, ":", 1)[0])[0], names)
        return Signature("def", compile_time, params, re.sub(r" ?-> None$", "", result))
    if kind in {"comptime", "alias"}:
        declaration, *value = split(rest, "=", 1)
        result = value[0] if value and TYPE_VALUE_RE.fullmatch(value[0]) else declaration.lstrip(": ")
        return Signature("comptime", compile_time, (), canonical(result, names))
    if kind == "var":
        return Signature("var", (), (), canonical(split(rest, "=", 1)[0].lstrip(": "), names))
    if kind == "case":
        inside = bracketed(rest, "(")[0]
        return Signature("case", (), tuple(Param("", "", canonical(t, names)) for t in split(inside, ",") if t))
    return Signature(kind, compile_time)


class Module:
    """Imports and definitions at the top level of a Mojo file."""

    def __init__(self, text: str) -> None:
        self.imports: dict[str, tuple[int, str, str]] = {}
        self.stars: list[tuple[int, str]] = []
        self.surfaces: dict[str, Surface] = {}
        self.aliases: dict[str, str] = {}
        surface: Surface | None = None
        owner: dict[str, str] = {}
        body = 0
        fieldwise = False
        for _, _, indent, line in statements(text):
            if line.startswith("@"):
                fieldwise |= indent == 0 and line == "@fieldwise_init"
                continue
            if indent == 0:
                surface, body = None, 0
            elif surface is None or indent != (body := body or indent):
                continue
            for part in split(line, ";"):
                if indent == 0 and (match := IMPORT_RE.match(part)):
                    self._add_import(len(match[1]), match[2], match[3])
                elif match := DEFINITION_RE.match(part):
                    kind, name, rest = match.groups()
                    if indent == 0:
                        if value := re.fullmatch(r"=\s*([A-Za-z_]\w*)", rest):
                            self.aliases[name] = value[1]
                        signature, target = parse_definition(kind, rest, {}), self.surfaces.setdefault(name, Surface())
                        target.add("", signature)
                        target.fieldwise, fieldwise = fieldwise, False
                        if kind in {"struct", "trait", "enum", "union"}:
                            surface = target
                            owner = {f"Self.{p.name}": f"Self${i}" for i, p in enumerate(signature.generics)}
                    elif surface is not None and kind == "var":
                        surface.fields.append(Param(name, "", parse_definition(kind, rest, owner).result))
                    elif surface is not None and (not name.startswith("_") or re.fullmatch(r"__\w+__", name)):
                        surface.add(name, parse_definition(kind, rest, owner))

    def _add_import(self, dots: int, module: str, names: str) -> None:
        for item in filter(None, split(names.strip("() "), ",")):
            if item == "*":
                self.stars.append((dots, module))
            else:
                words = item.split()
                self.imports[words[-1]] = (dots, module, words[0])


class Package:
    def __init__(self, name: str, files: dict[str, str]) -> None:
        self.name = name
        self.files = files
        self.modules: dict[str, Module | None] = {}

    def module(self, path: str) -> Module | None:
        """Parses the module at a dotted path below the package, where "" is `__init__`."""
        if path not in self.modules:
            stem = "/".join(["packages", self.name, *filter(None, path.split("."))])
            text = self.files.get(f"{stem}.mojo") if path else None
            text = self.files.get(f"{stem}/__init__.mojo") if text is None else text
            self.modules[path] = None if text is None else Module(text)
        return self.modules[path]

    def _target(self, path: str, dots: int, module: str) -> str | None:
        """Returns the package path that an import in module `path` names, or None outside the package."""
        if not dots:
            top, _, rest = module.partition(".")
            return rest if top == self.name else None
        is_file = path and f"packages/{self.name}/{path.replace('.', '/')}.mojo" in self.files
        parents = path.split(".") if path else []
        parents = parents[:len(parents) - (dots - 1) - bool(is_file)]
        return ".".join([*parents, *filter(None, [module])])

    def names(self, path: str = "", seen: frozenset[str] = frozenset()) -> set[str]:
        """Returns the public names of a module. Names that it imports from `std` are not part of its API."""
        module = self.module(path)
        if module is None or path in seen:
            return set()
        found = {*module.surfaces, *(n for n, (_, m, _) in module.imports.items() if m.split(".")[0] != "std")}
        for dots, name in module.stars:
            if (target := self._target(path, dots, name)) is not None:
                found |= self.names(target, seen | {path})
        return {name for name in found if not name.startswith("_")}

    def resolve(self, name: str, path: str = "", seen: frozenset[tuple[str, str]] = frozenset()) -> Surface | None:
        """Follows re-exports and aliases to a definition. Returns None when it is not in the package."""
        module = self.module(path)
        if module is None or (path, name) in seen:
            return None
        seen |= {(path, name)}
        if name in module.surfaces:
            alias = module.aliases.get(name)
            return alias and self.resolve(alias, path, seen) or module.surfaces[name]
        sources = [module.imports[name]] if name in module.imports else [(d, m, name) for d, m in module.stars]
        for dots, source, original in sources:
            target = self._target(path, dots, source)
            if target is not None and (surface := self.resolve(original, target, seen)):
                return surface
        return None


def accepts(new: Param, old: Param) -> bool:
    """Whether a parameter takes what the old one took. A read-only parameter takes any argument but an `out`."""
    relaxed = not new.convention and old.convention in {"mut", "var"}
    return new.type == old.type and (new.convention == old.convention or relaxed) and new.optional >= old.optional


def accepts_all(new: tuple[Param, ...], old: tuple[Param, ...]) -> bool:
    """Whether calls written for `old` still match. Parameters with a default may follow."""
    return len(new) >= len(old) and all(map(accepts, new, old)) and all(p.optional for p in new[len(old):])


def compatible(new: Signature, old: Signature) -> bool:
    if new.kind != old.kind or not accepts_all(new.generics, old.generics) or not accepts_all(new.params, old.params):
        return False
    return new.result == old.result or (old.kind == "comptime" and not (new.result and old.result))


def mojo_changes(old_files: dict[str, str], new_files: dict[str, str]) -> Iterator[tuple[str, str]]:
    """Yields (package, change) for each export that is gone or no longer accepts its old uses."""
    for path in sorted(old_files):
        if not re.fullmatch(r"packages/\w+/__init__\.mojo", path):
            continue
        name = PurePosixPath(path).parent.name
        old, new = Package(name, old_files), Package(name, new_files)
        remaining = new.names()
        for symbol in sorted(old.names()):
            if symbol not in remaining:
                yield path, f"{symbol} removed"
                continue
            was, now = old.resolve(symbol), new.resolve(symbol)
            if not was or not now:
                continue
            for member, signatures in was.members.items():
                label = f"{symbol}.{member}" if member else symbol
                if member not in now.members:
                    yield path, f"{label} removed"
                elif not all(any(compatible(n, o) for n in now.members[member]) for o in signatures):
                    yield path, f"{label} changed"
            before, after = was.constructor(), now.constructor()
            if before and after and (len(after) != len(before) or any(
                (n.name, n.type) != (o.name, o.type) for n, o in zip(after, before)
            )):
                yield path, f"{symbol} fields changed"


class Layout(NamedTuple):
    """A C declaration: the fields and `sizeof` of a struct, or the parameters and result of a function."""

    kind: str
    fields: tuple[tuple[str, str], ...] = ()
    result: str = ""


def c_constant(value: str) -> str:
    """Drops outer parentheses, and the base and suffix of a plain integer."""
    value = value.strip()
    while value.startswith("(") and not bracketed(value, "(")[1]:
        value = value[1:-1].strip()
    try:
        return str(int(re.sub(r"[uUlL]+$", "", value), 0))
    except ValueError:
        return canonical(value, {})


def c_param(text: str, constants: dict[str, str]) -> str:
    """Returns the type of a parameter without its name. An array is a pointer."""
    text = re.sub(r"\(\s*\*\s*\w+\s*\)", "(*)", text)
    if array := re.fullmatch(r"(.*\S)\s*\b\w+\s*\[[^\]]*\]\s*", text):
        text = f"{array[1]} *"
    words = [word for word in canonical(text, constants).split() if word != "restrict"]
    named = len(words) > 1 and IDENT_RE.fullmatch(words[-1]) and words[-1] not in C_BASE_TYPES | C_QUALIFIERS
    if named and set(words[:-1]) - C_QUALIFIERS:
        words.pop()
    return " ".join(words)


def c_function(kind: str, result: str, params: str, constants: dict[str, str]) -> Layout:
    types = [c_param(p, constants) for p in split(params, ",") if p]
    result = re.sub(r"\bextern\b|\b[A-Z][A-Z0-9]*_[A-Z0-9_]+\b", "", result)  # Without MPHYS_API and the like.
    return Layout(kind, tuple(("", t) for t in types if t != "void"), canonical(result, constants))


def c_fields(body: str, constants: dict[str, str]) -> tuple[tuple[str, str], ...]:
    """Reads the fields in order, with one entry for each name in `float x, *y;`."""
    fields = []
    for line in filter(None, split(body, ";")):
        first, *others = split(line, ",")
        name = re.compile(r"([A-Za-z_]\w*)(?=\s*(?:\)|\[|:|$))")
        if "}" in first:  # A nested struct or union counts as one type.
            split_at = first.rindex("}") + 1
        else:
            split_at = re.match(r"(?:\w+\s+)*\w+(?=\s*[*(])|(?:\w+\s+)+", first).end()
        base = first[:split_at]
        for declarator in (first[split_at:], *others):
            found = name.search(declarator)
            rest = declarator[:found.start()] + declarator[found.end():] if found else declarator
            fields.append((found[1] if found else "", canonical(f"{base} {rest}", constants)))
    return tuple(fields)


def c_declarations(text: str) -> Iterator[str]:
    """Yields each top-level declaration of a header without comments and directives."""
    text = re.sub(r"\bextern\s+\{", "", re.sub(r"\s+", " ", C_DIRECTIVE_RE.sub("", text)))
    depth, start = 0, 0
    for i, char in enumerate(text):
        depth = max(0, depth + (char == "{") - (char == "}"))
        if depth or char not in ";}":
            continue
        declaration = text[start:i].strip(" }")
        if char == "}" and re.match(r"(?:typedef|struct|union|enum)\b", declaration):
            continue
        start = i + 1
        if declaration:
            yield declaration


def c_surface(text: str) -> dict[str, set[Layout]]:
    """Maps the macros, types and functions of a header to their layouts, one for each `#if` branch."""
    text = strip_c_comments_and_strings(text)
    found: dict[str, set[Layout]] = {}
    constants: dict[str, str] = {}
    for name, value in C_DEFINE_RE.findall(text):
        # A version constant says that something else changed.
        if C_CONSTANT_RE.fullmatch(value) and not name.endswith("_ABI_VERSION"):
            constants[name] = c_constant(value)
            found.setdefault(name, set()).add(Layout("constant", (), constants[name]))
        else:
            found.setdefault(name, set()).add(Layout("macro"))
    sizes = dict(C_SIZE_RE.findall(text))
    for line in c_declarations(text):
        if aggregate := re.fullmatch(r"(?:typedef )?((?:struct|union)\b[^{]*)\{(.*)\}([^{}]*)", line):
            head, body, name = aggregate[1], aggregate[2], aggregate[3].strip() or aggregate[1].split()[-1]
            attributes = canonical(re.sub(r"(?<=[\s)])\w+\s*$", "", head), constants)
            layout = Layout(attributes, c_fields(body, constants), sizes.get(name, ""))
        elif pointer := re.fullmatch(r"typedef ([^{}]*?)\(\s*\*\s*(\w+)\s*\)\s*\((.*)\)", line):
            name, layout = pointer[2], c_function("function pointer", pointer[1], pointer[3], constants)
        elif alias := re.fullmatch(r"typedef ([^{}]*?)(\w+)", line):
            name, layout = alias[2], Layout("type", (), canonical(alias[1], constants))
        elif function := re.match(r"([^{}()]*[\s*])(\w+)\s*(?=\()", C_ATTRIBUTE_RE.sub("", line)):
            params = bracketed(function.string[function.end():], "(")[0]
            name, layout = function[2], c_function("function", function[1], params, constants)
        else:
            continue
        found.setdefault(name, set()).add(layout)
    return found


def same_layout(new: Layout, old: Layout) -> bool:
    """Whether a declaration is the same to callers. Padding can get a name, and an opaque type its fields."""
    is_struct = new.kind.startswith(("struct", "union"))
    if (old.kind, new.kind) == ("constant", "macro") or (old.kind == "type" and old.result.startswith("struct ") and is_struct):
        return True
    unsized = is_struct and not (old.result and new.result)
    return (old.kind, len(old.fields)) == (new.kind, len(new.fields)) and (unsized or old.result == new.result) and all(
        was_type == now_type and (was == now or C_PADDING_RE.fullmatch(was) is not None)
        for (was, was_type), (now, now_type) in zip(old.fields, new.fields)
    )


def c_changes(old_files: dict[str, str], new_files: dict[str, str]) -> Iterator[tuple[str, str]]:
    """Yields (header, change) for each C declaration that is gone or has another layout or prototype."""
    remaining: dict[str, set[Layout]] = {}
    for path in (p for p in new_files if p.endswith(".h")):
        for name, layouts in c_surface(new_files[path]).items():
            remaining.setdefault(name, set()).update(layouts)
    for path in sorted(p for p in old_files if p.endswith(".h")):
        for name, layouts in sorted(c_surface(old_files[path]).items()):
            if Layout("macro") in layouts:
                continue
            if name not in remaining:
                yield path, f"{name} removed"
            elif not all(any(same_layout(new, old) for new in remaining[name]) for old in layouts):
                yield path, f"{name} changed"


def breaking_changes(old_files: dict[str, str], new_files: dict[str, str]) -> dict[str, list[str]]:
    """Maps each package or header to its breaking changes."""
    found: dict[str, list[str]] = {}
    for path, change in (*mojo_changes(old_files, new_files), *c_changes(old_files, new_files)):
        found.setdefault(path, []).append(change)
    return found


def verify_header_rules(root: Path) -> None:
    """Rejects non-portable types, SDK structs without a `sizeof` assertion, and core entries outside the C ABI."""
    for header in [*(root / "pal").glob("*.h"), *(root / "sdk" / "include").glob("*.h")]:
        text = strip_c_comments_and_strings(header.read_text(encoding="utf-8"))
        if C_NON_PORTABLE_RE.search(text):
            raise AssertionError(f"Forbidden non-portable type in {header.name}")
        # The breaking-change check reads the size from the assertion that the compiler verifies.
        unsized = {name for name, _ in c_aggregates(text)} - dict(C_SIZE_RE.findall(text)).keys()
        if header.parent.name == "include" and unsized:
            raise AssertionError(f"{header.name}: assert sizeof of {', '.join(sorted(unsized))}")

    # Entry exports take at most four scalar or pointer arguments and declare abi("C").
    for entry in (root / "runtime/workbench/entry_editor.mojo", root / "runtime/player/entry_player.mojo"):
        text = entry.read_text(encoding="utf-8")
        exports = list(re.finditer(r'@export\([^\)]+\)\s*(?:fn|def)\s+(\w+)\(([^\)]*)\)([^\n:]*)', text))
        if not exports:
            raise AssertionError(f"{entry}: no @export functions found")
        for match in exports:
            params = [p for p in match[2].split(",") if p.strip()]
            if len(params) > 4:
                raise AssertionError(f"{entry}:{match[1]} exceeds 4-register ABI invariant ({len(params)} args)")
            if 'abi("C")' not in match[3] and 'ABI="C"' not in match[0]:
                raise AssertionError(f"{entry}:{match[1]} missing C ABI specifier")
