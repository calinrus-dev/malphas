"""Strongly-typed ECS handles, markers, commands, resources, and event primitives for Mojo 1.3.0.

Zero raw `UInt64` entity IDs, zero manual component/relation integer IDs, and
zero `MutUntrackedOrigin` pointers in public signatures.
"""

from std.benchmark import keep
from std.reflection import reflect
from std.sys import size_of
from math.vec import TILE_WIDTH
from ecs.access import ACCESS_CHANGED, ACCESS_MUT, ACCESS_OPT_READ, ACCESS_READ, AccessMarker
from ecs.archetype import (
    Archetype, CMD_ADD_COMP, CMD_DESPAWN, CMD_DESPAWN_RECURSIVE, CMD_REMOVE_COMP,
    CMD_REPARENT, INVALID_ENTITY, QueryCache, entity_generation, entity_index, make_entity_id,
)
from ecs.planar_meta import PlanarSchema, has_struct_annotation, is_cold_type, schema_hash_of
from ecs.planar_typed import (
    _attach_schema_fields, _populate_planar_layout, _short_comp_name_entry,
    ecs_get_planar_fast, ecs_get_sparse_fast, ecs_get_typed, ecs_set_typed,
)
from ecs.planar_views import slab_prefetch_planar_rw
from ecs.registry import (
    EVENT_CHANNEL_CAP, EventRecord, STORAGE_SPARSE_SET, STORAGE_TABLE_BLOB,
    STORAGE_TABLE_COLD, STORAGE_TABLE_PLANAR_SOA, STORAGE_TAG_ZERO,
)
from ecs.slab import (
    blob_slot_span_bytes, cold_slab_col_addr, pop_next_dirty_tile, slab_blob_section_base,
    slab_header, slab_mark_cold_all_epochs, slab_mark_cold_row_epoch,
)
from ecs.slab_ops import (
    slab_slot_all_changed, slab_slot_any_changed, slab_slot_changed_mask, slab_slot_mark_all,
    slab_slot_mark_row,
)
from ecs.sparse_rel import REL_FLAG_EXCLUSIVE, REL_FLAG_ON_DELETE_CASCADE, REL_FLAG_ON_DELETE_REMOVE
from ecs.typed_views import StorageClass
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world_chunk import _ensure_cold_slab
from ecs.world_core import EcsWorld, ecs_is_alive
from ecs.world_mutate import ecs_insert_planar_fast
from ecs.world_runtime import (
    ecs_cmd_push_blob_worker, ecs_cmd_push_event_worker, ecs_cmd_push_relation_worker,
    ecs_cmd_push_sparse_worker, ecs_cmd_push_worker,
)
from ecs.world_storage import (
    ecs_find_component_by_hash, ecs_find_event_channel_by_hash, ecs_find_relation_by_hash,
    ecs_register_component, ecs_send_event,
)


# =========================================================================
# Typed Handles, Storage Markers & Status Enums
# =========================================================================
@fieldwise_init
struct Entity(TrivialRegisterPassable, Equatable):
    """Generational 64-bit entity handle (32-bit index + 31-bit generation)."""

    var _raw: UInt64

    comptime INVALID: Self = Self(INVALID_ENTITY)

    @always_inline
    def is_valid(self) -> Bool:
        return self._raw != INVALID_ENTITY

    @always_inline
    def index(self) -> UInt32:
        return entity_index(self._raw)

    @always_inline
    def generation(self) -> UInt32:
        return entity_generation(self._raw)

    @always_inline
    def raw(self) -> UInt64:
        return self._raw

    @staticmethod
    @always_inline
    def from_raw(raw: UInt64) -> Self:
        return Self(raw)

    @staticmethod
    @always_inline
    def from_parts(index: UInt32, generation: UInt32) -> Self:
        return Self(make_entity_id(index, generation))

    @always_inline
    def __eq__(self, other: Self) -> Bool:
        return self._raw == other._raw

    @always_inline
    def __ne__(self, other: Self) -> Bool:
        return self._raw != other._raw


@fieldwise_init
struct ComponentId[T: AnyType](TrivialRegisterPassable, Equatable):
    """Typed registration token for component `T`."""

    var _id: Int32

    comptime INVALID: Self = Self(-1)

    @always_inline
    def is_valid(self) -> Bool:
        return self._id >= 0

    @always_inline
    def raw(self) -> Int:
        return Int(self._id)

    @always_inline
    def __eq__(self, other: Self) -> Bool:
        return self._id == other._id

    @always_inline
    def __ne__(self, other: Self) -> Bool:
        return self._id != other._id


