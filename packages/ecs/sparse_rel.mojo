from std.memory import OpaquePointer
from std.sys import size_of
from ecs.types import AllocPagesFn, FreePagesFn

# Relation policy flags (M:N pair graph semantics without archetype fragmentation)
comptime REL_FLAG_NONE: UInt32 = 0
comptime REL_FLAG_EXCLUSIVE: UInt32 = 1 << 0         # At most 1 target per (entity, rel)
comptime REL_FLAG_ON_DELETE_REMOVE: UInt32 = 1 << 1  # Remove dangling pairs when target despawns
comptime REL_FLAG_ON_DELETE_CASCADE: UInt32 = 1 << 2 # Recursively despawn sources when target despawns

comptime MAX_SPARSE_POOLS: Int = 32
comptime MAX_RELATION_TYPES: Int = 32
comptime INVALID_SPARSE_SLOT: Int32 = -1
comptime WILDCARD_TARGET: UInt64 = ~UInt64(0)


@fieldwise_init
struct SparsePoolHeader(TrivialRegisterPassable):
    """
    64-byte hybrid Non-fragmenting SparsePool descriptor:
    O(1) insert / remove / lookup / dense iteration with ZERO archetype splits.
    """
    var sparse_ptr: UInt64      # Int32[max_entities] -> dense index or -1
    var dense_ents_ptr: UInt64  # UInt64[capacity]    -> entity_id
    var dense_data_ptr: UInt64  # UInt8[capacity * elem_bytes] (64B aligned)
    var dense_epoch_ptr: UInt64 # UInt32[capacity]    -> per-entity changed epoch
    var sparse_bytes: UInt64
    var dense_bytes: UInt64
    var comp_id: UInt16
    var elem_bytes: UInt16
    var capacity: UInt32
    var count: UInt32
    var active: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)


@always_inline
def _round_4k(n: UInt64) -> UInt64:
    return (n + 4095) & ~UInt64(4095)


def sparse_pool_init(
    mut pool: SparsePoolHeader,
    alloc_fn: AllocPagesFn,
    free_fn: Optional[FreePagesFn],
    comp_id: UInt16,
    elem_bytes: Int,
    max_entities: Int,
    initial_dense_cap: Int = 1024,
) -> Bool:
    var eb = max(elem_bytes, 1)
    var cap = max(initial_dense_cap, 256)
    if cap > max_entities:
        cap = max_entities
    var sp_bytes = _round_4k(UInt64(max_entities * 4))
    var ent_bytes = UInt64(cap * 8)
    var ep_bytes = UInt64(cap * 4)
    var dat_bytes = UInt64(cap * eb)
    var total_dense = _round_4k(ent_bytes + ep_bytes + dat_bytes + 128)

    var sp_opt = alloc_fn(sp_bytes, 64)
    if not sp_opt:
        return False
    var dn_opt = alloc_fn(total_dense, 64)
    if not dn_opt:
        if free_fn:
            free_fn.value()(sp_opt.value(), sp_bytes)
        return False

    var sp_addr = UInt64(Int(sp_opt.value()))
    var dn_addr = UInt64(Int(dn_opt.value()))
    var sp = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(sp_addr))
    for i in range(max_entities):
        sp[unsafe_offset=i] = INVALID_SPARSE_SLOT

    var ep_off = (ent_bytes + 63) & ~UInt64(63)
    var dat_off = (ep_off + ep_bytes + 63) & ~UInt64(63)
    pool = SparsePoolHeader(
        sp_addr,
        dn_addr,
        dn_addr + dat_off,
        dn_addr + ep_off,
        sp_bytes,
        total_dense,
        comp_id,
        UInt16(eb),
        UInt32(cap),
        0,
        1,
    )
    return True


def sparse_pool_destroy(mut pool: SparsePoolHeader, free_fn: FreePagesFn):
    if pool.sparse_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(pool.sparse_ptr)), pool.sparse_bytes)
    if pool.dense_ents_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(pool.dense_ents_ptr)), pool.dense_bytes)
    pool = SparsePoolHeader.empty()


