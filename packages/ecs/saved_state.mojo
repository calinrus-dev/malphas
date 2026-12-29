"""The bytes that a saved game keeps of the resources of a project."""

from std.hash import Hashable
from std.sys import align_of, size_of
from std.utils import StaticTuple


trait SavedState(Hashable, Movable):
    """A resource that goes into a saved game under a name of its own: 1 to 31 bytes of printable ASCII, not `malphas.*`.

    `__init__` reads what `save` wrote, in the same order. A value that reads more or less than that starts anew.
    """
    comptime STATE_NAME: StaticString
    def save(self, mut data: StateWriter): ...
    def __init__(out self, mut data: StateReader): ...


struct SavedRecord(TrivialRegisterPassable):
    """What comes before the bytes of a value, which take a multiple of 8."""
    var name: StaticTuple[UInt8, 32]
    var size: UInt32
    var session: UInt32  # 1 for a type with the `SessionState` trait


def state_name_valid(name: StaticString) -> Bool:
    var text = name.as_bytes(); var valid = 1 <= len(text) <= 31 and not name.startswith("malphas.")
    for i in range(len(text)): valid = valid and 32 <= text[i] < 127
    return valid


@fieldwise_init
struct StateWriter(Movable):
    """Takes the fields of a `SavedState`. Past `capacity` it only counts, and the game is not saved."""
    var place: Pointer[UInt8, MutUntrackedOrigin]
    var capacity: Int
    var size: Int

    def write[T: TrivialRegisterPassable](mut self, value: T):
        var copy = value
        self.write_bytes(Span(unsafe_ptr=Pointer(to=copy).unsafe_bitcast[UInt8](), length=size_of[T]()))

    def write_bytes(mut self, bytes: Span[UInt8, _]):
        for i in range(len(bytes) if self.size + len(bytes) <= self.capacity else 0): self.place[unsafe_offset=self.size + i] = bytes[i]
        self.size += len(bytes)

    def pad(mut self, align: Int):
        while self.size % align != 0: self.write(UInt8(0))


@fieldwise_init
struct StateReader(Movable):
    """Gives the fields of a `SavedState` back. Reading past the end gives zeros and clears `ok`."""
    var place: Pointer[UInt8, MutUntrackedOrigin]
    var remaining: Int
    var ok: Bool

    def read[T: TrivialRegisterPassable](mut self) -> T:
        comptime assert align_of[T]() <= 8, "Read a wide SIMD value by its parts"
        var words = Array[UInt64, (size_of[T]() + 7) // 8](fill=0)
        self.read_bytes(Span(unsafe_ptr=words.unsafe_ptr().unsafe_bitcast[UInt8](), length=size_of[T]()))
        return words.unsafe_ptr().unsafe_bitcast[T]()[]

    def read_bytes(mut self, dst: Span[mut=True, UInt8, _]):
        self.ok = self.ok and len(dst) <= self.remaining
        for i in range(len(dst)): dst[i] = self.place[unsafe_offset=i] if self.ok else 0
        if self.ok: self.place = self.place.unsafe_offset(len(dst)); self.remaining -= len(dst)
