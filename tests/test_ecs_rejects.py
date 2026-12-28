"""Programs that the ECS and the audio world must reject at compile time, each next to one that they must accept."""

import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PACKAGES = ROOT / "packages"
MOJO = shutil.which("mojo")

PRELUDE = """\
from std.ffi import external_call
from ecs import Cold, Sparse, World, PagePtr


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[PagePtr]:
    return external_call["aligned_alloc", PagePtr](UInt64(64), (size + 63) & ~UInt64(63))


def _free(ptr: PagePtr, size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


@fieldwise_init
struct Name(Copyable):
    var text: String


@fieldwise_init
struct Path(Copyable):
    var points: List[Int]


struct Labels(Copyable):
    var text: Array[String, 4]

    def __init__(out self):
        self.text = Array[String, 4](fill=String())


def _world() raises -> World:
    try:
        return World.create(_alloc, _free, 64)
    except e:
        raise Error("World.create failed")


def main() raises:
    var w = _world()
"""

REJECTED = {
    "a component with a String": "    _ = w.spawn(Name(String('x') * 64))\n",
    "an owning type inside Cold": "    _ = w.spawn(Cold(Name(String('x'))))\n",
    "an owning type inside Sparse": "    _ = w.spawn(Sparse(Path([1])))\n",
    "an array of String": "    _ = w.spawn(Labels())\n",
}

POD = """\
@fieldwise_init
struct Pose(Copyable):
    var m: Array[Float32, 16]
    var bone: Int32


@fieldwise_init
struct Stats(Copyable):
    var hp: Float32
    var mana: Int32


"""

USES_POD = """\
    var m = Array[Float32, 16](fill=0)
    m[15] = 7.0
    var e = w.spawn(Pose(m.copy(), 3), Cold(Pose(m.copy(), 4)), Sparse(Pose(m.copy(), 5)))
    if not w.insert_resource(Pose(m.copy(), 6)):
        raise Error("resource")
    if not w.insert_resource(Path([1, 2, 3])) or w.resource[Path]().value().get().points[2] != 3:
        raise Error("a resource with a List")
    var bones = w.get[Pose](e).value().bone + w.get[Cold[Pose]](e).value().value.bone
    bones += w.get[Sparse[Pose]](e).value().value.bone + w.resource[Pose]().value().get().bone
    var s = w.spawn(Stats(2.0, 9))
    if bones != 18 or w.get[Pose](e).value().m[15] != 7.0 or w.get[Stats](s).value().mana != 9:
        raise Error("stored values differ")
"""

VIEWS = """\
@fieldwise_init
struct Pos(TrivialRegisterPassable):
    var x: Float32
    var y: Float32


@fieldwise_init
struct Hits(TrivialRegisterPassable):
    var count: Int


struct Parts:
    pass


"""

CASE = """\
def case_{i}(mut w: World, var other: World, mut q: Query[{access}[Pos]], e: Entity, snap: Span[UInt8, _],
    ents: Span[mut=True, Entity, _], rows: Span[Pos, _], spawner: Spawner[Pos], mut schedule: Schedule) raises EcsError:
{body}

"""

KEPT_COLUMN = """\
    var kept: Optional[Span[Float32, StorageOrigin[origin_of(w)]]] = None
    for slab in q.slabs(w):
        kept = slab.mut_col[Pos, "x"]()
    {change}  # change
    print(kept.value()[0])  # use
"""

CHANGES = (
    "_ = w.load_snapshot(snap)", "_ = w.despawn(e)", "_ = w.despawn_recursive(e)", "_ = w.insert(e, Hits(1))",
    "_ = w.set(e, Pos(1.0, 2.0))", "_ = w.remove[Pos](e)", "_ = w.add_tag[Parts](e)", "_ = w.spawn(Pos(1.0, 2.0))",
    "_ = w.spawn_empty_batch[Pos](4, ents)", "_ = w.spawn_batch_into[Pos](rows, ents)", "_ = spawner.spawn(w, Pos(1.0, 2.0))",
    "_ = w.instantiate_prefab(e, 1, ents)", "_ = w.reparent(e, e)", "_ = w.add_relation[Parts](e, e)", "_ = w.flush_commands()",
    "_ = schedule.run(w)", "_ = ecs_despawn(w.raw_mut(), e.raw())", "w = other^",
)

