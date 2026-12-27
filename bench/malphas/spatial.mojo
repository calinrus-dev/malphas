"""PAL-backed 3D uniform spatial hash broadphase and W=8 SIMD AABB/sphere queries."""

from std.bit import count_trailing_zeros
from std.memory import OpaquePointer, pack_bits
from std.sys import size_of
from math.vec import TILE_WIDTH, TileF32
from physics.types import PhysicsAllocFn, PhysicsFreeFn, _f32_finite

comptime INVALID_SPATIAL_SLOT: UInt32 = 0xFFFFFFFF
comptime SPATIAL_NODE_NULL: Int32 = -1
comptime SPATIAL_ID_EMPTY: Int32 = -1
comptime SPATIAL_MAX_CELLS_PER_ENT: Int64 = 64
comptime AABB32_FLAG_ALIVE: UInt32 = 1

# A bucket is one cache line: the slots of its oldest entries, oldest first, their number, and the head and
# tail of the overflow list. That list holds newer entries, and only while the inline slots are full.
comptime BUCKET_WORDS: Int = 16
comptime Bucket = SIMD[DType.uint32, BUCKET_WORDS]
comptime BUCKET_SLOTS: Int = 13
comptime BUCKET_COUNT: Int = 13
comptime BUCKET_HEAD: Int = 14
comptime BUCKET_TAIL: Int = 15
comptime BucketPtr = Pointer[UInt32, MutUntrackedOrigin]
comptime CELL_IN_OVERFLOW: UInt32 = 1 << 31  # Set in the bucket index of a node
comptime QUERY_CELLS: Int = 16  # Cells whose entries a query tests together

comptime Float4 = SIMD[DType.float32, 4]
comptime CellBox = SIMD[DType.int32, TILE_WIDTH]  # First cell along x, y and z, last cell, two unused lanes


@always_inline
def _align64(n: UInt64) -> UInt64:
    return (n + 63) & ~UInt64(63)


@always_inline
def _round_4k(n: UInt64) -> UInt64:
    return (n + 4095) & ~UInt64(4095)


@always_inline
def _next_pow2(v: Int) -> Int:
    var p = 16
    while p < v:
        p <<= 1
    return p


@always_inline
def _cells_of(box: Aabb32, inv: Float32) -> CellBox:
    var v = TileF32(box.min_x, box.min_y, box.min_z, box.max_x, box.max_y, box.max_z, 0.0, 0.0) * inv
    v = min(max(v, TileF32(-2147483648.0)), TileF32(2147483520.0))  # A cast from outside Int32 is undefined
    var i = v.cast[DType.int32]()
    return i - i.cast[DType.float32]().gt(v).cast[DType.int32]()


@always_inline
def _cell_count(cells: CellBox, limit: Int64) -> Int64:
    """Number of cells, or `limit` + 1 if there are more."""
    var dx = Int64(cells[3]) - Int64(cells[0]) + 1
    var dy = Int64(cells[4]) - Int64(cells[1]) + 1
    var dz = Int64(cells[5]) - Int64(cells[2]) + 1
    if dx > limit or dy > limit or dz > limit:
        return limit + 1
    return min(dx * dy * dz, limit + 1)


@always_inline
def _hash_cell_pre(cx: Int32, hyz: UInt32, mask: UInt32) -> UInt32:
    var h = (UInt32(cx) * UInt32(73856093)) ^ hyz
    return (h ^ (h >> 16)) & mask


@always_inline
def _hash_u64(k: UInt64, mask: UInt32) -> UInt32:
    var x = (k ^ (k >> 30)) * UInt64(0xBF58476D1CE4E5B9)
    return UInt32(x ^ (x >> 27)) & mask


@always_inline
def _pack_link(slot: UInt32, next_node: Int32) -> UInt64:
    return UInt64(slot) | (UInt64(UInt32(next_node)) << 32)


@always_inline
def _link_slot(link: UInt64) -> UInt32:
    return UInt32(link & 0xFFFFFFFF)


@always_inline
def _link_next(link: UInt64) -> Int32:
    return Int32(UInt32(link >> 32))


@always_inline
def _ptr[T: AnyType](addr: UInt64) -> Pointer[T, MutUntrackedOrigin]:
    return Pointer[T, MutUntrackedOrigin](unsafe_from_address=Int(addr))


@always_inline
def _zero_aligned64(addr: UInt64, n_bytes: UInt64):
    var p = _ptr[UInt64](addr)
    var words = Int(n_bytes >> 3)
    var z8 = SIMD[DType.uint64, 8](0)
    var i = 0
    while i + 8 <= words:
        p.unsafe_store(i, z8)
        i += 8
    while i < words:
        p[unsafe_offset=i] = 0
        i += 1


@fieldwise_init
struct Aabb32(TrivialRegisterPassable):
    """
    32-byte packed AABB (2 per 64B cache line): embeds per-query dedup stamp inline
    so scattered spatial hash queries touch 1 single cache line per candidate (zero separate stamp miss).
    """
    var min_x: Float32
    var min_y: Float32
    var min_z: Float32
    var max_x: Float32
    var max_y: Float32
    var max_z: Float32
    var query_stamp: UInt32
    var flags: UInt32

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0, 0)


