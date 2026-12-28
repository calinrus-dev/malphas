"""Strongly-typed ECS handles, markers, commands, resources, and event primitives for Mojo 1.3.0.

Zero raw `UInt64` entity IDs, zero manual component/relation integer IDs, and
zero `MutUntrackedOrigin` pointers in public signatures.
"""

from std.benchmark import keep
from std.reflection import reflect
from std.sys import size_of
from ecs.archetype import (
    CMD_ADD_COMP, CMD_DESPAWN, CMD_DESPAWN_RECURSIVE, CMD_REMOVE_COMP,
    CMD_REPARENT, INVALID_ENTITY, entity_generation, entity_index, make_entity_id,
)
from ecs.planar_meta import PlanarSchema, assert_pod_component, has_struct_annotation, is_cold_type, schema_hash_of
from ecs.planar_meta import StorageWrapper
from ecs.planar_typed import (
    _attach_schema_fields, _is_stored_as, _populate_planar_layout,
    ecs_get_planar_fast, ecs_get_sparse_fast, ecs_get_typed, ecs_set_typed,
)
from ecs.registry import (
    COMP_FLAG_UNBOUND, EVENT_CHANNEL_CAP, EventRecord, MAX_COMPONENTS, STORAGE_SPARSE_SET, STORAGE_TABLE_BLOB,
    STORAGE_TABLE_COLD, STORAGE_TABLE_PLANAR_SOA, STORAGE_TAG_ZERO,
)
from ecs.sparse_rel import REL_FLAG_EXCLUSIVE, REL_FLAG_ON_DELETE_CASCADE, REL_FLAG_ON_DELETE_REMOVE
from ecs.typed_views import StorageClass
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world_core import EcsWorld, ecs_is_alive, world_at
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
struct Sparse[T: Copyable & Deinitable](Copyable, StorageWrapper):
    """Zero-cost wrapper routing component `T` to non-fragmenting `STORAGE_SPARSE_SET`."""

    comptime Value: AnyType = Self.T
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


@always_inline
def _is_child_of[R: AnyType]() -> Bool:
    """`ChildOf` names the built-in parent relation, not a relation type of its own."""
    return schema_hash_of[R]() == schema_hash_of[ChildOf]()


@always_inline
def _relation_id[R: AnyType](world: EcsWorld) -> UInt32:
    """Relation id of `R`, or 0 while the world has none."""
    comptime if _is_child_of[R]():
        return world.childof_rel_id
    else:
        return ecs_find_relation_by_hash(world, schema_hash_of[R]())


enum EcsError(Copyable, Movable, Equatable):
    """Typed Mojo 1.3 error enum for fallible ECS operations."""

    case out_of_memory
    case invalid_entity
    case capacity_exceeded
    case not_registered
    case corrupt_snapshot
    case world_in_use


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

    @always_inline
    def __init__(out self, ptr: Pointer[Self.T, Self.origin]):
        self._ptr = ptr

    @always_inline
    def get(self) -> ref [Self.origin] Self.T:
        return self._ptr[]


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
def _storage_u8_of[T: AnyType]() -> UInt8:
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
    assert_pod_component[T]()
    var existing = ecs_find_component_by_hash(raw, PlanarSchema[T].SCHEMA_HASH)
    # Views pick the storage from the type at compile time, so no other class can be honoured.
    var kind = _storage_u8_of[T]()
    if existing >= 0:
        if (raw.comp_descs()[unsafe_offset=existing].flags & COMP_FLAG_UNBOUND) == 0: return existing
        if _is_stored_as[T](raw, existing, kind): _describe_component[T](raw, existing); return existing
    if storage != StorageClass.auto and storage.to_u8() != kind:
        return -1
    var sz = 0 if kind == STORAGE_TAG_ZERO else PlanarSchema[T].SIZE_BYTES
    var al = 1 if kind == STORAGE_TAG_ZERO else PlanarSchema[T].ALIGN_BYTES
    var cid = ecs_register_component(raw, alloc_fn, PlanarSchema[T].SCHEMA_HASH, sz, al, kind, 0, 0, 0, 0, 0, free_fn)
    if cid >= 0:
        if kind == STORAGE_TABLE_PLANAR_SOA:
            _populate_planar_layout[T](raw, cid)
        _describe_component[T](raw, cid)
    return cid


def _describe_component[T: AnyType](mut raw: EcsWorld, cid: Int):
    """Gives a registered component its name and fields, which only the type knows."""
    var kind = _storage_u8_of[T]()
    _attach_schema_fields[T](raw, cid, kind == STORAGE_TABLE_COLD, kind == STORAGE_TABLE_PLANAR_SOA)