@always_inline
def _copy_bytes(dst: UInt64, src: UInt64, n: Int):
    var d = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(dst))
    var s = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(src))
    var i = 0
    while i + 8 <= n:
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(dst) + i)[] = (
            Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(src) + i)[]
        )
        i += 8
    while i + 4 <= n:
        Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(dst) + i)[] = (
            Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(src) + i)[]
        )
        i += 4
    while i < n:
        d[unsafe_offset=i] = s[unsafe_offset=i]
        i += 1


def _sparse_pool_grow(mut pool: SparsePoolHeader, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    var old_cap = Int(pool.capacity)
    var new_cap = old_cap * 2
    var eb = Int(pool.elem_bytes)
    var ent_bytes = UInt64(new_cap * 8)
    var ep_bytes = UInt64(new_cap * 4)
    var dat_bytes = UInt64(new_cap * eb)
    var total_dense = _round_4k(ent_bytes + ep_bytes + dat_bytes + 128)
    var dn_opt = alloc_fn(total_dense, 64)
    if not dn_opt:
        return False
    var new_base = UInt64(Int(dn_opt.value()))
    var new_ep_off = (ent_bytes + 63) & ~UInt64(63)
    var new_dat_off = (new_ep_off + ep_bytes + 63) & ~UInt64(63)
    var cnt = Int(pool.count)
    if cnt > 0:
        _copy_bytes(new_base, pool.dense_ents_ptr, cnt * 8)
        _copy_bytes(new_base + new_ep_off, pool.dense_epoch_ptr, cnt * 4)
        _copy_bytes(new_base + new_dat_off, pool.dense_data_ptr, cnt * eb)
    free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(pool.dense_ents_ptr)), pool.dense_bytes)
    pool.dense_ents_ptr = new_base
    pool.dense_epoch_ptr = new_base + new_ep_off
    pool.dense_data_ptr = new_base + new_dat_off
    pool.dense_bytes = total_dense
    pool.capacity = UInt32(new_cap)
    return True


def sparse_pool_set(
    mut pool: SparsePoolHeader,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    entity_id: UInt64,
    entity_idx: Int,
    data_addr: UInt64,
    epoch: UInt32,
) -> Bool:
    if pool.active == 0:
        return False
    var sp = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(pool.sparse_ptr))
    var slot = Int(sp[unsafe_offset=entity_idx])
    var eb = Int(pool.elem_bytes)
    if slot >= 0:
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(pool.dense_ents_ptr))[unsafe_offset=slot] = entity_id
        Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(pool.dense_epoch_ptr))[unsafe_offset=slot] = epoch
        if data_addr != 0:
            _copy_bytes(pool.dense_data_ptr + UInt64(slot * eb), data_addr, eb)
        return True
    if pool.count >= pool.capacity:
        if not _sparse_pool_grow(pool, alloc_fn, free_fn):
            return False
    slot = Int(pool.count)
    pool.count = UInt32(slot + 1)
    sp[unsafe_offset=entity_idx] = Int32(slot)
    Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(pool.dense_ents_ptr))[unsafe_offset=slot] = entity_id
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(pool.dense_epoch_ptr))[unsafe_offset=slot] = epoch
    if data_addr != 0:
        _copy_bytes(pool.dense_data_ptr + UInt64(slot * eb), data_addr, eb)
    return True


@always_inline
def sparse_pool_get(pool: SparsePoolHeader, entity_idx: Int) -> UInt64:
    """O(1) lookup returning direct pointer to dense element payload, or 0 if absent."""
    if pool.active == 0:
        return 0
    var slot = Int(Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(pool.sparse_ptr))[unsafe_offset=entity_idx])
    if slot < 0:
        return 0
    return pool.dense_data_ptr + UInt64(slot * Int(pool.elem_bytes))


def sparse_pool_remove(mut pool: SparsePoolHeader, entity_idx: Int) -> Bool:
    if pool.active == 0:
        return False
    var sp = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(pool.sparse_ptr))
    var slot = Int(sp[unsafe_offset=entity_idx])
    if slot < 0:
        return False
    var last = Int(pool.count) - 1
    var eb = Int(pool.elem_bytes)
    var ents = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(pool.dense_ents_ptr))
    var eps = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(pool.dense_epoch_ptr))
    if slot != last:
        var moved_eid = ents[unsafe_offset=last]
        var moved_idx = Int(moved_eid & 0xFFFFFFFF)
        ents[unsafe_offset=slot] = moved_eid
        eps[unsafe_offset=slot] = eps[unsafe_offset=last]
        _copy_bytes(
            pool.dense_data_ptr + UInt64(slot * eb),
            pool.dense_data_ptr + UInt64(last * eb),
            eb,
        )
        sp[unsafe_offset=moved_idx] = Int32(slot)
    sp[unsafe_offset=entity_idx] = INVALID_SPARSE_SLOT
    pool.count = UInt32(last)
    return True


