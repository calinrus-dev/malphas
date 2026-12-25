"""Self-contained query cursor: archetype matches, per-marker slots and slab, tile and row stepping.

A cursor copies the match set and slot table it needs, so an iterator stays valid after its `Query` is gone.
"""

from std.sys import size_of
from std.sys.intrinsics import likely
from math.vec import TILE_WIDTH
from ecs.access import (
    ACCESS_CHANGED, ACCESS_MUT, ACCESS_OPT_READ, ACCESS_READ, ACCESS_WITH, ACCESS_WITHOUT, AccessMarker,
)
from ecs.archetype import Archetype, MAX_ARCHETYPES
from ecs.handle import is_sparse_type
from ecs.planar_views import slab_prefetch_planar_rw
from ecs.slab import (
    COLD_UNWRITTEN, blob_slot_span_bytes, cold_slab_col_addr, pop_next_dirty_tile, slab_blob_section_base, slab_col_entity_ids,
    slab_header, slab_mark_cold_all_epochs, slab_mark_cold_row_epoch, tile_bitmask_all,
)
from ecs.slab_ops import slab_slot_changed_mask, slab_slot_mark_all, slab_slot_mark_row
from ecs.types import AllocPagesFn
from ecs.world_chunk import _ensure_cold_slab
from ecs.world_core import EcsWorld
from ecs.world_storage import ecs_get_sparse_component


@always_inline
def _arch_slab_at(arch: Archetype, slab_idx: Int) -> UInt64:
    if slab_idx == 0:
        return arch.head_slab_ptr
    if arch.slab_ptrs_ptr != 0:
        return Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))[unsafe_offset=slab_idx]
    var cur = arch.head_slab_ptr
    for _ in range(slab_idx):
        if cur == 0:
            return 0
        cur = slab_header(cur)[].next_slab_ptr
    return cur


@always_inline
def _first_marker_kind[kind: UInt8, *Ts: AccessMarker]() -> Int:
    comptime for i in range(len(Ts)):
        comptime if Ts[i].ACCESS_KIND == kind:
            return i
    return -1


@always_inline
def _resolve_arch_slots[*Ts: AccessMarker](
    arch_p: Pointer[Archetype, ImmAnyOrigin], comp_ids: Array[Int16, len(Ts)]
) -> Array[Int8, len(Ts)]:
    """Encodes per-marker slots once per archetype: >=0 hot blob/planar, <=-2 cold -(c+2), -1 absent."""
    var slots = Array[Int8, len(Ts)](fill=-1)
    comptime for i in range(len(Ts)):
        comptime k = Ts[i].ACCESS_KIND
        comptime if k == ACCESS_READ or k == ACCESS_MUT or k == ACCESS_OPT_READ or k == ACCESS_CHANGED:
            var cid = Int(comp_ids[i])
            if cid >= 0:
                var bs = arch_p[].find_blob_slot(UInt8(cid))
                if bs >= 0:
                    slots[i] = Int8(bs)
                else:
                    var cs = arch_p[].find_cold_slot(UInt8(cid))
                    if cs >= 0:
                        slots[i] = Int8(-(cs + 2))
    return slots^


@always_inline
def _resolve_slab_from_slots[*Ts: AccessMarker](
    mut world: EcsWorld, alloc_fn: AllocPagesFn, arch_p: Pointer[Archetype, ImmAnyOrigin],
    s_addr: UInt64, slots: Array[Int8, len(Ts)], ensure_cold: Bool,
    mut out_bases: Array[UInt64, len(Ts)],
):
    var hdr_p = slab_header(s_addr); var cap = Int(hdr_p[].entity_capacity)
    var blob_base = slab_blob_section_base(s_addr, hdr_p[])
    comptime for i in range(len(Ts)):
        comptime k = Ts[i].ACCESS_KIND
        comptime if k == ACCESS_READ or k == ACCESS_MUT or k == ACCESS_OPT_READ:
            var sl = Int(slots[i])
            if sl == 0:
                out_bases[i] = UInt64(blob_base)
            elif sl > 0:
                var off = blob_base
                for b in range(sl):
                    off += blob_slot_span_bytes(cap, b, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask)
                out_bases[i] = UInt64(off)
            elif sl <= -2:
                var cslot = -(sl + 2)
                if hdr_p[].cold_slab_ptr == 0 and ensure_cold and k == ACCESS_MUT:
                    _ = _ensure_cold_slab(world, alloc_fn, s_addr, Pointer[Archetype, MutUntrackedOrigin](unsafe_from_address=Int(arch_p)))
                var cp = hdr_p[].cold_slab_ptr
                out_bases[i] = cold_slab_col_addr(cp, cap, cslot, arch_p[].cold_blob_elem_sizes) if cp != 0 else COLD_UNWRITTEN
            else:
                out_bases[i] = 0


