"""Origin-tracked planar SoA, AoS/cold blob, tile, and row views for Mojo 1.3.0.

All public return types carry tracked `ImmOrigin` or `MutOrigin` bounds tied to
the borrowed `World` (zero `MutUntrackedOrigin` anywhere in this module).
"""

from std.sys import size_of
from math.vec import TILE_WIDTH
from ecs.access import AccessMarker
from ecs.handle import Entity, is_sparse_type
from ecs.planar_meta import MAX_PLANAR_SOA_LEAVES, PlanarSchema, is_cold_type
from ecs.planar_views import _add_tiles_4x, _copy_tiles_4x, slab_fma_col_4x, slab_scale_col_4x
from ecs.slab import COLD_UNWRITTEN, align_up_64, slab_col_entity_ids, slab_mark_cold_row_epoch
from ecs.slab_ops import slab_slot_mark_row
from ecs.world_core import EcsWorld
from ecs.world_storage import ecs_get_sparse_component
from ecs.views_schema import (
    _leaf_index_of, _check_field_dtype, _leaf_addr, _planar_leaf_addrs, _all_f32_leaves, _marker_index_read,
    _marker_index_mut, _marker_index_opt, _marker_index_changed, _query_has_mut, _query_writes_cold,
    _query_has_changed, _gather_planar, _scatter_planar, _tile_in_column, _leaf_holds,
)
from ecs.views_planar import ReadPlanar, MutPlanar


