from std.bit import count_trailing_zeros, pop_count
from std.sys import size_of
from math.vec import TILE_WIDTH, TileF32

comptime CACHE_LINE_BYTES: Int = 64
comptime SLAB_HEADER_BYTES: Int = 128
comptime SLAB_SMALL_BYTES: Int = 1024
comptime SLAB_SMALL_2K_BYTES: Int = 2048
comptime SLAB_MEDIUM_BYTES: Int = 4096
comptime SLAB_LARGE_BYTES: Int = 16384

comptime MAX_BLOB_COLS_PER_ARCH: Int = 32
comptime MAX_BYTES_PER_ENTITY: Int = 32768

# Fixed-tile progression for complex/blob archetypes (1 UInt64 dirty mask covers 100% up to 512 entities)
comptime CHUNK_TIER_0_TILES: Int = 1    # 8 entities
comptime CHUNK_TIER_1_TILES: Int = 8    # 64 entities
comptime CHUNK_TIER_2_TILES: Int = 64   # 512 entities

# SlabHeader.slab_flags bits
comptime SLAB_FLAG_DIRECT_PAL: UInt16 = 1 << 0       # Hot chunk carved directly from PAL (> 16 KiB)
comptime SLAB_FLAG_COLD_DIRECT_PAL: UInt16 = 1 << 1  # Cold sibling carved directly from PAL (> 16 KiB)
comptime SLAB_FLAG_FIXED_TILES: UInt16 = 1 << 2      # Uses fixed-tile tiers (8 -> 64 -> 512)
comptime SLAB_FLAG_HAS_SYNCED_ENTS: UInt16 = 1 << 3  # Slab contains externally synced physics rows
comptime SLAB_FLAG_KINEMATICS_ALL: UInt16 = 1 << 4   # All capacity tiles marked in dirty_ch1_kinematics

# 4 logical dirty bitmask channels (64 bits each = up to 512 entities per chunk)
comptime DIRTY_CH_XFORM: UInt32 = 1 << 0       # ch0: dirty_pos.changed_sim_mask
comptime DIRTY_CH_KINEMATICS: UInt32 = 1 << 1  # ch1: dirty_ch1_kinematics
comptime DIRTY_CH_RENDER: UInt32 = 1 << 2      # ch2: dirty_ch2_render
comptime DIRTY_CH_EDITOR: UInt32 = 1 << 3      # ch3: dirty_pos.changed_editor_mask
comptime DIRTY_CH_ALL: UInt32 = 0xF

# 64-bit low component bitmask (bits 0..7 core planar SIMD components, bits 8..63 tags/dynamic)
comptime COMP_TRANSFORM: UInt64 = UInt64(1) << 0  # local_x, local_y, local_z (3 planar f32)
comptime COMP_VELOCITY: UInt64 = UInt64(1) << 1   # vel_x, vel_y, vel_z       (3 planar f32)
comptime COMP_WORLD: UInt64 = UInt64(1) << 2      # world_x, world_y, world_z (3 planar f32)
comptime COMP_RENDER: UInt64 = UInt64(1) << 3     # scale_x/y/z, yaw, meta, gpu_slot (6 planar 4B)
comptime COMP_HIERARCHY: UInt64 = UInt64(1) << 4  # depth_level wave pool     (0 slab bytes)
comptime COMP_PREFAB: UInt64 = UInt64(1) << 5     # prefab marker             (0 slab bytes)
comptime COMP_DISABLED: UInt64 = UInt64(1) << 6   # disabled tag              (0 slab bytes)
comptime COMP_DATA: UInt64 = UInt64(1) << 7       # data_0 scalar payload     (1 planar f32)
comptime COMP_TAG_SHIFT: UInt64 = 8               # zero-byte tags COMP_TAG_0..55 (56 tags in lo mask!)