@fieldwise_init
struct SpatialGrid(TrivialRegisterPassable):
    """
    PAL-backed 3D uniform spatial hash broadphase with packed 32B Aabb32 tight/fat
    arrays (2 per 64B cache line), one-line cell buckets, backward-shift ID
    hash table, large-entity overflow list, and 8-wide SIMD linear fallback.
    """
    var base_ptr: UInt64
    var base_bytes: UInt64
    var packed_aabbs_ptr: UInt64    # Aabb32[cap]: tight AABB + entity_slot + alive flag
    var fat_aabbs_ptr: UInt64       # Aabb32[cap]: fat AABB for 1-line incremental update checks
    var entity_ids_ptr: UInt64      # UInt64[cap]
    var query_stamps_ptr: UInt64    # UInt32[cap]
    var ent_cell_head_ptr: UInt64   # Int32[cap]
    var slot_next_free_ptr: UInt64  # Int32[cap]
    var slot_large_idx_ptr: UInt64  # Int32[cap]
    var large_slots_ptr: UInt64     # UInt32[cap]
    var id_map_keys_ptr: UInt64     # UInt64[id_map_cap]
    var id_map_slots_ptr: UInt64    # Int32[id_map_cap]
    var buckets_ptr: UInt64         # Bucket[bucket_count]: inline slots | count | overflow head | tail
    var node_cells_ptr: UInt64      # UInt64[node_cap] cells of an entity: (bucket: u32 | next: i32 << 32)
    var node_links_ptr: UInt64      # UInt64[node_cap] overflow list: (slot: u32 | next: i32 << 32)
    var node_prev_ptr: UInt64       # Int32[node_cap]  overflow list

    var capacity: UInt32
    var active_count: UInt32
    var slot_high_water: UInt32
    var free_slot_head: Int32
    var large_count: UInt32
    var bucket_mask: UInt32
    var id_map_mask: UInt32
    var node_capacity: UInt32
    var free_node_head: Int32
    var free_node_count: UInt32
    var query_stamp: UInt32
    var cell_size: Float32
    var inv_cell_size: Float32
    var fat_margin: Float32

    var total_updates: UInt64
    var inplace_updates: UInt64
    var rebucket_updates: UInt64

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
            0, 0, 0, -1, 0, 0, 0, 0, -1, 0, 0, 4.0, 0.25, 0.15, 0, 0, 0,
        )

    @always_inline
    def packed_aabbs(self) -> Pointer[Aabb32, MutUntrackedOrigin]:
        return _ptr[Aabb32](self.packed_aabbs_ptr)

    @always_inline
    def fat_aabbs(self) -> Pointer[Aabb32, MutUntrackedOrigin]:
        return _ptr[Aabb32](self.fat_aabbs_ptr)


def spatial_init(
    mut grid: SpatialGrid,
    alloc_fn: PhysicsAllocFn,
    max_entities: Int,
    cell_size: Float32 = 4.0,
    fat_margin: Float32 = 0.15,
    max_nodes: Int = 0,
) -> Bool:
    """Initializes SpatialGrid with a single 64B-aligned PAL virtual-page allocation."""
    grid = SpatialGrid.empty()
    if max_entities <= 0 or not _f32_finite(cell_size) or cell_size <= 0.0 or not _f32_finite(fat_margin):
        return False

    var cap = (max(max_entities, TILE_WIDTH) + TILE_WIDTH - 1) & ~(TILE_WIDTH - 1)
    var bucket_count = _next_pow2(max(cap * 2, 1024))
    var id_map_cap = _next_pow2(max(cap * 2, 1024))
    var node_cap = max_nodes if max_nodes > 0 else max(cap * 8, 1024)
    var col_stride = _align64(UInt64(cap * 4))
    var aabb_arr_bytes = _align64(UInt64(cap * size_of[Aabb32]()))

    var off: UInt64 = 0
    var packed_off = off; off += aabb_arr_bytes
    var fat_off = off; off += aabb_arr_bytes
    var eids_off = off; off += _align64(UInt64(cap * 8))
    var stamps_off = off; var cell_head_off = off + col_stride; var free_slot_off = off + col_stride * 2
    var large_idx_off = off + col_stride * 3; var large_slots_off = off + col_stride * 4; off += col_stride * 5
    var id_keys_off = off; off += _align64(UInt64(id_map_cap * 8))
    var id_slots_off = off; off += _align64(UInt64(id_map_cap * 4))
    var buckets_off = off; off += UInt64(bucket_count * size_of[Bucket]())
    var n_cells_off = off; off += _align64(UInt64(node_cap * 8))
    var n_links_off = off; off += _align64(UInt64(node_cap * 8))
    var n_prev_off = off; off += _align64(UInt64(node_cap * 4))

    var total_bytes = _round_4k(off)
    var mem_opt = alloc_fn(total_bytes, 64)
    if not mem_opt:
        return False
    var base = UInt64(Int(mem_opt.value()))
    _zero_aligned64(base, n_links_off)  # A node of a list is written when it joins

    var cell_head = _ptr[Int32](base + cell_head_off)
    var free_slots = _ptr[Int32](base + free_slot_off)
    var large_idx = _ptr[Int32](base + large_idx_off)
    for i in range(cap):
        cell_head[unsafe_offset=i] = SPATIAL_NODE_NULL
        large_idx[unsafe_offset=i] = -1
        free_slots[unsafe_offset=i] = Int32(i + 1) if (i + 1 < cap) else -1
    var id_slots = _ptr[Int32](base + id_slots_off)
    for i in range(id_map_cap):
        id_slots[unsafe_offset=i] = SPATIAL_ID_EMPTY
    var buckets = _ptr[Bucket](base + buckets_off)
    var vacant = Bucket(0)
    vacant[BUCKET_HEAD] = UInt32(SPATIAL_NODE_NULL); vacant[BUCKET_TAIL] = UInt32(SPATIAL_NODE_NULL)
    for i in range(bucket_count):
        buckets[unsafe_offset=i] = vacant
    var n_cells = _ptr[UInt64](base + n_cells_off)
    for i in range(node_cap):
        n_cells[unsafe_offset=i] = _pack_link(0, Int32(i + 1) if (i + 1 < node_cap) else SPATIAL_NODE_NULL)

    var clamped_margin = fat_margin if fat_margin >= 0.0 else Float32(0.0)
    grid = SpatialGrid(
        base, total_bytes, base + packed_off, base + fat_off,
        base + eids_off, base + stamps_off, base + cell_head_off,
        base + free_slot_off, base + large_idx_off,
        base + large_slots_off, base + id_keys_off, base + id_slots_off,
        base + buckets_off, base + n_cells_off, base + n_links_off, base + n_prev_off,
        UInt32(cap), 0, 0, 0, 0, UInt32(bucket_count - 1), UInt32(id_map_cap - 1),
        UInt32(node_cap), 0, UInt32(node_cap), 0,
        cell_size, Float32(1.0) / cell_size, clamped_margin, 0, 0, 0,
    )
    return True


