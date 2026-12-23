from std.bit import pop_count
from math.vec import TILE_WIDTH
from ecs.registry import CompPlanarLayout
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
    slab_planar_base,
    slab_blob_section_base,
    slab_get_tile_epoch,
    SLAB_FLAG_HAS_SYNCED_ENTS,
    slab_mark_row_epoch,
    slab_mark_all_epochs,
    pop_next_dirty_tile,
)


# =========================================================================
# Per-Blob-Slot Multi-Consumer Tile Epoch Tracking (Zero Cross-Comp False Triggers)
# =========================================================================
@always_inline
def slab_slot_meta_ptr(slab_addr: UInt64, h: SlabHeader, slot: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
    """Pointer to [max_epoch, uniform_epoch] for hot blob slot >= 1."""
    var lane = slab_tile_epoch_lane_bytes(Int(h.entity_capacity) >> 3)
    var off = SLAB_HEADER_BYTES + Int(h.blob_col_count) * lane + (slot - 1) * 8
    return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(slab_addr) + off)


@always_inline
def slab_slot_tile_epochs(slab_addr: UInt64, h: SlabHeader, slot: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
    """Per-tile UInt32 write epoch array for hot blob slot `slot` (0..blob_col_count-1)."""
    var lane = slab_tile_epoch_lane_bytes(Int(h.entity_capacity) >> 3)
    return Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=Int(slab_addr) + SLAB_HEADER_BYTES + slot * lane)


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
def slab_slot_tile_changed(slab_addr: UInt64, h: SlabHeader, slot: Int, tile: Int, since_epoch: UInt32) -> Bool:
    if Int(h.entity_capacity) <= TILE_WIDTH:
        return slab_slot_max_epoch(slab_addr, h, slot) > since_epoch
    var te = slab_slot_tile_epochs(slab_addr, h, slot)[unsafe_offset=tile]
    var uni = slab_slot_uniform_epoch(slab_addr, h, slot)
    var eff = te if te >= uni else uni
    return eff > since_epoch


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
    var n_tiles = (n_ent + TILE_WIDTH - 1) >> 3
    var ep = slab_slot_tile_epochs(slab_addr, h, slot)
    var v_ep = SIMD[DType.uint32, 8](since_epoch)
    var mask: UInt64 = 0
    var t = 0
    while t + 8 <= n_tiles:
        var cmp = ep.unsafe_load[width=8](t).gt(v_ep)
        if cmp.reduce_or():
            comptime for k in range(8):
                if cmp[k]:
                    mask |= UInt64(1) << UInt64(t + k)
        t += 8
    while t < n_tiles:
        if ep[unsafe_offset=t] > since_epoch:
            mask |= UInt64(1) << UInt64(t)
        t += 1
    return mask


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
def slab_carry_row_epochs(src_slab: UInt64, src_row: Int, dst_slab: UInt64, dst_row: Int):
    """After a row moves, its new tile keeps every per-slot epoch and dirty channel that the old tile had."""
    ref sh = slab_header(src_slab)[]
    var dh = slab_header(dst_slab)
    var s_tile = (src_row >> 3) & 63
    var d_bit = UInt64(1) << UInt64((dst_row >> 3) & 63)
    dh[].slab_flags |= sh.slab_flags & SLAB_FLAG_HAS_SYNCED_ENTS
    if ((sh.dirty_ch1_kinematics >> UInt64(s_tile)) & 1) != 0:
        dh[].dirty_ch1_kinematics |= d_bit
    if ((sh.dirty_ch2_render >> UInt64(s_tile)) & 1) != 0:
        dh[].dirty_ch2_render |= d_bit
    if ((sh.dirty_cold_mask >> UInt64(s_tile)) & 1) != 0:
        dh[].dirty_cold_mask |= d_bit
    if sh.cold_max_epoch > dh[].cold_max_epoch:
        dh[].cold_max_epoch = sh.cold_max_epoch
    for s in range(1, Int(sh.blob_col_count)):
        var epoch = slab_slot_max_epoch(src_slab, sh, s)
        if Int(sh.entity_capacity) > TILE_WIDTH:
            epoch = max(slab_slot_tile_epochs(src_slab, sh, s)[unsafe_offset=s_tile], slab_slot_uniform_epoch(src_slab, sh, s))
        if epoch != 0 and not slab_slot_tile_changed(dst_slab, dh[], s, (dst_row >> 3) & 63, epoch - 1):
            slab_slot_mark_row(dst_slab, s, dst_row, epoch)


@always_inline
def _copy_raw_elem(dst_addr: Int, src_addr: Int, elem_bytes: Int):
    var i = 0
    while i + 8 <= elem_bytes:
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=dst_addr + i)[] = (
            Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=src_addr + i)[]
        )
        i += 8
    while i + 4 <= elem_bytes:
        Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=dst_addr + i)[] = (
            Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=src_addr + i)[]
        )
        i += 4
    while i < elem_bytes:
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst_addr + i)[] = (
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=src_addr + i)[]
        )
        i += 1


