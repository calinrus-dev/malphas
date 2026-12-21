from std.reflection import reflect
from std.sys import size_of, align_of
from math.vec import TILE_WIDTH, TileF32
from ecs.types import PlanarSchemaInfo
from ecs.registry import (
    DTYPE_UNKNOWN,
    DTYPE_F32,
    DTYPE_F64,
    DTYPE_I32,
    DTYPE_U32,
    DTYPE_I64,
    DTYPE_U64,
    DTYPE_I16,
    DTYPE_U16,
    DTYPE_I8,
    DTYPE_U8,
    DTYPE_OPAQUE_POD,
    DTYPE_BOOL,
    FIELD_FLAG_COLD,
    FIELD_FLAG_GPU_POD,
    FIELD_FLAG_PLANAR_SOA,
    FIELD_FLAG_UI_SLIDER,
    FIELD_FLAG_UI_COLOR,
    FIELD_FLAG_UI_ANGLE,
    FIELD_FLAG_UI_READONLY,
    FIELD_FLAG_UI_VEC3_GROUP,
    FIELD_FLAG_UI_CHECKBOX,
    FIELD_LEAF_SHIFT,
    FieldDesc,
)
from ecs.slab import (
    align_up_64,
    slab_header,
    slab_blob_col_addr,
    cold_slab_col_addr,
)
from ecs.archetype import Archetype

comptime MAX_SCHEMA_LEAVES: Int = 32
comptime MAX_PLANAR_SOA_LEAVES: Int = 16
comptime STORAGE_AUTO: UInt8 = 0xFF


@fieldwise_init
struct Cold[T: Copyable & Deinitable](Copyable):
    """Zero-cost compile-time wrapper routing component T into STORAGE_TABLE_COLD sibling chunks."""
    var value: Self.T


@fieldwise_init
struct EcsColdTag(TrivialRegisterPassable):
    """Declarative @__annotation(EcsColdTag(1)) marker routing a component to cold storage."""
    var flag: UInt8


@fieldwise_init
struct UiColorTag(TrivialRegisterPassable):
    """Declarative @__annotation(UiColorTag(1)) marker for reflected color fields."""
    var flag: UInt8


@fieldwise_init
struct UiAngleTag(TrivialRegisterPassable):
    """Declarative @__annotation(UiAngleTag(1)) marker for reflected angle fields."""
    var flag: UInt8


@fieldwise_init
struct UiReadOnlyTag(TrivialRegisterPassable):
    """Declarative @__annotation(UiReadOnlyTag(1)) marker for read-only Inspector fields."""
    var flag: UInt8


def has_struct_annotation[T: AnyType, Ann: AnyType]() -> Bool:
    """Compile-time check for a struct annotation attached via @__annotation(...)."""
    comptime if not reflect[T].is_struct():
        return False
    else:
        comptime anns = reflect[T].annotations()
        comptime if len(anns) == 0:
            return False
        else:
            comptime for i in range(len(anns)):
                comptime if reflect[type_of(anns[i])].name() == reflect[Ann].name():
                    return True
            return False


@fieldwise_init
struct GpuPlanarLayoutDesc(TrivialRegisterPassable):
    """
    GPU_SWARM SoA BDA layout contract derived at comptime from PlanarSchema[T].
    Stores per-leaf 64B-block offsets (col_offsets_64) and 64-bit total_chunk_bytes so 1M-10M+
    GPU_SWARM buffers never overflow UInt32, bit-identical to CPU STORAGE_TABLE_PLANAR_SOA chunks.
    """
    var schema_hash: UInt64
    var struct_size: UInt32
    var struct_align: UInt32
    var leaf_count: UInt32
    var stride_64: UInt32              # Max leaf column span in 64B blocks
    var total_blocks_64: UInt32        # Total chunk size in 64B blocks (up to 256 GiB)
    var total_chunk_bytes: UInt64      # Exact 64-bit byte size across all leaves
    var is_gpu_pod_compatible: UInt8
    var is_cold: UInt8
    var pad0: UInt16
    var pad1: UInt32
    var col_offsets_64: SIMD[DType.uint32, 32]
    var leaf_sizes: SIMD[DType.uint16, 32]
    var leaf_dtypes: SIMD[DType.uint8, 32]

    @always_inline
    def leaf_byte_offset(self, leaf_idx: Int) -> UInt64:
        return UInt64(self.col_offsets_64[leaf_idx]) << 6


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


