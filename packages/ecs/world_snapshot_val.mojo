from std.bit import count_trailing_zeros, pop_count
from std.sys import size_of
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.registry import (
    STORAGE_TABLE_BLOB,
    STORAGE_TABLE_COLD,
    STORAGE_TABLE_PLANAR_SOA,
    STORAGE_SPARSE_SET,
    MAX_COMPONENTS,
    CompMask256,
)
from ecs.sparse_rel import (
    MAX_SPARSE_POOLS,
    MAX_RELATION_TYPES,
    RelationEdge,
    RelationTypeDesc,
)
from ecs.slab import (
    MAX_BLOB_COLS_PER_ARCH,
    MAX_BYTES_PER_ENTITY,
    MAX_PLANAR_COLS,
    DIRTY_CH_XFORM,
    DIRTY_CH_RENDER,
    DIRTY_CH_EDITOR,
    COMP_RENDER,
    COMP_HIERARCHY,
    COL_SCALE_X,
    COL_SCALE_Y,
    COL_SCALE_Z,
    COL_PACKED_META,
    COL_GPU_SLOT,
    INVALID_GPU_SLOT,
    slab_header,
    slab_col0_block,
    slab_col_entity_ids,
    slab_col_f32,
    slab_col_u32,
    slab_mark_row_epoch,
    pack_render_meta,
)
from ecs.archetype import (
    INVALID_ENTITY,
    MAX_ARCHETYPES,
    MAX_DEPTH_LEVELS,
    OBS_ON_ADD,
    EntityRecord,
    Archetype,
    make_depth_alive,
    entity_index,
    entity_generation,
)
from ecs.world_core import (
    SNAPSHOT_MAGIC,
    EcsWorld,
    ecs_is_alive,
    _fire_observers,
    _fire_comp_lifecycle,
    _fire_lo_comp_lifecycles,
)
from ecs.world_arena import _find_archetype_256
from ecs.world_chunk import _ensure_slab_capacity
from ecs.world_storage import _ensure_wave_slots, _find_exclusive_target
from ecs.world_hierarchy import _depth_bucket_add, _detach_hierarchy_node

comptime SNAPSHOT_VERSION: UInt32 = 2
comptime SNAP_FLAG_HAS_BLOBS: UInt32 = 1 << 0
comptime SNAP_FLAG_HAS_SPARSE: UInt32 = 1 << 1
comptime SNAP_FLAG_HAS_RELATIONS: UInt32 = 1 << 2
comptime SNAP_FLAG_EXACT_HANDLES: UInt32 = 1 << 3
comptime SNAP_FLAG_HAS_GENERATIONS: UInt32 = 1 << 4
comptime SNAP_FLAG_HAS_SCHEMAS: UInt32 = 1 << 5
comptime SNAP_FLAG_ALL_VALID: UInt32 = 0x3F
# Schema entry: u32 id, u64 hash, u16 size, u16 align, u8 storage kind, u8 leaf count, u16 layout flags,
# then per leaf of a planar component: u8 size, u8 0, u16 struct offset.
comptime SNAP_SCHEMA_BYTES: UInt64 = 20
comptime MAX_SNAP_SRC_ENTITY_IDX: UInt32 = 1048576
comptime MAX_SNAP_REL_EDGES: UInt32 = 16777216
comptime CHILDOF_NAME_HASH: UInt64 = 0x4348494C444F46
comptime ISA_NAME_HASH: UInt64 = 0x4953415F50524546


@always_inline
def _align_up_4(n: UInt64) -> UInt64:
    return (n + 3) & ~UInt64(3)


@always_inline
def _write_u64_align4(addr: UInt64, val: UInt64):
    """Writes UInt64 as two 4-byte aligned UInt32 halves (zero misaligned UInt64 access)."""
    var p = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(addr))
    p[unsafe_offset=0] = UInt32(val & 0xFFFFFFFF)
    p[unsafe_offset=1] = UInt32(val >> 32)


@always_inline
def _read_u64_align4(addr: UInt64) -> UInt64:
    """Reads UInt64 as two 4-byte aligned UInt32 halves (zero misaligned UInt64 access)."""
    var p = Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(addr))
    return UInt64(p[unsafe_offset=0]) | (UInt64(p[unsafe_offset=1]) << 32)


@always_inline
def _write_u32(addr: UInt64, val: UInt32):
    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(addr))[] = val


@always_inline
def _read_u32(addr: UInt64) -> UInt32:
    return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(addr))[]


