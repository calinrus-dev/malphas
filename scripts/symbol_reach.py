"""Public Mojo functions, types, methods, and PAL headers that no product uses, for REACH-001/002.

A symbol is a top-level definition or a method `Struct.method` on a struct. It is product-used when
references lead to it from what a product runs: the exports of the Player, Workbench and the SDK,
the `tick` of a project (`malphas.project`), or the starter templates in `scripts/new_project.py`.
A console sample program that CI runs (`samples/`, `examples/` without `malphas.project`) is tracked
separately as a demo consumer and does not count as product reachability.

A finding must be provable from the text. Overloads share a symbol, a method on a live struct lives
when it is special (`__x__`), declared by a trait, or any live body mentions `.method`, and a local
name that shadows a symbol refers to it. So unused code can go unseen, but product-used code is not
reported.
"""

from __future__ import annotations

import argparse
import ast
import re
import sys
import tomllib
from collections import defaultdict, deque
from pathlib import Path

from api_surface import DEFINITION_RE, IMPORT_RE, split, statements

SOURCE_FOLDERS = ("packages", "modules", "runtime")
# Files whose exports a host, a C program or the library of a project calls.
EXPORT_FILES = (
    "runtime/player/entry_player.mojo", "runtime/workbench/entry_editor.mojo", "scripts/project_module.mojo", "sdk/capi/*.mojo",
    "examples/sim_batch/sim_batch.mojo",
)
# A folder here with a malphas.project is a product. A console program here is a demo consumer.
SAMPLE_FOLDERS = ("samples", "examples")
STARTER_PROJECTS = "scripts/new_project.py"
# Constants are left out: a table of key codes or ABI values is complete on purpose.
REPORTED_KINDS = frozenset({"def", "fn", "struct", "trait", "enum", "union"})
OWNER_KINDS = frozenset({"struct", "trait", "enum", "union"})
STD_TRAIT_METHODS = frozenset({"write_to", "write_repr_to"})

NAME_RE = re.compile(r"(?<![\w.])[A-Za-z_]\w*(?:\.[A-Za-z_]\w*)*")
DOT_ATTR_RE = re.compile(r"\.([A-Za-z_]\w*)")
PLAIN_IMPORT_RE = re.compile(r"import\s+(.+)")
PIXI_RUN_RE = re.compile(r"\bpixi run(?:[ \t]+--[\w-]+)*[ \t]+(\$\{\{.*?\}\}|[\w-]+(?=\s|$))")
SAMPLE_PROGRAM_RE = re.compile(rf"\bmojo (?:run|build)\b[^&|;\n]*?\s((?:{'|'.join(SAMPLE_FOLDERS)})/[\w./-]+\.mojo)\b")
C_INCLUDE_RE = re.compile(r'^\s*#\s*include\s+"([^"]+)"', re.MULTILINE)


class Symbol:
    """A top-level definition or struct method, with the names and `.attr` references it mentions."""

    def __init__(self, kind: str, line: int, owner: str = "") -> None:
        self.kind = kind
        self.line = line
        self.owner = owner
        self.exported = False
        self.names: set[str] = set()
        self.attrs: set[str] = set()


class Module:
    """Symbols of a Mojo file, and the paths that each imported name can stand for.

    The path of a symbol is the one of its module and its name, such as `packages/ecs/world/ecs_despawn`
    or `packages/vfs/archive/MpakReader.slice_span_hash`.
    """

    def __init__(self, path: str, text: str) -> None:
        self.path = path
        self.imports: defaultdict[str, set[str]] = defaultdict(set)
        self.symbols: dict[str, Symbol] = {}
        self.trait_methods: set[str] = set()
        top_symbol: Symbol | None = None
        active: Symbol | None = None
        top_kind = ""
        top_name = ""
        member_indent = -1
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
                elif indent == 0 and (match := DEFINITION_RE.match(part)):
                    top_kind, top_name = match[1], match[2]
                    top_symbol = self.symbols.setdefault(top_name, Symbol(top_kind, start + 1))
                    top_symbol.exported |= any(d.startswith("@export") for d in decorators)
                    part_full = " ".join([*decorators, part])
                    decorators = []
                    active = top_symbol
                    member_indent = -1
                    self._record(active, part_full)
                elif indent == 0:
                    decorators = []
                    if active:
                        self._record(active, part)
                else:
                    if top_kind in OWNER_KINDS:
                        if member_indent == -1:
                            member_indent = indent
                        if indent == member_indent:
                            if part.startswith("@"):
                                decorators.append(part)
                                continue
                            if match := DEFINITION_RE.match(part):
                                part_full = " ".join([*decorators, part])
                                decorators = []
                                if match[1] in {"def", "fn"}:
                                    method_name = match[2]
                                    if top_kind == "trait":
                                        self.trait_methods.add(method_name)
                                        active = top_symbol
                                    else:
                                        qualified = f"{top_name}.{method_name}"
                                        active = self.symbols.setdefault(
                                            qualified, Symbol("method", start + 1, owner=top_name)
                                        )
                                else:
                                    active = top_symbol
                                if active:
                                    self._record(active, part_full)
                                continue
                    if decorators and active:
                        self._record(active, " ".join(decorators))
                        decorators = []
                    if active:
                        self._record(active, part)

    @staticmethod
    def _record(symbol: Symbol, text: str) -> None:
        symbol.names.update(NAME_RE.findall(text))
        symbol.attrs.update(DOT_ATTR_RE.findall(text))

    def _add_import(self, name: str, dots: int, target: str) -> None:
        """Adds one path for each folder in which the compiler looks for the module."""
        parents = self.path.split("/")[:-1]
        folders = ["/".join(parents[:len(parents) - dots + 1])] if dots else [*SOURCE_FOLDERS, "/".join(parents)]
        self.imports[name].update("/".join([folder, *filter(None, target.split("."))]) for folder in folders)