# =========================================================================
# Query Slab, Tile, and Row Views (3 Zero-Unsafe Consumption Tiers)
# =========================================================================
struct ReadSlab[origin: ImmOrigin, *Ts: AccessMarker](Copyable, Movable, Sized):
    """Immutable per-slab view yielded by read-only `Query` sweeps."""

    var _slab_addr: UInt64
    var _slot_bases: Array[UInt64, len(Self.Ts)]
    var _count: UInt32
    var _cap: UInt32

    @always_inline
    def __init__(out self, slab_addr: UInt64, var slot_bases: Array[UInt64, len(Self.Ts)], count: UInt32, cap: UInt32):
        self._slab_addr = slab_addr; self._slot_bases = slot_bases^
        self._count = count; self._cap = cap

    @always_inline
    def __len__(self) -> Int:
        return Int(self._count)

    @always_inline
    def full_tiles(self) -> Int:
        return Int(self._count) >> 3

    @always_inline
    def tile_count(self) -> Int:
        return (Int(self._count) + TILE_WIDTH - 1) >> 3

    @always_inline
    def entities(self) -> ImmSpan[Entity, Self.origin]:
        var ep = Pointer[Entity, Self.origin](unsafe_from_address=Int(slab_col_entity_ids(self._slab_addr)))
        return ImmSpan[Entity, Self.origin](unsafe_ptr=ep, length=Int(self._count))

    @always_inline
    def planar[T: AnyType](self) -> ReadPlanar[T, Self.origin]:
        comptime m_idx = _marker_index_read[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared as Read[T] or Mut[T] in Query"
        return ReadPlanar[T, Self.origin](_planar_leaf_addrs[T](self._slot_bases[m_idx], Int(self._cap)), self._count, self._cap)

    @always_inline
    def col[T: AnyType, name: StringLiteral, dt: DType = DType.float32](self) -> Span[Scalar[dt], Self.origin]:
        comptime m = _marker_index_read[T, *Self.Ts]()
        comptime assert m >= 0, "Component T not declared as Read[T] or Mut[T] in Query"
        _check_field_dtype[T, name, dt]()
        var p = Pointer[Scalar[dt], Self.origin](unsafe_from_address=Int(_leaf_addr[T, _leaf_index_of[T, name]()](self._slot_bases[m], Int(self._cap))))
        return Span[Scalar[dt], Self.origin](unsafe_ptr=p, length=Int(self._count))

    @always_inline
    def opt_planar[T: AnyType](self) -> Optional[ReadPlanar[T, Self.origin]]:
        comptime m_idx = _marker_index_opt[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        var base = self._slot_bases[m_idx]
        if base == 0:
            return None
        return ReadPlanar[T, Self.origin](_planar_leaf_addrs[T](base, Int(self._cap)), self._count, self._cap)

    @always_inline
    def blob[T: AnyType](self) -> ImmSpan[T, Self.origin]:
        comptime m_idx = _marker_index_read[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        var base = self._slot_bases[m_idx]
        if base <= COLD_UNWRITTEN:
            return ImmSpan[T, Self.origin](unsafe_ptr=Pointer[T, Self.origin](unsafe_from_address=64), length=0)
        return ImmSpan[T, Self.origin](unsafe_ptr=Pointer[T, Self.origin](unsafe_from_address=Int(base)), length=Int(self._count))


struct MutSlab[origin: MutOrigin, *Ts: AccessMarker](Copyable, Movable, Sized):
    """Mutable per-slab view yielded by `Query` sweeps (auto-marks `Mut[T]` epochs)."""

    var _slab_addr: UInt64
    var _slot_bases: Array[UInt64, len(Self.Ts)]
    var _count: UInt32
    var _cap: UInt32

    @always_inline
    def __init__(out self, slab_addr: UInt64, var slot_bases: Array[UInt64, len(Self.Ts)], count: UInt32, cap: UInt32):
        self._slab_addr = slab_addr; self._slot_bases = slot_bases^
        self._count = count; self._cap = cap

    @always_inline
    def __len__(self) -> Int:
        return Int(self._count)

    @always_inline
    def full_tiles(self) -> Int:
        return Int(self._count) >> 3

    @always_inline
    def tile_count(self) -> Int:
        return (Int(self._count) + TILE_WIDTH - 1) >> 3

    @always_inline
    def entities(self) -> ImmSpan[Entity, origin_of(Self.origin)]:
        var ep = Pointer[Entity, origin_of(Self.origin)](unsafe_from_address=Int(slab_col_entity_ids(self._slab_addr)))
        return ImmSpan[Entity, origin_of(Self.origin)](unsafe_ptr=ep, length=Int(self._count))

    @always_inline
    def planar[T: AnyType](self) -> ReadPlanar[T, origin_of(Self.origin)]:
        comptime m_idx = _marker_index_read[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared as Read[T] or Mut[T] in Query"
        return ReadPlanar[T, origin_of(Self.origin)](_planar_leaf_addrs[T](self._slot_bases[m_idx], Int(self._cap)), self._count, self._cap)

    @always_inline
    def mut_planar[T: AnyType](self) -> MutPlanar[T, Self.origin]:
        comptime m_idx = _marker_index_mut[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared as Mut[T] in Query"
        return MutPlanar[T, Self.origin](_planar_leaf_addrs[T](self._slot_bases[m_idx], Int(self._cap)), self._count, self._cap)

    @always_inline
    def col[T: AnyType, name: StringLiteral, dt: DType = DType.float32](self) -> ImmSpan[Scalar[dt], origin_of(Self.origin)]:
        comptime m = _marker_index_read[T, *Self.Ts]()
        comptime assert m >= 0, "Component T not declared as Read[T] or Mut[T] in Query"
        _check_field_dtype[T, name, dt]()
        var p = Pointer[Scalar[dt], origin_of(Self.origin)](unsafe_from_address=Int(_leaf_addr[T, _leaf_index_of[T, name]()](self._slot_bases[m], Int(self._cap))))
        return ImmSpan[Scalar[dt], origin_of(Self.origin)](unsafe_ptr=p, length=Int(self._count))

    @always_inline
    def mut_col[T: AnyType, name: StringLiteral, dt: DType = DType.float32](self) -> Span[Scalar[dt], Self.origin]:
        comptime m = _marker_index_mut[T, *Self.Ts]()
        comptime assert m >= 0, "Component T not declared as Mut[T] in Query"
        _check_field_dtype[T, name, dt]()
        var p = Pointer[Scalar[dt], Self.origin](unsafe_from_address=Int(_leaf_addr[T, _leaf_index_of[T, name]()](self._slot_bases[m], Int(self._cap))))
        return Span[Scalar[dt], Self.origin](unsafe_ptr=p, length=Int(self._count))

    @always_inline
    def opt_planar[T: AnyType](self) -> Optional[ReadPlanar[T, origin_of(Self.origin)]]:
        comptime m_idx = _marker_index_opt[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        var base = self._slot_bases[m_idx]
        if base == 0:
            return None
        return ReadPlanar[T, origin_of(Self.origin)](_planar_leaf_addrs[T](base, Int(self._cap)), self._count, self._cap)

    @always_inline
    def blob[T: AnyType](self) -> ImmSpan[T, origin_of(Self.origin)]:
        comptime m_idx = _marker_index_read[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        var base = self._slot_bases[m_idx]
        if base <= COLD_UNWRITTEN:
            return ImmSpan[T, origin_of(Self.origin)](unsafe_ptr=Pointer[T, origin_of(Self.origin)](unsafe_from_address=64), length=0)
        return ImmSpan[T, origin_of(Self.origin)](unsafe_ptr=Pointer[T, origin_of(Self.origin)](unsafe_from_address=Int(base)), length=Int(self._count))

    @always_inline
    def mut_blob[T: AnyType](self) -> Span[T, Self.origin]:
        comptime m_idx = _marker_index_mut[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared as Mut[T] in Query"
        var base = self._slot_bases[m_idx]
        if base <= COLD_UNWRITTEN:
            return Span[T, Self.origin](unsafe_ptr=Pointer[T, Self.origin](unsafe_from_address=64), length=0)
        return Span[T, Self.origin](unsafe_ptr=Pointer[T, Self.origin](unsafe_from_address=Int(base)), length=Int(self._count))

    @always_inline
    def fma_all[DstT: AnyType, SrcT: AnyType](self, scale: Float32):
        """Disjoint-verified 4x-unrolled AVX2 FMA (`DstT += SrcT * scale`) across all Float32 leaves."""
        comptime dm = _marker_index_mut[DstT, *Self.Ts](); comptime sm = _marker_index_read[SrcT, *Self.Ts]()
        comptime assert dm >= 0 and sm >= 0 and dm != sm, "fma_all requires distinct Mut[DstT] and Read[SrcT]"
        comptime n_leaves = min(PlanarSchema[DstT].LEAF_COUNT, MAX_PLANAR_SOA_LEAVES)
        comptime assert n_leaves == min(PlanarSchema[SrcT].LEAF_COUNT, MAX_PLANAR_SOA_LEAVES), "fma_all leaf mismatch"
        comptime assert _all_f32_leaves[DstT]() and _all_f32_leaves[SrcT](), "fma_all requires Float32 planar structs"
        var n_tiles = self.tile_count()
        if n_tiles <= 0:
            return
        var d0 = self._slot_bases[dm]; var s0 = self._slot_bases[sm]; var st = align_up_64(Int(self._cap) * 4)
        if n_tiles * 32 == st and n_leaves > 1:
            slab_fma_col_4x(d0, s0, n_tiles * n_leaves, scale); return
        comptime for k in range(n_leaves):
            slab_fma_col_4x(d0 + UInt64(k * st), s0 + UInt64(k * st), n_tiles, scale)

    @always_inline
    def fma_field[DstT: AnyType, d_name: StringLiteral, SrcT: AnyType, s_name: StringLiteral](self, scale: Float32):
        comptime dm = _marker_index_mut[DstT, *Self.Ts](); comptime sm = _marker_index_read[SrcT, *Self.Ts]()
        comptime assert dm >= 0 and sm >= 0 and dm != sm, "fma_field requires distinct Mut[DstT] and Read[SrcT]"
        _check_field_dtype[DstT, d_name, DType.float32](); _check_field_dtype[SrcT, s_name, DType.float32]()
        var n_tiles = self.tile_count()
        if n_tiles > 0:
            var cap = Int(self._cap)
            slab_fma_col_4x(_leaf_addr[DstT, _leaf_index_of[DstT, d_name]()](self._slot_bases[dm], cap), _leaf_addr[SrcT, _leaf_index_of[SrcT, s_name]()](self._slot_bases[sm], cap), n_tiles, scale)

    @always_inline
    def scale_field[DstT: AnyType, d_name: StringLiteral](self, scale: Float32):
        comptime dm = _marker_index_mut[DstT, *Self.Ts]()
        comptime assert dm >= 0, "Component DstT not declared as Mut[DstT] in Query"
        _check_field_dtype[DstT, d_name, DType.float32]()
        var n_tiles = self.tile_count()
        if n_tiles > 0:
            slab_scale_col_4x(_leaf_addr[DstT, _leaf_index_of[DstT, d_name]()](self._slot_bases[dm], Int(self._cap)), n_tiles, scale)

    @always_inline
    def add_field[DstT: AnyType, d_name: StringLiteral, SrcT: AnyType, s_name: StringLiteral](self):
        comptime dm = _marker_index_mut[DstT, *Self.Ts](); comptime sm = _marker_index_read[SrcT, *Self.Ts]()
        comptime assert dm >= 0 and sm >= 0 and dm != sm, "add_field requires distinct Mut[DstT] and Read[SrcT]"
        _check_field_dtype[DstT, d_name, DType.float32](); _check_field_dtype[SrcT, s_name, DType.float32]()
        var n_tiles = self.tile_count()
        if n_tiles > 0:
            var cap = Int(self._cap)
            _add_tiles_4x(Pointer[Float32, MutAnyOrigin](unsafe_from_address=Int(_leaf_addr[DstT, _leaf_index_of[DstT, d_name]()](self._slot_bases[dm], cap))), Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(_leaf_addr[SrcT, _leaf_index_of[SrcT, s_name]()](self._slot_bases[sm], cap))), n_tiles)

    @always_inline
    def copy_field[DstT: AnyType, d_name: StringLiteral, SrcT: AnyType, s_name: StringLiteral](self):
        comptime dm = _marker_index_mut[DstT, *Self.Ts](); comptime sm = _marker_index_read[SrcT, *Self.Ts]()
        comptime assert dm >= 0 and sm >= 0 and dm != sm, "copy_field requires distinct Mut[DstT] and Read[SrcT]"
        _check_field_dtype[DstT, d_name, DType.float32](); _check_field_dtype[SrcT, s_name, DType.float32]()
        var n_tiles = self.tile_count()
        if n_tiles > 0:
            var cap = Int(self._cap)
            _copy_tiles_4x(Pointer[Float32, MutAnyOrigin](unsafe_from_address=Int(_leaf_addr[DstT, _leaf_index_of[DstT, d_name]()](self._slot_bases[dm], cap))), Pointer[Float32, ImmAnyOrigin](unsafe_from_address=Int(_leaf_addr[SrcT, _leaf_index_of[SrcT, s_name]()](self._slot_bases[sm], cap))), n_tiles)


struct ReadTile[origin: ImmOrigin, *Ts: AccessMarker](Copyable, Movable):
    """W=8 SIMD tile view yielded by immutable `Query.read_tiles`."""

    var slab: ReadSlab[Self.origin, *Self.Ts]
    var index: Int
    var lanes: Int

    @always_inline
    def __init__(out self, slab: ReadSlab[Self.origin, *Self.Ts], index: Int, lanes: Int):
        self.slab = slab.copy(); self.index = index; self.lanes = lanes

    @always_inline
    def load[T: AnyType, name: StringLiteral, dt: DType = DType.float32](self) -> SIMD[dt, TILE_WIDTH]:
        comptime m = _marker_index_read[T, *Self.Ts]()
        comptime assert m >= 0, "Component T not declared as Read[T] or Mut[T] in Query"
        _check_field_dtype[T, name, dt]()
        return Pointer[Scalar[dt], Self.origin](unsafe_from_address=Int(_leaf_addr[T, _leaf_index_of[T, name]()](self.slab._slot_bases[m], Int(self.slab._cap)))).unsafe_load[width=TILE_WIDTH](self.index * TILE_WIDTH)

    @always_inline
    def entities(self) -> ImmSpan[Entity, Self.origin]:
        var all_e = self.slab.entities()
        return ImmSpan[Entity, Self.origin](unsafe_ptr=all_e.unsafe_ptr().unsafe_offset(self.index * TILE_WIDTH), length=self.lanes)


struct MutTile[origin: MutOrigin, *Ts: AccessMarker](Copyable, Movable):
    """W=8 SIMD tile view yielded by `Query.tiles` / `Query.each_tiles`."""

    var slab: MutSlab[Self.origin, *Self.Ts]
    var index: Int
    var lanes: Int

    @always_inline
    def __init__(out self, slab: MutSlab[Self.origin, *Self.Ts], index: Int, lanes: Int):
        self.slab = slab.copy(); self.index = index; self.lanes = lanes

    @always_inline
    def load[T: AnyType, name: StringLiteral, dt: DType = DType.float32](self) -> SIMD[dt, TILE_WIDTH]:
        comptime m = _marker_index_read[T, *Self.Ts]()
        comptime assert m >= 0, "Component T not declared as Read[T] or Mut[T] in Query"
        _check_field_dtype[T, name, dt]()
        return Pointer[Scalar[dt], origin_of(Self.origin)](unsafe_from_address=Int(_leaf_addr[T, _leaf_index_of[T, name]()](self.slab._slot_bases[m], Int(self.slab._cap)))).unsafe_load[width=TILE_WIDTH](self.index * TILE_WIDTH)

    @always_inline
    def store[T: AnyType, name: StringLiteral, dt: DType = DType.float32](self, val: SIMD[dt, TILE_WIDTH]):
        comptime m = _marker_index_mut[T, *Self.Ts]()
        comptime assert m >= 0, "Component T not declared as Mut[T] in Query"
        _check_field_dtype[T, name, dt]()
        Pointer[Scalar[dt], Self.origin](unsafe_from_address=Int(_leaf_addr[T, _leaf_index_of[T, name]()](self.slab._slot_bases[m], Int(self.slab._cap)))).unsafe_store(self.index * TILE_WIDTH, val)

    @always_inline
    def entities(self) -> ImmSpan[Entity, origin_of(Self.origin)]:
        var all_e = self.slab.entities()
        return ImmSpan[Entity, origin_of(Self.origin)](unsafe_ptr=all_e.unsafe_ptr().unsafe_offset(self.index * TILE_WIDTH), length=self.lanes)


@always_inline
def _row_read[T: Copyable & Deinitable](
    base: UInt64, cap: Int, row: Int, world_addr: UInt64, entity: Entity, cid: Int
) -> T:
    comptime if is_sparse_type[T]():
        var wp = Pointer[EcsWorld, ImmAnyOrigin](unsafe_from_address=Int(world_addr))
        var ptr = ecs_get_sparse_component(wp[], entity.raw(), cid)
        return Pointer[T, ImmAnyOrigin](unsafe_from_address=Int(ptr))[].copy()
    elif PlanarSchema[T].IS_PLANAR_ELIGIBLE:
        return _gather_planar[T](_planar_leaf_addrs[T](base, cap), row)
    else:
        comptime if is_cold_type[T]():
            if base == COLD_UNWRITTEN:
                var zero = Array[UInt64, (size_of[T]() + 7) // 8](fill=0)
                return Pointer(to=zero).unsafe_bitcast[T]()[].copy()
        return Pointer[T, ImmAnyOrigin](unsafe_from_address=Int(base) + row * size_of[T]())[].copy()


@always_inline
def _row_read_opt[T: Copyable & Deinitable](
    base: UInt64, cap: Int, row: Int, world_addr: UInt64, entity: Entity, cid: Int
) -> Optional[T]:
    comptime if is_sparse_type[T]():
        var wp = Pointer[EcsWorld, ImmAnyOrigin](unsafe_from_address=Int(world_addr))
        if ecs_get_sparse_component(wp[], entity.raw(), cid) == 0:
            return None
    else:
        if base == 0:
            return None
    return _row_read[T](base, cap, row, world_addr, entity, cid)


struct ReadRow[origin: ImmOrigin, *Ts: AccessMarker](Copyable, Movable):
    """Row-level read view yielded by Tier 1 `Query.read_iter`."""

    var _slab: ReadSlab[Self.origin, *Self.Ts]
    var _row: Int
    var _world_addr: UInt64
    var _comp_ids: Array[Int16, len(Self.Ts)]

    @always_inline
    def __init__(out self, slab: ReadSlab[Self.origin, *Self.Ts], row: Int, world_addr: UInt64, comp_ids: Array[Int16, len(Self.Ts)]):
        self._slab = slab.copy(); self._row = row
        self._world_addr = world_addr; self._comp_ids = comp_ids.copy()

    @always_inline
    def entity(self) -> Entity:
        return self._slab.entities()[self._row]

    @always_inline
    def get[T: Copyable & Deinitable](self) -> T:
        comptime m_idx = _marker_index_read[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        return _row_read[T](self._slab._slot_bases[m_idx], Int(self._slab._cap), self._row, self._world_addr, self.entity(), Int(self._comp_ids[m_idx]))

    @always_inline
    def opt[T: Copyable & Deinitable](self) -> Optional[T]:
        comptime m_idx = _marker_index_opt[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        return _row_read_opt[T](self._slab._slot_bases[m_idx], Int(self._slab._cap), self._row, self._world_addr, self.entity(), Int(self._comp_ids[m_idx]))


struct MutRow[origin: MutOrigin, *Ts: AccessMarker](Copyable, Movable):
    """Row-level read/write view yielded by Tier 1 `Query.iter` (auto-marks row epoch on `set`)."""

    var _slab: MutSlab[Self.origin, *Self.Ts]
    var _row: Int
    var _world_addr: UInt64
    var _comp_ids: Array[Int16, len(Self.Ts)]
    var _blob_slots: Array[Int8, len(Self.Ts)]
    var _epoch: UInt32

    @always_inline
    def __init__(
        out self, slab: MutSlab[Self.origin, *Self.Ts], row: Int, world_addr: UInt64,
        comp_ids: Array[Int16, len(Self.Ts)], blob_slots: Array[Int8, len(Self.Ts)], epoch: UInt32,
    ):
        self._slab = slab.copy(); self._row = row; self._world_addr = world_addr
        self._comp_ids = comp_ids.copy(); self._blob_slots = blob_slots.copy(); self._epoch = epoch

    @always_inline
    def entity(self) -> Entity:
        return self._slab.entities()[self._row]

    @always_inline
    def get[T: Copyable & Deinitable](self) -> T:
        comptime m_idx = _marker_index_read[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        return _row_read[T](self._slab._slot_bases[m_idx], Int(self._slab._cap), self._row, self._world_addr, self.entity(), Int(self._comp_ids[m_idx]))

    @always_inline
    def opt[T: Copyable & Deinitable](self) -> Optional[T]:
        comptime m_idx = _marker_index_opt[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared in Query"
        return _row_read_opt[T](self._slab._slot_bases[m_idx], Int(self._slab._cap), self._row, self._world_addr, self.entity(), Int(self._comp_ids[m_idx]))

    @always_inline
    def set[T: Copyable & Deinitable](self, val: T):
        comptime m_idx = _marker_index_mut[T, *Self.Ts]()
        comptime assert m_idx >= 0, "Component T not declared as Mut[T] in Query"
        var base = self._slab._slot_bases[m_idx]
        comptime if PlanarSchema[T].IS_PLANAR_ELIGIBLE and not is_sparse_type[T]():
            _scatter_planar[T](_planar_leaf_addrs[T](base, Int(self._slab._cap)), self._row, val)
            var slot = Int(self._blob_slots[m_idx])
            if slot >= 0:
                slab_slot_mark_row(self._slab._slab_addr, slot, self._row, self._epoch)
        elif is_sparse_type[T]():
            var wp = Pointer[EcsWorld, ImmAnyOrigin](unsafe_from_address=Int(self._world_addr))
            var ptr = ecs_get_sparse_component(wp[], self.entity().raw(), Int(self._comp_ids[m_idx]))
            if ptr != 0:
                Pointer[T, MutAnyOrigin](unsafe_from_address=Int(ptr))[] = val.copy()
        else:
            if base <= COLD_UNWRITTEN:
                return
            Pointer[T, MutAnyOrigin](unsafe_from_address=Int(base) + self._row * size_of[T]())[] = val.copy()
            comptime if is_cold_type[T]():
                slab_mark_cold_row_epoch(self._slab._slab_addr, self._row, self._epoch)
            else:
                slab_slot_mark_row(self._slab._slab_addr, max(Int(self._blob_slots[m_idx]), 0), self._row, self._epoch)