@always_inline
def _write_u16(addr: UInt64, val: UInt16):
    Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(addr))[] = val


@always_inline
def _read_u16(addr: UInt64) -> UInt16:
    return Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(addr))[]


@always_inline
def _write_u8(addr: UInt64, val: UInt8):
    Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(addr))[] = val


@always_inline
def _read_u8(addr: UInt64) -> UInt8:
    return Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(addr))[]


@always_inline
def _schema_entry_bytes(entry: UInt64) -> UInt64:
    return SNAP_SCHEMA_BYTES + UInt64(_read_u8(entry + 17)) * 4


@fieldwise_init
struct SnapshotValResult(TrivialRegisterPassable):
    """Validated binary snapshot Pass-1 metadata (rc == 0 on success, < 0 on atomic rejection)."""
    var rc: Int32
    var arch_cnt: Int32
    var total_ents: UInt32
    var saved_epoch: UInt32
    var section_flags: UInt32
    var max_src_idx: UInt32
    var sparse_sec_cnt: UInt32
    var rel_type_cnt: UInt32
    var rel_edge_cnt: UInt32
    var render_ents: UInt32
    var snap_next_idx: UInt32

    @staticmethod
    @always_inline
    def err(code: Int32) -> Self:
        return Self(code, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)


def _validate_blob_descs_p1(
    in_buf_addr: UInt64,
    off: UInt64,
    count: Int,
    expected_kind: UInt8,
    arch_mask: CompMask256,
    mut seen_in_arch: CompMask256,
    p1_kind: Pointer[UInt8, MutUntrackedOrigin],
    p1_size: Pointer[UInt16, MutUntrackedOrigin],
) -> Bool:
    var total_ent_bytes = 0
    for i in range(count):
        var d_off = off + UInt64(i * 4)
        var cid = Int(_read_u8(in_buf_addr + d_off))
        var eb = Int(_read_u16(in_buf_addr + d_off + 2))
        if cid < 64 or cid >= MAX_COMPONENTS or eb <= 0:
            return False
        if not arch_mask.has(cid) or seen_in_arch.has(cid):
            return False
        seen_in_arch = seen_in_arch.with_bit(cid)
        total_ent_bytes += eb
        if total_ent_bytes > MAX_BYTES_PER_ENTITY:
            return False
        var k_prev = p1_kind[unsafe_offset=cid]
        if k_prev != 0:
            if k_prev != expected_kind or Int(p1_size[unsafe_offset=cid]) != eb:
                return False
        else:
            p1_kind[unsafe_offset=cid] = expected_kind
            p1_size[unsafe_offset=cid] = UInt16(eb)
    return True


def _scan_mask_word_p1(
    word: UInt64,
    base_cid: Int,
    p1_kind: Pointer[UInt8, MutUntrackedOrigin],
    p1_size: Pointer[UInt16, MutUntrackedOrigin],
    mut hot_cnt: Int,
    mut hot_bytes: Int,
    mut cold_cnt: Int,
    mut cold_bytes: Int,
) -> Bool:
    var rem = word
    while rem != 0:
        var bit = Int(count_trailing_zeros(rem))
        rem &= rem - 1
        var cid = base_cid + bit
        var sk = p1_kind[unsafe_offset=cid]
        var sz = Int(p1_size[unsafe_offset=cid])
        if sk == STORAGE_TABLE_BLOB:
            if hot_cnt >= MAX_BLOB_COLS_PER_ARCH or sz <= 0:
                return False
            hot_bytes += sz
            if hot_bytes > MAX_BYTES_PER_ENTITY:
                return False
            hot_cnt += 1
        elif sk == STORAGE_TABLE_COLD:
            if cold_cnt >= MAX_BLOB_COLS_PER_ARCH or sz <= 0:
                return False
            cold_bytes += sz
            if cold_bytes > MAX_BYTES_PER_ENTITY:
                return False
            cold_cnt += 1
    return True