def spatial_destroy(mut grid: SpatialGrid, free_fn: PhysicsFreeFn):
    """Releases all PAL pages owned by SpatialGrid with zero leaks."""
    if grid.base_ptr != 0:
        free_fn(OpaquePointer[MutUntrackedOrigin](unsafe_from_address=Int(grid.base_ptr)), grid.base_bytes)
    grid = SpatialGrid.empty()


def spatial_reset_stats(mut grid: SpatialGrid):
    grid.total_updates = 0; grid.inplace_updates = 0; grid.rebucket_updates = 0


@always_inline
def _id_map_find(grid: SpatialGrid, entity_id: UInt64) -> Int32:
    var keys = _ptr[UInt64](grid.id_map_keys_ptr); var slots = _ptr[Int32](grid.id_map_slots_ptr)
    var mask = grid.id_map_mask; var idx = _hash_u64(entity_id, mask)
    while True:
        var s = slots[unsafe_offset=Int(idx)]
        if s == SPATIAL_ID_EMPTY or keys[unsafe_offset=Int(idx)] == entity_id:
            return s
        idx = (idx + 1) & mask


@always_inline
def _id_map_insert(grid: SpatialGrid, entity_id: UInt64, slot: Int32) -> Bool:
    var keys = _ptr[UInt64](grid.id_map_keys_ptr); var slots = _ptr[Int32](grid.id_map_slots_ptr)
    var mask = grid.id_map_mask; var idx = _hash_u64(entity_id, mask)
    while True:
        var s = slots[unsafe_offset=Int(idx)]
        if s == SPATIAL_ID_EMPTY:
            keys[unsafe_offset=Int(idx)] = entity_id; slots[unsafe_offset=Int(idx)] = slot
            return True
        if keys[unsafe_offset=Int(idx)] == entity_id:
            return False
        idx = (idx + 1) & mask


@always_inline
def _id_map_remove(grid: SpatialGrid, entity_id: UInt64) -> Int32:
    """O(1) backward-shift deletion (zero tombstones under unbounded churn)."""
    var keys = _ptr[UInt64](grid.id_map_keys_ptr); var slots = _ptr[Int32](grid.id_map_slots_ptr)
    var mask = grid.id_map_mask; var idx = _hash_u64(entity_id, mask)
    while True:
        var s = slots[unsafe_offset=Int(idx)]
        if s == SPATIAL_ID_EMPTY:
            return SPATIAL_ID_EMPTY
        if keys[unsafe_offset=Int(idx)] == entity_id:
            var hole = idx; var j = (hole + 1) & mask
            while slots[unsafe_offset=Int(j)] != SPATIAL_ID_EMPTY:
                var home = _hash_u64(keys[unsafe_offset=Int(j)], mask)
                if ((j - home) & mask) >= ((j - hole) & mask):
                    keys[unsafe_offset=Int(hole)] = keys[unsafe_offset=Int(j)]
                    slots[unsafe_offset=Int(hole)] = slots[unsafe_offset=Int(j)]
                    hole = j
                j = (j + 1) & mask
            slots[unsafe_offset=Int(hole)] = SPATIAL_ID_EMPTY
            return s
        idx = (idx + 1) & mask


@always_inline
def _bucket(grid: SpatialGrid, bkt: UInt32) -> BucketPtr:
    return _ptr[UInt32](grid.buckets_ptr).unsafe_offset(Int(bkt) * BUCKET_WORDS)


@always_inline
def _large_add(mut grid: SpatialGrid, slot: UInt32):
    var pos = Int(grid.large_count)
    _ptr[UInt32](grid.large_slots_ptr)[unsafe_offset=pos] = slot
    _ptr[Int32](grid.slot_large_idx_ptr)[unsafe_offset=Int(slot)] = Int32(pos)
    grid.large_count += 1