@always_inline
def ecs_arch_planar_view[T: AnyType](arch: Archetype, slab_addr: UInt64, comp_id: Int) -> PlanarView[T]:
    """Returns a zero-overhead PlanarView[T] with 64B-aligned per-leaf pointers for STORAGE_TABLE_PLANAR_SOA."""
    var slot = arch.find_blob_slot(UInt8(comp_id))
    if slot < 0 or slab_addr == 0 or ((arch.blob_planar_mask >> UInt32(slot)) & 1) == 0:
        return PlanarView[T].empty()
    var h = slab_header(slab_addr)[]
    var cap = Int(h.entity_capacity)
    var base = slab_blob_col_addr(slab_addr, h, slot, arch.blob_elem_sizes, arch.blob_planar_mask)
    var addrs = SIMD[DType.uint64, 16](0)
    var cur = base
    comptime sizes = PlanarSchema[T].leaf_sizes()
    comptime n_leaves = min(PlanarSchema[T].LEAF_COUNT, MAX_PLANAR_SOA_LEAVES)
    comptime for k in range(n_leaves):
        addrs[k] = cur
        cur += UInt64(align_up_64(cap * Int(sizes[k])))
    return PlanarView[T](slab_addr, base, UInt32(cap), UInt32(h.entity_count), addrs)


# =========================================================================
# Compile-Time Reflection Engine (`std.reflection.reflect`)
# =========================================================================
def _name_contains_cold(s: StringSpan) -> Bool:
    var b = s.as_bytes()
    var n = len(b)
    if n < 6:
        return False
    for i in range(n - 4):
        if (
            (i == 0 or b[i - 1] == UInt8(46))
            and b[i] == UInt8(67)
            and b[i + 1] == UInt8(111)
            and b[i + 2] == UInt8(108)
            and b[i + 3] == UInt8(100)
            and b[i + 4] == UInt8(91)
        ):
            return True
    return False


def _name_contains_ptr_or_str(s: StringSpan) -> Bool:
    var b = s.as_bytes()
    var n = len(b)
    if n < 6:
        return False
    for i in range(n - 5):
        if (
            b[i] == UInt8(80) and b[i + 1] == UInt8(111) and b[i + 2] == UInt8(105)
            and b[i + 3] == UInt8(110) and b[i + 4] == UInt8(116) and b[i + 5] == UInt8(101)
        ):
            return True
        if (
            b[i] == UInt8(83) and b[i + 1] == UInt8(116) and b[i + 2] == UInt8(114)
            and b[i + 3] == UInt8(105) and b[i + 4] == UInt8(110) and b[i + 5] == UInt8(103)
        ):
            return True
    return False


@always_inline
def is_cold_type[T: AnyType]() -> Bool:
    """Compile-time predicate detecting Cold[U] wrappers and @__annotation(EcsColdTag(1))."""
    return has_struct_annotation[T, EcsColdTag]() or _name_contains_cold(reflect[T].name())


@always_inline
def leaf_dtype_code[T: AnyType]() -> UInt8:
    """Identifies supported scalar leaf types at comptime (including Bool, Int, UInt)."""
    comptime nm = reflect[T].name()
    comptime if nm == reflect[Float32].name():
        return DTYPE_F32
    elif nm == reflect[Float64].name():
        return DTYPE_F64
    elif nm == reflect[Int32].name():
        return DTYPE_I32
    elif nm == reflect[UInt32].name():
        return DTYPE_U32
    elif nm == reflect[Int64].name():
        return DTYPE_I64
    elif nm == reflect[UInt64].name():
        return DTYPE_U64
    elif nm == reflect[Int16].name():
        return DTYPE_I16
    elif nm == reflect[UInt16].name():
        return DTYPE_U16
    elif nm == reflect[Int8].name():
        return DTYPE_I8
    elif nm == reflect[UInt8].name():
        return DTYPE_U8
    elif nm == reflect[Bool].name():
        return DTYPE_BOOL
    elif nm == reflect[Int].name():
        return DTYPE_I64 if size_of[Int]() == 8 else DTYPE_I32
    elif nm == reflect[UInt].name():
        return DTYPE_U64 if size_of[UInt]() == 8 else DTYPE_U32
    else:
        return DTYPE_UNKNOWN


