#!/usr/bin/env python3
"""Reject unversioned layouts, undocumented API breaks, suites that nothing runs, stale versions, and unsafe or unapproved code."""

from __future__ import annotations

import argparse
import functools
import hashlib
import itertools
import json
import re
import subprocess
import sys
import tomllib
from collections import Counter, defaultdict
from collections.abc import Iterator
from pathlib import Path

from api_surface import C_DEFINE_RE, Module, breaking_changes, c_aggregates, c_surface, split, statements
from check_hygiene import (
    C_TOKEN_RE, MOJO_TOKEN_RE, NON_NEWLINE_RE, strip_c_comments_and_strings, strip_mojo_comments_and_strings,
)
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
# Handles that keep the address of a page block outside their field types, with the structs and constants that lay the
# block out. The expression of a constant leads to the others that it uses.
BLOCK_LAYOUTS = {
    "SkinRuntime": ("_BLOCK_BYTES",),
    "PhysicsWorld": ("ContactManifold", "CONTACTS_PER_BODY", "MAX_PLANE_BODIES", "PhysicsHull", "PhysicsMesh"),
    "PhysicsMesh": ("MeshTriangle", "MeshNode"),
    "SolverArrays": (
        "ContactPatch", "PAIRS_PER_BODY", "PATCHES_PER_BODY", "CONTACT_COLORS", "CONTACT_TILE_ROWS", "SWEEP_COLUMNS",
        "STATE_FLOATS", "STATE_DQW", "STATE_QW", "TILE_WIDTH",
    ),
    "MalphasAudioWorld": ("FDTD_IR_MAX_LEN", "TILE_WIDTH"),
    "ClipVoices": ("AUDIO_CLIP_BYTES", "AUDIO_CLIP_VOICES"),  # The size to free, and the voices that a reset lays out again
    "MusicDeck": ("MUSIC_DECK_BYTES",),  # A reload keeps the pages of the decks
    "EditorIdTable": ("EditorIdSlot",),
    "HudBuffer": ("HudOverlay", "HudQuad", "_BUFFER_BYTES"),  # A reload keeps the HudOverlay of the ECS resource
    "PoseBlend": ("_BLEND_BYTES",),
    "EditorWorldState": ("TreeRow",),
    # A reload keeps the ECS resources that a world has. Each one is bytes behind a type hash.
    "World": (
        "SceneState", "GpuSlotTable", "MotionQueue", "CueQueue", "ClipQueue", "SceneRequest", "JointBankHandle",
        "LevelColliderBank", "CrossedCues", "InputRequest", "SettingsLink", "BodyContacts", "PoseHandovers",
    ),
    "JointBankHandle": ("SceneJoints",),
    "PhysicsJointBank": (
        "PhysicsJoint", "JointState", "JointDrive", "TreeLink", "TreeSpan", "PhysicsEvent", "Row", "TREE_ROWS", "NODE_ROWS",
    ),
    "EcsWorld": (
        "EntityRecord", "Archetype", "SparsePoolHeader", "ResourceSlot", "RelationEdge", "RelationTypeDesc",
        "OFF_ARCHETYPES", "OFF_ARCH_HASH", "OFF_WORLD_HOOKS", "OFF_OBSERVERS", "OFF_COMP_REGISTRY", "OFF_SPARSE_POOLS",
        "OFF_RESOURCES", "OFF_EVENT_CHANNELS", "OFF_ARENA_BLOCKS", "OFF_QUERY_SCRATCH", "OFF_FIELD_DESCS",
        "OFF_WORKER_CMD_COUNTS", "OFF_DEPTH_LEVEL_PTRS", "OFF_DEPTH_LEVEL_CAPS", "OFF_DEPTH_COUNTS", "OFF_DEPTH_CLEAN",
        "OFF_COMP_PLANAR_LAYOUTS", "OFF_COMP_NAMES", "OFF_FIELD_DEFAULTS",
        "WorldHookEntry", "ObserverEntry", "ComponentDesc", "FieldDesc", "CompPlanarLayout", "CompNameEntry", "EventChannel",
        "EventRecord", "DeferredCommand", "SlabHeader", "WavePlanHeader", "WaveBatch", "WaveOp",
        "SavedRecord",  # A resource block holds one until the project claims its type
        # Sizes, strides and columns that the world does not store. A new library frees and reads the blocks with its own.
        "POOL_ARCHETYPES_BYTES", "POOL_CMDS_BYTES", "POOL_CMD_PAYLOAD_BYTES", "POOL_EVENTS_BYTES", "SLAB_ARENA_BLOCK_BYTES",
        "MAX_SLAB_SCRATCH", "MAX_RELATION_TYPES", "MAX_DEPTH_LEVELS", "MAX_QUERY_CACHE_MATCHES", "ARCH_HASH_SLOTS",
        "SLAB_HEADER_BYTES", "SLAB_SMALL_BYTES", "SLAB_SMALL_2K_BYTES", "SLAB_MEDIUM_BYTES", "SLAB_LARGE_BYTES", "TILE_WIDTH",
        "COL_LOCAL_X", "COL_LOCAL_Y", "COL_LOCAL_Z", "COL_VEL_X", "COL_VEL_Y", "COL_VEL_Z", "COL_WORLD_X", "COL_WORLD_Y",
        "COL_WORLD_Z", "COL_SCALE_X", "COL_SCALE_Y", "COL_SCALE_Z", "COL_YAW", "COL_PACKED_META", "COL_GPU_SLOT", "COL_DATA_0",
        "IntegrateJobCtx",  # Its size places the slab scratch in the auxiliary block
        "MAX_ARCHETYPES",
        # Flags, masks and operation codes that the blocks hold. The new library reads them with its own values.
        "SLAB_FLAG_DIRECT_PAL", "SLAB_FLAG_COLD_DIRECT_PAL", "SLAB_FLAG_FIXED_TILES", "SLAB_FLAG_HAS_SYNCED_ENTS",
        "SLAB_FLAG_KINEMATICS_ALL",
        "COMP_TRANSFORM", "COMP_VELOCITY", "COMP_WORLD", "COMP_RENDER", "COMP_HIERARCHY", "COMP_PREFAB", "COMP_DISABLED",
        "COMP_DATA",
        "COMP_FLAG_UNBOUND", "COMP_FLAG_INCOMPLETE", "COMP_FLAG_REPORTED", "COMP_FLAG_RETIRED", "COMP_FLAG_FOREIGN",
        "COMP_FLAG_RENAMED", "COMP_FLAG_PENDING", "COMP_FLAG_SHARED",
        "STORAGE_PLANAR_SOA", "STORAGE_TABLE_BLOB", "STORAGE_SPARSE_SET", "STORAGE_TAG_ZERO", "STORAGE_TABLE_COLD",
        "STORAGE_TABLE_PLANAR_SOA",
        "RESOURCE_HELD", "RESOURCE_SESSION", "RESOURCE_PENDING",
        "RESOURCE_DROP", "RESOURCE_HASH", "RESOURCE_SAVE",  # A slot keeps the `op_fn` of the build that wrote its value
        "WAVE_CHAIN", "WAVE_SAME_PARENT", "WAVE_FANOUT_1", "WAVE_FANOUT_2", "WAVE_ROOT_COPY", "WAVE_ROOT_CHAIN",
        "WAVE_FANOUT_K",
        "CMD_DESPAWN", "CMD_ADD_COMP", "CMD_REMOVE_COMP", "CMD_SET_POS", "CMD_SPAWN", "CMD_REPARENT",
        "CMD_DESPAWN_RECURSIVE", "CMD_SET_BLOB", "CMD_SET_SPARSE", "CMD_ADD_RELATION", "CMD_REMOVE_RELATION",
        "CMD_SEND_EVENT",
        "ENTITY_FLAG_QUEUED", "ENTITY_FLAG_POSITION_SYNCED",
        "REL_FLAG_EXCLUSIVE", "REL_FLAG_ON_DELETE_REMOVE", "REL_FLAG_ON_DELETE_CASCADE",
        "DTYPE_F32", "DTYPE_F64", "DTYPE_I32", "DTYPE_U32", "DTYPE_I64", "DTYPE_U64", "DTYPE_I16", "DTYPE_U16", "DTYPE_I8",
        "DTYPE_U8", "DTYPE_OPAQUE_POD", "DTYPE_BOOL",
        "FIELD_FLAG_COLD", "FIELD_FLAG_GPU_POD", "FIELD_FLAG_PLANAR_SOA", "FIELD_FLAG_UI_SLIDER", "FIELD_FLAG_UI_COLOR",
        "FIELD_FLAG_UI_ANGLE", "FIELD_FLAG_UI_READONLY", "FIELD_FLAG_UI_VEC3_GROUP", "FIELD_FLAG_UI_CHECKBOX",
        "FIELD_LEAF_SHIFT",
        "ARCH_FLAG_ADAPTIVE_PLANAR", "OBS_ON_ADD", "OBS_ON_REMOVE", "OBS_ON_SET", "RESIDENCY_CPU_HOT",
        "HOOK_MASK_DYN_SENTINEL", "ENTITY_GEN_MASK", "INVALID_GPU_SLOT", "INVALID_SPARSE_SLOT",
        "ENTITY_PAIR_FLAG", "REL_ISA",  # `Archetype.prefab_pair` keeps `make_schema_pair(REL_ISA, prefab_id)` across reloads
        "MAX_COMPONENTS",  # Bounds the component IDs that the new library accepts
        "MAX_PLANAR_SOA_LEAVES",  # Decides whether the columns of a component are planar
    ),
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
ARCHIVE_RE = re.compile(r"(dist[/\\])?\bmalphas-((?:[a-z]+-)*)(\d+\.\d+\.\d+)")
RELEASE_TAG_RE = re.compile(r"releases/download/([^/\s]+)/")
SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+$")

# Enclosing function of each raw CPU count that predates the affinity rule.
CPU_COUNT_ALLOWED: set[tuple[str, str]] = set()

# `function:local` sites that predate MOJO-001. Most pass an any-origin argument in the same call or only write
# through the pointer. Remove entries as sites are fixed; do not add new ones.
OUT_PARAM_ALLOWED = {
    "modules/audio/modal_synth.mojo": "audio_mount_default_acoustics:out_sz",
    "modules/sim_runtime/project_manifest.mojo": "read_project_manifest:path read_project_manifest:bytes",
    "packages/physics/contact_tiles.mojo": "prepare_tiles:blank",
}

RAW_WORLD_RE = re.compile(r"\.raw(?:_mut)?\s*\(")

IDENT_RE = re.compile(r"[A-Za-z_]\w*")
STRUCT_RE = re.compile(r"(?:struct|enum|union)\s+(\w+)")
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

# What the engine promises to hosts, projects and saved files. --fix-schema derives every value that the sources
# decide. A person writes the mirrors, the thread and memory of a callback, and the tests that prove a claim.
CONTRACTS = {name: f"docs/contracts/{name}.json" for name in ("abi", "formats", "components", "limits")}
ABI_TABLES = ("structs", "callbacks", "constants")
STOLAS_HEADER = "deps/stolas/pal/stolas_abi.h"
# Every constant of these headers needs a row, and every struct and callback type of the first one.
BOUNDARY_HEADERS = (ABI_HEADER, "pal/pal_stream.h", STOLAS_HEADER)
SCENE_IDS = "modules/sim_runtime/scene_ids.mojo"
# Files whose types and constants the others import.
PROJECT_IO = "modules/sim_runtime/project_manifest.mojo"
SHARED_SOURCES = (*BOUNDARY_HEADERS, "runtime/abi/host.mojo", "runtime/abi/constants.mojo", PROJECT_IO)
THREADS, MEMORY = ("tick", "any"), ("call", "pages", "poll", "generation", "renderer")
# Kind and bytes of each scalar. Mojo passes an address as an integer, so a pointer and a UInt64 are both `u8`.
SCALARS = {
    "uint64_t": "u8", "uint32_t": "u4", "uint16_t": "u2", "uint8_t": "u1", "int32_t": "i4", "float": "f4", "char": "u1",
    "UInt64": "u8", "UInt32": "u4", "UInt16": "u2", "UInt8": "u1", "Int64": "i8", "Int32": "i4", "Float32": "f4",
}
# A layout has a byte for each byte of its type: the index here of the scalar that starts there, or 0.
SCALAR_KINDS = ("", *dict.fromkeys(SCALARS.values()))
# DTYPE_* of packages/ecs/registry.mojo, with DTYPE_BYTES for an array.
FIELD_CODES = {"f4": 1, "i4": 3, "u4": 4, "i8": 5, "u8": 6, "u2": 8, "u1": 10, "[]": 11}
POINTER_RE = re.compile(r".*\*.*|(?:Optional \[ )?(?:Opaque)?Pointer\b.*")
MAX_SCHEMA_LEAVES = 32  # Of packages/ecs/planar_meta.mojo. Beyond it, a component is `COMP_FLAG_INCOMPLETE`.
ARRAY_RE = re.compile(r"(?:Array|StaticTuple) \[ (.+) , ([^,]+) \]|(\w+) \[ ([^]]+) \](.*)")
PYTHON_CONSTANT_RE = re.compile(r"^(\w+) = ([^#\n]+)", re.MULTILINE)
# Without macros that expand to a compiler attribute.
C_VALUE_RE = re.compile(r"^[ \t]*(?:#[ \t]*define|static const uint)[ \t]+(\w+)[ \t=]+(?!__)(\S[^;\n]*)", re.MULTILINE)


def layout_definitions(files: dict[str, str]) -> dict[str, set[str]]:
    """Maps each struct to its fields and each enum or union to its cases, in order, and each constant to its value."""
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
            elif struct and indent == 4 and line.startswith(("var ", "case ")):
                fields[struct].append(line)
        for name, body in fields.items():
            found.setdefault(name, set()).add("; ".join(body))
    return found


def layout_of(name: str, defs: dict[str, set[str]], stop: frozenset[str]) -> dict[str, set[str]]:
    """Collects `name` and every struct or constant its fields or its block refer to, except types with their own guard."""
    layout: dict[str, set[str]] = {}
    pending = [name]
    while pending:
        item = pending.pop()
        if item in defs and item not in layout and (item == name or item not in stop):
            layout[item] = defs[item]
            pending += (ref for body in defs[item] for ref in IDENT_RE.findall(body))
            pending += BLOCK_LAYOUTS.get(item, ())
    return layout


def definitions_by_owner(files: dict[str, str]) -> defaultdict[str, dict[str, set[str]]]:
    """Maps a guard or block owner to the definitions it can use. The Workbench reuses names of ECS commands, so EcsWorld
    only sees packages/."""
    packages = layout_definitions({path: text for path, text in files.items() if path.startswith("packages/")})
    everywhere = layout_definitions({path: text for path, text in files.items() if not path.startswith("packages/")})
    for name, bodies in packages.items():
        everywhere.setdefault(name, set()).update(bodies)
    return defaultdict(lambda: everywhere, EcsWorld=packages)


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
    defs = definitions_by_owner(files)
    stop = frozenset(SCHEMA_GUARDS) - {"PhysicsWorld"}
    constants = set(SCHEMA_GUARDS.values())
    out: dict[str, tuple[str, str, str]] = {}
    for struct, constant in SCHEMA_GUARDS.items():
        if struct not in defs[struct]:
            continue
        layout = {k: sorted(v) for k, v in layout_of(struct, defs[struct], stop).items() if k not in constants}
        want = "0x" + hashlib.sha256(json.dumps(layout, sort_keys=True).encode()).hexdigest()[:16].upper()
        pattern = re.compile(rf"^comptime {constant}\b[^=\n]*=\s*(?:UInt64\()?(0x[0-9A-Fa-f]+)", re.MULTILINE)
        have = next((m[1] for text in files.values() if (m := pattern.search(text))), "missing")
        out[struct] = (constant, have, want)
    return out


def missing_block_symbols(root: Path) -> list[str]:
    """Names each BLOCK_LAYOUTS symbol without a definition. A hash derived without it would leave its block out."""
    defs = definitions_by_owner(_schema_files(root))
    return [
        f"ABI-001 {owner}: BLOCK_LAYOUTS names {symbol}, which is not defined. Update BLOCK_LAYOUTS in {Path(__file__).name}."
        for owner, symbols in BLOCK_LAYOUTS.items() for symbol in (owner, *symbols) if symbol not in defs[owner]
    ]


def check_derived_schema_hashes(root: Path) -> list[str]:
    """Requires every SCHEMA_GUARDS constant to match the hash derived from its struct layout."""
    if errors := missing_block_symbols(root):
        return errors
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


class Source:
    """The structs, callback types and constants of one header, shader, Mojo or Python file."""

    def __init__(self, path: str, text: str) -> None:
        self.text, self.constants = text, {}
        self.structs: dict[str, tuple[tuple[str, str], ...]] = {}  # Name and type of each field
        self.callbacks: dict[str, tuple[list[str], str]] = {}  # Types of the parameters and the result
        self.aligned: dict[str, int] = {}
        if path.endswith(".mojo"):
            self._read_mojo(text)
        elif path.endswith(".py"):
            self.constants = dict(PYTHON_CONSTANT_RE.findall(text))
        else:
            self.constants = dict(C_VALUE_RE.findall(strip_c_comments_and_strings(text)))
            if path.endswith(".h"):
                self._read_header(text)

    def _read_mojo(self, text: str) -> None:
        lines = [line for _, _, indent, line in statements(text) if not indent]
        self.constants = dict(match.groups() for line in lines if (match := COMPTIME_RE.match(line)))
        for name, surface in Module(text).surfaces.items():
            head = surface.members[""][0]
            if head.kind == "struct":
                self.structs[name] = tuple((field.name, field.type) for field in surface.fields)
            elif head.kind == "def":
                self.callbacks[name] = [p.type for p in head.params], (head.result.split("-> ") + ["None"])[1]
            elif head.result.startswith("def ("):
                params, _, result = head.result.removeprefix("def (").partition(") thin abi ( ) -> ")
                self.callbacks[name] = split(params, ","), result

    def _read_header(self, text: str) -> None:
        for name, layouts in c_surface(text).items():
            kind, fields, result = next(iter(layouts))
            if kind == "function pointer":
                self.callbacks[name] = [param for _, param in fields], result
            elif kind.startswith("struct"):
                align = re.search(r"ALIGN \( (\d+)", kind)
                self.structs[name], self.aligned[name] = fields, int(align[1]) if align else 1


class Sources(dict[str, Source]):
    """Parses each file once. A name is looked up in the file that uses it, then in SHARED_SOURCES."""

    def __init__(self, root: Path) -> None:
        super().__init__()
        self.root = root

    def __missing__(self, path: str) -> Source:
        file = self.root / path
        self[path] = Source(path, file.read_text(encoding="utf-8") if file.is_file() else "")
        return self[path]

    def has(self, site: str) -> bool:
        """False only for a file of a submodule that is not checked out."""
        return not site.startswith("deps/") or (self.root / site.split(":")[0]).is_file()

    def defines(self, kind: str, site: str) -> bool:
        """Whether a file still has a symbol. A submodule that is not checked out cannot show that it is gone."""
        path, name = site.split(":")
        absent = path.startswith("deps/") and not any(self.root.joinpath(*path.split("/")[:2]).glob("*"))
        return absent or name in getattr(self[path], kind)

    def find(self, table: str, name: str, path: str):
        tables = (getattr(self[p], table) for p in (path, *SHARED_SOURCES))
        return next((found[name] for found in tables if name in found), None)

    def number(self, text: str, path: str) -> int:
        """Value of an integer constant expression."""
        def value(word: re.Match) -> str:
            if word[0][0].isdigit():
                return str(int(word[0].rstrip("uUlL"), 0))
            constant = self.find("constants", word[0], path)
            return f"({self.number(constant, path)})" if constant else ""  # A cast such as UInt64(...)

        digits = re.sub(r"\w+", value, text)
        if not re.search(r"\d", digits) or not re.fullmatch(r"[\d\s+*/()<|-]+", digits):
            raise ValueError(f"{path}: `{text}` is not an integer constant")
        return eval(re.sub(r"/\s*/|/", "//", digits), {"__builtins__": {}})

    def value(self, site: str) -> int | None:
        """Value of the constant that `file:symbol` defines, or None when it is gone."""
        path, name = site.split(":")
        text = self[path].constants.get(name)
        return None if text is None else self.number(text, path)

    def scalars(self, text: str, path: str) -> tuple[int, bytes]:
        """Alignment and layout of a C or Mojo type, as SCALAR_KINDS describes it. Bytes stay fast for an array of 65,536
        structs, which has over a million scalars."""
        text = text.replace("const ", "")
        kind = SCALARS.get(text)
        if not kind and (POINTER_RE.fullmatch(text) or self.find("callbacks", text, path)):
            kind = "u8"
        if kind:
            return int(kind[1]), bytes([SCALAR_KINDS.index(kind)]).ljust(int(kind[1]), b"\0")
        if array := ARRAY_RE.fullmatch(text):
            align, inner = self.scalars(array[1] or array[3] + array[5], path)
            return align, inner * self.number(array[2] or array[4], path)
        align, layout = self.find("aligned", text, path) or 1, bytearray()
        for _, _, at, own, inner in self.members(text, path):
            layout += bytes(at - len(layout)) + inner
            align = max(align, own)
        return align, bytes(layout) + bytes(-len(layout) % align)

    def members(self, name: str, path: str) -> Iterator[tuple[str, str, int, int, bytes]]:
        """Yields the name, type, offset, alignment and layout of each field of a struct."""
        fields, size = self.find("structs", name, path), 0
        if fields is None:
            raise ValueError(f"{path}: unknown type {name}")
        for field, text in fields:
            align, inner = self.scalars(text, path)
            size += -size % align
            yield field, text, size, align, inner
            size += len(inner)

    def fields(self, name: str, path: str) -> dict[str, tuple[int, str]]:
        """Offset and kind of each field of a struct. An array or a nested struct has its scalar count in brackets."""
        out = {}
        for field, text, at, _, inner in self.members(name, path):
            kinds = [kind for i, kind in enumerate(SCALAR_KINDS) if i and i in inner]
            kind = kinds[0] if len(kinds) == 1 else text.split(" [")[0]
            count = len(inner) - inner.count(0)
            out[field] = at, kind if count == 1 else f"{kind}[{count}]"
        return out

    def layout(self, site: str) -> str:
        path, name = site.split(":")
        return " ".join(f"{field}:{kind}@{at}" for field, (at, kind) in self.fields(name, path).items())

    def leaves(self, text: str, path: str) -> int:
        """`_count_leaves` of packages/ecs/planar_meta.mojo, where an array is one leaf."""
        if text in SCALARS or POINTER_RE.fullmatch(text) or ARRAY_RE.fullmatch(text):
            return 1
        return sum(self.leaves(member[1], path) for member in self.members(text, path))

    def signature(self, site: str) -> str:
        path, name = site.split(":")
        if name not in self[path].callbacks:
            return "missing"
        params, result = self[path].callbacks[name]
        kinds = [SCALAR_KINDS[self.scalars(text, path)[1][0]] for text in params]
        returned = "none" if result in ("void", "None") else SCALAR_KINDS[self.scalars(result, path)[1][0]]
        return f"{returned}({','.join(kinds)})"


def component_hash(name: str, fields: dict[str, tuple[int, str]]) -> str:
    """The value of `schema_hash_of` in packages/ecs/planar_meta.mojo, which scene files carry."""
    data = name.encode()
    for field, (at, kind) in fields.items():
        count = int((re.findall(r"\[(\d+)\]", kind) or [1])[0])
        code = FIELD_CODES["[]" if count > 1 else kind]
        data += field.encode() + b"".join(n.to_bytes(8, "little") for n in (code, int(kind[1]) * count, at))
    value = 0xCBF29CE484222325
    for byte in data:
        value = (value ^ byte) * 0x100000001B3 % (1 << 64)
    return f"0x{value | 1:016X}"


def saved_components(src: Sources) -> dict[str, dict]:
    """Derives the row of every PersistedComponent of the engine."""
    rows = {}
    for file in sorted(p for top in ("packages", "modules") for p in (src.root / top).rglob("*.mojo")):
        text, path = file.read_text(encoding="utf-8"), file.relative_to(src.root).as_posix()
        for name in src[path].structs if "PersistedComponent" in text else ():
            head = rf"^struct {name}\([^)]*\bPersistedComponent\b[^)]*\):"
            label = r'(?:(?!^\S).)*?COMPONENT_NAME: StaticString = "([^"]+)"'
            if not (saved := re.search(head + label, text, re.MULTILINE | re.DOTALL)):
                continue
            fields = src.fields(name, path)
            planar = 0 < len(fields) <= 16 and not any("[" in kind for _, kind in fields.values())
            module = path.split("/", 1)[1].removesuffix(".mojo").replace("/", ".")
            rows[saved[1]] = {
                "type": f"{path}:{name}", "storage": "planar" if planar else "blob" if fields else "tag",
                "hash": component_hash(f"{module}.{name}", fields), "fields": src.layout(f"{path}:{name}"),
            }
            if former := re.search(head + r'(?:(?!^\S).)*?FORMER_NAMES: StaticString = "([^"]*)"', text, re.MULTILINE | re.DOTALL):
                rows[saved[1]]["former"] = former[1]
            if (leaves := src.leaves(name, path)) > MAX_SCHEMA_LEAVES:
                rows[saved[1]]["leaves"] = leaves
    return rows


def abi_surface(abi: dict) -> dict[str, dict]:
    """What a host, a core and a project library must agree on, besides the version. A C-only constant is not in it."""
    keys = ("fields", "type", "value", "thread", "memory")
    shared = {name: row for name, row in abi["constants"].items() if row.get("mojo") and name != "MALPHAS_ABI_VERSION"}
    rows = abi["structs"] | abi["callbacks"] | shared
    return {name: {key: row[key] for key in keys if key in row} for name, row in rows.items()}


def derive_contracts(src: Sources, tables: dict[str, dict]) -> dict[str, dict]:
    """Returns the tables with every value that the sources decide. The hand-written ones stay as they are."""
    out = json.loads(json.dumps(tables))
    abi = out["abi"]
    if not src.has(STOLAS_HEADER):  # ABI-005 ties the table to the commit of the submodule.
        src[STOLAS_HEADER].constants = {
            name: str(row["value"]) for name, row in abi["constants"].items() if row["c"] == STOLAS_HEADER
        }
    for header in BOUNDARY_HEADERS:
        for name in src[header].constants:
            abi["constants"].setdefault(name, {"c": header})
    for table in ABI_TABLES[:2]:
        for name in getattr(src[ABI_HEADER], table):
            abi[table].setdefault(name, {"c": ABI_HEADER})
    abi["version"] = src.value(f"{ABI_HEADER}:MALPHAS_ABI_VERSION")
    for table in ABI_TABLES:
        for name, row in list(abi[table].items()):
            path, site = row["c"], f"{row['c']}:{name}"
            if table != "constants" and not src.has(path):
                continue
            if name not in getattr(src[path], table):
                del abi[table][name]
            elif table == "structs":
                row["size"], row["fields"] = len(src.scalars(name, path)[1]), src.layout(site)
            elif table == "callbacks":
                row["type"] = src.signature(site)
            else:
                row["value"] = src.value(site)
    surface = json.dumps(abi_surface(abi), sort_keys=True)
    abi["hash"] = "0x" + hashlib.sha256(surface.encode()).hexdigest()[:16].upper()
    for row in (*out["formats"].values(), *out["limits"].values()):
        for sites in (row.get("version", {}), row["at"]):
            sites.update({site: src.value(site) for site in sites})
        for site in row.get("layouts", ()):
            row["layouts"][site] = src.layout(site)
    known, out["components"] = out["components"], saved_components(src)
    for name, row in out["components"].items():
        row["released"] = known.get(name, {}).get("released", [])
    return out


def layout_differences(a: bytes, b: bytes) -> Iterator[str]:
    """The offset and kind of each scalar that only one of two layouts has."""
    for at, pair in enumerate(itertools.zip_longest(a, b, fillvalue=0) if a != b else ()):
        if pair[0] != pair[1]:
            yield from (f"{at}: {kind}" for kind in sorted(SCALAR_KINDS[i] for i in pair if i))


def mirror_errors(src: Sources, table: str, name: str, row: dict, site: str) -> str:
    """How the Mojo declaration at `site` differs from the C one, or an empty string."""
    path, mirror = site.split(":")
    if table != "structs":
        have, want = (src.value(site), row["value"]) if table == "constants" else (src.signature(site), row["type"])
        return "" if have == want else f"{have} where {name} is {want}"
    if mirror not in src[path].structs:
        return f"missing, and {name} has {row['size']} bytes"
    want, have = src.scalars(name, row["c"])[1], src.scalars(mirror, path)[1]
    named = {at: field for field, (at, kind) in src.fields(name, row["c"]).items() if "[" not in kind}
    wrong = list(itertools.islice(layout_differences(want, have), 4))
    for field, (at, _) in src.fields(mirror, path).items():
        if named.get(at, field).removesuffix("_ptr") != re.sub(r"_(?:ptr|fn)$", "", field):
            wrong.append(f"{at}: {named[at]} is {field}")
    sizes = f"{len(have)} bytes for {len(want)} of {name}"
    return f"{sizes}; {', '.join(wrong[:4])}" if wrong or len(have) != len(want) else ""


def check_mirrors(src: Sources, abi: dict) -> list[str]:
    """Compares each Mojo declaration with its C one, and requires the promises that a callback states."""
    errors = []
    for table in ABI_TABLES:
        for name, row in abi[table].items():
            if "mojo" not in row:
                errors.append(f"ABI-002 {name}: list its Mojo copies in `mojo`, or [] when only C reads it.")
            if table != "constants" and not src.has(row["c"]):
                continue
            for site in filter(src.has, row.get("mojo", ())):
                if wrong := mirror_errors(src, table, name, row, site):
                    errors.append(f"ABI-002 {site}: {wrong}")
    for name, row in abi["callbacks"].items():
        if row["type"].count(",") > 3 or row.get("thread") not in THREADS or row.get("memory") not in MEMORY:
            errors.append(f"ABI-003 {name}: takes at most 4 arguments, {THREADS=} and {MEMORY=}.")
    return errors


@functools.cache
def strip_comments(text: str, c_like: bool) -> str:
    """Blanks comments, and Mojo or Python docstrings, and keeps every other literal."""
    def blank(match: re.Match[str]) -> str:
        opens_line = not text[text.rfind("\n", 0, match.start()) + 1:match.start()].strip()
        docstring = not c_like and opens_line and match[0].startswith(('"""', "'''"))
        return NON_NEWLINE_RE.sub(" ", match[0]) if docstring or match[0][0] in "#/" else match[0]

    return (C_TOKEN_RE if c_like else MOJO_TOKEN_RE).sub(blank, text)


def function_body(text: str, name: str) -> str:
    """The text of a Mojo, Python or C function, up to the next line that starts at its indent."""
    head = rf"^([ \t]*)(?:def|fn) {name}\b|^\w[^;={{}}#]*?\b{name}\s*\([^;{{}}]*\)\s*\{{"
    if not (found := re.search(head, text, re.MULTILINE)):
        return ""
    end = re.compile(rf"^{found[1] or ''}(?=[^\s)#])", re.MULTILINE).search(text, found.end())
    return text[found.start():end.start() if end else len(text)]


def check_evidence(src: Sources, tables: dict[str, dict]) -> list[str]:
    """Requires equal copies of a constant, fixtures with their bytes, and tests that contain what a row claims."""
    bound = set(re.findall(r"\w+", strip_mojo_comments_and_strings(src[SCENE_IDS].text)))
    errors = [
        f"COMP-002 {name}: {SCENE_IDS} no longer binds {old}, which released scenes carry."
        for name, row in tables["components"].items() for old in row["released"] if old not in bound | {row["hash"]}
    ]
    for table in ("formats", "limits"):
        for name, row in tables[table].items():
            groups = [row["at"]] if table == "limits" else [row["version"], *row.get("same", ())]
            for sites in groups:
                values = [(row["at"] | row.get("version", {}))[site] for site in sites]
                if None in values or len(set(values)) != 1:
                    errors.append(f"DATA-001 {table}.{name}: copies differ or are gone: {dict(zip(sites, values))}")
            for path, digest in row.get("fixtures", {}).items():
                file = src.root / path
                if not file.is_file() or hashlib.sha256(file.read_bytes()).hexdigest() != digest:
                    errors.append(f"DATA-002 {path}: missing or changed. No later build writes this file.")
            for case, claim in row["evidence"].items():
                if claim is None:
                    continue
                if len(claim) < 2 or not all(token.strip() for token in claim):
                    errors.append(f"DATA-003 {table}.{name}.{case}: {claim} needs a test and the text that proves the claim.")
                    continue
                path, function = claim[0].split(":")
                body = function_body(strip_comments(src[path].text, not path.endswith((".mojo", ".py"))), function)
                if not body or any(token not in body for token in claim[1:]):
                    errors.append(f"DATA-003 {table}.{name}.{case}: the code of {claim[0]} does not contain {claim[1:]}")
    return errors


def abi_breaks(old: dict, new: dict) -> list[str]:
    """Requires one bump per release. Until that release, later changes refine the version that made it."""
    was, now = abi_surface(old), abi_surface(new)
    version, released = new["version"], new["released"]
    errors = []
    if old["version"] == version == released:
        errors = [
            f"ABI-001 {name}: was {json.dumps(row)}. Bump MALPHAS_ABI_VERSION in the same change."
            for name, row in was.items() if now.get(name) != row
        ]
    elif old["version"] != version and was == now:
        errors.append("ABI-001 MALPHAS_ABI_VERSION changed and the surface did not.")
    if not old["version"] <= version <= released + 1 or released not in (old["released"], old["version"]):
        errors.append(f"ABI-004 version {version} with {released} released: one bump per release, and none back.")
    return errors


def widens(old: str, new: str) -> bool:
    """`ecs_field_fits` of packages/ecs/world_migrate.mojo, for the kinds of a contract table."""
    if old == new or not new or "[" in old + new or old[0] == "f":
        return old == new
    bits, wide = int(old[1]) * 8, int(new[1]) * 8
    return bits <= 24 if new[0] == "f" else wide > bits and (new[0] == "i" or old[0] == "u")


def lost_values(name: str, was: dict, rows: dict[str, dict]) -> set[str]:
    """What the migration cannot carry from a saved component. A current name wins over a former one."""
    now = rows.get(name) or next((row for row in rows.values() if name in row.get("former", "").split()), None)
    if now is None:
        return {"its name"}
    former, fields = now.get("former", "").split(), dict(re.findall(r"(\S+):(\S+)@", now["fields"]))
    if was["hash"] != now["hash"] and ("leaves" in was or "leaves" in now):
        return {f"every field, because a type with over {MAX_SCHEMA_LEAVES} leaves does not migrate"}
    kinds, renamed = dict(re.findall(r"(\S+):(\S+)@", was["fields"])), {}
    for old, new in (word[1:].split("=") for word in former if word[0] == "."):
        if old in kinds and new not in kinds and new not in renamed.values():  # `_rename_field` keeps the field that has the name
            renamed[old] = new
    lost = {old for old, kind in kinds.items() if not widens(kind, fields.get(old) or fields.get(renamed.get(old), ""))}
    return lost | set(was.get("former", "").split()) - set(former) | set(was["released"]) - set(now["released"])


def row_sites(name: str, row: dict, field: str) -> set[str]:
    return {f"{row['c']}:{name}"} if field == "c" and "c" in row else set(row.get(field, ()))


def lost_mirrors(src: Sources, old: dict[str, dict], new: dict[str, dict]) -> list[str]:
    """The copies that a row no longer compares while their file still defines them."""
    errors = []
    for table in (*ABI_TABLES, "formats", "limits"):
        was, now = (tables["abi"][table] if table in ABI_TABLES else tables[table] for tables in (old, new))
        kind = table if table in ABI_TABLES else "constants"
        for name, row in was.items():
            kept = now.get(name, {})
            # Once the C declaration is gone, a deleted row has nothing to compare its Mojo copies with.
            for field in ("c", "mojo", "at", "version") if kept else ("c",):
                for site in sorted(row_sites(name, row, field) - row_sites(name, kept, field)):
                    if src.defines(kind, site):
                        errors.append(f"DATA-005 {table}.{name}: `{field}` lost the copy {site}, which still exists.")
            for group in row.get("same", ()) if kept else ():
                live = {site for site in group if src.defines(kind, site)}
                if len(live) > 1 and not any(live <= set(other) for other in kept.get("same", ())):
                    errors.append(f"DATA-005 {table}.{name}: `same` no longer compares {', '.join(sorted(live))}.")
    return errors


def magics(row: dict) -> dict[str, int | None]:
    return {site: value for site, value in row["at"].items() if "MAGIC" in site.split(":")[1]}


def magic_changed(old: dict[str, int | None], new: dict[str, int | None]) -> bool:
    """A magic may move to another constant, but a site that stays keeps its value."""
    return any(new[site] != value if site in new else value not in new.values() for site, value in old.items())


def lost_promises(src: Sources, old: dict[str, dict], new: dict[str, dict]) -> list[str]:
    """What the tables of the merge base state and these no longer do. A new row is no loss."""
    errors = abi_breaks(old["abi"], new["abi"]) + lost_mirrors(src, old, new)
    for name, was in old["components"].items():
        if lost := lost_values(name, was, new["components"]):
            errors.append(f"COMP-001 {name}: saved scenes lose {', '.join(sorted(lost))}. Keep each field, or name it in FORMER_NAMES.")
    claims = Counter(word for row in new["components"].values() for word in {*row.get("former", "").split()} if word[0] != ".")
    errors += [f"COMP-001 {name}: {count} types have it in FORMER_NAMES. Keep it in one." for name, count in claims.items() if count > 1]
    for table in ("formats", "limits"):
        for name, was in old[table].items():
            now = new[table].get(name)
            if now is None:
                if table == "formats" or any(src.value(site) is not None for site in was["at"]):
                    errors.append(f"DATA-005 {table}.{name}: left the table.")
                continue
            before, after = (max(value or 0 for value in row.get("version", {0: 0}).values()) for row in (was, now))
            if after <= before and was.get("layouts", {}).items() - now.get("layouts", {}).items():
                errors.append(f"DATA-004 {name}: the layout changed and its version did not go up.")
            if after < before:
                errors.append(f"DATA-005 {table}.{name}: the version went from {before} back to {after}.")
            if after <= before and magic_changed(magics(was), magics(now)):
                errors.append(f"DATA-005 {table}.{name}: the magic changed and its version did not go up.")
            lost = {f for f, d in was.get("fixtures", {}).items() if now.get("fixtures", {}).get(f) != d}
            lost |= {case for case, claim in was["evidence"].items() if claim and not now["evidence"].get(case)}
            errors += [f"DATA-005 {table}.{name}: lost {item}" for item in sorted(lost)]
    return errors


def table_text(table: dict, indent: str = "") -> str:
    """One line for each row, so that a diff shows which promise moved."""
    lines = []
    for key, value in table.items():
        text = table_text(value, indent + "  ") if key in ABI_TABLES else json.dumps(value)
        lines.append(f"{indent}  {json.dumps(key)}: {text}")
    return "{\n" + ",\n".join(lines) + f"\n{indent}}}"


def check_contracts(root: Path, base: str | None = None, fix: bool = False) -> list[str]:
    """Compares docs/contracts with the sources, and with the tables at the merge base of `base` and HEAD."""
    errors, src = [], Sources(root)
    try:
        tables = {name: json.loads((root / path).read_text(encoding="utf-8")) for name, path in CONTRACTS.items()}
        derived = derive_contracts(src, tables)
        for path, pin in tables["abi"]["submodules"].items():
            commit = git(root, "ls-files", "-s", "--", path).split()[1]
            if fix and any((root / path).glob("*")):
                derived["abi"]["submodules"][path] = commit
            elif commit != pin:
                errors.append(f"ABI-005 {path}: the table has {pin[:8]}. Check out {commit[:8]} and run --fix-schema.")
        if fix:
            for name, path in CONTRACTS.items():
                (root / path).write_text(table_text(derived[name]) + "\n", encoding="utf-8")
            return errors
        for name, path in CONTRACTS.items():
            have, want = (set(re.findall(r'"(\w[^"]*)": (.*?),?\n', table_text(t[name]))) for t in (tables, derived))
            rows = sorted({row for row, _ in have ^ want})
            errors += [f"TABLE-001 {path} {row}: differs from the sources. Run --fix-schema." for row in rows]
        errors += check_mirrors(src, derived["abi"]) + check_evidence(src, derived)
        since = git(root, "merge-base", base, "HEAD").strip() if base else ""
        if since and git(root, "ls-tree", "--name-only", since, CONTRACTS["abi"]):
            old = {name: json.loads(git(root, "show", f"{since}:{path}")) for name, path in CONTRACTS.items()}
            errors += lost_promises(src, old, derived)
        untested = sum(not row["evidence"]["edge"] for row in derived["limits"].values())
        print(f"CONTRACTS | limits without an edge test={untested}")
    except (LookupError, OSError, ValueError, subprocess.SubprocessError) as error:
        errors.append(f"TABLE-001 docs/contracts: {type(error).__name__}: {error}")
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


def user_raw_world_counts(root: Path) -> dict[str, int]:
    """`.raw()` and `.raw_mut()` calls of each file in samples, examples, and starter templates that has any."""
    files = [file for folder in ("samples", "examples") for file in sorted((root / folder).rglob("*.mojo"))]
    texts = {file: strip_mojo_comments_and_strings(file.read_text(encoding="utf-8")) for file in files}
    starter = root / "scripts/new_project.py"
    if starter.is_file():
        texts[starter] = starter.read_text(encoding="utf-8")
    return {
        file.relative_to(root).as_posix(): len(calls)
        for file, text in texts.items() if (calls := RAW_WORLD_RE.findall(text))
    }


def check_user_raw_world(root: Path) -> list[str]:
    """Keeps `.raw()` and `.raw_mut()` out of the code that a game starts from."""
    return [
        f"RAW-001 {rel}: {count} .raw()/.raw_mut() call(s). "
        "Use the methods of World and the project API of sim_runtime in samples, examples, and templates."
        for rel, count in user_raw_world_counts(root).items()
    ]


def check_reachability(root: Path) -> list[str]:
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

    for owner, entry in exceptions.items():
        symbols, until, reason = entry["symbols"], entry["until"], entry["reason"]
        if owner.startswith("demo:"):
            errors += [
                f"REACH-001 {owner}: {symbol} is product-used, unused by demos, or gone. "
                f"Remove or recategorize it in {REACH_EXCEPTIONS_FILE}."
                for symbol in symbols if symbol not in demo_only
            ]
        else:
            if owner.startswith("unowned:"):
                errors.append(
                    f"REACH-001 {owner}: exceptions need an owner. Delete the symbols or name the task that needs them."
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
        if tuple(map(int, until.split("."))) <= version_tuple:
            errors.append(f"REACH-001 {owner}: expired at {version} with {len(symbols)} symbols. {reason}")

    return errors


def check_versions(root: Path, sites: dict[str, str] = VERSION_SITES) -> list[str]:
    """Requires tool versions to match pixi.toml, dist/ archives to match pixi.toml, and downloads to match published."""
    version = tomllib.loads((root / "pixi.toml").read_text(encoding="utf-8"))["workspace"]["version"]
    errors = []
    for rel, pattern in sites.items():
        found = re.search(pattern, (root / rel).read_text(encoding="utf-8"), re.MULTILINE)
        if not found or found[1] != version:
            errors.append(f"VER-001 {rel}: {found[1] if found else 'no version'} where pixi.toml has {version}.")
    maturity_path = root / "docs/maturity.json"
    published = version
    if maturity_path.is_file():
        try:
            maturity_data = json.loads(maturity_path.read_text(encoding="utf-8"))
        except json.JSONDecodeError:
            maturity_data = None
        raw_pub = maturity_data.get("published") if isinstance(maturity_data, dict) else None
        if isinstance(raw_pub, str) and SEMVER_RE.fullmatch(raw_pub):
            published = raw_pub
        else:
            errors.append(f"VER-001 docs/maturity.json: missing or invalid `published` semver ({raw_pub!r}).")
    written = ", ".join(f"malphas-{family}{version}" for family in sorted(ARCHIVE_FAMILIES))
    for path in sorted({p for pattern in ARCHIVE_TEXT for p in root.glob(pattern)} - {root / ARCHIVE_HISTORY}):
        rel_path = path.relative_to(root).as_posix()
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            for tag_match in RELEASE_TAG_RE.finditer(line):
                if tag_match[1] != f"v{published}":
                    errors.append(
                        f"VER-001 {rel_path}:{number}: `{tag_match[0]}` does not match published tag `v{published}`."
                    )
            for name in ARCHIVE_RE.finditer(line):
                is_dist, family, arch_ver = bool(name[1]), name[2], name[3]
                expected = version if is_dist else published
                if family not in ARCHIVE_FAMILIES or arch_ver != expected:
                    errors.append(
                        f"VER-001 {rel_path}:{number}: `{name[0]}` expected version {expected} "
                        f"({'local dist/' if is_dist else 'published release'}; packaging writes {written})."
                    )
    return errors


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root directory")
    parser.add_argument("--base", help="Git ref to compare layouts with (default: origin/main when it exists)")
    parser.add_argument("--fix-schema", action="store_true", help="Rewrite stale schema hashes and docs/contracts")
    args = parser.parse_args()
    root = args.root.resolve()

    if args.fix_schema:
        errors = missing_block_symbols(root)
        fixed = 0 if errors else fix_schema_hashes(root)
        errors += check_contracts(root, fix=True)
        for error in errors:
            print(f"FAIL {error}")
        print(f"SCHEMA | updated={fixed}")
        return 1 if errors else 0

    out_params, stale_params = check_out_params(root, OUT_PARAM_ALLOWED)
    cpu_counts, stale_counts = check_cpu_counts(root, CPU_COUNT_ALLOWED)
    errors = [
        *out_params, *cpu_counts, *check_user_raw_world(root), *check_packages(root), *check_test_suites(root),
        *check_versions(root, VERSION_SITES), *check_derived_schema_hashes(root),
        *check_reachability(root),
        *(f"MOJO-001 {site}: needs no exception. Remove it from OUT_PARAM_ALLOWED." for site in stale_params),
        *(f"PAL-001 {site}: needs no exception. Remove it from CPU_COUNT_ALLOWED." for site in stale_counts),
    ]
    base = args.base or "origin/main"
    try:
        git(root, "rev-parse", "--verify", "--quiet", f"{base}^{{commit}}")
    except subprocess.CalledProcessError:
        if args.base:
            parser.error(f"unknown base {base!r}")
        print(f"SKIP ABI-001 and API-001: {base} is not available; pass --base <ref>")
        errors += check_contracts(root)
    else:
        errors += [*check_contracts(root, base), *check_public_api(root, base)]

    for error in errors:
        print(f"FAIL {error}")
    print(f"{'FAIL' if errors else 'PASS'} INVARIANTS | failures={len(errors)} base={base}")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
