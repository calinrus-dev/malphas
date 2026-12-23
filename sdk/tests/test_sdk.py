#!/usr/bin/env python3
"""Calls every declared export of the ECS library through ctypes."""

from __future__ import annotations

import ctypes as C
import math
import platform
import re
import sys
from pathlib import Path

INCLUDE = Path(__file__).resolve().parent.parent / "include"
U32, U64, I32, F32, PTR = C.c_uint32, C.c_uint64, C.c_int32, C.c_float, C.c_void_p
SCALARS = {"uint32_t": U32, "uint64_t": U64, "int32_t": I32, "float": F32}
INVALID = 0xFFFFFFFFFFFFFFFF


def bind(lib_path: Path, header: str, called: set[str]) -> tuple[dict, list[str]]:
    """Prototypes come from the header, so a signature change there is exercised here."""
    lib = C.CDLL(str(lib_path))
    text = re.sub(r"/\*.*?\*/", "", (INCLUDE / header).read_text(encoding="utf-8"), flags=re.S)
    functions = {}
    for result, name, params in re.findall(r"^[A-Z]+_API\s+([^;(]*?)\b(\w+)\s*\(([^)]*)\)\s*;", text, re.M | re.S):
        fn = getattr(lib, name)
        result = result.strip()
        fn.restype = None if result == "void" else PTR if "*" in result else SCALARS[result]
        fn.argtypes = [
            PTR if "*" in p or "Fn " in p else SCALARS[p.replace("const", "").split()[0]]
            for p in (p.strip() for p in params.split(",")) if p != "void"
        ]

        def call(*args, _fn=fn, _name=name):
            called.add(_name)
            return _fn(*args)

        functions[name] = call
    return functions, list(functions)


def floats(*values: float):
    return (F32 * len(values))(*values)


def struct(name: str, *fields):
    return type(name, (C.Structure,), {"_fields_": list(fields)})


FieldDesc = struct("FieldDesc", ("offset", U32), ("size_bytes", U32))
ComponentDesc = struct("ComponentDesc", ("name", C.c_char_p), ("fields", PTR), ("field_count", U32),
                       ("size_bytes", U32), ("align_bytes", U32), ("storage", U32))
ComponentInfo = struct("ComponentInfo", ("size_bytes", U32), ("align_bytes", U32), ("storage", U32),
                       ("field_count", U32), ("name", C.c_char * 32))
SlabView = struct("SlabView", *[(n, PTR) for n in ("entity_ids", "lx", "ly", "lz", "vx", "vy", "vz")],
                  ("count", U32), ("arch_index", U32), ("slab_index", U32), ("reserved", U32))
Query = struct("Query", ("all", U64 * 4), ("any", U64 * 4), ("none", U64 * 4),
               ("changed_component", U32), ("changed_since", U32))
SparseView = struct("SparseView", ("entity_ids", PTR), ("data", PTR), ("epochs", PTR), ("count", U32), ("stride", U32))
Command = struct("Command", ("op", U32), ("component", U32), ("entity", U64), ("target", U64), ("data", PTR))
RelationQuery = struct("RelationQuery", ("source", U64), ("target", U64), ("relation", U32), ("reserved", U32))