@always_inline
def _prefetch_next_slab[*Ts: AccessMarker](s_addr: UInt64, nxt_addr: UInt64, bases: Array[UInt64, len(Ts)]):
    if nxt_addr == 0:
        return
    comptime wi = _first_marker_kind[ACCESS_MUT, *Ts]()
    comptime ri = _first_marker_kind[ACCESS_READ, *Ts]()
    var w_off = -1; var r_off = -1
    comptime if wi >= 0:
        if bases[wi] > s_addr:
            w_off = Int(bases[wi] - s_addr)
    comptime if ri >= 0:
        if bases[ri] > s_addr:
            r_off = Int(bases[ri] - s_addr)
    slab_prefetch_planar_rw(nxt_addr, w_off, r_off)


@always_inline
def _mark_mut_from_slots[*Ts: AccessMarker](
    s_addr: UInt64, slots: Array[Int8, len(Ts)], n_ent: Int, epoch: UInt32
):
    var touched_cold = False
    comptime for i in range(len(Ts)):
        comptime if Ts[i].ACCESS_KIND == ACCESS_MUT:
            var sl = Int(slots[i])
            if sl >= 0:
                slab_slot_mark_all(s_addr, sl, n_ent, epoch)
            elif sl <= -2:
                touched_cold = True
    if touched_cold:
        slab_mark_cold_all_epochs(s_addr, n_ent, epoch)


@always_inline
def _mark_mut_tile_from_slots[*Ts: AccessMarker](
    s_addr: UInt64, slots: Array[Int8, len(Ts)], tile: Int, epoch: UInt32
):
    var row = tile * TILE_WIDTH
    comptime for i in range(len(Ts)):
        comptime if Ts[i].ACCESS_KIND == ACCESS_MUT:
            var sl = Int(slots[i])
            if sl >= 0:
                slab_slot_mark_row(s_addr, sl, row, epoch)
            elif sl <= -2:
                slab_mark_cold_row_epoch(s_addr, row, epoch)


comptime _Q_CACHE_ARCHS: Int = 64
# A cursor owns its match set and slots, because the Query may be destroyed before the loop ends. Both are vectors:
# a run-time index into an array field would keep every other cursor field in memory during the loop.
comptime _Q_MATCH_WORDS: Int = MAX_ARCHETYPES // 64


@always_inline
def _has_sparse_filter[*Ts: AccessMarker]() -> Bool:
    """True if a marker other than `Opt` targets a sparse component: only the row tier can test pool membership."""
    comptime for i in range(len(Ts)):
        comptime k = Ts[i].ACCESS_KIND
        comptime if (k == ACCESS_READ or k == ACCESS_MUT or k == ACCESS_WITH or k == ACCESS_WITHOUT):
            comptime if is_sparse_type[Ts[i].Target]():
                return True
    return False


@always_inline
def _has_change_column[M: AccessMarker]() -> Bool:
    """False for tags, the built-in Prefab (5) and Disabled (6) included: no column records when they were added."""
    comptime if M.BUILTIN_CID >= 0:
        return M.BUILTIN_CID != 5 and M.BUILTIN_CID != 6
    else:
        return size_of[M.Target]() > 0


@always_inline
def _changed_tiles[*Ts: AccessMarker](
    s_addr: UInt64, slots: Array[Int8, len(Ts)], since_epoch: UInt32
) -> UInt64:
    """Tiles written since `since_epoch` for every `Changed` marker. Cold writes are tracked per slab."""
    ref h = slab_header(s_addr)[]
    var mask = tile_bitmask_all(Int(h.entity_count))
    comptime for i in range(len(Ts)):
        comptime if Ts[i].ACCESS_KIND == ACCESS_CHANGED:
            var sl = Int(slots[i])
            if sl <= -2:
                if h.cold_max_epoch <= since_epoch:
                    return 0
            else:
                # Built-in columns have no slot of their own and share the stamps of slot 0.
                mask &= slab_slot_changed_mask(s_addr, h, max(sl, 0), since_epoch)
    return mask


