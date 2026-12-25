"""Mojo 1.3.0 typed ECS views, named Span access, annotations, and sum types.

Zero runtime overhead and zero C-ABI breakage: all field indexes, types, and
annotation checks fold strictly at compile time via `std.reflection.reflect`.
"""

from std.benchmark import keep
from std.reflection import reflect
from std.sys import size_of
from math.vec import TILE_WIDTH
from ecs.planar_meta import (
    EcsColdTag,
    PlanarView,
    UiAngleTag,
    UiColorTag,
    UiReadOnlyTag,
    ecs_arch_planar_view,
    has_struct_annotation,
)
from ecs.registry import (
    STORAGE_SPARSE_SET,
    STORAGE_TABLE_BLOB,
    STORAGE_TABLE_COLD,
    STORAGE_TABLE_PLANAR_SOA,
    STORAGE_TAG_ZERO,
)
from ecs.slab import slab_header
from ecs.world_core import EcsWorld
from ecs.world_memory import copy_leaf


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
        var src_p = view.col_ptr[DType.uint8](i).unsafe_offset(row * size_of[F]())
        copy_leaf[size_of[F]()](Pointer(to=reflect[T].field_ref[i](out_val)).unsafe_bitcast[UInt8](), src_p)
    keep(out_val)


def planar_write_row[T: TrivialRegisterPassable](view: PlanarView[T], row: Int, val: T):
    """Scatters `val` into one flat planar SoA row via `reflect[T].field_ref`."""
    var local_val = val
    comptime n = reflect[T].field_count()
    comptime types = reflect[T].field_types()
    comptime for i in range(n):
        comptime F = types[i]
        var dst_p = view.col_ptr[DType.uint8](i).unsafe_offset(row * size_of[F]())
        copy_leaf[size_of[F]()](dst_p, Pointer(to=reflect[T].field_ref[i](local_val)).unsafe_bitcast[UInt8]())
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
            var s_arr = arch_p[].slab_ptrs()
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
            var s_arr = arch_p[].slab_ptrs()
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
