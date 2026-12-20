from std.bit import pop_count
from math.vec import TILE_WIDTH
from ecs.registry import CompPlanarLayout
from ecs.slab import (
    align_up_64,
    blob_slot_span_bytes,
    slab_header,
    slab_tile_epochs,
    slab_col_entity_ids,
    slab_planar_base,
    slab_blob_section_base,
    slab_get_tile_epoch,
    pop_next_dirty_tile,
)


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
    """Bulk-copies all entity_count rows leaf-by-leaf during fixed-tile chunk promotion (8 -> 64 -> 512)."""
    var d_off = dst_slot_base
    var s_off = src_slot_base
    var n_leaves = Int(layout.leaf_count)
    for k in range(n_leaves):
        var lsz = Int(layout.leaf_sizes[k])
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
):
    """General O(active_cols + hot_blob/planar_cols) row copy between chunks with identical schema."""
    var sh = slab_header(src_slab)[]
    var dh = slab_header(dst_slab)[]
    slab_col_entity_ids(dst_slab)[unsafe_offset=dst_row] = slab_col_entity_ids(src_slab)[unsafe_offset=src_row]
    var n_cols = Int(pop_count(sh.active_col_mask))
    var s_base = slab_planar_base(src_slab, sh)
    var d_base = slab_planar_base(dst_slab, dh)
    var s_stride = Int(sh.col_stride_64) << 6
    var d_stride = Int(dh.col_stride_64) << 6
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
):
    """Vectorized bulk column copy during adaptive or fixed-tile (8 -> 64 -> 512) promotion."""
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
    if dh_val.epoch_col_bytes > 0:
        var d_ep = slab_tile_epochs(new_slab)
        for t in range(n_tiles):
            d_ep[unsafe_offset=t] = slab_get_tile_epoch(old_slab, sh_val, t)

    var n_cols = Int(pop_count(sh_val.active_col_mask))
    var s_base = slab_planar_base(old_slab, sh_val)
    var d_base = slab_planar_base(new_slab, dh_val)
    var s_stride = Int(sh_val.col_stride_64) << 6
    var d_stride = Int(dh_val.col_stride_64) << 6

    for c in range(n_cols):
        var sp = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=s_base + c * s_stride)
        var dp = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=d_base + c * d_stride)
        for t in range(n_tiles):
            var off = t * TILE_WIDTH
            dp.unsafe_store(off, sp.unsafe_load[width=TILE_WIDTH](off))

    var n_blobs = Int(sh_val.blob_col_count)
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
    dh[].dirty_cold_mask = sh_val.dirty_cold_mask
    dh[].slab_max_epoch = sh_val.slab_max_epoch
    dh[].uniform_epoch = sh_val.uniform_epoch
    dh[].cold_max_epoch = sh_val.cold_max_epoch
    dh[].cold_uniform_epoch = sh_val.cold_uniform_epoch
