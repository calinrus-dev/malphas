"""Tests for typed signals and entity triggers (`ecs.signals`)."""

from std.ffi import external_call
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from ecs import Entity, PagePtr, World
from ecs.signals import SignalBus, SignalConnection, SignalRecord


@fieldwise_init
struct OnDamage(TrivialRegisterPassable):
    var amount: Int32


@fieldwise_init
struct OnCollision(TrivialRegisterPassable):
    var other: Entity
    var normal: SIMD[DType.float32, 4]
    var impulse: Float64


@fieldwise_init
struct OnInteract(TrivialRegisterPassable):
    pass


struct Trace(Movable):
    """What the listeners saw, and the connections that they act on."""

    var log: List[Int]
    var victim: SignalConnection
    var rejected: Int

    def __init__(out self):
        self.log = List[Int](); self.victim = SignalConnection.INVALID; self.rejected = 0


comptime Bus = SignalBus[Trace, max_listeners=8, queue_capacity=4, max_depth=3]
comptime E1 = Entity.from_parts(1, 1)
comptime E2 = Entity.from_parts(2, 1)


def _log[tag: Int](mut bus: Bus, signal: SignalRecord[OnDamage]):
    bus.state.log.append(tag * 100 + Int(signal.payload.amount))


def _log_interact(mut bus: Bus, signal: SignalRecord[OnInteract]):
    bus.state.log.append(Int(signal.entity.index()))


def _log_collision(mut bus: Bus, signal: SignalRecord[OnCollision]):
    if signal.payload.other == E2 and signal.entity == E1:
        bus.state.log.append(Int(signal.payload.normal[3]) + Int(signal.payload.impulse))


def _disconnect_self(mut bus: Bus, signal: SignalRecord[OnDamage]):
    bus.state.log.append(-1)
    _ = bus.disconnect(signal.connection)


def _disconnect_victim(mut bus: Bus, signal: SignalRecord[OnDamage]):
    bus.state.log.append(-2)
    _ = bus.disconnect(bus.state.victim)


def _connect_more(mut bus: Bus, signal: SignalRecord[OnDamage]):
    bus.state.log.append(-3)
    _ = bus.disconnect(signal.connection)
    _ = bus.connect[OnDamage, _log[8]](priority=100)
    _ = bus.connect[OnDamage, _log[9]](priority=-100)


def _reemit(mut bus: Bus, signal: SignalRecord[OnDamage]):
    bus.state.log.append(Int(signal.payload.amount))
    if not bus.emit(OnDamage(signal.payload.amount + 1)):
        bus.state.rejected += 1
    bus.state.log.append(-bus.flush())


def _expect(mut bus: Bus, *expected: Int) raises:
    assert_equal(len(bus.state.log), len(expected))
    for i in range(len(expected)):
        assert_equal(bus.state.log[i], expected[i])
    bus.state.log.clear()


def test_broadcast_runs_by_priority_then_connection_order() raises:
    var bus = Bus(Trace())
    _ = bus.connect[OnDamage, _log[1]]()
    _ = bus.connect[OnDamage, _log[2]](priority=-5)
    _ = bus.connect[OnDamage, _log[3]](priority=10)
    _ = bus.connect[OnDamage, _log[4]]()
    _ = bus.connect[OnInteract, _log_interact](priority=50)
    assert_true(bus.emit(OnDamage(7)))
    _expect(bus, 307, 107, 407, 207)
    assert_true(bus.emit(OnInteract()))
    _expect(bus, 0)


def test_entity_triggers_reach_their_entity_and_wildcards() raises:
    var bus = Bus(Trace())
    _ = bus.connect_entity[OnDamage, _log[1]](E1)
    _ = bus.connect_entity[OnDamage, _log[2]](E2, priority=5)
    _ = bus.connect[OnDamage, _log[3]](priority=1)
    _ = bus.connect_entity[OnDamage, _log[4]](E1, priority=2)
    _ = bus.connect[OnDamage, _log[5]]()
    assert_true(bus.emit_entity(E1, OnDamage(1)))
    _expect(bus, 401, 301, 101, 501)
    assert_true(bus.emit_entity(E2, OnDamage(2)))
    _expect(bus, 202, 302, 502)
    assert_true(bus.emit_entity(Entity.from_parts(1, 2), OnDamage(3)))      # same index, reused by a later entity
    _expect(bus, 303, 503)
    assert_true(bus.emit(OnDamage(4)))
    _expect(bus, 304, 504)

    assert_false(bus.emit_entity(Entity.INVALID, OnDamage(5)))
    assert_false(bus.queue_entity(Entity.INVALID, OnDamage(5)))
    assert_false(bus.connect_entity[OnDamage, _log[6]](Entity.INVALID).is_valid())
    assert_equal(bus.disconnect_entity(E1), 2)
    assert_equal(bus.disconnect_entity(E1), 0)
    assert_true(bus.emit_entity(E1, OnDamage(6)))
    _expect(bus, 306, 506)


def test_payload_bytes_survive_the_queue() raises:
    var bus = Bus(Trace())
    _ = bus.connect[OnCollision, _log_collision]()
    var hit = OnCollision(E2, SIMD[DType.float32, 4](0.0, 1.0, 0.0, 30.0), 12.0)
    assert_true(bus.queue_entity(E1, hit))
    _expect(bus)
    assert_equal(bus.flush(), 1)
    _expect(bus, 42)