def _map_exact_handles(
    in_buf_addr: UInt64, val: SnapshotValResult, ent_map: Pointer[UInt64, MutUntrackedOrigin],
    slot_owners: Pointer[UInt64, MutUntrackedOrigin], mut has_slots: Bool,
) -> Bool:
    """Fills index -> handle and GPU slot -> handle. False if two rows share either one, or a slot is out of range.

    Pass 1 checked the column spans. Render slots are either all assigned or, in a world without a slot table, all unassigned.
    """
    var slotted: UInt32 = 0
    var unslotted: UInt32 = 0
    var off: UInt64 = 32
    for _ in range(Int(val.arch_cnt)):
        var render = (_read_u64_align4(in_buf_addr + off) & COMP_RENDER) != 0
        var cn = Int(_read_u32(in_buf_addr + off + 40))
        var cm = _read_u16(in_buf_addr + off + 44)
        var descs = Int(_read_u8(in_buf_addr + off + 46)) + Int(_read_u8(in_buf_addr + off + 47))
        var desc_off = off + 48
        off = desc_off + UInt64(descs * 4)
        if cn == 0:
            continue
        var lower = Int(pop_count(cm & UInt16((1 << COL_GPU_SLOT) - 1)))
        var slots = in_buf_addr + off + UInt64(cn * (8 + 4 * lower))
        for k in range(cn):
            var raw_e = _read_u64_align4(in_buf_addr + off + UInt64(k * 8))
            var sidx = Int(raw_e & 0xFFFFFFFF)
            if ent_map[unsafe_offset=sidx] != 0:
                return False
            ent_map[unsafe_offset=sidx] = raw_e
            if render:
                var slot = _read_u32(slots + UInt64(k * 4))
                if slot == INVALID_GPU_SLOT:
                    unslotted += 1
                    continue
                if slot >= val.render_ents or slot_owners[unsafe_offset=Int(slot)] != 0:
                    return False
                slot_owners[unsafe_offset=Int(slot)] = raw_e
                slotted += 1
        off += UInt64(cn * 8) + UInt64(cn * Int(pop_count(cm)) * 4)
        for d in range(descs):
            off += _align_up_4(UInt64(cn) * UInt64(_read_u16(in_buf_addr + desc_off + UInt64(d * 4) + 2)))
    has_slots = slotted != 0
    return slotted == 0 or unslotted == 0


