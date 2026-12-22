"""Mojo 1.3.0 typed ECS views, named Span access, annotations, and sum types.

Zero runtime overhead and zero C-ABI breakage: all field indexes, types, and
annotation checks fold strictly at compile time via `std.reflection.reflect`.
"""

from std.benchmark import keep
from std.reflection import reflect
from std.sys import size_of
from math.vec import TILE_WIDTH
from ecs.planar_meta import (
    MAX_PLANAR_SOA_LEAVES,
    EcsColdTag,
    PlanarSchema,
    PlanarView,
    UiAngleTag,
    UiColorTag,
    UiReadOnlyTag,
    ecs_arch_planar_view,
    has_struct_annotation,
    leaf_dtype_code,
)
from ecs.planar_views import slab_fma_col_4x, slab_scale_col_4x
from ecs.registry import (
    DTYPE_F32,
    DTYPE_UNKNOWN,
    MAX_COMPONENTS,
    STORAGE_SPARSE_SET,
    STORAGE_TABLE_BLOB,
    STORAGE_TABLE_COLD,
    STORAGE_TABLE_PLANAR_SOA,
    STORAGE_TAG_ZERO,
)
from ecs.slab import align_up_64, slab_blob_col_addr, slab_header
from ecs.slab_ops import slab_slot_mark_row
from ecs.archetype import (
    HOOK_MASK_DYN_SENTINEL,
    OBS_ON_SET,
    Archetype,
    entity_generation,
    entity_index,
)
from ecs.world_core import EcsWorld, _fire_comp_lifecycle, _fire_observers_comp_id


enum StorageClass(Copyable, Movable, Equatable):
    """Typed Mojo 1.3 storage policy enum mirroring the C-ABI UInt8 codes."""

    case auto
    case planar_soa
    case table_blob
    case table_cold
    case sparse_set
    case tag_zero

    def to_u8(self) -> UInt8:
        match self:
            case StorageClass.auto:
                return 0xFF
            case StorageClass.planar_soa:
                return STORAGE_TABLE_PLANAR_SOA
            case StorageClass.table_blob:
                return STORAGE_TABLE_BLOB
            case StorageClass.table_cold:
                return STORAGE_TABLE_COLD
            case StorageClass.sparse_set:
                return STORAGE_SPARSE_SET
            case StorageClass.tag_zero:
                return STORAGE_TAG_ZERO

    @staticmethod
    def from_u8(v: UInt8) -> Self:
        if v == STORAGE_TABLE_PLANAR_SOA:
            return StorageClass.planar_soa
        if v == STORAGE_TABLE_BLOB:
            return StorageClass.table_blob
        if v == STORAGE_TABLE_COLD:
            return StorageClass.table_cold
        if v == STORAGE_SPARSE_SET:
            return StorageClass.sparse_set
        if v == STORAGE_TAG_ZERO:
            return StorageClass.tag_zero
        return StorageClass.auto


enum EcsStatus(Copyable, Movable, Equatable):
    """Typed Mojo 1.3 ECS operation status enum mirroring negative Int32 codes."""

    case ok
    case invalid_entity
    case not_found
    case capacity_exceeded
    case corrupt_snapshot
    case oom

    @staticmethod
    def from_code(rc: Int32) -> Self:
        if rc >= 0:
            return EcsStatus.ok
        if rc == -1:
            return EcsStatus.invalid_entity
        if rc == -2:
            return EcsStatus.not_found
        if rc == -3:
            return EcsStatus.capacity_exceeded
        if rc == -4:
            return EcsStatus.corrupt_snapshot
        return EcsStatus.oom


@always_inline
def planar_field_index[T: AnyType, name: StringLiteral]() -> Int:
    """Resolves a struct field's planar SoA column index strictly at compile time."""
    return reflect[T].field_index[name]()