# =========================================================================
# First-Class M:N Entity Relationship Store (Zero Archetype Fragmentation)
# =========================================================================
@fieldwise_init
struct RelationEdge(TrivialRegisterPassable):
    """40-byte doubly-indexed relationship edge linking (source, rel, target).

    - O(1) source adjacency traversal: (Entity, Rel, *)
    - O(1) target reverse traversal:   (*, Rel, Target) & O(deg) OnDelete cleanup/cascade
    - O(1) add/remove via intrusive slot freelist (zero per-edge malloc)
    """
    var source_entity: UInt64
    var target_entity: UInt64
    var rel_id: UInt32
    var payload_u32: UInt32
    var next_src_edge: Int32
    var prev_src_edge: Int32
    var next_tgt_edge: Int32
    var prev_tgt_edge: Int32
    var alive: UInt32
    var pad0: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, -1, -1, -1, -1, 0, 0)


@fieldwise_init
struct RelationTypeDesc(TrivialRegisterPassable):
    var name_hash: UInt64
    var flags: UInt32
    var rel_id: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0)


@fieldwise_init
struct RelationStore(TrivialRegisterPassable):
    """PAL-backed M:N entity pair graph supporting exclusive, wildcard, and OnDelete policies."""
    var edges_ptr: UInt64       # RelationEdge[edge_cap]
    var src_head_ptr: UInt64    # Int32[max_entities] -> head edge index outgoing from entity
    var tgt_head_ptr: UInt64    # Int32[max_entities] -> head edge index incoming to target
    var types_ptr: UInt64       # RelationTypeDesc[MAX_RELATION_TYPES]
    var worklist_ptr: UInt64    # UInt64[2 * max_entities] -> BFS/cascade scratch queue
    var edges_bytes: UInt64
    var heads_bytes: UInt64
    var edge_cap: UInt32
    var edge_used: UInt32       # High-water mark
    var active_edge_count: UInt32
    var free_edge_head: Int32   # Intrusive freelist via next_src_edge
    var type_count: UInt32
    var max_entities: UInt32
    var worklist_base: UInt32   # First worklist entry that a nested walk may use

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, 0, 0, 0, 0, 0, 0, -1, 0, 0, 0)


def relation_store_init(
    mut store: RelationStore,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    max_entities: Int,
    edge_cap: Int = 32768,
) -> Bool:
    var e_bytes = _round_4k(UInt64(edge_cap * size_of[RelationEdge]()))
    var t_off = (UInt64(max_entities * 8) + 63) & ~UInt64(63)
    var w_off = (t_off + UInt64(MAX_RELATION_TYPES * size_of[RelationTypeDesc]()) + 63) & ~UInt64(63)
    var h_bytes = _round_4k(w_off + UInt64(max_entities * 16))
    var ep = alloc_fn(e_bytes, 64)
    if not ep:
        return False
    var hp = alloc_fn(h_bytes, 64)
    if not hp:
        free_fn(ep.value(), e_bytes)
        return False

    var e_addr = UInt64(Int(ep.value()))
    var h_addr = UInt64(Int(hp.value()))
    var src_h = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(h_addr))
    var tgt_h = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(h_addr) + max_entities * 4)
    for i in range(max_entities):
        src_h[unsafe_offset=i] = -1
        tgt_h[unsafe_offset=i] = -1
    store = RelationStore(
        e_addr,
        h_addr,
        h_addr + UInt64(max_entities * 4),
        h_addr + t_off,
        h_addr + w_off,
        e_bytes,
        h_bytes,
        UInt32(edge_cap),
        0,
        0,
        -1,
        0,
        UInt32(max_entities),
        0,
    )
    return True


