"""Cached-archetype typed entity `Spawner`."""

from std.sys import size_of
from ecs.archetype import INVALID_ENTITY
from ecs.handle import (
    ComponentId, Entity, _owns_cid, _spawner_all_planar_or_zst, _spawner_nonzero_count, _spawner_nth_nonzero,
    is_sparse_type,
)
from ecs.planar_meta import PlanarSchema
from ecs.planar_typed import ecs_set_typed
from ecs.registry import CompMask256
from ecs.world_mutate import ecs_insert_planar_fast
from ecs.world_spawn import (
    ecs_spawn_dynamic_archetype_256, ecs_spawn_planar_arch_0, ecs_spawn_planar_arch_1, ecs_spawn_planar_arch_2,
    ecs_spawn_planar_arch_3,
)
from ecs.api import World


struct Spawner[*Ts: Copyable & Deinitable](Copyable, Movable):
    """Cached-archetype O(1) entity spawner (`world.spawner[Pos, Vel]()`).

    The cache is checked on every spawn: after `load_snapshot`, or in another world, it is resolved again.
    """

    var _arch_idx: Int32
    var _mask: CompMask256
    var _cids: Array[Int16, max(len(Self.Ts), 1)]
    var _slots: Array[Int8, max(len(Self.Ts), 1)]

    @always_inline
    def __init__(out self, arch_idx: Int32, mask: CompMask256, var cids: Array[Int16, max(len(Self.Ts), 1)], var slots: Array[Int8, max(len(Self.Ts), 1)]):
        self._arch_idx = arch_idx; self._mask = mask; self._cids = cids^; self._slots = slots^

    @always_inline
    def is_valid(self) -> Bool: return self._arch_idx >= 0

    @always_inline
    def _in_world(self, mut world: World) -> Self:
        var hit = 0 <= self._arch_idx < Int32(world._raw.archetype_count)
        if hit:
            var ap = world._raw.archetypes().unsafe_offset(Int(self._arch_idx))
            hit = ap[].mask256().equals(self._mask) and ap[].prefab_pair == 0
        comptime for i in range(len(Self.Ts)):
            hit = hit and _owns_cid(world._raw, ComponentId[Self.Ts[i]](Int32(self._cids[i])))
        return self.copy() if hit else world.spawner[*Self.Ts]()

    @always_inline
    def spawn_empty(self, mut world: World) -> Entity:
        var cached = self._in_world(world)
        if cached._arch_idx < 0: return Entity.INVALID
        return Entity.from_raw(ecs_spawn_planar_arch_0(world._raw, world._alloc, world._free, Int(cached._arch_idx)))

    @always_inline
    def spawn(self, mut world: World, *comps: *Self.Ts) -> Entity:
        var cached = self._in_world(world)
        if cached._arch_idx < 0: return Entity.INVALID
        comptime all_p = _spawner_all_planar_or_zst[*Self.Ts]()
        comptime nd = _spawner_nonzero_count[*Self.Ts]()
        comptime if all_p and nd == 0:
            return Entity.from_raw(ecs_spawn_planar_arch_0(world._raw, world._alloc, world._free, Int(cached._arch_idx)))
        elif all_p and nd == 1:
            comptime i0 = _spawner_nth_nonzero[0, *Self.Ts]()
            return Entity.from_raw(ecs_spawn_planar_arch_1[Self.Ts[i0]](world._raw, world._alloc, world._free, Int(cached._arch_idx), Int(cached._slots[i0]), comps[i0]))
        elif all_p and nd == 2:
            comptime i0 = _spawner_nth_nonzero[0, *Self.Ts](); comptime i1 = _spawner_nth_nonzero[1, *Self.Ts]()
            return Entity.from_raw(ecs_spawn_planar_arch_2[Self.Ts[i0], Self.Ts[i1]](world._raw, world._alloc, world._free, Int(cached._arch_idx), Int(cached._slots[i0]), comps[i0], Int(cached._slots[i1]), comps[i1]))
        elif all_p and nd == 3:
            comptime i0 = _spawner_nth_nonzero[0, *Self.Ts](); comptime i1 = _spawner_nth_nonzero[1, *Self.Ts](); comptime i2 = _spawner_nth_nonzero[2, *Self.Ts]()
            return Entity.from_raw(ecs_spawn_planar_arch_3[Self.Ts[i0], Self.Ts[i1], Self.Ts[i2]](world._raw, world._alloc, world._free, Int(cached._arch_idx), Int(cached._slots[i0]), comps[i0], Int(cached._slots[i1]), comps[i1], Int(cached._slots[i2]), comps[i2]))
        else:
            var eid = ecs_spawn_dynamic_archetype_256(world._raw, world._alloc, world._free, cached._mask.w0, cached._mask.w1, cached._mask.w2, cached._mask.w3)
            if eid == INVALID_ENTITY: return Entity.INVALID
            comptime for i in range(len(Self.Ts)):
                comptime if size_of[Self.Ts[i]]() > 0:
                    comptime if PlanarSchema[Self.Ts[i]].IS_PLANAR_ELIGIBLE and not is_sparse_type[Self.Ts[i]]():
                        _ = ecs_insert_planar_fast[Self.Ts[i]](world._raw, world._alloc, world._free, eid, Int(cached._cids[i]), comps[i])
                    else:
                        _ = ecs_set_typed[Self.Ts[i]](world._raw, world._alloc, world._free, eid, Int(cached._cids[i]), comps[i])
            return Entity.from_raw(eid)