@always_inline
def _is_leaf_node[T: AnyType]() -> Bool:
    """
    True for leaf scalars and raw MLIR primitive wrappers (SIMD[D, W], Array[E, N], Pointer).
    Does NOT collapse 1-field user wrapper structs (e.g., struct Health { var hp: Float32 })
    whose single field is itself a Mojo struct/scalar!
    """
    comptime if leaf_dtype_code[T]() != DTYPE_UNKNOWN:
        return True
    elif not reflect[T].is_struct():
        return True
    elif reflect[T].field_count() == 1:
        comptime F0 = reflect[T].field_types()[0]
        return not reflect[F0].is_struct()
    else:
        return False


def _count_leaves[T: AnyType]() -> Int:
    comptime if _is_leaf_node[T]():
        return 1
    else:
        comptime n = reflect[T].field_count()
        comptime if n == 0:
            return 0
        else:
            comptime types = reflect[T].field_types()
            var total = 0
            comptime for i in range(n):
                comptime F = types[i]
                total += _count_leaves[F]()
            return total


def _is_gpu_pod[T: AnyType]() -> Bool:
    """True iff T has zero pointers/strings/Bools and strictly portable GPU POD scalar leaves."""
    comptime if size_of[T]() <= 0:
        return False
    elif leaf_dtype_code[T]() == DTYPE_BOOL:
        return False
    elif leaf_dtype_code[T]() != DTYPE_UNKNOWN:
        return True
    elif _is_leaf_node[T]():
        return not _name_contains_ptr_or_str(reflect[T].name())
    else:
        comptime n = reflect[T].field_count()
        comptime if n == 0:
            return False
        else:
            comptime types = reflect[T].field_types()
            var ok = True
            comptime for i in range(n):
                comptime F = types[i]
                if not _is_gpu_pod[F]():
                    ok = False
            return ok


def _all_scalar_pod_leaves[T: AnyType]() -> Bool:
    comptime if _is_leaf_node[T]():
        return leaf_dtype_code[T]() != DTYPE_UNKNOWN and size_of[T]() >= 1 and size_of[T]() <= 8
    else:
        comptime n = reflect[T].field_count()
        comptime if n == 0:
            return False
        else:
            comptime types = reflect[T].field_types()
            var ok = True
            comptime for i in range(n):
                comptime F = types[i]
                if not _all_scalar_pod_leaves[F]():
                    ok = False
            return ok


def _is_planar_eligible[T: AnyType]() -> Bool:
    comptime if is_cold_type[T]():
        return False
    comptime lc = _count_leaves[T]()
    comptime if lc <= 0 or lc > MAX_PLANAR_SOA_LEAVES:
        return False
    return _all_scalar_pod_leaves[T]()


def _fnv_slice(h_in: UInt64, s: StringSpan) -> UInt64:
    var h = h_in
    var b = s.as_bytes()
    for i in range(len(b)):
        h ^= UInt64(b[i])
        h *= 1099511628211
    return h


def _fnv_u64(h_in: UInt64, v: UInt64) -> UInt64:
    var h = h_in
    for shift in range(8):
        h ^= (v >> UInt64(shift * 8)) & 0xFF
        h *= 1099511628211
    return h


def _hash_leaves[T: AnyType](h_in: UInt64, base_off: Int) -> UInt64:
    comptime if _is_leaf_node[T]():
        comptime code = leaf_dtype_code[T]()
        var eff_code = code if code != DTYPE_UNKNOWN else DTYPE_OPAQUE_POD
        var h = _fnv_u64(h_in, UInt64(eff_code))
        h = _fnv_u64(h, UInt64(size_of[T]()))
        h = _fnv_u64(h, UInt64(base_off))
        return h
    else:
        comptime n = reflect[T].field_count()
        comptime names = reflect[T].field_names()
        comptime types = reflect[T].field_types()
        var h = h_in
        comptime for i in range(n):
            comptime fnm = names[i]
            comptime F = types[i]
            comptime foff = reflect[T].field_offset[index=i]()
            h = _fnv_slice(h, fnm)
            h = _hash_leaves[F](h, base_off + foff)
        return h