@fieldwise_init
struct RelationId[R: AnyType](TrivialRegisterPassable, Equatable):
    """Typed registration token for M:N relationship tag `R`."""

    var _id: UInt32

    comptime INVALID: Self = Self(0)

    @always_inline
    def is_valid(self) -> Bool:
        return self._id != 0

    @always_inline
    def raw(self) -> UInt32:
        return self._id

    @always_inline
    def __eq__(self, other: Self) -> Bool:
        return self._id == other._id

    @always_inline
    def __ne__(self, other: Self) -> Bool:
        return self._id != other._id


@fieldwise_init
struct Sparse[T: Copyable & Deinitable](Copyable):
    """Zero-cost wrapper routing component `T` to non-fragmenting `STORAGE_SPARSE_SET`."""

    var value: Self.T


@fieldwise_init
struct EcsSparseTag(TrivialRegisterPassable):
    """Declarative `@__annotation(EcsSparseTag(1))` marker routing a component to sparse storage."""

    var flag: UInt8


def _name_contains_sparse(s: StringSpan) -> Bool:
    var b = s.as_bytes()
    var n = len(b)
    if n < 8:
        return False
    for i in range(n - 6):
        if (
            (i == 0 or b[i - 1] == UInt8(46))
            and b[i] == UInt8(83) and b[i + 1] == UInt8(112) and b[i + 2] == UInt8(97)
            and b[i + 3] == UInt8(114) and b[i + 4] == UInt8(115) and b[i + 5] == UInt8(101)
            and b[i + 6] == UInt8(91)
        ):
            return True
    return False


@always_inline
def is_sparse_type[T: AnyType]() -> Bool:
    return has_struct_annotation[T, EcsSparseTag]() or _name_contains_sparse(reflect[T].name())


@fieldwise_init
struct ChildOf(TrivialRegisterPassable, Equatable):
    """Typed hierarchy parent marker linking a child entity to its parent."""

    var parent: Entity

    @always_inline
    def __eq__(self, other: Self) -> Bool:
        return self.parent == other.parent

    @always_inline
    def __ne__(self, other: Self) -> Bool:
        return self.parent != other.parent


enum EcsError(Copyable, Movable, Equatable):
    """Typed Mojo 1.3 error enum for fallible ECS operations."""

    case out_of_memory
    case invalid_entity
    case capacity_exceeded
    case not_registered
    case corrupt_snapshot


enum TriggerKind(TrivialRegisterPassable, Equatable):
    """Reactive observer lifecycle trigger kind."""

    case on_add
    case on_remove
    case on_set

    @always_inline
    def to_u32(self) -> UInt32:
        match self:
            case TriggerKind.on_add:
                return 0
            case TriggerKind.on_remove:
                return 1
            case TriggerKind.on_set:
                return 2


enum OnDeletePolicy(TrivialRegisterPassable, Equatable):
    """Deletion and cardinality policy for typed M:N entity relationships."""

    case remove
    case cascade
    case exclusive_remove
    case exclusive_cascade

    @always_inline
    def to_flags(self) -> UInt32:
        match self:
            case OnDeletePolicy.remove:
                return REL_FLAG_ON_DELETE_REMOVE
            case OnDeletePolicy.cascade:
                return REL_FLAG_ON_DELETE_CASCADE
            case OnDeletePolicy.exclusive_remove:
                return REL_FLAG_EXCLUSIVE | REL_FLAG_ON_DELETE_REMOVE
            case OnDeletePolicy.exclusive_cascade:
                return REL_FLAG_EXCLUSIVE | REL_FLAG_ON_DELETE_CASCADE


# =========================================================================
# Tracked Resource Borrows (`Res` / `ResMut`) & Typed Events
# =========================================================================
struct Res[T: AnyType, origin: ImmOrigin](TrivialRegisterPassable):
    """Origin-tracked immutable borrow of a world singleton resource `T`."""

    var _ptr: Pointer[Self.T, Self.origin]
    var _changed_epoch: UInt32

    @always_inline
    def __init__(out self, ptr: Pointer[Self.T, Self.origin], changed_epoch: UInt32):
        self._ptr = ptr; self._changed_epoch = changed_epoch

    @always_inline
    def get(self) -> ref [Self.origin] Self.T:
        return self._ptr[]

    @always_inline
    def is_changed(self, since_epoch: UInt32) -> Bool:
        return self._changed_epoch > since_epoch


struct ResMut[T: AnyType, origin: MutOrigin](TrivialRegisterPassable):
    """Origin-tracked exclusive mutable borrow of a world singleton resource `T`."""

    var _ptr: Pointer[Self.T, Self.origin]
    var _changed_epoch: UInt32

    @always_inline
    def __init__(out self, ptr: Pointer[Self.T, Self.origin], changed_epoch: UInt32):
        self._ptr = ptr; self._changed_epoch = changed_epoch

    @always_inline
    def get(self) -> ref [Self.origin] Self.T:
        return self._ptr[]

    @always_inline
    def is_changed(self, since_epoch: UInt32) -> Bool:
        return self._changed_epoch > since_epoch