def relation_store_ensure_edge_cap(
    mut store: RelationStore,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
) -> Bool:
    """Dynamically doubles RelationEdge capacity when freelist is empty and high-water mark hits cap."""
    if store.edges_ptr == 0:
        return False
    if store.free_edge_head >= 0 or store.edge_used < store.edge_cap:
        return True
    var new_cap = Int(store.edge_cap) * 2
    var new_bytes = _round_4k(UInt64(new_cap * size_of[RelationEdge]()))
    var np = alloc_fn(new_bytes, 64)
    if not np:
        return False
    var new_addr = UInt64(Int(np.value()))
    _copy_bytes(new_addr, store.edges_ptr, Int(store.edge_used) * size_of[RelationEdge]())
    free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(store.edges_ptr)), store.edges_bytes)
    store.edges_ptr = new_addr
    store.edges_bytes = new_bytes
    store.edge_cap = UInt32(new_cap)
    return True


def relation_store_destroy(mut store: RelationStore, free_fn: FreePagesFn):
    if store.edges_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(store.edges_ptr)), store.edges_bytes)
    if store.src_head_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(store.src_head_ptr)), store.heads_bytes)
    store = RelationStore.empty()


def relation_register_type(mut store: RelationStore, name_hash: UInt64, flags: UInt32) -> UInt32:
    var n = Int(store.type_count)
    if n >= MAX_RELATION_TYPES or store.types_ptr == 0:
        return 0
    var rid = UInt32(n + 1)
    var tp = Pointer[RelationTypeDesc, MutUntrackedOrigin](unsafe_from_address=Int(store.types_ptr))
    tp[unsafe_offset=n] = RelationTypeDesc(name_hash, flags, rid)
    store.type_count = UInt32(n + 1)
    return rid


@always_inline
def relation_type_flags(store: RelationStore, rel_id: UInt32) -> UInt32:
    var idx = Int(rel_id) - 1
    if idx < 0 or idx >= Int(store.type_count) or store.types_ptr == 0:
        return REL_FLAG_ON_DELETE_REMOVE
    return Pointer[RelationTypeDesc, MutUntrackedOrigin](unsafe_from_address=Int(store.types_ptr))[unsafe_offset=idx].flags


def relation_unlink_edge(mut store: RelationStore, edge_idx: Int):
    var edges = Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(store.edges_ptr))
    var e = edges[unsafe_offset=edge_idx]
    if e.alive == 0:
        return
    var s_idx = Int(e.source_entity & 0xFFFFFFFF)
    var t_idx = Int(e.target_entity & 0xFFFFFFFF)
    var src_heads = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(store.src_head_ptr))
    var tgt_heads = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(store.tgt_head_ptr))

    # Unlink from source list
    if e.prev_src_edge >= 0:
        var pe = edges[unsafe_offset=Int(e.prev_src_edge)]
        pe.next_src_edge = e.next_src_edge
        edges[unsafe_offset=Int(e.prev_src_edge)] = pe
    else:
        src_heads[unsafe_offset=s_idx] = e.next_src_edge
    if e.next_src_edge >= 0:
        var ne = edges[unsafe_offset=Int(e.next_src_edge)]
        ne.prev_src_edge = e.prev_src_edge
        edges[unsafe_offset=Int(e.next_src_edge)] = ne

    # Unlink from target list
    if e.prev_tgt_edge >= 0:
        var pt = edges[unsafe_offset=Int(e.prev_tgt_edge)]
        pt.next_tgt_edge = e.next_tgt_edge
        edges[unsafe_offset=Int(e.prev_tgt_edge)] = pt
    else:
        tgt_heads[unsafe_offset=t_idx] = e.next_tgt_edge
    if e.next_tgt_edge >= 0:
        var nt = edges[unsafe_offset=Int(e.next_tgt_edge)]
        nt.prev_tgt_edge = e.prev_tgt_edge
        edges[unsafe_offset=Int(e.next_tgt_edge)] = nt

    e.alive = 0
    e.next_src_edge = store.free_edge_head
    edges[unsafe_offset=edge_idx] = e
    store.free_edge_head = Int32(edge_idx)
    if store.active_edge_count > 0:
        store.active_edge_count -= 1