def schema_hash_of[T: AnyType]() -> UInt64:
    """
    Deterministic compile-time FNV-1a 64-bit schema hash over reflect[T].name()
    plus every flattened leaf's name, dtype code, byte size, and byte offset.
    """
    var h: UInt64 = 14695981039346656037
    h = _fnv_slice(h, reflect[T].name())
    h = _hash_leaves[T](h, 0)
    return h | 1


def _fill_leaf_meta[T: AnyType](
    base_off: Int,
    mut cursor: Int,
    mut offs: SIMD[DType.uint16, 32],
    mut sizes: SIMD[DType.uint16, 32],
    mut dtypes: SIMD[DType.uint8, 32],
):
    comptime if _is_leaf_node[T]():
        if cursor < MAX_SCHEMA_LEAVES:
            comptime code = leaf_dtype_code[T]()
            offs[cursor] = UInt16(base_off)
            sizes[cursor] = UInt16(size_of[T]())
            dtypes[cursor] = code if code != DTYPE_UNKNOWN else DTYPE_OPAQUE_POD
            cursor += 1
    else:
        comptime n = reflect[T].field_count()
        comptime types = reflect[T].field_types()
        comptime for i in range(n):
            comptime F = types[i]
            comptime foff = reflect[T].field_offset[index=i]()
            _fill_leaf_meta[F](base_off + foff, cursor, offs, sizes, dtypes)


@always_inline
def _set_byte_24(mut w0: UInt64, mut w1: UInt64, mut w2: UInt64, idx: Int, ch: UInt8):
    var c = UInt64(ch)
    if idx < 8:
        w0 |= c << UInt64(idx * 8)
    elif idx < 16:
        w1 |= c << UInt64((idx - 8) * 8)
    else:
        w2 |= c << UInt64((idx - 16) * 8)


def _append_path_24(
    w0: UInt64, w1: UInt64, w2: UInt64, nlen: UInt8,
    seg: StringSpan,
    mut ow0: UInt64, mut ow1: UInt64, mut ow2: UInt64, mut olen: UInt8,
):
    ow0 = w0; ow1 = w1; ow2 = w2
    var pos = Int(nlen)
    if pos > 0 and pos < 24:
        _set_byte_24(ow0, ow1, ow2, pos, UInt8(46))  # '.'
        pos += 1
    var b = seg.as_bytes()
    var m = len(b)
    var i = 0
    while i < m and pos < 24:
        _set_byte_24(ow0, ow1, ow2, pos, b[i])
        pos += 1
        i += 1
    olen = UInt8(pos)


def _fnv_packed_24(w0: UInt64, w1: UInt64, w2: UInt64, nlen: UInt8) -> UInt64:
    var h: UInt64 = 14695981039346656037
    var n = Int(nlen)
    for i in range(n):
        var c: UInt64
        if i < 8:
            c = (w0 >> UInt64(i * 8)) & 0xFF
        elif i < 16:
            c = (w1 >> UInt64((i - 8) * 8)) & 0xFF
        else:
            c = (w2 >> UInt64((i - 16) * 8)) & 0xFF
        h = (h ^ c) * 1099511628211
    return h


def _ui_hint_flags_for_leaf(dtype: UInt8, seg: StringSpan) -> UInt32:
    var fl: UInt32 = 0
    if dtype == DTYPE_BOOL:
        fl |= FIELD_FLAG_UI_CHECKBOX
    elif dtype == DTYPE_F32 or dtype == DTYPE_F64:
        fl |= FIELD_FLAG_UI_SLIDER
    if seg == "yaw" or seg == "pitch" or seg == "roll" or seg == "angle" or seg == "yaw_angle":
        fl |= FIELD_FLAG_UI_ANGLE
    elif seg == "color" or seg == "rgba" or seg == "albedo" or seg == "tint":
        fl |= FIELD_FLAG_UI_COLOR
    return fl


def _is_vec3_struct[T: AnyType]() -> Bool:
    comptime if not reflect[T].is_struct() or reflect[T].field_count() != 3:
        return False
    else:
        comptime names = reflect[T].field_names()
        comptime types = reflect[T].field_types()
        comptime n0 = names[0]
        comptime n1 = names[1]
        comptime n2 = names[2]
        return (
            n0 == "x" and n1 == "y" and n2 == "z"
            and leaf_dtype_code[types[0]]() == DTYPE_F32
            and leaf_dtype_code[types[1]]() == DTYPE_F32
            and leaf_dtype_code[types[2]]() == DTYPE_F32
        )