@always_inline
def _pack_event[E: TrivialRegisterPassable](ev: E) -> EventRecord:
    comptime assert size_of[E]() <= size_of[EventRecord](), "Event type must fit in 32-byte EventRecord"
    var rec = EventRecord.empty(); var local_ev = ev
    var dst = Pointer(to=rec).unsafe_bitcast[UInt8]()
    var src = Pointer(to=local_ev).unsafe_bitcast[UInt8]()
    comptime for b in range(size_of[E]()):
        dst[unsafe_offset=b] = src[unsafe_offset=b]
    keep(local_ev)
    return rec


@always_inline
def _unpack_event[E: TrivialRegisterPassable](rec: EventRecord) -> E:
    comptime assert size_of[E]() <= size_of[EventRecord](), "Event type must fit in 32-byte EventRecord"
    var buf = Array[UInt64, 4](fill=0); var local_rec = rec
    var dst = buf.unsafe_ptr().unsafe_bitcast[UInt8]()
    var src = Pointer(to=local_rec).unsafe_bitcast[UInt8]()
    comptime for b in range(size_of[E]()):
        dst[unsafe_offset=b] = src[unsafe_offset=b]
    var out = buf.unsafe_ptr().unsafe_bitcast[E]()[]
    keep(local_rec); keep(buf)
    return out


struct EventWriter[Ev: TrivialRegisterPassable, origin: MutOrigin](TrivialRegisterPassable):
    """Typed double-buffered event producer for payload `Ev` (<= 32 bytes)."""

    var _world_ptr: Pointer[EcsWorld, Self.origin]
    var _channel_id: Int32

    @always_inline
    def __init__(out self, world_ptr: Pointer[EcsWorld, Self.origin], channel_id: Int32):
        self._world_ptr = world_ptr; self._channel_id = channel_id

    @always_inline
    def send(self, ev: Self.Ev) -> Bool:
        return False if self._channel_id < 0 else ecs_send_event(self._world_ptr[], Int(self._channel_id), _pack_event[Self.Ev](ev))


struct EventIter[Ev: TrivialRegisterPassable, origin: ImmOrigin](Iterator, Movable):
    """Zero-copy double-buffered pull iterator yielding typed events `Ev`."""

    comptime Element = Self.Ev
    var _buf_ptr: Pointer[EventRecord, Self.origin]
    var _cid: Int; var _prev_bank: Int; var _cur_bank: Int
    var _base_seq: UInt64; var _prev_end: UInt64; var _seq: UInt64; var _end_seq: UInt64

    @always_inline
    def __init__(
        out self, buf_ptr: Pointer[EventRecord, Self.origin], cid: Int, prev_bank: Int,
        cur_bank: Int, base_seq: UInt64, prev_end: UInt64, seq: UInt64, end_seq: UInt64,
    ):
        self._buf_ptr = buf_ptr; self._cid = cid; self._prev_bank = prev_bank
        self._cur_bank = cur_bank; self._base_seq = base_seq; self._prev_end = prev_end
        self._seq = seq; self._end_seq = end_seq

    def __iter__(var self) -> Self:
        return self^

    @always_inline
    def __next__(mut self) raises StopIteration -> Self.Ev:
        if self._seq >= self._end_seq:
            raise StopIteration()
        var s = self._seq; self._seq += 1
        var off = (
            (self._cid * 2 + self._prev_bank) * EVENT_CHANNEL_CAP + Int(s - self._base_seq)
            if s < self._prev_end
            else (self._cid * 2 + self._cur_bank) * EVENT_CHANNEL_CAP + Int(s - self._prev_end)
        )
        return _unpack_event[Self.Ev](self._buf_ptr[unsafe_offset=off])


# =========================================================================
# Typed Lookup, Commands, Observer `WorldRef`, `SystemCtx` & Internal Bridges
# =========================================================================
@always_inline
def _default_storage_u8[T: AnyType](storage: StorageClass) -> UInt8:
    if storage != StorageClass.auto:
        return storage.to_u8()
    comptime if size_of[T]() == 0:
        return STORAGE_TAG_ZERO
    elif is_sparse_type[T]():
        return STORAGE_SPARSE_SET
    elif is_cold_type[T]():
        return STORAGE_TABLE_COLD
    elif PlanarSchema[T].IS_PLANAR_ELIGIBLE:
        return STORAGE_TABLE_PLANAR_SOA
    else:
        return STORAGE_TABLE_BLOB


