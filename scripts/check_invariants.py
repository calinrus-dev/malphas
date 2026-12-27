#!/usr/bin/env python3
"""Reject unversioned layouts, undocumented API breaks, suites that nothing runs, stale versions, and unsafe or unapproved code."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import subprocess
import sys
import tomllib
from pathlib import Path

from api_surface import C_DEFINE_RE, breaking_changes, c_aggregates, statements
from check_hygiene import strip_c_comments_and_strings, strip_mojo_comments_and_strings
from symbol_reach import reach_report, unused_pal_headers

ROOT = Path(__file__).resolve().parent.parent
MOJO_ROOTS = ("packages", "modules", "runtime", "sdk")
ABI_HEADER = "pal/malphas_abi.h"
MIGRATION_NOTES = "docs/migration.d"
# Symbols without a consumer, by the task or area that owns them. An entry fails once `until` is the current version.
REACH_EXCEPTIONS_FILE = "scripts/reach_exceptions.json"

# Structs that outlive or cross a library boundary, with the constant that rejects an old layout: the entries of
# build_editor_schemas() and the state of the Player, which survive a hot reload, and PhysicsWorld, which the systems
# module of a project reads. Every struct in ABI_HEADER is guarded by MALPHAS_ABI_VERSION in the same way.
SCHEMA_GUARDS = {
    "EditorWorldState": "WORKBENCH_SCHEMA_HASH",
    "PlayerWorldState": "PLAYER_SCHEMA_HASH",
    "EcsWorld": "ECS_WORLD_SCHEMA_HASH",
    "HierarchyNode": "HIERARCHY_SCHEMA_HASH",
    "PhysicsWorld": "PHYSICS_WORLD_SCHEMA_HASH",
}

CORE_PACKAGES = frozenset({
    "math", "ecs", "physics", "animation", "input", "sirius", "vfs",
    "nav", "net", "procgen", "behavior", "foley", "tween", "hud",
})

# Copies of the version in pixi.toml. Tools hold a literal because an installed bundle does not ship that file.
VERSION_SITES = {
    "scripts/package_common.py": r'^ENGINE_VERSION = "([^"]*)"',
    "scripts/build_sdk.py": r'^ENGINE_VERSION = "([^"]*)"',
    "scripts/malphas_cli.py": r'^ENGINE_VERSION = "([^"]*)"',
    "scripts/malphas_mcp.py": r'^SERVER_INFO = .*"version": "([^"]*)"',
    "docs/maturity.json": r'^  "release": "([^"]*)"',
}
# Text that names release archives, and the families that scripts/package_dist.py and package_win64.py write.
ARCHIVE_TEXT = ("README.md", "docs/*.md", "sdk/README.md", "scripts/install.*")
ARCHIVE_HISTORY = "docs/MIGRATION.md"  # Each section keeps the archive names of its release.
ARCHIVE_FAMILIES = frozenset({"", "player-", "libs-src-", "sdk-"})
ARCHIVE_RE = re.compile(r"\bmalphas-((?:[a-z]+-)*)(\d+\.\d+\.\d+)")

# Enclosing function of each raw CPU count that predates the affinity rule.
CPU_COUNT_ALLOWED: set[tuple[str, str]] = set()

# `function:local` sites that predate MOJO-001. Most pass an any-origin argument in the same call or only write
# through the pointer. Remove entries as sites are fixed; do not add new ones.
OUT_PARAM_ALLOWED = {
    "modules/audio/modal_synth.mojo": "audio_mount_default_acoustics:out_sz",
    "modules/sim_runtime/gameplay.mojo": "_detect_triggers:hits",
    "modules/sim_runtime/project_manifest.mojo": "read_project_manifest:path read_project_manifest:bytes",
    "packages/physics/contact_tiles.mojo": "prepare_tiles:blank",
}

# Per-file `.raw()` / `.raw_mut()` call budgets in user-facing projects, samples, examples, and starter templates.
# Only lower these budgets as w8:project-api migrates templates to typed World APIs; never raise them.
USER_RAW_WORLD_BUDGETS = {
    "examples/project/systems/gameplay.mojo": 3,
    "examples/sanctum_demo/systems/sanctum_systems.mojo": 6,
    "samples/playable_slice/systems/arena.mojo": 9,
    "samples/playable_slice/systems/character.mojo": 3,
    "samples/playable_slice/systems/drone.mojo": 3,
    "scripts/new_project.py": 6,
}

# Legacy `unowned:` groups may not accept new symbols or extend past 0.3.1.
UNOWNED_MAX_UNTIL = (0, 3, 1)
UNOWNED_OWNERS = frozenset({
    "unowned:audio",
    "unowned:ecs",
    "unowned:engine",
    "unowned:jump-assist",
    "unowned:sanctum-arena",
    "unowned:workbench",
})
UNOWNED_SYMBOL_CAP = 62

RAW_WORLD_RE = re.compile(r"\.raw(?:_mut)?\s*\(")

IDENT_RE = re.compile(r"[A-Za-z_]\w*")
STRUCT_RE = re.compile(r"struct\s+(\w+)")
COMPTIME_RE = re.compile(r"comptime\s+(\w+)[^=]*=\s*(.+)")
DEF_RE = re.compile(r"(?:def|fn)\s+(\w+)")
LOCAL_ADDRESS_RE = re.compile(r"\(\s*to=(\w+)\s*\)|\b(\w+)\.unsafe_ptr\(\)")
LOCAL_RE = re.compile(r"\bvar\s+(\w+)")
COPIED_RE = re.compile(r"\b(\w+)\b(?!\s*[\[=])")
UNTRACKED_ALIAS_RE = re.compile(r"^\s*comptime\s+(\w+)[^=\n]*=(?!\s*def\b).*\bMutUntrackedOrigin\b", re.MULTILINE)
BRANCH_RE = re.compile(r"\b(?:if|elif|else|for|while|try|except|finally|guard|and|or)\b")
COVERAGE_RE = re.compile(r"#\s*MOJO-001:\s*(tests/\w+\.mojo)")
CPU_COUNT_RE = re.compile(r"\bsysconf\s*\(\s*_SC_NPROCESSORS_(?:ONLN|CONF)\s*\)|\bget_nprocs(?:_conf)?\s*\(")
C_FUNCTION_RE = re.compile(r"^\w[^;={}#]*?\b(\w+)\s*\([^;{}]*\)\s*\{", re.MULTILINE)


def layout_definitions(files: dict[str, str]) -> dict[str, set[str]]:
    """Maps each struct to its fields in order, and each constant to its value."""
    found: dict[str, set[str]] = {}
    for path, text in files.items():
        if path.endswith(".h"):
            clean = strip_c_comments_and_strings(text)
            for name, body in c_aggregates(clean):
                found.setdefault(name, set()).add(body)
            for name, value in C_DEFINE_RE.findall(clean):
                found.setdefault(name, set()).add(value.strip())
            continue
        fields: dict[str, list[str]] = {}
        struct = ""
        for _, _, indent, line in statements(text):
            if indent == 0:
                match = STRUCT_RE.match(line)
                struct = match[1] if match else ""
                if struct:
                    fields[struct] = []
                elif constant := COMPTIME_RE.match(line):
                    found.setdefault(constant[1], set()).add(constant[2])
            elif struct and indent == 4 and line.startswith("var "):
                fields[struct].append(line)
        for name, body in fields.items():
            found.setdefault(name, set()).add("; ".join(body))
    return found


def layout_of(name: str, defs: dict[str, set[str]], stop: frozenset[str]) -> dict[str, set[str]]:
    """Collects `name` and every struct or constant its fields refer to, except types with their own guard."""
    layout: dict[str, set[str]] = {}
    pending = [name]
    while pending:
        item = pending.pop()
        if item in defs and item not in layout and (item == name or item not in stop):
            layout[item] = defs[item]
            pending += (ref for body in defs[item] for ref in IDENT_RE.findall(body))
    return layout


def git(root: Path, *args: str) -> str:
    return subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True, text=True).stdout


def changed_since(root: Path, base: str, *scope: str) -> list[str]:
    """Lists the paths in `scope` that differ between the commit `base` and the working tree, new files included."""
    tracked = git(root, "diff", "--name-only", "--no-renames", "-z", base, "--", *scope)
    return (tracked + git(root, "ls-files", "-o", "--exclude-standard", "-z", "--", *scope)).split("\0")[:-1]


def sources_since(root: Path, base: str, *scope: str) -> tuple[dict[str, str], dict[str, str]]:
    """Returns the Mojo sources and C headers in `scope` at the merge base of `base` and HEAD, and as they are now."""
    base = git(root, "merge-base", base, "HEAD").strip()
    before = [p for p in git(root, "ls-tree", "-r", "--name-only", "-z", base, "--", *scope).split("\0")
              if p.endswith((".mojo", ".h"))]
    changed = {p for p in changed_since(root, base, *scope) if p.endswith((".mojo", ".h"))}
    paths = {*before, *changed}
    new = {p: (root / p).read_text(encoding="utf-8") for p in sorted(paths) if (root / p).is_file()}
    return {p: git(root, "show", f"{base}:{p}") if p in changed else new[p] for p in before}, new


def _schema_files(root: Path) -> dict[str, str]:
    files = {
        p.relative_to(root).as_posix(): p.read_text(encoding="utf-8")
        for top in ("packages", "modules", "runtime")
        for p in sorted((root / top).rglob("*.mojo"))
    }
    abi_path = root / ABI_HEADER
    if abi_path.is_file():
        files[ABI_HEADER] = abi_path.read_text(encoding="utf-8")
    return files


def derived_schema_hashes(root: Path) -> dict[str, tuple[str, str, str]]:
    """Derives each SCHEMA_GUARDS constant from its layout and returns struct -> (constant, declared, derived)."""
    files = _schema_files(root)
    defs = layout_definitions(files)
    stop = frozenset(SCHEMA_GUARDS) - {"PhysicsWorld"}
    constants = set(SCHEMA_GUARDS.values())
    out: dict[str, tuple[str, str, str]] = {}
    for struct, constant in SCHEMA_GUARDS.items():
        if struct not in defs:
            continue
        layout = {k: sorted(v) for k, v in layout_of(struct, defs, stop).items() if k not in constants}
        want = "0x" + hashlib.sha256(json.dumps(layout, sort_keys=True).encode()).hexdigest()[:16].upper()
        pattern = re.compile(rf"^comptime {constant}\b[^=\n]*=\s*(?:UInt64\()?(0x[0-9A-Fa-f]+)", re.MULTILINE)
        have = next((m[1] for text in files.values() if (m := pattern.search(text))), "missing")
        out[struct] = (constant, have, want)
    return out


def check_derived_schema_hashes(root: Path) -> list[str]:
    """Requires every SCHEMA_GUARDS constant to match the hash derived from its struct layout."""
    errors = []
    for struct, (constant, have, want) in derived_schema_hashes(root).items():
        if have.lower() != want.lower():
            errors.append(
                f"ABI-001 {struct}: {constant} is {have}, layout hash is {want}. "
                "Run `python3 scripts/check_invariants.py --fix-schema`."
            )
    return errors


def fix_schema_hashes(root: Path) -> int:
    """Rewrites stale SCHEMA_GUARDS constants in place to their layout-derived hashes."""
    derived = derived_schema_hashes(root)
    changed = 0
    for struct, (constant, have, want) in derived.items():
        if have.lower() == want.lower():
            continue
        pattern = re.compile(
            rf"(^comptime {constant}\b[^=\n]*=\s*(?:UInt64\()?)(0x[0-9A-Fa-f]+)",
            re.MULTILINE,
        )
        for top in ("packages", "modules", "runtime"):
            for path in sorted((root / top).rglob("*.mojo")):
                text = path.read_text(encoding="utf-8")
                updated, count = pattern.subn(rf"\g<1>{want}", text, count=1)
                if count:
                    path.write_text(updated, encoding="utf-8")
                    print(f"FIXED {path.relative_to(root).as_posix()}: {constant} {have} -> {want}")
                    changed += 1
    return changed


def check_schema_bumps(root: Path, base: str) -> list[str]:
    """Compares ABI header layouts in the working tree with the merge base of `base` and HEAD."""
    old_files, new_files = sources_since(root, base, "packages", "modules", "runtime", ABI_HEADER)
    if old_files == new_files:
        return []
    old, new = layout_definitions(old_files), layout_definitions(new_files)

    abi_structs = {name for name, _ in c_aggregates(strip_c_comments_and_strings(old_files.get(ABI_HEADER, "")))}
    guards = dict.fromkeys(sorted(abi_structs), "MALPHAS_ABI_VERSION")
    stop = frozenset(SCHEMA_GUARDS) - {"PhysicsWorld"}
    errors = []
    for struct, constant in guards.items():
        was, now = layout_of(struct, old, stop), layout_of(struct, new, stop)
        if struct in old and was != now and old.get(constant) == new.get(constant):
            edited = sorted(name for name in was.keys() | now.keys() if was.get(name) != now.get(name))
            errors.append(f"ABI-001 {struct}: layout changed ({', '.join(edited)}). Bump {constant} in the same change.")
    return errors


def check_public_api(root: Path, base: str) -> list[str]:
    """Requires a migration fragment when an export or a C SDK declaration is removed or changed."""
    breaks = breaking_changes(*sources_since(root, base, "packages", "sdk/include", "sdk/capi"))
    since = git(root, "merge-base", base, "HEAD").strip()
    notes = [root / p for p in changed_since(root, since, MIGRATION_NOTES) if re.search(r"/(?!_)[^/]+\.md$", p)]
    if any(note.is_file() and note.read_text(encoding="utf-8").strip() for note in notes):
        return []
    return [
        f"API-001 {path}: {'; '.join(changes)}. Describe the migration in {MIGRATION_NOTES}/<slug>.md; "
        "see docs/API_POLICY.md."
        for path, changes in breaks.items()
    ]


def _has_o3_coverage(root: Path, source: str, function: str) -> bool:
    """Whether `source` names a test that mentions `function` and that a pixi.toml command compiles at -O3."""
    marker = COVERAGE_RE.search(source)
    if not marker or not (root / marker[1]).is_file():
        return False
    commands = re.split(r"&&|\n", (root / "pixi.toml").read_text(encoding="utf-8").replace("\\\n", " "))
    return any("-O3" in c and marker[1] in c for c in commands) and re.search(
        rf"\b{function}\b", (root / marker[1]).read_text(encoding="utf-8")) is not None


def _reads_only_after_keep(local: str, indent: int, later: list[tuple[int, str]]) -> bool:
    """Whether a `keep(local)` runs before every later use. A keep inside a branch covers only that branch."""
    use = re.compile(rf"(\bkeep\(\s*)?\b{local}\b")
    kept_at, kept = None, False
    for level, line in later:
        indent = min(indent, level)
        if kept_at is not None and level < kept_at:
            kept_at = None
        first = use.search(line)
        if not first or kept_at is not None:
            continue
        if not first[1]:
            return False
        if not BRANCH_RE.search(line[:first.start()]):
            kept = True
            if level <= indent:
                return True
            kept_at = level
    return kept


def check_out_params(root: Path, allowed: dict[str, str] = OUT_PARAM_ALLOWED) -> tuple[list[str], list[str]]:
    """Requires `keep(local)` before the first use of a local whose address escaped as an untracked pointer."""
    errors, used = [], set()
    sources = {p: p.read_text(encoding="utf-8") for top in MOJO_ROOTS for p in sorted((root / top).rglob("*.mojo"))}
    aliases = {name for text in sources.values() for name in UNTRACKED_ALIAS_RE.findall(text)}
    untracked = re.compile(rf"\b(?:{'|'.join(sorted({'MutUntrackedOrigin'} | aliases))})\b")
    for path, text in sources.items():
        rel = path.relative_to(root).as_posix()
        if not untracked.search(text):
            continue
        raw, body = text.splitlines(), list(statements(text))
        # Each function holds the declaration of its locals and the locals that each pointer or address refers to.
        scopes: list[tuple[int, str, dict[str, str], dict[str, set[str]]]] = []
        for at, (start, end, indent, line) in enumerate(body):
            while scopes and indent <= scopes[-1][0]:
                scopes.pop()
            if definition := DEF_RE.match(line):
                scopes.append((indent, definition[1], {}, {}))
                continue
            if not scopes:
                continue
            level, function, local_vars, pointers = scopes[-1]
            # `unsafe_ptr()` on a Span or List points outside this frame.
            escaped = {
                scalar or array for scalar, array in LOCAL_ADDRESS_RE.findall(line)
                if scalar in local_vars or re.search(r"Array\b|StaticTuple\b", local_vars.get(array, ""))
            }
            copied = {name for name in COPIED_RE.findall(line) if name in pointers}
            declared = LOCAL_RE.findall(line)
            local_vars |= dict.fromkeys(declared, line)
            # `[]` loads the value, so the new local does not hold an address.
            if "[]" not in line:
                pointers |= dict.fromkeys(declared, escaped.union(*(pointers[name] for name in copied)))
            if not untracked.search(line):
                continue
            # The line can cast another argument. The pointer is cast when no comma separates it from the origin.
            for name in copied:
                if re.search(rf"\b{name}\b[^,]*{untracked.pattern}|{untracked.pattern}[^,]*\b{name}\b", line):
                    escaped |= pointers[name]
            rest = []
            for _, _, later_indent, later in body[at + 1:]:
                if later_indent <= level:
                    break
                rest.append((later_indent, later))
            for local in sorted(escaped):
                if _reads_only_after_keep(local, indent, rest):
                    continue
                if f"{function}:{local}" in allowed.get(rel, "").split():
                    used.add((rel, f"{function}:{local}"))
                elif not _has_o3_coverage(root, "\n".join(raw[max(start - 1, 0):end]), function):
                    errors.append(
                        f"MOJO-001 {rel}:{start + 1}: {function} passes the address of `{local}` as an untracked pointer. "
                        "Return by value, pass a MutAnyOrigin parameter, or name a test that pixi.toml runs at "
                        "-O3 with `# MOJO-001: tests/<file>.mojo`."
                    )
    stale = [f"{rel} {site}" for rel, sites in allowed.items() for site in sites.split() if (rel, site) not in used]
    return errors, stale


def check_cpu_counts(root: Path, allowed: set[tuple[str, str]] = CPU_COUNT_ALLOWED) -> tuple[list[str], list[str]]:
    """Requires sched_getaffinity in any PAL function that reads the CPU count. Cocoa sources (.m) are exempt."""
    errors, used = [], set()
    for path in sorted(p for p in (root / "pal").rglob("*") if p.suffix in {".c", ".h"}):
        rel = path.relative_to(root).as_posix()
        text = strip_c_comments_and_strings(path.read_text(encoding="utf-8"))
        functions = list(C_FUNCTION_RE.finditer(text))
        for call in CPU_COUNT_RE.finditer(text):
            owner = next((f for f in reversed(functions) if f.start() < call.start()), None)
            begin = owner.start() if owner else 0
            closing = re.compile(r"^\}", re.MULTILINE).search(text, call.end())
            if re.search(r"\bsched_getaffinity\s*\(", text[begin:closing.start() if closing else len(text)]):
                continue
            site = (rel, owner[1] if owner else "")
            if site in allowed:
                used.add(site)
                continue
            errors.append(
                f"PAL-001 {rel}:{text.count(chr(10), 0, call.start()) + 1}: raw CPU count ignores cpusets. "
                "Use sched_getaffinity and CPU_COUNT first, with sysconf as the fallback in the same function."
            )
    return errors, [" ".join(site) for site in sorted(allowed - used)]


def check_packages(root: Path) -> list[str]:
    names = {p.stem for p in (root / "packages").glob("*") if p.suffix == ".mojo" or any(p.rglob("*.mojo"))}
    return [
        f"PKG-001 packages/{name}: not an approved core library. Put genre and gameplay code under samples/."
        for name in sorted(names - CORE_PACKAGES)
    ]


def check_test_suites(root: Path) -> list[str]:
    """Requires a task, script, workflow or other test to name each Mojo or C suite in tests/."""
    tests = root / "tests"
    runners = [
        root / "pixi.toml", tests / "test_workbench.mojo", *tests.glob("test_*.py"), *tests.glob("*.sh"),
        *(root / "scripts").rglob("*.py"), *(root / ".github/workflows").glob("*.yml"),
    ]
    named = {name for p in runners if p.is_file() for name in re.findall(r"\btest_\w+", p.read_text(encoding="utf-8"))}
    suites = sorted([*tests.glob("test_*.mojo"), *tests.glob("test_*.c")])
    return [
        f"TEST-001 tests/{p.name}: nothing runs this suite. Add it to a task in pixi.toml, "
        "scripts/check_standalone_packages.py, scripts/verify_abi.py, tests/test_workbench.mojo or a test script."
        for p in suites if p.stem not in named
    ]


def check_user_raw_world(
    root: Path, budgets: dict[str, int] = USER_RAW_WORLD_BUDGETS
) -> tuple[list[str], list[str]]:
    """Enforces per-file ratchet budgets on `.raw()` and `.raw_mut()` in samples, examples, and starter templates."""
    files: list[Path] = []
    for folder in ("samples", "examples"):
        base = root / folder
        if base.is_dir():
            files.extend(sorted(base.rglob("*.mojo")))
    starter = root / "scripts/new_project.py"
    if starter.is_file():
        files.append(starter)
    counts: dict[str, int] = {}
    for file in files:
        rel = file.relative_to(root).as_posix()
        text = file.read_text(encoding="utf-8")
        if rel.endswith(".mojo"):
            text = strip_mojo_comments_and_strings(text)
        counts[rel] = len(RAW_WORLD_RE.findall(text))
    errors: list[str] = []
    stale: list[str] = []
    for rel, count in sorted(counts.items()):
        budget = budgets.get(rel, 0)
        if count > budget:
            errors.append(
                f"RAW-001 {rel}: {count} .raw()/.raw_mut() call(s) exceed budget {budget}. "
                "Use typed World APIs instead of raw world access in samples, examples, or templates."
            )
    for rel, budget in sorted(budgets.items()):
        actual = counts.get(rel, 0)
        if actual < budget:
            stale.append(f"{rel} ({actual} < {budget})")
    return errors, stale


def check_reachability(
    root: Path,
    unowned_owners: frozenset[str] = UNOWNED_OWNERS,
    unowned_cap: int = UNOWNED_SYMBOL_CAP,
) -> list[str]:
    """Requires a product to use each public symbol, live-struct method, and PAL header, or a dated exception."""
    unused, demo_only = reach_report(root)
    pal_unused = unused_pal_headers(root)
    file = root / REACH_EXCEPTIONS_FILE
    exceptions = json.loads(file.read_text(encoding="utf-8")) if file.is_file() else {}
    version = tomllib.loads((root / "pixi.toml").read_text(encoding="utf-8"))["workspace"]["version"]
    version_tuple = tuple(map(int, version.split(".")))

    non_demo_listed: set[str] = {
        s for owner, entry in exceptions.items() if not owner.startswith("demo:") for s in entry["symbols"]
    }
    demo_listed: set[str] = {
        s for owner, entry in exceptions.items() if owner.startswith("demo:") for s in entry["symbols"]
    }
    errors: list[str] = []

    for symbol, line in sorted(unused.items()):
        path, _, name = symbol.rpartition(":")
        if symbol not in non_demo_listed:
            errors.append(
                f"REACH-001 {path}:{line}: {name} is not used by the Player, Workbench, SDK, a project or a starter "
                f'template. Use it, delete it, or list "{symbol}" in {REACH_EXCEPTIONS_FILE}.'
            )
    for symbol, line in sorted(demo_only.items()):
        path, _, name = symbol.rpartition(":")
        if symbol not in demo_listed:
            errors.append(
                f"REACH-001 {path}:{line}: {name} is only used by a console demo program, not by a product. "
                f'Use it from a product, delete it, or list "{symbol}" under a "demo:<owner>" entry in {REACH_EXCEPTIONS_FILE}.'
            )
    for header, line in sorted(pal_unused.items()):
        if header not in non_demo_listed:
            errors.append(
                f"REACH-002 {header}:{line}: PAL header is not included by any product PAL source. "
                f'Include it from a host, delete it, or list "{header}" in {REACH_EXCEPTIONS_FILE}.'
            )

    unowned_total = 0
    for owner, entry in exceptions.items():
        symbols, until, reason = entry["symbols"], entry["until"], entry["reason"]
        until_tuple = tuple(map(int, until.split(".")))
        if owner.startswith("demo:"):
            errors += [
                f"REACH-001 {owner}: {symbol} is product-used, unused by demos, or gone. "
                f"Remove or recategorize it in {REACH_EXCEPTIONS_FILE}."
                for symbol in symbols if symbol not in demo_only
            ]
        else:
            if owner.startswith("unowned:"):
                unowned_total += len(symbols)
                if owner not in unowned_owners:
                    errors.append(
                        f"REACH-001 {owner}: new unowned exception group is forbidden. "
                        "Delete the symbols or assign a real task owner."
                    )
                if until_tuple > UNOWNED_MAX_UNTIL:
                    errors.append(
                        f"REACH-001 {owner}: unowned exception expires at {until}, beyond 0.3.1."
                    )
            for symbol in symbols:
                if symbol in demo_only:
                    errors.append(
                        f"REACH-001 {owner}: {symbol} is demo-only. Move it under a demo:<owner> entry in {REACH_EXCEPTIONS_FILE}."
                    )
                elif symbol not in unused and symbol not in pal_unused:
                    errors.append(
                        f"REACH-001 {owner}: {symbol} is used or gone. Remove it from {REACH_EXCEPTIONS_FILE}."
                    )
        if until_tuple <= version_tuple:
            errors.append(f"REACH-001 {owner}: expired at {version} with {len(symbols)} symbols. {reason}")

    if unowned_total > unowned_cap:
        errors.append(
            f"REACH-001 unowned: {unowned_total} symbols exceed frozen cap {unowned_cap}. "
            "Do not add new unowned symbols."
        )
    return errors


def check_versions(root: Path, sites: dict[str, str] = VERSION_SITES) -> list[str]:
    """Requires every copy of the engine version, and every archive that a guide names, to match pixi.toml."""
    version = tomllib.loads((root / "pixi.toml").read_text(encoding="utf-8"))["workspace"]["version"]
    errors = []
    for rel, pattern in sites.items():
        found = re.search(pattern, (root / rel).read_text(encoding="utf-8"), re.MULTILINE)
        if not found or found[1] != version:
            errors.append(f"VER-001 {rel}: {found[1] if found else 'no version'} where pixi.toml has {version}.")
    written = ", ".join(f"malphas-{family}{version}" for family in sorted(ARCHIVE_FAMILIES))
    for path in sorted({p for pattern in ARCHIVE_TEXT for p in root.glob(pattern)} - {root / ARCHIVE_HISTORY}):
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            errors += (
                f"VER-001 {path.relative_to(root).as_posix()}:{number}: `{name[0]}` is no release archive. "
                f"The packaging scripts write {written}."
                for name in ARCHIVE_RE.finditer(line) if name[1] not in ARCHIVE_FAMILIES or name[2] != version
            )
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root directory")
    parser.add_argument("--base", help="Git ref to compare layouts with (default: origin/main when it exists)")
    parser.add_argument("--fix-schema", action="store_true", help="Rewrite stale SCHEMA_GUARDS constants to derived hashes")
    args = parser.parse_args()
    root = args.root.resolve()

    if args.fix_schema:
        fixed = fix_schema_hashes(root)
        print(f"SCHEMA | updated={fixed}")
        return 0

    out_params, stale_params = check_out_params(root, OUT_PARAM_ALLOWED)
    cpu_counts, stale_counts = check_cpu_counts(root, CPU_COUNT_ALLOWED)
    raw_world, stale_raw_world = check_user_raw_world(root, USER_RAW_WORLD_BUDGETS)
    errors = [
        *out_params, *cpu_counts, *raw_world, *check_packages(root), *check_test_suites(root),
        *check_versions(root, VERSION_SITES), *check_derived_schema_hashes(root),
        *check_reachability(root),
        *(f"MOJO-001 {site}: needs no exception. Remove it from OUT_PARAM_ALLOWED." for site in stale_params),
        *(f"PAL-001 {site}: needs no exception. Remove it from CPU_COUNT_ALLOWED." for site in stale_counts),
        *(f"RAW-001 {site}: lower USER_RAW_WORLD_BUDGETS to match current usage." for site in stale_raw_world),
    ]
    base = args.base or "origin/main"
    try:
        git(root, "rev-parse", "--verify", "--quiet", f"{base}^{{commit}}")
    except subprocess.CalledProcessError:
        if args.base:
            parser.error(f"unknown base {base!r}")
        print(f"SKIP ABI-001 and API-001: {base} is not available; pass --base <ref>")
    else:
        errors += [*check_schema_bumps(root, base), *check_public_api(root, base)]

    for error in errors:
        print(f"FAIL {error}")
    print(f"{'FAIL' if errors else 'PASS'} INVARIANTS | failures={len(errors)} base={base}")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