def _is_special_method(name: str) -> bool:
    return len(name) > 4 and name.startswith("__") and name.endswith("__")


class Program:
    """The Mojo modules of the engine and its products. The submodules in deps/ use nothing from here."""

    def __init__(self, root: Path) -> None:
        self.root = root
        self.modules: dict[str, Module] = {}
        for folder in (*SOURCE_FOLDERS, *SAMPLE_FOLDERS, "sdk/capi", "scripts"):
            folder_path = root / folder
            if not folder_path.is_dir():
                continue
            for file in sorted(folder_path.rglob("*.mojo")):
                path = file.relative_to(root).as_posix()
                name = path.removesuffix(".mojo").removesuffix("/__init__")
                self.modules[name] = Module(path, file.read_text(encoding="utf-8"))
        # The projects of `malphas new` are text in a script.
        for file in root.glob(STARTER_PROJECTS):
            for node in ast.walk(ast.parse(file.read_text(encoding="utf-8"))):
                if isinstance(node, ast.Constant) and isinstance(node.value, str) and "\ndef tick(" in node.value:
                    path = f"{STARTER_PROJECTS}/{node.lineno}"
                    self.modules[path] = Module(path, node.value)
        self.trait_methods: set[str] = set(STD_TRAIT_METHODS)
        self.struct_methods: defaultdict[tuple[str, str], list[tuple[str, str]]] = defaultdict(list)
        for mod_name, module in self.modules.items():
            self.trait_methods.update(module.trait_methods)
            for sym_name, sym in module.symbols.items():
                if sym.owner:
                    self.struct_methods[(mod_name, sym.owner)].append((mod_name, sym_name))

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

    def product_entry_points(self) -> set[tuple[str, str]]:
        """Returns the symbols that a product runs without a reference to them in Mojo."""
        files = [p.relative_to(self.root).as_posix() for pattern in EXPORT_FILES for p in self.root.glob(pattern)]
        names = {path.removesuffix(".mojo") for path in files}
        found = {
            (name, symbol) for name in names & self.modules.keys()
            for symbol, definition in self.modules[name].symbols.items() if definition.exported or symbol == "main"
        }
        found |= {(name, "tick") for name in self.modules if name.startswith(f"{STARTER_PROJECTS}/")}
        for folder in SAMPLE_FOLDERS:
            base = self.root / folder
            if not base.is_dir():
                continue
            for manifest in base.rglob("malphas.project"):
                for systems in re.findall(r"^systems=(\S+)", manifest.read_text(encoding="utf-8"), re.MULTILINE):
                    found |= self.definitions(f"{manifest.parent.relative_to(self.root).as_posix()}/{systems}/tick")
        return found

    def demo_entry_points(self) -> set[tuple[str, str]]:
        """Returns the entry points of console sample programs built or run by CI."""
        names = {path.removesuffix(".mojo") for path in ci_programs(self.root)}
        return {
            (name, symbol) for name in names & self.modules.keys()
            for symbol, definition in self.modules[name].symbols.items() if definition.exported or symbol == "main"
        }

    def entry_points(self) -> set[tuple[str, str]]:
        """Returns product entry points (kept for compatibility with callers and tests)."""
        return self.product_entry_points()

    def trace_used(
        self, entries: set[tuple[str, str]]
    ) -> tuple[set[tuple[str, str]], dict[tuple[str, str], tuple[tuple[str, str] | None, str]]]:
        """Returns reachable symbols and BFS parent links `(parent_key, reason)` from `entries`."""
        live: set[tuple[str, str]] = set()
        parents: dict[tuple[str, str], tuple[tuple[str, str] | None, str]] = {}
        attr_source: dict[str, tuple[str, str]] = {}
        queue: deque[tuple[str, str]] = deque()
        for entry in sorted(entries):
            if entry not in parents:
                parents[entry] = (None, "entry")
                queue.append(entry)

        def enqueue(target: tuple[str, str], parent: tuple[str, str] | None, via: str) -> None:
            if target not in parents:
                parents[target] = (parent, via)
                queue.append(target)

        def unlock_methods() -> None:
            for skey in sorted(live):
                for mkey in self.struct_methods.get(skey, ()):
                    if mkey in parents:
                        continue
                    method_name = mkey[1].split(".", 1)[1]
                    if _is_special_method(method_name):
                        enqueue(mkey, skey, "special method")
                    elif method_name in self.trait_methods:
                        enqueue(mkey, skey, "trait method")
                    elif method_name in attr_source:
                        enqueue(mkey, attr_source[method_name], f".{method_name}")

        while queue:
            while queue:
                module, symbol = key = queue.popleft()
                if key in live:
                    continue
                live.add(key)
                sym = self.modules[module].symbols[symbol]
                for attr in sorted(sym.attrs):
                    attr_source.setdefault(attr, key)
                for name in sorted(sym.names):
                    for target in sorted(self.definitions(f"{module}/{name.replace('.', '/')}")):
                        enqueue(target, key, name)
                for mkey in self.struct_methods.get(key, ()):
                    method_name = mkey[1].split(".", 1)[1]
                    if _is_special_method(method_name):
                        enqueue(mkey, key, "special method")
                    elif method_name in self.trait_methods:
                        enqueue(mkey, key, "trait method")
                    elif method_name in attr_source:
                        enqueue(mkey, attr_source[method_name], f".{method_name}")
            unlock_methods()
        return live, parents

    def used(self) -> set[tuple[str, str]]:
        """Returns every symbol that a chain of references reaches from a product entry point."""
        live, _ = self.trace_used(self.product_entry_points())
        return live

    def explain(self, target: str) -> tuple[str, list[str]]:
        """Returns `(kind, chain)` for `path:symbol`, where `kind` is `product`, `demo`, `unreachable` or `unknown`."""
        path_str, sep, sym_name = target.rpartition(":")
        if not sep:
            return "unknown", [f"expected <path>:<symbol>, got {target!r}"]
        mod_key = path_str.removesuffix(".mojo").removesuffix("/__init__")
        module = self.modules.get(mod_key)
        if module is None or sym_name not in module.symbols:
            return "unknown", [f"symbol not found: {target}"]
        key = (mod_key, sym_name)
        prod_live, prod_parents = self.trace_used(self.product_entry_points())
        if key in prod_live:
            return "product", self._format_chain(key, prod_parents)
        demo_live, demo_parents = self.trace_used(self.product_entry_points() | self.demo_entry_points())
        if key in demo_live:
            return "demo", self._format_chain(key, demo_parents)
        return "unreachable", [f"{target} is not reached by any product or CI demo program"]

    def _format_chain(
        self,
        key: tuple[str, str],
        parents: dict[tuple[str, str], tuple[tuple[str, str] | None, str]],
    ) -> list[str]:
        steps: list[tuple[tuple[str, str], str]] = []
        cur: tuple[str, str] | None = key
        while cur is not None:
            parent, via = parents[cur]
            steps.append((cur, via))
            cur = parent
        steps.reverse()
        lines: list[str] = []
        for idx, ((mod_name, sym_name), via) in enumerate(steps):
            mod = self.modules[mod_name]
            line_no = mod.symbols[sym_name].line
            label = f"{mod.path}:{line_no} {sym_name}"
            lines.append(f"{label} ({via})" if idx == 0 else f"  -> via {via}: {label}")
        return lines