TIERS = {
    "iter": ("Mut", "view.set(Pos(1.0, 2.0))"), "read_iter": ("Read", "print(view.get[Pos]().x)"),
    "slabs": ("Mut", 'view.mut_col[Pos, "x"]()[0] = 1.0'), "read_slabs": ("Read", 'print(view.col[Pos, "x"]()[0])'),
    "tiles": ("Mut", 'view.store[Pos, "x"](0.0)'), "read_tiles": ("Read", 'print(view.load[Pos, "x"]()[0])'),
}

DESPAWNS_ITS_ROW = "    for row in q.iter(w):  # use\n        _ = w.despawn(row.entity())  # change\n"

# The change comes before a use of the same view, or before the next step of the loop.
TIER_BODIES = (
    "    for view in q.{tier}(w):\n        _ = w.despawn(e)  # change\n        {use}  # use\n        break\n",
    "    for view in q.{tier}(w):  # use\n        {use}\n        _ = w.despawn(e)  # change\n",
)

# Each call writes its results into a span that the caller lent for reading.
READ_ONLY_OUTPUTS = """\


def outputs(mut w: World, e: Entity, ents: ImmSpan[Entity, _], pos: ImmSpan[Pos, _], hits: ImmSpan[Hits, _],
    data: ImmSpan[UInt8, _]):
    _ = w.spawn_empty_batch[Pos](1, ents)  # output
    _ = w.spawn_batch_into[Pos](pos, ents)  # output
    _ = w.spawn_batch_into[Pos, Hits](pos, hits, ents)  # output
    _ = w.spawn_batch_into[Pos, Hits, Entity](pos, hits, ents, ents)  # output
    _ = w.relation_targets[Parts](e, ents)  # output
    _ = w.relation_sources[Parts](e, ents)  # output
    _ = w.instantiate_prefab(e, 1, ents)  # output
    _ = w.save_snapshot(data)  # output
"""

KEEPS_VIEWS = """\
    for i in range(601):
        _ = w.spawn(Pos(Float32(i), 0.0))
    _ = w.insert_resource(Hits(0))
    var cmds = w.commands()
    var events = w.event_writer[Hits]()
    var hits = w.resource_mut[Hits]().value()
    var q = w.query[Mut[Pos]]()
    var inner = w.query[Read[Pos]]()
    for row in q.iter(w):
        _ = cmds.despawn(row.entity())
        hits.get().count += 1
        if hits.get().count == 1:
            _ = events.send(Hits(1))
            for slab in inner.read_slabs(w):
                hits.get().count += 1000 * len(slab.col[Pos, "x"]())
        if not w.is_alive(row.entity()):
            raise Error("a deferred command ran inside the loop")
        row.set(Pos(7.0, 0.0))
    if hits.get().count != 601601 or w.flush_commands() != 601 or w.entity_count() != 0:
        raise Error("the loop did not reach every row")
    _ = cmds.despawn(w.spawn(Pos(3.0, 0.0)))
    var kept: Optional[Span[Float32, StorageOrigin[origin_of(w)]]] = None
    for slab in q.slabs(w):
        kept = slab.mut_col[Pos, "x"]()
    if kept.value()[0] != 3.0 or w.flush_commands() != 1:
        raise Error("the kept column differs")
"""

# A second world with the same page addresses would free them again.
WORLD_TRANSFER = """\
from audio import MalphasAudioWorld
from ecs import EcsWorld


def main():
    var ecs = EcsWorld.empty()
    var audio = MalphasAudioWorld.empty()
    var next_ecs = ecs{transfer}
    var next_audio = audio{transfer}
    _ = next_ecs^
    _ = next_audio^
"""


