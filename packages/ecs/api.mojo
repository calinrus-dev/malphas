"""Safe, owned Mojo 1.3.0 Public ECS API (`World`, `Query`, `EventReader`, `Schedule`).

Encapsulates PAL allocators, auto-registers user component/resource/event/relation
types by `PlanarSchema[T]`, proves access disjointness at comptime, and exposes
3 zero-unsafe consumption tiers (`iter`, `slabs`/`each_slab`, `tiles`/`each_tiles`).
"""

from std.benchmark import keep
from std.sys import align_of, size_of
from std.sys.intrinsics import likely, llvm_intrinsic
from std.traits import is_trivially_deinitable
from ecs.access import (
    ACCESS_CHANGED, ACCESS_MUT_RES, ACCESS_OPT_READ, ACCESS_READ_RES, ACCESS_WITHOUT,
    AccessMarker, assert_disjoint_access, ecs_schedule_add_typed,
)
from ecs.archetype import Archetype, DEFAULT_MAX_ENTITIES, INVALID_ENTITY, ObserverFn, QueryCache, archetype_matches
from ecs.handle import (
    Commands, ComponentId, EcsError, Entity, EventIter, EventWriter, OnDeletePolicy,
    Res, ResMut, SystemCtx, TriggerKind, WorldRef, _ensure_comp_id, _is_child_of, _observer_trampoline, _owns_cid, _relation_id,
    _spawner_all_planar_or_zst, _spawner_nonzero_count, _spawner_nth_nonzero,
    _system_trampoline, _world_get_by_cid, is_sparse_type,
)
from ecs.planar_meta import PlanarSchema, SessionState, resource_name_hash, schema_hash_of
from ecs.planar_typed import _resource_op_of, ecs_get_inherited, ecs_set_typed, ecs_wake_resource
from ecs.query import query_dispatch_arch_slabs
from ecs.query_cursor import (
    _Q_CACHE_ARCHS, _Q_MATCH_WORDS, _QueryCursor, _changed_tiles, _has_change_column, _has_sparse_filter,
    _mark_mut_from_slots, _prefetch_next_slab, _resolve_arch_slots, _resolve_slab_from_slots,
)
from ecs.query_iter import MutRowIter, MutSlabIter, MutTileIter, ReadRowIter, ReadSlabIter, ReadTileIter, _Reading
from ecs.registry import CompMask256, EcsSchedule, EventRecord, RESOURCE_HELD, RESOURCE_SESSION, SystemRunFn, schedule_build
from ecs.slab import COMP_DISABLED, COMP_PREFAB, slab_header
from ecs.sparse_rel import REL_FLAG_ON_DELETE_CASCADE, WILDCARD_TARGET
from ecs.typed_views import StorageClass
from ecs.types import AllocPagesFn, DispatchJobsFn, FreePagesFn
from ecs.views import MutSlab, MutTile, _query_has_changed, _query_has_mut, _query_writes_cold
from ecs.world_core import EcsWorld, ecs_advance_epoch, ecs_is_alive, ecs_register_observer_comp_id, ecs_world_destroy, ecs_world_init, world_at
from ecs.world_hierarchy import ecs_propagate_planar_3f, ecs_remove_parent, ecs_reparent
from ecs.world_despawn import ecs_despawn, ecs_despawn_recursive
from ecs.world_memory import _no_alloc, _no_free
from ecs.world_mutate import ecs_insert_planar_fast, ecs_transition_comp_id
from ecs.world_prefab import ecs_instantiate_prefab
from ecs.world_runtime import ecs_cmd_flush, ecs_ensure_cmd_buffers, ecs_restart_epochs, ecs_schedule_run
from ecs.world_snapshot import ecs_world_snapshot_load, ecs_world_snapshot_save
from ecs.world_spawn import (
    ecs_resolve_archetype_256, ecs_spawn_batch_dynamic_256, ecs_spawn_batch_planar_1,
    ecs_spawn_batch_planar_2, ecs_spawn_batch_planar_3, ecs_spawn_dynamic_archetype_256,
    ecs_spawn_planar_1, ecs_spawn_planar_2, ecs_spawn_planar_3, ecs_spawn_planar_arch_0,
    ecs_spawn_planar_arch_1, ecs_spawn_planar_arch_2, ecs_spawn_planar_arch_3,
)
from ecs.world_storage import (
    ecs_add_relation, ecs_claim_resource, ecs_events_swap_frame, ecs_find_component_by_hash,
    ecs_find_event_channel_by_hash, ecs_find_relation_by_hash, ecs_find_resource_by_hash,
    ecs_get_sparse_component, ecs_has_relation, ecs_query_relation_sources,
    ecs_query_relation_targets, ecs_register_event_channel, ecs_register_relation,
    ecs_remove_relation, ecs_remove_sparse_component,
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
            return EventIter[Self.Ev, o](Pointer[EventRecord, o].unsafe_dangling(), 0, 0, 0, 0, 0, 0, 0)
        var ch = world._raw.event_channels()[unsafe_offset=cid]
        var start_seq = max(self._next_seq, ch.base_seq)
        var end_seq = ch.base_seq + UInt64(ch.prev_count) + UInt64(ch.cur_count)
        self._next_seq = end_seq
        return EventIter[Self.Ev, o](
            world._raw.events().as_imm().unsafe_origin_cast[o](),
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
# `Query[*Ts]` & Cached `Spawner[*Ts]`
# =========================================================================
def _world_place[o: Origin]() -> ref [o] World:
    """Names a `World` inside `origin_of`, which never runs it."""
    return Pointer[World, o].unsafe_dangling()[]


# Origin of the rows of a world. A call that may change the world invalidates it, so views used after one do not compile.
# `Commands`, `EventWriter` and `ResMut` borrow sibling fields of `EcsWorld`, so their writes leave views valid.
comptime StorageOrigin[o: Origin] = origin_of(_world_place[o]()._raw.archetypes_ptr)._get_owned_interior["storage"]


@fieldwise_init
struct _SlabJob[Ctx: AnyType, markers: Int](TrivialRegisterPassable):
    """What `par_each_slab` hands to its workers. The call keeps the three referents alive until every worker returns."""
    var world: Pointer[EcsWorld, MutUntrackedOrigin]
    var comp_ids: Pointer[Array[Int16, Self.markers], ImmUntrackedOrigin]
    var ctx: Pointer[Self.Ctx, ImmUntrackedOrigin]
    var epoch: UInt32
    var since_epoch: UInt32


struct Query[*Ts: AccessMarker](Copyable, Movable):
    """Cached 256-bit ECS query with comptime aliasing proof, auto-dirty epochs, and 3 safe tiers.

    `Sparse[T]` components live outside the archetype, so their markers need the row tier (`iter`/`read_iter`).
    A query with `Changed[T]` closes the epoch that it reads, so every tier of it needs a mutable `World`. It does not
    see what it writes itself through `Mut[T]`. Its first read in a world sees every row.
    """

    var _comp_ids: Array[Int16, len(Self.Ts)]
    var _matches: SIMD[DType.uint64, _Q_MATCH_WORDS]
    var _match_count: Int
    var _arch_slots: Array[SIMD[DType.int8, _Q_CACHE_ARCHS], max(len(Self.Ts), 1)]
    var _last_epoch: UInt32
    var _epoch_world: UInt64    # world and clock that `_last_epoch` belongs to
    var _epoch_clock: UInt32
    var _synced_gen: UInt32
    var _synced_world: UInt64

    @always_inline
    def __init__(out self):
        assert_disjoint_access[*Self.Ts]()
        self._comp_ids = Array[Int16, len(Self.Ts)](fill=-1)
        self._matches = 0; self._match_count = 0
        self._arch_slots = Array[SIMD[DType.int8, _Q_CACHE_ARCHS], max(len(Self.Ts), 1)](fill=-1)
        self._last_epoch = 0; self._epoch_world = 0; self._epoch_clock = 0; self._synced_gen = 0; self._synced_world = 0

    def _sync(mut self, world: World):
        """Resolves component ids, matching archetypes and their slots for this world."""
        comptime N = len(Self.Ts)
        self._synced_gen = world._raw.archetype_generation; self._synced_world = world._id
        self._matches = 0
        var inc = CompMask256.zero(); var exc = CompMask256.from_lo(COMP_DISABLED | COMP_PREFAB)
        var no_match = False
        comptime for i in range(N):
            comptime k = Self.Ts[i].ACCESS_KIND
            var cid = Self.Ts[i].BUILTIN_CID if Self.Ts[i].BUILTIN_CID >= 0 else ecs_find_component_by_hash(world._raw, Self.Ts[i].TARGET_HASH)
            comptime if Self.Ts[i].BUILTIN_CID < 0 and k != ACCESS_READ_RES and k != ACCESS_MUT_RES: cid = cid if _owns_cid(world._raw, ComponentId[Self.Ts[i].Target](Int32(cid))) else -1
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
                var sl = _resolve_arch_slots[*Self.Ts](archs.unsafe_offset(a), self._comp_ids)
                comptime for i in range(N):
                    self._arch_slots[i][m] = sl[i]
            m += 1
        self._match_count = m

    @always_inline
    def _begin[o: Origin, //](mut self, ref [o] world: World) -> _QueryCursor[*Self.Ts]:
        if self._synced_gen != world._raw.archetype_generation or self._synced_world != world._id:
            self._sync(world)
        var since = self._last_epoch; var cur = world._raw.change_epoch
        comptime if _query_has_changed[*Self.Ts]():
            comptime assert o.mut, "Changed[T] advances the epoch of the world that it reads; pass a mutable World"
            ref live = Pointer(to=world).unsafe_mut_cast[True]()[]
            if cur >= _EPOCH_LIMIT:
                ecs_restart_epochs(live._raw); live._clock += 1
                cur = live._raw.change_epoch
            # A new world id or epoch restart opens a fresh window even if the allocator reuses a freed arena address.
            var first_read = self._epoch_world != live._id or self._epoch_clock != live._clock or since >= cur
            comptime for i in range(len(Self.Ts)):
                comptime if Self.Ts[i].ACCESS_KIND == ACCESS_CHANGED:
                    var cid = Int(self._comp_ids[i])
                    if cid >= 0 and not live._watched.has(cid):
                        first_read = True
                        live._watched = live._watched.with_bit(cid)
            if first_read:
                since = 0; self._epoch_world = live._id; self._epoch_clock = live._clock
            # A later write in this epoch would carry the stamp that this read has already consumed.
            live._raw.change_epoch = cur + 1
        self._last_epoch = cur
        return _QueryCursor[*Self.Ts](
            UInt64(Int(Pointer(to=world._raw))), self._matches, self._match_count, self._arch_slots, self._comp_ids, world._alloc, since, cur,
        )

    @always_inline
    def _begin_slabs[o: Origin, //](mut self, ref [o] world: World) -> _QueryCursor[*Self.Ts]:
        comptime assert not _has_sparse_filter[*Self.Ts](), "Sparse[T] markers filter rows; use iter or read_iter"
        return self._begin(world)

    # The mutable tiers take `Origin` with `where o.mut`: a `MutOrigin` argument counts as a change of the world, so an
    # inner loop would end the views of the outer one.
    @always_inline
    def iter[o: Origin, //](mut self, ref [o] world: World) -> MutRowIter[StorageOrigin[o.unsafe_mut_cast[True]()], *Self.Ts] where o.mut:
        return MutRowIter[StorageOrigin[o.unsafe_mut_cast[True]()], *Self.Ts](self._begin(world))

    @always_inline
    def read_iter[o: Origin, //](mut self, ref [o] world: World) -> ReadRowIter[ImmOrigin(StorageOrigin[o]), *Self.Ts]:
        comptime assert not _query_has_mut[*Self.Ts](), "Query has Mut[T]; use iter(mut world)"
        return ReadRowIter[ImmOrigin(StorageOrigin[o]), *Self.Ts](self._begin(world))

    @always_inline
    def slabs[o: Origin, //](mut self, ref [o] world: World) -> MutSlabIter[StorageOrigin[o.unsafe_mut_cast[True]()], *Self.Ts] where o.mut:
        return MutSlabIter[StorageOrigin[o.unsafe_mut_cast[True]()], *Self.Ts](self._begin_slabs(world))

    @always_inline
    def read_slabs[o: Origin, //](mut self, ref [o] world: World) -> ReadSlabIter[ImmOrigin(StorageOrigin[o]), *Self.Ts]:
        comptime assert not _query_has_mut[*Self.Ts](), "Query has Mut[T]; use slabs(mut world)"
        return ReadSlabIter[ImmOrigin(StorageOrigin[o]), *Self.Ts](self._begin_slabs(world))

    @always_inline
    def tiles[o: Origin, //](mut self, ref [o] world: World) -> MutTileIter[StorageOrigin[o.unsafe_mut_cast[True]()], *Self.Ts] where o.mut:
        return MutTileIter[StorageOrigin[o.unsafe_mut_cast[True]()], *Self.Ts](self._begin_slabs(world))

    @always_inline
    def read_tiles[o: Origin, //](mut self, ref [o] world: World) -> ReadTileIter[ImmOrigin(StorageOrigin[o]), *Self.Ts]:
        comptime assert not _query_has_mut[*Self.Ts](), "Query has Mut[T]; use tiles(mut world)"
        return ReadTileIter[ImmOrigin(StorageOrigin[o]), *Self.Ts](self._begin_slabs(world))

    def each_slab[func: def[o: MutOrigin](MutSlab[o, *Self.Ts]) thin -> None](mut self, mut world: World):
        for slab in self.slabs(world):
            func(slab)

    def each_slab_ctx[Ctx: AnyType, func: def[o: MutOrigin](MutSlab[o, *Self.Ts], mut Ctx) thin -> None](mut self, mut world: World, mut ctx: Ctx):
        for slab in self.slabs(world):
            func(slab, ctx)

    def each_tiles[func: def[o: MutOrigin](MutTile[o, *Self.Ts]) thin -> None](mut self, mut world: World):
        for tile in self.tiles(world):
            func(tile)

    def each_tiles_ctx[Ctx: AnyType, func: def[o: MutOrigin](MutTile[o, *Self.Ts], mut Ctx) thin -> None](mut self, mut world: World, mut ctx: Ctx):
        for tile in self.tiles(world):
            func(tile, ctx)

    def par_each_slab[Ctx: AnyType, func: def[o: MutOrigin](MutSlab[o, *Self.Ts], Ctx) thin -> None](mut self, mut world: World, ctx: Ctx) -> UInt32:
        var cur = self._begin_slabs(world); var comp_ids = self._comp_ids.copy()
        var reading = _Reading(cur.world_addr)
        # Workers must not allocate: commit the cold chunks they will write first.
        comptime if _query_writes_cold[*Self.Ts]():
            var warm = cur.copy(); var bases = Array[UInt64, len(Self.Ts)](fill=0)
            while warm.next_slab(): warm.resolve(True, bases)

        def _run_one(arch_addr: UInt64, s_addr: UInt64, nxt_addr: UInt64, job_addr: UInt64) abi("C"):
            ref job = Pointer[_SlabJob[Ctx, len(Self.Ts)], ImmAnyOrigin](unsafe_from_address=Int(job_addr))[]
            var ap = Pointer[Archetype, MutUntrackedOrigin](unsafe_from_address=Int(arch_addr))
            var hp = slab_header(s_addr); var cnt = Int(hp[].entity_count)
            if cnt == 0:
                return
            var slots = _resolve_arch_slots[*Self.Ts](ap, job.comp_ids[])
            comptime if _query_has_changed[*Self.Ts]():
                if _changed_tiles[*Self.Ts](s_addr, slots, job.since_epoch) == 0:
                    return
            var bases = Array[UInt64, len(Self.Ts)](fill=0)
            var af = Pointer(to=job.world[].alloc_fn_addr).unsafe_bitcast[AllocPagesFn]()[]
            _resolve_slab_from_slots[*Self.Ts](job.world[], af, ap, s_addr, slots, False, bases)
            _prefetch_next_slab[*Self.Ts](s_addr, nxt_addr, bases)
            func(MutSlab[MutAnyOrigin, *Self.Ts](s_addr, bases^, UInt32(cnt), UInt32(hp[].entity_capacity)), job.ctx[])
            _mark_mut_from_slots[*Self.Ts](s_addr, slots, cnt, job.epoch)

        var job = _SlabJob[Ctx, len(Self.Ts)](
            world_at[MutUntrackedOrigin](cur.world_addr),
            Pointer(to=comp_ids).as_imm().unsafe_origin_cast[ImmUntrackedOrigin](),
            Pointer(to=ctx).unsafe_origin_cast[ImmUntrackedOrigin](),
            cur.cur_epoch, cur.since_epoch,
        )
        var visited: UInt32 = 0
        while cur.next_arch():
            visited += query_dispatch_arch_slabs(cur.cur_arch, _run_one, UInt64(Int(Pointer(to=job))), world._dispatch)
        keep(job); keep(comp_ids); _ = reading^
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
    def _in_world(self, world: World) -> Bool:
        var hit = 0 <= self._arch_idx < Int32(world._raw.archetype_count)
        if hit:
            var ap = world._raw.archetypes().unsafe_offset(Int(self._arch_idx))
            hit = ap[].mask256().equals(self._mask) and ap[].prefab_pair == 0
        comptime for i in range(len(Self.Ts)):
            hit = hit and _owns_cid(world._raw, ComponentId[Self.Ts[i]](Int32(self._cids[i])))
        return hit

    @always_inline
    def spawn_empty(self, mut world: World) -> Entity:
        var arch_idx = self._arch_idx if self._in_world(world) else world.spawner[*Self.Ts]()._arch_idx
        if arch_idx < 0: return Entity.INVALID
        return Entity.from_raw(ecs_spawn_planar_arch_0(world._raw, world._alloc, world._free, Int(arch_idx)))

    @always_inline
    def spawn(self, mut world: World, *comps: *Self.Ts) -> Entity:
        # Each branch spawns on its own. Joining them would reload the archetype and slots on every spawn of a loop.
        if likely(self._in_world(world)):
            return self._spawn_cached(world, *comps)
        var fresh = world.spawner[*Self.Ts]()
        return fresh._spawn_cached(world, *comps) if fresh.is_valid() else Entity.INVALID

    @always_inline
    def _spawn_cached(self, mut world: World, *comps: *Self.Ts) -> Entity:
        comptime all_p = _spawner_all_planar_or_zst[*Self.Ts]()
        comptime nd = _spawner_nonzero_count[*Self.Ts]()
        comptime if all_p and nd == 0:
            return Entity.from_raw(ecs_spawn_planar_arch_0(world._raw, world._alloc, world._free, Int(self._arch_idx)))
        elif all_p and nd == 1:
            comptime i0 = _spawner_nth_nonzero[0, *Self.Ts]()
            return Entity.from_raw(ecs_spawn_planar_arch_1[Self.Ts[i0]](world._raw, world._alloc, world._free, Int(self._arch_idx), Int(self._slots[i0]), comps[i0]))
        elif all_p and nd == 2:
            comptime i0 = _spawner_nth_nonzero[0, *Self.Ts](); comptime i1 = _spawner_nth_nonzero[1, *Self.Ts]()
            return Entity.from_raw(ecs_spawn_planar_arch_2[Self.Ts[i0], Self.Ts[i1]](world._raw, world._alloc, world._free, Int(self._arch_idx), Int(self._slots[i0]), comps[i0], Int(self._slots[i1]), comps[i1]))
        elif all_p and nd == 3:
            comptime i0 = _spawner_nth_nonzero[0, *Self.Ts](); comptime i1 = _spawner_nth_nonzero[1, *Self.Ts](); comptime i2 = _spawner_nth_nonzero[2, *Self.Ts]()
            return Entity.from_raw(ecs_spawn_planar_arch_3[Self.Ts[i0], Self.Ts[i1], Self.Ts[i2]](world._raw, world._alloc, world._free, Int(self._arch_idx), Int(self._slots[i0]), comps[i0], Int(self._slots[i1]), comps[i1], Int(self._slots[i2]), comps[i2]))
        else:
            var eid = ecs_spawn_dynamic_archetype_256(world._raw, world._alloc, world._free, self._mask.w0, self._mask.w1, self._mask.w2, self._mask.w3)
            if eid == INVALID_ENTITY: return Entity.INVALID
            comptime for i in range(len(Self.Ts)):
                comptime if size_of[Self.Ts[i]]() > 0:
                    comptime if PlanarSchema[Self.Ts[i]].IS_PLANAR_ELIGIBLE and not is_sparse_type[Self.Ts[i]]():
                        _ = ecs_insert_planar_fast[Self.Ts[i]](world._raw, world._alloc, world._free, eid, Int(self._cids[i]), comps[i])
                    else:
                        _ = ecs_set_typed[Self.Ts[i]](world._raw, world._alloc, world._free, eid, Int(self._cids[i]), comps[i])
            return Entity.from_raw(eid)


# =========================================================================
# Owned Non-Copyable `World`
# =========================================================================
comptime _EPOCH_LIMIT: UInt32 = 0xF0000000   # leaves room for `advance_epoch` between two `Changed` reads


@always_inline
def _next_world_id(arch_ptr: UInt64, ent_ptr: UInt64, stack_addr: UInt64) -> UInt64:
    # Mix cycle counter with pool and stack addresses so a world at a freed arena address gets a distinct id.
    var x = llvm_intrinsic["llvm.readcyclecounter", UInt64]()
    x ^= arch_ptr * UInt64(0x9E3779B97F4A7C15)
    x ^= ent_ptr * UInt64(0xBF58476D1CE4E5B9)
    x ^= stack_addr * UInt64(0x94D049BB133111EB)
    x = (x ^ (x >> 30)) * UInt64(0xBF58476D1CE4E5B9)
    x = (x ^ (x >> 27)) * UInt64(0x94D049BB133111EB)
    return (x ^ (x >> 31)) | UInt64(1)


struct World(Movable):
    """Non-copyable owned Mojo 1.3 ECS World storing PAL allocator & job callbacks."""

    var _raw: EcsWorld; var _alloc: AllocPagesFn; var _free: FreePagesFn
    var _dispatch: Optional[DispatchJobsFn]; var _alive: Bool
    var _watched: CompMask256   # components that a `Changed` query has read here
    var _clock: UInt32          # restarts of the epoch counter
    var _id: UInt64             # non-zero identity that distinguishes reused arena addresses

    def __init__(out self, var raw: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, dispatch_jobs: Optional[DispatchJobsFn] = None):
        self._raw = raw^; self._alloc = alloc_fn; self._free = free_fn
        self._dispatch = dispatch_jobs; self._alive = True
        self._watched = CompMask256.zero(); self._clock = 0
        self._id = _next_world_id(self._raw.archetypes_ptr, self._raw.entities_ptr, UInt64(Int(Pointer(to=self._raw))))

    @staticmethod
    def empty() -> Self:
        """A world without pages, for a field that a live world replaces later. Destroying it calls no host function."""
        var world = Self(EcsWorld.empty(), _no_alloc, _no_free)
        world._alive = False
        return world^

    @staticmethod
    def create(alloc_fn: AllocPagesFn, free_fn: FreePagesFn, max_entities: Int = DEFAULT_MAX_ENTITIES, dispatch_jobs: Optional[DispatchJobsFn] = None) raises EcsError -> Self:
        var raw = EcsWorld.empty()
        if ecs_world_init(raw, alloc_fn, max_entities=max_entities, free_fn=free_fn) != 0:
            raise EcsError.out_of_memory
        return Self(raw^, alloc_fn, free_fn, dispatch_jobs)

    @staticmethod
    def from_raw(var raw: EcsWorld, dispatch_jobs: Optional[DispatchJobsFn] = None) -> Self:
        """Wraps an initialized `EcsWorld` using the allocator callbacks stored inside it."""
        var af = Pointer(to=raw.alloc_fn_addr).unsafe_bitcast[AllocPagesFn]()[]
        var ff = Pointer(to=raw.free_fn_addr).unsafe_bitcast[FreePagesFn]()[]
        return Self(raw^, af, ff, dispatch_jobs)

    def into_raw(deinit self) -> EcsWorld:
        """Transfers ownership of the underlying `EcsWorld` out without destroying it."""
        return self._raw^

    def __deinit__(deinit self):
        if self._alive:
            ecs_world_destroy(self._raw, self._free)

    def destroy(deinit self):
        if self._alive:
            ecs_world_destroy(self._raw, self._free)

    def destroy_in_place(mut self):
        """Frees the pages and leaves an empty world. State in host pages needs it, because no destructor runs there."""
        if self._alive:
            ecs_world_destroy(self._raw, self._free)
            self._alive = False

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

    def spawn_empty_batch[*Ts: Copyable & Deinitable](mut self, count: Int, out_ents: Span[mut=True, Entity, _]) -> Int:
        var mask = CompMask256.zero()
        comptime for i in range(len(Ts)):
            var cid = _ensure_comp_id[Ts[i]](self._raw, self._alloc, self._free)
            if cid < 0:
                return 0
            comptime if not is_sparse_type[Ts[i]]():
                mask = mask.with_bit(cid)
        var n = min(count, len(out_ents)) if len(out_ents) > 0 else count
        return ecs_spawn_batch_dynamic_256(self._raw, self._alloc, self._free, n, mask, UInt64(Int(out_ents.unsafe_ptr())) if len(out_ents) > 0 else UInt64(0))

    def spawn_batch_into[T1: TrivialRegisterPassable](mut self, s1: ImmSpan[T1, _], out_ents: Span[mut=True, Entity, _]) -> Int:
        var c1 = _ensure_comp_id[T1](self._raw, self._alloc, self._free)
        if c1 < 0:
            return 0
        var n = min(len(s1), len(out_ents)) if len(out_ents) > 0 else len(s1)
        return ecs_spawn_batch_planar_1[T1](self._raw, self._alloc, self._free, c1, UInt64(Int(s1.unsafe_ptr())), n, UInt64(Int(out_ents.unsafe_ptr())) if len(out_ents) > 0 else UInt64(0))

    def spawn_batch_into[T1: TrivialRegisterPassable, T2: TrivialRegisterPassable](mut self, s1: ImmSpan[T1, _], s2: ImmSpan[T2, _], out_ents: Span[mut=True, Entity, _]) -> Int:
        var c1 = _ensure_comp_id[T1](self._raw, self._alloc, self._free); var c2 = _ensure_comp_id[T2](self._raw, self._alloc, self._free)
        if c1 < 0 or c2 < 0:
            return 0
        var n = min(min(len(s1), len(s2)), len(out_ents)) if len(out_ents) > 0 else min(len(s1), len(s2))
        return ecs_spawn_batch_planar_2[T1, T2](self._raw, self._alloc, self._free, c1, UInt64(Int(s1.unsafe_ptr())), c2, UInt64(Int(s2.unsafe_ptr())), n, UInt64(Int(out_ents.unsafe_ptr())) if len(out_ents) > 0 else UInt64(0))

    def spawn_batch_into[T1: TrivialRegisterPassable, T2: TrivialRegisterPassable, T3: TrivialRegisterPassable](mut self, s1: ImmSpan[T1, _], s2: ImmSpan[T2, _], s3: ImmSpan[T3, _], out_ents: Span[mut=True, Entity, _]) -> Int:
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
        return self.get(e, self.component_id[T]())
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
            comptime assert Ts[i].ACCESS_KIND != ACCESS_CHANGED or _has_change_column[Ts[i]](), (
                "Changed[Tag] is not tracked: a zero-size component has no column to stamp; observe TriggerKind.on_add or add a field"
            )
        self._register_components[*Ts]()
        return Query[*Ts]()

    def commands(mut self, worker_id: Int = 0) -> Commands[origin_of(self._raw.cmds_ptr)]:
        _ = ecs_ensure_cmd_buffers(self._raw, self._alloc)
        return Commands(Pointer(to=self._raw).unsafe_origin_cast[origin_of(self._raw.cmds_ptr)](), worker_id)

    @always_inline
    def flush_commands(mut self) -> UInt32: return ecs_cmd_flush(self._raw, self._alloc, self._free)

    def insert_resource[T: Movable & Deinitable](mut self, var value: T) -> Bool:
        """Gives `value` to the world in place of the one of its type, which is destroyed. It does not move again until
        `take_resource`. False, and the end of `value`, without memory or with `MAX_RESOURCES` other types in the world."""
        comptime assert align_of[T]() <= 4096, "The host aligns blocks to 4096 bytes at most"
        var rid = ecs_claim_resource(
            self._raw, resource_name_hash[T](), schema_hash_of[T](), size_of[T](), align_of[T]()
        )
        if rid < 0:
            return False
        ref slot = self._raw.resources()[unsafe_offset=rid]
        slot.block[T, MutUntrackedOrigin]().unsafe_write(value^)
        slot.op_fn = _resource_op_of[T]()
        slot.flags = RESOURCE_HELD | (RESOURCE_SESSION if conforms_to(T, SessionState) else 0)
        return True

    def _resource_id[T: Movable & Deinitable](self) -> Int:
        """The slot that holds a `T`, or -1. A value that owns memory counts only in the build that wrote it, because the
        schema hash does not cover what its pointers lead to."""
        var rid = ecs_find_resource_by_hash(self._raw, schema_hash_of[T](), resource_name_hash[T]())
        if rid < 0: return ecs_wake_resource[T](self._raw)
        comptime if not is_trivially_deinitable[T]:
            if self._raw.resources()[unsafe_offset=rid].op_fn != _resource_op_of[T]():
                return -1
        return rid

    def take_resource[T: Movable & Deinitable](mut self) -> Optional[T]:
        """Moves the value out, for a system that changes it and the world. `insert_resource` puts it back in its block."""
        var rid = self._resource_id[T]()
        if rid < 0:
            return None
        ref slot = self._raw.resources()[unsafe_offset=rid]
        slot.flags = 0
        return slot.block[T, MutUntrackedOrigin]().unsafe_take_pointee()

    def resource[T: Movable & Deinitable](self) -> Optional[Res[T, origin_of(self)]]:
        var rid = self._resource_id[T]()
        if rid < 0:
            return None
        ref slot = self._raw.resources()[unsafe_offset=rid]
        return Res(slot.block[T, origin_of(self)](), slot.changed_epoch)

    def resource_mut[T: Movable & Deinitable](mut self) -> Optional[ResMut[T, origin_of(self._raw.resource_refused)]]:
        var rid = self._resource_id[T]()
        if rid < 0:
            return None
        ref slot = self._raw.resources()[unsafe_offset=rid]
        slot.changed_epoch = self._raw.change_epoch; slot.op_fn = _resource_op_of[T]()
        return ResMut(slot.block[T, origin_of(self._raw.resource_refused)]())

    def event_writer[E: TrivialRegisterPassable](mut self) -> EventWriter[E, origin_of(self._raw.events_ptr)]:
        comptime assert size_of[E]() <= size_of[EventRecord](), "Event type must fit in 32-byte EventRecord"
        var h = schema_hash_of[E](); var ch = ecs_find_event_channel_by_hash(self._raw, h)
        if ch < 0:
            ch = ecs_register_event_channel(self._raw, self._alloc, h)
        return EventWriter[E](Pointer(to=self._raw).unsafe_origin_cast[origin_of(self._raw.events_ptr)](), Int32(ch))

    def event_reader[E: TrivialRegisterPassable](mut self) -> EventReader[E]:
        var h = schema_hash_of[E](); var ch = ecs_find_event_channel_by_hash(self._raw, h)
        if ch < 0:
            ch = ecs_register_event_channel(self._raw, self._alloc, h)
        return EventReader[E](Int32(ch))

    @always_inline
    def swap_events(mut self): ecs_events_swap_frame(self._raw)
    @always_inline
    def set_dispatch_jobs(mut self, dispatch_jobs: Optional[DispatchJobsFn]): self._dispatch = dispatch_jobs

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
        """Writes `WorldT` down the hierarchy. The rows it moves are stamped once a `Changed[WorldT]` query has read this
        world: the first read sees every row without stamps. Code that reads stamps through `raw()` does not count."""
        var lcid = ecs_find_component_by_hash(self._raw, PlanarSchema[LocalT].SCHEMA_HASH)
        var wcid = ecs_find_component_by_hash(self._raw, PlanarSchema[WorldT].SCHEMA_HASH)
        if not (_owns_cid(self._raw, self.component_id[LocalT]()) and _owns_cid(self._raw, self.component_id[WorldT]())): return 0
        return ecs_propagate_planar_3f(self._raw, lcid, wcid, mark_moved=self._watched.has(wcid))

    def add_relation[R: AnyType](mut self, src: Entity, dst: Entity, policy: OnDeletePolicy = OnDeletePolicy.remove, payload: UInt32 = 0) -> Bool:
        comptime if _is_child_of[R]():
            # The hierarchy orphans children on despawn and keeps no payload.
            return payload == 0 and (policy.to_flags() & REL_FLAG_ON_DELETE_CASCADE) == 0 and self.reparent(src, dst)
        else:
            var h = schema_hash_of[R](); var rid = ecs_find_relation_by_hash(self._raw, h)
            if rid == 0:
                rid = ecs_register_relation(self._raw, self._alloc, self._free, h, policy.to_flags())
                if rid == 0:
                    return False
            return ecs_add_relation(self._raw, self._alloc, self._free, src.raw(), rid, dst.raw(), payload)

    @always_inline
    def remove_relation[R: AnyType](mut self, src: Entity, dst: Entity) -> Bool:
        comptime if _is_child_of[R]():
            return ecs_remove_parent(self._raw, self._alloc, self._free, src.raw(), dst.raw())
        else:
            var rid = ecs_find_relation_by_hash(self._raw, schema_hash_of[R]())
            return False if rid == 0 else ecs_remove_relation(self._raw, src.raw(), rid, dst.raw())
    @always_inline
    def has_relation[R: AnyType](self, src: Entity, dst: Entity) -> Bool:
        var rid = _relation_id[R](self._raw)
        return False if rid == 0 else ecs_has_relation(self._raw, src.raw(), rid, dst.raw())
    @always_inline
    def has_any_relation[R: AnyType](self, src: Entity) -> Bool:
        var rid = _relation_id[R](self._raw)
        return False if rid == 0 else ecs_has_relation(self._raw, src.raw(), rid, WILDCARD_TARGET)

    def relation_targets[R: AnyType](self, src: Entity, out_buf: Span[mut=True, Entity, _]) -> Int:
        var rid = _relation_id[R](self._raw)
        if rid == 0 or len(out_buf) == 0:
            return 0
        return ecs_query_relation_targets(self._raw, src.raw(), rid, out_buf.unsafe_ptr().unsafe_bitcast[UInt64]().unsafe_origin_cast[MutUntrackedOrigin](), len(out_buf))

    def relation_sources[R: AnyType](self, dst: Entity, out_buf: Span[mut=True, Entity, _]) -> Int:
        var rid = _relation_id[R](self._raw)
        if rid == 0 or len(out_buf) == 0:
            return 0
        return ecs_query_relation_sources(self._raw, rid, dst.raw(), out_buf.unsafe_ptr().unsafe_bitcast[UInt64]().unsafe_origin_cast[MutUntrackedOrigin](), len(out_buf))

    def instantiate_prefab(mut self, prefab: Entity, count: Int, out_ents: Span[mut=True, Entity, _]) -> Int:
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

    def save_snapshot(self, out_buf: Span[mut=True, UInt8, _], exact_handles: Bool = False) -> Int:
        return 0 if len(out_buf) == 0 else Int(ecs_world_snapshot_save(self._raw, UInt64(Int(out_buf.unsafe_ptr())), UInt64(len(out_buf)), exact_handles))

    def load_snapshot(mut self, data: ImmSpan[UInt8, _], replace_existing: Bool = True) raises EcsError -> Int:
        if self._raw.readers != 0:
            raise EcsError.world_in_use
        if len(data) == 0:
            raise EcsError.corrupt_snapshot
        var rc = ecs_world_snapshot_load(self._raw, self._alloc, self._free, UInt64(Int(data.unsafe_ptr())), UInt64(len(data)), 0, replace_existing)
        if rc == -4: raise EcsError.out_of_memory
        if rc < 0:
            raise EcsError.corrupt_snapshot
        return Int(rc)
