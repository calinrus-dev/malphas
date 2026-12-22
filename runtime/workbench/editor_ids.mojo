"""Workbench-only non-recycled monotonic EditorId registry (PAL-backed, excluded from state_hash)."""

from std.memory import OpaquePointer
from std.sys import size_of
from abi.host import AllocPagesFn, FreePagesFn
from ecs.archetype import INVALID_ENTITY, entity_index, make_entity_id
from ecs.world import EcsWorld, ecs_is_alive

comptime EDITOR_ID_INVALID: UInt64 = 0
comptime EDITOR_ID_SLOTS: Int = 4096


@fieldwise_init
struct EditorIdSlot(Copyable, Movable, TrivialRegisterPassable):
    var entity_id: UInt64
    var editor_id: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(INVALID_ENTITY, EDITOR_ID_INVALID)


struct EditorIdTable(Copyable, Movable):
    """Maps live ECS entity handles to strictly monotonic, never-recycled editor IDs."""

    var ptr: UInt64
    var bytes: UInt64
    var cap: Int
    var next_id: UInt64
    var high_water: Int

    def __init__(out self):
        self.ptr = 0
        self.bytes = 0
        self.cap = 0
        self.next_id = 1
        self.high_water = 1

    def init(mut self, alloc_fn: AllocPagesFn, cap: Int = EDITOR_ID_SLOTS) -> Bool:
        guard cap > 1 else:
            return False
        var need = (UInt64(cap * size_of[EditorIdSlot]()) + 4095) & ~UInt64(4095)
        var mem = alloc_fn(need, 64)
        guard mem else:
            return False
        var slots = Pointer[EditorIdSlot, MutUntrackedOrigin](unsafe_from_address=Int(mem.value()))
        for i in range(cap):
            slots[unsafe_offset=i] = EditorIdSlot.empty()
        self.ptr = UInt64(Int(mem.value()))
        self.bytes = need
        self.cap = cap
        self.high_water = 1
        if self.next_id == EDITOR_ID_INVALID:
            self.next_id = 1
        return True

    def release(mut self, free_fn: FreePagesFn):
        if self.ptr != 0:
            free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(self.ptr)), self.bytes)
        self.ptr = 0
        self.bytes = 0
        self.cap = 0
        self.high_water = 1

    @always_inline
    def _slots(self) -> Pointer[EditorIdSlot, MutUntrackedOrigin]:
        return Pointer[EditorIdSlot, MutUntrackedOrigin](unsafe_from_address=Int(self.ptr))

    def ensure(mut self, world: EcsWorld, eid: UInt64) -> UInt64:
        guard self.ptr != 0 and self.cap > 0 and eid != INVALID_ENTITY and ecs_is_alive(world, eid) else:
            return EDITOR_ID_INVALID
        var idx = Int(entity_index(eid))
        guard idx > 0 and idx < self.cap else:
            return EDITOR_ID_INVALID
        var slots = self._slots()
        var cur = slots[unsafe_offset=idx]
        if cur.entity_id == eid and cur.editor_id != EDITOR_ID_INVALID:
            return cur.editor_id
        var assigned = self.next_id
        self.next_id += 1
        slots[unsafe_offset=idx] = EditorIdSlot(eid, assigned)
        if idx + 1 > self.high_water:
            self.high_water = idx + 1
        return assigned

    def get(self, world: EcsWorld, eid: UInt64) -> UInt64:
        guard self.ptr != 0 and self.cap > 0 and eid != INVALID_ENTITY and ecs_is_alive(world, eid) else:
            return EDITOR_ID_INVALID
        var idx = Int(entity_index(eid))
        guard idx > 0 and idx < self.cap else:
            return EDITOR_ID_INVALID
        var cur = self._slots()[unsafe_offset=idx]
        if cur.entity_id == eid:
            return cur.editor_id
        return EDITOR_ID_INVALID

    def release_slot(mut self, eid: UInt64):
        guard self.ptr != 0 and self.cap > 0 else:
            return
        var idx = Int(entity_index(eid))
        guard idx > 0 and idx < self.cap else:
            return
        var slots = self._slots()
        if slots[unsafe_offset=idx].entity_id == eid:
            slots[unsafe_offset=idx] = EditorIdSlot.empty()

    def resolve_entity(self, world: EcsWorld, editor_id: UInt64) -> UInt64:
        guard self.ptr != 0 and self.cap > 0 and editor_id != EDITOR_ID_INVALID and world.entities_ptr != 0 else:
            return INVALID_ENTITY
        var slots = self._slots()
        var lim = min(Int(world.next_entity_index), min(self.high_water, self.cap))
        for idx in range(1, lim):
            var cur = slots[unsafe_offset=idx]
            if cur.editor_id == editor_id:
                if ecs_is_alive(world, cur.entity_id):
                    return cur.entity_id
                return INVALID_ENTITY
        return INVALID_ENTITY

    def reconcile(mut self, world: EcsWorld):
        guard self.ptr != 0 and self.cap > 0 and world.entities_ptr != 0 else:
            return
        var slots = self._slots()
        var ents = world.entities()
        var lim = min(Int(world.next_entity_index), min(Int(world.max_entities), self.cap))
        for idx in range(1, lim):
            var rec = ents[unsafe_offset=idx]
            if not rec.is_alive():
                if slots[unsafe_offset=idx].editor_id != EDITOR_ID_INVALID:
                    slots[unsafe_offset=idx] = EditorIdSlot.empty()
            else:
                var eid = make_entity_id(UInt32(idx), world.generation_of(idx))
                var cur = slots[unsafe_offset=idx]
                if cur.entity_id != eid or cur.editor_id == EDITOR_ID_INVALID:
                    var assigned = self.next_id
                    self.next_id += 1
                    slots[unsafe_offset=idx] = EditorIdSlot(eid, assigned)
        var prev_hw = self.high_water
        if lim < prev_hw:
            for idx in range(lim, min(prev_hw, self.cap)):
                if slots[unsafe_offset=idx].editor_id != EDITOR_ID_INVALID:
                    slots[unsafe_offset=idx] = EditorIdSlot.empty()
        self.high_water = max(lim, 1)