def test_disconnect_during_dispatch() raises:
    var bus = Bus(Trace())
    var own = bus.connect[OnDamage, _disconnect_self](priority=3)
    _ = bus.connect[OnDamage, _disconnect_victim](priority=2)
    var victim = bus.connect[OnDamage, _log[1]](priority=1)
    _ = bus.connect[OnDamage, _log[2]]()
    bus.state.victim = victim
    assert_true(bus.emit(OnDamage(0)))
    _expect(bus, -1, -2, 200)
    assert_false(bus.is_connected(own) or bus.is_connected(victim) or bus.disconnect(victim))
    assert_equal(bus.listener_count(), 2)

    # A listener that already ran, and the next one of the other list.
    bus.state.victim = bus.connect_entity[OnDamage, _log[3]](E1, priority=5)
    assert_true(bus.emit_entity(E1, OnDamage(0)))
    _expect(bus, 300, -2, 200)
    bus.state.victim = bus.connect_entity[OnDamage, _log[4]](E1, priority=1)
    assert_true(bus.emit_entity(E1, OnDamage(0)))
    _expect(bus, -2, 200)

    # The swept slots are usable again, and stale handles do not reach their new owners.
    for _ in range(6):
        assert_true(bus.connect[OnInteract, _log_interact]().is_valid())
    assert_false(bus.disconnect(own) or bus.disconnect(victim))
    assert_equal(bus.listener_count(), 8)


def test_connect_during_dispatch_starts_with_the_next_signal() raises:
    var bus = Bus(Trace())
    _ = bus.connect[OnDamage, _connect_more]()
    _ = bus.connect[OnDamage, _log[1]]()
    assert_true(bus.emit(OnDamage(1)))
    _expect(bus, -3, 101)
    assert_true(bus.emit(OnDamage(2)))
    _expect(bus, 802, 102, 902)


def test_recursive_emit_is_queued_up_to_max_depth() raises:
    var bus = Bus(Trace())
    _ = bus.connect[OnDamage, _reemit](priority=1)
    _ = bus.connect[OnDamage, _log[1]]()
    assert_true(bus.queue(OnDamage(50)))
    assert_true(bus.emit(OnDamage(0)))
    # The other listeners see 0 before anyone sees 1, and the nested `flush` delivers nothing.
    _expect(bus, 0, 0, 100)
    assert_equal(bus.pending_count(), 2)
    # 50 was queued first. Its chain is 50..53 and the emitted one is 0..3; each rejects its fifth signal.
    assert_equal(bus.flush(), 7)
    _expect(bus, 50, 0, 150, 1, 0, 101, 51, 0, 151, 2, 0, 102, 52, 0, 152, 3, 0, 103, 53, 0, 153)
    assert_equal(bus.state.rejected, 2)
    assert_equal(bus.pending_count(), 0)
    assert_true(bus.emit(OnDamage(9)))
    assert_equal(bus.pending_count(), 1)


def test_full_bus_rejects_and_recovers() raises:
    var bus = Bus(Trace())
    var last = SignalConnection.INVALID
    for _ in range(8):
        last = bus.connect[OnDamage, _log[1]]()
        assert_true(last.is_valid())
    var extra = bus.connect[OnDamage, _log[2]]()
    assert_false(extra.is_valid() or bus.is_connected(extra) or bus.disconnect(extra))
    assert_true(bus.disconnect(last))
    assert_true(bus.connect[OnDamage, _log[2]]().is_valid())

    # Two rounds, so that the ring wraps.
    for _ in range(2):
        _ = bus.queue(OnInteract())
        _ = bus.flush()
        for amount in range(4):
            assert_true(bus.queue(OnDamage(Int32(amount))))
        assert_false(bus.queue(OnDamage(9)) or bus.queue_entity(E1, OnDamage(9)))
        assert_equal(bus.flush(), 4)
        assert_equal(len(bus.state.log), 32)
        for i in range(32):
            assert_equal(bus.state.log[i], (200 if i % 8 == 7 else 100) + i // 8)
        bus.state.log.clear()


# =========================================================================
# A `World` as the state of the bus
# =========================================================================
@fieldwise_init
struct Health(TrivialRegisterPassable):
    var points: Int32


def _test_alloc(size: UInt64, align: UInt32) abi("C") -> Optional[PagePtr]:
    var a = max(UInt64(align), 64)
    var s = max((size + a - 1) & ~(a - 1), a)
    var p = external_call["aligned_alloc", PagePtr](a, s)
    if Int(p) == 0:
        return None
    _ = external_call["memset", PagePtr](p, Int32(0), s)
    return p


def _test_free(ptr: PagePtr, size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def _make_world() raises -> World:
    try:
        return World.create(_test_alloc, _test_free, max_entities=256)
    except:
        raise Error("World.create failed")


def _apply_damage(mut bus: SignalBus[World], signal: SignalRecord[OnDamage]):
    var health = bus.state.get[Health](signal.entity)
    if health:
        _ = bus.state.set(signal.entity, Health(health.value().points - signal.payload.amount))


def test_listener_edits_the_world_it_reacts_to() raises:
    var world = _make_world()
    var hurt = world.spawn(Health(10))
    var other = world.spawn(Health(10))
    var bus = SignalBus(world^)
    _ = bus.connect[OnDamage, _apply_damage]()
    assert_true(bus.emit_entity(hurt, OnDamage(3)))
    assert_equal(bus.state.get[Health](hurt).value().points, 7)
    assert_equal(bus.state.get[Health](other).value().points, 10)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
