"""Zero-overhead slab tile and per-leaf planar SoA column views."""

from math.vec import TILE_WIDTH, TileF32
from ecs.slab import (
    slab_header,
    slab_blob_col_addr,
    cold_slab_col_addr,
)
from ecs.archetype import Archetype


@fieldwise_init
struct SoATileView(TrivialRegisterPassable):
    """Zero-overhead typed/SIMD view over a 64B-aligned hot AoS or cold sibling chunk column."""
    var slab_addr: UInt64
    var col_base_addr: UInt64
    var elem_bytes: UInt32
    var entity_count: UInt32

    @always_inline
    def is_valid(self) -> Bool:
        return self.col_base_addr != 0 and self.entity_count > 0

    @always_inline
    def full_tiles(self) -> Int:
        return Int(self.entity_count) >> 3

    @always_inline
    def load_f32_tile(self, tile_idx: Int, field_byte_off: Int = 0) -> TileF32:
        return slab_load_blob_f32_tile(
            self.col_base_addr, Int(self.elem_bytes), tile_idx * TILE_WIDTH, field_byte_off
        )

    @always_inline
    def store_f32_tile(self, tile_idx: Int, v: TileF32, field_byte_off: Int = 0):
        slab_store_blob_f32_tile(
            self.col_base_addr, Int(self.elem_bytes), tile_idx * TILE_WIDTH, v, field_byte_off
        )

    @always_inline
    def load_f32(self, row: Int, field_byte_off: Int = 0) -> Float32:
        return Pointer[Float32, MutUntrackedOrigin](
            unsafe_from_address=Int(self.col_base_addr) + row * Int(self.elem_bytes) + field_byte_off
        )[]

    @always_inline
    def store_f32(self, row: Int, val: Float32, field_byte_off: Int = 0):
        Pointer[Float32, MutUntrackedOrigin](
            unsafe_from_address=Int(self.col_base_addr) + row * Int(self.elem_bytes) + field_byte_off
        )[] = val

    @always_inline
    def ptr_at[T: AnyType](self, row: Int) -> Pointer[T, MutUntrackedOrigin]:
        return Pointer[T, MutUntrackedOrigin](
            unsafe_from_address=Int(self.col_base_addr) + row * Int(self.elem_bytes)
        )


@fieldwise_init
struct PlanarView[T: AnyType](TrivialRegisterPassable):
    """
    Zero-overhead per-field 64B-aligned planar SoA view over a STORAGE_TABLE_PLANAR_SOA column.
    Exposes direct 64B-aligned Pointer[Scalar[dt], MutUntrackedOrigin] per leaf field for
    single-instruction AVX2 W=8 SIMD sweeps on arbitrary user structs.
    """
    var slab_addr: UInt64
    var slot_base_addr: UInt64
    var entity_capacity: UInt32
    var entity_count: UInt32
    var leaf_col_addrs: SIMD[DType.uint64, 16]

    @staticmethod
    @always_inline
    def empty() -> Self:
        return Self(0, 0, 0, 0, SIMD[DType.uint64, 16](0))

    @always_inline
    def is_valid(self) -> Bool:
        return self.slot_base_addr != 0 and self.entity_count > 0

    @always_inline
    def full_tiles(self) -> Int:
        return Int(self.entity_count) >> 3

    @always_inline
    def col_ptr[dt: DType](self, leaf_idx: Int) -> Pointer[Scalar[dt], MutUntrackedOrigin]:
        return Pointer[Scalar[dt], MutUntrackedOrigin](
            unsafe_from_address=Int(self.leaf_col_addrs[leaf_idx])
        )

    @always_inline
    def col_f32(self, leaf_idx: Int) -> Pointer[Float32, MutUntrackedOrigin]:
        return self.col_ptr[DType.float32](leaf_idx)

    @always_inline
    def col_u32(self, leaf_idx: Int) -> Pointer[UInt32, MutUntrackedOrigin]:
        return self.col_ptr[DType.uint32](leaf_idx)

    @always_inline
    def col_i32(self, leaf_idx: Int) -> Pointer[Int32, MutUntrackedOrigin]:
        return self.col_ptr[DType.int32](leaf_idx)

    @always_inline
    def load_f32_tile(self, leaf_idx: Int, tile_idx: Int) -> TileF32:
        return self.col_f32(leaf_idx).unsafe_load[width=TILE_WIDTH](tile_idx * TILE_WIDTH)

    @always_inline
    def store_f32_tile(self, leaf_idx: Int, tile_idx: Int, v: TileF32):
        self.col_f32(leaf_idx).unsafe_store(tile_idx * TILE_WIDTH, v)

    @always_inline
    def load_tile[dt: DType, W: Int = TILE_WIDTH](self, leaf_idx: Int, tile_idx: Int) -> SIMD[dt, W]:
        return self.col_ptr[dt](leaf_idx).unsafe_load[width=W](tile_idx * W)

    @always_inline
    def store_tile[dt: DType, W: Int = TILE_WIDTH](self, leaf_idx: Int, tile_idx: Int, v: SIMD[dt, W]):
        self.col_ptr[dt](leaf_idx).unsafe_store(tile_idx * W, v)


