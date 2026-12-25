"""One row of a chunk, and the equally spaced 4-byte columns that rows are read from."""

from ecs.slab import (
    SLAB_FLAG_HAS_SYNCED_ENTS, SLAB_HEADER_BYTES, SlabHeader, slab_header, slab_tile_epoch_lane_bytes,
)


@always_inline
def f32_column(first: UInt64, stride: Int, k: Int) -> Pointer[Float32, MutUntrackedOrigin]:
    """Column `k` of the Float32 columns that start at `first` and lie `stride` bytes apart."""
    return Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(first)).unsafe_offset(k * stride).unsafe_bitcast[Float32]()


@fieldwise_init
struct RowSite(TrivialRegisterPassable):
    """One row of a chunk, with the chunk geometry read once from its header.

    Everything is an offset from `base`: a pointer made from an address tests for null each time, and stores to the
    chunk make the compiler reload the header.
    """
    var base: Pointer[UInt8, MutUntrackedOrigin]
    var row: Int
    var epoch_bytes: Int
    var col0_bytes: Int
    var stride: Int

    @staticmethod
    @always_inline
    def of(slab: UInt64, row: Int = 0) -> Self:
        var hdr = slab_header(slab)
        var epoch_bytes = Int(hdr[].epoch_col_bytes)
        return Self(
            hdr.unsafe_bitcast[UInt8](), row, epoch_bytes,
            SLAB_HEADER_BYTES + epoch_bytes + Int(hdr[].ent_col_bytes), Int(hdr[].col_stride_64) << 6,
        )

    @always_inline
    def hdr(self) -> Pointer[SlabHeader, MutUntrackedOrigin]:
        return self.base.unsafe_bitcast[SlabHeader]()

    @always_inline
    def entity(self) -> Pointer[UInt64, MutUntrackedOrigin]:
        return self.base.unsafe_offset(SLAB_HEADER_BYTES + self.epoch_bytes).unsafe_bitcast[UInt64]().unsafe_offset(self.row)

    @always_inline
    def column(self, k: Int) -> Pointer[UInt8, MutUntrackedOrigin]:
        """Start of 4-byte column `k`. The other slots of the chunk start where the last of these ends."""
        return self.base.unsafe_offset(self.col0_bytes + k * self.stride)

    @always_inline
    def f32(self, k: Int) -> Pointer[Float32, MutUntrackedOrigin]:
        return self.column(k).unsafe_bitcast[Float32]()

    @always_inline
    def leaf(self, k: Int = 0) -> Pointer[UInt32, MutUntrackedOrigin]:
        """The value of this row in 4-byte column `k`."""
        return self.column(k).unsafe_bitcast[UInt32]().unsafe_offset(self.row)

    @always_inline
    def tile(self) -> Int:
        return (self.row >> 3) & 63

    @always_inline
    def epochs(self) -> Pointer[UInt32, MutUntrackedOrigin]:
        return self.base.unsafe_offset(SLAB_HEADER_BYTES).unsafe_bitcast[UInt32]()

    @always_inline
    def lane(self) -> Int:
        """Step in UInt32 between the tile epochs of two slots, 0 for a chunk of one tile."""
        return slab_tile_epoch_lane_bytes(Int(self.hdr()[].entity_capacity) >> 3) >> 2

    @always_inline
    def copy_uniform_4b(self, src: Self, copy_cols: Int, zero_cols: Int = 0):
        """Copies the entity id and the first `copy_cols` leaf columns, then zeroes the next `zero_cols`."""
        self.entity()[] = src.entity()[]
        var d = self.leaf()
        var s = src.leaf()
        for _ in range(copy_cols):
            d[] = s[]
            d = d.unsafe_offset(self.stride >> 2)
            s = s.unsafe_offset(src.stride >> 2)
        for _ in range(zero_cols):
            d[] = 0
            d = d.unsafe_offset(self.stride >> 2)

    @always_inline
    def mark(self, epoch: UInt32, slots: Int):
        """Marks the row in the transform and editor channels and in the epochs of its first `slots` slots."""
        var hdr = self.hdr()
        var bit = UInt64(1) << UInt64(self.tile())
        hdr[].dirty_pos.changed_sim_mask |= bit
        hdr[].dirty_pos.changed_editor_mask |= bit
        hdr[].slab_max_epoch = max(hdr[].slab_max_epoch, epoch)
        var lane = self.lane()
        var te = self.epochs().unsafe_offset(self.tile())
        if lane != 0:
            te[] = max(te[], epoch)
        if slots <= 1:
            return
        var meta = self.epochs().unsafe_offset(slots * lane)
        for _ in range(1, slots):
            if lane != 0:
                te = te.unsafe_offset(lane)
                te[] = max(te[], epoch)
            meta[] = max(meta[], epoch)
            meta = meta.unsafe_offset(2)

    @always_inline
    def carry_epochs(self, src: Self, slots: Int):
        """The tile of this row keeps every slot epoch and dirty channel that the tile of the moved row had."""
        var sh = src.hdr()
        var dh = self.hdr()
        var to_tile = UInt64(self.tile())
        var from_tile = UInt64(src.tile())
        var masks = sh[].dirty_ch1_kinematics | sh[].dirty_ch2_render | sh[].dirty_cold_mask
        if (masks | UInt64(sh[].cold_max_epoch) | UInt64(sh[].slab_flags & SLAB_FLAG_HAS_SYNCED_ENTS)) != 0:
            dh[].slab_flags |= sh[].slab_flags & SLAB_FLAG_HAS_SYNCED_ENTS
            dh[].dirty_ch1_kinematics |= ((sh[].dirty_ch1_kinematics >> from_tile) & 1) << to_tile
            dh[].dirty_ch2_render |= ((sh[].dirty_ch2_render >> from_tile) & 1) << to_tile
            dh[].dirty_cold_mask |= ((sh[].dirty_cold_mask >> from_tile) & 1) << to_tile
            dh[].cold_max_epoch = max(dh[].cold_max_epoch, sh[].cold_max_epoch)
        if slots <= 1:
            return
        var s_lane = src.lane()
        var d_lane = self.lane()
        var s_te = src.epochs().unsafe_offset(src.tile())
        var d_te = self.epochs().unsafe_offset(self.tile())
        var s_meta = src.epochs().unsafe_offset(slots * s_lane)
        var d_meta = self.epochs().unsafe_offset(slots * d_lane)
        for _ in range(1, slots):
            s_te = s_te.unsafe_offset(s_lane)
            d_te = d_te.unsafe_offset(d_lane)
            var epoch = max(s_te[], s_meta[unsafe_offset=1]) if s_lane != 0 else s_meta[]
            var known = max(d_te[], d_meta[unsafe_offset=1]) if d_lane != 0 else d_meta[]
            if epoch > known:
                if d_lane != 0:
                    d_te[] = epoch
                d_meta[] = max(d_meta[], epoch)
            s_meta = s_meta.unsafe_offset(2)
            d_meta = d_meta.unsafe_offset(2)