@always_inline
def planar_col_named[
    T: AnyType, name: StringLiteral, dt: DType
](view: PlanarView[T]) -> Pointer[Scalar[dt], MutUntrackedOrigin]:
    """Returns a 64B-aligned mutable column pointer validated by field name and DType."""
    comptime idx = reflect[T].field_index[name]()
    comptime FT = reflect[T].field_types()[idx]
    comptime assert reflect[FT].name() == reflect[Scalar[dt]].name(), "planar_col_named DType mismatch"
    return view.col_ptr[dt](idx)


@always_inline
def planar_span_named[
    T: AnyType, name: StringLiteral, dt: DType
](view: PlanarView[T]) -> Span[Scalar[dt], MutUntrackedOrigin]:
    """Returns a bounds-aware Mojo 1.3 Span over a planar SoA column by field name."""
    var ptr = planar_col_named[T, name, dt](view)
    return Span(unsafe_ptr=ptr, length=Int(view.entity_count))


@always_inline
def planar_load_tile_named[
    T: AnyType, name: StringLiteral, dt: DType, W: Int = TILE_WIDTH
](view: PlanarView[T], tile_idx: Int) -> SIMD[dt, W]:
    """Loads a SIMD tile from a planar SoA column selected by field name at comptime."""
    return planar_col_named[T, name, dt](view).unsafe_load[width=W](tile_idx * W)


@always_inline
def planar_store_tile_named[
    T: AnyType, name: StringLiteral, dt: DType, W: Int = TILE_WIDTH
](view: PlanarView[T], tile_idx: Int, v: SIMD[dt, W]):
    """Stores a SIMD tile into a planar SoA column selected by field name at comptime."""
    planar_col_named[T, name, dt](view).unsafe_store(tile_idx * W, v)


def planar_read_row[T: TrivialRegisterPassable](view: PlanarView[T], row: Int, mut out_val: T):
    """Gathers one flat planar SoA row into `out_val` via `reflect[T].field_ref`."""
    comptime n = reflect[T].field_count()
    comptime types = reflect[T].field_types()
    comptime for i in range(n):
        comptime F = types[i]
        var src_addr = view.leaf_col_addrs[i] + UInt64(row * size_of[F]())
        var dst_p = Pointer(to=reflect[T].field_ref[i](out_val)).unsafe_bitcast[UInt8]()
        var src_p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(src_addr))
        for b in range(size_of[F]()):
            dst_p[unsafe_offset=b] = src_p[unsafe_offset=b]
    keep(out_val)


def planar_write_row[T: TrivialRegisterPassable](view: PlanarView[T], row: Int, val: T):
    """Scatters `val` into one flat planar SoA row via `reflect[T].field_ref`."""
    var local_val = val
    comptime n = reflect[T].field_count()
    comptime types = reflect[T].field_types()
    comptime for i in range(n):
        comptime F = types[i]
        var dst_addr = view.leaf_col_addrs[i] + UInt64(row * size_of[F]())
        var src_p = Pointer(to=reflect[T].field_ref[i](local_val)).unsafe_bitcast[UInt8]()
        var dst_p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(dst_addr))
        for b in range(size_of[F]()):
            dst_p[unsafe_offset=b] = src_p[unsafe_offset=b]
    keep(local_val)


def ecs_for_each_planar[
    T: AnyType, func: def(PlanarView[T]) thin -> None
](world: EcsWorld, comp_id: Int):
    """Sweeps every non-empty planar SoA slab holding `comp_id` over contiguous slab_ptrs."""
    var archs = world.archetypes()
    for ai in range(Int(world.archetype_count)):
        var arch_p = archs.unsafe_offset(ai)
        var slot = arch_p[].find_blob_slot(UInt8(comp_id))
        if slot < 0 or ((arch_p[].blob_planar_mask >> UInt32(slot)) & 1) == 0:
            continue
        var n_s = Int(arch_p[].slab_count)
        if arch_p[].slab_ptrs_ptr != 0:
            var s_arr = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(arch_p[].slab_ptrs_ptr))
            for s_i in range(n_s):
                var s_addr = s_arr[unsafe_offset=s_i]
                if slab_header(s_addr)[].entity_count > 0:
                    func(ecs_arch_planar_view[T](arch_p[], s_addr, comp_id))
        else:
            var s_addr = arch_p[].head_slab_ptr
            while s_addr != 0:
                var hdr = slab_header(s_addr)[]
                if hdr.entity_count > 0:
                    func(ecs_arch_planar_view[T](arch_p[], s_addr, comp_id))
                s_addr = hdr.next_slab_ptr