def _ui_annotation_flags[T: AnyType]() -> UInt32:
    var fl: UInt32 = 0
    comptime if has_struct_annotation[T, UiColorTag]():
        fl |= FIELD_FLAG_UI_COLOR
    comptime if has_struct_annotation[T, UiAngleTag]():
        fl |= FIELD_FLAG_UI_ANGLE
    comptime if has_struct_annotation[T, UiReadOnlyTag]():
        fl |= FIELD_FLAG_UI_READONLY
    return fl


def _emit_field_descs_rec[T: AnyType](
    out_buf: Pointer[FieldDesc, MutUntrackedOrigin],
    max_out: Int,
    comp_id: UInt32,
    base_flags: UInt32,
    base_off: Int,
    pw0: UInt64,
    pw1: UInt64,
    pw2: UInt64,
    plen: UInt8,
    last_seg: StringSpan,
    mut cursor: Int,
):
    comptime if _is_leaf_node[T]():
        if cursor < max_out:
            comptime code = leaf_dtype_code[T]()
            var eff_code = code if code != DTYPE_UNKNOWN else DTYPE_OPAQUE_POD
            var w0 = pw0; var w1 = pw1; var w2 = pw2; var nlen = plen
            if nlen == 0:
                _append_path_24(0, 0, 0, 0, last_seg, w0, w1, w2, nlen)
            var nh = _fnv_packed_24(w0, w1, w2, nlen)
            var ui_fl = _ui_hint_flags_for_leaf(eff_code, last_seg) | _ui_annotation_flags[T]()
            var leaf_bits = UInt32(cursor & 0xFF) << FIELD_LEAF_SHIFT
            out_buf[unsafe_offset=cursor] = FieldDesc(
                nh, w0, w1, w2,
                UInt16(base_off), UInt16(size_of[T]()), UInt16(align_of[T]()),
                eff_code, nlen, base_flags | ui_fl | leaf_bits, comp_id,
            )
            cursor += 1
    else:
        comptime n = reflect[T].field_count()
        comptime names = reflect[T].field_names()
        comptime types = reflect[T].field_types()
        comptime is_cold_wrap = is_cold_type[T]()
        comptime vec_flag = FIELD_FLAG_UI_VEC3_GROUP if _is_vec3_struct[T]() else UInt32(0)
        comptime ann_flag = _ui_annotation_flags[T]()
        comptime for i in range(n):
            comptime fnm = names[i]
            comptime F = types[i]
            comptime foff = reflect[T].field_offset[index=i]()
            var cw0 = pw0; var cw1 = pw1; var cw2 = pw2; var clen = plen
            comptime if not (is_cold_wrap and fnm == "value"):
                _append_path_24(pw0, pw1, pw2, plen, fnm, cw0, cw1, cw2, clen)
            _emit_field_descs_rec[F](
                out_buf, max_out, comp_id, base_flags | vec_flag | ann_flag, base_off + foff,
                cw0, cw1, cw2, clen, fnm, cursor,
            )


