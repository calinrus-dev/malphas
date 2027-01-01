"""Released scene files hold what the table of `modules/sim_runtime/scene_ids.mojo` says, hash by hash and object by object."""

import re
import struct
import sys
import unittest
from collections import Counter
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))

from check_invariants import component_hash  # noqa: E402

FIXTURES = ROOT / "tests/fixtures/scenes"
WITH_FIELDS = "v0.4.0-*"  # These describe their fields, so they need no frozen row
ROW_RE = re.compile(r'^    if (hash == .*): return "([^"]+)"$', re.MULTILINE)
KEEP_SCALE = 0x63CC906D54D318F3
# Module of each type when the release saved it. `scene_refs` moved from `ecs` to `scene` after v0.1.0.
MODULES = {
    **dict.fromkeys(("SceneLight", "PbrMaterial", "SceneCamera", "SceneEnvironment", "SceneAnimator", "MaterialCoverage", "Collider"), ("scene.scene_components",)),
    **dict.fromkeys(("AuthoredMeshRef", "SceneRoleBindings"), ("ecs.scene_refs", "scene.scene_refs")),
    **dict.fromkeys(("LocalRotation", "WorldBasis", "KeepScale"), ("ecs.world_basis",)),
}
# Objects with each component, from tests/fixtures/scenes/README.md.
CENSUS = {
    "v0.1.0.mscene": (12, {
        "AuthoredMeshRef": 6, "PbrMaterial": 6, "MaterialCoverage": 1, "SceneLight": 3, "SceneCamera": 1, "SceneEnvironment": 1,
        "SceneAnimator": 1, "SceneRoleBindings": 1,
    }),
    "v0.2.1-keep-scale.mscene": (3, {"PbrMaterial": 2, "LocalRotation": 1, "WorldBasis": 2, "KeepScale": 2}),
    "v0.2.1-deleted-object.mscene": (2, {"PbrMaterial": 1, "Collider": 1}),
}


def released() -> dict[int, tuple[str, dict[str, tuple[int, str]]]]:
    """Hash to the name of the type and the offset and kind of its frozen fields."""
    rows = {}
    for condition, text in ROW_RE.findall((ROOT / "modules/sim_runtime/scene_ids.mojo").read_text(encoding="utf-8")):
        name, *words = text.split()
        fields, at = {}, 0
        for word in words:
            field, _, kind = word.partition(":")
            size = int((kind or "f4")[1])
            at += -at % size
            fields[field] = at, kind or "f4"
            at += size
        for value in re.findall(r"0x[0-9A-F]{16}", condition):
            rows[int(value, 16)] = name.removeprefix("malphas."), fields
    return rows


def read_scene(path: Path) -> tuple[dict[int, tuple[int, int]], int, Counter]:
    """Id to hash and size of each schema entry, the number of objects, and how many hold each id."""
    data = path.read_bytes()
    count, field_count, payload = *struct.unpack_from("<II", data, 64), struct.unpack_from("<Q", data, 72)[0]
    assert data[:8] == b"MSCENE01" and field_count == 0
    entries = {}
    for i in range(count):
        cid, size, _, schema = struct.unpack_from("<HHIQ", data, 96 + 48 * i)
        entries[cid] = schema, size
    archetypes, objects, _, flags = struct.unpack_from("<IIII", data, payload + 12)
    assert flags & 0x8, "a scene has exact handles"
    at, held = payload + 32, Counter()
    for _ in range(archetypes):
        *masks, _, rows, columns, hot, cold = struct.unpack_from("<5QIHBB", data, at)
        held.update({64 * w + bit: rows for w, mask in enumerate(masks) for bit in range(64) if mask >> bit & 1})
        at += 48
        sizes = [struct.unpack_from("<H", data, at + 4 * k + 2)[0] for k in range(hot + cold)]
        at += 4 * len(sizes) + rows * (8 + 4 * columns.bit_count()) + sum(rows * size + -(rows * size) % 4 for size in sizes)
    return entries, objects, held


class SceneCompatTest(unittest.TestCase):
    def test_each_frozen_row_gives_the_hash_that_a_release_wrote(self):
        rows = released()
        self.assertEqual(len(rows), 14)
        derived = {
            int(component_hash(f"{module}.{name}", fields), 16)
            for name, fields in rows.values() for module in MODULES[name]
        }
        self.assertEqual(derived, set(rows))
        written = {schema for file in CENSUS for path in [FIXTURES / file] for schema, _ in read_scene(path)[0].values()}
        self.assertEqual(set(rows) - written, {KEEP_SCALE})  # v0.2.1 left out the entry of the only tag, bit 8

    def test_released_scenes_hold_their_objects(self):
        rows = released()
        self.assertEqual({path.name for path in FIXTURES.glob("*.mscene") if not path.match(WITH_FIELDS)}, set(CENSUS))
        for file, (objects, expected) in CENSUS.items():
            with self.subTest(file):
                entries, count, held = read_scene(FIXTURES / file)
                self.assertEqual(count, objects)
                self.assertEqual(sum(schema not in rows for cid, (schema, _) in entries.items() if cid >= 8), 0)
                found = {"KeepScale": held[8]} if held[8] else {}
                for cid, (schema, size) in entries.items():
                    if cid < 8:
                        continue
                    name, fields = rows[schema]
                    end = max(at + int(kind[1]) for at, kind in fields.values())
                    self.assertEqual(size, end, name)
                    if held[cid]:
                        found[name] = held[cid]
                self.assertEqual(found, expected)


if __name__ == "__main__":
    unittest.main()
