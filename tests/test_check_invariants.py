"""Each invariant rejects the defect it was written for and accepts the corrected source."""

import contextlib
import io
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

import check_invariants as gate  # noqa: E402

STATE = """comptime WORKBENCH_SCHEMA_HASH: UInt64 = 0x10
struct EditorWorldState(Copyable, Movable):
    \"\"\"State kept across reloads.\"\"\"
    var schema_hash: UInt64
    var log: StaticTuple[LogLine, LOG_CAP]
    var ecs: EcsWorld

    def reset(mut self):
        var local = 0
"""
TYPES = "comptime LOG_CAP = 8\nstruct LogLine(Copyable):\n    var length: Int32\n    var kind: Int32\n"
WORLD = "comptime ECS_WORLD_SCHEMA_HASH: UInt64 = 0x20\nstruct EcsWorld(Copyable):\n    var count: UInt64\n"
PLAYER = """comptime PLAYER_SCHEMA_HASH: UInt64 = 0x40
struct PlayerWorldState(Movable):
    var ecs: EcsWorld
    var show_guides: UInt32
    var project_mode: UInt32
"""
HEADER = """#define MALPHAS_ABI_VERSION 1u
#define SLOTS 4
typedef struct MALPHAS_ALIGN(8) MalphasSkinDesc {
    uint64_t base; /* bytes */
    uint32_t slots[SLOTS];
} MalphasSkinDesc;
typedef union MalphasValue { uint64_t bits; double real; } MalphasValue;
typedef struct MalphasEvent {
    union { struct { uint32_t x, y; } at; uint64_t key; } data;
    MalphasValue value;
    uint32_t kind;
} MalphasEvent;
"""
FILES = {
    "runtime/workbench/state.mojo": STATE,
    "runtime/workbench/state_types.mojo": TYPES,
    "packages/ecs/world.mojo": WORLD,
    "pal/malphas_abi.h": HEADER,
    "runtime/player/entry_player.mojo": PLAYER,
}

INIT, SHAPES, VIEWS = (f"packages/geo/{name}.mojo" for name in ("__init__", "shapes", "views"))
SDK = "sdk/include/geo.h"
NOTE = "docs/migration.d/geo-sweep.md"
API = {
    INIT: '''"""Geometry."""

from .shapes import LIMIT, SweepFn, Box, Grid, sweep, _raw_sweep
from .views import area as box_area
from math import Vec3f
''',
    SHAPES: '''comptime LIMIT: Int = 8; comptime _SLOTS: Int = 2
comptime SweepFn = def(UInt64, UInt32) thin abi("C") -> None


@fieldwise_init
struct Box(Copyable, Movable):
    """Half extents."""
    var x: Float32
    var y: Float32

    def scale[T: AnyType](mut self, by: Float32) -> Float32: return by

    def _grow(mut self): pass


@fieldwise_init
struct Grid[T: AnyType](Movable):
    var cells: Int

    def at(self, row: Int) -> Self.T: pass

    @staticmethod
    def empty() -> Self: return Self(0)


def sweep(mut box: Box, distance: Float32, steps: Int = 4) raises -> Bool:
    """Moves a box."""
    return True


def _raw_sweep(at: UInt64) -> Bool:
    return True
''',
    VIEWS: "def area[o: Origin](box: Pointer[Box, o], scale: Float32) -> Span[Float32, origin_of(box)]:\n    pass\n",
    SDK: '''#ifndef GEO_H
#define GEO_H
#ifdef __cplusplus
extern "C" {
#endif
#define GEO_ABI_VERSION 1u
#define GEO_AXES 3
#define GEO_ERR_FULL (-3) /* no room */
typedef struct GeoWorld GeoWorld;
typedef void* (*GeoAllocFn)(uint64_t bytes, uint32_t align);
typedef struct GeoHit {
    float    pos[GEO_AXES], distance; /* meters */
    uint32_t body;
    uint32_t pad0;
} GeoHit;
/* Returns 1 on a hit. */
GEO_API int32_t geo_sweep(const GeoWorld* world, const float* start3, GeoHit* out_hit);
GEO_API void geo_destroy(GeoWorld* world);
GEO_STATIC_ASSERT(sizeof(GeoHit) == 24);
#ifdef __cplusplus
}
#endif
#endif
''',
}

ESCAPE = "Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(Pointer(to=size)))"
ADDRESS = "Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=at)"


def write(root: Path, files: dict[str, str]) -> None:
    for name, text in files.items():
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text(text, encoding="utf-8")


def git(root: Path, *args: str) -> None:
    identity = ("-c", "user.name=test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false")
    subprocess.run(["git", *identity, *args], cwd=root, check=True, capture_output=True)


class InvariantTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        write(self.root, {"pixi.toml": '[workspace]\nversion = "0.2.0"\n'})

    def run_gate(self, base: str, out_params: dict = {}, cpu_counts: set = frozenset()) -> tuple[int, str]:
        """Runs the command with these allowlists and returns its exit code and output."""
        output = io.StringIO()
        with (
            mock.patch.multiple(gate, OUT_PARAM_ALLOWED=out_params, CPU_COUNT_ALLOWED=cpu_counts, VERSION_SITES={}),
            mock.patch.object(gate, "check_reachability", return_value=[]),
            mock.patch.object(sys, "argv", ["check_invariants.py", "--root", str(self.root), "--base", base]),
            contextlib.redirect_stdout(output), contextlib.redirect_stderr(output),
        ):
            try:
                return gate.main(), output.getvalue()
            except SystemExit as usage_error:
                return usage_error.code, output.getvalue()

    def test_layout_changes_require_their_constant(self):
        write(self.root, FILES)
        git(self.root, "init", "-q")
        git(self.root, "add", ".")
        git(self.root, "commit", "-qm", "base")
        state, types, world, header, player = FILES
        swapped = TYPES.replace("    var length: Int32\n    var kind: Int32\n", "    var kind: Int32\n    var length: Int32\n")
        field = ("    var ecs: EcsWorld\n", "    var ecs: EcsWorld\n    var open: UInt32\n")
        same_size = PLAYER.replace("show_guides: UInt32", "exposure: Float32")

        # Derive valid Mojo schema hashes from the base layout first.
        gate.fix_schema_hashes(self.root)
        derived_base = gate.derived_schema_hashes(self.root)
        self.assertEqual(gate.check_derived_schema_hashes(self.root), [])
        git(self.root, "commit", "-qam", "derive")

        # ABI-001 derived Mojo hashes: comments leave hash unchanged; layout edits change hash and conflict across branches.
        mojo_cases = [
            ("unchanged", {}, []),
            ("method and docstring", {state: STATE.replace("local = 0", "other = 1").replace("kept", "held")}, []),
            ("struct moved between files", {types: "", "runtime/workbench/log.mojo": TYPES}, []),
            ("new field", {state: STATE.replace(*field)}, ["WORKBENCH_SCHEMA_HASH"]),
            ("nested reorder", {types: swapped}, ["WORKBENCH_SCHEMA_HASH"]),
            ("array capacity", {types: TYPES.replace("= 8", "= 16")}, ["WORKBENCH_SCHEMA_HASH"]),
            ("world field", {world: WORLD + "    var epoch: UInt64\n"}, ["ECS_WORLD_SCHEMA_HASH"]),
            ("Player field of the same size", {player: same_size}, ["PLAYER_SCHEMA_HASH"]),
        ]
        for name, edits, constants in mojo_cases:
            with self.subTest(name):
                git(self.root, "checkout", "-q", "-f", "HEAD")
                git(self.root, "clean", "-qfd")
                write(self.root, edits)
                if name in ("method and docstring", "struct moved between files"):
                    gate.fix_schema_hashes(self.root)
                    after = gate.derived_schema_hashes(self.root)
                    self.assertEqual(after["EditorWorldState"][2], derived_base["EditorWorldState"][2])
                else:
                    errors = gate.check_derived_schema_hashes(self.root)
                    self.assertEqual([e.split(": ")[1].split()[0] for e in errors], constants, errors)
                    if constants:
                        gate.fix_schema_hashes(self.root)
                        self.assertEqual(gate.check_derived_schema_hashes(self.root), [])

        # Two distinct edits to the same struct produce distinct hashes.
        git(self.root, "checkout", "-q", "-f", "HEAD")
        write(self.root, {state: STATE.replace(*field)})
        hash_a = gate.derived_schema_hashes(self.root)["EditorWorldState"][2]
        write(self.root, {state: STATE.replace("    var ecs: EcsWorld\n", "    var ecs: EcsWorld\n    var flags: UInt32\n")})
        hash_b = gate.derived_schema_hashes(self.root)["EditorWorldState"][2]
        self.assertNotEqual(hash_a, hash_b)

        # C ABI structs in malphas_abi.h still compare against --base and require bumping MALPHAS_ABI_VERSION.
        c_cases = [
            ("C field type", {header: HEADER.replace("uint64_t base", "uint32_t base")}, ["MALPHAS_ABI_VERSION"]),
            ("C array length", {header: HEADER.replace("SLOTS 4", "SLOTS 6")}, ["MALPHAS_ABI_VERSION"]),
            ("C field after a nested union", {header: HEADER.replace("uint32_t kind", "uint64_t kind")}, ["MALPHAS_ABI_VERSION"]),
            ("C nested union member", {header: HEADER.replace("x, y;", "y, x;")}, ["MALPHAS_ABI_VERSION"]),
            ("C nested union and version", {header: HEADER.replace("x, y;", "y, x;").replace("1u", "2u")}, []),
            ("C embedded union", {header: HEADER.replace("double real", "float real")}, ["MALPHAS_ABI_VERSION"] * 2),
            ("C comment", {header: HEADER.replace("bytes", "address")}, []),
            ("C field and version", {header: HEADER.replace("base;", "at;").replace("1u", "2u")}, []),
        ]
        for name, edits, constants in c_cases:
            with self.subTest(name):
                git(self.root, "checkout", "-q", "-f", "HEAD")
                write(self.root, edits)
                errors = gate.check_schema_bumps(self.root, "HEAD")
                self.assertEqual([e.split("Bump ")[1].split()[0] for e in errors], constants, errors)

        git(self.root, "checkout", "-q", "-f", "HEAD")
        write(self.root, {header: HEADER.replace("uint64_t base", "uint32_t base")})
        git(self.root, "commit", "-qam", "edit")
        for base, code in (("HEAD^", 1), ("HEAD", 0), ("missing", 2)):
            result, output = self.run_gate(base)
            self.assertEqual(result, code, output)

    def test_physics_layout_changes_every_constant_that_covers_it(self):
        """Workbench and the Player hold a PhysicsWorld in their state, and a project reads one. Each has its own constant."""
        physics = "comptime PHYSICS_WORLD_SCHEMA_HASH: UInt64 = 0x30\nstruct PhysicsWorld(Copyable):\n    var count: Int\n"
        world, state = "packages/physics/world.mojo", STATE.replace("    var ecs: EcsWorld\n", "    var physics: PhysicsWorld\n")
        player = PLAYER + "    var physics: PhysicsWorld\n"
        write(self.root, FILES | {world: physics, "runtime/workbench/state.mojo": state, "runtime/player/entry_player.mojo": player})
        gate.fix_schema_hashes(self.root)
        write(self.root, {world: physics + "    var epoch: UInt64\n"})
        errors = gate.check_derived_schema_hashes(self.root)
        constants = {"WORKBENCH_SCHEMA_HASH", "PLAYER_SCHEMA_HASH", "PHYSICS_WORLD_SCHEMA_HASH"}
        self.assertEqual({e.split(": ")[1].split()[0] for e in errors}, constants)

    def test_reachability_rejects_orphans_stale_and_expired_exceptions(self):
        write(self.root, {
            "pixi.toml": '[workspace]\nversion = "0.2.1"\n',
            "runtime/player/entry_player.mojo": "from ecs.core import tick\n",
            "packages/ecs/core.mojo": "def tick(): pass\n",
            "packages/ecs/orphan.mojo": "def idle(): pass\n",
            "scripts/reach_exceptions.json": "{}\n",
        })
        errors = gate.check_reachability(self.root)
        self.assertEqual(len(errors), 1)
        self.assertIn("packages/ecs/orphan.mojo", errors[0])

        write(self.root, {
            "scripts/reach_exceptions.json": '{"packages/ecs/orphan.mojo": {"lines": 1, "until": "0.3.0", "issue": 0, "plan": "delete"}}\n',
        })
        self.assertEqual(gate.check_reachability(self.root), [])

        write(self.root, {"pixi.toml": '[workspace]\nversion = "0.3.0"\n'})
        self.assertIn("expired at 0.3.0", gate.check_reachability(self.root)[0])

        write(self.root, {
            "pixi.toml": '[workspace]\nversion = "0.2.1"\n',
            "scripts/reach_exceptions.json": '{"packages/ecs/gone.mojo": {"lines": 1, "until": "0.3.0", "issue": 0, "plan": "delete"}}\n',
        })
        joined = "\n".join(gate.check_reachability(self.root))
        self.assertIn("stale exception", joined)
        self.assertIn("packages/ecs/orphan.mojo", joined)

    def test_api_breaks_require_a_migration_note(self):
        write(self.root, API | {"docs/migration.d/_TEMPLATE.md": "# Title\n", "docs/migration.d/older.md": "# Older\n"})
        git(self.root, "init", "-q")
        git(self.root, "add", ".")
        git(self.root, "commit", "-qm", "base")

        def edit(path: str, *pairs: tuple[str, str]) -> dict[str, str]:
            text = API[path]
            for old, new in pairs:
                self.assertIn(old, text)
                text = text.replace(old, new)
            return {path: text}

        signature = "def sweep(mut box: Box, distance: Float32, steps: Int = 4) raises -> Bool:"
        compatible = [
            ("unchanged", {}),
            ("new export and function", edit(INIT, ("Box,", "Box, Ball,")) | {SHAPES: API[SHAPES] + "struct Ball: pass\n"}),
            ("new package", {"packages/nav/__init__.mojo": "def walk(): pass\n"}),
            ("new overload", {SHAPES: API[SHAPES] + "def sweep(mut box: Box): pass\n"}),
            ("new parameter with a default", edit(SHAPES, ("steps: Int = 4", "steps: Int = 4, slop: Float32 = 0.0"))),
            ("new method, trait and decorator", edit(SHAPES, (
                "@fieldwise_init\nstruct Box(Copyable, Movable):", "@align(16)\n@fieldwise_init\nstruct Box(Copyable, Movable, Writable):",
            ), ("    def _grow", "    def flip(self): pass\n\n    def _grow"))),
            ("comments and docstrings", edit(INIT, ("Geometry.", "Shapes.")) | edit(SHAPES, (
                "Half extents.", "def gone(): pass",
            ), ("Moves a box.", "Sweeps a box."), ("    return True", "    return True  # hit"))),
            ("import layout", edit(INIT, ("LIMIT, SweepFn, Box, Grid, sweep, _raw_sweep", "(\n    sweep,  # moves a box\n    Box, Grid, LIMIT, SweepFn, _raw_sweep,\n)"))),
            ("star import", edit(INIT, ("LIMIT, SweepFn, Box, Grid, sweep, _raw_sweep", "*"))),
            ("signature layout", edit(SHAPES, (signature, "def sweep(\n    mut box: Box,\n    distance:Float32,  # meters\n    steps: Int=4,\n) raises -> Bool:"))),
            ("parameter names", edit(SHAPES, ("distance", "length"), ("scale[T:", "scale[U:")) | edit(VIEWS, ("box", "of"), ("[o:", "[p:"), ("Box, o]", "Box, p]"))),
            ("struct parameter name", edit(SHAPES, ("Grid[T:", "Grid[Cell:"), ("Self.T", "Self.Cell"))),
            ("definition moved in from another package", edit(INIT, ("from math import", "from .views import")) | {VIEWS: API[VIEWS] + "struct Vec3f: pass\n"}),
            ("values and bodies", edit(SHAPES, ("LIMIT: Int = 8", "LIMIT: Int = 16"), ("steps: Int = 4", "steps: Int = 8"), ("return by", "return by * 2"))),
            ("read-only argument", edit(SHAPES, ("mut box", "box"))),
            ("private function, constant and method", edit(INIT, (", _raw_sweep", "")) | edit(SHAPES, ("_raw_sweep(at: UInt64)", "_cast()"), ("_SLOTS", "_ROWS"), ("_grow(mut self)", "_shrink()"))),
            ("symbol outside the exports", {"packages/geo/extra.mojo": ""}),
            ("storage field", edit(SHAPES, ("var cells: Int", "var rows: Int\n    var columns: Int"), ("Self(0)", "Self(0, 0)"))),
            ("definition in another module", edit(INIT, (", sweep", ""), ("area as box_area", "area as box_area, sweep"))
                | edit(SHAPES, (signature, "def _unused():")) | {VIEWS: API[VIEWS] + f"{signature}\n    pass\n"}),
            ("C function, struct and constant added", edit(SDK, ("GEO_API void", "typedef struct GeoRay { float at[3]; } GeoRay;\nGEO_API int32_t geo_ray(const GeoRay* ray);\n#define GEO_ERR_RAY (-4)\nGEO_API void"))),
            ("C comments and layout", edit(SDK, ("/* meters */", "// m"), ("GeoWorld* world, const float* start3,", "GeoWorld *world,\n    const float *start3,"), ("    uint32_t body;", "  uint32_t   body ;"))),
            ("C fields on separate lines", edit(SDK, ("pos[GEO_AXES], distance;", "pos[3];\n    float distance;"))),
            ("C parameter names", edit(SDK, ("start3", "from"), ("out_hit", "hit"))),
            ("C constant spelling and version", edit(SDK, ("(-3)", "-3"), ("VERSION 1u", "VERSION 2u"))),
            ("C padding with a name", edit(SDK, ("pad0", "flags"))),
            ("C opaque type defined", edit(SDK, ("typedef struct GeoWorld GeoWorld;", "typedef struct GeoWorld { uint32_t count; } GeoWorld;"))),
            ("C inline function added", edit(SDK, ("/* Returns", "static inline int geo_two(void) { return 2; }\n/* Returns"))),
        ]
        breaking = [
            ("export removed", edit(INIT, ("sweep, _raw", "_raw")), ["sweep removed"]),
            ("export renamed", edit(INIT, ("as box_area", "as face_area")), ["box_area removed"]),
            ("package removed", {INIT: None}, ["Box removed", "Grid removed", "LIMIT removed", "SweepFn removed", "Vec3f removed", "box_area removed", "sweep removed"]),
            ("parameter added", edit(SHAPES, ("steps: Int = 4", "steps: Int = 4, slop: Float32")), ["sweep changed"]),
            ("parameter removed", edit(SHAPES, (", steps: Int = 4", "")), ["sweep changed"]),
            ("parameter type", edit(SHAPES, ("distance: Float32", "distance: Float64")), ["sweep changed"]),
            ("argument becomes mutable", edit(SHAPES, ("by: Float32", "mut by: Float32")), ["Box.scale changed"]),
            ("struct parameter type", edit(SHAPES, ("Grid[T: AnyType]", "Grid[T: Copyable]")), ["Grid changed"]),
            ("default removed", edit(SHAPES, ("steps: Int = 4", "steps: Int")), ["sweep changed"]),
            ("return type", edit(SHAPES, ("raises -> Bool", "raises -> Int")), ["sweep changed"]),
            ("return type of an alias", edit(VIEWS, ("Span[Float32", "Span[Float64")), ["box_area changed"]),
            ("method signature", edit(SHAPES, ("by: Float32) ->", "by: Float32, axis: Int) ->")), ["Box.scale changed"]),
            ("method removed", edit(SHAPES, ("def scale[", "def _scale[")), ["Box.scale removed"]),
            ("constructor field", edit(SHAPES, ("    var y: Float32\n", "    var y: Float32\n    var z: Float32\n")), ["Box fields changed"]),
            ("callback type", edit(SHAPES, ("def(UInt64, UInt32)", "def(UInt64, UInt64)")), ["SweepFn changed"]),
            ("constant type", edit(SHAPES, ("LIMIT: Int", "LIMIT: UInt32")), ["LIMIT changed"]),
            ("C function removed", edit(SDK, ("GEO_API void geo_destroy(GeoWorld* world);\n", "")), ["geo_destroy removed"]),
            ("C parameter type", edit(SDK, ("const float* start3", "const double* start3")), ["geo_sweep changed"]),
            ("C parameter added", edit(SDK, ("GeoHit* out_hit)", "GeoHit* out_hit, uint32_t mask)")), ["geo_sweep changed"]),
            ("C return type", edit(SDK, ("GEO_API void geo", "GEO_API int32_t geo")), ["geo_destroy changed"]),
            ("C field type", edit(SDK, ("uint32_t body", "uint64_t body")), ["GeoHit changed"]),
            ("C field added", edit(SDK, ("pad0;", "pad0;\n    uint64_t user;")), ["GeoHit changed"]),
            ("C fields reordered", edit(SDK, ("    uint32_t body;\n    uint32_t pad0;", "    uint32_t pad0;\n    uint32_t body;")), ["GeoHit changed"]),
            ("C array length", edit(SDK, ("GEO_AXES 3", "GEO_AXES 4")), ["GEO_AXES changed", "GeoHit changed"]),
            ("C size", edit(SDK, ("== 24", "== 32")), ["GeoHit changed"]),
            ("C callback", edit(SDK, ("uint32_t align", "uint64_t align")), ["GeoAllocFn changed"]),
            ("C error code", edit(SDK, ("(-3)", "(-5)")), ["GEO_ERR_FULL changed"]),
            ("header removed", {SDK: None}, ["GEO_AXES removed", "GEO_ERR_FULL removed", "GeoAllocFn removed", "GeoHit removed", "GeoWorld removed", "geo_destroy removed", "geo_sweep removed"]),
        ]
        notes = [
            ("new note", {NOTE: "# Sweeps\n"}, 0),
            ("updated note", {"docs/migration.d/older.md": "# Older\n\nMore.\n"}, 0),
            ("empty note", {NOTE: "\n"}, 1),
            ("template", {"docs/migration.d/_TEMPLATE.md": "# Other\n"}, 1),
            ("deleted note", {"docs/migration.d/older.md": None}, 1),
            ("note elsewhere", {"docs/geo-sweep.md": "# Sweeps\n"}, 1),
        ]

        def errors_after(edits: dict[str, str | None]) -> list[str]:
            git(self.root, "checkout", "-q", "-f", "HEAD")
            git(self.root, "clean", "-qfd")
            write(self.root, {path: text for path, text in edits.items() if text is not None})
            for path in (path for path, text in edits.items() if text is None):
                (self.root / path).unlink()
            return gate.check_public_api(self.root, "HEAD")

        for name, edits in compatible:
            with self.subTest(name):
                self.assertEqual(errors_after(edits), [])
        for name, edits, changes in breaking:
            with self.subTest(name):
                errors = errors_after(edits)
                self.assertEqual([e.split(": ", 1)[1].split(". Describe")[0].split("; ") for e in errors], [changes])
                self.assertEqual(errors_after(edits | {NOTE: "# Sweeps\n"}), [])
        for name, edits, count in notes:
            with self.subTest(name):
                self.assertEqual(len(errors_after(edit(INIT, ("sweep, _raw", "_raw")) | edits)), count)

    def test_untracked_out_params_need_keep_before_the_read(self):
        source = "runtime/sample.mojo"
        body = "def load(read: ReadFn) -> UInt64:\n    var size: UInt64 = 0\n"
        array = "def load(read: ReadFn) -> UInt64:\n    var ids = Array[UInt64, 2](fill=0)\n"
        ids = "    read(ids.unsafe_ptr().unsafe_origin_cast[MutUntrackedOrigin]())\n"
        cases = [
            ("address cast", body + f"    _ = read({ESCAPE})\n    return size\n", 1),
            ("origin cast", body + "    read(Pointer(to=size).unsafe_origin_cast[MutUntrackedOrigin]())\n    return size\n", 1),
            ("constructor", body + "    read(UnsafePointer[UInt64, MutUntrackedOrigin](to=size))\n    return size\n", 1),
            ("split over lines", body + f"    var rc = read(\n        {ESCAPE},\n    )\n    return size\n", 1),
            ("bound pointer", body + f"    var p = {ESCAPE}\n    read(p)\n    _ = size\n    return p[]\n", 1),
            ("array", array + ids + "    return ids[0]\n", 1),
            ("keep after the read", array + ids + "    var out = ids[0]\n    keep(ids)\n    return out\n", 1),
            ("keep in a comment", body + f"    read({ESCAPE})\n    # keep(size)\n    return size\n", 1),
            ("keep in another function", body + f"    read({ESCAPE})\n\ndef other():\n    keep(size)\n", 1),
            ("keep before the read", body + f"    read({ESCAPE})\n    keep(size)\n    return size\n", 0),
            ("keep for an array", array + ids + "    keep(ids)\n    return ids[0]\n", 0),
            ("caller memory", f"def load(mut size: UInt64):\n    read({ESCAPE})\n    size += 1\n", 0),
            ("alias, then cast", body + "    var p = Pointer(to=size)\n    read(p.unsafe_origin_cast[MutUntrackedOrigin]())\n    return size\n", 1),
            ("address, then cast", body + f"    var at = Int(Pointer(to=size))\n    read({ADDRESS})\n    return size\n", 1),
            ("alias of an alias", body + f"    var p = Pointer(to=size)\n    var at = Int(p)\n    read({ADDRESS})\n    return size\n", 1),
            ("alias, cast and keep", body + f"    var at = Int(Pointer(to=size))\n    read({ADDRESS})\n    keep(size)\n    return size\n", 0),
            ("alias of caller memory", f"def load(mut size: UInt64):\n    var at = Int(Pointer(to=size))\n    read({ADDRESS})\n    size += 1\n", 0),
            ("value loaded through a pointer", body + f"    var at = Pointer(to=size)[]\n    read({ADDRESS})\n    return size\n", 0),
            ("cast of another argument", body + "    var p = Pointer(to=size)\n    read(p, out.unsafe_origin_cast[MutUntrackedOrigin]())\n    return size\n", 0),
            ("type alias", "comptime Out = Pointer[UInt64, MutUntrackedOrigin]\n" + body + "    read(Out(to=size))\n    return size\n", 1),
            ("origin alias", "comptime Raw: Origin = MutUntrackedOrigin\n" + body + "    read(Pointer[UInt64, Raw](to=size))\n    return size\n", 1),
            ("function type", "comptime Fn = def(Pointer[UInt64, MutUntrackedOrigin]) thin\n" + body + "    Fn(Pointer(to=size))\n    return size\n", 0),
            ("keep in one branch", body + f"    if read({ESCAPE}) != 0:\n        keep(size)\n        return 0\n    return size\n", 1),
            ("keep in the other branch", body + f"    if a:\n        read({ESCAPE})\n    else:\n        keep(size)\n    return size\n", 1),
            ("keep in an inline branch", body + f"    var rc = read({ESCAPE})\n    if rc != 0: keep(size)\n    return size\n", 1),
            ("keep in a loop", body + f"    read({ESCAPE})\n    for i in range(n):\n        keep(size)\n    return size\n", 1),
            ("keep in every branch", body + f"    if read({ESCAPE}) == 0:\n        keep(size)\n        return size\n    else:\n        keep(size)\n        return size + 1\n", 0),
            ("keep after the branch", body + f"    if a:\n        read({ESCAPE})\n    keep(size)\n    return size\n", 0),
            ("tracked origin", body + "    read(Pointer(to=size))\n    return size\n", 0),
        ]
        for name, text, count in cases:
            with self.subTest(name):
                write(self.root, {source: text})
                self.assertEqual(len(gate.check_out_params(self.root, {})[0]), count)

        write(self.root, {source: body + f"    read({ESCAPE})\n    return size\n"})
        self.assertEqual(gate.check_out_params(self.root, {source: "load:size"}), ([], []))
        errors, stale = gate.check_out_params(self.root, {source: "load:other"})
        self.assertEqual((len(errors), stale), (1, [f"{source} load:other"]))

    def test_out_param_marker_needs_an_o3_task(self):
        marked = f"def load():\n    var size = 0\n    # MOJO-001: tests/test_load.mojo\n    read({ESCAPE})\n    return size\n"
        write(self.root, {"packages/a.mojo": marked, "tests/test_load.mojo": "def main():\n    load()\n"})
        o0, o3 = 'a = "mojo run -O3 b.mojo && mojo run tests/test_load.mojo"', 'a = "mojo run -O3 tests/test_load.mojo"'
        for manifest, count in ((o0, 1), (o3, 0)):
            write(self.root, {"pixi.toml": manifest})
            self.assertEqual(len(gate.check_out_params(self.root, {})[0]), count, manifest)
        write(self.root, {"tests/test_load.mojo": "def main():\n    pass\n"})
        self.assertEqual(len(gate.check_out_params(self.root, {})[0]), 1)

    def test_cpu_counts_respect_affinity(self):
        raw = "static int count(void) {\n    return (int)sysconf(_SC_NPROCESSORS_ONLN);\n}\n"
        guarded = raw.replace("    return", "    if (sched_getaffinity(0, sizeof(set), &set) == 0) return CPU_COUNT(&set);\n    return")
        cases = [
            ("raw", raw, 1),
            ("get_nprocs", raw.replace("sysconf(_SC_NPROCESSORS_ONLN)", "get_nprocs()"), 1),
            ("affinity first", guarded, 0),
            ("guard in another function", guarded + raw.replace("count", "other"), 1),
            ("comment", "/* sysconf(_SC_NPROCESSORS_ONLN) */\n", 0),
            ("page size", raw.replace("_SC_NPROCESSORS_ONLN", "_SC_PAGESIZE"), 0),
        ]
        for name, text, count in cases:
            with self.subTest(name):
                write(self.root, {"pal/pool.c": text})
                self.assertEqual(len(gate.check_cpu_counts(self.root, set())[0]), count)
        write(self.root, {"pal/pool.c": raw + raw.replace("count", "other")})
        errors, stale = gate.check_cpu_counts(self.root, {("pal/pool.c", "count")})
        self.assertEqual((len(errors), stale), (1, []))

    def test_only_core_packages_are_accepted(self):
        write(self.root, {f"packages/{name}/__init__.mojo": "" for name in gate.CORE_PACKAGES})
        self.assertEqual(gate.check_packages(self.root), [])
        for name in ("combat", "quest", "inventory", "dialogue", "rpg"):
            write(self.root, {f"packages/{name}/__init__.mojo": ""})
        write(self.root, {"packages/loose.mojo": "", "packages/README.md": ""})
        errors = gate.check_packages(self.root)
        self.assertEqual(len(errors), 6)
        self.assertTrue(all("samples/" in e for e in errors), errors)

    def test_stale_exceptions_fail(self):
        write(self.root, {"runtime/sample.mojo": "def load():\n    pass\n", "pal/pool.c": "int count(void) {\n    return 1;\n}\n"})
        git(self.root, "init", "-q")
        git(self.root, "add", ".")
        git(self.root, "commit", "-qm", "base")
        cases = [
            ("none", {}, set(), 0, "PASS"),
            ("fixed out-param", {"runtime/sample.mojo": "load:size"}, set(), 1, "MOJO-001 runtime/sample.mojo load:size"),
            ("deleted file", {"runtime/gone.mojo": "load:size"}, set(), 1, "MOJO-001 runtime/gone.mojo load:size"),
            ("fixed CPU count", {}, {("pal/pool.c", "count")}, 1, "PAL-001 pal/pool.c count"),
        ]
        for name, out_params, cpu_counts, code, message in cases:
            with self.subTest(name):
                result, output = self.run_gate("HEAD", out_params, cpu_counts)
                self.assertEqual((result, message in output), (code, True), output)

    def test_every_mojo_suite_has_a_runner(self):
        task = 'test-workbench = "mojo run tests/test_workbench.mojo"\n'
        files = {"pixi.toml": task, "tests/test_workbench.mojo": "", "tests/test_sweep.mojo": "", "tests/test_pal_probe.c": ""}
        cases = [
            ("no runner", {}, 2),
            ("pixi task", {"pixi.toml": task + 'test-sweep = "mojo run tests/test_sweep.mojo"\n', "tests/check.sh": "cc tests/test_pal_probe.c\n"}, 0),
            ("script", {"scripts/check_packages.py": 'SUITES = ("tests/test_sweep.mojo", "tests/test_pal_probe.c")\n'}, 0),
            ("Workbench entry", {"tests/test_workbench.mojo": "from test_sweep import main as check_sweep\n", "tests/test_pal_probe.c": "/* removed */"}, 1),
            ("Python test", {"tests/test_sweep_parity.py": 'COMMAND = ["mojo", "run", "tests/test_sweep.mojo", "tests/test_pal_probe.c"]\n'}, 0),
            ("workflow", {".github/workflows/ci.yml": "run: mojo run tests/test_sweep.mojo && cc tests/test_pal_probe.c\n"}, 0),
            ("longer name", {"pixi.toml": task + 'test-sweep = "mojo run tests/test_sweep_fast.mojo && tests/test_pal_probe_fast.c"\n'}, 2),
            ("document", {"docs/CI.md": "Run `tests/test_sweep.mojo` and `tests/test_pal_probe.c`.\n"}, 2),
        ]
        for name, edits, count in cases:
            with self.subTest(name), tempfile.TemporaryDirectory() as directory:
                write(Path(directory), files | edits)
                self.assertEqual(len(gate.check_test_suites(Path(directory))), count)

    def test_every_version_matches_the_workspace(self):
        tool = 'ENGINE_VERSION = "0.2.0"\n'
        aligned = {
            "scripts/package_common.py": tool, "scripts/build_sdk.py": tool, "scripts/malphas_cli.py": tool,
            "scripts/malphas_mcp.py": 'SERVER_INFO = {"name": "malphas-mcp", "version": "0.2.0"}\n',
            "docs/maturity.json": '{\n  "release": "0.2.0",\n  "subsystems": []\n}\n',
            "README.md": "tar -xzf malphas-0.2.0-linux-x86_64.tar.gz\n",
        }
        cases = [
            ("aligned", {}, []),
            ("stale tool", {"scripts/malphas_cli.py": tool.replace("0.2", "0.1")}, ["scripts/malphas_cli.py"]),
            ("stale server", {"scripts/malphas_mcp.py": 'SERVER_INFO = {"version": "0.1.0"}\n'}, ["scripts/malphas_mcp.py"]),
            ("suffix", {"docs/maturity.json": '{\n  "release": "0.2.0-dev"\n}\n'}, ["docs/maturity.json"]),
            ("no constant", {"scripts/build_sdk.py": "import package_common\n"}, ["scripts/build_sdk.py"]),
            ("new release", {"pixi.toml": '[workspace]\nversion = "0.3.0"\n'}, [*list(aligned)[:5], "README.md:1"]),
            ("stale archive", {"docs/GUIDE.md": "\nmalphas-player-0.1.0-win64-x86_64.zip\n"}, ["docs/GUIDE.md:2"]),
            ("archive that no script writes", {"README.md": "malphas-engine-0.2.0-linux-x86_64.tar.gz\n"}, ["README.md:1"]),
            ("other archives", {"README.md": "malphas-libs-src-0.2.0.tar.gz malphas-sdk-0.2.0-alpha-linux-x86_64-v3.tar.gz\n"}, []),
            ("history", {"CHANGELOG.md": "malphas-0.1.0-linux-x86_64.tar.gz\n"}, []),
            ("migration guide", {"docs/MIGRATION.md": "malphas-0.1.0-linux-x86_64.tar.gz\n"}, []),
        ]
        for name, edits, sites in cases:
            with self.subTest(name), tempfile.TemporaryDirectory() as directory:
                write(Path(directory), {"pixi.toml": '[workspace]\nversion = "0.2.0"\n'} | aligned | edits)
                errors = gate.check_versions(Path(directory))
                self.assertEqual([error.split()[1].rstrip(":") for error in errors], sites)

    def test_repository_is_clean(self):
        out_params, cpu_counts = gate.check_out_params(ROOT), gate.check_cpu_counts(ROOT)
        self.assertEqual(
            [
                *out_params[0], *cpu_counts[0], *gate.check_packages(ROOT), *gate.check_test_suites(ROOT),
                *gate.check_versions(ROOT), *gate.check_derived_schema_hashes(ROOT), *gate.check_reachability(ROOT),
            ],
            [],
        )
        self.assertEqual([*out_params[1], *cpu_counts[1]], [], "allowlist entries that are no longer needed")


if __name__ == "__main__":
    unittest.main()