def _ensure_comp_id[T: AnyType](
    mut raw: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, storage: StorageClass = StorageClass.auto
) -> Int:
    var existing = ecs_find_component_by_hash(raw, PlanarSchema[T].SCHEMA_HASH)
    if existing >= 0:
        return existing
    var kind = _default_storage_u8[T](storage)
    if kind == STORAGE_TABLE_PLANAR_SOA and not PlanarSchema[T].IS_PLANAR_ELIGIBLE:
        kind = STORAGE_TABLE_BLOB
    var sz = 0 if kind == STORAGE_TAG_ZERO else PlanarSchema[T].SIZE_BYTES
    var al = 1 if kind == STORAGE_TAG_ZERO else PlanarSchema[T].ALIGN_BYTES
    var cid = ecs_register_component(raw, alloc_fn, PlanarSchema[T].SCHEMA_HASH, sz, al, kind, 0, 0, 0, 0, 0, free_fn)
    if cid >= 0:
        if kind == STORAGE_TABLE_PLANAR_SOA:
            _populate_planar_layout[T](raw, cid)
        raw.comp_names()[unsafe_offset=cid] = _short_comp_name_entry(reflect[T].name())
        if kind != STORAGE_TAG_ZERO:
            _attach_schema_fields[T](raw, cid, kind == STORAGE_TABLE_COLD, kind == STORAGE_TABLE_PLANAR_SOA)
    return cid


@always_inline
def _world_get_by_cid[T: Copyable & Deinitable](raw: EcsWorld, e: Entity, cid: Int) -> Optional[T]:
    comptime if size_of[T]() == 0:
        if not ecs_is_alive(raw, e.raw()):
            return None
        var rec = raw.entities()[unsafe_offset=Int(e.index())]
        if raw.archetypes()[unsafe_offset=Int(rec.archetype_idx)].mask256().has(cid):
            var buf = Array[T, 1](uninitialized=True)
            return buf[0].copy()
        return None
    comptime if is_sparse_type[T]():
        return ecs_get_sparse_fast[T](raw, e.raw(), cid)
    comptime if PlanarSchema[T].IS_PLANAR_ELIGIBLE:
        return ecs_get_planar_fast[T](raw, e.raw(), cid)
    var buf = Array[T, 1](uninitialized=True)
    if ecs_get_typed[T](raw, e.raw(), cid, buf[0]):
        return buf[0].copy()
    return None


@always_inline
def _spawner_all_planar_or_zst[*Ts: Copyable & Deinitable]() -> Bool:
    comptime for i in range(len(Ts)):
        comptime if size_of[Ts[i]]() > 0:
            comptime if not (PlanarSchema[Ts[i]].IS_PLANAR_ELIGIBLE and not is_sparse_type[Ts[i]]()):
                return False
    return True


@always_inline
def _spawner_nonzero_count[*Ts: Copyable & Deinitable]() -> Int:
    var cnt = 0
    comptime for i in range(len(Ts)):
        comptime if size_of[Ts[i]]() > 0:
            cnt += 1
    return cnt


@always_inline
def _spawner_nth_nonzero[target: Int, *Ts: Copyable & Deinitable]() -> Int:
    var seen = 0
    comptime for i in range(len(Ts)):
        comptime if size_of[Ts[i]]() > 0:
            if seen == target:
                return i
            seen += 1
    return 0


