"""Public Mojo functions and types that no product uses, for REACH-001 in check_invariants.py.

A symbol is a top-level definition. It is used when references lead to it from what a product runs: the exports of the
Player, Workbench and the SDK, the `tick` of a project, or a sample program that CI runs. An import or a re-export is
not a reference, and a test or a bench is not a product.

A finding must be provable from the text. Overloads share a symbol, a struct counts with all of its methods, and a local
name that shadows a symbol refers to it. So unused code can go unseen, but code that a product uses is never reported.
"""

from __future__ import annotations

import ast
import re
import tomllib
from collections import defaultdict
from pathlib import Path

from api_surface import DEFINITION_RE, IMPORT_RE, split, statements

SOURCE_FOLDERS = ("packages", "modules", "runtime")
# Files whose exports a host, a C program or the library of a project calls.
EXPORT_FILES = (
    "runtime/player/entry_player.mojo", "runtime/workbench/entry_editor.mojo", "scripts/project_module.mojo", "sdk/capi/*.mojo",
)
# A folder here with a malphas.project is a product. A program here is one only when a CI command names it.
SAMPLE_FOLDERS = ("samples", "examples")
STARTER_PROJECTS = "scripts/new_project.py"
# Constants are left out: a table of key codes or ABI values is complete on purpose.
REPORTED_KINDS = frozenset({"def", "fn", "struct", "trait", "enum", "union"})

NAME_RE = re.compile(r"(?<![\w.])[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*")
PLAIN_IMPORT_RE = re.compile(r"import\s+(.+)")
PIXI_RUN_RE = re.compile(r"\bpixi run(?:[ \t]+--[\w-]+)*[ \t]+(\$\{\{.*?\}\}|[\w-]+(?=\s|$))")
SAMPLE_PROGRAM_RE = re.compile(rf"\bmojo (?:run|build)\b[^&|;\n]*?\s((?:{'|'.join(SAMPLE_FOLDERS)})/[\w./-]+\.mojo)\b")


class Symbol:
    """A top-level definition and the dotted names that it mentions."""

    def __init__(self, kind: str, line: int) -> None:
        self.kind = kind
        self.line = line
        self.exported = False
        self.names: set[str] = set()


class Module:
    """Symbols of a Mojo file, and the paths that each imported name can stand for.

    The path of a symbol is the one of its module and its name, such as `packages/ecs/world/ecs_despawn`.
    """

    def __init__(self, path: str, text: str) -> None:
        self.path = path
        self.imports: defaultdict[str, set[str]] = defaultdict(set)
        self.symbols: dict[str, Symbol] = {}
        symbol: Symbol | None = None
        decorators: list[str] = []
        for start, _, indent, line in statements(text):
            for part in split(line, ";") if ";" in line else (line,):
                if match := IMPORT_RE.match(part):
                    for item in filter(None, split(match[3].strip("() "), ",")):
                        words = item.split()
                        self._add_import(words[-1], len(match[1]), f"{match[2]}.{words[0]}")
                elif match := PLAIN_IMPORT_RE.match(part):
                    for name, *alias in (item.split() for item in split(match[1], ",")):
                        name = name if alias else name.partition(".")[0]
                        self._add_import(alias[-1] if alias else name, 0, name)
                elif indent == 0 and part.startswith("@"):
                    decorators.append(part)
                else:
                    if indent == 0 and (match := DEFINITION_RE.match(part)):
                        symbol = self.symbols.setdefault(match[2], Symbol(match[1], start + 1))
                        symbol.exported |= any(d.startswith("@export") for d in decorators)
                        part = " ".join([*decorators, part])
                        decorators = []
                    if symbol:
                        symbol.names.update(NAME_RE.findall(part))

    def _add_import(self, name: str, dots: int, target: str) -> None:
        """Adds one path for each folder in which the compiler looks for the module."""
        parents = self.path.split("/")[:-1]
        folders = ["/".join(parents[:len(parents) - dots + 1])] if dots else [*SOURCE_FOLDERS, "/".join(parents)]
        self.imports[name].update("/".join([folder, *filter(None, target.split("."))]) for folder in folders)