@always_inline
def _large_remove(mut grid: SpatialGrid, slot: UInt32):
    var large_idx = _ptr[Int32](grid.slot_large_idx_ptr)
    var pos = Int(large_idx[unsafe_offset=Int(slot)])
    if pos < 0:
        return
    var large_slots = _ptr[UInt32](grid.large_slots_ptr)
    var last = Int(grid.large_count) - 1
    if pos != last:
        var moved = large_slots[unsafe_offset=last]
        large_slots[unsafe_offset=pos] = moved
        large_idx[unsafe_offset=Int(moved)] = Int32(pos)
    large_idx[unsafe_offset=Int(slot)] = -1
    grid.large_count -= 1


@always_inline
def _unlink_slot_cells(mut grid: SpatialGrid, slot: UInt32):
    if _ptr[Int32](grid.slot_large_idx_ptr)[unsafe_offset=Int(slot)] >= 0:
        _large_remove(grid, slot); return
    var ent_head = _ptr[Int32](grid.ent_cell_head_ptr).unsafe_offset(Int(slot))
    var cells = _ptr[UInt64](grid.node_cells_ptr)
    var first = ent_head[]; var cur = first; var count = UInt32(1)
    while True:
        var cell = cells[unsafe_offset=Int(cur)]
        _remove_entry(grid, cur, slot, _link_slot(cell))
        if _link_next(cell) == SPATIAL_NODE_NULL:
            break
        cur = _link_next(cell); count += 1
    # The nodes of the entity go to the free list as they are, in one piece
    cells[unsafe_offset=Int(cur)] = _pack_link(0, grid.free_node_head)
    grid.free_node_head = first; grid.free_node_count += count; ent_head[] = SPATIAL_NODE_NULL


@always_inline
def _renew_slot_cells(mut grid: SpatialGrid, slot: UInt32):
    """The same as to unlink a slot and link it to the same cells: it becomes the newest entry of each."""
    var cells = _ptr[UInt64](grid.node_cells_ptr)
    var cur = _ptr[Int32](grid.ent_cell_head_ptr)[unsafe_offset=Int(slot)]
    while cur != SPATIAL_NODE_NULL:
        ref cell = cells[unsafe_offset=Int(cur)]
        _remove_entry(grid, cur, slot, _link_slot(cell))
        cell = _pack_link(_add_entry(grid, cur, slot, _link_slot(cell) & ~CELL_IN_OVERFLOW), _link_next(cell))
        cur = _link_next(cell)


@always_inline
def _add_entry(grid: SpatialGrid, node: Int32, slot: UInt32, bkt: UInt32) -> UInt32:
    """Adds the newest entry of a bucket. Returns `bkt`, with CELL_IN_OVERFLOW set if the entry went to the list."""
    var bucket = _bucket(grid, bkt); var n = bucket[unsafe_offset=BUCKET_COUNT]
    if n < UInt32(BUCKET_SLOTS):
        bucket[unsafe_offset=Int(n)] = slot; bucket[unsafe_offset=BUCKET_COUNT] = n + 1
        return bkt
    var prevs = _ptr[Int32](grid.node_prev_ptr); var next = Int32(bucket[unsafe_offset=BUCKET_HEAD])
    _ptr[UInt64](grid.node_links_ptr)[unsafe_offset=Int(node)] = _pack_link(slot, next)
    prevs[unsafe_offset=Int(node)] = SPATIAL_NODE_NULL; bucket[unsafe_offset=BUCKET_HEAD] = UInt32(node)
    if next != SPATIAL_NODE_NULL:
        prevs[unsafe_offset=Int(next)] = node
    else:
        bucket[unsafe_offset=BUCKET_TAIL] = UInt32(node)
    return bkt | CELL_IN_OVERFLOW


@always_inline
def _remove_entry(grid: SpatialGrid, node: Int32, slot: UInt32, cell: UInt32):
    """Closes the gap an inline slot leaves, with the oldest entry of the overflow list if there is one."""
    var bucket = _bucket(grid, cell & ~CELL_IN_OVERFLOW)
    if (cell & CELL_IN_OVERFLOW) != 0:
        _overflow_remove(grid, node, bucket); return
    var b = bucket.unsafe_load[width=BUCKET_WORDS](); var n = bucket[unsafe_offset=BUCKET_COUNT]
    var found = pack_bits(b.eq(Bucket(slot))) & ((UInt16(1) << n.cast[DType.uint16]()) - 1)
    comptime LANES = Bucket(0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 0, 0, 0)  # The last words stay
    var lane = Bucket(UInt32(count_trailing_zeros(found)))
    var next = b.shuffle[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 12, 13, 14, 15]()
    bucket.unsafe_store(0, LANES.lt(lane).select(b, next))
    var tail = Int32(bucket[unsafe_offset=BUCKET_TAIL])
    if tail == SPATIAL_NODE_NULL:
        bucket[unsafe_offset=BUCKET_COUNT] = n - 1
        return
    bucket[unsafe_offset=BUCKET_SLOTS - 1] = _link_slot(_ptr[UInt64](grid.node_links_ptr)[unsafe_offset=Int(tail)])
    _overflow_remove(grid, tail, bucket)
    _ptr[UInt64](grid.node_cells_ptr)[unsafe_offset=Int(tail)] &= ~UInt64(CELL_IN_OVERFLOW)


