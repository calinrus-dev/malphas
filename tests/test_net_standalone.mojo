"""Standalone isolated test suite for malphas_net (depends only on math)."""

from math import Quat, Vec3f
from net import (
    PACKED_QUAT_IDENTITY, BitReader, BitWriter, ChecksumResult, InputResult, InterestArea, NetEntityState, NetStatus,
    RollbackSession, decode_snapshot, encode_snapshot, pack_quat, read_snapshot_header, select_relevant,
    snapshot_checksum, unpack_quat,
)
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from std.time import monotonic


@fieldwise_init
struct Rng:
    var state: UInt64

    def below(mut self, n: Int) -> Int:
        self.state = self.state * 6364136223846793005 + 1442695040888963407
        return Int((self.state >> 33) % UInt64(n))

    def signed(mut self, extent: Float32) -> Float32:
        return Float32(self.below(1 << 20) - (1 << 19)) * extent / Float32(1 << 19)

    def quat(mut self) -> Quat:
        return Quat(self.signed(1.0), self.signed(1.0), self.signed(1.0), self.signed(1.0))

    def entity(mut self, id: Int) -> NetEntityState:
        var position = Vec3f(self.signed(200.0), self.signed(20.0), self.signed(200.0))
        return NetEntityState.quantize(UInt32(id), position, self.quat(), Vec3f(self.signed(9.0), 0.0, 1.0), 100)

    def step_world(mut self, states: List[NetEntityState]) -> List[NetEntityState]:
        """Moves one entity in ten, replaces the id 30 with the id 31 and drops the last entity."""
        var result = states.copy()
        for i in range(0, len(result), 10):
            result[i].fields[0] += Int32(self.below(400) - 200)
            result[i].fields[4] += Int32(self.below(40) - 20)
        result[10] = self.entity(31)
        _ = result.pop()
        return result^


def test_bitstream_bounds() raises:
    var buf = Array[UInt8, 68](fill=0xFF)
    var w = BitWriter(Span(buf))
    comptime for count in range(1, 33):  # 528 bits, at every alignment
        w.write_bits[count](0xA5C3F017 ^ UInt32(count))
    assert_true(w.finish() == 66 and buf[66] == 0xFF)
    w.write_bits[17](0)
    w.write_bits[1](1)  # It would fit, but the error sticks.
    assert_true(w.status == NetStatus.overflow and w.bit_count == 528 and buf[66] == 0xFF)
    assert_equal(w.finish(), 0)
    var r = BitReader(Span(buf)[:66])
    comptime for count in range(1, 33):
        assert_equal(r.read_bits[count](), (0xA5C3F017 ^ UInt32(count)) & (UInt32(0xFFFFFFFF) >> UInt32(32 - count)))
    assert_true(r.status == NetStatus.ok)
    for value in [Int32(0), 1, -1, 63, -64, 64, 8191, -8192, Int32.max, Int32.min]:
        w = BitWriter(Span(buf))
        w.write_varint(value)
        var size = w.finish()
        r = BitReader(Span(buf)[:size])
        assert_equal(r.read_varint(), value)
        r = BitReader(Span(buf)[: size - 1])
        assert_equal(r.read_varint(), 0)
        assert_true(r.status == NetStatus.truncated)
    # A padded zero, 33 bits and a sixth group.
    for bad in [[UInt8(0x80), 0, 0, 0, 0], [UInt8(255), 255, 255, 255, 0x1F], [UInt8(255), 255, 255, 255, 0x80]]:
        var hostile = BitReader(Span(bad))
        assert_equal(hostile.read_varuint(), 0)
        assert_true(hostile.status == NetStatus.malformed)


def test_quantized_floats_and_quaternions() raises:
    var rng = Rng(7)
    var buf = Array[UInt8, 10](fill=0)
    var digest = UInt64(0)
    for _ in range(20000):
        var v = Vec3f(rng.signed(50.0), rng.signed(50.0), rng.signed(50.0))
        var q = rng.quat()
        var w = BitWriter(Span(buf))
        w.write_vec3[16, -50.0, 50.0](v)
        w.write_quat(q)
        assert_equal(w.finish(), 10)
        for byte in buf:
            digest = (digest ^ UInt64(byte)) * 0x100000001B3
        var r = BitReader(Span(buf))
        var error = r.read_vec3[16, -50.0, 50.0]() - v
        assert_true(max(abs(error.x), abs(error.y), abs(error.z)) < 0.000768)  # Half of 100 / 65535, and rounding
        assert_true(abs(r.read_quat().dot(q.normalized())) > 0.999997)  # 0.28 degrees
        var any = unpack_quat(UInt32(rng.below(1 << 31)) * 2 + 1)
        assert_true(not any or abs(any.value().dot(any.value()) - 1.0) < 1e-6)
    assert_equal(digest, 3698490153262715134)  # The same bits at -O0 and -O3
    var nan = Float32(0.0) / Float32(0.0)
    for q in [Quat.identity(), Quat(0.0, 0.0, 0.0, -2.0), Quat(0.0, 0.0, 0.0, 0.0), Quat(nan, 0.0, 0.0, 1.0)]:
        assert_equal(pack_quat(q), PACKED_QUAT_IDENTITY)
    assert_equal(unpack_quat(PACKED_QUAT_IDENTITY).value().w, 1.0)
    var w = BitWriter(Span(buf))
    w.write_vec3[8, -1.0, 1.0](Vec3f(nan, -9.0, 9.0))
    assert_true(buf[0] == 0 and buf[1] == 0 and buf[2] == 255)


