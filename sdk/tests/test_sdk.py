#!/usr/bin/env python3
"""Calls every declared export of both SDK libraries through ctypes."""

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


BodyDesc = struct("BodyDesc", ("motion_type", U32), ("shape_kind", U32), ("pos", F32 * 3), ("vel", F32 * 3),
                  ("half_extents", F32 * 3), ("mass", F32), ("restitution", F32), ("friction", F32),
                  ("pad0", U32), ("user_entity_id", U64))
Hit = struct("Hit", ("body", U64), ("distance", F32), ("pos", F32 * 3), ("normal", F32 * 3), ("hit", U32))
BodyInfo = struct("BodyInfo", ("user_entity_id", U64), ("motion_type", U32), ("shape_kind", U32), ("flags", U32),
                  ("half_extents", F32 * 3), ("mass", F32), ("restitution", F32), ("friction", F32),
                  ("linear_damping", F32), ("angular_damping", F32), ("reserved", U32))
Stats = struct("Stats", ("body", U32), ("awake", U32), ("sleeping", U32), ("pairs", U32), ("contacts", U32),
               ("reserved", U32 * 3))
Sweep = struct("Sweep", ("start", F32 * 3), ("end", F32 * 3), ("radius", F32), ("half_height", F32), ("ignore", U64))
Move = struct("Move", ("pos", F32 * 3), ("move", F32 * 3), ("radius", F32), ("half_height", F32),
              ("step_height", F32), ("max_slope_cos", F32), ("skin_width", F32), ("grounded", U32))
MoveResult = struct("MoveResult", ("pos", F32 * 3), ("normal", F32 * 3), ("ground_body", U64),
                    ("grounded", U32), ("pad0", U32))
SoaView = struct("SoaView", *[(f"c{i}", PTR) for i in range(6)], ("high_water", U32), ("body_count", U32))
Columns = struct("Columns", *[(f"c{i}", PTR) for i in range(16)], ("high_water", U32), ("body_count", U32))