@always_inline
def slab_load_blob_f32_tile(
    col_base_addr: UInt64,
    elem_bytes: Int,
    row_start: Int,
    field_byte_off: Int = 0,
) -> TileF32:
    """Loads a W=8 Float32 SIMD tile from a 64B-aligned blob column (contiguous AVX2 when elem_bytes == 4)."""
    var base = Int(col_base_addr) + row_start * elem_bytes + field_byte_off
    if elem_bytes == 4:
        return Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base).unsafe_load[width=TILE_WIDTH](0)
    return TileF32(
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base)[],
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + elem_bytes)[],
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + 2 * elem_bytes)[],
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + 3 * elem_bytes)[],
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + 4 * elem_bytes)[],
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + 5 * elem_bytes)[],
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + 6 * elem_bytes)[],
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + 7 * elem_bytes)[],
    )


@always_inline
def slab_store_blob_f32_tile(
    col_base_addr: UInt64,
    elem_bytes: Int,
    row_start: Int,
    v: TileF32,
    field_byte_off: Int = 0,
):
    """Stores a W=8 Float32 SIMD tile to a 64B-aligned blob column (contiguous AVX2 when elem_bytes == 4)."""
    var base = Int(col_base_addr) + row_start * elem_bytes + field_byte_off
    if elem_bytes == 4:
        Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base).unsafe_store(0, v)
        return
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base)[] = v[0]
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + elem_bytes)[] = v[1]
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + 2 * elem_bytes)[] = v[2]
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + 3 * elem_bytes)[] = v[3]
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + 4 * elem_bytes)[] = v[4]
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + 5 * elem_bytes)[] = v[5]
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + 6 * elem_bytes)[] = v[6]
    Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=base + 7 * elem_bytes)[] = v[7]


@always_inline
def ecs_arch_blob_view(arch: Archetype, slab_addr: UInt64, comp_id: Int) -> SoATileView:
    """Returns a zero-overhead SoATileView into hot AoS column `comp_id` of `slab_addr`."""
    var slot = arch.find_blob_slot(UInt8(comp_id))
    if slot < 0 or slab_addr == 0:
        return SoATileView(0, 0, 0, 0)
    var h = slab_header(slab_addr)[]
    var addr = slab_blob_col_addr(slab_addr, h, slot, arch.blob_elem_sizes, arch.blob_planar_mask)
    var is_planar = ((arch.blob_planar_mask >> UInt32(slot)) & 1) != 0
    var eb = UInt32(4) if is_planar else UInt32(arch.blob_elem_sizes[slot])
    return SoATileView(slab_addr, addr, eb, UInt32(h.entity_count))


@always_inline
def ecs_arch_cold_view(arch: Archetype, slab_addr: UInt64, comp_id: Int) -> SoATileView:
    """Returns a zero-overhead SoATileView into cold sibling column `comp_id` of `slab_addr` (0 if untouched)."""
    var slot = arch.find_cold_slot(UInt8(comp_id))
    if slot < 0 or slab_addr == 0:
        return SoATileView(0, 0, 0, 0)
    var h = slab_header(slab_addr)[]
    if h.cold_slab_ptr == 0:
        return SoATileView(slab_addr, 0, UInt32(arch.cold_blob_elem_sizes[slot]), UInt32(h.entity_count))
    var addr = cold_slab_col_addr(h.cold_slab_ptr, Int(h.entity_capacity), slot, arch.cold_blob_elem_sizes)
    return SoATileView(slab_addr, addr, UInt32(arch.cold_blob_elem_sizes[slot]), UInt32(h.entity_count))
