"""Safe, owned Mojo 1.3.0 Public ECS API (`World`, `Query`, `EventReader`, `Schedule`).

Encapsulates PAL allocators, auto-registers user component/resource/event/relation
types by `PlanarSchema[T]`, proves access disjointness at comptime, and exposes
3 zero-unsafe consumption tiers (`iter`, `slabs`/`each_slab`, `tiles`/`each_tiles`).
"""

from std.benchmark import keep
from std.sys import align_of, size_of
from ecs.access import (
    ACCESS_CHANGED, ACCESS_MUT_RES, ACCESS_OPT_READ, ACCESS_READ_RES, ACCESS_WITHOUT,
    AccessMarker, assert_disjoint_access, ecs_schedule_add_typed,
)
from ecs.archetype import Archetype, DEFAULT_MAX_ENTITIES, INVALID_ENTITY, ObserverFn, QueryCache, archetype_matches
from ecs.handle import (
    Commands, ComponentId, EcsError, Entity, EventIter, EventWriter, OnDeletePolicy,
    Res, ResMut, SystemCtx, TriggerKind, WorldRef, _ensure_comp_id, _observer_trampoline, _owns_cid,
    _spawner_all_planar_or_zst, _spawner_nonzero_count, _spawner_nth_nonzero,
    _system_trampoline, _world_get_by_cid, is_sparse_type,
)
from ecs.planar_meta import PlanarSchema, schema_hash_of
from ecs.planar_typed import ecs_get_inherited, ecs_set_typed
from ecs.query import query_dispatch_arch_slabs
from ecs.query_cursor import (
    _Q_CACHE_ARCHS, _Q_MATCH_WORDS, _QueryCursor, _changed_tiles, _has_sparse_filter, _mark_mut_from_slots,
    _mark_mut_tile_from_slots, _prefetch_next_slab, _resolve_arch_slots, _resolve_slab_from_slots,
)
from ecs.registry import CompMask256, EcsSchedule, EventRecord, SystemRunFn, schedule_build
from ecs.slab import COMP_DISABLED, COMP_PREFAB, slab_header
from ecs.sparse_rel import WILDCARD_TARGET
from ecs.typed_views import StorageClass
from ecs.types import AllocPagesFn, DispatchJobsFn, FreePagesFn
from ecs.views import MutRow, MutSlab, MutTile, ReadRow, ReadSlab, ReadTile, _query_has_changed, _query_has_mut, _query_writes_cold
from ecs.world_core import EcsWorld, ecs_advance_epoch, ecs_is_alive, ecs_register_observer_comp_id, ecs_world_destroy, ecs_world_init
from ecs.world_hierarchy import ecs_propagate_planar_3f, ecs_reparent
from ecs.world_despawn import ecs_despawn, ecs_despawn_recursive
from ecs.world_mutate import ecs_insert_planar_fast, ecs_transition_comp_id
from ecs.world_prefab import ecs_instantiate_prefab
from ecs.world_runtime import ecs_cmd_flush, ecs_ensure_cmd_buffers, ecs_schedule_run
from ecs.world_snapshot import ecs_world_snapshot_load, ecs_world_snapshot_save
from ecs.world_spawn import (
    ecs_resolve_archetype_256, ecs_spawn_batch_dynamic_256, ecs_spawn_batch_planar_1,
    ecs_spawn_batch_planar_2, ecs_spawn_batch_planar_3, ecs_spawn_dynamic_archetype_256,
    ecs_spawn_planar_1, ecs_spawn_planar_2, ecs_spawn_planar_3, ecs_spawn_planar_arch_0,
    ecs_spawn_planar_arch_1, ecs_spawn_planar_arch_2, ecs_spawn_planar_arch_3,
)
from ecs.world_storage import (
    ecs_add_relation, ecs_events_swap_frame, ecs_find_component_by_hash,
    ecs_find_event_channel_by_hash, ecs_find_relation_by_hash, ecs_find_resource_by_hash,
    ecs_get_resource, ecs_get_sparse_component, ecs_has_relation, ecs_query_relation_sources,
    ecs_query_relation_targets, ecs_register_event_channel, ecs_register_relation,
    ecs_register_resource, ecs_remove_relation, ecs_remove_sparse_component, ecs_set_resource,
)