def ci_programs(root: Path) -> set[str]:
    """Returns the sample programs that a workflow runs or builds, directly or through pixi tasks."""
    wf_dir = root / ".github/workflows"
    workflows = "\n".join(p.read_text(encoding="utf-8") for p in sorted(wf_dir.glob("*.yml"))) if wf_dir.is_dir() else ""
    pixi_file = root / "pixi.toml"
    tasks = tomllib.loads(pixi_file.read_text(encoding="utf-8")).get("tasks", {}) if pixi_file.is_file() else {}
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


def reach_report(root: Path) -> tuple[dict[str, int], dict[str, int]]:
    """Returns `(unused, demo_only)` maps of `path:symbol -> line` for engine sources.

    - `unused`: not reached by any product or CI console demo program.
    - `demo_only`: not reached by any product, only reached by a CI console demo program.

    Public methods of a product-live public struct are reported individually as `path:Struct.method`.
    A file with nothing but private names and constants is reported whole when no product or demo uses any of them.
    """
    program = Program(root)
    prod_used, _ = program.trace_used(program.product_entry_points())
    both_used, _ = program.trace_used(program.product_entry_points() | program.demo_entry_points())
    unused: dict[str, int] = {}
    demo_only: dict[str, int] = {}
    for name, module in program.modules.items():
        if name.partition("/")[0] not in SOURCE_FOLDERS:
            continue
        top_symbols = {sym: d for sym, d in module.symbols.items() if not d.owner}
        top_unused_any = {sym: d for sym, d in top_symbols.items() if (name, sym) not in prod_used}
        reported_top = {
            sym: d for sym, d in top_unused_any.items() if d.kind in REPORTED_KINDS and not sym.startswith("_")
        }
        if not reported_top and top_symbols and len(top_unused_any) == len(top_symbols):
            reported_top = top_unused_any
        for sym, d in reported_top.items():
            key = f"{module.path}:{sym}"
            if (name, sym) in both_used:
                demo_only[key] = d.line
            else:
                unused[key] = d.line
        for sym, d in module.symbols.items():
            if not d.owner or d.owner.startswith("_"):
                continue
            method_name = sym.split(".", 1)[1]
            if method_name.startswith("_"):
                continue
            if (name, d.owner) not in prod_used or (name, sym) in prod_used:
                continue
            key = f"{module.path}:{sym}"
            if (name, sym) in both_used:
                demo_only[key] = d.line
            else:
                unused[key] = d.line
    return unused, demo_only