def test_ecs(m: dict) -> None:
    assert m["mecs_abi_version"]() == 1
    w = m["mecs_world_create"](256, None, None)
    assert w
    pos, out = floats(1, 2, 3), floats(0, 0, 0)
    a = m["mecs_spawn"](w, 0, pos, None)
    assert m["mecs_spawn"](w, 0, floats(math.nan, 0, 0), None) == INVALID
    ids = (U64 * 8)()
    assert m["mecs_spawn_batch"](w, 2, 8, ids) == 8
    assert m["mecs_is_alive"](w, a) == 1 and m["mecs_entity_count"](w) == 9 and m["mecs_archetype_count"](w) >= 2
    assert m["mecs_set_pos"](w, a, floats(4, 5, 6)) == 0 and m["mecs_get_pos"](w, a, out) == 0 and list(out) == [4, 5, 6]

    fields = (FieldDesc * 2)((0, 4), (4, 4))
    cid = m["mecs_register_component"](w, C.byref(ComponentDesc(b"uv", C.addressof(fields), 2, 8, 4, 1)))
    assert cid >= 8 and m["mecs_find_component"](w, b"uv") == cid
    sparse = m["mecs_register_component"](w, C.byref(ComponentDesc(b"note", None, 0, 4, 4, 2)))
    info = ComponentInfo()
    assert m["mecs_get_component_info"](w, cid, C.byref(info)) == 0 and info.name == b"uv" and info.field_count == 2
    value, got = floats(7, 8), floats(0, 0)
    assert m["mecs_add_component"](w, a, cid) == 0 and m["mecs_has_component"](w, a, cid) == 1
    assert m["mecs_set_component"](w, a, cid, value) == 0 and m["mecs_get_component"](w, a, cid, got) == 0
    assert list(got) == [7, 8]
    assert m["mecs_get_component"](w, ids[0], cid, got) == -20 and m["mecs_add_component"](w, a, 200) == -21
    assert m["mecs_set_component"](w, a, sparse, floats(1)) == 0
    sv = SparseView()
    assert m["mecs_sparse_view"](w, sparse, C.byref(sv)) == 0 and sv.count == 1

    mask = (U64 * 4)(0, 0, 0, 0)
    mask[cid // 64] = 1 << (cid % 64)
    assert m["mecs_spawn_archetype"](w, mask, 3, ids) == 3
    views = (SlabView * 32)()
    total = m["mecs_iter_slabs"](w, 1, views, 32)
    query = Query()
    query.all[0] = 1
    assert m["mecs_query_slabs"](w, C.byref(query), views, 32) == total
    query.all = mask
    assert m["mecs_query_slabs"](w, C.byref(query), views, 32) >= 1
    column = m["mecs_slab_column"](w, views, cid, 1)
    assert column and C.cast(column, C.POINTER(F32 * 1)).contents[0] in (0.0, 8.0)
    seen = m["mecs_epoch"](w)
    assert m["mecs_advance_epoch"](w) == seen + 1
    assert m["mecs_slab_changed_tiles"](w, views, cid, seen) == 0
    assert m["mecs_slab_mark_changed"](w, views, cid) == 0 and m["mecs_slab_changed_tiles"](w, views, cid, seen) != 0

    assert m["mecs_cmd_reserve"](w) == 0
    cmd = Command(5, cid, a, 0, C.cast(floats(9, 10), PTR))
    assert m["mecs_cmd_push"](w, 0, C.byref(cmd)) == 0 and m["mecs_cmd_flush"](w) == 1
    assert m["mecs_get_component"](w, a, cid, got) == 0 and list(got) == [9, 10]

    rel = m["mecs_register_relation"](w, b"likes", 0)
    assert rel >= 3 and m["mecs_add_relation"](w, a, rel, ids[0]) == 0 and m["mecs_has_relation"](w, a, rel, ids[0]) == 1
    targets = (U64 * 4)()
    assert m["mecs_query_relation"](w, C.byref(RelationQuery(a, 0, rel, 0)), targets, 4) == 1 and targets[0] == ids[0]
    assert m["mecs_remove_relation"](w, a, rel, ids[0]) == 0 and m["mecs_remove_relation"](w, a, rel, ids[0]) == -20

    assert m["mecs_set_parent"](w, ids[0], a) == 0 and m["mecs_set_parent"](w, a, ids[0]) == -24
    parent = U64()
    assert m["mecs_get_parent"](w, ids[0], C.byref(parent)) == 0 and parent.value == a
    assert m["mecs_update_world_positions"](w) == 0
    assert m["mecs_get_component"](w, ids[0], 2, out) == 0 and list(out) == [4, 5, 6]

    prefab = m["mecs_spawn"](w, 1 << 5, pos, None)
    assert m["mecs_instantiate"](w, prefab, 2, None) == 2
    need = m["mecs_snapshot_bytes"](w)
    buf = C.create_string_buffer(need)
    assert m["mecs_snapshot_save"](w, buf, need - 1) == 0 and m["mecs_snapshot_save"](w, buf, need) == need
    assert m["mecs_remove_component"](w, a, cid) == 0 and m["mecs_has_component"](w, a, cid) == 0
    assert m["mecs_despawn"](w, a) == 0 and m["mecs_despawn"](w, a) == -2
    assert m["mecs_snapshot_load"](w, buf, need) == 0 and m["mecs_is_alive"](w, a) == 1
    assert m["mecs_snapshot_load"](w, buf, 8) == -23
    assert m["mecs_despawn_recursive"](w, a) == 2
    assert m["mecs_world_clear"](w) == 0 and m["mecs_entity_count"](w) == 0
    m["mecs_world_destroy"](w)


def main() -> int:
    sdk_dir = Path(sys.argv[1])
    ext = ".dylib" if platform.system() == "Darwin" else ".so"
    called: set[str] = set()
    declared: list[str] = []
    for stem, header, test in (("ecs", "malphas_ecs.h", test_ecs),):
        functions, names = bind(sdk_dir / f"libmalphas_{stem}{ext}", header, called)
        declared += names
        test(functions)
    assert set(declared) == called, f"never called: {sorted(set(declared) - called)}"
    print(f"PASS SDK PYTHON | {len(called)} exports through ctypes")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