@always_inline
def _owns_cid[T: AnyType](raw: EcsWorld, cid: ComponentId[T]) -> Bool:
    """A `ComponentId` only names `T` in a world that registered `T` under the same id."""
    if not (0 <= cid.raw() < MAX_COMPONENTS) or raw.comp_descs()[unsafe_offset=cid.raw()].name_hash != PlanarSchema[T].SCHEMA_HASH: return False
    return (raw.comp_descs()[unsafe_offset=cid.raw()].flags & COMP_FLAG_UNBOUND) == 0 or _is_stored_as[T](raw, cid.raw(), _storage_u8_of[T]())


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
        if not _owns_cid(self._world_ptr[], cid):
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
        return False if not _owns_cid(self._world_ptr[], cid) else ecs_cmd_push_worker(self._world_ptr[], self._worker_id, CMD_ADD_COMP, e.raw(), UInt32(cid.raw()))

    @always_inline
    def add_tag[T: Copyable & Deinitable](self, e: Entity) -> Bool:
        var cid = ecs_find_component_by_hash(self._world_ptr[], PlanarSchema[T].SCHEMA_HASH)
        return False if cid < 0 else ecs_cmd_push_worker(self._world_ptr[], self._worker_id, CMD_ADD_COMP, e.raw(), UInt32(cid))

    @always_inline
    def remove[T: AnyType](self, e: Entity, cid: ComponentId[T]) -> Bool:
        return False if not _owns_cid(self._world_ptr[], cid) else ecs_cmd_push_worker(self._world_ptr[], self._worker_id, CMD_REMOVE_COMP, e.raw(), UInt32(cid.raw()))

    @always_inline
    def remove[T: Copyable & Deinitable](self, e: Entity) -> Bool:
        var cid = ecs_find_component_by_hash(self._world_ptr[], PlanarSchema[T].SCHEMA_HASH)
        return False if cid < 0 else ecs_cmd_push_worker(self._world_ptr[], self._worker_id, CMD_REMOVE_COMP, e.raw(), UInt32(cid))

    @always_inline
    def reparent(self, child: Entity, parent: Entity) -> Bool:
        return ecs_cmd_push_worker(self._world_ptr[], self._worker_id, CMD_REPARENT, child.raw(), 0, parent.raw())

    @always_inline
    def relate[R: AnyType](self, src: Entity, dst: Entity, payload: UInt32 = 0) -> Bool:
        comptime if _is_child_of[R]():
            return False if payload != 0 else self.reparent(src, dst)
        else:
            var rid = ecs_find_relation_by_hash(self._world_ptr[], schema_hash_of[R]())
            return False if rid == 0 else ecs_cmd_push_relation_worker(self._world_ptr[], self._worker_id, False, src.raw(), rid, dst.raw(), payload)

    @always_inline
    def unrelate[R: AnyType](self, src: Entity, dst: Entity) -> Bool:
        comptime if _is_child_of[R]():
            # Relation id 0 asks the flush to detach `src` from `dst`; the parent link may not exist yet.
            return ecs_cmd_push_relation_worker(self._world_ptr[], self._worker_id, True, src.raw(), 0, dst.raw())
        else:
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
        return ecs_is_alive(world_at[ImmAnyOrigin](self._world_addr)[], e.raw())

    @always_inline
    def epoch(self) -> UInt32:
        return world_at[ImmAnyOrigin](self._world_addr)[].change_epoch

    @always_inline
    def get[T: Copyable & Deinitable](self, e: Entity) -> Optional[T]:
        var wp = world_at[ImmAnyOrigin](self._world_addr)
        var cid = ecs_find_component_by_hash(wp[], PlanarSchema[T].SCHEMA_HASH)
        return None if not _owns_cid(wp[], ComponentId[T](Int32(cid))) else _world_get_by_cid[T](wp[], e, cid)

    @always_inline
    def set[T: Copyable & Deinitable](mut self, e: Entity, val: T) -> Bool:
        var wp = world_at[MutAnyOrigin](self._world_addr)
        var cid = ecs_find_component_by_hash(wp[], PlanarSchema[T].SCHEMA_HASH)
        if not _owns_cid(wp[], ComponentId[T](Int32(cid))) or wp[].alloc_fn_addr == 0 or wp[].free_fn_addr == 0:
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
        return Commands[MutAnyOrigin](world_at[MutAnyOrigin](self.world._world_addr), self.worker_id)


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