# Named 4-byte planar column IDs (0..15)
comptime COL_LOCAL_X: Int = 0
comptime COL_LOCAL_Y: Int = 1
comptime COL_LOCAL_Z: Int = 2
comptime COL_VEL_X: Int = 3
comptime COL_VEL_Y: Int = 4
comptime COL_VEL_Z: Int = 5
comptime COL_WORLD_X: Int = 6
comptime COL_WORLD_Y: Int = 7
comptime COL_WORLD_Z: Int = 8
comptime COL_SCALE_X: Int = 9
comptime COL_SCALE_Y: Int = 10
comptime COL_SCALE_Z: Int = 11
comptime COL_YAW: Int = 12
comptime COL_PACKED_META: Int = 13  # bits 0..15 = material_id, 16..27 = mesh_asset_id, 28..31 = flags
comptime COL_GPU_SLOT: Int = 14     # full 32-bit GPU scene slot (0xFFFFFFFF = invalid)
comptime COL_DATA_0: Int = 15
comptime MAX_PLANAR_COLS: Int = 16
comptime INVALID_GPU_SLOT: UInt32 = 0xFFFFFFFF

# Full renderable+hierarchy+velocity tier capacities (15 active cols + tile epochs)
comptime SLAB_SMALL_TILES: Int = 1
comptime SLAB_MEDIUM_TILES: Int = 6
comptime SLAB_LARGE_TILES: Int = 28
comptime SLAB_SMALL_CAP: Int = SLAB_SMALL_TILES * TILE_WIDTH
comptime SLAB_MEDIUM_CAP: Int = SLAB_MEDIUM_TILES * TILE_WIDTH
comptime SLAB_LARGE_CAP: Int = SLAB_LARGE_TILES * TILE_WIDTH


@always_inline
def tag_bit(tag_index: Int) -> UInt64:
    """Returns zero-byte tag component bit (0..55) inside lo 64-bit mask without aliasing."""
    var clamped = tag_index if tag_index >= 0 and tag_index < 56 else (tag_index % 56)
    return UInt64(1) << UInt64(Int(COMP_TAG_SHIFT) + clamped)


@always_inline
def align_up_64(n: Int) -> Int:
    return (n + 63) & ~63


@always_inline
def active_col_mask_for_comps(comp_mask: UInt64) -> UInt16:
    """Computes the exact 16-bit planar column bitmask required by core planar components."""
    var m: UInt16 = 0
    if (comp_mask & COMP_TRANSFORM) != 0:
        m |= UInt16(0x0007)
    if (comp_mask & COMP_VELOCITY) != 0:
        m |= UInt16(0x0038)
    if (comp_mask & COMP_WORLD) != 0:
        m |= UInt16(0x01C0)
    if (comp_mask & COMP_RENDER) != 0:
        m |= UInt16(0x7E00)
    if (comp_mask & COMP_DATA) != 0:
        m |= UInt16(1 << COL_DATA_0)
    return m


@always_inline
def slab_bytes_for_layout(
    tile_count: Int,
    planar_col_count: Int,
    blob_bytes_per_ent: Int = 0,
    blob_col_count: Int = 0,
) -> Int:
    """Conservative 64B-aligned byte footprint of a planar+blob SoA chunk (1-tile reuses hdr.slab_max_epoch)."""
    var epoch_bytes = 0 if tile_count <= 1 else align_up_64(tile_count * 4)
    var ent_bytes = tile_count * TILE_WIDTH * 8
    var f32_stride = align_up_64(tile_count * TILE_WIDTH * 4)
    var blob_bytes = tile_count * TILE_WIDTH * blob_bytes_per_ent + blob_col_count * 64
    return SLAB_HEADER_BYTES + epoch_bytes + ent_bytes + planar_col_count * f32_stride + blob_bytes


@always_inline
def slab_tile_epoch_lane_bytes(tile_count: Int) -> Int:
    """Bytes for one per-tile UInt32 epoch array (0 for 1-tile slabs that reuse max_epoch)."""
    return 0 if tile_count <= 1 else align_up_64(tile_count * 4)


@always_inline
def slab_epoch_section_bytes(tile_count: Int, blob_col_count: Int) -> Int:
    """Total 64B-aligned byte span of per-slot tile epochs and extra slot (max, uniform) metadata."""
    var lane = slab_tile_epoch_lane_bytes(tile_count)
    if blob_col_count <= 1:
        return lane
    return blob_col_count * lane + align_up_64((blob_col_count - 1) * 8)


@always_inline
def pack_planar_slot_meta(leaf_count: Int, sum_leaf_bytes: Int, min_leaf_shift: Int = 0) -> UInt16:
    """Packs (leaf_count - 1) in bits 12..15, min_leaf_shift in bits 8..9, sum_leaf_bytes in bits 0..7."""
    return UInt16((((leaf_count - 1) & 0xF) << 12) | ((min_leaf_shift & 0x3) << 8) | (sum_leaf_bytes & 0xFF))


