"""Standalone isolated test suite for `malphas_tween` (depends only on `math`)."""

from std.math import inf, isfinite, nan
from std.memory import bitcast
from std.testing import assert_almost_equal, assert_equal, assert_false, assert_true, TestSuite
from math import TileF32
from tween import REPEAT_FOREVER, Ease, Spring, SpringFloat, TweenDesc, TweenHandle, TweenPool, ease, ease_tile

comptime NAN: Float32 = nan[DType.float32]()
comptime INF: Float32 = inf[DType.float32]()
comptime FAMILIES: Int = 9


def _mix(h: UInt64, v: Float32) -> UInt64:
    return (h ^ UInt64(bitcast[DType.uint32](v))) * 0x100000001B3


def _curve(i: Int) -> Ease:
    """Every curve in turn: 0 is linear, then in, out and in-out of each family."""
    var k = i % 25
    return Ease.LINEAR if k == 0 else Ease(UInt8((k + 2) // 3), UInt8((k + 2) % 3))


def test_ease_endpoints_and_bad_times() raises:
    for i in range(25):
        var curve = _curve(i)
        for t in [Float32(0.0), -0.0, -1e-30, -3.0, -INF, NAN]:
            assert_equal(ease(curve, t), 0.0)
        for t in [Float32(1.0), 1.0000001, 7.0, INF]:
            assert_equal(ease(curve, t), 1.0)
        var overshoots = curve.code // 4 >= 6
        var last = Float32(0.0)
        for k in range(1, 1001):
            var y = ease(curve, Float32(k) / 1000.0)
            assert_true(abs(y - last) < 0.06)
            assert_true(overshoots or y >= last)
            last = y


def test_ease_matches_reference() raises:
    # in(0.3), out(0.3), in_out(0.3), in_out(0.8) in Float64 from the usual closed forms.
    var expected: List[List[Float32]] = [
        [0.09, 0.51, 0.18, 0.92],
        [0.027, 0.657, 0.108, 0.968],
        [0.0081, 0.7599, 0.0648, 0.9872],
        [0.108993476, 0.4539905, 0.206107374, 0.904508497],
        [0.00684261975, 0.875855327, 0.0307917889, 0.992668622],
        [-0.08019954, 0.90713226, -0.078833484, 1.09255566],
        [-0.00390625, 0.875, 0.0239388888, 1.00390625],
        [0.069375, 0.680625, 0.045, 0.88625],
    ]
    for f in range(1, FAMILIES):
        ref row = expected[f - 1]
        assert_almost_equal(ease(Ease(UInt8(f), 0), 0.3), row[0], atol=1e-6)
        assert_almost_equal(ease(Ease(UInt8(f), 1), 0.3), row[1], atol=1e-6)
        assert_almost_equal(ease(Ease(UInt8(f), 2), 0.3), row[2], atol=1e-6)
        assert_almost_equal(ease(Ease(UInt8(f), 2), 0.8), row[3], atol=1e-6)


def test_spring_matches_reference() raises:
    # Value and velocity 0.05 s and 0.4 s after (1, -4) at 1.5 Hz.
    var ratios: List[Float32] = [0.0, 0.2, 1.0, 3.0]
    var expected: List[List[Float32]] = [
        [0.698326972, -7.84278575, -0.559553185, 8.77581347],
        [0.721906427, -6.82780303, -0.344050862, 3.77461476],
        [0.793543466, -4.09267032, 0.0730794836, -0.563694474],
        [0.88397275, -1.58227541, 0.500303456, -0.809008827],
    ]
    for i in range(4):
        for k in range(2):
            var s = SpringFloat(1.0, -4.0)
            s.advance(0.0, Spring(1.5, ratios[i]).step(Float32(0.05) if k == 0 else Float32(0.4)))
            assert_almost_equal(s.value, expected[i][2 * k], atol=2e-6)
            assert_almost_equal(s.velocity, expected[i][2 * k + 1], atol=2e-5)
    # The three regimes meet at a ratio of 1.
    for z in [Float32(0.9999), 0.99999994, 1.0000001, 1.0001]:
        var s = SpringFloat(1.0, -4.0)
        s.advance(0.0, Spring(1.5, z).step(0.4))
        assert_almost_equal(s.value, 0.0730794836, atol=1e-4)


def test_spring_is_stable_at_any_step() raises:
    for hz in [Float32(0.1), 3.0, 60.0, 1000.0]:
        for z in [Float32(0.05), 0.5, 0.9999, 1.0, 1.0001, 4.0, 1000.0]:
            for dt in [Float32(0.001), 0.01, 0.0166, 0.1, 0.5, 1.0, 1e5, 3e38]:
                var spring = Spring(hz, z)
                var step = spring.step(dt)
                var s = SpringFloat(1.0, 0.0)
                for _ in range(200):
                    s.advance(0.0, step)
                    # Energy, in units of the starting energy.
                    var rate = s.velocity / spring.omega
                    assert_true(s.value * s.value + rate * rate <= 1.00001)
                    assert_true(z < 1.0 or s.value >= 0.0)


def test_critical_spring_never_overshoots() raises:
    for hz in [Float32(0.5), 2.0, 12.0]:
        for dt in [Float32(0.001), 0.004, 0.0166, 0.05, 0.25, 1.0]:
            var step = Spring(hz).step(dt)
            var up = SpringFloat(0.3)
            var down = SpringFloat(900.0)
            for _ in range(20000):
                up.advance(10.0, step)
                down.advance(-7.3, step)
                assert_true(up.value <= 10.0 and down.value >= -7.3)
            # Each step must move the value by half an ulp, 4.8e-7 here.
            var stall = Float32(1e-6) + Float32(5e-7) / (Spring(hz).omega * dt)
            assert_almost_equal(up.value, 10.0, atol=Float64(stall), rtol=0.0)
            assert_almost_equal(down.value, -7.3, atol=Float64(stall), rtol=0.0)


def test_spring_rejects_bad_input() raises:
    for dt in [NAN, -1.0, 0.0, -INF]:
        var s = SpringFloat(2.0, 3.0)
        s.advance(5.0, Spring(2.0, 0.3).step(dt))
        assert_equal(s.value, 2.0)
        assert_equal(s.velocity, 3.0)
    var s = SpringFloat(1.0)
    s.advance(0.0, Spring(NAN, INF).step(INF))
    assert_true(isfinite(s.value) and isfinite(s.velocity))


def test_spring_does_not_depend_on_the_step() raises:
    for z in [Float32(0.25), 1.0, 2.5]:
        var spring = Spring(1.2, z)
        var fine = spring.step(0.001)
        var many = SpringFloat(-2.0, 4.0)
        var once = many
        for _ in range(500):
            many.advance(5.0, fine)
        once.advance(5.0, spring.step(0.5))
        assert_almost_equal(many.value, once.value, atol=2e-4)
        assert_almost_equal(many.velocity, once.velocity, atol=2e-3)


def test_pool_handles() raises:
    var pool = TweenPool[8]()
    var first = pool.play(TweenDesc(1.0, 3.0, 1.0))
    var second = pool.play(TweenDesc(0.0, 1.0, 1.0))
    assert_equal(pool.value(first).value(), 1.0)
    assert_true(pool.cancel(first))
    assert_false(pool.cancel(first) or Bool(pool.value(first)))
    var reused = pool.play(TweenDesc(5.0, 6.0, 1.0))
    assert_equal(reused._slot, first._slot)
    assert_true(reused != first and pool.is_alive(reused) and not pool.is_alive(first))
    for _ in range(6):
        assert_true(pool.play(TweenDesc(0.0, 1.0, 1.0)).is_valid())
    assert_false(pool.play(TweenDesc(0.0, 1.0, 1.0)).is_valid())
    assert_equal(len(pool), 8)
    assert_false(pool.is_alive(TweenHandle.INVALID) or pool.is_alive(TweenHandle(99, 1)))
    assert_true(pool.cancel(second) and not Bool(pool.pop_event()))
    var bad = [
        TweenDesc(NAN, 1.0, 1.0),
        TweenDesc(0.0, INF, 1.0),
        TweenDesc(0.0, 1.0, NAN),
        TweenDesc(0.0, 1.0, -1.0),
        TweenDesc(0.0, 1.0, 1.0, delay_s=INF),
        TweenDesc(0.0, 1.0, 1.0, repeat_count=-2),
    ]
    for desc in bad:
        assert_false(pool.play(desc).is_valid())
    assert_equal(len(pool), 7)


def test_pool_reuses_a_low_slot_under_a_high_one() raises:
    var pool = TweenPool[16]()
    var low = pool.play(TweenDesc(0.0, 1.0, 1.0))
    var high = low
    for _ in range(8):
        high = pool.play(TweenDesc(0.0, 1.0, 1.0))
    assert_true(pool.cancel(low) and pool.play(TweenDesc(0.0, 1.0, 1.0)).is_valid())
    pool.tick(0.5)
    assert_equal(pool.value(high).value(), 0.5)


def test_pool_delay_and_events() raises:
    var pool = TweenPool[8]()
    var door = pool.play(TweenDesc(2.0, 4.0, 1.0, delay_s=0.5, tag=7))
    pool.tick(0.25)
    assert_equal(pool.value(door).value(), 2.0)
    pool.tick(0.5)
    assert_equal(pool.value(door).value(), 2.5)
    for dt in [NAN, -1.0, 0.0]:
        pool.tick(dt)
    pool.tick(0.5)
    assert_equal(pool.value(door).value(), 3.5)
    pool.tick(0.25)
    assert_false(pool.is_alive(door))
    var event = pool.pop_event().value()
    assert_true(event.handle == door)
    assert_equal(event.tag, 7)
    assert_equal(event.value, 4.0)
    assert_false(Bool(pool.pop_event()))
    # An unread ring keeps the newest events.
    for i in range(10):
        _ = pool.play(TweenDesc(0.0, 1.0, 0.0, tag=UInt32(i)))
        pool.tick(0.1)
    assert_equal(pool.dropped_events, 2)
    assert_equal(pool.pop_event().value().tag, 2)


def test_pool_repeat_and_ping_pong() raises:
    # Value after 2.25 plays, and the value the tween ends on.
    var cases = [
        (TweenDesc(0.0, 8.0, 1.0, repeat_count=3), Float32(2.0), Float32(8.0)),
        (TweenDesc(0.0, 8.0, 1.0, repeat_count=3, ping_pong=True), Float32(2.0), Float32(0.0)),
        (TweenDesc(0.0, 8.0, 1.0, repeat_count=2, ping_pong=True), Float32(2.0), Float32(8.0)),
    ]
    for row in cases:
        # One step, or many: both cross the same plays.
        for steps in [1, 9]:
            var pool = TweenPool[8]()
            var h = pool.play(row[0])
            for _ in range(steps):
                pool.tick(2.25 / Float32(steps))
            assert_equal(pool.value(h).value(), row[1])
            pool.tick(100.0)
            assert_equal(pool.pop_event().value().value, row[2])
            assert_equal(len(pool), 0)
            # The slot forgets the direction of its last tween.
            h = pool.play(TweenDesc(0.0, 8.0, 1.0))
            pool.tick(0.25)
            assert_equal(pool.value(h).value(), 2.0)
    var pool = TweenPool[8]()
    var lamp = pool.play(TweenDesc(0.0, 8.0, 1.0, repeat_count=REPEAT_FOREVER, ping_pong=True))
    pool.tick(3.25)
    assert_equal(pool.value(lamp).value(), 6.0)
    pool.tick(3e38)
    assert_true(pool.is_alive(lamp))


def test_batch_checksum() raises:
    comptime COUNT = 8192
    var pool = TweenPool[COUNT]()
    var handles = List[TweenHandle](capacity=COUNT)
    for i in range(COUNT):
        var x = Float32(i)
        handles.append(pool.play(TweenDesc(
            x / 64.0, -x / 32.0, 0.1 + Float32(i % 97) / 64.0, ease=_curve(i), delay_s=Float32(i % 5) / 16.0,
            repeat_count=i % 4, ping_pong=i % 3 == 0, tag=UInt32(i),
        )))
    var springs = Array[SpringFloat, COUNT](fill=SpringFloat(0.0, 1.5))
    var hash: UInt64 = 0xCBF29CE484222325
    for frame in range(120):
        pool.tick(1.0 / 60.0)
        while True:
            var event = pool.pop_event()
            if not event:
                break
            hash = _mix(hash ^ UInt64(event.value().tag), event.value().value)
        var step = Spring(2.0, 0.4 * Float32(frame % 4)).step(1.0 / 60.0)
        for i in range(COUNT):
            var target = pool.value(handles[i]).or_else(-1.0)
            springs[i].advance(target, step)
            hash = _mix(_mix(_mix(hash, target), springs[i].value), springs[i].velocity)
    # Lanes that share a tile do not affect each other.
    for i in range(200):
        var codes = SIMD[DType.uint8, 8](0)
        var t = TileF32(0.0)
        for lane in range(8):
            codes[lane] = _curve(i + 3 * lane).code
            t[lane] = Float32((i * 37 + lane * 11) % 200) / 200.0
        var y = ease_tile(codes, t)
        for lane in range(8):
            assert_equal(y[lane], ease(_curve(i + 3 * lane), t[lane]))
    # The same value at -O0 and -O3.
    assert_equal(hash, 11545010606610295618)


def test_repeat_precision_spring_limits_and_ease_code() raises:
    var pool = TweenPool[8]()
    assert_false(pool.play(TweenDesc(0.0, 1.0, 1.0, repeat_count=16777216)).is_valid())
    assert_false(pool.play(TweenDesc(0.0, 1.0, 1.0, repeat_count=16777217)).is_valid())
    var max_ok = pool.play(TweenDesc(0.0, 1.0, 1.0, repeat_count=16777215))
    assert_true(max_ok.is_valid())
    pool.tick(1.0)
    assert_equal(pool._tiles[Int(max_ok._slot) // 8].plays_left[Int(max_ok._slot) % 8], Float32(16777215.0))

    var s1 = Spring(1000.0, 0.0).step(Float32(1.0e6))
    var s2 = Spring(1000.0, 1000.0).step(Float32(1.0e-6))
    for v in [
        s1.offset_from_offset, s1.offset_from_velocity, s1.velocity_from_offset, s1.velocity_from_velocity,
        s2.offset_from_offset, s2.offset_from_velocity, s2.velocity_from_offset, s2.velocity_from_velocity,
    ]:
        assert_true(isfinite(v))

    var ey = ease_tile(SIMD[DType.uint8, 8](0xFF), TileF32(0.5))
    for lane in range(8):
        assert_equal(ey[lane], Float32(0.5))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