@always_inline
def _zero_raw_elem(dst_addr: Int, elem_bytes: Int):
    var i = 0
    while i + 8 <= elem_bytes:
        Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=dst_addr + i)[] = 0
        i += 8
    while i + 4 <= elem_bytes:
        Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=dst_addr + i)[] = 0
        i += 4
    while i < elem_bytes:
        Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst_addr + i)[] = 0
        i += 1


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
        _zero_raw_elem(off + row * eb, eb)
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
        _copy_raw_elem(db + dst_row * eb, sb + src_row * eb, eb)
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
                _copy_raw_elem(db_off + dst_row * deb, sb_off + src_row * seb, deb)
                found = True
                break
            sb_off += align_up_64(src_cap * seb)
        if not found:
            _zero_raw_elem(db_off + dst_row * deb, deb)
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
        _copy_raw_elem(db, sb, entity_count * eb)
        sb += align_up_64(old_cap * eb)
        db += align_up_64(new_cap * eb)


@always_inline
def _planar_copy_row(
    dst_slot_base: Int,
    dst_cap: Int,
    dst_row: Int,
    src_slot_base: Int,
    src_cap: Int,
    src_row: Int,
    layout: CompPlanarLayout,
):
    """Copies one entity row across all 64B-aligned scalar leaf columns of a STORAGE_TABLE_PLANAR_SOA slot."""
    var d_off = dst_slot_base
    var s_off = src_slot_base
    var n_leaves = Int(layout.leaf_count)
    for k in range(n_leaves):
        var lsz = Int(layout.leaf_sizes[k])
        if lsz == 4:
            Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=d_off)[unsafe_offset=dst_row] = (
                Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=s_off)[unsafe_offset=src_row]
            )
        elif lsz == 8:
            Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=d_off)[unsafe_offset=dst_row] = (
                Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=s_off)[unsafe_offset=src_row]
            )
        else:
            _copy_raw_elem(d_off + dst_row * lsz, s_off + src_row * lsz, lsz)
        d_off += align_up_64(dst_cap * lsz)
        s_off += align_up_64(src_cap * lsz)


@always_inline
def _planar_zero_row(
    dst_slot_base: Int,
    dst_cap: Int,
    dst_row: Int,
    layout: CompPlanarLayout,
):
    """Zeroes one entity row across all 64B-aligned scalar leaf columns of a STORAGE_TABLE_PLANAR_SOA slot."""
    var d_off = dst_slot_base
    var n_leaves = Int(layout.leaf_count)
    for k in range(n_leaves):
        var lsz = Int(layout.leaf_sizes[k])
        if lsz == 4:
            Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=d_off)[unsafe_offset=dst_row] = 0
        elif lsz == 8:
            Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=d_off)[unsafe_offset=dst_row] = 0
        else:
            _zero_raw_elem(d_off + dst_row * lsz, lsz)
        d_off += align_up_64(dst_cap * lsz)


@always_inline
def _planar_promote_slot(
    dst_slot_base: Int,
    dst_cap: Int,
    src_slot_base: Int,
    src_cap: Int,
    entity_count: Int,
    layout: CompPlanarLayout,
):
    """Bulk-copies all entity_count rows leaf-by-leaf during chunk promotion."""
    var d_off = dst_slot_base
    var s_off = src_slot_base
    var n_leaves = Int(layout.leaf_count)
    var n_tiles = (entity_count + TILE_WIDTH - 1) >> 3
    for k in range(n_leaves):
        var lsz = Int(layout.leaf_sizes[k])
        if lsz == 4:
            var sp = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=s_off)
            var dp = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=d_off)
            for t in range(n_tiles):
                var off = t * TILE_WIDTH
                dp.unsafe_store(off, sp.unsafe_load[width=TILE_WIDTH](off))
        else:
            _copy_raw_elem(d_off, s_off, entity_count * lsz)
        d_off += align_up_64(dst_cap * lsz)
        s_off += align_up_64(src_cap * lsz)