def test_snapshot_delta_and_hostile_packets() raises:
    var rng = Rng(11)
    var before = [rng.entity(i * 3) for i in range(256)]
    var after = rng.step_world(before)
    var buf = Array[UInt8, 8192](fill=0)
    var out = List[NetEntityState](length=257, fill=before[0])
    var sizes = [0, 0]
    for delta in range(2):
        var baseline = Span(before)[: len(before) * delta]
        var ns = [0, 0]
        for _ in range(2000):
            var start = monotonic()
            var w = BitWriter(Span(buf))
            encode_snapshot(w, 9, UInt32(9 - delta * 5), baseline, after)
            sizes[delta] = w.finish()
            ns[0] += Int(monotonic() - start)
            start = monotonic()
            var r = BitReader(Span(buf)[: sizes[delta]])
            assert_equal(read_snapshot_header(r)[1], UInt32(9 - delta * 5))
            assert_equal(decode_snapshot(r, baseline, Span(out)).value(), len(after))
            ns[1] += Int(monotonic() - start)
        assert_equal(snapshot_checksum(Span(out)[: len(after)]), 17205581915230289223)
        print("  256 entities:", sizes[delta], "B, encode", ns[0] // 2000, "ns, decode", ns[1] // 2000, "ns")
    assert_true(sizes[1] * 30 < sizes[0])
    for cut in range(sizes[1] + 1):  # Every truncation, and then a destination without room
        var r = BitReader(Span(buf)[:cut])
        _ = read_snapshot_header(r)
        assert_false(decode_snapshot(r, before, Span(out)[: len(after) - cut // sizes[1]]))
        assert_true(r.status == (NetStatus.truncated if cut < sizes[1] else NetStatus.overflow))
    var rejected = 0
    for _ in range(4000):
        var packet = buf.copy()
        for _ in range(1 + rng.below(3)):
            packet[rng.below(sizes[1])] ^= UInt8(1 << rng.below(8))
        var r = BitReader(Span(packet)[: sizes[1]])
        _ = read_snapshot_header(r)
        var count = decode_snapshot(r, before, Span(out))
        rejected += Int(not count)
        for i in range(1, count.or_else(0)):
            assert_true(out[i - 1].id < out[i].id and out[i].rotation().w <= 1.0)
    assert_true(0 < rejected and rejected < 4000)


def test_interest_area() raises:
    var rng = Rng(5)
    var states = [rng.entity(i) for i in range(256)]
    var near = states.copy()
    var area = InterestArea.around(Vec3f(-3.0, 1.0, 40.0), 16.0, 64.0)  # The cell from (-16, 0, 32) to (0, 16, 48)
    var count = select_relevant(area, states, Span(near))
    var expected = 0
    for state in states:
        var p = state.position()
        var gap = Vec3f(max(-16.0 - p.x, p.x, 0.0), max(-p.y, p.y - 16.0, 0.0), max(32.0 - p.z, p.z - 48.0, 0.0))
        if gap.length_sq() <= 64.0 * 64.0:
            assert_true(near[expected] == state)
            expected += 1
    assert_true(count == expected and 0 < count and count < 128)
    for corner in [Int32.min, Int32.max]:
        assert_false(area.contains(NetEntityState(SIMD[DType.int32, 8](corner), 0)))


def test_session_edges() raises:
    var s = RollbackSession[UInt32, 2, 8]()
    assert_true(s.add_input(2, 0, 1) == InputResult.unknown_player)
    assert_true(s.add_input(1, 8, 1) == InputResult.too_far_ahead)
    for frame in range(8):
        assert_true(s.add_input(0, frame, 5) == InputResult.accepted)
        assert_equal(s.begin_frame().value()[1], 0)
        s.end_frame(UInt64(frame))
    assert_false(s.begin_frame())  # Frame 0 still needs its slot.
    for early in [(6, UInt32(9)), (0, UInt32(0)), (3, UInt32(7))]:  # Frame 0 as predicted
        assert_true(s.add_input(1, early[0], early[1]) == InputResult.accepted)
    assert_true(s.add_input(1, 3, 7) == InputResult.duplicate)
    assert_true(s.add_input(1, 3, 8) == InputResult.conflict)
    assert_equal(s.confirmed_frame(), 0)
    assert_true(s.compare_checksum(0, 0) == ChecksumResult.equal)
    assert_true(s.compare_checksum(0, 1) == ChecksumResult.desync)
    assert_true(s.compare_checksum(1, 1) == ChecksumResult.not_confirmed)
    assert_equal(s.take_rollback(), 5)
    assert_true(s.current_frame == 3 and s.take_rollback() == 0)
    for expected in [UInt32(7), 7, 7, 9, 9]:
        assert_equal(s.begin_frame().value()[1], expected)
        s.end_frame(0)


def input_of(player: Int, frame: Int) -> UInt32:
    """Holds each input for 5 frames, so that some predictions are right."""
    return UInt32(frame // 5 * 2 + player) * 0x9E3779B1


def step(state: UInt64, a: UInt32, b: UInt32) -> UInt64:
    return ((state ^ UInt64(a)) * 0x100000001B3 + UInt64(b)) * 0x9E3779B97F4A7C15


def test_peers_converge_over_a_lossy_link() raises:
    var rng = Rng(3)
    var reference = List[UInt64](length=3001, fill=0)
    for f in range(3000):
        reference[f + 1] = step(reference[f], input_of(0, f), input_of(1, f))
    var peers = [RollbackSession[UInt32, 2, 16](), RollbackSession[UInt32, 2, 16]()]
    var saved = [Array[UInt64, 16](fill=0), Array[UInt64, 16](fill=0)]
    var state = [UInt64(0), 0]
    var acked = [-1, -1]
    var replayed = 0
    var stalls = 0
    var link = List[Tuple[Int, Int, Array[UInt8, 80]]]()  # Arrival tick, receiver, packet
    for now in range(6000):
        var me = now & 1
        for i in reversed(range(len(link))):
            if link[i][0] > now or link[i][1] != me:
                continue
            var packet = link.pop(i)
            var r = BitReader(Span(packet[2]))
            acked[me] = max(acked[me], Int(r.read_varint()))
            var first = Int(r.read_varuint())
            for k in range(Int(r.read_bits[5]())):
                _ = peers[me].add_input(1 - me, first + k, r.read_bits[32]())
        var replay_count = peers[me].take_rollback()
        if replay_count > 0:
            state[me] = saved[me][peers[me].current_frame & 15]
            replayed += replay_count
        for _ in range(replay_count + 1):
            var frame = peers[me].current_frame
            _ = peers[me].add_input(me, frame, input_of(me, frame))
            var inputs = peers[me].begin_frame()
            if not inputs:
                stalls += 1
                break
            saved[me][frame & 15] = state[me]
            state[me] = step(state[me], inputs.value()[0], inputs.value()[1])
            peers[me].end_frame(state[me])
        var confirmed = peers[me].confirmed_frame()
        if confirmed >= 0:
            assert_true(peers[me].compare_checksum(confirmed, reference[confirmed + 1]) == ChecksumResult.equal)
        var packet = Array[UInt8, 80](fill=0)  # Every input that the other peer did not acknowledge
        var w = BitWriter(Span(packet))
        w.write_varint(Int32(peers[me].received_through(1 - me)))
        w.write_varuint(UInt32(acked[me] + 1))
        var count = min(peers[me].received_through(me) - acked[me], 16)
        w.write_bits[5](UInt32(count))
        for k in range(count):
            w.write_bits[32](input_of(me, acked[me] + 1 + k))
        assert_true(w.finish() > 0)
        if rng.below(100) >= 30 and now % 1000 > 80:  # 30% loss, and an outage every 500 frames
            link.append((now + 1 + rng.below(16), 1 - me, packet^))
    print("  confirmed", peers[0].confirmed_frame(), "replayed", replayed, "stalls", stalls)
    assert_true(min(peers[0].confirmed_frame(), peers[1].confirmed_frame()) > 2000 and replayed > 1000 and stalls > 0)



def test_adversarial_packets_interest_and_session_bounds() raises:
    # Tiny cell_size (< 1/1024) and negative radius must not divide by zero or accept entities.
    var tiny = InterestArea.around(Vec3f(0.0, 0.0, 0.0), Float32(0.0001), Float32(-5.0))
    assert_true(tiny.cell_size == 1 and tiny.radius == 0)
    var zero_ent = NetEntityState(SIMD[DType.int32, 8](0, 0, 0, Int32(PACKED_QUAT_IDENTITY), 0, 0, 0, 0), 1)
    assert_true(tiny.contains(zero_ent))
    var far_ent = NetEntityState(SIMD[DType.int32, 8](2, 0, 0, Int32(PACKED_QUAT_IDENTITY), 0, 0, 0, 0), 2)
    assert_false(far_ent.id == 0 or tiny.contains(far_ent))

    # Padded varuint and 33-bit varuint.
    var padded = [UInt8(0x80), 0x00]
    var r_pad = BitReader(Span(padded))
    assert_equal(r_pad.read_varuint(), UInt32(0))
    assert_true(r_pad.status == NetStatus.malformed)
    var wide33 = [UInt8(0x80), 0x80, 0x80, 0x80, 0x10]
    var r_33 = BitReader(Span(wide33))
    assert_equal(r_33.read_varuint(), UInt32(0))
    assert_true(r_33.status == NetStatus.malformed)

    # Hostile snapshot packets: id > 0xFFFFFFFF, remove unknown, known mask 0, invalid quat.
    var base = [zero_ent]
    var dst = List[NetEntityState](length=4, fill=zero_ent)
    var buf = Array[UInt8, 64](fill=0)

    var w = BitWriter(Span(buf))
    w.write_bool(True); w.write_varuint(0xFFFFFFFF); w.write_bool(False); w.write_bits[8](0)
    w.write_bool(True); w.write_varuint(0); w.write_bool(True)
    var sz = w.finish()
    var r = BitReader(Span(buf)[:sz])
    assert_false(Bool(decode_snapshot(r, Span(base), Span(dst))))
    assert_true(r.status == NetStatus.malformed)

    buf = Array[UInt8, 64](fill=0)
    w = BitWriter(Span(buf))
    w.write_bool(True); w.write_varuint(9); w.write_bool(True)  # Remove unknown id 9
    sz = w.finish()
    r = BitReader(Span(buf)[:sz])
    assert_false(Bool(decode_snapshot(r, Span(base), Span(dst))))
    assert_true(r.status == NetStatus.malformed)

    buf = Array[UInt8, 64](fill=0)
    w = BitWriter(Span(buf))
    w.write_bool(True); w.write_varuint(1); w.write_bool(False); w.write_bits[8](0)  # Known id 1 mask 0
    sz = w.finish()
    r = BitReader(Span(buf)[:sz])
    assert_false(Bool(decode_snapshot(r, Span(base), Span(dst))))
    assert_true(r.status == NetStatus.malformed)

    var bad_quat = UInt32((3 << 30) | (1023 << 20) | (1023 << 10) | 1023)
    assert_false(Bool(unpack_quat(bad_quat)))
    buf = Array[UInt8, 64](fill=0)
    w = BitWriter(Span(buf))
    w.write_bool(True); w.write_varuint(1); w.write_bool(False); w.write_bits[8](1 << 3); w.write_bits[32](bad_quat)
    sz = w.finish()
    r = BitReader(Span(buf)[:sz])
    assert_false(Bool(decode_snapshot(r, Span(base), Span(dst))))
    assert_true(r.status == NetStatus.malformed)

    # id = 0xFFFFFFFF and Int32.min <-> Int32.max delta roundtrip.
    var s_lo = [NetEntityState(SIMD[DType.int32, 8](Int32.min, Int32.max, 0, Int32(PACKED_QUAT_IDENTITY), Int32.max, Int32.min, 0, Int32.min), 0xFFFFFFFF)]
    var s_hi = [NetEntityState(SIMD[DType.int32, 8](Int32.max, Int32.min, 0, Int32(PACKED_QUAT_IDENTITY), Int32.min, Int32.max, 0, Int32.max), 0xFFFFFFFF)]
    buf = Array[UInt8, 64](fill=0)
    w = BitWriter(Span(buf))
    encode_snapshot(w, 2, 1, Span(s_lo), Span(s_hi))
    sz = w.finish()
    assert_true(sz > 0)
    r = BitReader(Span(buf)[:sz])
    _ = read_snapshot_header(r)
    var dec_n = decode_snapshot(r, Span(s_lo), Span(dst)).value()
    assert_equal(dec_n, 1)
    assert_true(dst[0] == s_hi[0])
    assert_true(r.status == NetStatus.ok)

    # Full-capacity begin_frame -> None, old-frame rollback, received_through bounds check.
    var ses = RollbackSession[UInt32, 2, 8]()
    assert_equal(ses.received_through(-1), -1)
    assert_equal(ses.received_through(2), -1)
    for f in range(8):
        assert_true(ses.add_input(0, f, UInt32(f + 1)) == InputResult.accepted)
        assert_true(Bool(ses.begin_frame()))
        ses.end_frame(UInt64(f))
    assert_false(Bool(ses.begin_frame()))
    assert_true(ses.add_input(1, 0, 99) == InputResult.accepted)
    assert_equal(ses.take_rollback(), 8)
    assert_equal(ses.current_frame, 0)
    assert_equal(ses.begin_frame().value()[1], UInt32(99))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
