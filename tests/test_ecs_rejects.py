"""Components and resources that own memory must not compile; `Copyable` structs of plain data must."""

import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

PACKAGES = Path(__file__).resolve().parent.parent / "packages"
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
    "a resource with a List": "    _ = w.insert_resource(Path([1, 2, 3]))\n",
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
    var bones = w.get[Pose](e).value().bone + w.get[Cold[Pose]](e).value().value.bone
    bones += w.get[Sparse[Pose]](e).value().value.bone + w.resource[Pose]().value().get().bone
    var s = w.spawn(Stats(2.0, 9))
    if bones != 18 or w.get[Pose](e).value().m[15] != 7.0 or w.get[Stats](s).value().mana != 9:
        raise Error("stored values differ")
"""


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
                    self.assertIn("ECS components and resources are copied as bytes", result.stderr)

    def test_plain_data_without_trivial_passing_is_stored(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "case.mojo"
            source.write_text(PRELUDE.replace("def main() raises:", POD + "def main() raises:") + USES_POD)
            result = subprocess.run([MOJO, "run", "-I", str(PACKAGES), str(source)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)


if __name__ == "__main__":
    unittest.main()