@always_inline
def slab_copy_row_same_mask(
    src_slab: UInt64,
    src_row: Int,
    dst_slab: UInt64,
    dst_row: Int,
    blob_elem_sizes: SIMD[DType.uint16, 32] = SIMD[DType.uint16, 32](0),
    blob_planar_mask: UInt32 = 0,
    blob_comp_ids: SIMD[DType.uint8, 32] = SIMD[DType.uint8, 32](0),
    planar_layouts_addr: UInt64 = 0,
    uniform_4b_leaves: Int = 0,
):
    """General O(active_cols + hot_blob/planar_cols) row copy between chunks with identical schema."""
    var sh = slab_header(src_slab)[]
    var dh = slab_header(dst_slab)[]
    slab_col_entity_ids(dst_slab)[unsafe_offset=dst_row] = slab_col_entity_ids(src_slab)[unsafe_offset=src_row]
    var s_base = slab_planar_base(src_slab, sh)
    var d_base = slab_planar_base(dst_slab, dh)
    var s_stride = Int(sh.col_stride_64) << 6
    var d_stride = Int(dh.col_stride_64) << 6
    if uniform_4b_leaves > 0 and sh.active_col_mask == 0:
        for c in range(uniform_4b_leaves):
            Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=d_base + c * d_stride)[unsafe_offset=dst_row] = (
                Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=s_base + c * s_stride)[unsafe_offset=src_row]
            )
        return
    var n_cols = Int(pop_count(sh.active_col_mask))
    for c in range(n_cols):
        Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=d_base + c * d_stride)[unsafe_offset=dst_row] = (
            Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=s_base + c * s_stride)[unsafe_offset=src_row]
        )
    var n_blobs = Int(sh.blob_col_count)
    if n_blobs > 0:
        var sb = s_base + n_cols * s_stride
        var db = d_base + n_cols * d_stride
        var s_cap = Int(sh.entity_capacity)
        var d_cap = Int(dh.entity_capacity)
        for b in range(n_blobs):
            if ((blob_planar_mask >> UInt32(b)) & 1) != 0 and planar_layouts_addr != 0:
                var lay = Pointer[CompPlanarLayout, MutUntrackedOrigin](unsafe_from_address=Int(planar_layouts_addr))[unsafe_offset=Int(blob_comp_ids[b])]
                _planar_copy_row(db, d_cap, dst_row, sb, s_cap, src_row, lay)
            else:
                var eb = Int(blob_elem_sizes[b])
                _copy_raw_elem(db + dst_row * eb, sb + src_row * eb, eb)
            sb += blob_slot_span_bytes(s_cap, b, blob_elem_sizes, blob_planar_mask)
            db += blob_slot_span_bytes(d_cap, b, blob_elem_sizes, blob_planar_mask)


@always_inline
def slab_copy_row_shared(
    src_slab: UInt64,
    src_row: Int,
    dst_slab: UInt64,
    dst_row: Int,
    src_blob_ids: SIMD[DType.uint8, 32] = SIMD[DType.uint8, 32](0),
    src_blob_sizes: SIMD[DType.uint16, 32] = SIMD[DType.uint16, 32](0),
    dst_blob_ids: SIMD[DType.uint8, 32] = SIMD[DType.uint8, 32](0),
    dst_blob_sizes: SIMD[DType.uint16, 32] = SIMD[DType.uint16, 32](0),
    src_planar_mask: UInt32 = 0,
    dst_planar_mask: UInt32 = 0,
    planar_layouts_addr: UInt64 = 0,
):
    """
    General schema-driven row migration across arbitrary planar + hot blob/planar-SoA archetypes:
    copies every shared column and zeroes newly added columns (zero hardcoded mask shortcuts).
    """
    var sh = slab_header(src_slab)[]
    var dh = slab_header(dst_slab)[]
    slab_col_entity_ids(dst_slab)[unsafe_offset=dst_row] = slab_col_entity_ids(src_slab)[unsafe_offset=src_row]
    var s_mask = sh.active_col_mask
    var d_mask = dh.active_col_mask
    var s_base = slab_planar_base(src_slab, sh)
    var d_base = slab_planar_base(dst_slab, dh)
    var s_stride = Int(sh.col_stride_64) << 6
    var d_stride = Int(dh.col_stride_64) << 6

    if s_mask == d_mask:
        var n_cols = Int(pop_count(s_mask))
        for c in range(n_cols):
            Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=d_base + c * d_stride)[unsafe_offset=dst_row] = (
                Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=s_base + c * s_stride)[unsafe_offset=src_row]
            )
    else:
        var shared = UInt64(s_mask & d_mask)
        var dst_only = UInt64(d_mask & ~s_mask)
        if shared != 0 and ((shared & (shared + 1)) == 0) and ((s_mask & UInt16(shared)) == UInt16(shared)) and ((d_mask & UInt16(shared)) == UInt16(shared)):
            var k_shared = Int(pop_count(shared))
            for c in range(k_shared):
                Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=d_base + c * d_stride)[unsafe_offset=dst_row] = (
                    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=s_base + c * s_stride)[unsafe_offset=src_row]
                )
        else:
            while shared != 0:
                var col = pop_next_dirty_tile(shared)
                var lower = UInt16((1 << col) - 1)
                var s_slot = Int(pop_count(s_mask & lower))
                var d_slot = Int(pop_count(d_mask & lower))
                Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=d_base + d_slot * d_stride)[unsafe_offset=dst_row] = (
                    Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=s_base + s_slot * s_stride)[unsafe_offset=src_row]
                )
        while dst_only != 0:
            var col = pop_next_dirty_tile(dst_only)
            var d_slot = Int(pop_count(d_mask & UInt16((1 << col) - 1)))
            Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=d_base + d_slot * d_stride)[unsafe_offset=dst_row] = 0

    var dn_blobs = Int(dh.blob_col_count)
    if dn_blobs > 0:
        var sn_blobs = Int(sh.blob_col_count)
        var s_cap = Int(sh.entity_capacity)
        var d_cap = Int(dh.entity_capacity)
        var db_off = slab_blob_section_base(dst_slab, dh)
        var sb_base = slab_blob_section_base(src_slab, sh)
        for db in range(dn_blobs):
            var did = dst_blob_ids[db]
            var deb = Int(dst_blob_sizes[db])
            var d_is_planar = ((dst_planar_mask >> UInt32(db)) & 1) != 0 and planar_layouts_addr != 0
            var found = False
            var sb_off = sb_base
            for sb in range(sn_blobs):
                var seb = Int(src_blob_sizes[sb])
                var s_is_planar = ((src_planar_mask >> UInt32(sb)) & 1) != 0 and planar_layouts_addr != 0
                if src_blob_ids[sb] == did and seb == deb and s_is_planar == d_is_planar:
                    if d_is_planar:
                        var lay = Pointer[CompPlanarLayout, MutUntrackedOrigin](unsafe_from_address=Int(planar_layouts_addr))[unsafe_offset=Int(did)]
                        _planar_copy_row(db_off, d_cap, dst_row, sb_off, s_cap, src_row, lay)
                    else:
                        _copy_raw_elem(db_off + dst_row * deb, sb_off + src_row * seb, deb)
                    found = True
                    break
                sb_off += blob_slot_span_bytes(s_cap, sb, src_blob_sizes, src_planar_mask)
            if not found:
                if d_is_planar:
                    var lay = Pointer[CompPlanarLayout, MutUntrackedOrigin](unsafe_from_address=Int(planar_layouts_addr))[unsafe_offset=Int(did)]
                    _planar_zero_row(db_off, d_cap, dst_row, lay)
                else:
                    _zero_raw_elem(db_off + dst_row * deb, deb)
            db_off += blob_slot_span_bytes(d_cap, db, dst_blob_sizes, dst_planar_mask)