struct Commands[origin: MutOrigin](TrivialRegisterPassable):
    """Lock-free typed deferred command buffer (flushed via `world.flush_commands`)."""

    var _world_ptr: Pointer[EcsWorld, Self.origin]
    var _worker_id: Int

    @always_inline
    def __init__(out self, world_ptr: Pointer[EcsWorld, Self.origin], worker_id: Int = 0):
        self._world_ptr = world_ptr; self._worker_id = worker_id

    @always_inline
    def despawn(self, e: Entity) -> Bool:
        return ecs_cmd_push_worker(self._world_ptr[], self._worker_id, CMD_DESPAWN, e.raw(), 0)

    @always_inline
    def despawn_recursive(self, e: Entity) -> Bool:
        return ecs_cmd_push_worker(self._world_ptr[], self._worker_id, CMD_DESPAWN_RECURSIVE, e.raw(), 0)

    @always_inline
    def insert[T: Copyable & Deinitable](self, e: Entity, cid: ComponentId[T], val: T) -> Bool:
        if not cid.is_valid():
            return False
        comptime if size_of[T]() == 0:
            return ecs_cmd_push_worker(self._world_ptr[], self._worker_id, CMD_ADD_COMP, e.raw(), UInt32(cid.raw()))
        var copy_v = val.copy()
        var addr = UInt64(Int(Pointer(to=copy_v)))
        var ok: Bool
        comptime if is_sparse_type[T]():
            ok = ecs_cmd_push_sparse_worker(self._world_ptr[], self._worker_id, e.raw(), cid.raw(), addr, size_of[T]())
        else:
            ok = ecs_cmd_push_blob_worker(self._world_ptr[], self._worker_id, e.raw(), cid.raw(), addr, size_of[T]())
        keep(copy_v)
        return ok

    @always_inline
    def insert[T: Copyable & Deinitable](self, e: Entity, val: T) -> Bool:
        var cid = ecs_find_component_by_hash(self._world_ptr[], PlanarSchema[T].SCHEMA_HASH)
        return False if cid < 0 else self.insert(e, ComponentId[T](Int32(cid)), val)

    @always_inline
    def add_tag[T: AnyType](self, e: Entity, cid: ComponentId[T]) -> Bool:
        return False if not cid.is_valid() else ecs_cmd_push_worker(self._world_ptr[], self._worker_id, CMD_ADD_COMP, e.raw(), UInt32(cid.raw()))

    @always_inline
    def add_tag[T: Copyable & Deinitable](self, e: Entity) -> Bool:
        var cid = ecs_find_component_by_hash(self._world_ptr[], PlanarSchema[T].SCHEMA_HASH)
        return False if cid < 0 else ecs_cmd_push_worker(self._world_ptr[], self._worker_id, CMD_ADD_COMP, e.raw(), UInt32(cid))

    @always_inline
    def remove[T: AnyType](self, e: Entity, cid: ComponentId[T]) -> Bool:
        return False if not cid.is_valid() else ecs_cmd_push_worker(self._world_ptr[], self._worker_id, CMD_REMOVE_COMP, e.raw(), UInt32(cid.raw()))

    @always_inline
    def remove[T: Copyable & Deinitable](self, e: Entity) -> Bool:
        var cid = ecs_find_component_by_hash(self._world_ptr[], PlanarSchema[T].SCHEMA_HASH)
        return False if cid < 0 else ecs_cmd_push_worker(self._world_ptr[], self._worker_id, CMD_REMOVE_COMP, e.raw(), UInt32(cid))

    @always_inline
    def reparent(self, child: Entity, parent: Entity) -> Bool:
        return ecs_cmd_push_worker(self._world_ptr[], self._worker_id, CMD_REPARENT, child.raw(), 0, parent.raw())

    @always_inline
    def relate[R: AnyType](self, src: Entity, dst: Entity, payload: UInt32 = 0) -> Bool:
        var rid = ecs_find_relation_by_hash(self._world_ptr[], schema_hash_of[R]())
        return False if rid == 0 else ecs_cmd_push_relation_worker(self._world_ptr[], self._worker_id, False, src.raw(), rid, dst.raw(), payload)

    @always_inline
    def unrelate[R: AnyType](self, src: Entity, dst: Entity) -> Bool:
        var rid = ecs_find_relation_by_hash(self._world_ptr[], schema_hash_of[R]())
        return False if rid == 0 else ecs_cmd_push_relation_worker(self._world_ptr[], self._worker_id, True, src.raw(), rid, dst.raw())

    @always_inline
    def emit[E: TrivialRegisterPassable](self, ev: E) -> Bool:
        var ch = ecs_find_event_channel_by_hash(self._world_ptr[], schema_hash_of[E]())
        return False if ch < 0 else ecs_cmd_push_event_worker(self._world_ptr[], self._worker_id, ch, _pack_event[E](ev))


@fieldwise_init
struct WorldRef(TrivialRegisterPassable):
    """Non-owning typed world handle passed to `Observer` and `Schedule` callbacks."""

    var _world_addr: UInt64

    @always_inline
    def is_alive(self, e: Entity) -> Bool:
        return ecs_is_alive(Pointer[EcsWorld, ImmAnyOrigin](unsafe_from_address=Int(self._world_addr))[], e.raw())

    @always_inline
    def epoch(self) -> UInt32:
        return Pointer[EcsWorld, ImmAnyOrigin](unsafe_from_address=Int(self._world_addr))[].change_epoch

    @always_inline
    def get[T: Copyable & Deinitable](self, e: Entity) -> Optional[T]:
        var wp = Pointer[EcsWorld, ImmAnyOrigin](unsafe_from_address=Int(self._world_addr))
        var cid = ecs_find_component_by_hash(wp[], PlanarSchema[T].SCHEMA_HASH)
        return None if cid < 0 else _world_get_by_cid[T](wp[], e, cid)

    @always_inline
    def set[T: Copyable & Deinitable](mut self, e: Entity, val: T) -> Bool:
        var wp = Pointer[EcsWorld, MutAnyOrigin](unsafe_from_address=Int(self._world_addr))
        var cid = ecs_find_component_by_hash(wp[], PlanarSchema[T].SCHEMA_HASH)
        if cid < 0 or wp[].alloc_fn_addr == 0 or wp[].free_fn_addr == 0:
            return False
        var af = Pointer(to=wp[].alloc_fn_addr).unsafe_bitcast[AllocPagesFn]()[]
        var ff = Pointer(to=wp[].free_fn_addr).unsafe_bitcast[FreePagesFn]()[]
        comptime if PlanarSchema[T].IS_PLANAR_ELIGIBLE and not is_sparse_type[T]():
            return ecs_insert_planar_fast[T](wp[], af, ff, e.raw(), cid, val)
        return ecs_set_typed[T](wp[], af, ff, e.raw(), cid, val)


