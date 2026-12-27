"""Names of the roles that this session has seen. A scene stores only their hashes."""

from std.utils import StaticTuple
from scene.scene_refs import ecs_role_hash_bytes
from workbench.state_fmt import text_ptr, text_span

comptime ROLE_NAME_SLOTS: Int = 16
comptime ROLE_NAME_BYTES: Int = 32


@fieldwise_init
struct RoleName(TrivialRegisterPassable):
    var role: UInt64
    var text: StaticTuple[UInt8, ROLE_NAME_BYTES]
    var length: Int


struct RoleNames(Copyable, Movable):
    var names: Array[RoleName, ROLE_NAME_SLOTS]
    var count: Int

    def __init__(out self):
        self.names = Array[RoleName, ROLE_NAME_SLOTS](fill=RoleName(0, StaticTuple[UInt8, ROLE_NAME_BYTES](fill=0), 0))
        self.count = 0
        # What the project templates look for.
        _ = self.add(StaticString("move").as_bytes())
        _ = self.add(StaticString("spin").as_bytes())

    def find(self, role: UInt64) -> Int:
        for i in range(self.count):
            if self.names[i].role == role:
                return i
        return -1

    def add(mut self, name: Span[UInt8, _]) -> UInt64:
        """Returns the role with this name and remembers the name while there is room."""
        var known = RoleName(0, StaticTuple[UInt8, ROLE_NAME_BYTES](fill=0), min(len(name), ROLE_NAME_BYTES))
        for i in range(known.length):
            known.text[i] = name[i]
        known.role = ecs_role_hash_bytes(text_ptr(known.text), known.length)
        if self.count < ROLE_NAME_SLOTS and self.find(known.role) < 0:
            self.names[self.count] = known
            self.count += 1
        return known.role

    def text(self, i: Int) -> Span[UInt8, origin_of(self.names[i].text)]:
        return text_span(self.names[i].text, self.names[i].length)