# =========================================================================
# EventReader & Typed DAG Schedule
# =========================================================================
struct EventReader[Ev: TrivialRegisterPassable](TrivialRegisterPassable):
    """Persistent non-destructive event reader cursor for typed event `Ev`."""

    var _channel_id: Int32
    var _next_seq: UInt64

    @always_inline
    def __init__(out self, channel_id: Int32):
        self._channel_id = channel_id; self._next_seq = 0

    def read[o: ImmOrigin, //](mut self, ref [o] world: World) -> EventIter[Self.Ev, o]:
        var cid = Int(self._channel_id)
        if cid < 0 or cid >= Int(world._raw.event_channel_count) or world._raw.events_ptr == 0:
            return EventIter[Self.Ev, o](Pointer[EventRecord, o](unsafe_from_address=64), 0, 0, 0, 0, 0, 0, 0)
        var ch = world._raw.event_channels()[unsafe_offset=cid]
        var start_seq = max(self._next_seq, ch.base_seq)
        var end_seq = ch.base_seq + UInt64(ch.prev_count) + UInt64(ch.cur_count)
        self._next_seq = end_seq
        return EventIter[Self.Ev, o](
            Pointer[EventRecord, o](unsafe_from_address=Int(world._raw.events_ptr)),
            cid, 1 - Int(ch.cur_bank), Int(ch.cur_bank),
            ch.base_seq, ch.base_seq + UInt64(ch.prev_count), start_seq, end_seq,
        )


struct Schedule(Movable):
    """Typed automatic DAG parallel system schedule (zero raw `fn_addr`/`ctx_addr`)."""

    var _raw: EcsSchedule

    @always_inline
    def __init__(out self):
        self._raw = EcsSchedule()

    def add_system[func: def(mut SystemCtx) thin -> None, *Ts: AccessMarker](
        mut self, mut world: World, exclusive: Bool = False, flush_after: Bool = False
    ) -> Int:
        world._register_components[*Ts]()
        var fp: SystemRunFn = _system_trampoline[func]
        return ecs_schedule_add_typed[*Ts](
            world._raw, self._raw, Pointer(to=fp).unsafe_bitcast[UInt64]()[], 0, 0, 0,
            UInt8(1) if exclusive else UInt8(0), UInt8(1) if flush_after else UInt8(0),
        )

    @always_inline
    def build(mut self) -> UInt32:
        return schedule_build(self._raw)

    @always_inline
    def run(mut self, mut world: World) -> UInt32:
        _ = ecs_ensure_cmd_buffers(world._raw, world._alloc)
        return ecs_schedule_run(world._raw, self._raw, world._alloc, world._free, world._dispatch, Bool(world._dispatch))


# =========================================================================
# 3-Tier Iterators, `Query[*Ts]` & Cached `Spawner[*Ts]`
# =========================================================================
struct ReadSlabIter[origin: ImmOrigin, *Ts: AccessMarker](Iterator, Movable):
    comptime Element = ReadSlab[Self.origin, *Self.Ts]
    var _cur: _QueryCursor[*Self.Ts]
    @always_inline
    def __init__(out self, var cur: _QueryCursor[*Self.Ts]): self._cur = cur^
    @always_inline
    def __iter__(var self) -> Self: return self^
    @always_inline
    def __next__(mut self) raises StopIteration -> Self.Element:
        if not self._cur.next_slab(): raise StopIteration()
        var bases = Array[UInt64, len(Self.Ts)](fill=0)
        self._cur.resolve(False, bases)
        return ReadSlab[Self.origin, *Self.Ts](self._cur.cur_slab, bases^, UInt32(self._cur.cur_count), UInt32(self._cur.cur_cap))


struct MutSlabIter[origin: MutOrigin, *Ts: AccessMarker](Iterator, Movable):
    comptime Element = MutSlab[Self.origin, *Self.Ts]
    var _cur: _QueryCursor[*Self.Ts]
    @always_inline
    def __init__(out self, var cur: _QueryCursor[*Self.Ts]): self._cur = cur^
    @always_inline
    def __iter__(var self) -> Self: return self^
    @always_inline
    def __next__(mut self) raises StopIteration -> Self.Element:
        if not self._cur.next_slab(): raise StopIteration()
        var bases = Array[UInt64, len(Self.Ts)](fill=0)
        self._cur.resolve(True, bases)
        _mark_mut_from_slots[*Self.Ts](self._cur.cur_slab, self._cur.cur_slots, self._cur.cur_count, self._cur.cur_epoch)
        return MutSlab[Self.origin, *Self.Ts](self._cur.cur_slab, bases^, UInt32(self._cur.cur_count), UInt32(self._cur.cur_cap))


struct MutTileIter[origin: MutOrigin, *Ts: AccessMarker](Iterator, Movable):
    comptime Element = MutTile[Self.origin, *Self.Ts]
    var _cur: _QueryCursor[*Self.Ts]; var _slab: MutSlab[Self.origin, *Self.Ts]; var _last_slab: UInt64
    @always_inline
    def __init__(out self, var cur: _QueryCursor[*Self.Ts]):
        self._cur = cur^; self._slab = MutSlab[Self.origin, *Self.Ts](0, Array[UInt64, len(Self.Ts)](fill=0), 0, 0); self._last_slab = 0
    @always_inline
    def __iter__(var self) -> Self: return self^
    @always_inline
    def __next__(mut self) raises StopIteration -> Self.Element:
        if not self._cur.next_tile(): raise StopIteration()
        if self._cur.cur_slab != self._last_slab:
            var bases = Array[UInt64, len(Self.Ts)](fill=0); self._cur.resolve(True, bases)
            self._slab = MutSlab[Self.origin, *Self.Ts](self._cur.cur_slab, bases^, UInt32(self._cur.cur_count), UInt32(self._cur.cur_cap))
            self._last_slab = self._cur.cur_slab
        var t = self._cur.tile_idx
        _mark_mut_tile_from_slots[*Self.Ts](self._cur.cur_slab, self._cur.cur_slots, t, self._cur.cur_epoch)
        return MutTile[Self.origin, *Self.Ts](self._slab, t, self._cur.row_end - self._cur.row_idx)


struct ReadTileIter[origin: ImmOrigin, *Ts: AccessMarker](Iterator, Movable):
    comptime Element = ReadTile[Self.origin, *Self.Ts]
    var _cur: _QueryCursor[*Self.Ts]; var _slab: ReadSlab[Self.origin, *Self.Ts]; var _last_slab: UInt64
    @always_inline
    def __init__(out self, var cur: _QueryCursor[*Self.Ts]):
        self._cur = cur^; self._slab = ReadSlab[Self.origin, *Self.Ts](0, Array[UInt64, len(Self.Ts)](fill=0), 0, 0); self._last_slab = 0
    @always_inline
    def __iter__(var self) -> Self: return self^
    @always_inline
    def __next__(mut self) raises StopIteration -> Self.Element:
        if not self._cur.next_tile(): raise StopIteration()
        if self._cur.cur_slab != self._last_slab:
            var bases = Array[UInt64, len(Self.Ts)](fill=0); self._cur.resolve(False, bases)
            self._slab = ReadSlab[Self.origin, *Self.Ts](self._cur.cur_slab, bases^, UInt32(self._cur.cur_count), UInt32(self._cur.cur_cap))
            self._last_slab = self._cur.cur_slab
        return ReadTile[Self.origin, *Self.Ts](self._slab, self._cur.tile_idx, self._cur.row_end - self._cur.row_idx)


struct MutRowIter[origin: MutOrigin, *Ts: AccessMarker](Iterator, Movable):
    comptime Element = MutRow[Self.origin, *Self.Ts]
    var _cur: _QueryCursor[*Self.Ts]; var _slab: MutSlab[Self.origin, *Self.Ts]; var _last_slab: UInt64
    @always_inline
    def __init__(out self, var cur: _QueryCursor[*Self.Ts]):
        self._cur = cur^; self._slab = MutSlab[Self.origin, *Self.Ts](0, Array[UInt64, len(Self.Ts)](fill=0), 0, 0); self._last_slab = 0
    @always_inline
    def __iter__(var self) -> Self: return self^
    @always_inline
    def __next__(mut self) raises StopIteration -> Self.Element:
        while True:
            while self._cur.row_idx >= self._cur.row_end:
                if not self._cur.next_tile(): raise StopIteration()
                if self._cur.cur_slab != self._last_slab:
                    var bases = Array[UInt64, len(Self.Ts)](fill=0); self._cur.resolve(True, bases)
                    self._slab = MutSlab[Self.origin, *Self.Ts](self._cur.cur_slab, bases^, UInt32(self._cur.cur_count), UInt32(self._cur.cur_cap))
                    self._last_slab = self._cur.cur_slab
            self._cur.row_idx += 1
            if self._cur.row_in_pools(self._cur.row_idx - 1): break
        var r = self._cur.row_idx - 1
        return MutRow[Self.origin, *Self.Ts](self._slab, r, self._cur.world_addr, self._cur.comp_ids, self._cur.cur_slots, self._cur.cur_epoch)


struct ReadRowIter[origin: ImmOrigin, *Ts: AccessMarker](Iterator, Movable):
    comptime Element = ReadRow[Self.origin, *Self.Ts]
    var _cur: _QueryCursor[*Self.Ts]; var _slab: ReadSlab[Self.origin, *Self.Ts]; var _last_slab: UInt64
    @always_inline
    def __init__(out self, var cur: _QueryCursor[*Self.Ts]):
        self._cur = cur^; self._slab = ReadSlab[Self.origin, *Self.Ts](0, Array[UInt64, len(Self.Ts)](fill=0), 0, 0); self._last_slab = 0
    @always_inline
    def __iter__(var self) -> Self: return self^
    @always_inline
    def __next__(mut self) raises StopIteration -> Self.Element:
        while True:
            while self._cur.row_idx >= self._cur.row_end:
                if not self._cur.next_tile(): raise StopIteration()
                if self._cur.cur_slab != self._last_slab:
                    var bases = Array[UInt64, len(Self.Ts)](fill=0); self._cur.resolve(False, bases)
                    self._slab = ReadSlab[Self.origin, *Self.Ts](self._cur.cur_slab, bases^, UInt32(self._cur.cur_count), UInt32(self._cur.cur_cap))
                    self._last_slab = self._cur.cur_slab
            self._cur.row_idx += 1
            if self._cur.row_in_pools(self._cur.row_idx - 1): break
        var r = self._cur.row_idx - 1
        return ReadRow[Self.origin, *Self.Ts](self._slab, r, self._cur.world_addr, self._cur.comp_ids)


struct Query[*Ts: AccessMarker](Copyable, Movable):
    """Cached 256-bit ECS query with comptime aliasing proof, auto-dirty epochs, and 3 safe tiers.

    `Sparse[T]` components live outside the archetype, so their markers need the row tier (`iter`/`read_iter`).
    """

    var _comp_ids: Array[Int16, len(Self.Ts)]
    var _matches: SIMD[DType.uint64, _Q_MATCH_WORDS]
    var _match_count: Int
    var _arch_slots: Array[SIMD[DType.int8, _Q_CACHE_ARCHS], max(len(Self.Ts), 1)]
    var _last_epoch: UInt32
    var _synced_gen: UInt32
    var _synced_world: UInt64

    @always_inline
    def __init__(out self):
        assert_disjoint_access[*Self.Ts]()
        self._comp_ids = Array[Int16, len(Self.Ts)](fill=-1)
        self._matches = 0; self._match_count = 0
        self._arch_slots = Array[SIMD[DType.int8, _Q_CACHE_ARCHS], max(len(Self.Ts), 1)](fill=-1)
        self._last_epoch = 0; self._synced_gen = 0; self._synced_world = 0

    def _sync(mut self, world: World):
        """Resolves component ids, matching archetypes and their slots for this world."""
        comptime N = len(Self.Ts)
        self._synced_gen = world._raw.archetype_generation; self._synced_world = world._raw.archetypes_ptr
        self._matches = 0
        var inc = CompMask256.zero(); var exc = CompMask256.from_lo(COMP_DISABLED | COMP_PREFAB)
        var no_match = False
        comptime for i in range(N):
            comptime k = Self.Ts[i].ACCESS_KIND
            var cid = Self.Ts[i].BUILTIN_CID if Self.Ts[i].BUILTIN_CID >= 0 else ecs_find_component_by_hash(world._raw, Self.Ts[i].TARGET_HASH)
            self._comp_ids[i] = Int16(cid)
            if cid < 0:
                self._synced_world = 0      # another world: look again, it may register the type later
                comptime if k != ACCESS_WITHOUT and k != ACCESS_OPT_READ:
                    no_match = True
            comptime if not is_sparse_type[Self.Ts[i].Target]():
                if cid >= 0:
                    comptime if k == ACCESS_WITHOUT:
                        exc = exc.with_bit(cid)
                    elif k != ACCESS_OPT_READ:
                        inc = inc.with_bit(cid)
                        if cid == 5 or cid == 6:
                            exc = exc.without_bit(cid)
        self._match_count = 0
        if no_match:
            return
        var masks = QueryCache.create_256(inc, exc, CompMask256.zero(), 0)
        var archs = world._raw.archetypes(); var m = 0
        for a in range(Int(world._raw.archetype_count)):
            if not archetype_matches(archs[unsafe_offset=a], masks):
                continue
            self._matches[a >> 6] |= UInt64(1) << UInt64(a & 63)
            if m < _Q_CACHE_ARCHS:
                var ap = Pointer[Archetype, ImmAnyOrigin](unsafe_from_address=Int(archs.unsafe_offset(a)))
                var sl = _resolve_arch_slots[*Self.Ts](ap, self._comp_ids)
                comptime for i in range(N):
                    self._arch_slots[i][m] = sl[i]
            m += 1
        self._match_count = m

    @always_inline
    def _begin(mut self, world: World) -> _QueryCursor[*Self.Ts]:
        if self._synced_gen != world._raw.archetype_generation or self._synced_world != world._raw.archetypes_ptr:
            self._sync(world)
        var since = self._last_epoch; var cur = world._raw.change_epoch; self._last_epoch = cur
        return _QueryCursor[*Self.Ts](
            UInt64(Int(Pointer(to=world._raw))), self._matches, self._match_count, self._arch_slots, self._comp_ids, world._alloc, since, cur,
        )

    @always_inline
    def _begin_slabs(mut self, world: World) -> _QueryCursor[*Self.Ts]:
        comptime assert not _has_sparse_filter[*Self.Ts](), "Sparse[T] markers filter rows; use iter or read_iter"
        return self._begin(world)

    @always_inline
    def iter[o: MutOrigin, //](mut self, ref [o] world: World) -> MutRowIter[o, *Self.Ts]:
        return MutRowIter[o, *Self.Ts](self._begin(world))

    @always_inline
    def read_iter[o: ImmOrigin, //](mut self, ref [o] world: World) -> ReadRowIter[o, *Self.Ts]:
        comptime assert not _query_has_mut[*Self.Ts](), "Query has Mut[T]; use iter(mut world)"
        return ReadRowIter[o, *Self.Ts](self._begin(world))

    @always_inline
    def slabs[o: MutOrigin, //](mut self, ref [o] world: World) -> MutSlabIter[o, *Self.Ts]:
        return MutSlabIter[o, *Self.Ts](self._begin_slabs(world))

    @always_inline
    def read_slabs[o: ImmOrigin, //](mut self, ref [o] world: World) -> ReadSlabIter[o, *Self.Ts]:
        comptime assert not _query_has_mut[*Self.Ts](), "Query has Mut[T]; use slabs(mut world)"
        return ReadSlabIter[o, *Self.Ts](self._begin_slabs(world))

    @always_inline
    def tiles[o: MutOrigin, //](mut self, ref [o] world: World) -> MutTileIter[o, *Self.Ts]:
        return MutTileIter[o, *Self.Ts](self._begin_slabs(world))

    @always_inline
    def read_tiles[o: ImmOrigin, //](mut self, ref [o] world: World) -> ReadTileIter[o, *Self.Ts]:
        comptime assert not _query_has_mut[*Self.Ts](), "Query has Mut[T]; use tiles(mut world)"
        return ReadTileIter[o, *Self.Ts](self._begin_slabs(world))

    def each_slab[func: def[o: MutOrigin](MutSlab[o, *Self.Ts]) thin -> None](mut self, mut world: World):
        var cur = self._begin_slabs(world)
        while cur.next_slab():
            var bases = Array[UInt64, len(Self.Ts)](fill=0)
            cur.resolve(True, bases)
            _mark_mut_from_slots[*Self.Ts](cur.cur_slab, cur.cur_slots, cur.cur_count, cur.cur_epoch)
            func(MutSlab[MutAnyOrigin, *Self.Ts](cur.cur_slab, bases^, UInt32(cur.cur_count), UInt32(cur.cur_cap)))

    def each_slab_ctx[Ctx: AnyType, func: def[o: MutOrigin](MutSlab[o, *Self.Ts], mut Ctx) thin -> None](mut self, mut world: World, mut ctx: Ctx):
        var cur = self._begin_slabs(world)
        while cur.next_slab():
            var bases = Array[UInt64, len(Self.Ts)](fill=0)
            cur.resolve(True, bases)
            _mark_mut_from_slots[*Self.Ts](cur.cur_slab, cur.cur_slots, cur.cur_count, cur.cur_epoch)
            func(MutSlab[MutAnyOrigin, *Self.Ts](cur.cur_slab, bases^, UInt32(cur.cur_count), UInt32(cur.cur_cap)), ctx)

    def each_tiles[func: def[o: MutOrigin](MutTile[o, *Self.Ts]) thin -> None](mut self, mut world: World):
        for tile in self.tiles(world):
            func(tile)

    def each_tiles_ctx[Ctx: AnyType, func: def[o: MutOrigin](MutTile[o, *Self.Ts], mut Ctx) thin -> None](mut self, mut world: World, mut ctx: Ctx):
        for tile in self.tiles(world):
            func(tile, ctx)

    def par_each_slab[Ctx: AnyType, func: def[o: MutOrigin](MutSlab[o, *Self.Ts], Ctx) thin -> None](mut self, mut world: World, ctx: Ctx) -> UInt32:
        var cur = self._begin_slabs(world); var comp_ids = self._comp_ids.copy()
        # Workers must not allocate: commit the cold chunks they will write first.
        comptime if _query_writes_cold[*Self.Ts]():
            var warm = cur.copy(); var bases = Array[UInt64, len(Self.Ts)](fill=0)
            while warm.next_slab(): warm.resolve(True, bases)

        def _run_one(arch_addr: UInt64, s_addr: UInt64, nxt_addr: UInt64, payload_addr: UInt64) abi("C"):
            var pp = Pointer[Tuple[UInt64, UInt64, UInt64, UInt32, UInt32], ImmAnyOrigin](unsafe_from_address=Int(payload_addr))
            var wp = Pointer[EcsWorld, MutAnyOrigin](unsafe_from_address=Int(pp[][0]))
            var cp = Pointer[Array[Int16, len(Self.Ts)], ImmAnyOrigin](unsafe_from_address=Int(pp[][1]))
            var up = Pointer[Ctx, ImmAnyOrigin](unsafe_from_address=Int(pp[][2]))
            var ap = Pointer[Archetype, ImmAnyOrigin](unsafe_from_address=Int(arch_addr))
            var hp = slab_header(s_addr); var cnt = Int(hp[].entity_count)
            if cnt == 0:
                return
            var slots = _resolve_arch_slots[*Self.Ts](ap, cp[])
            comptime if _query_has_changed[*Self.Ts]():
                if _changed_tiles[*Self.Ts](s_addr, slots, pp[][4]) == 0:
                    return
            var bases = Array[UInt64, len(Self.Ts)](fill=0)
            var af = Pointer(to=wp[].alloc_fn_addr).unsafe_bitcast[AllocPagesFn]()[]
            _resolve_slab_from_slots[*Self.Ts](wp[], af, ap, s_addr, slots, False, bases)
            _prefetch_next_slab[*Self.Ts](s_addr, nxt_addr, bases)
            func(MutSlab[MutAnyOrigin, *Self.Ts](s_addr, bases^, UInt32(cnt), UInt32(hp[].entity_capacity)), up[])
            _mark_mut_from_slots[*Self.Ts](s_addr, slots, cnt, pp[][3])

        var pack = Tuple[UInt64, UInt64, UInt64, UInt32, UInt32](
            cur.world_addr, UInt64(Int(Pointer(to=comp_ids))), UInt64(Int(Pointer(to=ctx))), cur.cur_epoch, cur.since_epoch
        )
        var visited: UInt32 = 0
        while cur.next_arch():
            visited += query_dispatch_arch_slabs(cur.arch_ptr(), _run_one, UInt64(Int(Pointer(to=pack))), world._dispatch)
        keep(pack); keep(comp_ids)
        return visited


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


# =========================================================================
# Owned Non-Copyable `World`
# =========================================================================
struct World(Movable):
    """Non-copyable owned Mojo 1.3 ECS World storing PAL allocator & job callbacks."""

    var _raw: EcsWorld; var _alloc: AllocPagesFn; var _free: FreePagesFn
    var _dispatch: Optional[DispatchJobsFn]; var _alive: Bool

    def __init__(out self, var raw: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, dispatch_jobs: Optional[DispatchJobsFn] = None):
        self._raw = raw^; self._alloc = alloc_fn; self._free = free_fn
        self._dispatch = dispatch_jobs; self._alive = True

    @staticmethod
    def create(alloc_fn: AllocPagesFn, free_fn: FreePagesFn, max_entities: Int = DEFAULT_MAX_ENTITIES, dispatch_jobs: Optional[DispatchJobsFn] = None) raises EcsError -> Self:
        var raw = EcsWorld.empty()
        if ecs_world_init(raw, alloc_fn, max_entities=max_entities, free_fn=free_fn) != 0:
            raise EcsError.out_of_memory
        return Self(raw^, alloc_fn, free_fn, dispatch_jobs)

    def __deinit__(deinit self):
        if self._alive:
            ecs_world_destroy(self._raw, self._free)

    def destroy(deinit self):
        if self._alive:
            ecs_world_destroy(self._raw, self._free)

    @always_inline
    def raw(self) -> ref [origin_of(self._raw)] EcsWorld: return self._raw
    @always_inline
    def raw_mut(mut self) -> ref [origin_of(self._raw)] EcsWorld: return self._raw
    @always_inline
    def epoch(self) -> UInt32: return self._raw.change_epoch
    @always_inline
    def advance_epoch(mut self) -> UInt32: return ecs_advance_epoch(self._raw)
    @always_inline
    def entity_count(self) -> Int: return Int(self._raw.alive_entity_count)
    @always_inline
    def archetype_count(self) -> Int: return Int(self._raw.archetype_count)
    @always_inline
    def is_alive(self, e: Entity) -> Bool: return ecs_is_alive(self._raw, e.raw())
    def register[T: AnyType](mut self, storage: StorageClass = StorageClass.auto) -> ComponentId[T]:
        return ComponentId[T](Int32(_ensure_comp_id[T](self._raw, self._alloc, self._free, storage)))
    @always_inline
    def component_id[T: AnyType](self) -> ComponentId[T]:
        return ComponentId[T](Int32(ecs_find_component_by_hash(self._raw, PlanarSchema[T].SCHEMA_HASH)))

    def spawner[*Ts: Copyable & Deinitable](mut self) -> Spawner[*Ts]:
        var mask = CompMask256.zero()
        var cids = Array[Int16, max(len(Ts), 1)](fill=-1)
        var slots = Array[Int8, max(len(Ts), 1)](fill=-1)
        comptime for i in range(len(Ts)):
            var cid = _ensure_comp_id[Ts[i]](self._raw, self._alloc, self._free)
            if cid < 0: return Spawner[*Ts](-1, mask, cids^, slots^)
            cids[i] = Int16(cid)
            comptime if not is_sparse_type[Ts[i]]():
                mask = mask.with_bit(cid)
        var arch_idx = ecs_resolve_archetype_256(self._raw, mask)
        if arch_idx >= 0:
            var ap = self._raw.archetypes().unsafe_offset(arch_idx)
            comptime for i in range(len(Ts)):
                comptime if size_of[Ts[i]]() > 0 and not is_sparse_type[Ts[i]]():
                    slots[i] = Int8(ap[].find_blob_slot(UInt8(cids[i])))
        return Spawner[*Ts](Int32(arch_idx), mask, cids^, slots^)

    def spawn[T1: TrivialRegisterPassable](mut self, v1: T1) -> Entity:
        comptime if PlanarSchema[T1].IS_PLANAR_ELIGIBLE and not is_sparse_type[T1]():
            var c1 = _ensure_comp_id[T1](self._raw, self._alloc, self._free)
            return Entity.INVALID if c1 < 0 else Entity.from_raw(ecs_spawn_planar_1[T1](self._raw, self._alloc, self._free, c1, v1))
        return self._spawn_variadic(v1)

    def spawn[T1: TrivialRegisterPassable, T2: TrivialRegisterPassable](mut self, v1: T1, v2: T2) -> Entity:
        comptime if PlanarSchema[T1].IS_PLANAR_ELIGIBLE and not is_sparse_type[T1]() and PlanarSchema[T2].IS_PLANAR_ELIGIBLE and not is_sparse_type[T2]():
            var c1 = _ensure_comp_id[T1](self._raw, self._alloc, self._free); var c2 = _ensure_comp_id[T2](self._raw, self._alloc, self._free)
            return Entity.INVALID if (c1 < 0 or c2 < 0) else Entity.from_raw(ecs_spawn_planar_2[T1, T2](self._raw, self._alloc, self._free, c1, v1, c2, v2))
        return self._spawn_variadic(v1, v2)

    def spawn[T1: TrivialRegisterPassable, T2: TrivialRegisterPassable, T3: TrivialRegisterPassable](mut self, v1: T1, v2: T2, v3: T3) -> Entity:
        comptime if PlanarSchema[T1].IS_PLANAR_ELIGIBLE and not is_sparse_type[T1]() and PlanarSchema[T2].IS_PLANAR_ELIGIBLE and not is_sparse_type[T2]() and PlanarSchema[T3].IS_PLANAR_ELIGIBLE and not is_sparse_type[T3]():
            var c1 = _ensure_comp_id[T1](self._raw, self._alloc, self._free); var c2 = _ensure_comp_id[T2](self._raw, self._alloc, self._free); var c3 = _ensure_comp_id[T3](self._raw, self._alloc, self._free)
            return Entity.INVALID if (c1 < 0 or c2 < 0 or c3 < 0) else Entity.from_raw(ecs_spawn_planar_3[T1, T2, T3](self._raw, self._alloc, self._free, c1, v1, c2, v2, c3, v3))
        return self._spawn_variadic(v1, v2, v3)

    def spawn[*Ts: Copyable & Deinitable](mut self, *comps: *Ts) -> Entity:
        return self._spawn_variadic(*comps)

    def _spawn_variadic[*Ts: Copyable & Deinitable](mut self, *comps: *Ts) -> Entity:
        comptime n = len(Ts)
        comptime if n == 0:
            return Entity.from_raw(ecs_spawn_dynamic_archetype_256(self._raw, self._alloc, self._free, 0, 0))
        var mask = CompMask256.zero(); var cids = Array[Int, n](fill=-1)
        comptime for i in range(n):
            var cid = _ensure_comp_id[Ts[i]](self._raw, self._alloc, self._free)
            if cid < 0:
                return Entity.INVALID
            cids[i] = cid
            comptime if not is_sparse_type[Ts[i]]():
                mask = mask.with_bit(cid)
        var eid = ecs_spawn_dynamic_archetype_256(self._raw, self._alloc, self._free, mask.w0, mask.w1, mask.w2, mask.w3)
        if eid == INVALID_ENTITY:
            return Entity.INVALID
        comptime for i in range(n):
            comptime if size_of[Ts[i]]() > 0:
                comptime if PlanarSchema[Ts[i]].IS_PLANAR_ELIGIBLE and not is_sparse_type[Ts[i]]():
                    _ = ecs_insert_planar_fast[Ts[i]](self._raw, self._alloc, self._free, eid, cids[i], comps[i])
                else:
                    _ = ecs_set_typed[Ts[i]](self._raw, self._alloc, self._free, eid, cids[i], comps[i])
        return Entity.from_raw(eid)

    def spawn_empty_batch[*Ts: Copyable & Deinitable](mut self, count: Int, out_ents: Span[Entity, _]) -> Int:
        var mask = CompMask256.zero()
        comptime for i in range(len(Ts)):
            var cid = _ensure_comp_id[Ts[i]](self._raw, self._alloc, self._free)
            if cid < 0:
                return 0
            comptime if not is_sparse_type[Ts[i]]():
                mask = mask.with_bit(cid)
        var n = min(count, len(out_ents)) if len(out_ents) > 0 else count
        return ecs_spawn_batch_dynamic_256(self._raw, self._alloc, self._free, n, mask, UInt64(Int(out_ents.unsafe_ptr())) if len(out_ents) > 0 else UInt64(0))

    def spawn_batch_into[T1: TrivialRegisterPassable](mut self, s1: ImmSpan[T1, _], out_ents: Span[Entity, _]) -> Int:
        var c1 = _ensure_comp_id[T1](self._raw, self._alloc, self._free)
        if c1 < 0:
            return 0
        var n = min(len(s1), len(out_ents)) if len(out_ents) > 0 else len(s1)
        return ecs_spawn_batch_planar_1[T1](self._raw, self._alloc, self._free, c1, UInt64(Int(s1.unsafe_ptr())), n, UInt64(Int(out_ents.unsafe_ptr())) if len(out_ents) > 0 else UInt64(0))

    def spawn_batch_into[T1: TrivialRegisterPassable, T2: TrivialRegisterPassable](mut self, s1: ImmSpan[T1, _], s2: ImmSpan[T2, _], out_ents: Span[Entity, _]) -> Int:
        var c1 = _ensure_comp_id[T1](self._raw, self._alloc, self._free); var c2 = _ensure_comp_id[T2](self._raw, self._alloc, self._free)
        if c1 < 0 or c2 < 0:
            return 0
        var n = min(min(len(s1), len(s2)), len(out_ents)) if len(out_ents) > 0 else min(len(s1), len(s2))
        return ecs_spawn_batch_planar_2[T1, T2](self._raw, self._alloc, self._free, c1, UInt64(Int(s1.unsafe_ptr())), c2, UInt64(Int(s2.unsafe_ptr())), n, UInt64(Int(out_ents.unsafe_ptr())) if len(out_ents) > 0 else UInt64(0))

    def spawn_batch_into[T1: TrivialRegisterPassable, T2: TrivialRegisterPassable, T3: TrivialRegisterPassable](mut self, s1: ImmSpan[T1, _], s2: ImmSpan[T2, _], s3: ImmSpan[T3, _], out_ents: Span[Entity, _]) -> Int:
        var c1 = _ensure_comp_id[T1](self._raw, self._alloc, self._free); var c2 = _ensure_comp_id[T2](self._raw, self._alloc, self._free); var c3 = _ensure_comp_id[T3](self._raw, self._alloc, self._free)
        if c1 < 0 or c2 < 0 or c3 < 0:
            return 0
        var m = min(min(len(s1), len(s2)), len(s3))
        var n = min(m, len(out_ents)) if len(out_ents) > 0 else m
        return ecs_spawn_batch_planar_3[T1, T2, T3](self._raw, self._alloc, self._free, c1, UInt64(Int(s1.unsafe_ptr())), c2, UInt64(Int(s2.unsafe_ptr())), c3, UInt64(Int(s3.unsafe_ptr())), n, UInt64(Int(out_ents.unsafe_ptr())) if len(out_ents) > 0 else UInt64(0))

    @always_inline
    def despawn(mut self, e: Entity) -> Bool: return ecs_despawn(self._raw, e.raw())
    @always_inline
    def despawn_recursive(mut self, e: Entity) -> Int: return Int(ecs_despawn_recursive(self._raw, e.raw()))
    @always_inline
    def get[T: Copyable & Deinitable](self, e: Entity) -> Optional[T]:
        var cid = ecs_find_component_by_hash(self._raw, PlanarSchema[T].SCHEMA_HASH)
        return None if cid < 0 else _world_get_by_cid[T](self._raw, e, cid)
    @always_inline
    def get[T: Copyable & Deinitable](self, e: Entity, cid: ComponentId[T]) -> Optional[T]:
        return None if not _owns_cid(self._raw, cid) else _world_get_by_cid[T](self._raw, e, cid.raw())
    @always_inline
    def has[T: AnyType](self, e: Entity, cid: ComponentId[T]) -> Bool:
        if not _owns_cid(self._raw, cid) or not ecs_is_alive(self._raw, e.raw()):
            return False
        comptime if is_sparse_type[T]():
            return ecs_get_sparse_component(self._raw, e.raw(), cid.raw()) != 0
        var rec = self._raw.entities()[unsafe_offset=Int(e.index())]
        return self._raw.archetypes()[unsafe_offset=Int(rec.archetype_idx)].mask256().has(cid.raw())
    @always_inline
    def has[T: AnyType](self, e: Entity) -> Bool:
        var cid = ecs_find_component_by_hash(self._raw, PlanarSchema[T].SCHEMA_HASH)
        return False if cid < 0 else self.has(e, ComponentId[T](Int32(cid)))
    @always_inline
    def set[T: Copyable & Deinitable](mut self, e: Entity, val: T) -> Bool:
        var cid = ecs_find_component_by_hash(self._raw, PlanarSchema[T].SCHEMA_HASH)
        return False if cid < 0 else self.set(e, ComponentId[T](Int32(cid)), val)
    @always_inline
    def set[T: Copyable & Deinitable](mut self, e: Entity, cid: ComponentId[T], val: T) -> Bool:
        if not _owns_cid(self._raw, cid): return False
        comptime if PlanarSchema[T].IS_PLANAR_ELIGIBLE and not is_sparse_type[T]():
            return ecs_insert_planar_fast[T](self._raw, self._alloc, self._free, e.raw(), cid.raw(), val)
        return ecs_set_typed[T](self._raw, self._alloc, self._free, e.raw(), cid.raw(), val)
    @always_inline
    def insert[T: Copyable & Deinitable](mut self, e: Entity, cid: ComponentId[T], val: T) -> Bool:
        if not _owns_cid(self._raw, cid): return False
        comptime if size_of[T]() == 0:
            return ecs_transition_comp_id(self._raw, self._alloc, self._free, e.raw(), cid.raw(), 0)
        comptime if PlanarSchema[T].IS_PLANAR_ELIGIBLE and not is_sparse_type[T]():
            return ecs_insert_planar_fast[T](self._raw, self._alloc, self._free, e.raw(), cid.raw(), val)
        return ecs_set_typed[T](self._raw, self._alloc, self._free, e.raw(), cid.raw(), val)
    def insert[T: Copyable & Deinitable](mut self, e: Entity, val: T) -> Bool:
        var cid = _ensure_comp_id[T](self._raw, self._alloc, self._free)
        return False if cid < 0 else self.insert(e, ComponentId[T](Int32(cid)), val)
    @always_inline
    def add_tag[T: AnyType](mut self, e: Entity, cid: ComponentId[T]) -> Bool:
        return False if not _owns_cid(self._raw, cid) else ecs_transition_comp_id(self._raw, self._alloc, self._free, e.raw(), cid.raw(), 0)
    def add_tag[T: AnyType](mut self, e: Entity) -> Bool:
        var cid = _ensure_comp_id[T](self._raw, self._alloc, self._free)
        return False if cid < 0 else ecs_transition_comp_id(self._raw, self._alloc, self._free, e.raw(), cid, 0)
    @always_inline
    def remove[T: AnyType](mut self, e: Entity, cid: ComponentId[T]) -> Bool:
        if not _owns_cid(self._raw, cid):
            return False
        comptime if is_sparse_type[T]():
            return ecs_remove_sparse_component(self._raw, e.raw(), cid.raw())
        return ecs_transition_comp_id(self._raw, self._alloc, self._free, e.raw(), cid.raw(), 1)
    def remove[T: AnyType](mut self, e: Entity) -> Bool:
        var cid = ecs_find_component_by_hash(self._raw, PlanarSchema[T].SCHEMA_HASH)
        return False if cid < 0 else self.remove(e, ComponentId[T](Int32(cid)))

    def _register_components[*Ts: AccessMarker](mut self):
        comptime for i in range(len(Ts)):
            comptime k = Ts[i].ACCESS_KIND
            comptime if Ts[i].BUILTIN_CID < 0 and k != ACCESS_READ_RES and k != ACCESS_MUT_RES:
                _ = _ensure_comp_id[Ts[i].Target](self._raw, self._alloc, self._free)

    def query[*Ts: AccessMarker](mut self) -> Query[*Ts]:
        comptime for i in range(len(Ts)):
            comptime assert Ts[i].ACCESS_KIND != ACCESS_CHANGED or not is_sparse_type[Ts[i].Target](), "Changed[Sparse[T]] is not tracked"
        self._register_components[*Ts]()
        return Query[*Ts]()

    def commands(mut self, worker_id: Int = 0) -> Commands[origin_of(self._raw)]:
        _ = ecs_ensure_cmd_buffers(self._raw, self._alloc)
        return Commands[origin_of(self._raw)](Pointer(to=self._raw), worker_id)

    @always_inline
    def flush_commands(mut self) -> UInt32: return ecs_cmd_flush(self._raw, self._alloc, self._free)

    def insert_resource[T: Copyable & Deinitable](mut self, val: T) -> Bool:
        var h = schema_hash_of[T]()
        var rid = ecs_find_resource_by_hash(self._raw, h)
        if rid < 0:
            rid = ecs_register_resource(self._raw, h, size_of[T](), align_of[T]())
            if rid < 0:
                return False
        var copy_v = val.copy()
        var ok = ecs_set_resource(self._raw, rid, UInt64(Int(Pointer(to=copy_v))), size_of[T]())
        keep(copy_v)
        return ok

    def resource[T: AnyType](self) -> Optional[Res[T, origin_of(self)]]:
        var rid = ecs_find_resource_by_hash(self._raw, schema_hash_of[T]())
        var addr = ecs_get_resource(self._raw, rid) if rid >= 0 else UInt64(0)
        if addr == 0:
            return None
        return Res[T, origin_of(self)](Pointer[T, origin_of(self)](unsafe_from_address=Int(addr)), self._raw.resources()[unsafe_offset=rid].changed_epoch)

    def resource_mut[T: AnyType](mut self) -> Optional[ResMut[T, origin_of(self)]]:
        var rid = ecs_find_resource_by_hash(self._raw, schema_hash_of[T]())
        var addr = ecs_get_resource(self._raw, rid) if rid >= 0 else UInt64(0)
        if addr == 0:
            return None
        var slots = self._raw.resources(); var slot = slots[unsafe_offset=rid]
        slot.changed_epoch = self._raw.change_epoch; slots[unsafe_offset=rid] = slot
        return ResMut[T, origin_of(self)](Pointer[T, origin_of(self)](unsafe_from_address=Int(addr)), slot.changed_epoch)

    def event_writer[E: TrivialRegisterPassable](mut self) -> EventWriter[E, origin_of(self._raw)]:
        comptime assert size_of[E]() <= size_of[EventRecord](), "Event type must fit in 32-byte EventRecord"
        var h = schema_hash_of[E](); var ch = ecs_find_event_channel_by_hash(self._raw, h)
        if ch < 0:
            ch = ecs_register_event_channel(self._raw, self._alloc, h)
        return EventWriter[E, origin_of(self._raw)](Pointer(to=self._raw), Int32(ch))

    def event_reader[E: TrivialRegisterPassable](mut self) -> EventReader[E]:
        var h = schema_hash_of[E](); var ch = ecs_find_event_channel_by_hash(self._raw, h)
        if ch < 0:
            ch = ecs_register_event_channel(self._raw, self._alloc, h)
        return EventReader[E](Int32(ch))

    @always_inline
    def swap_events(mut self): ecs_events_swap_frame(self._raw)

    def observe[T: Copyable & Deinitable, kind: TriggerKind, cb: def(mut WorldRef, Entity) thin -> None](mut self) -> Bool:
        var cid = _ensure_comp_id[T](self._raw, self._alloc, self._free)
        if cid < 0:
            return False
        var fp: ObserverFn = _observer_trampoline[cb]
        return ecs_register_observer_comp_id(self._raw, cid, kind.to_u32(), Pointer(to=fp).unsafe_bitcast[UInt64]()[], 0) >= 0

    @always_inline
    def schedule(self) -> Schedule: return Schedule()
    @always_inline
    def reparent(mut self, child: Entity, parent: Entity) -> Bool:
        return ecs_reparent(self._raw, self._alloc, self._free, child.raw(), parent.raw(), require_core_comps=False)

    def propagate_hierarchy[LocalT: TrivialRegisterPassable, WorldT: TrivialRegisterPassable](mut self) -> UInt32:
        var lcid = ecs_find_component_by_hash(self._raw, PlanarSchema[LocalT].SCHEMA_HASH)
        var wcid = ecs_find_component_by_hash(self._raw, PlanarSchema[WorldT].SCHEMA_HASH)
        return 0 if (lcid < 0 or wcid < 0) else ecs_propagate_planar_3f(self._raw, lcid, wcid)

    def add_relation[R: AnyType](mut self, src: Entity, dst: Entity, policy: OnDeletePolicy = OnDeletePolicy.remove, payload: UInt32 = 0) -> Bool:
        var h = schema_hash_of[R](); var rid = ecs_find_relation_by_hash(self._raw, h)
        if rid == 0:
            rid = ecs_register_relation(self._raw, self._alloc, self._free, h, policy.to_flags())
            if rid == 0:
                return False
        return ecs_add_relation(self._raw, self._alloc, self._free, src.raw(), rid, dst.raw(), payload)

    @always_inline
    def remove_relation[R: AnyType](mut self, src: Entity, dst: Entity) -> Bool:
        var rid = ecs_find_relation_by_hash(self._raw, schema_hash_of[R]())
        return False if rid == 0 else ecs_remove_relation(self._raw, src.raw(), rid, dst.raw())
    @always_inline
    def has_relation[R: AnyType](self, src: Entity, dst: Entity) -> Bool:
        var rid = ecs_find_relation_by_hash(self._raw, schema_hash_of[R]())
        return False if rid == 0 else ecs_has_relation(self._raw, src.raw(), rid, dst.raw())
    @always_inline
    def has_any_relation[R: AnyType](self, src: Entity) -> Bool:
        var rid = ecs_find_relation_by_hash(self._raw, schema_hash_of[R]())
        return False if rid == 0 else ecs_has_relation(self._raw, src.raw(), rid, WILDCARD_TARGET)

    def relation_targets[R: AnyType](self, src: Entity, out_buf: Span[Entity, _]) -> Int:
        var rid = ecs_find_relation_by_hash(self._raw, schema_hash_of[R]())
        if rid == 0 or len(out_buf) == 0:
            return 0
        return ecs_query_relation_targets(self._raw, src.raw(), rid, Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_buf.unsafe_ptr())), len(out_buf))

    def relation_sources[R: AnyType](self, dst: Entity, out_buf: Span[Entity, _]) -> Int:
        var rid = ecs_find_relation_by_hash(self._raw, schema_hash_of[R]())
        if rid == 0 or len(out_buf) == 0:
            return 0
        return ecs_query_relation_sources(self._raw, rid, dst.raw(), Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(out_buf.unsafe_ptr())), len(out_buf))

    def instantiate_prefab(mut self, prefab: Entity, count: Int, out_ents: Span[Entity, _]) -> Int:
        var n = min(count, len(out_ents)) if len(out_ents) > 0 else count
        return ecs_instantiate_prefab(self._raw, self._alloc, self._free, prefab.raw(), n, UInt64(Int(out_ents.unsafe_ptr())) if len(out_ents) > 0 else UInt64(0))

    def get_inherited[T: Copyable & Deinitable](self, e: Entity) -> Optional[T]:
        var cid = ecs_find_component_by_hash(self._raw, PlanarSchema[T].SCHEMA_HASH)
        if cid < 0:
            return None
        comptime n_u64 = max((size_of[T]() + 7) >> 3, 1)
        var buf = Array[UInt64, n_u64](fill=0); var out_p = buf.unsafe_ptr().unsafe_bitcast[T]()
        if ecs_get_inherited[T](self._raw, e.raw(), cid, out_p[]):
            var res = out_p[].copy(); keep(buf); return res^
        return None

    def save_snapshot(self, out_buf: Span[UInt8, _], exact_handles: Bool = False) -> Int:
        return 0 if len(out_buf) == 0 else Int(ecs_world_snapshot_save(self._raw, UInt64(Int(out_buf.unsafe_ptr())), UInt64(len(out_buf)), exact_handles))

    def load_snapshot(mut self, data: ImmSpan[UInt8, _], replace_existing: Bool = True) raises EcsError -> Int:
        if len(data) == 0:
            raise EcsError.corrupt_snapshot
        var rc = ecs_world_snapshot_load(self._raw, self._alloc, self._free, UInt64(Int(data.unsafe_ptr())), UInt64(len(data)), 0, replace_existing)
        if rc < 0:
            raise EcsError.corrupt_snapshot
        return Int(rc)