def ecs_for_each_planar_ctx[
    T: AnyType, Ctx: AnyType, func: def(PlanarView[T], mut Ctx) thin -> None
](world: EcsWorld, comp_id: Int, mut ctx: Ctx):
    """Sweeps every non-empty planar SoA slab holding `comp_id` with mutable caller state."""
    var archs = world.archetypes()
    for ai in range(Int(world.archetype_count)):
        var arch_p = archs.unsafe_offset(ai)
        var slot = arch_p[].find_blob_slot(UInt8(comp_id))
        if slot < 0 or ((arch_p[].blob_planar_mask >> UInt32(slot)) & 1) == 0:
            continue
        var n_s = Int(arch_p[].slab_count)
        if arch_p[].slab_ptrs_ptr != 0:
            var s_arr = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(arch_p[].slab_ptrs_ptr))
            for s_i in range(n_s):
                var s_addr = s_arr[unsafe_offset=s_i]
                if slab_header(s_addr)[].entity_count > 0:
                    func(ecs_arch_planar_view[T](arch_p[], s_addr, comp_id), ctx)
        else:
            var s_addr = arch_p[].head_slab_ptr
            while s_addr != 0:
                var hdr = slab_header(s_addr)[]
                if hdr.entity_count > 0:
                    func(ecs_arch_planar_view[T](arch_p[], s_addr, comp_id), ctx)
                s_addr = hdr.next_slab_ptr


# =========================================================================
# Fast Zero-Copy Comptime Planar Gather/Scatter & Multi-Leaf Fused AVX2 Ops
# =========================================================================
@always_inline
def _is_scalar_leaf[T: AnyType]() -> Bool:
    comptime if leaf_dtype_code[T]() != DTYPE_UNKNOWN:
        return True
    elif not reflect[T].is_struct():
        return True
    elif reflect[T].field_count() == 1:
        comptime F0 = reflect[T].field_types()[0]
        return not reflect[F0].is_struct()
    else:
        return False


@always_inline
def _gather_planar_leaves[T: AnyType](
    mut out_val: T,
    cap: Int,
    stride_4b: Int,
    row: Int,
    mut cur_addr: UInt64,
):
    comptime if _is_scalar_leaf[T]():
        comptime sz = size_of[T]()
        var dst_p = Pointer(to=out_val).unsafe_bitcast[UInt8]()
        var src_addr = Int(cur_addr) + row * sz
        comptime if sz == 4:
            dst_p.unsafe_bitcast[UInt32]()[] = Pointer[UInt32, ImmAnyOrigin](unsafe_from_address=src_addr)[]
            cur_addr += UInt64(stride_4b)
        elif sz == 8:
            dst_p.unsafe_bitcast[UInt64]()[] = Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=src_addr)[]
            cur_addr += UInt64(align_up_64(cap * 8))
        elif sz == 2:
            dst_p.unsafe_bitcast[UInt16]()[] = Pointer[UInt16, ImmAnyOrigin](unsafe_from_address=src_addr)[]
            cur_addr += UInt64(align_up_64(cap * 2))
        elif sz == 1:
            dst_p[] = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=src_addr)[]
            cur_addr += UInt64(align_up_64(cap))
        else:
            var src_p = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=src_addr)
            for b in range(sz):
                dst_p[unsafe_offset=b] = src_p[unsafe_offset=b]
            cur_addr += UInt64(align_up_64(cap * sz))
    else:
        comptime n = reflect[T].field_count()
        comptime for i in range(n):
            _gather_planar_leaves(reflect[T].field_ref[i](out_val), cap, stride_4b, row, cur_addr)