def _snapshot_validate_pass1(
    world: EcsWorld,
    in_buf_addr: UInt64,
    buf_bytes: UInt64,
    migrate_add_mask: UInt64,
    replace_existing: Bool,
) -> SnapshotValResult:
    """
    Zero-mutation Pass-1 validator covering:
    - Header magic/version/flags/entity & archetype budgets
    - Unified 256-entry intra-snapshot + existing-world (storage_kind, size_bytes) table
    - Cross-archetype (w1, w2, w3) parity against blob/cold descriptors & MAX_BLOB_COLS_PER_ARCH/MAX_BYTES_PER_ENTITY
    - Duplicate/conflicting sparse component IDs and MAX_SPARSE_POOLS / MAX_RELATION_TYPES budgets
    - Overflow-safe byte bounds across every section.
    `_snapshot_match_schemas` has already checked the entries of the schema section.
    """
    if in_buf_addr == 0 or buf_bytes < 44:
        return SnapshotValResult.err(-1)
    if _read_u64_align4(in_buf_addr) != SNAPSHOT_MAGIC:
        return SnapshotValResult.err(-2)
    if _read_u32(in_buf_addr + 8) != SNAPSHOT_VERSION:
        return SnapshotValResult.err(-2)
    var arch_cnt_u32 = _read_u32(in_buf_addr + 12)
    var total_ents_hdr = _read_u32(in_buf_addr + 16)
    var saved_epoch = _read_u32(in_buf_addr + 20)
    var section_flags = _read_u32(in_buf_addr + 24)
    var schemas_off = UInt64(_read_u32(in_buf_addr + 28))
    var has_schemas = (section_flags & SNAP_FLAG_HAS_SCHEMAS) != 0
    if (schemas_off != 0 and not has_schemas) or (section_flags & ~SNAP_FLAG_ALL_VALID) != 0:
        return SnapshotValResult.err(-2)

    var max_live = UInt64(world.max_entities - 1) if world.max_entities > 0 else UInt64(0)
    if arch_cnt_u32 > UInt32(MAX_ARCHETYPES) or UInt64(total_ents_hdr) > max_live:
        return SnapshotValResult.err(-3)
    # Replacement retains schemas, pools and relation types, but clears entities and archetypes.
    var live = UInt64(0) if replace_existing else UInt64(world.alive_entity_count)
    if live + UInt64(total_ents_hdr) > max_live:
        return SnapshotValResult.err(-4)

    var exact_handles = (section_flags & SNAP_FLAG_EXACT_HANDLES) != 0
    if exact_handles and live != 0:
        return SnapshotValResult.err(-4)

    # Seed unified 256-entry component schema table from existing world (raw pointers avoid debug_assert CRT deps)
    var p1_kind_arr = Array[UInt8, MAX_COMPONENTS](fill=0)
    var p1_size_arr = Array[UInt16, MAX_COMPONENTS](fill=0)
    var p1_sparse_arr = Array[UInt8, MAX_COMPONENTS](fill=0)
    var p1_kind = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(p1_kind_arr.unsafe_ptr()))
    var p1_size = Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=Int(p1_size_arr.unsafe_ptr()))
    var p1_sparse_seen = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(p1_sparse_arr.unsafe_ptr()))
    var descs_chk = world.comp_descs()
    var pools_chk = world.sparse_pools()
    for cid in range(64, MAX_COMPONENTS):
        var cd = descs_chk[unsafe_offset=cid]
        if cd.name_hash != 0:
            p1_kind[unsafe_offset=cid] = STORAGE_TABLE_BLOB if cd.storage_kind == STORAGE_TABLE_PLANAR_SOA else cd.storage_kind
            if cd.storage_kind == STORAGE_SPARSE_SET and cd.sparse_pool_idx >= 0:
                p1_size[unsafe_offset=cid] = pools_chk[unsafe_offset=Int(cd.sparse_pool_idx)].elem_bytes
            else:
                p1_size[unsafe_offset=cid] = cd.size_bytes

    # Components that the load will register take their kind and size from the schema section
    var new_sparse_needed = 0
    if has_schemas:
        var entry = in_buf_addr + schemas_off + 4
        for _ in range(Int(_read_u32(in_buf_addr + schemas_off))):
            var cid = Int(_read_u32(entry))
            if p1_kind[unsafe_offset=cid] == 0:
                var kind = _read_u8(entry + 16)
                p1_kind[unsafe_offset=cid] = STORAGE_TABLE_BLOB if kind == STORAGE_TABLE_PLANAR_SOA else kind
                p1_size[unsafe_offset=cid] = _read_u16(entry + 12)
                if kind == STORAGE_SPARSE_SET:
                    new_sparse_needed += 1
            entry += _schema_entry_bytes(entry)

    var has_ent_ids = exact_handles or (section_flags & (SNAP_FLAG_HAS_SPARSE | SNAP_FLAG_HAS_RELATIONS)) != 0
    var arch_cnt = Int(arch_cnt_u32)
    var valid_col_bits = UInt16((1 << MAX_PLANAR_COLS) - 1)
    var arch_hdr_arr = Array[UInt64, MAX_ARCHETYPES](fill=0)
    var arch_hdr_offs = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(arch_hdr_arr.unsafe_ptr()))
    var scan_off: UInt64 = 32
    var sum_ents: UInt64 = 0
    var render_ents: UInt32 = 0
    var new_archs_needed = 0
    var max_src_idx: UInt32 = 0

    # Pass 1A: Bounds + per-archetype descriptor registration into unified p1_kind/p1_size table
    for a in range(arch_cnt):
        if buf_bytes - scan_off < 48:
            return SnapshotValResult.err(-3)
        arch_hdr_offs[unsafe_offset=a] = scan_off
        var w0 = _read_u64_align4(in_buf_addr + scan_off)
        var w1 = _read_u64_align4(in_buf_addr + scan_off + 8)
        var w2 = _read_u64_align4(in_buf_addr + scan_off + 16)
        var w3 = _read_u64_align4(in_buf_addr + scan_off + 24)
        var pf_s = _read_u64_align4(in_buf_addr + scan_off + 32)
        var n_ent_u32 = _read_u32(in_buf_addr + scan_off + 40)
        var src_col_mask = _read_u16(in_buf_addr + scan_off + 44)
        var h_blobs = Int(_read_u8(in_buf_addr + scan_off + 46))
        var c_blobs = Int(_read_u8(in_buf_addr + scan_off + 47))
        scan_off += 48

        if h_blobs > MAX_BLOB_COLS_PER_ARCH or c_blobs > MAX_BLOB_COLS_PER_ARCH:
            return SnapshotValResult.err(-3)
        if (src_col_mask & ~valid_col_bits) != 0:
            return SnapshotValResult.err(-3)
        if UInt64(n_ent_u32) > max_live:
            return SnapshotValResult.err(-3)
        sum_ents += UInt64(n_ent_u32)
        if sum_ents > UInt64(total_ents_hdr):
            return SnapshotValResult.err(-3)

        if exact_handles and n_ent_u32 > 0 and (w0 & COMP_RENDER) != 0:
            if (src_col_mask & UInt16(1 << COL_GPU_SLOT)) == 0:
                return SnapshotValResult.err(-5)
            render_ents += n_ent_u32

        var desc_bytes = UInt64((h_blobs + c_blobs) * 4)
        if desc_bytes > buf_bytes - scan_off:
            return SnapshotValResult.err(-3)
        var h_desc_off = scan_off
        var c_desc_off = scan_off + UInt64(h_blobs * 4)
        var arch_m = CompMask256(w0, w1, w2, w3)
        var seen_in_arch = CompMask256.zero()
        if not _validate_blob_descs_p1(
            in_buf_addr, h_desc_off, h_blobs, STORAGE_TABLE_BLOB, arch_m, seen_in_arch, p1_kind, p1_size
        ):
            return SnapshotValResult.err(-5)
        if not _validate_blob_descs_p1(
            in_buf_addr, c_desc_off, c_blobs, STORAGE_TABLE_COLD, arch_m, seen_in_arch, p1_kind, p1_size
        ):
            return SnapshotValResult.err(-5)
        scan_off += desc_bytes

        if n_ent_u32 > 0:
            if has_ent_ids:
                if exact_handles:
                    var eid_b = UInt64(n_ent_u32) * 8
                    if eid_b > buf_bytes - scan_off:
                        return SnapshotValResult.err(-3)
                    for k in range(Int(n_ent_u32)):
                        var raw_eid = _read_u64_align4(in_buf_addr + scan_off + UInt64(k * 8))
                        var sidx = UInt32(raw_eid & 0xFFFFFFFF)
                        if sidx == 0 or sidx >= world.max_entities or (raw_eid >> 63) != 0:
                            return SnapshotValResult.err(-3)
                        if sidx > max_src_idx:
                            max_src_idx = sidx
                    scan_off += eid_b
                else:
                    var eid_b = UInt64(n_ent_u32) * 4
                    if eid_b > buf_bytes - scan_off:
                        return SnapshotValResult.err(-3)
                    for k in range(Int(n_ent_u32)):
                        var sidx = _read_u32(in_buf_addr + scan_off + UInt64(k * 4))
                        if sidx == 0 or sidx > max(MAX_SNAP_SRC_ENTITY_IDX, UInt32(world.max_entities)):
                            return SnapshotValResult.err(-3)
                        if sidx > max_src_idx:
                            max_src_idx = sidx
                    scan_off += eid_b

            var p_bytes = UInt64(n_ent_u32) * UInt64(pop_count(src_col_mask)) * 4
            if p_bytes > buf_bytes - scan_off:
                return SnapshotValResult.err(-3)
            scan_off += p_bytes

            for b in range(h_blobs):
                var eb = UInt64(_read_u16(in_buf_addr + h_desc_off + UInt64(b * 4) + 2))
                var ab = _align_up_4(UInt64(n_ent_u32) * eb)
                if ab > buf_bytes - scan_off:
                    return SnapshotValResult.err(-3)
                scan_off += ab
            for cb in range(c_blobs):
                var eb = UInt64(_read_u16(in_buf_addr + c_desc_off + UInt64(cb * 4) + 2))
                var ab = _align_up_4(UInt64(n_ent_u32) * eb)
                if ab > buf_bytes - scan_off:
                    return SnapshotValResult.err(-3)
                scan_off += ab

        if not replace_existing and (exact_handles or n_ent_u32 > 0):
            if _find_archetype_256(world, w0 | migrate_add_mask, w1, w2, w3, pf_s) < 0:
                new_archs_needed += 1

    if sum_ents != UInt64(total_ents_hdr):
        return SnapshotValResult.err(-3)
    if not replace_existing and Int(world.archetype_count) + new_archs_needed > MAX_ARCHETYPES:
        return SnapshotValResult.err(-4)

    # Pass 1B: Cross-archetype (w1, w2, w3) validation against finalized p1_kind/p1_size table
    # Guarantees _find_or_create_archetype_256 in Pass 2 NEVER fails blob/byte limits mid-restore!
    for a in range(arch_cnt):
        var a_off = arch_hdr_offs[unsafe_offset=a]
        var w1 = _read_u64_align4(in_buf_addr + a_off + 8)
        var w2 = _read_u64_align4(in_buf_addr + a_off + 16)
        var w3 = _read_u64_align4(in_buf_addr + a_off + 24)
        var h_blobs = Int(_read_u8(in_buf_addr + a_off + 46))
        var c_blobs = Int(_read_u8(in_buf_addr + a_off + 47))
        var got_h = 0
        var got_hb = 0
        var got_c = 0
        var got_cb = 0
        if not _scan_mask_word_p1(w1, 64, p1_kind, p1_size, got_h, got_hb, got_c, got_cb):
            return SnapshotValResult.err(-5)
        if not _scan_mask_word_p1(w2, 128, p1_kind, p1_size, got_h, got_hb, got_c, got_cb):
            return SnapshotValResult.err(-5)
        if not _scan_mask_word_p1(w3, 192, p1_kind, p1_size, got_h, got_hb, got_c, got_cb):
            return SnapshotValResult.err(-5)
        if got_h != h_blobs or got_c != c_blobs:
            return SnapshotValResult.err(-5)

    # Pass 1C: Trailing Section Counts + SparsePool deduplication & schema conflict validation
    if buf_bytes - scan_off < 12:
        return SnapshotValResult.err(-3)
    var sparse_sec_cnt = _read_u32(in_buf_addr + scan_off)
    var rel_type_cnt = _read_u32(in_buf_addr + scan_off + 4)
    var rel_edge_cnt = _read_u32(in_buf_addr + scan_off + 8)
    scan_off += 12
    if (
        sparse_sec_cnt > UInt32(MAX_SPARSE_POOLS)
        or rel_type_cnt > UInt32(MAX_RELATION_TYPES)
        or rel_edge_cnt > MAX_SNAP_REL_EDGES
    ):
        return SnapshotValResult.err(-3)
    if (sparse_sec_cnt > 0 or rel_edge_cnt > 0) and not has_ent_ids:
        return SnapshotValResult.err(-3)

    for _ in range(Int(sparse_sec_cnt)):
        if buf_bytes - scan_off < 16:
            return SnapshotValResult.err(-3)
        var sp_cid = Int(_read_u16(in_buf_addr + scan_off + 8))
        var sp_eb = Int(_read_u16(in_buf_addr + scan_off + 10))
        var sp_cnt = _read_u32(in_buf_addr + scan_off + 12)
        scan_off += 16
        if sp_cid < 64 or sp_cid >= MAX_COMPONENTS or sp_eb < 1 or sp_eb > MAX_BYTES_PER_ENTITY:
            return SnapshotValResult.err(-3)
        if UInt64(sp_cnt) > UInt64(total_ents_hdr):
            return SnapshotValResult.err(-3)
        if p1_sparse_seen[unsafe_offset=sp_cid] != 0:
            return SnapshotValResult.err(-5)
        p1_sparse_seen[unsafe_offset=sp_cid] = 1
        var k_prev = p1_kind[unsafe_offset=sp_cid]
        if k_prev != 0:
            if k_prev != STORAGE_SPARSE_SET or Int(p1_size[unsafe_offset=sp_cid]) != sp_eb:
                return SnapshotValResult.err(-5)
        else:
            p1_kind[unsafe_offset=sp_cid] = STORAGE_SPARSE_SET
            p1_size[unsafe_offset=sp_cid] = UInt16(sp_eb)
            new_sparse_needed += 1
        var entry_b = 8 + _align_up_4(UInt64(sp_eb))
        var payload_b = UInt64(sp_cnt) * entry_b
        if payload_b > buf_bytes - scan_off:
            return SnapshotValResult.err(-3)
        scan_off += payload_b
    if Int(world.sparse_pool_count) + new_sparse_needed > MAX_SPARSE_POOLS:
        return SnapshotValResult.err(-4)

    # Pass 1D: RelationStore bounds + MAX_RELATION_TYPES budget validation
    var rel_bytes = UInt64(rel_type_cnt) * 16 + UInt64(rel_edge_cnt) * 16
    if rel_bytes > buf_bytes - scan_off:
        return SnapshotValResult.err(-3)
    if rel_edge_cnt > 0 and rel_type_cnt == 0:
        return SnapshotValResult.err(-3)
    if rel_type_cnt > 0 or rel_edge_cnt > 0:
        var has_rel_store = world.relations.types_ptr != 0
        var base_rel_types = Int(world.relations.type_count) if has_rel_store else 2
        var seen_nh_arr = Array[UInt64, MAX_RELATION_TYPES](fill=0)
        var seen_nh = Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=Int(seen_nh_arr.unsafe_ptr()))
        var seen_nh_cnt = 0
        var new_rel_needed = 0
        for _ in range(Int(rel_type_cnt)):
            var nh = _read_u64_align4(in_buf_addr + scan_off)
            var src_rid = _read_u32(in_buf_addr + scan_off + 12)
            scan_off += 16
            if nh == 0 or src_rid < 1 or src_rid > UInt32(MAX_RELATION_TYPES):
                return SnapshotValResult.err(-3)
            var exists = False
            if has_rel_store:
                var existing_t = Pointer[RelationTypeDesc, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.types_ptr))
                for e_t in range(Int(world.relations.type_count)):
                    if existing_t[unsafe_offset=e_t].name_hash == nh:
                        exists = True
                        break
            elif nh == CHILDOF_NAME_HASH or nh == ISA_NAME_HASH:
                exists = True
            if not exists:
                for s_i in range(seen_nh_cnt):
                    if seen_nh[unsafe_offset=s_i] == nh:
                        exists = True
                        break
            if not exists:
                if base_rel_types + new_rel_needed >= MAX_RELATION_TYPES:
                    return SnapshotValResult.err(-4)
                seen_nh[unsafe_offset=seen_nh_cnt] = nh
                seen_nh_cnt += 1
                new_rel_needed += 1
        _ = seen_nh_arr.unsafe_ptr()
    scan_off += UInt64(rel_edge_cnt) * 16

    var snap_next_idx: UInt32 = 0
    if (section_flags & SNAP_FLAG_HAS_GENERATIONS) != 0:
        if UInt64(4) > buf_bytes - scan_off:
            return SnapshotValResult.err(-3)
        snap_next_idx = _read_u32(in_buf_addr + scan_off)
        scan_off += 4
        if snap_next_idx < 1 or snap_next_idx > world.max_entities:
            return SnapshotValResult.err(-3)
        var gen_bytes = UInt64(snap_next_idx - 1) * 4
        if gen_bytes > buf_bytes - scan_off:
            return SnapshotValResult.err(-3)
        scan_off += gen_bytes
    if has_schemas and schemas_off != scan_off:
        return SnapshotValResult.err(-3)

    _ = p1_kind_arr.unsafe_ptr()
    _ = p1_size_arr.unsafe_ptr()
    _ = p1_sparse_arr.unsafe_ptr()
    _ = arch_hdr_arr.unsafe_ptr()
    return SnapshotValResult(
        0, Int32(arch_cnt), total_ents_hdr, saved_epoch, section_flags,
        max_src_idx, sparse_sec_cnt, rel_type_cnt, rel_edge_cnt, render_ents, snap_next_idx,
    )