@unittest.skipUnless(MOJO, "mojo is not on PATH")
class StorageViews(unittest.TestCase):
    def run_program(self, imports, main):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "case.mojo"
            source.write_text(PRELUDE.replace("Sparse, World", imports).replace("def main()", VIEWS + "def main()") + main)
            return source.read_text(), subprocess.run([MOJO, "run", "-I", str(PACKAGES), str(source)], capture_output=True, text=True)

    def test_a_view_does_not_outlive_a_change_of_the_world(self):
        bodies = [("Mut", KEPT_COLUMN.format(change=change)) for change in CHANGES] + [("Mut", DESPAWNS_ITS_ROW)]
        bodies += [(access, body.format(tier=tier, use=use)) for tier, (access, use) in TIERS.items() for body in TIER_BODIES]
        cases = "\n" + "".join(CASE.format(i=i, access=access, body=body) for i, (access, body) in enumerate(bodies))
        source, result = self.run_program("Entity, Mut, Query, Read, Schedule, Sparse, Spawner, StorageOrigin, World, EcsError, ecs_despawn", cases)
        lines = source.splitlines()
        uses = [str(i) for i, line in enumerate(lines, 1) if line.endswith("# use")]
        changes = [str(i) for i, line in enumerate(lines, 1) if line.endswith("# change")]
        found = re.findall(
            r":(\d+):\d+: error: use of invalidated interior reference 'w\._raw\.archetypes_ptr\[\"storage\"\]'\n"
            r".*\n.*\n.*:(\d+):\d+: note: origin was invalidated here", result.stderr)
        self.assertEqual(sorted(found), sorted(zip(uses, changes)), result.stderr)
        self.assertEqual(result.stderr.count("error: "), len(bodies) + 1, result.stderr)   # and the closing line of the compiler

    def test_an_output_span_must_be_mutable(self):
        source, result = self.run_program("Entity, Sparse, World", READ_ONLY_OUTPUTS)
        outputs = [str(i) for i, line in enumerate(source.splitlines(), 1) if line.endswith("# output")]
        self.assertEqual(re.findall(r":(\d+):\d+: error: (?:invalid call|no matching)", result.stderr), outputs, result.stderr)

    def test_deferred_changes_and_kept_columns_compile(self):
        _, result = self.run_program("Mut, Read, Sparse, StorageOrigin, World", KEEPS_VIEWS)
        self.assertEqual(result.returncode, 0, result.stderr)


@unittest.skipUnless(MOJO, "mojo is not on PATH")
class OwningComponents(unittest.TestCase):
    def test_types_that_own_memory_do_not_compile(self):
        with tempfile.TemporaryDirectory() as directory:
            for name, body in REJECTED.items():
                with self.subTest(name):
                    source = Path(directory) / "case.mojo"
                    source.write_text(PRELUDE + body)
                    result = subprocess.run([MOJO, "run", "-I", str(PACKAGES), str(source)], capture_output=True, text=True)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("ECS components are copied as bytes", result.stderr)

    def test_plain_data_without_trivial_passing_is_stored(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "case.mojo"
            source.write_text(PRELUDE.replace("def main() raises:", POD + "def main() raises:") + USES_POD)
            result = subprocess.run([MOJO, "run", "-I", str(PACKAGES), str(source)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)


@unittest.skipUnless(MOJO, "mojo is not on PATH")
class WorldOwnership(unittest.TestCase):
    def test_worlds_move_and_do_not_copy(self):
        folders = ("packages", "modules", "runtime", "deps/phoenix/src")
        includes = [flag for folder in folders for flag in ("-I", str(ROOT / folder))]
        rejected = [f"'{world}' value has no attribute 'copy'" for world in ("EcsWorld", "MalphasAudioWorld")]
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "case.mojo"
            for transfer, errors in ("^", []), (".copy()", rejected):
                with self.subTest(transfer):
                    source.write_text(WORLD_TRANSFER.format(transfer=transfer))
                    result = subprocess.run([MOJO, "run", *includes, str(source)], capture_output=True, text=True)
                    self.assertEqual(re.findall(r"case\.mojo:\d+:\d+: error: (.*)", result.stderr), errors, result.stderr)
                    self.assertEqual(result.returncode == 0, not errors, result.stderr)


if __name__ == "__main__":
    unittest.main()