@always_inline
def _overflow_remove(grid: SpatialGrid, node: Int32, bucket: BucketPtr):
    var links = _ptr[UInt64](grid.node_links_ptr); var prevs = _ptr[Int32](grid.node_prev_ptr)
    var prev = prevs[unsafe_offset=Int(node)]; var next = _link_next(links[unsafe_offset=Int(node)])
    if prev != SPATIAL_NODE_NULL:
        links[unsafe_offset=Int(prev)] = _pack_link(_link_slot(links[unsafe_offset=Int(prev)]), next)
    else:
        bucket[unsafe_offset=BUCKET_HEAD] = UInt32(next)
    if next != SPATIAL_NODE_NULL:
        prevs[unsafe_offset=Int(next)] = prev
    else:
        bucket[unsafe_offset=BUCKET_TAIL] = UInt32(prev)


@always_inline
def _link_slot_cells(mut grid: SpatialGrid, slot: UInt32, box: CellBox):
    var n_cells = _cell_count(box, SPATIAL_MAX_CELLS_PER_ENT)
    if n_cells > SPATIAL_MAX_CELLS_PER_ENT or n_cells > Int64(grid.free_node_count):
        _large_add(grid, slot); return

    var cells = _ptr[UInt64](grid.node_cells_ptr)
    var bmask = grid.bucket_mask; var e_head = SPATIAL_NODE_NULL; var node = grid.free_node_head
    for cz in range(Int(box[2]), Int(box[5]) + 1):
        var hz = UInt32(Int32(cz)) * UInt32(83492791)
        for cy in range(Int(box[1]), Int(box[4]) + 1):
            var hyz = hz ^ (UInt32(Int32(cy)) * UInt32(19349663))
            for cx in range(Int(box[0]), Int(box[3]) + 1):
                var next_free = _link_next(cells[unsafe_offset=Int(node)])
                var bkt = _hash_cell_pre(Int32(cx), hyz, bmask)
                cells[unsafe_offset=Int(node)] = _pack_link(_add_entry(grid, node, slot, bkt), e_head)
                e_head = node; node = next_free
    grid.free_node_head = node; grid.free_node_count -= UInt32(n_cells)
    _ptr[Int32](grid.ent_cell_head_ptr)[unsafe_offset=Int(slot)] = e_head


def spatial_lookup_slot(grid: SpatialGrid, entity_id: UInt64) -> UInt32:
    if grid.base_ptr == 0:
        return INVALID_SPATIAL_SLOT
    var s = _id_map_find(grid, entity_id)
    return INVALID_SPATIAL_SLOT if s == SPATIAL_ID_EMPTY else UInt32(s)


def spatial_insert_entity(
    mut grid: SpatialGrid, entity_id: UInt64,
    min_x: Float32, min_y: Float32, min_z: Float32, max_x: Float32, max_y: Float32, max_z: Float32,
) -> UInt32:
    """O(1) entity insert with fat-AABB margin; returns dense slot or INVALID_SPATIAL_SLOT."""
    if (
        grid.base_ptr == 0
        or grid.free_slot_head < 0
        or not (
            _f32_finite(min_x) and _f32_finite(min_y) and _f32_finite(min_z)
            and _f32_finite(max_x) and _f32_finite(max_y) and _f32_finite(max_z)
        )
        or min_x > max_x or min_y > max_y or min_z > max_z
    ):
        return INVALID_SPATIAL_SLOT
    var slot = UInt32(grid.free_slot_head)
    if not _id_map_insert(grid, entity_id, Int32(slot)):
        return INVALID_SPATIAL_SLOT

    var free_slots = _ptr[Int32](grid.slot_next_free_ptr)
    grid.free_slot_head = free_slots[unsafe_offset=Int(slot)]
    free_slots[unsafe_offset=Int(slot)] = -1

    var s = Int(slot)
    if slot + 1 > grid.slot_high_water:
        grid.slot_high_water = slot + 1
    grid.active_count += 1
    _ptr[UInt64](grid.entity_ids_ptr)[unsafe_offset=s] = entity_id
    grid.packed_aabbs()[unsafe_offset=s] = Aabb32(
        min_x, min_y, min_z, max_x, max_y, max_z, 0, AABB32_FLAG_ALIVE
    )

    var m = grid.fat_margin
    var px = ((max_x - min_x) * m + Float32(1e-4)) if m > 0.0 else Float32(0.0)
    var py = ((max_y - min_y) * m + Float32(1e-4)) if m > 0.0 else Float32(0.0)
    var pz = ((max_z - min_z) * m + Float32(1e-4)) if m > 0.0 else Float32(0.0)
    var fx0 = min_x - px; var fy0 = min_y - py; var fz0 = min_z - pz
    var fx1 = max_x + px; var fy1 = max_y + py; var fz1 = max_z + pz
    var fat = Aabb32(fx0, fy0, fz0, fx1, fy1, fz1, 0, AABB32_FLAG_ALIVE)
    grid.fat_aabbs()[unsafe_offset=s] = fat
    _link_slot_cells(grid, slot, _cells_of(fat, grid.inv_cell_size))
    return slot