def _has_childof_child(world: EcsWorld, entity_idx: Int) -> Bool:
    if world.childof_rel_id == 0 or world.relations.edges_ptr == 0:
        return False
    var edges = Pointer[RelationEdge, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.edges_ptr))
    var cur = Int(Pointer[Int32, MutUntrackedOrigin](unsafe_from_address=Int(world.relations.tgt_head_ptr))[unsafe_offset=entity_idx])
    while cur >= 0:
        if edges[unsafe_offset=cur].rel_id == world.childof_rel_id:
            return True
        cur = Int(edges[unsafe_offset=cur].next_tgt_edge)
    return False


def _rebuild_restored_hierarchy_buckets(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
):
    """Rebuilds depth buckets & wave_slots for restored COMP_HIERARCHY entities and both ends of every ChildOf edge."""
    if not _ensure_wave_slots(world, alloc_fn):
        return
    var arch_cnt = Int(world.archetype_count)
    var archs = world.archetypes()
    var ents = world.entities()
    var ws_arr = world.wave_slots()
    for a in range(arch_cnt):
        var arch = archs[unsafe_offset=a]
        var tagged = (arch.comp_mask & COMP_HIERARCHY) != 0
        var cur = arch.head_slab_ptr
        while cur != 0:
            var sh = slab_header(cur)[]
            var n_e = Int(sh.entity_count)
            var eids = slab_col_entity_ids(cur)
            for r in range(n_e):
                var eid = eids[unsafe_offset=r]
                var eidx = Int(entity_index(eid))
                var par = _find_exclusive_target(world, eid, world.childof_rel_id)
                if ws_arr[unsafe_offset=eidx] != 0:
                    if par == INVALID_ENTITY or ents[unsafe_offset=eidx].depth() > 0:
                        continue
                    _detach_hierarchy_node(world, eidx)  # a batch spawn tracked it as a root
                if not tagged and par == INVALID_ENTITY and not _has_childof_child(world, eidx):
                    continue
                var valid_par = INVALID_ENTITY
                var p_slab: UInt64 = 0
                var p_row: UInt16 = 0
                var depth = 0
                if par != INVALID_ENTITY and par != eid and ecs_is_alive(world, par):
                    var prec = ents[unsafe_offset=Int(entity_index(par))]
                    valid_par = par
                    p_slab = prec.slab_ptr
                    p_row = prec.row_in_slab
                    depth = 1
                    var anc = _find_exclusive_target(world, par, world.childof_rel_id)
                    while anc != INVALID_ENTITY and anc != eid and depth < MAX_DEPTH_LEVELS - 1:
                        depth += 1
                        anc = _find_exclusive_target(world, anc, world.childof_rel_id)
                var rec = ents[unsafe_offset=eidx]
                var ws = _depth_bucket_add(
                    world, alloc_fn, free_fn, eid, valid_par,
                    rec.slab_ptr, rec.row_in_slab, p_slab, p_row, depth,
                )
                ws_arr[unsafe_offset=eidx] = UInt32(ws + 1) if ws >= 0 else UInt32(0)
                rec.set_depth(depth)
                ents[unsafe_offset=eidx] = rec
                world.depth_clean()[unsafe_offset=depth] = 0
                world.waves_dirty = 1
            cur = sh.next_slab_ptr