@always_inline
def blob_slot_span_bytes(
    entity_capacity: Int,
    slot: Int,
    blob_elem_sizes: SIMD[DType.uint16, 32],
    blob_planar_mask: UInt32 = 0,
) -> Int:
    """Exact 64B-aligned byte span of hot blob or STORAGE_TABLE_PLANAR_SOA slot `slot`."""
    var raw = Int(blob_elem_sizes[slot])
    if ((blob_planar_mask >> UInt32(slot)) & 1) == 0:
        return align_up_64(entity_capacity * raw)
    var leaf_cnt = ((raw >> 12) & 0xF) + 1
    var min_shift = (raw >> 8) & 0x3
    var sum_leaf = raw & 0xFF
    var gran = 64 >> min_shift
    if entity_capacity < gran:
        return leaf_cnt * 64
    return align_up_64(entity_capacity * sum_leaf)


@always_inline
def slab_bytes_for_exact_blobs(
    tile_count: Int,
    planar_col_count: Int,
    blob_col_count: Int,
    blob_elem_sizes: SIMD[DType.uint16, 32],
    blob_planar_mask: UInt32 = 0,
) -> Int:
    """Exact 64B-aligned byte footprint of a planar + dynamic hot blob/planar-SoA chunk for tile_count W=8 tiles."""
    var epoch_bytes = slab_epoch_section_bytes(tile_count, blob_col_count)
    var ent_cap = tile_count * TILE_WIDTH
    var ent_bytes = ent_cap * 8
    var f32_stride = align_up_64(ent_cap * 4)
    var blob_bytes = 0
    for b in range(blob_col_count):
        blob_bytes += blob_slot_span_bytes(ent_cap, b, blob_elem_sizes, blob_planar_mask)
    return SLAB_HEADER_BYTES + epoch_bytes + ent_bytes + planar_col_count * f32_stride + blob_bytes


@always_inline
def max_tiles_for_planar_slab(
    capacity_bytes: Int,
    blob_col_count: Int,
    blob_elem_sizes: SIMD[DType.uint16, 32],
    blob_planar_mask: UInt32,
    gran_tiles: Int,
) -> Int:
    """Largest W=8 tile count (<= 64, multiple of gran_tiles or 1) fitting inside capacity_bytes."""
    var step = max(gran_tiles, 1)
    var best = 1
    var t = step
    while t <= 64:
        if slab_bytes_for_exact_blobs(t, 0, blob_col_count, blob_elem_sizes, blob_planar_mask) <= capacity_bytes:
            best = t
            t += step
        else:
            break
    return best


@always_inline
def cold_slab_bytes_for_layout(
    entity_capacity: Int,
    cold_blob_col_count: Int,
    cold_blob_elem_sizes: SIMD[DType.uint16, 32],
) -> Int:
    """Exact 64B-aligned byte footprint of a sibling cold chunk (pure cold columns, zero duplicated header)."""
    if cold_blob_col_count <= 0 or entity_capacity <= 0:
        return 0
    var total = 0
    for b in range(cold_blob_col_count):
        total += align_up_64(entity_capacity * Int(cold_blob_elem_sizes[b]))
    return max(total, 64)


@always_inline
def max_tiles_for_slab(
    capacity_bytes: Int,
    planar_col_count: Int,
    blob_bytes_per_ent: Int = 0,
    blob_col_count: Int = 0,
) -> Int:
    """Computes maximum W=8 tiles (<= 64) fitting in capacity_bytes with exact 64B alignment."""
    var budget = capacity_bytes - SLAB_HEADER_BYTES - blob_col_count * 64
    if budget <= 128:
        return 1
    var per_tile = 4 + 64 + planar_col_count * 32 + blob_bytes_per_ent * 8
    if per_tile <= 0:
        return 64
    var est = budget // per_tile
    if est > 64:
        est = 64
    if est < 1:
        est = 1
    while est < 64 and slab_bytes_for_layout(est + 1, planar_col_count, blob_bytes_per_ent, blob_col_count) <= capacity_bytes:
        est += 1
    while est > 1 and slab_bytes_for_layout(est, planar_col_count, blob_bytes_per_ent, blob_col_count) > capacity_bytes:
        est -= 1
    return est


