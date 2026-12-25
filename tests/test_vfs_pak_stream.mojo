from std.testing import assert_equal, assert_false, assert_true, TestSuite
from vfs.pak_stream import (
    PakStreamCache, StreamCacheStatus, StreamPageHandle, StreamPageKey, StreamPageState,
)


def _load[n: Int](mut cache: PakStreamCache[n], pak: UInt32, chunk: UInt32, size: UInt64) raises -> StreamPageHandle:
    var handle = StreamPageHandle.invalid()
    assert_true(cache.request_page(StreamPageKey(pak, chunk), size, handle) == StreamCacheStatus.pending)
    var request = cache.pop_io_request().value()
    assert_true(request.handle == handle and request.key == StreamPageKey(pak, chunk))
    assert_equal(request.byte_size, size)
    assert_true(cache.complete_page_io(handle, size).is_ok())
    return handle


def _check_invariants[n: Int](cache: PakStreamCache[n]) raises:
    var resident: UInt64 = 0
    var pinned: UInt64 = 0
    var pending: UInt64 = 0
    var on_lru = 0
    var queued = 0
    var free = 0
    var hashed = 0
    for i in range(n):
        var page = cache.pages[i]
        if page.state == StreamPageState.free:
            free += 1 if page.generation != 0 else 0
            continue
        hashed += 0 if page.detached else 1
        assert_equal(page.pin_count != 0, page.state == StreamPageState.pinned)
        if page.state == StreamPageState.pending_io:
            pending += page.byte_size
            queued += 0 if page.io_issued else 1
        elif page.state == StreamPageState.pinned:
            resident += page.byte_size
            pinned += page.byte_size
        else:
            resident += page.byte_size
            on_lru += 1
    assert_equal(cache.resident_bytes, resident)
    assert_equal(cache.pinned_bytes, pinned)
    assert_equal(cache.pending_bytes, pending)
    assert_true(resident + pending <= cache.budget_bytes)

    var lists = [cache.lru, cache.io_queue, cache.free_slots]
    var expected = [on_lru, queued, free]
    for i in range(3):
        var count = 0
        var prev: Int32 = -1
        var slot = lists[i].head
        while slot != -1:
            var page = cache.pages[Int(slot)]
            assert_equal(page.prev, prev)
            var lru_state = page.state == StreamPageState.resident or page.state == StreamPageState.error
            assert_equal(lru_state, i == 0)
            assert_equal(page.state == StreamPageState.pending_io, i == 1)
            count += 1
            assert_true(count <= n)
            prev = slot
            slot = page.next
        assert_equal(lists[i].tail, prev)
        assert_equal(count, expected[i])

    var chained = 0
    for i in range(n):
        var slot = cache.buckets[i]
        while slot != -1:
            assert_false(cache.pages[Int(slot)].detached)
            chained += 1
            assert_true(chained <= n)
            slot = cache.pages[Int(slot)].hash_next
    assert_equal(chained, hashed)


def test_lru_order_and_accounting() raises:
    var cache = PakStreamCache[8](300)
    var a = _load(cache, 1, 0, 100)
    var b = _load(cache, 1, 1, 100)
    var c = _load(cache, 1, 2, 100)
    var handle = StreamPageHandle.invalid()
    assert_true(cache.request_page(StreamPageKey(1, 0), 100, handle).is_ok())
    assert_true(handle == a)

    # Order is a, c, b. One page of room costs only b.
    var d = _load(cache, 1, 3, 60)
    assert_false(cache.is_valid(b))
    assert_true(cache.is_valid(a) and cache.is_valid(c))
    # 40 bytes are free, so 200 more costs c and then a.
    var e = _load(cache, 1, 4, 200)
    assert_false(cache.is_valid(c) or cache.is_valid(a))
    assert_true(cache.is_valid(d) and cache.is_valid(e))
    assert_equal(cache.resident_bytes, UInt64(260))
    assert_equal(cache.hits, UInt64(1))
    assert_equal(cache.misses, UInt64(5))
    assert_equal(cache.evictions, UInt64(3))

    assert_true(cache.request_page(StreamPageKey(1, 9), 301, handle) == StreamCacheStatus.budget_exhausted)
    assert_true(cache.request_page(StreamPageKey(1, 9), UInt64.max, handle) == StreamCacheStatus.budget_exhausted)
    assert_true(cache.request_page(StreamPageKey(1, 9), 0, handle) == StreamCacheStatus.invalid_size)
    assert_equal(cache.evictions, UInt64(3))
    _check_invariants(cache)