@always_inline
def relation_add_pair(
    mut store: RelationStore,
    source_entity: UInt64,
    rel_id: UInt32,
    target_entity: UInt64,
    payload_u32: UInt32 = 0,
) -> Bool:
    if store.edges_ptr == 0:
        return False
    var s_idx = Int(source_entity & 0xFFFFFFFF)
    var t_idx = Int(target_entity & 0xFFFFFFFF)
    if s_idx <= 0 or s_idx >= Int(store.max_entities) or t_idx <= 0 or t_idx >= Int(store.max_entities):
        return False
    var edges = Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(store.edges_ptr))
    var src_heads = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(store.src_head_ptr))
    var tgt_heads = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(store.tgt_head_ptr))
    var exclusive = (relation_type_flags(store, rel_id) & REL_FLAG_EXCLUSIVE) != 0

    # Check duplicate or replace exclusive pair
    var cur = Int(src_heads[unsafe_offset=s_idx])
    while cur >= 0:
        var ce = edges[unsafe_offset=cur]
        var nxt = Int(ce.next_src_edge)
        if ce.rel_id == rel_id:
            if ce.target_entity == target_entity:
                ce.payload_u32 = payload_u32
                edges[unsafe_offset=cur] = ce
                return True
            if exclusive:
                relation_unlink_edge(store, cur)
        cur = nxt

    var slot: Int
    if store.free_edge_head >= 0:
        slot = Int(store.free_edge_head)
        store.free_edge_head = edges[unsafe_offset=slot].next_src_edge
    else:
        if store.edge_used >= store.edge_cap:
            return False
        slot = Int(store.edge_used)
        store.edge_used += 1

    var old_sh = src_heads[unsafe_offset=s_idx]
    var old_th = tgt_heads[unsafe_offset=t_idx]
    edges[unsafe_offset=slot] = RelationEdge(
        source_entity, target_entity, rel_id, payload_u32,
        old_sh, -1, old_th, -1, 1, 0,
    )
    if old_sh >= 0:
        var osh = edges[unsafe_offset=Int(old_sh)]
        osh.prev_src_edge = Int32(slot)
        edges[unsafe_offset=Int(old_sh)] = osh
    src_heads[unsafe_offset=s_idx] = Int32(slot)

    if old_th >= 0:
        var oth = edges[unsafe_offset=Int(old_th)]
        oth.prev_tgt_edge = Int32(slot)
        edges[unsafe_offset=Int(old_th)] = oth
    tgt_heads[unsafe_offset=t_idx] = Int32(slot)

    store.active_edge_count += 1
    return True


def relation_remove_pair(
    mut store: RelationStore,
    source_entity: UInt64,
    rel_id: UInt32,
    target_entity: UInt64,
) -> Bool:
    if store.edges_ptr == 0:
        return False
    var s_idx = Int(source_entity & 0xFFFFFFFF)
    if s_idx <= 0 or s_idx >= Int(store.max_entities):
        return False
    var edges = Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(store.edges_ptr))
    var cur = Int(Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(store.src_head_ptr))[unsafe_offset=s_idx])
    while cur >= 0:
        var ce = edges[unsafe_offset=cur]
        var nxt = Int(ce.next_src_edge)
        if ce.rel_id == rel_id and (target_entity == WILDCARD_TARGET or ce.target_entity == target_entity):
            relation_unlink_edge(store, cur)
            if target_entity != WILDCARD_TARGET:
                return True
        cur = nxt
    return target_entity == WILDCARD_TARGET


@always_inline
def relation_has_pair(
    store: RelationStore,
    source_entity: UInt64,
    rel_id: UInt32,
    target_entity: UInt64,
) -> Bool:
    """O(deg_out) pair lookup supporting exact target or WILDCARD_TARGET."""
    if store.edges_ptr == 0:
        return False
    var s_idx = Int(source_entity & 0xFFFFFFFF)
    if s_idx <= 0 or s_idx >= Int(store.max_entities):
        return False
    var edges = Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(store.edges_ptr))
    var cur = Int(Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(store.src_head_ptr))[unsafe_offset=s_idx])
    while cur >= 0:
        var ce = edges[unsafe_offset=cur]
        if ce.rel_id == rel_id and (target_entity == WILDCARD_TARGET or ce.target_entity == target_entity):
            return True
        cur = Int(ce.next_src_edge)
    return False


