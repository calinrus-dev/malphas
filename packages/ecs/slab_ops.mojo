from std.bit import pop_count
from std.memory import pack_bits
from math.vec import TILE_WIDTH
from ecs.planar_views import _copy_tiles_4x
from ecs.registry import CompPlanarLayout
from ecs.row_site import RowSite
from ecs.slab import (
    SLAB_HEADER_BYTES,
    DIRTY_CH_XFORM,
    DIRTY_CH_EDITOR,
    SlabHeader,
    align_up_64,
    tile_bitmask_all,
    slab_tile_epoch_lane_bytes,
    blob_slot_span_bytes,
    slab_header,
    slab_tile_epochs,
    slab_col_entity_ids,
    slab_get_tile_epoch,
    SLAB_FLAG_HAS_SYNCED_ENTS,
    slab_mark_row_epoch,
    slab_mark_all_epochs,
    pop_next_dirty_tile,
)
from ecs.world_memory import _copy_raw_bytes, _zero_raw_bytes, copy_bytes, copy_leaf, zero_bytes


# =========================================================================
# Per-Blob-Slot Multi-Consumer Tile Epoch Tracking (Zero Cross-Comp False Triggers)
# =========================================================================
@always_inline
def slab_slot_meta_ptr(slab_addr: UInt64, h: SlabHeader, slot: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
    """Pointer to [max_epoch, uniform_epoch] for hot blob slot >= 1."""
    var lane = slab_tile_epoch_lane_bytes(Int(h.entity_capacity) >> 3)
    var off = SLAB_HEADER_BYTES + Int(h.blob_col_count) * lane + (slot - 1) * 8
    return slab_header(slab_addr).unsafe_bitcast[UInt8]().unsafe_offset(off).unsafe_bitcast[UInt32]()


@always_inline
def slab_slot_tile_epochs(slab_addr: UInt64, h: SlabHeader, slot: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
    """Per-tile UInt32 write epoch array for hot blob slot `slot` (0..blob_col_count-1)."""
    var lane = slab_tile_epoch_lane_bytes(Int(h.entity_capacity) >> 3)
    return slab_header(slab_addr).unsafe_bitcast[UInt8]().unsafe_offset(SLAB_HEADER_BYTES + slot * lane).unsafe_bitcast[UInt32]()


@always_inline
def slab_slot_max_epoch(slab_addr: UInt64, h: SlabHeader, slot: Int) -> UInt32:
    if slot <= 0:
        return h.slab_max_epoch
    return slab_slot_meta_ptr(slab_addr, h, slot)[unsafe_offset=0]


@always_inline
def slab_slot_uniform_epoch(slab_addr: UInt64, h: SlabHeader, slot: Int) -> UInt32:
    if slot <= 0:
        return h.uniform_epoch
    return slab_slot_meta_ptr(slab_addr, h, slot)[unsafe_offset=1]


@always_inline
def slab_slot_any_changed(slab_addr: UInt64, h: SlabHeader, slot: Int, since_epoch: UInt32) -> Bool:
    return slab_slot_max_epoch(slab_addr, h, slot) > since_epoch


@always_inline
def slab_slot_all_changed(slab_addr: UInt64, h: SlabHeader, slot: Int, since_epoch: UInt32) -> Bool:
    return slab_slot_uniform_epoch(slab_addr, h, slot) > since_epoch


@always_inline
def slab_slot_changed_mask(slab_addr: UInt64, h: SlabHeader, slot: Int, since_epoch: UInt32) -> UInt64:
    """Returns exact 64-bit changed-tile bitmask for hot blob slot `slot` since `since_epoch` (multi-reader safe)."""
    var n_ent = Int(h.entity_count)
    if n_ent <= 0 or slab_slot_max_epoch(slab_addr, h, slot) <= since_epoch:
        return 0
    if Int(h.entity_capacity) <= TILE_WIDTH:
        return 1
    if slab_slot_uniform_epoch(slab_addr, h, slot) > since_epoch:
        return tile_bitmask_all(n_ent)
    var ep = slab_slot_tile_epochs(slab_addr, h, slot)
    var v_since = SIMD[DType.uint32, 16](since_epoch)
    var mask: UInt64 = 0
    # Epoch lanes are padded to 64 bytes, so a 16-tile load never leaves the lane.
    for t in range(0, (n_ent + TILE_WIDTH - 1) >> 3, 16):
        mask |= UInt64(pack_bits[DType.uint16](ep.unsafe_load[width=16](t).gt(v_since))) << UInt64(t)
    return mask & tile_bitmask_all(n_ent)


@always_inline
def slab_slot_mark_row(slab_addr: UInt64, slot: Int, row: Int, epoch: UInt32):
    """Marks a single row dirty strictly on hot blob slot `slot` (zero cross-component false triggers)."""
    if slot <= 0:
        slab_mark_row_epoch(slab_addr, row, epoch)
        return
    var h = slab_header(slab_addr)[]
    if slot >= Int(h.blob_col_count):
        return
    if Int(h.entity_capacity) > TILE_WIDTH:
        var ep = slab_slot_tile_epochs(slab_addr, h, slot).unsafe_offset((row >> 3) & 63)
        ep[] = max(ep[], epoch)
    var mp = slab_slot_meta_ptr(slab_addr, h, slot)
    if epoch > mp[unsafe_offset=0]:
        mp[unsafe_offset=0] = epoch


@always_inline
def slab_slot_mark_all(slab_addr: UInt64, slot: Int, entity_count: Int, epoch: UInt32):
    """O(1) 8-byte uniform epoch update strictly on hot blob slot `slot`."""
    if slot <= 0:
        slab_mark_all_epochs(slab_addr, entity_count, epoch)
        return
    var h = slab_header(slab_addr)[]
    if slot >= Int(h.blob_col_count):
        return
    var mp = slab_slot_meta_ptr(slab_addr, h, slot)
    if epoch > mp[unsafe_offset=1]:
        mp[unsafe_offset=1] = epoch
    if epoch > mp[unsafe_offset=0]:
        mp[unsafe_offset=0] = epoch


@always_inline
def slab_mark_row_all_slots(
    slab_addr: UInt64,
    row: Int,
    epoch: UInt32,
    channel_mask: UInt32 = DIRTY_CH_XFORM | DIRTY_CH_EDITOR,
):
    slab_mark_row_epoch(slab_addr, row, epoch, channel_mask)
    var n_blobs = Int(slab_header(slab_addr)[].blob_col_count)
    for s in range(1, n_blobs):
        slab_slot_mark_row(slab_addr, s, row, epoch)


@always_inline
def slab_mark_all_slots(
    slab_addr: UInt64,
    entity_count: Int,
    epoch: UInt32,
    channel_mask: UInt32 = DIRTY_CH_XFORM | DIRTY_CH_EDITOR,
):
    slab_mark_all_epochs(slab_addr, entity_count, epoch, channel_mask)
    var n_blobs = Int(slab_header(slab_addr)[].blob_col_count)
    for s in range(1, n_blobs):
        slab_slot_mark_all(slab_addr, s, entity_count, epoch)


@always_inline
def cold_slab_zero_row(
    cold_slab: UInt64,
    entity_capacity: Int,
    row: Int,
    cold_col_count: Int,
    cold_elem_sizes: SIMD[DType.uint16, 32],
):
    if cold_slab == 0 or cold_col_count <= 0:
        return
    var off = Int(cold_slab)
    for b in range(cold_col_count):
        var eb = Int(cold_elem_sizes[b])
        _zero_raw_bytes(UInt64(off + row * eb), eb)
        off += align_up_64(entity_capacity * eb)


@always_inline
def cold_slab_copy_row_same_mask(
    src_cold: UInt64,
    src_cap: Int,
    src_row: Int,
    dst_cold: UInt64,
    dst_cap: Int,
    dst_row: Int,
    cold_col_count: Int,
    cold_elem_sizes: SIMD[DType.uint16, 32],
):
    if cold_col_count <= 0 or dst_cold == 0:
        return
    if src_cold == 0:
        cold_slab_zero_row(dst_cold, dst_cap, dst_row, cold_col_count, cold_elem_sizes)
        return
    var sb = Int(src_cold)
    var db = Int(dst_cold)
    for b in range(cold_col_count):
        var eb = Int(cold_elem_sizes[b])
        _copy_raw_bytes(UInt64(db + dst_row * eb), UInt64(sb + src_row * eb), eb)
        sb += align_up_64(src_cap * eb)
        db += align_up_64(dst_cap * eb)


@always_inline
def cold_slab_copy_row_shared(
    src_cold: UInt64,
    src_cap: Int,
    src_row: Int,
    src_n_cold: Int,
    src_cold_ids: SIMD[DType.uint8, 32],
    src_cold_sizes: SIMD[DType.uint16, 32],
    dst_cold: UInt64,
    dst_cap: Int,
    dst_row: Int,
    dst_n_cold: Int,
    dst_cold_ids: SIMD[DType.uint8, 32],
    dst_cold_sizes: SIMD[DType.uint16, 32],
):
    if dst_cold == 0 or dst_n_cold <= 0:
        return
    if src_cold == 0 or src_n_cold <= 0:
        cold_slab_zero_row(dst_cold, dst_cap, dst_row, dst_n_cold, dst_cold_sizes)
        return
    var db_off = Int(dst_cold)
    var sb_base = Int(src_cold)
    for db in range(dst_n_cold):
        var did = dst_cold_ids[db]
        var deb = Int(dst_cold_sizes[db])
        var found = False
        var sb_off = sb_base
        for sb in range(src_n_cold):
            var seb = Int(src_cold_sizes[sb])
            if src_cold_ids[sb] == did and seb == deb:
                _copy_raw_bytes(UInt64(db_off + dst_row * deb), UInt64(sb_off + src_row * seb), deb)
                found = True
                break
            sb_off += align_up_64(src_cap * seb)
        if not found:
            _zero_raw_bytes(UInt64(db_off + dst_row * deb), deb)
        db_off += align_up_64(dst_cap * deb)


def cold_slab_promote_copy(
    old_cold: UInt64,
    old_cap: Int,
    new_cold: UInt64,
    new_cap: Int,
    entity_count: Int,
    cold_col_count: Int,
    cold_elem_sizes: SIMD[DType.uint16, 32],
):
    if old_cold == 0 or new_cold == 0 or cold_col_count <= 0 or entity_count <= 0:
        return
    var sb = Int(old_cold)
    var db = Int(new_cold)
    for b in range(cold_col_count):
        var eb = Int(cold_elem_sizes[b])
        _copy_raw_bytes(UInt64(db), UInt64(sb), entity_count * eb)
        sb += align_up_64(old_cap * eb)
        db += align_up_64(new_cap * eb)


@always_inline
def copy_leaf_value(dst: Pointer[UInt8, MutUntrackedOrigin], src: Pointer[UInt8, MutUntrackedOrigin], size: Int):
    """`copy_leaf` for a size known at run time. Few leaves have other than 4 or 8 bytes."""
    if size == 4:
        copy_leaf[4](dst, src)
    elif size == 8:
        copy_leaf[8](dst, src)
    else:
        copy_bytes(dst, src, size)


@always_inline
def _planar_copy_row(
    dst_slot: Pointer[UInt8, MutUntrackedOrigin],
    dst_cap: Int,
    dst_row: Int,
    src_slot: Pointer[UInt8, MutUntrackedOrigin],
    src_cap: Int,
    src_row: Int,
    layout: CompPlanarLayout,
):
    """Copies one entity row across all 64B-aligned scalar leaf columns of a STORAGE_TABLE_PLANAR_SOA slot."""
    var d = dst_slot
    var s = src_slot
    for k in range(Int(layout.leaf_count)):
        var lsz = Int(layout.leaf_sizes[k])
        copy_leaf_value(d.unsafe_offset(dst_row * lsz), s.unsafe_offset(src_row * lsz), lsz)
        d = d.unsafe_offset(align_up_64(dst_cap * lsz))
        s = s.unsafe_offset(align_up_64(src_cap * lsz))


@always_inline
def _planar_zero_row(
    dst_slot: Pointer[UInt8, MutUntrackedOrigin],
    dst_cap: Int,
    dst_row: Int,
    layout: CompPlanarLayout,
):
    """Zeroes one entity row across all 64B-aligned scalar leaf columns of a STORAGE_TABLE_PLANAR_SOA slot."""
    var d = dst_slot
    for k in range(Int(layout.leaf_count)):
        var lsz = Int(layout.leaf_sizes[k])
        zero_bytes(d.unsafe_offset(dst_row * lsz), lsz)
        d = d.unsafe_offset(align_up_64(dst_cap * lsz))


@always_inline
def _planar_promote_slot(
    dst_slot: Pointer[UInt8, MutUntrackedOrigin],
    dst_cap: Int,
    src_slot: Pointer[UInt8, MutUntrackedOrigin],
    src_cap: Int,
    entity_count: Int,
    layout: CompPlanarLayout,
):
    """Bulk-copies all entity_count rows leaf-by-leaf during chunk promotion."""
    var d = dst_slot
    var s = src_slot
    for k in range(Int(layout.leaf_count)):
        var lsz = Int(layout.leaf_sizes[k])
        if lsz == 4:
            _copy_tiles_4x(d.unsafe_bitcast[Float32](), s.unsafe_bitcast[Float32](), (entity_count + TILE_WIDTH - 1) >> 3)
        else:
            copy_bytes(d, s, entity_count * lsz)
        d = d.unsafe_offset(align_up_64(dst_cap * lsz))
        s = s.unsafe_offset(align_up_64(src_cap * lsz))


@always_inline
def slab_copy_row_same_mask(
    src_slab: UInt64,
    src_row: Int,
    dst_slab: UInt64,
    dst_row: Int,
    blob_elem_sizes: SIMD[DType.uint16, 32],
    blob_planar_mask: UInt32,
    blob_comp_ids: SIMD[DType.uint8, 32],
    layouts: Pointer[CompPlanarLayout, MutUntrackedOrigin],
):
    """General O(active_cols + hot_blob/planar_cols) row copy between chunks with identical schema."""
    var src = RowSite.of(src_slab, src_row)
    var dst = RowSite.of(dst_slab, dst_row)
    var n_cols = Int(pop_count(src.hdr()[].active_col_mask))
    dst.copy_uniform_4b(src, n_cols)
    var sb = src.column(n_cols)
    var db = dst.column(n_cols)
    var s_cap = Int(src.hdr()[].entity_capacity)
    var d_cap = Int(dst.hdr()[].entity_capacity)
    for b in range(Int(src.hdr()[].blob_col_count)):
        if ((blob_planar_mask >> UInt32(b)) & 1) != 0:
            _planar_copy_row(db, d_cap, dst_row, sb, s_cap, src_row, layouts[unsafe_offset=Int(blob_comp_ids[b])])
        else:
            var eb = Int(blob_elem_sizes[b])
            copy_bytes(db.unsafe_offset(dst_row * eb), sb.unsafe_offset(src_row * eb), eb)
        sb = sb.unsafe_offset(blob_slot_span_bytes(s_cap, b, blob_elem_sizes, blob_planar_mask))
        db = db.unsafe_offset(blob_slot_span_bytes(d_cap, b, blob_elem_sizes, blob_planar_mask))


@always_inline
def slab_copy_row_shared(
    src_slab: UInt64,
    src_row: Int,
    dst_slab: UInt64,
    dst_row: Int,
    src_blob_ids: SIMD[DType.uint8, 32],
    src_blob_sizes: SIMD[DType.uint16, 32],
    dst_blob_ids: SIMD[DType.uint8, 32],
    dst_blob_sizes: SIMD[DType.uint16, 32],
    src_planar_mask: UInt32,
    dst_planar_mask: UInt32,
    layouts: Pointer[CompPlanarLayout, MutUntrackedOrigin],
):
    """
    General schema-driven row migration across arbitrary planar + hot blob/planar-SoA archetypes:
    copies every shared column and zeroes newly added columns (zero hardcoded mask shortcuts).
    """
    var src = RowSite.of(src_slab, src_row)
    var dst = RowSite.of(dst_slab, dst_row)
    var s_mask = src.hdr()[].active_col_mask
    var d_mask = dst.hdr()[].active_col_mask
    var shared = UInt64(s_mask & d_mask)
    var dst_only = UInt64(d_mask & ~s_mask)
    # Columns of equal masks, or shared ones that come first in both, have the same slots on both sides.
    if s_mask == d_mask or (shared & (shared + 1)) == 0:
        dst.copy_uniform_4b(src, Int(pop_count(shared)))
    else:
        dst.entity()[] = src.entity()[]
        while shared != 0:
            var below = UInt16((1 << pop_next_dirty_tile(shared)) - 1)
            dst.leaf(Int(pop_count(d_mask & below)))[] = src.leaf(Int(pop_count(s_mask & below)))[]
    while dst_only != 0:
        var below = UInt16((1 << pop_next_dirty_tile(dst_only)) - 1)
        dst.leaf(Int(pop_count(d_mask & below)))[] = 0

    var sn_blobs = Int(src.hdr()[].blob_col_count)
    var s_cap = Int(src.hdr()[].entity_capacity)
    var d_cap = Int(dst.hdr()[].entity_capacity)
    var d_slot = dst.column(Int(pop_count(d_mask)))
    for db in range(Int(dst.hdr()[].blob_col_count)):
        var did = dst_blob_ids[db]
        var deb = Int(dst_blob_sizes[db])
        var d_is_planar = ((dst_planar_mask >> UInt32(db)) & 1) != 0
        var found = False
        var s_slot = src.column(Int(pop_count(s_mask)))
        for sb in range(sn_blobs):
            var s_is_planar = ((src_planar_mask >> UInt32(sb)) & 1) != 0
            if src_blob_ids[sb] == did and Int(src_blob_sizes[sb]) == deb and s_is_planar == d_is_planar:
                if d_is_planar:
                    _planar_copy_row(d_slot, d_cap, dst_row, s_slot, s_cap, src_row, layouts[unsafe_offset=Int(did)])
                else:
                    copy_bytes(d_slot.unsafe_offset(dst_row * deb), s_slot.unsafe_offset(src_row * deb), deb)
                found = True
                break
            s_slot = s_slot.unsafe_offset(blob_slot_span_bytes(s_cap, sb, src_blob_sizes, src_planar_mask))
        if not found:
            if d_is_planar:
                _planar_zero_row(d_slot, d_cap, dst_row, layouts[unsafe_offset=Int(did)])
            else:
                zero_bytes(d_slot.unsafe_offset(dst_row * deb), deb)
        d_slot = d_slot.unsafe_offset(blob_slot_span_bytes(d_cap, db, dst_blob_sizes, dst_planar_mask))


def slab_promote_copy(
    old_slab: UInt64,
    new_slab: UInt64,
    blob_elem_sizes: SIMD[DType.uint16, 32],
    blob_planar_mask: UInt32,
    blob_comp_ids: SIMD[DType.uint8, 32],
    layouts: Pointer[CompPlanarLayout, MutUntrackedOrigin],
    uniform_4b_leaves: Int = 0,
):
    """Vectorized bulk column + per-slot epoch copy during adaptive or fixed-tile chunk promotion."""
    var sh = slab_header(old_slab)
    var dh = slab_header(new_slab)
    var sh_val = sh[]
    var dh_val = dh[]
    var n = Int(sh_val.entity_count)
    var s_eids = slab_col_entity_ids(old_slab)
    var d_eids = slab_col_entity_ids(new_slab)
    for i in range(n):
        d_eids[unsafe_offset=i] = s_eids[unsafe_offset=i]

    var n_tiles = (n + TILE_WIDTH - 1) >> 3
    var n_blobs = Int(sh_val.blob_col_count)
    if Int(dh_val.entity_capacity) > TILE_WIDTH and dh_val.epoch_col_bytes > 0:
        var d_ep = slab_tile_epochs(new_slab)
        for t in range(n_tiles):
            d_ep[unsafe_offset=t] = slab_get_tile_epoch(old_slab, sh_val, t)
        for s in range(1, n_blobs):
            var dst_se = slab_slot_tile_epochs(new_slab, dh_val, s)
            var src_max = slab_slot_max_epoch(old_slab, sh_val, s)
            var src_uni = slab_slot_uniform_epoch(old_slab, sh_val, s)
            if Int(sh_val.entity_capacity) <= TILE_WIDTH:
                for t in range(n_tiles):
                    dst_se[unsafe_offset=t] = src_max
            else:
                var src_se = slab_slot_tile_epochs(old_slab, sh_val, s)
                for t in range(n_tiles):
                    var v = src_se[unsafe_offset=t]
                    dst_se[unsafe_offset=t] = v if v >= src_uni else src_uni
    for s in range(1, n_blobs):
        var dm = slab_slot_meta_ptr(new_slab, dh_val, s)
        dm[unsafe_offset=0] = slab_slot_max_epoch(old_slab, sh_val, s)
        dm[unsafe_offset=1] = slab_slot_uniform_epoch(old_slab, sh_val, s)

    var src = RowSite.of(old_slab)
    var dst = RowSite.of(new_slab)
    if uniform_4b_leaves > 0 and sh_val.active_col_mask == 0:
        for c in range(uniform_4b_leaves):
            _copy_tiles_4x(dst.f32(c), src.f32(c), n_tiles)
    else:
        var n_cols = Int(pop_count(sh_val.active_col_mask))
        for c in range(n_cols):
            _copy_tiles_4x(dst.f32(c), src.f32(c), n_tiles)
        var sb = src.column(n_cols)
        var db = dst.column(n_cols)
        var s_cap = Int(sh_val.entity_capacity)
        var d_cap = Int(dh_val.entity_capacity)
        for b in range(n_blobs):
            if ((blob_planar_mask >> UInt32(b)) & 1) != 0:
                _planar_promote_slot(db, d_cap, sb, s_cap, n, layouts[unsafe_offset=Int(blob_comp_ids[b])])
            else:
                copy_bytes(db, sb, n * Int(blob_elem_sizes[b]))
            sb = sb.unsafe_offset(blob_slot_span_bytes(s_cap, b, blob_elem_sizes, blob_planar_mask))
            db = db.unsafe_offset(blob_slot_span_bytes(d_cap, b, blob_elem_sizes, blob_planar_mask))

    dh[].entity_count = sh_val.entity_count
    dh[].dirty_pos = sh_val.dirty_pos
    dh[].dirty_ch1_kinematics = sh_val.dirty_ch1_kinematics
    dh[].dirty_ch2_render = sh_val.dirty_ch2_render
    dh[].slab_flags |= sh_val.slab_flags & SLAB_FLAG_HAS_SYNCED_ENTS
    dh[].dirty_cold_mask = sh_val.dirty_cold_mask
    dh[].slab_max_epoch = sh_val.slab_max_epoch
    dh[].uniform_epoch = sh_val.uniform_epoch
    dh[].cold_max_epoch = sh_val.cold_max_epoch
    dh[].cold_uniform_epoch = sh_val.cold_uniform_epoch