struct PlanarSchema[T: AnyType]:
    """
    Compile-time struct-to-SoA planarization & metadata synthesizer over std.reflection.reflect.
    Zero runtime cost: leaf counts, hashes, sizes, offsets, GPU POD and planar traits fold at comptime.
    """
    comptime LEAF_COUNT: Int = _count_leaves[Self.T]()
    comptime SIZE_BYTES: Int = size_of[Self.T]()
    comptime ALIGN_BYTES: Int = align_of[Self.T]()
    comptime SCHEMA_HASH: UInt64 = schema_hash_of[Self.T]()
    comptime IS_COLD: Bool = is_cold_type[Self.T]()
    comptime IS_GPU_POD: Bool = _is_gpu_pod[Self.T]()
    comptime IS_PLANAR_ELIGIBLE: Bool = _is_planar_eligible[Self.T]()

    @staticmethod
    def leaf_offsets() -> SIMD[DType.uint16, 32]:
        var offs = SIMD[DType.uint16, 32](0)
        var sizes = SIMD[DType.uint16, 32](0)
        var dtypes = SIMD[DType.uint8, 32](0)
        var c = 0
        _fill_leaf_meta[Self.T](0, c, offs, sizes, dtypes)
        return offs

    @staticmethod
    def leaf_sizes() -> SIMD[DType.uint16, 32]:
        var offs = SIMD[DType.uint16, 32](0)
        var sizes = SIMD[DType.uint16, 32](0)
        var dtypes = SIMD[DType.uint8, 32](0)
        var c = 0
        _fill_leaf_meta[Self.T](0, c, offs, sizes, dtypes)
        return sizes

    @staticmethod
    def leaf_dtypes() -> SIMD[DType.uint8, 32]:
        var offs = SIMD[DType.uint16, 32](0)
        var sizes = SIMD[DType.uint16, 32](0)
        var dtypes = SIMD[DType.uint8, 32](0)
        var c = 0
        _fill_leaf_meta[Self.T](0, c, offs, sizes, dtypes)
        return dtypes

    @staticmethod
    def gpu_layout(entity_cap: Int = 512) -> GpuPlanarLayoutDesc:
        """Emits GPU_SWARM 64B-aligned planar SoA BDA layout descriptor (64-bit overflow-safe)."""
        var offs = SIMD[DType.uint16, 32](0)
        var sizes = SIMD[DType.uint16, 32](0)
        var dtypes = SIMD[DType.uint8, 32](0)
        var c = 0
        _fill_leaf_meta[Self.T](0, c, offs, sizes, dtypes)
        var col_offs_64 = SIMD[DType.uint32, 32](0)
        var byte_cursor: UInt64 = 0
        var max_leaf_sz: Int = 1
        var cap64 = UInt64(max(entity_cap, 0))
        for i in range(c):
            var lsz = Int(sizes[i])
            if lsz > max_leaf_sz:
                max_leaf_sz = lsz
            col_offs_64[i] = UInt32(byte_cursor >> 6)
            var span = (cap64 * UInt64(lsz) + 63) & ~UInt64(63)
            byte_cursor += span
        var max_span = (cap64 * UInt64(max_leaf_sz) + 63) & ~UInt64(63)
        return GpuPlanarLayoutDesc(
            Self.SCHEMA_HASH,
            UInt32(Self.SIZE_BYTES),
            UInt32(Self.ALIGN_BYTES),
            UInt32(c),
            UInt32(max_span >> 6),
            UInt32(byte_cursor >> 6),
            byte_cursor,
            UInt8(1) if Self.IS_GPU_POD else UInt8(0),
            UInt8(1) if Self.IS_COLD else UInt8(0),
            0, 0,
            col_offs_64,
            sizes,
            dtypes,
        )

    @staticmethod
    @always_inline
    def abi_schema(type_id: UInt32) -> PlanarSchemaInfo:
        """Emits 32B C-ABI PlanarSchemaInfo (binary identical to MalphasComponentSchema)."""
        var flags: UInt32 = (FIELD_FLAG_COLD if Self.IS_COLD else UInt32(0)) | (FIELD_FLAG_GPU_POD if Self.IS_GPU_POD else UInt32(0))
        return PlanarSchemaInfo(
            Self.SCHEMA_HASH,
            type_id,
            UInt32(Self.SIZE_BYTES),
            UInt32(Self.ALIGN_BYTES),
            flags,
            0,
        )

    @staticmethod
    def emit_field_descs(
        out_buf: Pointer[FieldDesc, MutUntrackedOrigin],
        max_out: Int,
        comp_id: UInt32,
        is_cold_override: Bool = False,
        is_planar_soa: Bool = False,
    ) -> Int:
        var cold_bit = FIELD_FLAG_COLD if (Self.IS_COLD or is_cold_override) else UInt32(0)
        var pod_bit = FIELD_FLAG_GPU_POD if Self.IS_GPU_POD else UInt32(0)
        var planar_bit = FIELD_FLAG_PLANAR_SOA if is_planar_soa else UInt32(0)
        var cursor = 0
        _emit_field_descs_rec[Self.T](
            out_buf, max_out, comp_id, cold_bit | pod_bit | planar_bit, 0,
            0, 0, 0, 0, reflect[Self.T].name(), cursor,
        )
        return cursor