def slab_promote_copy(
    old_slab: UInt64,
    new_slab: UInt64,
    blob_elem_sizes: SIMD[DType.uint16, 32] = SIMD[DType.uint16, 32](0),
    blob_planar_mask: UInt32 = 0,
    blob_comp_ids: SIMD[DType.uint8, 32] = SIMD[DType.uint8, 32](0),
    planar_layouts_addr: UInt64 = 0,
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

    var s_base = slab_planar_base(old_slab, sh_val)
    var d_base = slab_planar_base(new_slab, dh_val)
    var s_stride = Int(sh_val.col_stride_64) << 6
    var d_stride = Int(dh_val.col_stride_64) << 6

    if uniform_4b_leaves > 0 and sh_val.active_col_mask == 0:
        for c in range(uniform_4b_leaves):
            var sp = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=s_base + c * s_stride)
            var dp = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=d_base + c * d_stride)
            for t in range(n_tiles):
                var off = t * TILE_WIDTH
                dp.unsafe_store(off, sp.unsafe_load[width=TILE_WIDTH](off))
    else:
        var n_cols = Int(pop_count(sh_val.active_col_mask))
        for c in range(n_cols):
            var sp = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=s_base + c * s_stride)
            var dp = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=d_base + c * d_stride)
            for t in range(n_tiles):
                var off = t * TILE_WIDTH
                dp.unsafe_store(off, sp.unsafe_load[width=TILE_WIDTH](off))

        if n_blobs > 0:
            var sb = s_base + n_cols * s_stride
            var db = d_base + n_cols * d_stride
            var s_cap = Int(sh_val.entity_capacity)
            var d_cap = Int(dh_val.entity_capacity)
            for b in range(n_blobs):
                if ((blob_planar_mask >> UInt32(b)) & 1) != 0 and planar_layouts_addr != 0:
                    var lay = Pointer[CompPlanarLayout, MutUntrackedOrigin](unsafe_from_address=Int(planar_layouts_addr))[unsafe_offset=Int(blob_comp_ids[b])]
                    _planar_promote_slot(db, d_cap, sb, s_cap, n, lay)
                else:
                    var eb = Int(blob_elem_sizes[b])
                    _copy_raw_elem(db, sb, n * eb)
                sb += blob_slot_span_bytes(s_cap, b, blob_elem_sizes, blob_planar_mask)
                db += blob_slot_span_bytes(d_cap, b, blob_elem_sizes, blob_planar_mask)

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