def _spawn_exact_handles_arch(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    arch_idx: Int,
    dst_w0: UInt64,
    eids_src_addr: UInt64,
    n_ent: Int,
    sp_eids: Pointer[UInt64, MutUntrackedOrigin],
) -> Int:
    """Restores n_ent entities at exact original (index, generation) handles for Undo/Redo & PIE."""
    var ents = world.entities()
    var arch_p = Pointer[Archetype, MutUntrackedOrigin](
        unsafe_from_address=Int(world.archetypes()) + arch_idx * size_of[Archetype]()
    )
    var has_render = (dst_w0 & COMP_RENDER) != 0
    var d_ch = (DIRTY_CH_XFORM | DIRTY_CH_RENDER | DIRTY_CH_EDITOR) if has_render else (DIRTY_CH_XFORM | DIRTY_CH_EDITOR)
    var spawned = 0
    for k in range(n_ent):
        var eid = _read_u64_align4(eids_src_addr + UInt64(k * 8))
        var idx = Int(entity_index(eid))
        var gen = entity_generation(eid)
        var slab = _ensure_slab_capacity(world, arch_idx, alloc_fn, free_fn)
        if slab == 0:
            break
        var hdr = slab_header(slab)
        var h = hdr[]
        var row = Int(h.entity_count)
        hdr[].entity_count = UInt16(row + 1)
        slab_col_entity_ids(slab)[unsafe_offset=row] = eid
        var p_cols = Int(pop_count(h.active_col_mask))
        if p_cols > 0:
            var p_base = Int(slab) + 128 + Int(h.epoch_col_bytes) + Int(h.ent_col_bytes)
            var stride = Int(h.col_stride_64) << 6
            for c in range(p_cols):
                Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=p_base + c * stride)[unsafe_offset=row] = 0
        if has_render:
            slab_col_f32(slab, COL_SCALE_X)[unsafe_offset=row] = 1.0
            slab_col_f32(slab, COL_SCALE_Y)[unsafe_offset=row] = 1.0
            slab_col_f32(slab, COL_SCALE_Z)[unsafe_offset=row] = 1.0
            slab_col_u32(slab, COL_PACKED_META)[unsafe_offset=row] = pack_render_meta(1)
            slab_col_u32(slab, COL_GPU_SLOT)[unsafe_offset=row] = INVALID_GPU_SLOT
        slab_mark_row_epoch(slab, row, world.change_epoch, d_ch)
        arch_p[].entity_count += 1
        ents[unsafe_offset=idx] = EntityRecord(
            slab, UInt16(arch_idx), UInt16(row), UInt16(0), slab_col0_block(h), make_depth_alive(0, 1)
        )
        world.generations()[unsafe_offset=idx] = gen
        world.alive_entity_count += 1
        sp_eids[unsafe_offset=k] = eid
        _fire_observers(world, dst_w0, OBS_ON_ADD, eid)
        if (world.comp_hook_mask_lo & dst_w0) != 0:
            _fire_lo_comp_lifecycles(world, dst_w0, OBS_ON_ADD, eid)
        for b in range(Int(arch_p[].blob_col_count)):
            _fire_comp_lifecycle(world, Int(arch_p[].blob_comp_ids[b]), OBS_ON_ADD, eid)
        for cb in range(Int(arch_p[].cold_blob_col_count)):
            _fire_comp_lifecycle(world, Int(arch_p[].cold_blob_comp_ids[cb]), OBS_ON_ADD, eid)
        spawned += 1
    return spawned