@always_inline
def _reads_column[M: AccessMarker]() -> Bool:
    return M.ACCESS_KIND == ACCESS_READ or M.ACCESS_KIND == ACCESS_MUT or M.ACCESS_KIND == ACCESS_OPT_READ


@no_inline
def _resolve_uncached_slots[*Ts: AccessMarker](
    arch_p: Pointer[Archetype, ImmAnyOrigin], comp_ids: Array[Int16, len(Ts)]
) -> Array[Int8, len(Ts)]:
    """Out of line: only queries that match more than `_Q_CACHE_ARCHS` archetypes get here."""
    return _resolve_arch_slots[*Ts](arch_p, comp_ids)


struct _QueryCursor[*Ts: AccessMarker](Copyable, Movable):
    # Read-only queries keep the plain slot walk: the extra state spilled registers in the caller's own loops.
    comptime SHARES_OFFSETS = _first_marker_kind[ACCESS_MUT, *Self.Ts]() >= 0 or _first_marker_kind[ACCESS_CHANGED, *Self.Ts]() >= 0
    var world_addr: UInt64
    var matches: SIMD[DType.uint64, _Q_MATCH_WORDS]; var match_count: Int; var slots_cache: Array[SIMD[DType.int8, _Q_CACHE_ARCHS], max(len(Self.Ts), 1)]
    var bits: UInt64; var word: Int; var m_idx: Int; var s_idx: Int; var s_count: Int; var cur_arch_idx: Int
    var cur_slab: UInt64; var nxt_slab: UInt64; var cur_count: Int; var cur_cap: Int
    var tile_mask: UInt64; var tile_idx: Int; var row_idx: Int; var row_end: Int
    var since_epoch: UInt32; var cur_epoch: UInt32
    var comp_ids: Array[Int16, len(Self.Ts)]; var cur_slots: Array[Int8, len(Self.Ts)]; var alloc: AllocPagesFn
    var col_offs: Array[UInt64, len(Self.Ts)]; var offs_cap: Int  # Hot column offsets of this archetype at capacity `offs_cap`

    @always_inline
    def __init__(
        out self, world_addr: UInt64, matches: SIMD[DType.uint64, _Q_MATCH_WORDS], match_count: Int,
        slots_cache: Array[SIMD[DType.int8, _Q_CACHE_ARCHS], max(len(Self.Ts), 1)],
        comp_ids: Array[Int16, len(Self.Ts)], alloc: AllocPagesFn, since_epoch: UInt32, cur_epoch: UInt32,
    ):
        self.world_addr = world_addr; self.matches = matches; self.match_count = match_count; self.slots_cache = slots_cache.copy()
        self.bits = matches[0]; self.word = 0; self.m_idx = 0; self.s_idx = 0; self.s_count = 0; self.cur_arch_idx = -1
        self.cur_slab = 0; self.nxt_slab = 0; self.cur_count = 0; self.cur_cap = 0
        self.tile_mask = 0; self.tile_idx = 0; self.row_idx = 0; self.row_end = 0
        self.since_epoch = since_epoch; self.cur_epoch = cur_epoch
        self.comp_ids = comp_ids.copy(); self.cur_slots = Array[Int8, len(Self.Ts)](fill=-1); self.alloc = alloc
        self.col_offs = Array[UInt64, len(Self.Ts)](fill=0); self.offs_cap = 0

    @always_inline
    def arch_ptr(self) -> Pointer[Archetype, ImmAnyOrigin]:
        var wp = Pointer[EcsWorld, ImmAnyOrigin](unsafe_from_address=Int(self.world_addr))
        return Pointer[Archetype, ImmAnyOrigin](unsafe_from_address=Int(wp[].archetypes()) + self.cur_arch_idx * size_of[Archetype]())

    @always_inline
    def next_arch(mut self) -> Bool:
        """Steps to the next matching archetype in creation order."""
        comptime N = len(Self.Ts)
        if self.m_idx == self.match_count:
            return False
        while self.bits == 0:
            self.word += 1
            self.bits = self.matches[self.word]
        self.cur_arch_idx = self.word * 64 + pop_next_dirty_tile(self.bits)
        var ap = self.arch_ptr()
        self.s_idx = 0; self.s_count = Int(ap[].slab_count); self.offs_cap = 0
        if likely(self.m_idx < _Q_CACHE_ARCHS):
            comptime for i in range(N): self.cur_slots[i] = self.slots_cache[i][self.m_idx]
        else:
            comptime if Self.SHARES_OFFSETS: self.cur_slots = _resolve_uncached_slots[*Self.Ts](ap, self.comp_ids)
            else: self.cur_slots = _resolve_arch_slots[*Self.Ts](ap, self.comp_ids)
        self.m_idx += 1
        return True

    @always_inline
    def next_slab(mut self) -> Bool:
        while True:
            while self.s_idx >= self.s_count:
                if not self.next_arch(): return False
            var ap = self.arch_ptr()
            var s_addr = _arch_slab_at(ap[], self.s_idx)
            var nxt_addr = _arch_slab_at(ap[], self.s_idx + 1) if (self.s_idx + 1 < self.s_count) else UInt64(0)
            self.s_idx += 1
            if s_addr == 0: continue
            var hp = slab_header(s_addr); var cnt = Int(hp[].entity_count)
            if cnt == 0: continue
            comptime if _first_marker_kind[ACCESS_CHANGED, *Self.Ts]() >= 0:
                self.tile_mask = _changed_tiles[*Self.Ts](s_addr, self.cur_slots, self.since_epoch)
                if self.tile_mask == 0: continue
            else:
                self.tile_mask = tile_bitmask_all(cnt)
            self.cur_slab = s_addr; self.nxt_slab = nxt_addr; self.cur_count = cnt; self.cur_cap = Int(hp[].entity_capacity)
            self.row_idx = 0; self.row_end = 0
            return True

    @always_inline
    def next_tile(mut self) -> Bool:
        while self.tile_mask == 0:
            if not self.next_slab(): return False
        self.tile_idx = pop_next_dirty_tile(self.tile_mask)
        self.row_idx = self.tile_idx * TILE_WIDTH; self.row_end = min(self.row_idx + TILE_WIDTH, self.cur_count)
        return True

    @always_inline
    def row_in_pools(self, row: Int) -> Bool:
        """Sparse components do not split archetypes, so their markers filter row by row."""
        comptime for i in range(len(Self.Ts)):
            comptime k = Self.Ts[i].ACCESS_KIND
            comptime if k == ACCESS_READ or k == ACCESS_MUT or k == ACCESS_WITH or k == ACCESS_WITHOUT:
                comptime if is_sparse_type[Self.Ts[i].Target]():
                    var wp = Pointer[EcsWorld, ImmAnyOrigin](unsafe_from_address=Int(self.world_addr))
                    var eid = slab_col_entity_ids(self.cur_slab)[unsafe_offset=row]
                    if (ecs_get_sparse_component(wp[], eid, Int(self.comp_ids[i])) != 0) == (k == ACCESS_WITHOUT):
                        return False
        return True

    @always_inline
    def resolve(mut self, ensure_cold: Bool, mut bases: Array[UInt64, len(Self.Ts)]):
        """Slabs of one archetype with equal capacity share hot column offsets, so only the first one walks the slots."""
        if Self.SHARES_OFFSETS and self.cur_cap == self.offs_cap:
            comptime for i in range(len(Self.Ts)):
                comptime if _reads_column[Self.Ts[i]](): bases[i] = self.cur_slab + self.col_offs[i]
        else:
            var wp = Pointer[EcsWorld, MutAnyOrigin](unsafe_from_address=Int(self.world_addr))
            _resolve_slab_from_slots[*Self.Ts](wp[], self.alloc, self.arch_ptr(), self.cur_slab, self.cur_slots, ensure_cold, bases)
            comptime if Self.SHARES_OFFSETS:
                var all_hot = True
                comptime for i in range(len(Self.Ts)):
                    comptime if _reads_column[Self.Ts[i]]():
                        self.col_offs[i] = bases[i] - self.cur_slab
                        all_hot = all_hot and self.cur_slots[i] >= 0
                self.offs_cap = self.cur_cap if all_hot else 0
        _prefetch_next_slab[*Self.Ts](self.cur_slab, self.nxt_slab, bases)