def unused_symbols(root: Path) -> dict[str, int]:
    """Maps `path:name` to the line of each public function, type, or live-struct method not used by any product."""
    unused, demo_only = reach_report(root)
    return {**unused, **demo_only}


def unused_pal_headers(root: Path) -> dict[str, int]:
    """Maps `pal/<header>.h -> 1` for every PAL header not transitively included by any product PAL source."""
    pal_dir = root / "pal"
    if not pal_dir.is_dir():
        return {}
    sources = [*sorted(pal_dir.rglob("*.c")), *sorted(pal_dir.rglob("*.m"))]
    headers = sorted(pal_dir.rglob("*.h"))
    includes: dict[str, list[str]] = {}
    for file in [*sources, *headers]:
        rel = file.relative_to(root).as_posix()
        raw_no_comments = re.sub(r"/\*.*?\*/|//[^\n]*", "", file.read_text(encoding="utf-8", errors="replace"), flags=re.S)
        targets: list[str] = []
        for inc in C_INCLUDE_RE.findall(raw_no_comments):
            candidate = (file.parent / inc).resolve()
            if candidate.is_file():
                try:
                    targets.append(candidate.relative_to(root.resolve()).as_posix())
                    continue
                except ValueError:
                    pass
            fallback = (pal_dir / inc).resolve()
            if fallback.is_file():
                try:
                    targets.append(fallback.relative_to(root.resolve()).as_posix())
                except ValueError:
                    pass
        includes[rel] = targets
    seen: set[str] = set()
    todo = [file.relative_to(root).as_posix() for file in sources]
    while todo:
        cur = todo.pop()
        if cur in seen:
            continue
        seen.add(cur)
        for nxt in includes.get(cur, ()):
            if nxt not in seen:
                todo.append(nxt)
    return {
        file.relative_to(root).as_posix(): 1
        for file in headers
        if file.relative_to(root).as_posix() not in seen
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Inspect Mojo symbol reachability from Malphas products.")
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1], help="Repository root")
    parser.add_argument("--why", required=True, help="Symbol in <path>:<name> or <path>:<Struct.method> form")
    args = parser.parse_args(argv)
    kind, chain = Program(args.root.resolve()).explain(args.why)
    print(f"[{kind}] {args.why}")
    for line in chain:
        print(line)
    return 0 if kind in {"product", "demo"} else 1


if __name__ == "__main__":
    sys.exit(main())