@always_inline
def select_slab_bytes(entity_count_hint: Int, bytes_per_entity: Int) -> Int:
    var needed = SLAB_HEADER_BYTES + entity_count_hint * bytes_per_entity
    if needed <= SLAB_SMALL_BYTES:
        return SLAB_SMALL_BYTES
    if needed <= SLAB_MEDIUM_BYTES:
        return SLAB_MEDIUM_BYTES
    return SLAB_LARGE_BYTES


@always_inline
def next_slab_tier_bytes(current_bytes: Int) -> Int:
    if current_bytes < SLAB_MEDIUM_BYTES:
        return SLAB_MEDIUM_BYTES
    if current_bytes < SLAB_LARGE_BYTES:
        return SLAB_LARGE_BYTES
    return 0


@always_inline
def next_fixed_tile_tier(current_tiles: Int) -> Int:
    """Fixed-tile progression: 1 tile (8) -> 8 tiles (64) -> 64 tiles (512)."""
    if current_tiles < CHUNK_TIER_1_TILES:
        return CHUNK_TIER_1_TILES
    if current_tiles < CHUNK_TIER_2_TILES:
        return CHUNK_TIER_2_TILES
    return 0


@always_inline
def tile_bitmask_all(entity_count: Int) -> UInt64:
    var tiles = (entity_count + TILE_WIDTH - 1) >> 3
    if tiles <= 0:
        return 0
    if tiles >= 64:
        return ~UInt64(0)
    return (UInt64(1) << UInt64(tiles)) - 1


@fieldwise_init
struct ColumnDirtyMasks(TrivialRegisterPassable):
    """
    1 bit per W=8 tile (up to 512 entities per chunk).
    Decouples sim/render GPU flush (ch0) from Editor Inspector clears (ch3) with zero contention.
    """
    var changed_sim_mask: UInt64
    var changed_editor_mask: UInt64

    @always_inline
    def mark_tile_written(mut self, tile_index: Int):
        var bit = UInt64(1) << UInt64(tile_index & 63)
        self.changed_sim_mask |= bit
        self.changed_editor_mask |= bit

    @always_inline
    def mark_row_written(mut self, row: Int):
        self.mark_tile_written(row >> 3)

    @always_inline
    def clear_sim(mut self):
        self.changed_sim_mask = 0

    @always_inline
    def clear_editor(mut self):
        self.changed_editor_mask = 0

    @always_inline
    def mark_all_tiles(mut self, entity_count: Int):
        var m = tile_bitmask_all(entity_count)
        if m != 0:
            self.changed_sim_mask |= m
            self.changed_editor_mask |= m


@fieldwise_init
struct SlabHeader(TrivialRegisterPassable):
    """
    128-byte (2 cache lines, 64B-aligned) self-describing chunk header at offset 0 of every SoA chunk.
    - Cache Line 0 (0..63): ALL hot SIMD sweep metadata + O(1) uniform_epoch + slab_max_epoch + dirty_pos.
    - Cache Line 1 (64..127): cold_slab_ptr sibling, ch1_kinematics/ch2_render/cold dirty masks, array index.
    """
    # --- Cache Line 0 (64 B): Hot SIMD Sweep ---
    var next_slab_ptr: UInt64
    var comp_mask: UInt64
    var dirty_pos: ColumnDirtyMasks  # ch0_xform (changed_sim_mask) + ch3_editor (changed_editor_mask)
    var ent_col_bytes: UInt32
    var entity_capacity: UInt16
    var entity_count: UInt16
    var col_stride_64: UInt16
    var active_col_mask: UInt16
    var epoch_col_bytes: UInt16
    var blob_col_count: UInt16
    var slab_max_epoch: UInt32
    var uniform_epoch: UInt32
    var capacity_bytes: UInt32
    var slab_flags: UInt16
    var cold_blob_col_count: UInt16
    # --- Cache Line 1 (64 B): Cold Sibling, Channels 1 & 2, Structural ---
    var prev_slab_ptr: UInt64
    var cold_slab_ptr: UInt64
    var dirty_ch1_kinematics: UInt64
    var dirty_ch2_render: UInt64
    var cold_capacity_bytes: UInt32
    var slab_array_idx: UInt32
    var cold_uniform_epoch: UInt32
    var cold_max_epoch: UInt32
    var dirty_cold_mask: UInt64
    var reserved1: UInt64            # Reserved (keeps SlabHeader strictly 128 B / 2 cache lines)