def spatial_insert_batch(
    mut grid: SpatialGrid,
    entity_ids_ptr: Pointer[UInt64, MutUntrackedOrigin],
    min_x_ptr: Pointer[Float32, MutUntrackedOrigin], min_y_ptr: Pointer[Float32, MutUntrackedOrigin],
    min_z_ptr: Pointer[Float32, MutUntrackedOrigin], max_x_ptr: Pointer[Float32, MutUntrackedOrigin],
    max_y_ptr: Pointer[Float32, MutUntrackedOrigin], max_z_ptr: Pointer[Float32, MutUntrackedOrigin],
    count: Int,
) -> UInt32:
    """Bulk-inserts count entities from SoA AABB buffers; returns number inserted."""
    var inserted: UInt32 = 0
    for i in range(count):
        var slot = spatial_insert_entity(
            grid, entity_ids_ptr[unsafe_offset=i],
            min_x_ptr[unsafe_offset=i], min_y_ptr[unsafe_offset=i], min_z_ptr[unsafe_offset=i],
            max_x_ptr[unsafe_offset=i], max_y_ptr[unsafe_offset=i], max_z_ptr[unsafe_offset=i],
        )
        if slot == INVALID_SPATIAL_SLOT:
            break
        inserted += 1
    return inserted


@no_inline
def _rebucket_slot[o: MutOrigin](
    at: Pointer[SpatialGrid, o], slot: UInt32,
    min_x: Float32, min_y: Float32, min_z: Float32, max_x: Float32, max_y: Float32, max_z: Float32,
):
    """Moves a slot that left its fat AABB. Out of line, since most updates end before it, and by pointer,
    since a call copies a register-passable `mut` argument in and out as a whole."""
    ref grid = at[]
    ref packed = grid.packed_aabbs()[unsafe_offset=Int(slot)]; var cur = packed
    var dx = ((min_x + max_x) - (cur.min_x + cur.max_x)) * Float32(0.5)
    var dy = ((min_y + max_y) - (cur.min_y + cur.max_y)) * Float32(0.5)
    var dz = ((min_z + max_z) - (cur.min_z + cur.max_z)) * Float32(0.5)
    packed = Aabb32(min_x, min_y, min_z, max_x, max_y, max_z, cur.query_stamp, cur.flags)

    var m = grid.fat_margin; var cs = grid.cell_size
    var fx0 = min_x; var fy0 = min_y; var fz0 = min_z
    var fx1 = max_x; var fy1 = max_y; var fz1 = max_z
    if m > 0.0:
        var px = (max_x - min_x) * m + Float32(1e-4)
        var py = (max_y - min_y) * m + Float32(1e-4)
        var pz = (max_z - min_z) * m + Float32(1e-4)
        var vx = min(abs(dx) * Float32(2.0), cs)
        var vy = min(abs(dy) * Float32(2.0), cs)
        var vz = min(abs(dz) * Float32(2.0), cs)
        fx0 = min_x - px - (vx if dx < 0.0 else Float32(0.0)); fx1 = max_x + px + (vx if dx > 0.0 else Float32(0.0))
        fy0 = min_y - py - (vy if dy < 0.0 else Float32(0.0)); fy1 = max_y + py + (vy if dy > 0.0 else Float32(0.0))
        fz0 = min_z - pz - (vz if dz < 0.0 else Float32(0.0)); fz1 = max_z + pz + (vz if dz > 0.0 else Float32(0.0))

    ref fat = grid.fat_aabbs()[unsafe_offset=Int(slot)]
    var old = _cells_of(fat, grid.inv_cell_size)
    fat = Aabb32(fx0, fy0, fz0, fx1, fy1, fz1, 0, cur.flags)
    var box = _cells_of(fat, grid.inv_cell_size)
    if box.eq(old).reduce_and() and _ptr[Int32](grid.slot_large_idx_ptr)[unsafe_offset=Int(slot)] < 0:
        _renew_slot_cells(grid, slot)
    else:
        _unlink_slot_cells(grid, slot)
        _link_slot_cells(grid, slot, box)
    grid.rebucket_updates += 1


@always_inline
def spatial_update_slot(
    mut grid: SpatialGrid, slot: UInt32,
    min_x: Float32, min_y: Float32, min_z: Float32, max_x: Float32, max_y: Float32, max_z: Float32,
) -> Bool:
    """Incremental Fat-AABB update by slot (2 cache lines vs 12 SoA arrays): zero re-bucketing inside FatAABB."""
    if (
        grid.base_ptr == 0
        or slot >= grid.capacity
        or not (
            _f32_finite(min_x) and _f32_finite(min_y) and _f32_finite(min_z)
            and _f32_finite(max_x) and _f32_finite(max_y) and _f32_finite(max_z)
        )
        or min_x > max_x or min_y > max_y or min_z > max_z
    ):
        return False
    var s = Int(slot)
    var packed = grid.packed_aabbs()
    var cur = packed[unsafe_offset=s]
    if (cur.flags & AABB32_FLAG_ALIVE) == 0:
        return False

    grid.total_updates += 1
    var fats = grid.fat_aabbs()
    var fat = fats[unsafe_offset=s]
    if (
        min_x >= fat.min_x and max_x <= fat.max_x
        and min_y >= fat.min_y and max_y <= fat.max_y
        and min_z >= fat.min_z and max_z <= fat.max_z
    ):
        packed[unsafe_offset=s] = Aabb32(min_x, min_y, min_z, max_x, max_y, max_z, cur.query_stamp, cur.flags)
        grid.inplace_updates += 1
        return True

    _rebucket_slot(Pointer(to=grid), slot, min_x, min_y, min_z, max_x, max_y, max_z)
    return True


