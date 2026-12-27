"""Generation-safe ordered Workbench selection, allocated only on multi-select."""
from abi.host import AllocPagesFn, FreePagesFn
from ecs import Entity, World
from ecs.archetype import INVALID_ENTITY
from ecs.world_memory import free_pages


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
        free_pages(free_fn, self.ptr, self.bytes)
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
        var dst = mem.value().unsafe_bitcast[UInt64]()
        if self.ptr != 0:
            var src = self.ids()
            for i in range(self.count):
                dst[unsafe_offset=i] = src[unsafe_offset=i]
            free_pages(free_fn, self.ptr, self.bytes)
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

    def sync(mut self, world: World, primary: UInt64):
        if self.count == 0:
            return
        if self.primary != primary or not world.is_alive(Entity.from_raw(primary)):
            self.clear()
            return
        var entries = self.ids()
        var n = 0
        for i in range(self.count):
            var eid = entries[unsafe_offset=i]
            if world.is_alive(Entity.from_raw(eid)):
                if eid == primary:
                    self.primary_slot = n
                entries[unsafe_offset=n] = eid
                n += 1
        self.count = n
        if not world.is_alive(Entity.from_raw(self.anchor)):
            self.anchor = primary


def selection_count(selection: TreeSelection, world: World, primary: UInt64) -> Int:
    if not world.is_alive(Entity.from_raw(primary)):
        return 0
    return selection.count if selection.primary == primary and selection.count > 0 else 1


def selection_at(selection: TreeSelection, world: World, primary: UInt64, index: Int) -> UInt64:
    """Primary first, then the remaining rows in their selection order."""
    if index < 0 or index >= selection_count(selection, world, primary):
        return INVALID_ENTITY
    if index == 0:
        return primary
    var slot = index - 1 if index <= selection.primary_slot else index
    var eid = selection.ids()[unsafe_offset=slot]
    return eid if world.is_alive(Entity.from_raw(eid)) else INVALID_ENTITY