@always_inline
def slab_header(slab_addr: UInt64) -> Pointer[SlabHeader, MutUntrackedOrigin]:
    return Pointer[SlabHeader, MutUntrackedOrigin](unsafe_from_address=Int(slab_addr))


@always_inline
def slab_col0_block(hdr: SlabHeader) -> UInt8:
    """Returns (SLAB_HEADER_BYTES + epoch_col_bytes + ent_col_bytes) >> 6 for O(1) base offset calculation."""
    return UInt8((SLAB_HEADER_BYTES + Int(hdr.epoch_col_bytes) + Int(hdr.ent_col_bytes)) >> 6)


@always_inline
def slab_tile_epochs(slab_addr: UInt64) -> Pointer[UInt32, MutUntrackedOrigin]:
    """Per-tile (W=8) write epoch array at offset 128 (0.5 B/entity, multi-consumer safe)."""
    return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(slab_addr) + SLAB_HEADER_BYTES)


@always_inline
def slab_col_entity_ids(slab_addr: UInt64) -> Pointer[UInt64, MutUntrackedOrigin]:
    var e_bytes = Int(slab_header(slab_addr)[].epoch_col_bytes)
    return Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(slab_addr) + SLAB_HEADER_BYTES + e_bytes)


@always_inline
def slab_planar_base(slab_addr: UInt64, hdr: SlabHeader) -> Int:
    return Int(slab_addr) + SLAB_HEADER_BYTES + Int(hdr.epoch_col_bytes) + Int(hdr.ent_col_bytes)


@always_inline
def slab_blob_section_base(slab_addr: UInt64, hdr: SlabHeader) -> Int:
    var p_cols = Int(pop_count(hdr.active_col_mask))
    return slab_planar_base(slab_addr, hdr) + p_cols * (Int(hdr.col_stride_64) << 6)


@always_inline
def slab_init_tiles(
    slab_addr: UInt64,
    capacity_bytes: Int,
    tiles: Int,
    comp_mask: UInt64,
    blob_col_count: Int = 0,
    cold_blob_col_count: Int = 0,
    slab_flags: UInt16 = 0,
):
    """Initializes a chunk with an explicit W=8 tile count (1..64) and 64B-aligned column layout."""
    var eff_tiles = min(max(tiles, 1), 64)
    var col_mask = active_col_mask_for_comps(comp_mask)
    var epoch_bytes = slab_epoch_section_bytes(eff_tiles, blob_col_count)
    var ent_bytes = eff_tiles * TILE_WIDTH * 8
    var f32_stride = align_up_64(eff_tiles * TILE_WIDTH * 4)
    var hdr = Pointer[SlabHeader, MutUntrackedOrigin](unsafe_from_address=Int(slab_addr))
    hdr[] = SlabHeader(
        0, comp_mask, ColumnDirtyMasks(0, 0), UInt32(ent_bytes),
        UInt16(eff_tiles * TILE_WIDTH), 0, UInt16(f32_stride >> 6), col_mask,
        UInt16(epoch_bytes), UInt16(blob_col_count), 0, 0,
        UInt32(capacity_bytes), slab_flags, UInt16(cold_blob_col_count),
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    )
    if epoch_bytes > 0:
        var ep = slab_tile_epochs(slab_addr)
        var n_u32 = epoch_bytes >> 2
        var z8 = SIMD[DType.uint32, 8](0)
        var i = 0
        while i + 8 <= n_u32:
            ep.unsafe_store(i, z8)
            i += 8
        while i < n_u32:
            ep[unsafe_offset=i] = 0
            i += 1


@always_inline
def slab_init(
    slab_addr: UInt64,
    capacity_bytes: Int,
    comp_mask: UInt64,
    blob_bytes_per_ent: Int = 0,
    blob_col_count: Int = 0,
    cold_blob_col_count: Int = 0,
    slab_flags: UInt16 = 0,
):
    var col_mask = active_col_mask_for_comps(comp_mask)
    var col_cnt = Int(pop_count(col_mask))
    var tiles = max_tiles_for_slab(capacity_bytes, col_cnt, blob_bytes_per_ent, blob_col_count)
    slab_init_tiles(slab_addr, capacity_bytes, tiles, comp_mask, blob_col_count, cold_blob_col_count, slab_flags)