def spatial_update_entity(
    mut grid: SpatialGrid, entity_id: UInt64,
    min_x: Float32, min_y: Float32, min_z: Float32, max_x: Float32, max_y: Float32, max_z: Float32,
) -> Bool:
    """Incremental Fat-AABB update by entity_id (O(1) hash lookup -> spatial_update_slot)."""
    if grid.base_ptr == 0:
        return False
    var s = _id_map_find(grid, entity_id)
    return False if s == SPATIAL_ID_EMPTY else spatial_update_slot(grid, UInt32(s), min_x, min_y, min_z, max_x, max_y, max_z)


def spatial_remove_slot(mut grid: SpatialGrid, slot: UInt32) -> Bool:
    """O(cells) removal by dense slot."""
    if grid.base_ptr == 0 or slot >= grid.capacity:
        return False
    var s = Int(slot)
    var packed = grid.packed_aabbs()
    if (packed[unsafe_offset=s].flags & AABB32_FLAG_ALIVE) == 0:
        return False
    _ = _id_map_remove(grid, _ptr[UInt64](grid.entity_ids_ptr)[unsafe_offset=s])
    _unlink_slot_cells(grid, slot)
    packed[unsafe_offset=s].flags = 0
    _ptr[Int32](grid.slot_next_free_ptr)[unsafe_offset=s] = grid.free_slot_head
    grid.free_slot_head = Int32(slot)
    grid.active_count -= 1
    return True


def spatial_remove_entity(mut grid: SpatialGrid, entity_id: UInt64) -> Bool:
    """O(cells) removal by entity_id."""
    if grid.base_ptr == 0:
        return False
    var s = _id_map_find(grid, entity_id)
    return False if s == SPATIAL_ID_EMPTY else spatial_remove_slot(grid, UInt32(s))


@always_inline
def _next_query_stamp(mut grid: SpatialGrid):
    grid.query_stamp += 1
    if grid.query_stamp == 0:
        var packed = grid.packed_aabbs()
        for i in range(Int(grid.capacity)):
            packed[unsafe_offset=i].query_stamp = 0
        grid.query_stamp = 1


@fieldwise_init
struct _Query[is_sphere: Bool](TrivialRegisterPassable):
    var box: Aabb32
    var center: Float4
    var r2: Float32
    var out: Pointer[UInt64, MutUntrackedOrigin]
    var max_out: Int

    @always_inline
    def overlaps(self, b: Pointer[Float32, MutUntrackedOrigin]) -> Bool:
        """Tests the bounds of an Aabb32. They load apart from its stamp, which may have just been written."""
        var lo = b.unsafe_load[width=4](0); var hi = b.unsafe_load[width=2](4)
        comptime if Self.is_sphere:
            var d = self.center - min(max(self.center, lo), Float4(lo[3], hi[0], hi[1], 0.0))
            # As aabb_sphere_overlap_tile. A plain sum of products would round as the optimizer fuses it
            return d[0].fma(d[0], d[1].fma(d[1], d[2] * d[2])) <= self.r2
        comptime FAR = Float32.max
        var v = lo.join(hi.join(SIMD[DType.float32, 2](0.0)))
        var below = TileF32(self.box.max_x, self.box.max_y, self.box.max_z, FAR, FAR, FAR, FAR, FAR)
        var above = TileF32(-FAR, -FAR, -FAR, self.box.min_x, self.box.min_y, self.box.min_z, -FAR, -FAR)
        return (v.le(below) & v.ge(above)).reduce_and()

    @always_inline
    def test_slots[step: Int = 1](self, grid: SpatialGrid, slots: Pointer[UInt32, _], count: Int, mut found: Int) -> Bool:
        """Appends the slots that overlap and do not carry the stamp of this query yet. Returns True once
        `max_out` are found. Hits come at random, so they advance the output without a branch."""
        var packed = grid.packed_aabbs(); var n = found
        for i in range(count):
            var s = slots[unsafe_offset=i * step]
            var b = packed.unsafe_offset(Int(s))
            var old = b[].query_stamp
            var hit = self.overlaps(b.unsafe_bitcast[Float32]()) & (old != grid.query_stamp)
            b[].query_stamp = grid.query_stamp if hit else old
            self.out[unsafe_offset=n] = UInt64(s)
            n += Int(hit)
            if n >= self.max_out:
                found = n
                return True
        found = n
        return False

    @always_inline
    def test_buckets(self, grid: SpatialGrid, buckets: Array[UInt32, QUERY_CELLS], count: Int, mut found: Int) -> Bool:
        """Tests the inline slots of some buckets, the newest of each bucket first."""
        var slots = Array[UInt32, QUERY_CELLS * BUCKET_SLOTS + BUCKET_WORDS](uninitialized=True)
        var n = 0
        # Whole lines, from the last bucket to the first. Each covers the unused end of the one before, and
        # the test reads them backwards
        for i in range(count - 1, -1, -1):
            var bucket = _bucket(grid, buckets[i])
            slots.unsafe_ptr().unsafe_store(n, bucket.unsafe_load[width=BUCKET_WORDS]())
            n += Int(bucket[unsafe_offset=BUCKET_COUNT])
        return self.test_slots[-1](grid, slots.unsafe_ptr().unsafe_offset(n - 1), n, found)

    @always_inline
    def test_cells(self, grid: SpatialGrid, cells: CellBox) -> Int:
        """Writes the slots that overlap to the output and returns their number."""
        var links = _ptr[UInt64](grid.node_links_ptr)
        var batch = Array[UInt32, QUERY_CELLS](uninitialized=True)
        var n = 0; var found = 0
        # A caller with room for a few ids stops early, so do not read far ahead of it
        var full = min(max(self.max_out >> 2, 1), QUERY_CELLS)
        for gz in range(Int(cells[2]), Int(cells[5]) + 1):
            var hz = UInt32(Int32(gz)) * UInt32(83492791)
            for gy in range(Int(cells[1]), Int(cells[4]) + 1):
                var hyz = hz ^ (UInt32(Int32(gy)) * UInt32(19349663))
                for gx in range(Int(cells[0]), Int(cells[3]) + 1):
                    var bkt = _hash_cell_pre(Int32(gx), hyz, grid.bucket_mask)
                    var node = Int32(_bucket(grid, bkt)[unsafe_offset=BUCKET_HEAD])
                    if node != SPATIAL_NODE_NULL or n == full:
                        if self.test_buckets(grid, batch, n, found):
                            return found
                        n = 0
                    # Each test runs while the next link loads. The slot is the low half of the link
                    while node != SPATIAL_NODE_NULL:
                        var link = links.unsafe_offset(Int(node))
                        node = _link_next(link[])
                        if self.test_slots(grid, link.unsafe_bitcast[UInt32](), 1, found):
                            return found
                    batch[n] = bkt; n += 1
        if not self.test_buckets(grid, batch, n, found):
            _ = self.test_slots(grid, _ptr[UInt32](grid.large_slots_ptr), Int(grid.large_count), found)
        return found

    def test_all(self, grid: SpatialGrid) -> Int:
        """Linear fallback for a query of many cells. Writes ids."""
        var packed = grid.packed_aabbs(); var eids = _ptr[UInt64](grid.entity_ids_ptr)
        var n = 0
        for s in range(Int(grid.slot_high_water)):
            var b = packed.unsafe_offset(s)
            self.out[unsafe_offset=n] = eids[unsafe_offset=s]
            n += Int(self.overlaps(b.unsafe_bitcast[Float32]()) & ((b[].flags & AABB32_FLAG_ALIVE) != 0))
            if n >= self.max_out:
                break
        return n