@fieldwise_init
struct SystemCtx(TrivialRegisterPassable):
    """Execution context handed to typed DAG `Schedule` systems."""

    var world: WorldRef
    var worker_id: Int
    var last_epoch: UInt32

    @always_inline
    def commands(self) -> Commands[MutAnyOrigin]:
        return Commands[MutAnyOrigin](
            Pointer[EcsWorld, MutAnyOrigin](unsafe_from_address=Int(self.world._world_addr)),
            self.worker_id,
        )


def _observer_trampoline[cb: def(mut WorldRef, Entity) thin -> None](
    world_addr: UInt64, user_ctx: UInt64, entity_id: UInt64, cid_kind: UInt32
) abi("C"):
    _ = user_ctx; _ = cid_kind
    var wref = WorldRef(world_addr)
    cb(wref, Entity.from_raw(entity_id))


def _system_trampoline[cb: def(mut SystemCtx) thin -> None](
    world_addr: UInt64, ctx_addr: UInt64, worker_id: UInt32, last_epoch: UInt32
) abi("C"):
    _ = ctx_addr
    var ctx = SystemCtx(WorldRef(world_addr), Int(worker_id), last_epoch)
    cb(ctx)


@always_inline
def _arch_slab_at(arch: Archetype, slab_idx: Int) -> UInt64:
    if slab_idx == 0:
        return arch.head_slab_ptr
    if arch.slab_ptrs_ptr != 0:
        return Pointer[UInt64, ImmAnyOrigin](unsafe_from_address=Int(arch.slab_ptrs_ptr))[unsafe_offset=slab_idx]
    var cur = arch.head_slab_ptr
    for _ in range(slab_idx):
        if cur == 0:
            return 0
        cur = slab_header(cur)[].next_slab_ptr
    return cur


@always_inline
def _first_marker_kind[kind: UInt8, *Ts: AccessMarker]() -> Int:
    comptime for i in range(len(Ts)):
        comptime if Ts[i].ACCESS_KIND == kind:
            return i
    return -1


@always_inline
def _resolve_arch_slots[*Ts: AccessMarker](
    arch_p: Pointer[Archetype, ImmAnyOrigin], comp_ids: Array[Int16, len(Ts)]
) -> Array[Int8, len(Ts)]:
    """Encodes per-marker slots once per archetype: >=0 hot blob/planar, <=-2 cold -(c+2), -1 absent."""
    var slots = Array[Int8, len(Ts)](fill=-1)
    comptime for i in range(len(Ts)):
        comptime k = Ts[i].ACCESS_KIND
        comptime if k == ACCESS_READ or k == ACCESS_MUT or k == ACCESS_OPT_READ or k == ACCESS_CHANGED:
            var cid = Int(comp_ids[i])
            if cid >= 0:
                var bs = arch_p[].find_blob_slot(UInt8(cid))
                if bs >= 0:
                    slots[i] = Int8(bs)
                else:
                    var cs = arch_p[].find_cold_slot(UInt8(cid))
                    if cs >= 0:
                        slots[i] = Int8(-(cs + 2))
    return slots^


