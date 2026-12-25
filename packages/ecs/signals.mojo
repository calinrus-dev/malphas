"""Typed signals and entity triggers with fixed inline storage.

    def on_damage(mut bus: SignalBus[World], signal: SignalRecord[OnDamage]):
        _ = bus.state.despawn(signal.entity)

    var bus = SignalBus(world^)
    _ = bus.connect_entity[OnDamage, on_damage](enemy)
    _ = bus.emit_entity(enemy, OnDamage(10))

The bus owns the `state` that listeners read and write, and never allocates. Only one signal is dispatched at a time:
an emit from inside a listener is queued, and `flush` delivers it.
"""

from std.sys import align_of, size_of
from ecs.archetype import INVALID_ENTITY
from ecs.handle import Entity
from ecs.planar_meta import schema_hash_of


comptime SIGNAL_PAYLOAD_BYTES: Int = 48
comptime _PayloadWords = Array[SIMD[DType.uint64, 2], SIGNAL_PAYLOAD_BYTES // 16]
comptime _NO_SLOT: Int32 = -1


@fieldwise_init
struct SignalConnection(TrivialRegisterPassable, Equatable):
    """Generational handle of one connected listener."""

    var _slot: UInt32
    var _generation: UInt32

    comptime INVALID: Self = Self(0, 0)

    @always_inline
    def is_valid(self) -> Bool:
        """Whether `connect` succeeded. `SignalBus.is_connected` tells whether the listener is still there."""
        return self._generation != 0

    @always_inline
    def __eq__(self, other: Self) -> Bool:
        return self._slot == other._slot and self._generation == other._generation

    @always_inline
    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct SignalId[T: TrivialRegisterPassable]:
    """Compile-time channel identity of signal type `T`."""

    comptime HASH: UInt64 = schema_hash_of[Self.T]()


@fieldwise_init
struct SignalRecord[T: TrivialRegisterPassable](TrivialRegisterPassable):
    """One delivery of signal `T` to one listener."""

    var payload: Self.T
    var entity: Entity
    """Target of the trigger, or `Entity.INVALID` for a broadcast."""
    var connection: SignalConnection
    """Connection of the listener that is running, so that it can disconnect itself."""


@fieldwise_init
struct _SignalPacket(Copyable):
    """Type-erased signal."""

    var payload: _PayloadWords
    var channel: UInt64
    var target: UInt64
    var depth: Int

    @staticmethod
    @always_inline
    def pack[T: TrivialRegisterPassable](payload: T, target: UInt64) -> Self:
        comptime assert size_of[T]() <= SIGNAL_PAYLOAD_BYTES, "signal payload exceeds SIGNAL_PAYLOAD_BYTES"
        comptime assert align_of[T]() <= align_of[_PayloadWords](), "signal payload is over-aligned"
        var packet = Self(_PayloadWords(fill=0), SignalId[T].HASH, target, 0)
        Pointer(to=packet.payload).unsafe_bitcast[T]()[] = payload
        return packet^

    @always_inline
    def unpack[T: TrivialRegisterPassable](self) -> T:
        return Pointer(to=self.payload).unsafe_bitcast[T]()[]


enum _SlotState(TrivialRegisterPassable, Equatable):
    case free
    case live
    case tombstone


@fieldwise_init
struct _Listener(TrivialRegisterPassable):
    var invoke_addr: UInt64     # erased `_signal_trampoline`: Mojo 1.3.0 crashes on a field type that names the bus
    var channel: UInt64
    var target: UInt64
    var order: UInt64       # connection sequence: breaks priority ties and hides listeners newer than the dispatch
    var priority: Int32
    var next: Int32         # next slot of the bucket, or of the free list
    var generation: UInt32
    var state: _SlotState


def _signal_trampoline[
    State: Movable & Deinitable, max_listeners: Int, queue_capacity: Int, max_depth: Int, //,
    T: TrivialRegisterPassable,
    cb: def(mut SignalBus[State, max_listeners, queue_capacity, max_depth], SignalRecord[T]) thin -> None,
](mut bus: SignalBus[State, max_listeners, queue_capacity, max_depth], packet: _SignalPacket, connection: SignalConnection):
    cb(bus, SignalRecord[T](packet.unpack[T](), Entity.from_raw(packet.target), connection))


struct SignalBus[
    State: Movable & Deinitable, max_listeners: Int = 128, queue_capacity: Int = 64, max_depth: Int = 8
](Movable):
    """Signal bus for listeners that share `state`.

    Listeners run from high to low `priority`, and in connection order within one priority. A listener that is
    disconnected during a dispatch no longer runs in it, and one that is connected during a dispatch first runs in the
    next one.

    A signal that a listener emits is one level deeper than the signal it reacts to. Signals deeper than `max_depth`
    are rejected, so `flush` ends even when listeners emit in a cycle.
    """

    var state: Self.State
    var _listeners: Array[_Listener, Self.max_listeners]
    var _buckets: Array[Int32, Self.max_listeners]      # list heads by channel and target, in dispatch order
    var _free: Int32
    var _live_count: Int
    var _tombstone_count: Int
    var _next_order: UInt64
    var _queue: Array[_SignalPacket, Self.queue_capacity]
    var _queue_head: Int
    var _queue_count: Int
    var _depth: Int                                     # depth of the signal in dispatch, or -1

    def __init__(out self, var state: Self.State):
        comptime assert Self.max_listeners > 0 and Self.queue_capacity > 0, "SignalBus capacities must be positive"
        self.state = state^
        self._listeners = Array[_Listener, Self.max_listeners](
            fill=_Listener(0, 0, INVALID_ENTITY, 0, 0, _NO_SLOT, 1, _SlotState.free)
        )
        for i in range(Self.max_listeners - 1):
            self._listeners[i].next = Int32(i + 1)
        self._buckets = Array[Int32, Self.max_listeners](fill=_NO_SLOT)
        self._free = 0
        self._live_count = 0; self._tombstone_count = 0; self._next_order = 0
        self._queue = Array[_SignalPacket, Self.queue_capacity](fill=_SignalPacket(_PayloadWords(fill=0), 0, INVALID_ENTITY, 0))
        self._queue_head = 0; self._queue_count = 0
        self._depth = -1

    # =====================================================================
    # Connections
    # =====================================================================
    def connect[
        T: TrivialRegisterPassable, cb: def(mut Self, SignalRecord[T]) thin -> None
    ](mut self, priority: Int32 = 0) -> SignalConnection:
        """Runs `cb` for every `T`, broadcast or targeted. Returns `SignalConnection.INVALID` when the bus is full."""
        return self._connect[T, cb](INVALID_ENTITY, priority)

    def connect_entity[
        T: TrivialRegisterPassable, cb: def(mut Self, SignalRecord[T]) thin -> None
    ](mut self, entity: Entity, priority: Int32 = 0) -> SignalConnection:
        """Runs `cb` for every `T` that targets `entity`. Broadcasts do not reach it.

        Returns `SignalConnection.INVALID` when the bus is full or `entity` is `Entity.INVALID`.
        """
        if not entity.is_valid():
            return SignalConnection.INVALID
        return self._connect[T, cb](entity.raw(), priority)

    def disconnect(mut self, connection: SignalConnection) -> Bool:
        """Removes a listener. Returns False when it was already gone."""
        if not self.is_connected(connection):
            return False
        self._disconnect_slot(Int(connection._slot))
        return True

    def disconnect_entity(mut self, entity: Entity) -> Int:
        """Removes every listener bound to `entity` and returns how many there were. Call it when `entity` despawns."""
        if not entity.is_valid():
            return 0
        var removed = 0
        for i in range(Self.max_listeners):
            if self._listeners[i].state == _SlotState.live and self._listeners[i].target == entity.raw():
                self._disconnect_slot(i)
                removed += 1
        return removed

    def is_connected(self, connection: SignalConnection) -> Bool:
        var slot = Int(connection._slot)
        return (
            slot < Self.max_listeners
            and self._listeners[slot].state == _SlotState.live
            and self._listeners[slot].generation == connection._generation
        )

    @always_inline
    def listener_count(self) -> Int:
        return self._live_count

    # =====================================================================
    # Emission
    # =====================================================================
    def emit[T: TrivialRegisterPassable](mut self, payload: T) -> Bool:
        """Broadcasts `payload` to the listeners of `connect`. From inside a listener it is queued.

        Returns False, and drops the signal, when it had to be queued and the queue is full or `max_depth` is exceeded.
        """
        return self._emit(_SignalPacket.pack(payload, INVALID_ENTITY))

    def emit_entity[T: TrivialRegisterPassable](mut self, entity: Entity, payload: T) -> Bool:
        """Like `emit`, for the listeners bound to `entity` and those of `connect`, merged by priority.

        Returns False for `Entity.INVALID`.
        """
        return entity.is_valid() and self._emit(_SignalPacket.pack(payload, entity.raw()))

    def queue[T: TrivialRegisterPassable](mut self, payload: T) -> Bool:
        """Broadcasts `payload` on the next `flush`. Returns False when the queue is full or `max_depth` is exceeded."""
        return self._enqueue(_SignalPacket.pack(payload, INVALID_ENTITY))

    def queue_entity[T: TrivialRegisterPassable](mut self, entity: Entity, payload: T) -> Bool:
        """Like `queue`, for a signal that targets `entity`. Returns False for `Entity.INVALID`."""
        return entity.is_valid() and self._enqueue(_SignalPacket.pack(payload, entity.raw()))

    def flush(mut self) -> Int:
        """Delivers queued signals in emission order, with those that listeners add meanwhile, and returns their count.

        From inside a listener it does nothing and returns 0.
        """
        if self._depth >= 0:
            return 0
        var delivered = 0
        while self._queue_count > 0:
            var packet = self._queue[self._queue_head].copy()     # a listener may reuse its place in the queue
            self._queue_head = (self._queue_head + 1) % Self.queue_capacity
            self._queue_count -= 1
            self._dispatch(packet)
            delivered += 1
        return delivered

    @always_inline
    def pending_count(self) -> Int:
        return self._queue_count

    # =====================================================================
    # Internals
    # =====================================================================
    @staticmethod
    @always_inline
    def _bucket_of(channel: UInt64, target: UInt64) -> Int:
        return Int(((channel ^ (target * 0x9E3779B97F4A7C15)) >> 32) % UInt64(Self.max_listeners))

    def _connect[
        T: TrivialRegisterPassable, cb: def(mut Self, SignalRecord[T]) thin -> None
    ](mut self, target: UInt64, priority: Int32) -> SignalConnection:
        if self._free == _NO_SLOT:
            return SignalConnection.INVALID
        var slot = self._free
        self._free = self._listeners[Int(slot)].next

        comptime channel = SignalId[T].HASH
        var bucket = Self._bucket_of(channel, target)
        var prev = _NO_SLOT
        var next = self._buckets[bucket]
        while next != _NO_SLOT and self._listeners[Int(next)].priority >= priority:
            prev = next
            next = self._listeners[Int(next)].next
        if prev == _NO_SLOT:
            self._buckets[bucket] = slot
        else:
            self._listeners[Int(prev)].next = slot

        var generation = self._listeners[Int(slot)].generation
        var invoke: def(mut Self, _SignalPacket, SignalConnection) thin -> None = _signal_trampoline[T, cb]
        self._listeners[Int(slot)] = _Listener(
            Pointer(to=invoke).unsafe_bitcast[UInt64]()[], channel, target, self._next_order, priority, next, generation, _SlotState.live
        )
        self._next_order += 1
        self._live_count += 1
        return SignalConnection(UInt32(slot), generation)

    def _disconnect_slot(mut self, slot: Int):
        self._live_count -= 1
        if self._depth >= 0:
            # The dispatch may hold this slot as a cursor, so it stays linked until the dispatch ends.
            self._listeners[slot].state = _SlotState.tombstone
            self._tombstone_count += 1
        else:
            self._release(slot)

    def _release(mut self, slot: Int):
        var next = self._listeners[slot].next
        var bucket = Self._bucket_of(self._listeners[slot].channel, self._listeners[slot].target)
        if self._buckets[bucket] == Int32(slot):
            self._buckets[bucket] = next
        else:
            var prev = Int(self._buckets[bucket])
            while self._listeners[prev].next != Int32(slot):
                prev = Int(self._listeners[prev].next)
            self._listeners[prev].next = next
        self._listeners[slot].state = _SlotState.free
        self._listeners[slot].generation = max(self._listeners[slot].generation + 1, 1)     # 0 marks INVALID
        self._listeners[slot].next = self._free
        self._free = Int32(slot)

    def _emit(mut self, packet: _SignalPacket) -> Bool:
        if self._depth >= 0:
            return self._enqueue(packet)
        self._dispatch(packet)
        return True

    def _enqueue(mut self, packet: _SignalPacket) -> Bool:
        var depth = self._depth + 1
        if depth > Self.max_depth or self._queue_count == Self.queue_capacity:
            return False
        var tail = (self._queue_head + self._queue_count) % Self.queue_capacity
        self._queue[tail] = packet.copy()
        self._queue[tail].depth = depth
        self._queue_count += 1
        return True

    def _seek(self, var slot: Int32, channel: UInt64, target: UInt64, end_order: UInt64) -> Int32:
        """First slot from `slot` on that is live, matches, and was connected before `end_order`."""
        while slot != _NO_SLOT:
            ref entry = self._listeners[Int(slot)]
            if (
                entry.state == _SlotState.live and entry.channel == channel and entry.target == target
                and entry.order < end_order
            ):
                break
            slot = entry.next
        return slot

    @always_inline
    def _runs_before(self, a: Int32, b: Int32) -> Bool:
        ref x = self._listeners[Int(a)]
        ref y = self._listeners[Int(b)]
        return x.priority > y.priority or (x.priority == y.priority and x.order < y.order)

    def _dispatch(mut self, packet: _SignalPacket):
        self._depth = packet.depth
        var end_order = self._next_order
        var channel = packet.channel
        var wildcard = self._buckets[Self._bucket_of(channel, INVALID_ENTITY)]
        var bound = _NO_SLOT
        if packet.target != INVALID_ENTITY:
            bound = self._buckets[Self._bucket_of(channel, packet.target)]
        while True:
            # Seek again after every callback: it may have disconnected the listener that either cursor points at.
            wildcard = self._seek(wildcard, channel, INVALID_ENTITY, end_order)
            bound = self._seek(bound, channel, packet.target, end_order)
            var slot: Int32
            if bound != _NO_SLOT and (wildcard == _NO_SLOT or self._runs_before(bound, wildcard)):
                slot = bound
                bound = self._listeners[Int(slot)].next
            elif wildcard != _NO_SLOT:
                slot = wildcard
                wildcard = self._listeners[Int(slot)].next
            else:
                break
            var invoke_addr = self._listeners[Int(slot)].invoke_addr
            var invoke = Pointer(to=invoke_addr).unsafe_bitcast[def(mut Self, _SignalPacket, SignalConnection) thin -> None]()[]
            invoke(self, packet, SignalConnection(UInt32(slot), self._listeners[Int(slot)].generation))
        self._depth = -1
        if self._tombstone_count > 0:
            for i in range(Self.max_listeners):
                if self._listeners[i].state == _SlotState.tombstone:
                    self._release(i)
            self._tombstone_count = 0