def relation_collect_targets(
    store: RelationStore,
    source_entity: UInt64,
    rel_id: UInt32,
    out_targets: Pointer[UInt64, MutUntrackedOrigin],
    max_out: Int,
) -> Int:
    """Wildcard query (source_entity, rel_id, *) -> returns count of matching targets."""
    if store.edges_ptr == 0:
        return 0
    var s_idx = Int(source_entity & 0xFFFFFFFF)
    if s_idx <= 0 or s_idx >= Int(store.max_entities):
        return 0
    var edges = Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(store.edges_ptr))
    var cur = Int(Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(store.src_head_ptr))[unsafe_offset=s_idx])
    var cnt = 0
    while cur >= 0 and cnt < max_out:
        var ce = edges[unsafe_offset=cur]
        if rel_id == 0 or ce.rel_id == rel_id:
            out_targets[unsafe_offset=cnt] = ce.target_entity
            cnt += 1
        cur = Int(ce.next_src_edge)
    return cnt


def relation_collect_sources(
    store: RelationStore,
    rel_id: UInt32,
    target_entity: UInt64,
    out_sources: Pointer[UInt64, MutUntrackedOrigin],
    max_out: Int,
) -> Int:
    """Reverse wildcard query (*, rel_id, target_entity) -> returns count of matching sources."""
    if store.edges_ptr == 0:
        return 0
    var t_idx = Int(target_entity & 0xFFFFFFFF)
    if t_idx <= 0 or t_idx >= Int(store.max_entities):
        return 0
    var edges = Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(store.edges_ptr))
    var cur = Int(Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(store.tgt_head_ptr))[unsafe_offset=t_idx])
    var cnt = 0
    while cur >= 0 and cnt < max_out:
        var ce = edges[unsafe_offset=cur]
        if rel_id == 0 or ce.rel_id == rel_id:
            out_sources[unsafe_offset=cnt] = ce.source_entity
            cnt += 1
        cur = Int(ce.next_tgt_edge)
    return cnt


def relation_on_entity_despawn(
    mut store: RelationStore,
    entity_id: UInt64,
    out_cascade: Pointer[UInt64, MutUntrackedOrigin],
    max_cascade: Int,
) -> Int:
    """
    Cleans up all outgoing & incoming pairs for entity_id in O(deg) and collects
    entities whose incoming relation specifies REL_FLAG_ON_DELETE_CASCADE.
    """
    if store.edges_ptr == 0:
        return 0
    var idx = Int(entity_id & 0xFFFFFFFF)
    if idx <= 0 or idx >= Int(store.max_entities):
        return 0
    var edges = Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(store.edges_ptr))
    var src_heads = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(store.src_head_ptr))
    var tgt_heads = Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(store.tgt_head_ptr))

    # Remove all outgoing edges
    var cur = Int(src_heads[unsafe_offset=idx])
    while cur >= 0:
        var nxt = Int(edges[unsafe_offset=cur].next_src_edge)
        relation_unlink_edge(store, cur)
        cur = nxt

    # Remove all incoming edges and record OnDeleteTarget cascade victims
    var cascade_cnt = 0
    cur = Int(tgt_heads[unsafe_offset=idx])
    while cur >= 0:
        var ce = edges[unsafe_offset=cur]
        var nxt = Int(ce.next_tgt_edge)
        var fl = relation_type_flags(store, ce.rel_id)
        if (fl & REL_FLAG_ON_DELETE_CASCADE) != 0 and cascade_cnt < max_cascade:
            out_cascade[unsafe_offset=cascade_cnt] = ce.source_entity
            cascade_cnt += 1
        relation_unlink_edge(store, cur)
        cur = nxt
    return cascade_cnt


def verify_sparse_rel_layouts():
    comptime assert size_of[SparsePoolHeader]() == 64, "SparsePoolHeader must be 64 bytes"
    comptime assert size_of[RelationEdge]() == 48, "RelationEdge must be 48 bytes"
    comptime assert size_of[RelationTypeDesc]() == 16, "RelationTypeDesc must be 16 bytes"