class Program:
    """The Mojo modules of the engine and its products. The submodules in deps/ use nothing from here."""

    def __init__(self, root: Path) -> None:
        self.root = root
        self.modules: dict[str, Module] = {}
        for folder in (*SOURCE_FOLDERS, *SAMPLE_FOLDERS, "sdk/capi", "scripts"):
            for file in sorted((root / folder).rglob("*.mojo")):
                path = file.relative_to(root).as_posix()
                name = path.removesuffix(".mojo").removesuffix("/__init__")
                self.modules[name] = Module(path, file.read_text(encoding="utf-8"))
        # The projects of `malphas new` are text in a script.
        for file in root.glob(STARTER_PROJECTS):
            for node in ast.walk(ast.parse(file.read_text(encoding="utf-8"))):
                if isinstance(node, ast.Constant) and isinstance(node.value, str) and "\ndef tick(" in node.value:
                    path = f"{STARTER_PROJECTS}/{node.lineno}"
                    self.modules[path] = Module(path, node.value)

    def definitions(self, path: str, seen: frozenset[tuple[str, str]] = frozenset()) -> set[tuple[str, str]]:
        """Returns the module and name of each symbol that a path can stand for. Follows re-exports."""
        found = set()
        parts = path.split("/")
        for i in range(1, len(parts)):
            key = "/".join(parts[:i]), parts[i]
            module = self.modules.get(key[0])
            if module is None or key in seen:
                continue
            if key[1] in module.symbols:
                found.add(key)
            stars = {star[:-1] + key[1] for star in module.imports.get("*", ())}
            for target in module.imports.get(key[1], set()) | stars:
                found |= self.definitions("/".join([target, *parts[i + 1:]]), seen | {key})
        return found

    def entry_points(self) -> set[tuple[str, str]]:
        """Returns the symbols that a product runs without a reference to them in Mojo."""
        files = [p.relative_to(self.root).as_posix() for pattern in EXPORT_FILES for p in self.root.glob(pattern)]
        names = {path.removesuffix(".mojo") for path in (*files, *ci_programs(self.root))}
        found = {
            (name, symbol) for name in names & self.modules.keys()
            for symbol, definition in self.modules[name].symbols.items() if definition.exported or symbol == "main"
        }
        found |= {(name, "tick") for name in self.modules if name.startswith(f"{STARTER_PROJECTS}/")}
        for manifest in (p for folder in SAMPLE_FOLDERS for p in (self.root / folder).rglob("malphas.project")):
            for systems in re.findall(r"^systems=(\S+)", manifest.read_text(encoding="utf-8"), re.MULTILINE):
                found |= self.definitions(f"{manifest.parent.relative_to(self.root).as_posix()}/{systems}/tick")
        return found

    def used(self) -> set[tuple[str, str]]:
        """Returns every symbol that a chain of references reaches from an entry point."""
        live: set[tuple[str, str]] = set()
        todo = self.entry_points()
        while todo:
            module, symbol = key = todo.pop()
            live.add(key)
            for name in self.modules[module].symbols[symbol].names:
                todo |= self.definitions(f"{module}/{name.replace('.', '/')}") - live
        return live


def ci_programs(root: Path) -> set[str]:
    """Returns the sample programs that a workflow runs or builds, directly or through pixi tasks."""
    workflows = "\n".join(p.read_text(encoding="utf-8") for p in sorted((root / ".github/workflows").glob("*.yml")))
    tasks = tomllib.loads((root / "pixi.toml").read_text(encoding="utf-8")).get("tasks", {})
    names = PIXI_RUN_RE.findall(workflows)
    for key in re.findall(r"matrix\.([\w-]+)", " ".join(names)):
        values = re.findall(rf"^[ \t]*{key}:[^\[\n]*(\[[^\]]*\]|(?:\n[ \t]*- .*)+)", workflows, re.MULTILINE)
        names += re.findall(r"[\w-]+", " ".join(values))
    commands, seen = [workflows], set()
    while names:
        name = names.pop()
        if name in tasks and name not in seen:
            seen.add(name)
            task = tasks[name] if isinstance(tasks[name], dict) else {"cmd": tasks[name]}
            commands.append(task.get("cmd", ""))
            names += task.get("depends-on", [])
    return {path for command in commands for path in SAMPLE_PROGRAM_RE.findall(command)}


def unused_symbols(root: Path) -> dict[str, int]:
    """Maps `path:name` to the line of each public function and type in the engine that no product uses.

    A file with nothing but private names and constants is reported whole when no product uses any of them.
    """
    program = Program(root)
    used = program.used()
    found = {}
    for name, module in program.modules.items():
        if name.partition("/")[0] not in SOURCE_FOLDERS:
            continue
        unused = {symbol: d for symbol, d in module.symbols.items() if (name, symbol) not in used}
        reported = {symbol: d for symbol, d in unused.items() if d.kind in REPORTED_KINDS and not symbol.startswith("_")}
        if not reported and len(unused) == len(module.symbols):
            reported = unused
        found.update((f"{module.path}:{symbol}", d.line) for symbol, d in reported.items())
    return found