@always_inline
def slab_get_tile_epoch(slab_addr: UInt64, hdr: SlabHeader, tile: Int) -> UInt32:
    """Exact non-destructive tile epoch: max(hdr.uniform_epoch, tile_epochs[tile])."""
    if Int(hdr.entity_capacity) <= TILE_WIDTH or hdr.epoch_col_bytes == 0:
        return hdr.slab_max_epoch
    var te = slab_tile_epochs(slab_addr)[unsafe_offset=tile]
    return te if te >= hdr.uniform_epoch else hdr.uniform_epoch


@always_inline
def slab_mark_tile_channels(slab_addr: UInt64, tile: Int, channel_mask: UInt32):
    var hdr = slab_header(slab_addr)
    var bit = UInt64(1) << UInt64(tile & 63)
    if (channel_mask & DIRTY_CH_XFORM) != 0:
        hdr[].dirty_pos.changed_sim_mask |= bit
    if (channel_mask & DIRTY_CH_EDITOR) != 0:
        hdr[].dirty_pos.changed_editor_mask |= bit
    if (channel_mask & DIRTY_CH_KINEMATICS) != 0:
        hdr[].dirty_ch1_kinematics |= bit
    if (channel_mask & DIRTY_CH_RENDER) != 0:
        hdr[].dirty_ch2_render |= bit


@always_inline
def slab_get_channel_mask(hdr: SlabHeader, channel_idx: Int) -> UInt64:
    if channel_idx == 0:
        return hdr.dirty_pos.changed_sim_mask
    if channel_idx == 1:
        return hdr.dirty_ch1_kinematics
    if channel_idx == 2:
        return hdr.dirty_ch2_render
    if channel_idx == 3:
        return hdr.dirty_pos.changed_editor_mask
    return hdr.dirty_cold_mask


@always_inline
def slab_clear_channel(slab_addr: UInt64, channel_idx: Int):
    var hdr = slab_header(slab_addr)
    if channel_idx == 0:
        hdr[].dirty_pos.changed_sim_mask = 0
    elif channel_idx == 1:
        hdr[].dirty_ch1_kinematics = 0
        hdr[].slab_flags &= ~SLAB_FLAG_KINEMATICS_ALL
    elif channel_idx == 2:
        hdr[].dirty_ch2_render = 0
    elif channel_idx == 3:
        hdr[].dirty_pos.changed_editor_mask = 0
    else:
        hdr[].dirty_cold_mask = 0


@always_inline
def slab_mark_row_epoch(
    slab_addr: UInt64,
    row: Int,
    epoch: UInt32,
    channel_mask: UInt32 = DIRTY_CH_XFORM | DIRTY_CH_EDITOR,
):
    """Marks requested dirty channels AND per-tile non-destructive multi-consumer epoch."""
    var hdr = slab_header(slab_addr)
    var tile = (row >> 3) & 63
    var bit = UInt64(1) << UInt64(tile)
    if (channel_mask & DIRTY_CH_XFORM) != 0:
        hdr[].dirty_pos.changed_sim_mask |= bit
    if (channel_mask & DIRTY_CH_EDITOR) != 0:
        hdr[].dirty_pos.changed_editor_mask |= bit
    if (channel_mask & DIRTY_CH_KINEMATICS) != 0:
        hdr[].dirty_ch1_kinematics |= bit
    if (channel_mask & DIRTY_CH_RENDER) != 0:
        hdr[].dirty_ch2_render |= bit
    if Int(hdr[].entity_capacity) > TILE_WIDTH and hdr[].epoch_col_bytes > 0:
        var ep = slab_tile_epochs(slab_addr).unsafe_offset(tile)
        ep[] = max(ep[], epoch)
    if epoch > hdr[].slab_max_epoch:
        hdr[].slab_max_epoch = epoch