@always_inline
def _scatter_planar_leaves[T: AnyType](
    val: T,
    cap: Int,
    stride_4b: Int,
    row: Int,
    mut cur_addr: UInt64,
):
    comptime if _is_scalar_leaf[T]():
        comptime sz = size_of[T]()
        var src_p = Pointer(to=val).unsafe_bitcast[UInt8]()
        var dst_addr = Int(cur_addr) + row * sz
        comptime if sz == 4:
            Pointer[UInt32, MutUntrackedOrigin](unsafe_from_address=dst_addr)[] = src_p.unsafe_bitcast[UInt32]()[]
            cur_addr += UInt64(stride_4b)
        elif sz == 8:
            Pointer[UInt64, MutUntrackedOrigin](unsafe_from_address=dst_addr)[] = src_p.unsafe_bitcast[UInt64]()[]
            cur_addr += UInt64(align_up_64(cap * 8))
        elif sz == 2:
            Pointer[UInt16, MutUntrackedOrigin](unsafe_from_address=dst_addr)[] = src_p.unsafe_bitcast[UInt16]()[]
            cur_addr += UInt64(align_up_64(cap * 2))
        elif sz == 1:
            Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst_addr)[] = src_p[]
            cur_addr += UInt64(align_up_64(cap))
        else:
            var dst_p = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=dst_addr)
            for b in range(sz):
                dst_p[unsafe_offset=b] = src_p[unsafe_offset=b]
            cur_addr += UInt64(align_up_64(cap * sz))
    else:
        comptime n = reflect[T].field_count()
        comptime for i in range(n):
            _scatter_planar_leaves(reflect[T].field_ref[i](val), cap, stride_4b, row, cur_addr)


@always_inline
def _find_blob_slot_fast(arch_p: Pointer[Archetype, MutUntrackedOrigin], comp_id: UInt8) -> Int:
    var n = Int(arch_p[].blob_col_count)
    if n <= 0:
        return -1
    if arch_p[].blob_comp_ids[0] == comp_id:
        return 0
    for i in range(1, n):
        if arch_p[].blob_comp_ids[i] == comp_id:
            return i
    return -1


@always_inline
def ecs_get_planar_fast[T: TrivialRegisterPassable](
    world: EcsWorld,
    entity_id: UInt64,
    comp_id: Int,
    mut out_val: T,
) -> Bool:
    """Zero-copy checked O(1) random lookup for STORAGE_TABLE_PLANAR_SOA user structs (matches ecs_get_pos_checked)."""
    var idx = Int(entity_index(entity_id))
    if idx <= 0 or idx >= Int(world.max_entities) or comp_id < 64 or comp_id >= MAX_COMPONENTS:
        return False
    var rec = world.entities()[unsafe_offset=idx]
    if not rec.is_alive() or world.generation_of(idx) != entity_generation(entity_id):
        return False
    var arch_p = world.archetypes().unsafe_offset(Int(rec.archetype_idx))
    var b_slot = _find_blob_slot_fast(arch_p, UInt8(comp_id))
    if b_slot < 0 or ((arch_p[].blob_planar_mask >> UInt32(b_slot)) & 1) == 0:
        return False
    var hdr_p = slab_header(rec.slab_ptr)
    var cap = Int(hdr_p[].entity_capacity)
    var stride_4b = Int(hdr_p[].col_stride_64) << 6
    var cur_addr: UInt64
    if b_slot == 0 and hdr_p[].active_col_mask == 0:
        cur_addr = rec.slab_ptr + UInt64(Int(rec.col0_block) << 6)
    else:
        cur_addr = slab_blob_col_addr(rec.slab_ptr, hdr_p[], b_slot, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask)
    _gather_planar_leaves(out_val, cap, stride_4b, Int(rec.row_in_slab), cur_addr)
    keep(out_val)
    return True


