"""Generation-safe ordered Workbench selection, allocated only on multi-select."""
from std.memory import OpaquePointer

from abi.host import AllocPagesFn, FreePagesFn
from ecs.archetype import INVALID_ENTITY
from ecs.world import EcsWorld, ecs_is_alive


struct TreeSelection(Copyable, Movable):
    var ptr: UInt64
    var bytes: UInt64
    var count: Int
    var primary: UInt64
    var primary_slot: Int
    var anchor: UInt64

    def __init__(out self):
        self.ptr = 0
        self.bytes = 0
        self.count = 0
        self.primary = INVALID_ENTITY
        self.primary_slot = 0
        self.anchor = INVALID_ENTITY

    def clear(mut self):
        self.count = 0
        self.primary = INVALID_ENTITY
        self.anchor = INVALID_ENTITY
        self.primary_slot = 0

    def release(mut self, free_fn: FreePagesFn):
        if self.ptr != 0:
            free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(self.ptr)), self.bytes)
        self.ptr = 0
        self.bytes = 0
        self.clear()

    def ids(self) -> Pointer[UInt64, MutUntrackedOrigin]:
        return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(self.ptr))

    def reserve(mut self, count: Int, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
        var need = (UInt64(count * 8) + 4095) & ~UInt64(4095)
        if need <= self.bytes:
            return True
        var mem = alloc_fn(need, 64)
        if not mem:
            return False
        var dst = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(mem.value()))
        if self.ptr != 0:
            var src = self.ids()
            for i in range(self.count):
                dst[unsafe_offset=i] = src[unsafe_offset=i]
            free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(self.ptr)), self.bytes)
        self.ptr = UInt64(Int(mem.value()))
        self.bytes = need
        return True

    def find(self, eid: UInt64) -> Int:
        if self.count > 0:
            var entries = self.ids()
            for i in range(self.count):
                if entries[unsafe_offset=i] == eid:
                    return i
        return -1

    def sync(mut self, world: EcsWorld, primary: UInt64):
        if self.count == 0:
            return
        if self.primary != primary or not ecs_is_alive(world, primary):
            self.clear()
            return
        var entries = self.ids()
        var n = 0
        for i in range(self.count):
            var eid = entries[unsafe_offset=i]
            if ecs_is_alive(world, eid):
                if eid == primary:
                    self.primary_slot = n
                entries[unsafe_offset=n] = eid
                n += 1
        self.count = n
        if not ecs_is_alive(world, self.anchor):
            self.anchor = primary


def selection_count(selection: TreeSelection, world: EcsWorld, primary: UInt64) -> Int:
    if not ecs_is_alive(world, primary):
        return 0
    return selection.count if selection.primary == primary and selection.count > 0 else 1


def selection_at(selection: TreeSelection, world: EcsWorld, primary: UInt64, index: Int) -> UInt64:
    """Primary first, then the remaining rows in their selection order."""
    if index < 0 or index >= selection_count(selection, world, primary):
        return INVALID_ENTITY
    if index == 0:
        return primary
    var slot = index - 1 if index <= selection.primary_slot else index
    var eid = selection.ids()[unsafe_offset=slot]
    return eid if ecs_is_alive(world, eid) else INVALID_ENTITY
