"""Iterators of `Query` over slabs, SIMD tiles and rows."""

from std.atomic import Atomic, Ordering
from std.sys.intrinsics import assume
from ecs.access import AccessMarker
from ecs.query_cursor import _QueryCursor, _mark_mut_from_slots, _mark_mut_tile_from_slots
from ecs.views import MutRow, MutSlab, MutTile, ReadRow, ReadSlab, ReadTile
from ecs.world_core import EcsWorld


struct _Reading(Movable):
    """Counts a query loop in `EcsWorld.readers` while it lives. Systems on several threads read at once."""
    var _readers: Pointer[Atomic[UInt32], MutUntrackedOrigin]
    @always_inline
    def __init__(out self, world_addr: UInt64):
        var world = Pointer[EcsWorld, MutUntrackedOrigin](unsafe_from_address=Int(world_addr))
        self._readers = Pointer(to=world[].readers).unsafe_bitcast[Atomic[UInt32]]()
        _ = self._readers[].fetch_add[ordering=Ordering.relaxed](1)
    @always_inline
    def __deinit__(deinit self):
        _ = self._readers[].fetch_sub[ordering=Ordering.relaxed](1)


struct ReadSlabIter[origin: ImmOrigin, *Ts: AccessMarker](Iterator, Movable):
    comptime Element = ReadSlab[Self.origin, *Self.Ts]
    var _cur: _QueryCursor[*Self.Ts]; var _reading: _Reading
    @always_inline
    def __init__(out self, var cur: _QueryCursor[*Self.Ts]): self._reading = _Reading(cur.world_addr); self._cur = cur^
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
    var _cur: _QueryCursor[*Self.Ts]; var _reading: _Reading
    @always_inline
    def __init__(out self, var cur: _QueryCursor[*Self.Ts]): self._reading = _Reading(cur.world_addr); self._cur = cur^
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
    var _cur: _QueryCursor[*Self.Ts]; var _slab: MutSlab[Self.origin, *Self.Ts]; var _last_slab: UInt64; var _reading: _Reading
    @always_inline
    def __init__(out self, var cur: _QueryCursor[*Self.Ts]):
        self._reading = _Reading(cur.world_addr); self._cur = cur^; self._slab = MutSlab[Self.origin, *Self.Ts](0, Array[UInt64, len(Self.Ts)](fill=0), 0, 0); self._last_slab = 0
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
        # The cursor pops tiles from a mask that `tile_bitmask_all(entity_count)` bounds.
        assume(UInt(t) < UInt(self._slab.tile_count()))
        return MutTile[Self.origin, *Self.Ts](self._slab, t, self._cur.row_end - self._cur.row_idx)


struct ReadTileIter[origin: ImmOrigin, *Ts: AccessMarker](Iterator, Movable):
    comptime Element = ReadTile[Self.origin, *Self.Ts]
    var _cur: _QueryCursor[*Self.Ts]; var _slab: ReadSlab[Self.origin, *Self.Ts]; var _last_slab: UInt64; var _reading: _Reading
    @always_inline
    def __init__(out self, var cur: _QueryCursor[*Self.Ts]):
        self._reading = _Reading(cur.world_addr); self._cur = cur^; self._slab = ReadSlab[Self.origin, *Self.Ts](0, Array[UInt64, len(Self.Ts)](fill=0), 0, 0); self._last_slab = 0
    @always_inline
    def __iter__(var self) -> Self: return self^
    @always_inline
    def __next__(mut self) raises StopIteration -> Self.Element:
        if not self._cur.next_tile(): raise StopIteration()
        if self._cur.cur_slab != self._last_slab:
            var bases = Array[UInt64, len(Self.Ts)](fill=0); self._cur.resolve(False, bases)
            self._slab = ReadSlab[Self.origin, *Self.Ts](self._cur.cur_slab, bases^, UInt32(self._cur.cur_count), UInt32(self._cur.cur_cap))
            self._last_slab = self._cur.cur_slab
        assume(UInt(self._cur.tile_idx) < UInt(self._slab.tile_count()))
        return ReadTile[Self.origin, *Self.Ts](self._slab, self._cur.tile_idx, self._cur.row_end - self._cur.row_idx)


struct MutRowIter[origin: MutOrigin, *Ts: AccessMarker](Iterator, Movable):
    comptime Element = MutRow[Self.origin, *Self.Ts]
    var _cur: _QueryCursor[*Self.Ts]; var _slab: MutSlab[Self.origin, *Self.Ts]; var _last_slab: UInt64; var _reading: _Reading
    @always_inline
    def __init__(out self, var cur: _QueryCursor[*Self.Ts]):
        self._reading = _Reading(cur.world_addr); self._cur = cur^; self._slab = MutSlab[Self.origin, *Self.Ts](0, Array[UInt64, len(Self.Ts)](fill=0), 0, 0); self._last_slab = 0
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
    var _cur: _QueryCursor[*Self.Ts]; var _slab: ReadSlab[Self.origin, *Self.Ts]; var _last_slab: UInt64; var _reading: _Reading
    @always_inline
    def __init__(out self, var cur: _QueryCursor[*Self.Ts]):
        self._reading = _Reading(cur.world_addr); self._cur = cur^; self._slab = ReadSlab[Self.origin, *Self.Ts](0, Array[UInt64, len(Self.Ts)](fill=0), 0, 0); self._last_slab = 0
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
