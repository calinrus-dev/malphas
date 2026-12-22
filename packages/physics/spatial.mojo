"""PAL-backed 3D uniform spatial hash broadphase and W=8 SIMD AABB/sphere queries."""

from std.memory import OpaquePointer
from std.sys import size_of
from math.vec import TILE_WIDTH, TileF32
from math.xform import AabbTile, TileBool, aabb_overlap_tile, aabb_sphere_overlap_tile
from .types import PhysicsAllocFn, PhysicsFreeFn, _f32_finite

comptime INVALID_SPATIAL_SLOT: UInt32 = 0xFFFFFFFF
comptime SPATIAL_NODE_NULL: Int32 = -1
comptime SPATIAL_ID_EMPTY: Int32 = -1
comptime SPATIAL_MAX_CELLS_PER_ENT: Int64 = 64
comptime AABB32_FLAG_ALIVE: UInt32 = 1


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
def _fast_floor_i32(x: Float32) -> Int32:
    var i = Int32(x)
    return i - Int32(1 if Float32(i) > x else 0)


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
    arrays (2 per 64B cache line), O(1) doubly-linked cell buckets, backward-shift ID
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
    var bucket_head_ptr: UInt64     # Int32[bucket_count]
    var node_links_ptr: UInt64      # UInt64[node_cap] hot: (slot: u32 | next: i32 << 32)
    var node_prev_ptr: UInt64       # Int32[node_cap]  cold mutation metadata
    var node_bucket_ptr: UInt64     # UInt32[node_cap] cold mutation metadata
    var node_next_ent_ptr: UInt64   # Int32[node_cap]  cold mutation metadata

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
            0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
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
    var bkt_head_off = off; off += _align64(UInt64(bucket_count * 4))
    var n_links_off = off; off += _align64(UInt64(node_cap * 8))
    var n_stride = _align64(UInt64(node_cap * 4))
    var n_prev_off = off; var n_bkt_off = off + n_stride; var n_ent_off = off + n_stride * 2; off += n_stride * 3

    var total_bytes = _round_4k(off)
    var mem_opt = alloc_fn(total_bytes, 64)
    if not mem_opt:
        return False
    var base = UInt64(Int(mem_opt.value()))
    _zero_aligned64(base, total_bytes)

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
    var bkt_head = _ptr[Int32](base + bkt_head_off)
    for i in range(bucket_count):
        bkt_head[unsafe_offset=i] = SPATIAL_NODE_NULL
    var n_links = _ptr[UInt64](base + n_links_off)
    for i in range(node_cap):
        n_links[unsafe_offset=i] = _pack_link(INVALID_SPATIAL_SLOT, Int32(i + 1) if (i + 1 < node_cap) else SPATIAL_NODE_NULL)

    var clamped_margin = fat_margin if fat_margin >= 0.0 else Float32(0.0)
    grid = SpatialGrid(
        base, total_bytes, base + packed_off, base + fat_off,
        base + eids_off, base + stamps_off, base + cell_head_off,
        base + free_slot_off, base + large_idx_off,
        base + large_slots_off, base + id_keys_off, base + id_slots_off,
        base + bkt_head_off, base + n_links_off, base + n_prev_off,
        base + n_bkt_off, base + n_ent_off,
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
    var ent_head = _ptr[Int32](grid.ent_cell_head_ptr); var bkt_head = _ptr[Int32](grid.bucket_head_ptr)
    var n_links = _ptr[UInt64](grid.node_links_ptr); var n_prev = _ptr[Int32](grid.node_prev_ptr)
    var n_bkt = _ptr[UInt32](grid.node_bucket_ptr); var n_ent = _ptr[Int32](grid.node_next_ent_ptr)
    var cur = ent_head[unsafe_offset=Int(slot)]
    while cur != SPATIAL_NODE_NULL:
        var c_i = Int(cur); var next_e = n_ent[unsafe_offset=c_i]
        var prev_b = n_prev[unsafe_offset=c_i]; var next_b = _link_next(n_links[unsafe_offset=c_i])
        if prev_b != SPATIAL_NODE_NULL:
            n_links[unsafe_offset=Int(prev_b)] = _pack_link(_link_slot(n_links[unsafe_offset=Int(prev_b)]), next_b)
        else:
            bkt_head[unsafe_offset=Int(n_bkt[unsafe_offset=c_i])] = next_b
        if next_b != SPATIAL_NODE_NULL:
            n_prev[unsafe_offset=Int(next_b)] = prev_b
        n_links[unsafe_offset=c_i] = _pack_link(INVALID_SPATIAL_SLOT, grid.free_node_head)
        grid.free_node_head = cur; grid.free_node_count += 1; cur = next_e
    ent_head[unsafe_offset=Int(slot)] = SPATIAL_NODE_NULL


@always_inline
def _link_slot_cells(
    mut grid: SpatialGrid, slot: UInt32,
    fx0: Float32, fy0: Float32, fz0: Float32, fx1: Float32, fy1: Float32, fz1: Float32,
):
    var inv = grid.inv_cell_size
    var min_cx = _fast_floor_i32(fx0 * inv); var max_cx = _fast_floor_i32(fx1 * inv)
    var min_cy = _fast_floor_i32(fy0 * inv); var max_cy = _fast_floor_i32(fy1 * inv)
    var min_cz = _fast_floor_i32(fz0 * inv); var max_cz = _fast_floor_i32(fz1 * inv)
    var dx = Int64(max_cx) - Int64(min_cx) + 1; var dy = Int64(max_cy) - Int64(min_cy) + 1; var dz = Int64(max_cz) - Int64(min_cz) + 1
    if dx > SPATIAL_MAX_CELLS_PER_ENT or dy > SPATIAL_MAX_CELLS_PER_ENT or dz > SPATIAL_MAX_CELLS_PER_ENT:
        _large_add(grid, slot); return
    var n_cells = dx * dy * dz
    if n_cells > SPATIAL_MAX_CELLS_PER_ENT or n_cells > Int64(grid.free_node_count):
        _large_add(grid, slot); return

    var ent_head = _ptr[Int32](grid.ent_cell_head_ptr); var bkt_head = _ptr[Int32](grid.bucket_head_ptr)
    var n_links = _ptr[UInt64](grid.node_links_ptr); var n_prev = _ptr[Int32](grid.node_prev_ptr)
    var n_bkt = _ptr[UInt32](grid.node_bucket_ptr); var n_ent = _ptr[Int32](grid.node_next_ent_ptr)
    var bmask = grid.bucket_mask; var e_head = ent_head[unsafe_offset=Int(slot)]
    for cz in range(Int(min_cz), Int(max_cz) + 1):
        var hz = UInt32(Int32(cz)) * UInt32(83492791)
        for cy in range(Int(min_cy), Int(max_cy) + 1):
            var hyz = hz ^ (UInt32(Int32(cy)) * UInt32(19349663))
            for cx in range(Int(min_cx), Int(max_cx) + 1):
                var node = grid.free_node_head; var ni = Int(node)
                grid.free_node_head = _link_next(n_links[unsafe_offset=ni]); grid.free_node_count -= 1
                var bkt = _hash_cell_pre(Int32(cx), hyz, bmask)
                var old_head = bkt_head[unsafe_offset=Int(bkt)]
                n_links[unsafe_offset=ni] = _pack_link(slot, old_head)
                n_prev[unsafe_offset=ni] = SPATIAL_NODE_NULL; n_bkt[unsafe_offset=ni] = bkt; n_ent[unsafe_offset=ni] = e_head
                if old_head != SPATIAL_NODE_NULL:
                    n_prev[unsafe_offset=Int(old_head)] = node
                bkt_head[unsafe_offset=Int(bkt)] = node; e_head = node
    ent_head[unsafe_offset=Int(slot)] = e_head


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
    grid.fat_aabbs()[unsafe_offset=s] = Aabb32(
        fx0, fy0, fz0, fx1, fy1, fz1, 0, AABB32_FLAG_ALIVE
    )

    _link_slot_cells(grid, slot, fx0, fy0, fz0, fx1, fy1, fz1)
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

    var dx = ((min_x + max_x) - (cur.min_x + cur.max_x)) * Float32(0.5)
    var dy = ((min_y + max_y) - (cur.min_y + cur.max_y)) * Float32(0.5)
    var dz = ((min_z + max_z) - (cur.min_z + cur.max_z)) * Float32(0.5)
    packed[unsafe_offset=s] = Aabb32(min_x, min_y, min_z, max_x, max_y, max_z, cur.query_stamp, cur.flags)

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

    fats[unsafe_offset=s] = Aabb32(fx0, fy0, fz0, fx1, fy1, fz1, 0, cur.flags)
    _unlink_slot_cells(grid, slot)
    _link_slot_cells(grid, slot, fx0, fy0, fz0, fx1, fy1, fz1)
    grid.rebucket_updates += 1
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
def _next_query_stamp(mut grid: SpatialGrid) -> UInt32:
    grid.query_stamp += 1
    if grid.query_stamp == 0:
        var packed = grid.packed_aabbs()
        for i in range(Int(grid.capacity)):
            packed[unsafe_offset=i].query_stamp = 0
        grid.query_stamp = 1
    return grid.query_stamp


@always_inline
def _eval_cand_mask[is_sphere: Bool](
    aabb: AabbTile, q_aabb: AabbTile, vcx: TileF32, vcy: TileF32, vcz: TileF32, vr2: TileF32,
) -> TileBool:
    comptime if is_sphere:
        return aabb_sphere_overlap_tile(aabb, vcx, vcy, vcz, vr2)
    else:
        return aabb_overlap_tile(aabb, q_aabb)


@always_inline
def _test_packed_cand[is_sphere: Bool](
    slot: UInt32, stamp: UInt32,
    packed: Pointer[Aabb32, MutUntrackedOrigin],
    min_x: Float32, min_y: Float32, min_z: Float32,
    max_x: Float32, max_y: Float32, max_z: Float32,
    cx: Float32, cy: Float32, cz: Float32, r2: Float32,
    eids: Pointer[UInt64, MutUntrackedOrigin],
    out_ids_ptr: Pointer[UInt64, MutUntrackedOrigin],
    max_out: Int, mut out_cnt: Int,
) -> Bool:
    """Single-cache-line (32B Aabb32) read-only rejection: only writes inline query_stamp on hits."""
    var s = Int(slot)
    var b = packed[unsafe_offset=s]
    var hit: Bool
    comptime if is_sphere:
        var px = min(max(cx, b.min_x), b.max_x)
        var py = min(max(cy, b.min_y), b.max_y)
        var pz = min(max(cz, b.min_z), b.max_z)
        var ddx = cx - px; var ddy = cy - py; var ddz = cz - pz
        hit = (ddx * ddx + ddy * ddy + ddz * ddz) <= r2
    else:
        hit = (
            b.min_x <= max_x and b.max_x >= min_x
            and b.min_y <= max_y and b.max_y >= min_y
            and b.min_z <= max_z and b.max_z >= min_z
        )
    if not hit or b.query_stamp == stamp:
        return False
    packed[unsafe_offset=s].query_stamp = stamp
    out_ids_ptr[unsafe_offset=out_cnt] = eids[unsafe_offset=s]
    out_cnt += 1
    return out_cnt >= max_out


def _query_linear_simd[is_sphere: Bool](
    grid: SpatialGrid, q_aabb: AabbTile, vcx: TileF32, vcy: TileF32, vcz: TileF32, vr2: TileF32,
    out_ids_ptr: Pointer[UInt64, MutUntrackedOrigin], max_out: Int,
) -> UInt32:
    """Sequential 8-wide SIMD linear fallback streaming 2 Aabb32 per 64B cache line."""
    var packed = grid.packed_aabbs()
    var eids = _ptr[UInt64](grid.entity_ids_ptr)
    var hw = Int(grid.slot_high_water); var out_cnt = 0; var base = 0
    while base < hw and out_cnt < max_out:
        var b0 = packed[unsafe_offset=base]
        var b1 = packed[unsafe_offset=base + 1]
        var b2 = packed[unsafe_offset=base + 2]
        var b3 = packed[unsafe_offset=base + 3]
        var b4 = packed[unsafe_offset=base + 4]
        var b5 = packed[unsafe_offset=base + 5]
        var b6 = packed[unsafe_offset=base + 6]
        var b7 = packed[unsafe_offset=base + 7]
        var aabb = AabbTile(
            TileF32(b0.min_x, b1.min_x, b2.min_x, b3.min_x, b4.min_x, b5.min_x, b6.min_x, b7.min_x),
            TileF32(b0.min_y, b1.min_y, b2.min_y, b3.min_y, b4.min_y, b5.min_y, b6.min_y, b7.min_y),
            TileF32(b0.min_z, b1.min_z, b2.min_z, b3.min_z, b4.min_z, b5.min_z, b6.min_z, b7.min_z),
            TileF32(b0.max_x, b1.max_x, b2.max_x, b3.max_x, b4.max_x, b5.max_x, b6.max_x, b7.max_x),
            TileF32(b0.max_y, b1.max_y, b2.max_y, b3.max_y, b4.max_y, b5.max_y, b6.max_y, b7.max_y),
            TileF32(b0.max_z, b1.max_z, b2.max_z, b3.max_z, b4.max_z, b5.max_z, b6.max_z, b7.max_z),
        )
        var mask = _eval_cand_mask[is_sphere](aabb, q_aabb, vcx, vcy, vcz, vr2)
        if mask.reduce_or():
            for lane in range(min(TILE_WIDTH, hw - base)):
                var s = base + lane
                if mask[lane] and (packed[unsafe_offset=s].flags & AABB32_FLAG_ALIVE) != 0 and out_cnt < max_out:
                    out_ids_ptr[unsafe_offset=out_cnt] = eids[unsafe_offset=s]
                    out_cnt += 1
        base += TILE_WIDTH
    return UInt32(out_cnt)


def _query_grid_simd[is_sphere: Bool](
    mut grid: SpatialGrid,
    min_x: Float32, min_y: Float32, min_z: Float32, max_x: Float32, max_y: Float32, max_z: Float32,
    cx: Float32, cy: Float32, cz: Float32, r2: Float32,
    out_ids_ptr: Pointer[UInt64, MutUntrackedOrigin], max_out: Int,
) -> UInt32:
    var inv = grid.inv_cell_size
    var min_cx = _fast_floor_i32(min_x * inv); var max_cx = _fast_floor_i32(max_x * inv)
    var min_cy = _fast_floor_i32(min_y * inv); var max_cy = _fast_floor_i32(max_y * inv)
    var min_cz = _fast_floor_i32(min_z * inv); var max_cz = _fast_floor_i32(max_z * inv)
    var dx = Int64(max_cx) - Int64(min_cx) + 1
    var dy = Int64(max_cy) - Int64(min_cy) + 1
    var dz = Int64(max_cz) - Int64(min_cz) + 1
    var lin_thresh = max(Int64(grid.slot_high_water >> 2), Int64(64))
    if dx > lin_thresh or dy > lin_thresh or dz > lin_thresh or (dx * dy * dz) > lin_thresh:
        var q_aabb = AabbTile(TileF32(min_x), TileF32(min_y), TileF32(min_z), TileF32(max_x), TileF32(max_y), TileF32(max_z))
        return _query_linear_simd[is_sphere](
            grid, q_aabb, TileF32(cx), TileF32(cy), TileF32(cz), TileF32(r2), out_ids_ptr, max_out
        )

    var stamp = _next_query_stamp(grid)
    var bkt_head = _ptr[Int32](grid.bucket_head_ptr)
    var n_links = _ptr[UInt64](grid.node_links_ptr)
    var eids = _ptr[UInt64](grid.entity_ids_ptr)
    var packed = grid.packed_aabbs()
    var bmask = grid.bucket_mask
    var out_cnt = 0

    for gz in range(Int(min_cz), Int(max_cz) + 1):
        var hz = UInt32(Int32(gz)) * UInt32(83492791)
        for gy in range(Int(min_cy), Int(max_cy) + 1):
            var hyz = hz ^ (UInt32(Int32(gy)) * UInt32(19349663))
            for gx in range(Int(min_cx), Int(max_cx) + 1):
                var node = bkt_head[unsafe_offset=Int(_hash_cell_pre(Int32(gx), hyz, bmask))]
                while node != SPATIAL_NODE_NULL:
                    var lk = n_links[unsafe_offset=Int(node)]
                    node = _link_next(lk)
                    if _test_packed_cand[is_sphere](
                        _link_slot(lk), stamp, packed,
                        min_x, min_y, min_z, max_x, max_y, max_z,
                        cx, cy, cz, r2, eids, out_ids_ptr, max_out, out_cnt,
                    ):
                        return UInt32(out_cnt)

    if grid.large_count > 0:
        var large_slots = _ptr[UInt32](grid.large_slots_ptr)
        for i in range(Int(grid.large_count)):
            if _test_packed_cand[is_sphere](
                large_slots[unsafe_offset=i], stamp, packed,
                min_x, min_y, min_z, max_x, max_y, max_z,
                cx, cy, cz, r2, eids, out_ids_ptr, max_out, out_cnt,
            ):
                return UInt32(out_cnt)

    return UInt32(out_cnt)


def spatial_query_aabb_simd(
    mut grid: SpatialGrid,
    min_x: Float32, min_y: Float32, min_z: Float32, max_x: Float32, max_y: Float32, max_z: Float32,
    out_ids_ptr: Pointer[UInt64, MutUntrackedOrigin], max_out: Int,
) -> UInt32:
    """Probes overlapping cells, deduplicates via stamp array, evaluates 1-line Aabb32 overlaps."""
    if grid.base_ptr == 0 or grid.active_count == 0 or max_out <= 0 or min_x > max_x or min_y > max_y or min_z > max_z:
        return 0
    return _query_grid_simd[False](
        grid, min_x, min_y, min_z, max_x, max_y, max_z, 0.0, 0.0, 0.0, 0.0, out_ids_ptr, max_out
    )


def spatial_query_sphere_simd(
    mut grid: SpatialGrid,
    cx: Float32, cy: Float32, cz: Float32, radius: Float32,
    out_ids_ptr: Pointer[UInt64, MutUntrackedOrigin], max_out: Int,
) -> UInt32:
    """1-line Aabb32 / 8-wide SIMD sphere overlap broadphase query with exact deduplication."""
    if grid.base_ptr == 0 or grid.active_count == 0 or max_out <= 0 or radius < 0.0:
        return 0
    return _query_grid_simd[True](
        grid, cx - radius, cy - radius, cz - radius, cx + radius, cy + radius, cz + radius,
        cx, cy, cz, radius * radius, out_ids_ptr, max_out,
    )


def verify_spatial_layouts():
    comptime assert size_of[Aabb32]() == 32, "Aabb32 must be 32 bytes (2 per 64B cache line)"
    comptime assert size_of[SpatialGrid]() > 0, "SpatialGrid must be non-empty"