def test_pins_block_eviction() raises:
    var cache = PakStreamCache[4](200)
    var a = _load(cache, 1, 0, 100)
    var b = _load(cache, 1, 1, 100)
    assert_true(cache.pin(a).is_ok() and cache.pin(a).is_ok() and cache.pin(b).is_ok())
    assert_equal(cache.pinned_bytes, UInt64(200))
    var c = StreamPageHandle.invalid()
    var key = StreamPageKey(1, 2)
    assert_true(cache.request_page(key, 50, c) == StreamCacheStatus.budget_exhausted)
    assert_true(cache.unpin(a).is_ok())
    assert_true(cache.request_page(key, 50, c) == StreamCacheStatus.budget_exhausted)
    assert_equal(cache.evictions, UInt64(0))
    assert_true(cache.unpin(a).is_ok())
    assert_true(cache.unpin(a) == StreamCacheStatus.invalid_state)

    assert_true(cache.request_page(key, 100, c) == StreamCacheStatus.pending)
    assert_false(cache.is_valid(a))
    assert_true(cache.page_state(b) == StreamPageState.pinned)
    # The pending page reserves its bytes and cannot be evicted or pinned.
    var d = StreamPageHandle.invalid()
    assert_true(cache.request_page(StreamPageKey(1, 3), 1, d) == StreamCacheStatus.budget_exhausted)
    assert_true(cache.pin(c) == StreamCacheStatus.invalid_state)
    _check_invariants(cache)


def test_slot_exhaustion() raises:
    var cache = PakStreamCache[2](1000)
    var a = _load(cache, 1, 0, 10)
    var b = _load(cache, 1, 1, 10)
    assert_true(cache.pin(a).is_ok() and cache.pin(b).is_ok())
    var c = StreamPageHandle.invalid()
    assert_true(cache.request_page(StreamPageKey(1, 2), 10, c) == StreamCacheStatus.slots_exhausted)
    assert_true(cache.unpin(a).is_ok())
    c = _load(cache, 1, 2, 10)
    assert_equal(c.slot, a.slot)
    _check_invariants(cache)


def test_stale_handles_and_generation_wrap() raises:
    var cache = PakStreamCache[1](100)
    assert_false(cache.is_valid(StreamPageHandle(0, 1)))
    assert_false(cache.is_valid(StreamPageHandle(1, 1)))
    var a = _load(cache, 1, 0, 100)
    var b = _load(cache, 1, 1, 100)
    assert_equal(a.slot, b.slot)
    assert_true(cache.pin(a) == StreamCacheStatus.stale_handle)
    assert_true(cache.unpin(a) == StreamCacheStatus.stale_handle)
    assert_true(cache.complete_page_io(a, 100) == StreamCacheStatus.stale_handle)
    assert_true(cache.fail_page_io(a) == StreamCacheStatus.stale_handle)
    assert_true(cache.page_state(a) == StreamPageState.free)
    assert_true(cache.page_state(b) == StreamPageState.resident)

    cache.pages[0].generation = UInt32.max
    var c = StreamPageHandle.invalid()
    assert_true(cache.request_page(StreamPageKey(1, 2), 100, c) == StreamCacheStatus.slots_exhausted)
    assert_equal(cache.pages[0].generation, UInt32(0))
    assert_false(cache.is_valid(StreamPageHandle.invalid()))
    assert_true(cache.request_page(StreamPageKey(1, 2), 100, c) == StreamCacheStatus.slots_exhausted)
    _check_invariants(cache)


def test_io_queue_and_failures() raises:
    var cache = PakStreamCache[4](400)
    var a = StreamPageHandle.invalid()
    var b = StreamPageHandle.invalid()
    var joined = StreamPageHandle.invalid()
    _ = cache.request_page(StreamPageKey(1, 0), 100, a)
    _ = cache.request_page(StreamPageKey(1, 1), 100, b)
    assert_true(cache.request_page(StreamPageKey(1, 0), 100, joined) == StreamCacheStatus.pending)
    assert_true(joined == a)
    assert_true(cache.complete_page_io(a, 100) == StreamCacheStatus.invalid_state)
    assert_true(cache.pop_io_request().value().handle == a)
    assert_true(cache.pop_io_request().value().handle == b)
    assert_false(Bool(cache.pop_io_request()))

    assert_true(cache.fail_page_io(a).is_ok())
    assert_true(cache.complete_page_io(b, 99) == StreamCacheStatus.truncated)
    assert_true(cache.fail_page_io(b) == StreamCacheStatus.invalid_state)
    assert_true(cache.page_state(a) == StreamPageState.error)
    assert_true(cache.page_state(b) == StreamPageState.error)
    assert_equal(cache.io_failures, UInt64(2))
    assert_equal(cache.resident_bytes + cache.pending_bytes, UInt64(0))

    var retry = _load(cache, 1, 0, 100)
    assert_false(cache.is_valid(a) or retry == a)
    assert_equal(cache.evictions, UInt64(0))
    _check_invariants(cache)


