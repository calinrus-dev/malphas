"""Each invariant rejects the defect it was written for and accepts the corrected source."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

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

    def test_layout_changes_require_their_constant(self):
        write(self.root, FILES)
        git(self.root, "init", "-q")
        git(self.root, "add", ".")
        git(self.root, "commit", "-qm", "base")
        state, types, world, header = FILES
        swapped = TYPES.replace("    var length: Int32\n    var kind: Int32\n", "    var kind: Int32\n    var length: Int32\n")
        field = ("    var ecs: EcsWorld\n", "    var ecs: EcsWorld\n    var open: UInt32\n")
        cases = [
            ("unchanged", {}, []),
            ("new field", {state: STATE.replace(*field)}, ["WORKBENCH_SCHEMA_HASH"]),
            ("new field and hash", {state: STATE.replace(*field).replace("0x10", "0x11")}, []),
            ("nested reorder", {types: swapped}, ["WORKBENCH_SCHEMA_HASH"]),
            ("nested reorder and hash", {types: swapped, state: STATE.replace("0x10", "0x11")}, []),
            ("array capacity", {types: TYPES.replace("= 8", "= 16")}, ["WORKBENCH_SCHEMA_HASH"]),
            ("method and docstring", {state: STATE.replace("local = 0", "other = 1").replace("kept", "held")}, []),
            ("struct moved between files", {types: "", "runtime/workbench/log.mojo": TYPES}, []),
            ("world field", {world: WORLD + "    var epoch: UInt64\n"}, ["ECS_WORLD_SCHEMA_HASH"]),
            ("world field and hash", {world: WORLD.replace("0x20", "0x21") + "    var epoch: UInt64\n"}, []),
            ("C field type", {header: HEADER.replace("uint64_t base", "uint32_t base")}, ["MALPHAS_ABI_VERSION"]),
            ("C array length", {header: HEADER.replace("SLOTS 4", "SLOTS 6")}, ["MALPHAS_ABI_VERSION"]),
            ("C field after a nested union", {header: HEADER.replace("uint32_t kind", "uint64_t kind")}, ["MALPHAS_ABI_VERSION"]),
            ("C nested union member", {header: HEADER.replace("x, y;", "y, x;")}, ["MALPHAS_ABI_VERSION"]),
            ("C nested union and version", {header: HEADER.replace("x, y;", "y, x;").replace("1u", "2u")}, []),
            ("C embedded union", {header: HEADER.replace("double real", "float real")}, ["MALPHAS_ABI_VERSION"] * 2),
            ("C comment", {header: HEADER.replace("bytes", "address")}, []),
            ("C field and version", {header: HEADER.replace("base;", "at;").replace("1u", "2u")}, []),
        ]
        for name, edits, constants in cases:
            with self.subTest(name):
                git(self.root, "checkout", "-q", "-f", "HEAD")
                write(self.root, edits)
                errors = gate.check_schema_bumps(self.root, "HEAD")
                self.assertEqual([e.split("Bump ")[1].split()[0] for e in errors], constants, errors)

        write(self.root, FILES | {state: STATE.replace(*field)})
        git(self.root, "commit", "-qam", "edit")
        errors = gate.check_schema_bumps(self.root, "HEAD^")
        self.assertEqual((len(errors), "changed (EditorWorldState)." in errors[0]), (1, True), errors)

        command = [sys.executable, str(ROOT / "scripts/check_invariants.py"), "--root", str(self.root), "--base"]
        for base, code in (("HEAD^", 1), ("HEAD", 0), ("missing", 2)):
            result = subprocess.run([*command, base], capture_output=True, text=True)
            self.assertEqual(result.returncode, code, result.stdout + result.stderr)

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

    def test_repository_is_clean(self):
        errors = [*gate.check_out_params(ROOT)[0], *gate.check_cpu_counts(ROOT)[0], *gate.check_packages(ROOT)]
        self.assertEqual(errors, [])


if __name__ == "__main__":
    unittest.main()