@always_inline
def slab_mark_all_epochs(
    slab_addr: UInt64,
    entity_count: Int,
    epoch: UInt32,
    channel_mask: UInt32 = DIRTY_CH_XFORM | DIRTY_CH_EDITOR,
):
    """
    O(1) 8-byte uniform epoch update (writes ONLY hdr.uniform_epoch + hdr.slab_max_epoch):
    eliminates 256B per-chunk DRAM write amplification while preserving exact per-tile granularity.
    """
    var hdr = slab_header(slab_addr)
    var m = tile_bitmask_all(entity_count)
    if m != 0:
        if (channel_mask & DIRTY_CH_XFORM) != 0 and (hdr[].dirty_pos.changed_sim_mask & m) != m:
            hdr[].dirty_pos.changed_sim_mask |= m
        if (channel_mask & DIRTY_CH_EDITOR) != 0 and (hdr[].dirty_pos.changed_editor_mask & m) != m:
            hdr[].dirty_pos.changed_editor_mask |= m
        if (channel_mask & DIRTY_CH_KINEMATICS) != 0 and (hdr[].slab_flags & SLAB_FLAG_KINEMATICS_ALL) == 0:
            if (hdr[].dirty_ch1_kinematics & m) != m:
                hdr[].dirty_ch1_kinematics |= m
            if entity_count >= Int(hdr[].entity_capacity):
                hdr[].slab_flags |= SLAB_FLAG_KINEMATICS_ALL
        if (channel_mask & DIRTY_CH_RENDER) != 0 and (hdr[].dirty_ch2_render & m) != m:
            hdr[].dirty_ch2_render |= m
    if epoch > hdr[].uniform_epoch:
        hdr[].uniform_epoch = epoch
    if epoch > hdr[].slab_max_epoch:
        hdr[].slab_max_epoch = epoch


@always_inline
def slab_mark_cold_row_epoch(slab_addr: UInt64, row: Int, epoch: UInt32):
    var hdr = slab_header(slab_addr)
    var tile = (row >> 3) & 63
    hdr[].dirty_cold_mask |= UInt64(1) << UInt64(tile)
    hdr[].dirty_pos.changed_editor_mask |= UInt64(1) << UInt64(tile)
    if epoch > hdr[].cold_max_epoch:
        hdr[].cold_max_epoch = epoch


@always_inline
def slab_mark_cold_all_epochs(slab_addr: UInt64, entity_count: Int, epoch: UInt32):
    var hdr = slab_header(slab_addr)
    var m = tile_bitmask_all(entity_count)
    hdr[].dirty_cold_mask |= m
    if epoch > hdr[].cold_uniform_epoch:
        hdr[].cold_uniform_epoch = epoch
    if epoch > hdr[].cold_max_epoch:
        hdr[].cold_max_epoch = epoch


@always_inline
def slab_has_col(hdr: SlabHeader, col: Int) -> Bool:
    return (hdr.active_col_mask & UInt16(1 << col)) != 0


@always_inline
def slab_col_byte_offset(hdr: SlabHeader, col: Int) -> Int:
    """O(1) 3-instruction planar column byte offset via hardware popcnt."""
    var lower_mask = UInt16((1 << col) - 1)
    var slot = Int(pop_count(hdr.active_col_mask & lower_mask))
    return SLAB_HEADER_BYTES + Int(hdr.epoch_col_bytes) + Int(hdr.ent_col_bytes) + slot * (Int(hdr.col_stride_64) << 6)


@always_inline
def slab_col_f32(slab_addr: UInt64, col: Int) -> Pointer[Float32, MutUntrackedOrigin]:
    var hdr = slab_header(slab_addr)[]
    return Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=Int(slab_addr) + slab_col_byte_offset(hdr, col))


@always_inline
def slab_col_u32(slab_addr: UInt64, col: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
    var hdr = slab_header(slab_addr)[]
    return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(slab_addr) + slab_col_byte_offset(hdr, col))


@always_inline
def slab_blob_col_addr(
    slab_addr: UInt64,
    hdr: SlabHeader,
    blob_slot: Int,
    blob_elem_sizes: SIMD[DType.uint16, 32],
    blob_planar_mask: UInt32 = 0,
) -> UInt64:
    """Computes 64B-aligned byte address of hot dynamic blob or STORAGE_TABLE_PLANAR_SOA column `blob_slot`."""
    var cap = Int(hdr.entity_capacity)
    var off = slab_blob_section_base(slab_addr, hdr)
    for b in range(blob_slot):
        off += blob_slot_span_bytes(cap, b, blob_elem_sizes, blob_planar_mask)
    return UInt64(off)