def test_evict_pak() raises:
    var cache = PakStreamCache[8](800)
    var idle = _load(cache, 7, 0, 100)
    var held = _load(cache, 7, 1, 100)
    var other = _load(cache, 8, 0, 100)
    assert_true(cache.pin(held).is_ok())
    var issued = StreamPageHandle.invalid()
    var queued = StreamPageHandle.invalid()
    var other_queued = StreamPageHandle.invalid()
    _ = cache.request_page(StreamPageKey(7, 2), 100, issued)
    _ = cache.pop_io_request()
    _ = cache.request_page(StreamPageKey(7, 3), 100, queued)
    _ = cache.request_page(StreamPageKey(8, 1), 100, other_queued)

    assert_equal(cache.evict_pak(7), 4)
    assert_equal(cache.evict_pak(7), 0)
    assert_false(cache.is_valid(idle) or cache.is_valid(queued))
    assert_true(cache.page_state(held) == StreamPageState.pinned)
    assert_true(cache.page_state(other) == StreamPageState.resident)
    _check_invariants(cache)

    # Reloaded chunks get their own frames while the old ones are in use.
    assert_true(cache.pop_io_request().value().handle == other_queued)
    var new_held = _load(cache, 7, 1, 100)
    var new_issued = _load(cache, 7, 2, 100)
    assert_true(new_held.slot != held.slot and new_issued.slot != issued.slot)
    assert_true(cache.complete_page_io(issued, 100) == StreamCacheStatus.invalidated)
    assert_true(cache.unpin(held).is_ok())
    assert_false(cache.is_valid(held) or cache.is_valid(issued))
    assert_true(cache.is_valid(new_held) and cache.is_valid(new_issued))
    assert_equal(cache.resident_bytes, UInt64(300))
    assert_equal(cache.evictions, UInt64(2))
    _check_invariants(cache)


def test_churn() raises:
    var cache = PakStreamCache[32](4096)
    var pins = List[StreamPageHandle]()
    var in_flight = List[StreamPageHandle]()
    var rng: UInt64 = 0x9E3779B97F4A7C15
    var requests: UInt64 = 0
    var refused = 0
    for _ in range(5000):
        rng ^= rng << 13
        rng ^= rng >> 7
        rng ^= rng << 17
        var op = (rng >> 8) % 100
        var pick = Int((rng >> 20) & 0xFFFF)
        if op < 50:
            var key = StreamPageKey(UInt32(pick % 3), UInt32((rng >> 40) % 24))
            var handle = StreamPageHandle.invalid()
            var status = cache.request_page(key, 64 + (rng >> 48) % 448, handle)
            requests += 1
            if status.is_ok():
                if len(pins) < 12 and pick % 2 == 0:
                    assert_true(cache.pin(handle).is_ok())
                    pins.append(handle)
            elif status != StreamCacheStatus.pending:
                refused += 1
        elif op < 70:
            var request = cache.pop_io_request()
            if request:
                in_flight.append(request.value().handle)
        elif op < 88:
            if len(in_flight) > 0:
                var handle = in_flight.pop(pick % len(in_flight))
                var size = cache.pages[Int(handle.slot)].byte_size
                var status = cache.fail_page_io(handle) if pick % 8 == 0 else cache.complete_page_io(handle, size)
                assert_true(status.is_ok() or status == StreamCacheStatus.invalidated)
        elif op < 99:
            if len(pins) > 0:
                assert_true(cache.unpin(pins.pop(pick % len(pins))).is_ok())
        else:
            _ = cache.evict_pak(UInt32(pick % 3))
        _check_invariants(cache)
        for i in range(len(pins)):
            assert_true(cache.page_state(pins[i]) == StreamPageState.pinned)
        for i in range(len(in_flight)):
            assert_true(cache.page_state(in_flight[i]) == StreamPageState.pending_io)
    assert_equal(cache.hits + cache.misses, requests)
    assert_true(cache.hits > 0 and cache.evictions > 0 and cache.io_failures > 0 and refused > 0)