@always_inline
def _resolve_slab_from_slots[*Ts: AccessMarker](
    mut world: EcsWorld, alloc_fn: AllocPagesFn, arch_p: Pointer[Archetype, ImmAnyOrigin],
    s_addr: UInt64, slots: Array[Int8, len(Ts)], ensure_cold: Bool,
    mut out_bases: Array[UInt64, len(Ts)],
):
    var hdr_p = slab_header(s_addr); var cap = Int(hdr_p[].entity_capacity)
    var blob_base = slab_blob_section_base(s_addr, hdr_p[])
    comptime for i in range(len(Ts)):
        comptime k = Ts[i].ACCESS_KIND
        comptime if k == ACCESS_READ or k == ACCESS_MUT or k == ACCESS_OPT_READ:
            var sl = Int(slots[i])
            if sl == 0:
                out_bases[i] = UInt64(blob_base)
            elif sl > 0:
                var off = blob_base
                for b in range(sl):
                    off += blob_slot_span_bytes(cap, b, arch_p[].blob_elem_sizes, arch_p[].blob_planar_mask)
                out_bases[i] = UInt64(off)
            elif sl <= -2:
                var cslot = -(sl + 2)
                if hdr_p[].cold_slab_ptr == 0 and ensure_cold and k == ACCESS_MUT:
                    _ = _ensure_cold_slab(world, alloc_fn, s_addr, Pointer[Archetype, MutUntrackedOrigin](unsafe_from_address=Int(arch_p)))
                var cp = hdr_p[].cold_slab_ptr
                out_bases[i] = cold_slab_col_addr(cp, cap, cslot, arch_p[].cold_blob_elem_sizes) if cp != 0 else UInt64(0)
            else:
                out_bases[i] = 0


@always_inline
def _prefetch_next_slab[*Ts: AccessMarker](s_addr: UInt64, nxt_addr: UInt64, bases: Array[UInt64, len(Ts)]):
    if nxt_addr == 0:
        return
    comptime wi = _first_marker_kind[ACCESS_MUT, *Ts]()
    comptime ri = _first_marker_kind[ACCESS_READ, *Ts]()
    var w_off = -1; var r_off = -1
    comptime if wi >= 0:
        if bases[wi] > s_addr:
            w_off = Int(bases[wi] - s_addr)
    comptime if ri >= 0:
        if bases[ri] > s_addr:
            r_off = Int(bases[ri] - s_addr)
    slab_prefetch_planar_rw(nxt_addr, w_off, r_off)


@always_inline
def _mark_mut_from_slots[*Ts: AccessMarker](
    s_addr: UInt64, slots: Array[Int8, len(Ts)], n_ent: Int, epoch: UInt32
):
    var touched_cold = False
    comptime for i in range(len(Ts)):
        comptime if Ts[i].ACCESS_KIND == ACCESS_MUT:
            var sl = Int(slots[i])
            if sl >= 0:
                slab_slot_mark_all(s_addr, sl, n_ent, epoch)
            elif sl <= -2:
                touched_cold = True
    if touched_cold:
        slab_mark_cold_all_epochs(s_addr, n_ent, epoch)


@always_inline
def _mark_mut_tile_from_slots[*Ts: AccessMarker](
    s_addr: UInt64, slots: Array[Int8, len(Ts)], tile: Int, epoch: UInt32
):
    var row = tile * TILE_WIDTH
    comptime for i in range(len(Ts)):
        comptime if Ts[i].ACCESS_KIND == ACCESS_MUT:
            var sl = Int(slots[i])
            if sl >= 0:
                slab_slot_mark_row(s_addr, sl, row, epoch)
            elif sl <= -2:
                slab_mark_cold_row_epoch(s_addr, row, epoch)


comptime _Q_CACHE_ARCHS: Int = 64