@always_inline
def ecs_set_planar_fast[T: TrivialRegisterPassable](
    mut world: EcsWorld,
    entity_id: UInt64,
    comp_id: Int,
    val: T,
) -> Bool:
    """Zero-copy in-place update + per-slot dirty marking for STORAGE_TABLE_PLANAR_SOA (returns False if absent)."""
    var idx = Int(entity_index(entity_id))
    if idx <= 0 or idx >= Int(world.max_entities) or comp_id < 64 or comp_id >= MAX_COMPONENTS:
        return False
    var rec = world.entities()[unsafe_offset=idx]
    if not rec.is_alive() or world.generation_of(idx) != entity_generation(entity_id):
        return False
    var arch_p = world.archetypes().unsafe_offset(Int(rec.archetype_idx))
    var b_slot = _find_blob_slot_fast(arch_p, UInt8(comp_id))
    if b_slot < 0 or ((arch_p[].blob_planar_mask >> UInt32(b_slot)) & 1) == 0:
        return False
    var hdr_p = slab_header(rec.slab_ptr)
    var cap = Int(hdr_p[].entity_capacity)
    var stride_4b = Int(hdr_p[].col_stride_64) << 6
    var cur_addr: UInt64
    if b_slot == 0 and hdr_p[].active_col_mask == 0:
        cur_addr = rec.slab_ptr + UInt64(Int(rec.col0_block) << 6)
    else:
        cur_addr = slab_blob_col_addr(rec.slab_ptr, hdr_p[], b_slot, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask)
    var row = Int(rec.row_in_slab)
    var local_val = val
    _scatter_planar_leaves(local_val, cap, stride_4b, row, cur_addr)
    keep(local_val)
    slab_slot_mark_row(rec.slab_ptr, b_slot, row, world.change_epoch)
    if (world.observer_mask & HOOK_MASK_DYN_SENTINEL) != 0:
        _fire_observers_comp_id(world, comp_id, OBS_ON_SET, entity_id)
    if (world.comp_hook_mask_lo & HOOK_MASK_DYN_SENTINEL) != 0:
        _fire_comp_lifecycle(world, comp_id, OBS_ON_SET, entity_id)
    return True


@always_inline
def _all_f32_leaves[T: AnyType]() -> Bool:
    comptime n = PlanarSchema[T].LEAF_COUNT
    comptime if n <= 0 or n > MAX_PLANAR_SOA_LEAVES:
        return False
    comptime dts = PlanarSchema[T].leaf_dtypes()
    comptime for k in range(n):
        comptime if dts[k] != DTYPE_F32:
            return False
    return True


@always_inline
def planar_fma_into[T: AnyType, U: AnyType](dst: PlanarView[T], src: PlanarView[U], scale: Float32):
    """4x-unrolled base-only AVX2 FMA (dst += src * scale) with full-slab contiguous multi-leaf fusion."""
    comptime n = PlanarSchema[T].LEAF_COUNT
    comptime assert n == PlanarSchema[U].LEAF_COUNT and _all_f32_leaves[T]() and _all_f32_leaves[U]()
    var n_tiles = (Int(dst.entity_count) + TILE_WIDTH - 1) >> 3
    if n_tiles <= 0:
        return
    var cap = Int(dst.entity_capacity)
    if n > 1 and n_tiles * TILE_WIDTH == cap and (cap & 15) == 0:
        slab_fma_col_4x(dst.leaf_col_addrs[0], src.leaf_col_addrs[0], n_tiles * n, scale)
    else:
        comptime for k in range(n):
            slab_fma_col_4x(dst.leaf_col_addrs[k], src.leaf_col_addrs[k], n_tiles, scale)


@always_inline
def planar_scale_all[T: AnyType](dst: PlanarView[T], scale: Float32):
    """4x-unrolled base-only AVX2 scale (dst *= scale) with full-slab contiguous multi-leaf fusion."""
    comptime n = PlanarSchema[T].LEAF_COUNT
    comptime assert _all_f32_leaves[T]()
    var n_tiles = (Int(dst.entity_count) + TILE_WIDTH - 1) >> 3
    if n_tiles <= 0:
        return
    var cap = Int(dst.entity_capacity)
    if n > 1 and n_tiles * TILE_WIDTH == cap and (cap & 15) == 0:
        slab_scale_col_4x(dst.leaf_col_addrs[0], n_tiles * n, scale)
    else:
        comptime for k in range(n):
            slab_scale_col_4x(dst.leaf_col_addrs[k], n_tiles, scale)