def test_physics(m: dict) -> None:
    assert m["mphys_abi_version"]() == 1
    need = m["mphys_world_required_bytes"](64)
    storage = C.create_string_buffer(need)
    w = m["mphys_world_create"](64, storage, need)
    assert w and not m["mphys_world_create"](64, storage, need - 1)
    zero, up, down = floats(0, 0, 0), floats(0, 1, 0), floats(0, -1, 0)
    out, rot, alpha, three = floats(0, 0, 0), floats(0, 0, 0, 0), F32(), floats(0, 0, 0)
    assert m["mphys_set_gravity"](w, floats(0, -10, 0)) == 0 and m["mphys_get_gravity"](w, out) == 0 and out[1] == -10
    assert m["mphys_set_sleep_thresholds"](w, 0.5, 0.5, 1) == 0 and m["mphys_get_sleep_thresholds"](w, three) == 0
    assert list(three) == [0.5, 0.5, 1]
    sub = U32()
    assert m["mphys_set_fixed_step"](w, 0.01, 4) == 0 and m["mphys_get_fixed_step"](w, C.byref(alpha), C.byref(sub)) == 0
    assert sub.value == 4

    floor = BodyDesc(shape_kind=3, half_extents=floats(0, 3, 0))
    ball = BodyDesc(motion_type=2, pos=floats(0, 3, 0), half_extents=floats(0.5, 0.5, 0.5), mass=1, user_entity_id=9)
    f = m["mphys_spawn_body"](w, C.byref(floor))
    b = m["mphys_spawn_body"](w, C.byref(ball))
    assert m["mphys_is_alive"](w, b) == 1
    info = BodyInfo()
    assert m["mphys_get_body_info"](w, b, C.byref(info)) == 0 and info.user_entity_id == 9 and info.mass == 1
    assert m["mphys_step"](w, 0.01) == 0 and m["mphys_step"](w, math.nan) == -1
    assert m["mphys_advance"](w, 0.025, C.byref(alpha)) == 2 and abs(alpha.value - 0.5) < 1e-3
    assert m["mphys_get_pos"](w, b, out) == 0 and out[1] < 3
    assert m["mphys_get_pose"](w, b, out, rot) == 0 and rot[3] == 1
    assert m["mphys_get_interpolated_pose"](w, b, three, rot) == 0 and three[1] >= out[1]
    assert m["mphys_set_pos"](w, b, floats(0, 3, 0)) == 0
    assert m["mphys_set_pose"](w, b, floats(0, 3, 0), floats(0, 0, 0, 1)) == 0
    assert m["mphys_set_vel"](w, b, up) == 0 and m["mphys_get_vel"](w, b, out) == 0 and out[1] == 1
    assert m["mphys_set_ang_vel"](w, b, up) == 0 and m["mphys_get_ang_vel"](w, b, out) == 0 and out[1] == 1
    assert m["mphys_apply_impulse"](w, b, up) == 0
    assert m["mphys_apply_impulse_at_point"](w, b, up, zero) == 0
    assert m["mphys_apply_angular_impulse"](w, b, up) == 0 and m["mphys_apply_impulse"](w, f, up) == -10
    assert m["mphys_set_damping"](w, b, 0, 0) == 0 and m["mphys_set_material"](w, b, 0.5, 0.5) == 0
    assert m["mphys_wake_body"](w, b) == 0 and m["mphys_is_sleeping"](w, b) == 0
    assert m["mphys_set_trigger"](w, b, 0) == 0 and m["mphys_set_vel"](w, b, zero) == 0

    hit = Hit()
    assert m["mphys_raycast"](w, floats(0, 10, 0), down, 100, C.byref(hit)) == 1 and hit.body == b
    assert m["mphys_raycast"](w, floats(0, 10, 0), zero, 100, C.byref(hit)) == -1
    assert m["mphys_sweep_sphere"](w, floats(0, 10, 0), floats(0, -10, 0), 0.5, C.byref(hit)) == 1 and hit.body == b
    sweep = Sweep(floats(0, 10, 0), floats(0, -10, 0), 0.3, 0.5, b)
    assert m["mphys_sweep_capsule"](w, C.byref(sweep), C.byref(hit)) == 1 and hit.body == f
    found = (U64 * 4)()
    assert m["mphys_overlap_sphere"](w, floats(0, 3, 0), 1, found, 4) == 1 and found[0] == b
    move = Move(floats(3, 3, 0), floats(-6, 0, 0), 0.3, 0.5, 0.3, 0.7, 0.02, 0)
    blocked, through = MoveResult(), MoveResult()
    assert m["mphys_move_character"](w, C.byref(move), C.byref(blocked)) == 0 and blocked.pos[0] > 0
    assert m["mphys_move_character_ignoring"](w, C.byref(move), b, C.byref(through)) == 0 and through.pos[0] < -2.9
    soa, columns, stats = SoaView(), Columns(), Stats()
    assert m["mphys_soa_view"](w, C.byref(soa)) == 0 and soa.body_count == 2
    assert m["mphys_body_columns"](w, C.byref(columns)) == 0 and columns.c0 == soa.c0
    assert m["mphys_get_stats"](w, C.byref(stats)) == 0 and stats.body == 2 and stats.awake == 1
    assert m["mphys_despawn_body"](w, b) == 0 and m["mphys_despawn_body"](w, b) == -2
    assert m["mphys_world_clear"](w) == 0 and m["mphys_is_alive"](w, f) == 0
    m["mphys_world_destroy"](w)


def main() -> int:
    sdk_dir = Path(sys.argv[1])
    ext = ".dylib" if platform.system() == "Darwin" else ".so"
    called: set[str] = set()
    declared: list[str] = []
    for stem, header, test in (("ecs", "malphas_ecs.h", test_ecs), ("physics", "malphas_physics.h", test_physics)):
        functions, names = bind(sdk_dir / f"libmalphas_{stem}{ext}", header, called)
        declared += names
        test(functions)
    assert set(declared) == called, f"never called: {sorted(set(declared) - called)}"
    print(f"PASS SDK PYTHON | {len(called)} exports through ctypes")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