struct _QueryCursor[*Ts: AccessMarker](Copyable, Movable):
    var world_addr: UInt64; var matches_ptr: UInt64; var slots_cache_ptr: UInt64
    var match_count: Int; var m_idx: Int; var s_idx: Int; var s_count: Int; var cur_arch_idx: Int
    var cur_slab: UInt64; var nxt_slab: UInt64; var cur_count: Int; var cur_cap: Int; var cur_cslot: Int
    var cur_all_changed: Bool; var cur_dirty_mask: UInt64; var tile_idx: Int; var tile_end: Int
    var row_idx: Int; var row_end: Int; var since_epoch: UInt32; var cur_epoch: UInt32
    var comp_ids: Array[Int16, len(Self.Ts)]; var cur_slots: Array[Int8, len(Self.Ts)]; var alloc: AllocPagesFn

    @always_inline
    def __init__(
        out self, world_addr: UInt64, qc: QueryCache, slots_cache_ptr: UInt64,
        comp_ids: Array[Int16, len(Self.Ts)], alloc: AllocPagesFn, since_epoch: UInt32, cur_epoch: UInt32,
    ):
        self.world_addr = world_addr; self.matches_ptr = qc.matches_ptr; self.slots_cache_ptr = slots_cache_ptr
        self.match_count = Int(qc.match_count); self.m_idx = 0; self.s_idx = 0; self.s_count = 0; self.cur_arch_idx = -1
        self.cur_slab = 0; self.nxt_slab = 0; self.cur_count = 0; self.cur_cap = 0; self.cur_cslot = -1
        self.cur_all_changed = True; self.cur_dirty_mask = 0; self.tile_idx = 0; self.tile_end = 0
        self.row_idx = 0; self.row_end = 0; self.since_epoch = since_epoch; self.cur_epoch = cur_epoch
        self.comp_ids = comp_ids.copy(); self.cur_slots = Array[Int8, len(Self.Ts)](fill=-1); self.alloc = alloc

    @always_inline
    def arch_ptr(self) -> Pointer[Archetype, ImmAnyOrigin]:
        var wp = Pointer[EcsWorld, ImmAnyOrigin](unsafe_from_address=Int(self.world_addr))
        return Pointer[Archetype, ImmAnyOrigin](unsafe_from_address=Int(wp[].archetypes()) + self.cur_arch_idx * size_of[Archetype]())

    @always_inline
    def next_slab(mut self) -> Bool:
        var matches = Pointer[UInt16, ImmAnyOrigin](unsafe_from_address=Int(self.matches_ptr))
        comptime N = len(Self.Ts); comptime ci = _first_marker_kind[ACCESS_CHANGED, *Self.Ts]()
        while True:
            while self.s_idx >= self.s_count:
                if self.m_idx >= self.match_count: return False
                var m = self.m_idx; self.m_idx += 1
                self.cur_arch_idx = Int(matches[unsafe_offset=m])
                var ap = self.arch_ptr()
                self.s_idx = 0; self.s_count = Int(ap[].slab_count)
                if m < _Q_CACHE_ARCHS and self.slots_cache_ptr != 0:
                    var sp = Pointer[Int8, ImmAnyOrigin](unsafe_from_address=Int(self.slots_cache_ptr) + m * N)
                    comptime for i in range(N): self.cur_slots[i] = sp[unsafe_offset=i]
                else:
                    self.cur_slots = _resolve_arch_slots[*Self.Ts](ap, self.comp_ids)
                comptime if ci >= 0: self.cur_cslot = Int(self.cur_slots[ci])
                else: self.cur_cslot = -1
            var ap = self.arch_ptr()
            var s_addr = _arch_slab_at(ap[], self.s_idx)
            var nxt_addr = _arch_slab_at(ap[], self.s_idx + 1) if (self.s_idx + 1 < self.s_count) else UInt64(0)
            self.s_idx += 1
            if s_addr == 0: continue
            var hp = slab_header(s_addr); var cnt = Int(hp[].entity_count)
            if cnt == 0: continue
            comptime if ci >= 0:
                var hv = hp[]
                if not slab_slot_any_changed(s_addr, hv, self.cur_cslot, self.since_epoch): continue
                self.cur_all_changed = slab_slot_all_changed(s_addr, hv, self.cur_cslot, self.since_epoch)
                self.cur_dirty_mask = UInt64(0) if self.cur_all_changed else slab_slot_changed_mask(s_addr, hv, self.cur_cslot, self.since_epoch)
            else:
                self.cur_all_changed = True; self.cur_dirty_mask = 0
            self.cur_slab = s_addr; self.nxt_slab = nxt_addr; self.cur_count = cnt; self.cur_cap = Int(hp[].entity_capacity)
            self.tile_idx = 0; self.tile_end = (cnt + TILE_WIDTH - 1) >> 3
            self.row_idx = 0; self.row_end = 0
            return True

    @always_inline
    def next_tile(mut self) -> Bool:
        comptime has_chg = _first_marker_kind[ACCESS_CHANGED, *Self.Ts]() >= 0
        while True:
            comptime if has_chg:
                if not self.cur_all_changed:
                    if self.cur_dirty_mask != 0:
                        var t = pop_next_dirty_tile(self.cur_dirty_mask)
                        self.tile_idx = t + 1; self.row_idx = t * TILE_WIDTH; self.row_end = min(self.row_idx + TILE_WIDTH, self.cur_count)
                        return True
                    if not self.next_slab(): return False
                    continue
            if self.tile_idx < self.tile_end:
                var t = self.tile_idx; self.tile_idx += 1
                self.row_idx = t * TILE_WIDTH; self.row_end = min(self.row_idx + TILE_WIDTH, self.cur_count)
                return True
            if not self.next_slab(): return False

    @always_inline
    def resolve(self, ensure_cold: Bool, mut bases: Array[UInt64, len(Self.Ts)]):
        var wp = Pointer[EcsWorld, MutAnyOrigin](unsafe_from_address=Int(self.world_addr))
        _resolve_slab_from_slots[*Self.Ts](wp[], self.alloc, self.arch_ptr(), self.cur_slab, self.cur_slots, ensure_cold, bases)
        _prefetch_next_slab[*Self.Ts](self.cur_slab, self.nxt_slab, bases)