# Column base of a cold component whose chunk was never allocated: present in the archetype, every row zero.
comptime COLD_UNWRITTEN: UInt64 = 1


@always_inline
def cold_slab_col_addr(
    cold_slab_addr: UInt64,
    entity_capacity: Int,
    cold_slot: Int,
    cold_elem_sizes: SIMD[DType.uint16, 32],
) -> UInt64:
    """Computes 64B-aligned byte address of cold sibling column `cold_slot` inside `cold_slab_addr`."""
    var off = Int(cold_slab_addr)
    for b in range(cold_slot):
        off += align_up_64(entity_capacity * Int(cold_elem_sizes[b]))
    return UInt64(off)


@always_inline
def pack_render_meta(material_id: UInt32, mesh_asset_id: UInt32 = 0, flags: UInt32 = 0) -> UInt32:
    return (material_id & 0xFFFF) | ((mesh_asset_id & 0xFFF) << 16) | ((flags & 0xF) << 28)


@always_inline
def unpack_material_id(meta: UInt32) -> UInt32:
    return meta & 0xFFFF


@always_inline
def unpack_mesh_asset_id(meta: UInt32) -> UInt32:
    return (meta >> 16) & 0xFFF


@always_inline
def unpack_render_flags(meta: UInt32) -> UInt32:
    return (meta >> 28) & 0xF


@always_inline
def slab_load_tile(slab_addr: UInt64, col: Int, tile_idx: Int) -> TileF32:
    var p = slab_col_f32(slab_addr, col)
    return p.unsafe_load[width=TILE_WIDTH](tile_idx * TILE_WIDTH)


@always_inline
def slab_store_tile(slab_addr: UInt64, col: Int, tile_idx: Int, v: TileF32):
    var p = slab_col_f32(slab_addr, col)
    p.unsafe_store(tile_idx * TILE_WIDTH, v)


@always_inline
def pop_next_dirty_tile(mut mask: UInt64) -> Int:
    """Hardware CTZ sparse tile iterator: O(1) per dirty 8-entity tile."""
    var idx = Int(count_trailing_zeros(mask))
    mask &= mask - 1
    return idx


@always_inline
def integrate_position_soa_tile(
    mut px: TileF32,
    mut py: TileF32,
    mut pz: TileF32,
    vx: TileF32,
    vy: TileF32,
    vz: TileF32,
    dt: Float32,
    mut dirty: ColumnDirtyMasks,
    tile_index: Int,
):
    """W=8 planar FMA velocity integration + 1-bit dual dirty tile marking."""
    var vdt = TileF32(dt)
    px = vx.fma(vdt, px)
    py = vy.fma(vdt, py)
    pz = vz.fma(vdt, pz)
    dirty.mark_tile_written(tile_index)


def verify_slab_layouts():
    comptime assert size_of[ColumnDirtyMasks]() == 16, "ColumnDirtyMasks must be 16 bytes"
    comptime assert size_of[SlabHeader]() == 128, "SlabHeader must be 128 bytes (2 cache lines)"
    comptime assert CHUNK_TIER_0_TILES == 1 and CHUNK_TIER_1_TILES == 8 and CHUNK_TIER_2_TILES == 64
    comptime assert slab_bytes_for_layout(SLAB_SMALL_TILES, 12) <= SLAB_SMALL_BYTES
    comptime assert slab_bytes_for_layout(SLAB_SMALL_TILES, 15) <= SLAB_SMALL_2K_BYTES
    comptime assert max_tiles_for_slab(SLAB_MEDIUM_BYTES, 15) == SLAB_MEDIUM_TILES
    comptime assert slab_bytes_for_layout(SLAB_MEDIUM_TILES, 15) <= SLAB_MEDIUM_BYTES
    comptime assert max_tiles_for_slab(SLAB_LARGE_BYTES, 15) == SLAB_LARGE_TILES
    comptime assert slab_bytes_for_layout(SLAB_LARGE_TILES, 15) <= SLAB_LARGE_BYTES
    comptime assert max_tiles_for_slab(SLAB_LARGE_BYTES, 6) >= 60
    comptime assert max_tiles_for_slab(SLAB_SMALL_BYTES, 1) >= 6
    comptime assert max_tiles_for_slab(SLAB_LARGE_BYTES, 0, 112, 4) >= 14
