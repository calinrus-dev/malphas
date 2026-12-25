"""Cached typed `Query` and the storage origin of the views that it yields."""

from std.benchmark import keep
from ecs.access import ACCESS_CHANGED, ACCESS_OPT_READ, ACCESS_WITHOUT, AccessMarker, assert_disjoint_access
from ecs.archetype import Archetype, QueryCache, archetype_matches
from ecs.handle import is_sparse_type
from ecs.query import query_dispatch_arch_slabs
from ecs.query_cursor import (
    _Q_CACHE_ARCHS, _Q_MATCH_WORDS, _QueryCursor, _changed_tiles, _has_sparse_filter, _mark_mut_from_slots,
    _prefetch_next_slab, _resolve_arch_slots, _resolve_slab_from_slots,
)
from ecs.query_iter import MutRowIter, MutSlabIter, MutTileIter, ReadRowIter, ReadSlabIter, ReadTileIter
from ecs.registry import CompMask256
from ecs.slab import COMP_DISABLED, COMP_PREFAB, slab_header
from ecs.types import AllocPagesFn
from ecs.views import MutSlab, MutTile, _query_has_changed, _query_has_mut, _query_writes_cold
from ecs.world_core import EcsWorld
from ecs.world_runtime import ecs_restart_epochs
from ecs.world_storage import ecs_find_component_by_hash
from ecs.api import World


comptime _EPOCH_LIMIT: UInt32 = 0xF0000000   # leaves room for `advance_epoch` between two `Changed` reads


def _world_place[o: Origin]() -> ref [o] World:
    """Names a `World` inside `origin_of`, which never runs it."""
    return Pointer[World, o](unsafe_from_address=64)[]


# Origin of the rows of a world. A call that may change the world invalidates it, so views used after one do not compile.
# `Commands`, `EventWriter` and `ResMut` borrow sibling fields of `EcsWorld`, so their writes leave views valid.
comptime StorageOrigin[o: Origin] = origin_of(_world_place[o]()._raw.archetypes_ptr)._get_owned_interior["storage"]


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