@no_inline
def _query_grid_simd[is_sphere: Bool, o: MutOrigin](at: Pointer[SpatialGrid, o], q: _Query[is_sphere]) -> UInt32:
    ref grid = at[]
    var cells = _cells_of(q.box, grid.inv_cell_size)
    var lin_thresh = max(Int64(grid.slot_high_water >> 2), Int64(64))
    if _cell_count(cells, lin_thresh) > lin_thresh:
        return UInt32(q.test_all(grid))
    _next_query_stamp(grid)
    var n = q.test_cells(grid, cells)
    var eids = _ptr[UInt64](grid.entity_ids_ptr)
    for i in range(n):
        q.out[unsafe_offset=i] = eids[unsafe_offset=Int(q.out[unsafe_offset=i])]
    return UInt32(n)


@always_inline
def spatial_query_aabb_simd(
    mut grid: SpatialGrid,
    min_x: Float32, min_y: Float32, min_z: Float32, max_x: Float32, max_y: Float32, max_z: Float32,
    out_ids_ptr: Pointer[UInt64, MutUntrackedOrigin], max_out: Int,
) -> UInt32:
    """Probes overlapping cells, deduplicates via inline stamps, evaluates 1-line Aabb32 overlaps."""
    if grid.base_ptr == 0 or grid.active_count == 0 or max_out <= 0 or min_x > max_x or min_y > max_y or min_z > max_z:
        return 0
    return _query_grid_simd(Pointer(to=grid), _Query[False](
        Aabb32(min_x, min_y, min_z, max_x, max_y, max_z, 0, 0), Float4(0.0), 0.0, out_ids_ptr, max_out
    ))


@always_inline
def spatial_query_sphere_simd(
    mut grid: SpatialGrid,
    cx: Float32, cy: Float32, cz: Float32, radius: Float32,
    out_ids_ptr: Pointer[UInt64, MutUntrackedOrigin], max_out: Int,
) -> UInt32:
    """Sphere overlap broadphase query with exact deduplication."""
    if grid.base_ptr == 0 or grid.active_count == 0 or max_out <= 0 or radius < 0.0:
        return 0
    return _query_grid_simd(Pointer(to=grid), _Query[True](
        Aabb32(cx - radius, cy - radius, cz - radius, cx + radius, cy + radius, cz + radius, 0, 0),
        Float4(cx, cy, cz, 0.0), radius * radius, out_ids_ptr, max_out,
    ))


def verify_spatial_layouts():
    comptime assert size_of[Aabb32]() == 32, "Aabb32 must be 32 bytes (2 per 64B cache line)"
    comptime assert size_of[SpatialGrid]() > 0, "SpatialGrid must be non-empty"