def test_pin_count_saturation_and_detached_failures() raises:
    var cache = PakStreamCache[4](400)
    var h = _load(cache, 1, 0, 100)
    assert_true(cache.pin(h).is_ok())
    cache.pages[Int(h.slot)].pin_count = UInt32.max - 1
    assert_true(cache.pin(h).is_ok())
    assert_equal(cache.pages[Int(h.slot)].pin_count, UInt32.max)
    assert_true(cache.pin(h) == StreamCacheStatus.invalid_state)
    assert_equal(cache.pages[Int(h.slot)].pin_count, UInt32.max)
    assert_true(cache.page_state(h) == StreamPageState.pinned)
    _check_invariants(cache)
    assert_true(cache.unpin(h).is_ok())
    assert_equal(cache.pages[Int(h.slot)].pin_count, UInt32.max - 1)
    assert_true(cache.pin(h).is_ok())
    _check_invariants(cache)

    var c2 = PakStreamCache[4](400)
    var a = StreamPageHandle.invalid()
    var b = StreamPageHandle.invalid()
    assert_true(c2.request_page(StreamPageKey(2, 0), 100, a) == StreamCacheStatus.pending)
    assert_true(c2.request_page(StreamPageKey(2, 1), 100, b) == StreamCacheStatus.pending)
    assert_true(c2.pop_io_request().value().handle == a)
    assert_true(c2.pop_io_request().value().handle == b)
    assert_equal(c2.evict_pak(2), 2)
    assert_true(c2.fail_page_io(a) == StreamCacheStatus.invalidated)
    assert_equal(c2.io_failures, UInt64(1))
    assert_true(c2.complete_page_io(b, 99) == StreamCacheStatus.invalidated)
    assert_equal(c2.io_failures, UInt64(2))
    assert_equal(c2.pending_bytes, UInt64(0))
    _check_invariants(c2)


def test_error_pages_generation_wrap_and_oversized_retry() raises:
    var cache = PakStreamCache[4](400)
    var handles = List[StreamPageHandle]()
    for i in range(4):
        cache.pages[i].generation = UInt32.max
        var h = StreamPageHandle.invalid()
        assert_true(cache.request_page(StreamPageKey(9, UInt32(i)), 100, h) == StreamCacheStatus.pending)
        assert_true(cache.pop_io_request().value().handle == h)
        assert_true(cache.fail_page_io(h).is_ok())
        assert_true(cache.page_state(h) == StreamPageState.error)
        handles.append(h)
    _check_invariants(cache)

    var out = StreamPageHandle.invalid()
    assert_true(cache.request_page(StreamPageKey(9, 10), 401, out) == StreamCacheStatus.budget_exhausted)
    for i in range(4):
        assert_true(cache.page_state(handles[i]) == StreamPageState.error)
    assert_true(cache.request_page(StreamPageKey(9, 10), 100, out) == StreamCacheStatus.slots_exhausted)
    assert_true(cache.request_page(StreamPageKey(9, 11), 100, out) == StreamCacheStatus.slots_exhausted)
    assert_equal(cache.pending_bytes + cache.resident_bytes, UInt64(0))
    for i in range(4):
        assert_equal(cache.pages[i].generation, UInt32(0))
        assert_false(cache.is_valid(handles[i]))
    _check_invariants(cache)

    # Three slots wrap and retire, leaving the fourth slot usable for the retry.
    var mixed = PakStreamCache[4](400)
    for i in range(4):
        mixed.pages[i].generation = UInt32.max if i < 3 else UInt32.max - 1
        var h = StreamPageHandle.invalid()
        assert_true(mixed.request_page(StreamPageKey(3, UInt32(i)), 100, h) == StreamCacheStatus.pending)
        _ = mixed.pop_io_request()
        assert_true(mixed.fail_page_io(h).is_ok())
    assert_true(mixed.request_page(StreamPageKey(3, 9), 401, out) == StreamCacheStatus.budget_exhausted)
    assert_true(mixed.request_page(StreamPageKey(3, 9), 100, out) == StreamCacheStatus.pending)
    assert_equal(out.slot, UInt32(3))
    assert_equal(out.generation, UInt32.max)
    assert_true(mixed.pop_io_request().value().handle == out)
    assert_true(mixed.complete_page_io(out, 100).is_ok())
    _check_invariants(mixed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
