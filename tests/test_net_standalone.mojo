"""Standalone isolated test suite for malphas_net (depends only on math)."""

from math import Quat, Vec3f
from net import (
    PACKED_QUAT_IDENTITY, BitReader, BitWriter, ChecksumResult, DisconnectReason, FrameNumber, InputResult,
    InterestArea, LinkState, NetEntityState, NetLink, NetStatus, PacketHeader, PacketKind, PacketReceipt, PacketResult,
    PacketSet, RollbackSession, decode_snapshot, encode_snapshot, pack_quat, read_packet_header, read_snapshot_header,
    select_relevant, snapshot_checksum, unpack_quat, write_packet_header,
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
            assert_true(encode_snapshot(w, 9, UInt32(9 - delta * 5), baseline, after) == NetStatus.ok)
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
            assert_true(out[i - 1].net_id < out[i].net_id and out[i].rotation().w <= 1.0)
    assert_true(0 < rejected and rejected < 4000)


def test_encoder_rejects_ids_out_of_order() raises:
    var rng = Rng(23)
    var buf = Array[UInt8, 1024](fill=0)
    var sorted = [rng.entity(id) for id in [2, 5, 9]]
    var broken: List[List[Int]] = [
        [5, 2, 9], [2, 2, 9], [2, 9, 9], [2, 9, 5], [0xFFFFFFFF, 0xFFFFFFFF], [0xFFFFFFFF, 0]
    ]
    for ids in broken:
        var states = [rng.entity(id) for id in ids]
        for baseline_is_wrong in [False, True]:
            var w = BitWriter(Span(buf))
            var status = encode_snapshot(w, 1, 0, states, sorted) if baseline_is_wrong else encode_snapshot(w, 1, 0, sorted, states)
            w.write_bits[32](0)  # A later write does not hide the reason.
            assert_true(status == NetStatus.malformed and w.status == NetStatus.malformed and w.finish() == 0)
    # The ids of entities that did not change count for the order too.
    var w = BitWriter(Span(buf))
    assert_true(encode_snapshot(w, 1, 0, sorted, [sorted[0], sorted[1], sorted[0]]) == NetStatus.malformed)
    assert_equal(NetEntityState(SIMD[DType.int32, 8](0), 1).rotation().w, 1.0)  # Not a packed rotation


def test_frame_numbers_do_not_wrap() raises:
    comptime MAX = FrameNumber.max
    var before = List[NetEntityState]()
    var after = List[NetEntityState]()
    var buf = Array[UInt8, 16](fill=0)
    for frames in [
        [FrameNumber(0), 0], [FrameNumber(1), 0], [MAX, 0], [MAX, MAX],
        [FrameNumber(5), 6], [FrameNumber(0), MAX], [MAX - 1, MAX],
    ]:
        var valid = frames[1] <= frames[0]
        var w = BitWriter(Span(buf))
        var status = encode_snapshot(w, frames[0], frames[1], before, after)
        assert_true(status == (NetStatus.ok if valid else NetStatus.malformed) and Bool(w.finish()) == valid)
        # The same number as an age, which a hostile packet can make larger than the frame.
        w = BitWriter(Span(buf))
        w.write_bits[32](frames[0])
        w.write_varuint(frames[1])
        w.write_bool(False)
        var r = BitReader(Span(buf))
        var header = read_snapshot_header(r)
        assert_true(header[0] == frames[0] and header[1] == (frames[0] - frames[1] if valid else frames[0]))
        assert_equal(Bool(decode_snapshot(r, before, Span(after))), valid)
        assert_true(r.status == (NetStatus.ok if valid else NetStatus.malformed))

    var s = RollbackSession[UInt32, 1, 4]()
    s.current_frame = MAX - 2
    s._received_count[0] = MAX - 2
    for frame in [MAX - 2, MAX - 1]:
        assert_true(s.add_input(0, frame, 1) == InputResult.accepted and Bool(s.begin_frame()))
        s.end_frame(0)
    assert_true(s.add_input(0, MAX, 1) == InputResult.too_far_ahead and not s.begin_frame())
    assert_true(s.confirmed_frame().value() == MAX - 1 and s.compare_checksum(MAX, 0) == ChecksumResult.not_confirmed)


def test_interest_area() raises:
    var rng = Rng(5)
    var states = [rng.entity(i) for i in range(256)]
    var near = states.copy()
    var area = InterestArea.around(Vec3f(-3.0, 1.0, 40.0), 16.0, 64.0)  # The cell from (-16, 0, 32) to (0, 16, 48)
    var count = select_relevant(area, states, Span(near)).value()
    var expected = 0
    for state in states:
        var p = state.position()
        var gap = Vec3f(max(-16.0 - p.x, p.x, 0.0), max(-p.y, p.y - 16.0, 0.0), max(32.0 - p.z, p.z - 48.0, 0.0))
        if gap.length_sq() <= 64.0 * 64.0:
            assert_true(near[expected] == state)
            expected += 1
    assert_true(count == expected and 0 < count and count < 128)
    # An exact fit, and one entity too many, which leaves the element after the span alone.
    var last = near[count - 1]
    assert_equal(select_relevant(area, states, Span(near)[:count]).value(), count)
    near[count - 1] = states[0]
    assert_false(select_relevant(area, states, Span(near)[: count - 1]))
    assert_true(near[count - 1] == states[0] and last != states[0])
    for corner in [Int32.min, Int32.max]:
        assert_false(area.contains(NetEntityState(SIMD[DType.int32, 8](corner), 0)))


def test_session_edges() raises:
    var s = RollbackSession[UInt32, 2, 8]()
    assert_true(s.add_input(2, 0, 1) == InputResult.unknown_player)
    assert_true(s.add_input(1, 8, 1) == InputResult.too_far_ahead)
    assert_true(s.compare_checksum(0, 0) == ChecksumResult.not_confirmed)
    for frame in range(FrameNumber(8)):
        assert_true(s.add_input(0, frame, 5) == InputResult.accepted)
        assert_equal(s.begin_frame().value()[1], 0)
        s.end_frame(UInt64(frame))
    assert_false(s.begin_frame())  # Frame 0 still needs its slot.
    assert_false(s.confirmed_frame())
    for early in [[FrameNumber(6), 9], [FrameNumber(0), 0], [FrameNumber(3), 7]]:  # Frame 0 as predicted
        assert_true(s.add_input(1, early[0], early[1]) == InputResult.accepted)
    assert_true(s.add_input(1, 3, 7) == InputResult.duplicate)
    assert_true(s.add_input(1, 3, 8) == InputResult.conflict)
    assert_equal(s.confirmed_frame().value(), 0)
    assert_true(s.compare_checksum(0, 0) == ChecksumResult.equal)
    assert_true(s.compare_checksum(0, 1) == ChecksumResult.desync)
    assert_true(s.compare_checksum(1, 1) == ChecksumResult.not_confirmed)
    assert_equal(s.take_rollback(), 5)
    assert_true(s.current_frame == 3 and s.take_rollback() == 0)
    for expected in [UInt32(7), 7, 7, 9, 9]:
        assert_equal(s.begin_frame().value()[1], expected)
        s.end_frame(0)


def test_input_that_arrives_during_its_frame_rolls_back() raises:
    var s = RollbackSession[UInt32, 2, 8]()
    for frame in range(FrameNumber(2)):  # The prediction for player 1 holds in frame 0 and fails in frame 1.
        assert_true(s.add_input(0, frame, 5) == InputResult.accepted)
        assert_equal(s.begin_frame().value()[1], 0)
        assert_true(s.add_input(1, frame, frame * 7) == InputResult.accepted)
        assert_equal(s.take_rollback(), 0)  # The frame is not over.
        s.end_frame(UInt64(frame))
        assert_equal(s.confirmed_frame().value(), 0)
    assert_true(s.compare_checksum(1, 1) == ChecksumResult.not_confirmed)
    assert_equal(s.take_rollback(), 1)
    assert_equal(s.begin_frame().value()[1], 7)
    s.end_frame(2)
    assert_true(s.compare_checksum(1, 2) == ChecksumResult.equal and s.take_rollback() == 0)

    # Frame 2 runs on two predictions. A rollback to it drops frame 3 half way, and the other input is then on time.
    assert_true(Bool(s.begin_frame()))
    s.end_frame(0)
    assert_true(Bool(s.begin_frame()) and s.add_input(1, 2, 8) == InputResult.accepted)
    assert_equal(s.take_rollback(), 1)
    assert_true(s.add_input(0, 2, 6) == InputResult.accepted)
    var inputs = s.begin_frame()
    assert_true(inputs.value()[0] == 6 and inputs.value()[1] == 8)
    s.end_frame(0)
    assert_true(s.confirmed_frame().value() == 2 and s.take_rollback() == 0)
    assert_true(s.add_input(1, 1, 99) == InputResult.duplicate)  # Older than the ring, so the values do not count.


def input_of(player: Int, frame: FrameNumber) -> UInt32:
    """Holds each input for 5 frames, so that some predictions are right."""
    return (frame // 5 * 2 + UInt32(player)) * 0x9E3779B1


def frames_through(last: Optional[FrameNumber]) -> FrameNumber:
    """How many frames there are up to `last`, which is also the first one after it."""
    return last.value() + 1 if last else 0


def step(state: UInt64, a: UInt32, b: UInt32) -> UInt64:
    return ((state ^ UInt64(a)) * 0x100000001B3 + UInt64(b)) * 0x9E3779B97F4A7C15


struct Loopback:
    """Link in memory that drops, repeats, delays and reorders packets. Equal seeds give equal runs."""

    var rng: Rng
    var loss: Int  # Percent
    var repeats: Int  # Percent
    var delay: Int  # Longest, in ticks
    var outage: Int  # Ticks without a link in every 600
    var in_flight: List[Tuple[Int, Int, List[UInt8]]]  # Arrival tick, receiver, packet

    def __init__(out self, seed: UInt64, loss: Int, repeats: Int, delay: Int, outage: Int):
        self.rng = Rng(seed)
        self.loss = loss
        self.repeats = repeats
        self.delay = delay
        self.outage = outage
        self.in_flight = List[Tuple[Int, Int, List[UInt8]]]()

    def send(mut self, now: Int, to: Int, packet: List[UInt8]):
        if now % 600 < self.outage or self.rng.below(100) < self.loss:
            return
        for _ in range(1 + Int(self.rng.below(100) < self.repeats)):
            self.in_flight.append((now + 1 + self.rng.below(self.delay), to, packet.copy()))

    def receive(mut self, now: Int, to: Int) -> Optional[List[UInt8]]:
        """The last packet sent among those that have arrived, so packets of one tick come in reverse order."""
        for i in reversed(range(len(self.in_flight))):
            if self.in_flight[i][0] <= now and self.in_flight[i][1] == to:
                return self.in_flight.pop(i)[2].copy()
        return None


comptime PEERS: Int = 3
comptime RING: Int = 16
comptime SLOT: FrameNumber = FrameNumber(RING - 1)


struct Peer(Movable):
    """One machine of a three-player game. It sends every input that some other peer has not acknowledged."""

    var me: Int
    var session: RollbackSession[UInt32, PEERS, RING]
    var saved: Array[UInt64, RING]
    var state: UInt64
    var unacked: Array[FrameNumber, PEERS]  # The first of its inputs that each peer lacks.
    var replayed: Int
    var stalls: Int
    var compared: Int

    def __init__(out self, me: Int):
        self.me = me
        self.session = RollbackSession[UInt32, PEERS, RING]()
        self.saved = Array[UInt64, RING](fill=0)
        self.state = 0
        self.unacked = Array[FrameNumber, PEERS](fill=0)
        self.replayed = 0
        self.stalls = 0
        self.compared = 0

    def receive(mut self, mut link: Loopback, now: Int) raises:
        while True:
            var packet = link.receive(now, self.me)
            if not packet:
                return
            var r = BitReader(Span(packet.value()))
            var sender = Int(r.read_bits[2]())
            self.unacked[sender] = max(self.unacked[sender], r.read_varuint())
            var confirmed = r.read_varuint()
            var checksum = UInt64(r.read_bits[32]()) << 32 | UInt64(r.read_bits[32]())
            var first = r.read_varuint()
            for k in range(r.read_bits[5]()):
                assert_true(self.session.add_input(sender, first + k, r.read_bits[32]()) != InputResult.conflict)
            assert_true(r.status == NetStatus.ok)
            if confirmed > 0:
                var verdict = self.session.compare_checksum(confirmed - 1, checksum)
                assert_true(verdict != ChecksumResult.desync, String("desync in frame ", confirmed - 1))
                self.compared += Int(verdict == ChecksumResult.equal)

    def advance(mut self, mut link: Loopback, now: Int, last_frame: FrameNumber) raises:
        """Replays what was mispredicted and runs one more frame. Packets also come in the middle of a frame."""
        var replay_count = self.session.take_rollback()
        if replay_count > 0:
            self.state = self.saved[Int(self.session.current_frame & SLOT)]
            self.replayed += replay_count
        for i in range(replay_count + 1):
            var frame = self.session.current_frame
            if frame > last_frame:
                return
            _ = self.session.add_input(self.me, frame, input_of(self.me, frame))
            var inputs = self.session.begin_frame()
            if not inputs:
                self.stalls += 1
                return
            self.saved[Int(frame & SLOT)] = self.state
            if i == replay_count:
                self.receive(link, now)
            for p in range(PEERS):
                self.state = step(self.state, inputs.value()[p], UInt32(p))
            self.session.end_frame(self.state)

    def send(self, mut link: Loopback, now: Int) raises:
        for to in range(PEERS):
            if to == self.me:
                continue
            var packet = List[UInt8](length=96, fill=0)
            var w = BitWriter(Span(packet))
            w.write_bits[2](UInt32(self.me))
            w.write_varuint(frames_through(self.session.received_through(to)))
            # The state after the last confirmed frame is the one saved before the next.
            var next = frames_through(self.session.confirmed_frame())
            var checksum = self.state if next == self.session.current_frame else self.saved[Int(next & SLOT)]
            w.write_varuint(next)
            w.write_bits[32](UInt32(checksum >> 32))
            w.write_bits[32](UInt32(checksum & 0xFFFFFFFF))
            var first = self.unacked[to]
            w.write_varuint(first)
            var count = min(frames_through(self.session.received_through(self.me)) - first, UInt32(RING))
            w.write_bits[5](count)
            for k in range(count):
                w.write_bits[32](input_of(self.me, first + k))
            assert_true(w.finish() > 0)
            link.send(now, to, packet)


def test_loopback_peers_converge_without_a_desync() raises:
    comptime LAST: FrameNumber = 1199
    var reference = UInt64(0)
    for frame in range(LAST + 1):
        for p in range(PEERS):
            reference = step(reference, input_of(p, frame), UInt32(p))
    # Percent lost, percent repeated, longest delay and length of the outages of three peers that take turns.
    for c in [(0, 0, 1, 0), (0, 60, 9, 0), (40, 0, 9, 0), (30, 30, 30, 90)]:
        var link = Loopback(17, c[0], c[1], c[2], c[3])
        var peers = [Peer(p) for p in range(PEERS)]
        var now = 0
        while any([peers[p].session.confirmed_frame() != LAST for p in range(PEERS)]):
            ref peer = peers[now % PEERS]
            if now % 2 == 0:  # Otherwise the packets wait for the middle of the frame.
                peer.receive(link, now)
            peer.advance(link, now, LAST)
            peer.send(link, now)
            now += 1
            assert_true(now < 40000, "The peers never confirmed the last frame")
        for p in range(PEERS):
            assert_equal(peers[p].state, reference)
            assert_true(peers[p].replayed > 100 and peers[p].compared > 1000)
            assert_equal(peers[p].stalls > 0, c[3] > 0)  # Only an outage fills the ring.
        print("  link", c[0], c[1], c[2], c[3], "ticks", now, "replayed", peers[2].replayed, "stalls", peers[2].stalls, "compared", peers[2].compared)


def test_adversarial_packets_interest_and_session_bounds() raises:
    # Tiny cell_size (< 1/1024) and negative radius must not divide by zero or accept entities.
    var tiny = InterestArea.around(Vec3f(0.0, 0.0, 0.0), Float32(0.0001), Float32(-5.0))
    assert_true(tiny.cell_size == 1 and tiny.radius == 0)
    var zero_ent = NetEntityState(SIMD[DType.int32, 8](0, 0, 0, Int32(PACKED_QUAT_IDENTITY), 0, 0, 0, 0), 1)
    assert_true(tiny.contains(zero_ent))
    var far_ent = NetEntityState(SIMD[DType.int32, 8](2, 0, 0, Int32(PACKED_QUAT_IDENTITY), 0, 0, 0, 0), 2)
    assert_false(tiny.contains(far_ent))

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
    assert_true(encode_snapshot(w, 2, 1, Span(s_lo), Span(s_hi)) == NetStatus.ok)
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
    for player in range(-1, 3):  # Two that do not exist, and two that have sent nothing.
        assert_false(ses.received_through(player))
    for f in range(FrameNumber(8)):
        assert_true(ses.add_input(0, f, f + 1) == InputResult.accepted)
        assert_true(Bool(ses.begin_frame()))
        ses.end_frame(UInt64(f))
    assert_false(Bool(ses.begin_frame()))
    assert_true(ses.add_input(1, 0, 99) == InputResult.accepted)
    assert_equal(ses.take_rollback(), 8)
    assert_equal(ses.current_frame, 0)
    assert_equal(ses.begin_frame().value()[1], UInt32(99))


def test_packet_header_bits() raises:
    var buf = Array[UInt8, 24](fill=0)
    for kind in [
        PacketKind.connect, PacketKind.connect_ack, PacketKind.input, PacketKind.snapshot, PacketKind.ack,
        PacketKind.ping, PacketKind.pong, PacketKind.disconnect,
    ]:
        for has_ack in [False, True]:
            var header = PacketHeader(kind, 0xDEADBEEF, UInt32.max, None, 0, None)
            if has_ack:
                header.ack = UInt32(0)
                header.ack_bits = 0x80000001
            if kind == PacketKind.disconnect:
                header.reason = DisconnectReason.peer_error
            var size = 21 if has_ack else 13
            for room in range(size + 1):  # Every room that is too small, and then the exact one
                buf[room] = 0xA5
                var w = BitWriter(Span(buf)[:room])
                write_packet_header(w, header)
                assert_true(w.status == (NetStatus.overflow if room < size else NetStatus.ok) and buf[room] == 0xA5)
                assert_equal(w.finish(), 0 if room < size else size)
            for cut in range(size + 1):
                var r = BitReader(Span(buf)[:cut])
                var read = read_packet_header(r)
                assert_true(read == header if cut == size else not read)
                assert_true(r.status == (NetStatus.truncated if cut < size else NetStatus.ok))

    # `buf` holds a `disconnect`. A change of these bytes needs a new protocol tag.
    for i, byte in enumerate([
        UInt8(0x4D), 0x4C, 0x4E, 0x01, 0xF7, 0xEE, 0xDB, 0xEA, 0xFD, 0xFF, 0xFF, 0xFF, 0x1F, 0x00, 0x00, 0x00, 0x20,
        0x00, 0x00, 0x00, 0x90,
    ]):
        assert_equal(buf[i], byte)
    # The tag is in bits 0..31, the kind in 32..35 and the reason in 165..167.
    for bit in range(32):
        var hostile = buf.copy()
        hostile[bit // 8] ^= UInt8(1 << (bit % 8))
        var r = BitReader(Span(hostile))
        assert_true(not read_packet_header(r) and r.status == NetStatus.malformed)
    for code in range(UInt8(16)):
        var hostile = buf.copy()
        hostile[4] = (hostile[4] & 0xF0) | code
        var r = BitReader(Span(hostile))
        assert_equal(Bool(read_packet_header(r)), code < 8)
        hostile = buf.copy()
        hostile[20] = (hostile[20] & 0x1F) | ((code & 7) << 5)
        r = BitReader(Span(hostile))
        assert_equal(Bool(read_packet_header(r)), code & 7 < 5)


def deliver(mut to: NetLink, header: PacketHeader, now_ms: UInt64 = 0) raises -> PacketReceipt:
    """Carries a packet through its bits."""
    var buf = Array[UInt8, 21](fill=0)
    var w = BitWriter(Span(buf))
    write_packet_header(w, header)
    var r = BitReader(Span(buf)[: w.finish()])
    var read = read_packet_header(r).value()
    assert_true(read == header)
    return to.receive(read, now_ms)


def expect(mut to: NetLink, header: PacketHeader, result: PacketResult, state: LinkState, now_ms: UInt64 = 0) raises:
    assert_true(deliver(to, header, now_ms).result == result and to.state == state)


def shake_hands(mut a: NetLink, mut b: NetLink, session: UInt32, now_ms: UInt64 = 0) raises:
    assert_true(a.connect(session, now_ms) and a.control_kind() == PacketKind.connect)
    expect(b, a.next_header(PacketKind.connect), PacketResult.fresh, LinkState.connecting, now_ms)
    assert_true(b.control_kind() == PacketKind.connect_ack)
    expect(a, b.next_header(PacketKind.connect_ack), PacketResult.fresh, LinkState.connected, now_ms)
    expect(b, a.next_header(PacketKind.input), PacketResult.fresh, LinkState.connected, now_ms)
    assert_true(a.session == session and b.session == session and not a.reason and not b.reason)
    assert_true(not a.control_kind() and not b.control_kind())


def test_receive_window_across_the_wrap() raises:
    comptime HALF: Int = 1 << 31
    for base in [UInt32(0), 1000, UInt32.max - 20]:
        var link = NetLink()
        expect(link, PacketHeader(PacketKind.connect, 7, base, None, 0, None), PacketResult.fresh, LinkState.connecting)
        var ack = link.next_header(PacketKind.connect_ack).sequence
        for step in [
            (1, PacketResult.fresh), (1, PacketResult.duplicate), (10, PacketResult.fresh), (5, PacketResult.fresh),
            (5, PacketResult.duplicate), (41, PacketResult.fresh), (9, PacketResult.fresh), (9, PacketResult.duplicate),
            (8, PacketResult.stale), (74, PacketResult.fresh), (41, PacketResult.stale), (42, PacketResult.fresh),
            (138, PacketResult.fresh), (138 + HALF, PacketResult.stale), (137 + HALF, PacketResult.fresh),
            (138, PacketResult.stale),
        ]:
            var header = PacketHeader(PacketKind.input, 7, base + UInt32(step[0]), ack, 0, None)
            expect(link, header, step[1], LinkState.connected)
            if step[0] == 8:  # The link has 41 and, of the 32 before it, 10 and 9.
                var answer = link.next_header(PacketKind.ack)
                assert_true(answer.ack == base + 41 and answer.ack_bits == 0xC0000000)


def test_acknowledgements_are_reported_once_and_only_for_sent_packets() raises:
    for first in [UInt32(0), 500, UInt32.max - 10]:
        var link = NetLink()
        link.sequence = first - 1
        _ = link.next_header(PacketKind.ack)  # Of an earlier session
        assert_true(link.connect(7, 0))
        for _ in range(71):
            _ = link.next_header(PacketKind.connect)
        var peer = UInt32(0)
        # The newest packet and the mask that arrive, and up to three packets to report, or 99. They count from the first
        # one of the session, and the third mask reaches those before it. Packets 7 and 6 lie 63 and 64 behind 70.
        for step in [
            [4, 0b1010, 4, 2, 0], [4, 0b1010, 99, 99, 99], [3, 0xFFFFFFFF, 3, 1, 99], [70, 0b10, 70, 68, 99],
            [7, 0, 7, 99, 99], [6, 0, 99, 99, 99],
        ]:
            var header = PacketHeader(PacketKind.input, 7, peer, first + UInt32(step[0]), UInt32(step[1]), None)
            var receipt = deliver(link, header)
            assert_true(receipt.result == PacketResult.fresh and link.state == LinkState.connected)
            for sent in range(-64, 71):
                var is_new = sent == step[2] or sent == step[3] or sent == step[4]
                assert_equal(first + UInt32(sent) in receipt.acked, is_new)
            peer += 1
        for hostile in [71, 71 + (1 << 31), -1]:  # Two that were never sent, and the last one before the session
            var header = PacketHeader(PacketKind.input, 7, peer, first + UInt32(hostile), 0, None)
            expect(link, header, PacketResult.wrong_session, LinkState.connected)
        assert_equal(link.next_header(PacketKind.ack).ack.value(), peer - 1)


def test_link_lifecycle_and_late_packets() raises:
    var a = NetLink()
    var b = NetLink()
    shake_hands(a, b, 9)
    assert_true(not a.connect(10, 0) and not b.connect(10, 0))
    var late: List[PacketHeader] = [
        a.next_header(PacketKind.connect), a.next_header(PacketKind.input), a.next_header(PacketKind.input)
    ]
    late[0].ack = None  # As a `connect` that left before the answer of the peer came.
    late[0].ack_bits = 0
    expect(b, late[2], PacketResult.fresh, LinkState.connected)

    a.disconnect(DisconnectReason.peer_error)
    a.disconnect(DisconnectReason.requested)  # The first reason stays.
    assert_true(a.control_kind() == PacketKind.disconnect)
    for kind in [PacketKind.snapshot, PacketKind.ack]:  # Sent before the peer knew
        expect(a, b.next_header(kind), PacketResult.wrong_session, LinkState.disconnecting)
    var closing = a.next_header(PacketKind.disconnect)
    expect(b, closing, PacketResult.fresh, LinkState.disconnected)
    _ = b.next_header(PacketKind.ack)  # The answer gets lost, so the next `disconnect` needs one too.
    expect(b, closing, PacketResult.duplicate, LinkState.disconnected)
    expect(b, a.next_header(PacketKind.disconnect), PacketResult.fresh, LinkState.disconnected)
    expect(a, b.next_header(PacketKind.snapshot), PacketResult.wrong_session, LinkState.disconnecting)
    expect(a, b.next_header(PacketKind.ack), PacketResult.fresh, LinkState.disconnected)
    a.disconnect(DisconnectReason.timeout)  # Nothing to close
    assert_true(a.state == LinkState.disconnected and b.state == LinkState.disconnected)
    assert_true(a.reason == DisconnectReason.peer_error and b.reason == DisconnectReason.peer_error)

    # Late packets neither reopen the session nor touch the next one, whichever side opens it.
    late.append(a.next_header(PacketKind.disconnect))
    for packet in late[:3]:
        expect(b, packet, PacketResult.wrong_session, LinkState.disconnected)
    shake_hands(b, a, 4)
    for packet in late:
        expect(b, packet, PacketResult.wrong_session, LinkState.connected)

    # Only fresh packets keep the link alive. The last one that `b` had came at 0 ms.
    var ping = a.next_header(PacketKind.ping)
    expect(b, ping, PacketResult.fresh, LinkState.connected, 50)
    expect(b, ping, PacketResult.duplicate, LinkState.connected, 90)
    assert_true(not b.poll_timeout(149, 100) and b.poll_timeout(150, 100) and not b.poll_timeout(999, 100))
    assert_true(b.state == LinkState.disconnected and b.reason == DisconnectReason.timeout)
    expect(b, a.next_header(PacketKind.input), PacketResult.wrong_session, LinkState.disconnected)
    # The side that gave up can still tell the other one.
    expect(a, b.next_header(PacketKind.disconnect), PacketResult.fresh, LinkState.disconnected)
    assert_true(a.reason == DisconnectReason.timeout)

    # A `disconnect` that nobody answers ends too, and keeps its own reason.
    shake_hands(a, b, 5, 1000)
    b.disconnect(DisconnectReason.requested)
    expect(b, a.next_header(PacketKind.input), PacketResult.wrong_session, LinkState.disconnecting, 1050)
    assert_true(b.poll_timeout(1100, 100) and b.reason == DisconnectReason.requested)
    a.disconnect(DisconnectReason.refused)
    a.reset()
    assert_true(a.state == LinkState.disconnected and not a.reason and a.connect(6, 1100))


def exchange_control(mut a: NetLink, mut b: NetLink) raises:
    """Each side sends what its state asks for, or data."""
    for _ in range(3):
        _ = deliver(b, a.next_header(a.control_kind().or_else(PacketKind.input)))
        _ = deliver(a, b.next_header(b.control_kind().or_else(PacketKind.input)))


def test_link_openings_that_cross_or_fail() raises:
    # Both sides ask at once, with one id or with two. The higher one wins.
    for ids in [[UInt32(7), 7], [UInt32(3), 8], [UInt32(8), 3]]:
        var a = NetLink()
        var b = NetLink()
        assert_true(a.connect(ids[0], 0) and b.connect(ids[1], 0))
        var from_a = a.next_header(PacketKind.connect)
        var from_b = b.next_header(PacketKind.connect)
        expect(b, from_a, PacketResult.fresh if ids[0] >= ids[1] else PacketResult.wrong_session, LinkState.connecting)
        expect(a, from_b, PacketResult.fresh if ids[1] >= ids[0] else PacketResult.wrong_session, LinkState.connecting)
        exchange_control(a, b)
        assert_true(a.state == LinkState.connected and b.state == LinkState.connected)
        assert_true(a.session == max(ids[0], ids[1]) and b.session == a.session)

    # A late `connect` takes over a side that did not ask, until the peer repeats the current one with a lower id.
    var a = NetLink()
    var b = NetLink()
    assert_true(a.connect(5, 0) and not a.connect(6, 0))
    var late = PacketHeader(PacketKind.connect, 99, 0, None, 0, None)
    for packet in [a.next_header(PacketKind.connect), late, a.next_header(PacketKind.connect)]:
        expect(b, packet, PacketResult.fresh, LinkState.connecting)
        assert_equal(b.session, packet.session)
    # Data has to wait until the peer has heard from `b`, and only a `connect` opens a link.
    expect(b, PacketHeader(PacketKind.input, 5, 9, None, 0, None), PacketResult.wrong_session, LinkState.connecting)
    var idle = NetLink()
    for kind in [PacketKind.input, PacketKind.connect_ack, PacketKind.ack]:
        expect(idle, PacketHeader(kind, 5, 0, None, 0, None), PacketResult.wrong_session, LinkState.disconnected)

    # A refusal and its answer.
    b.disconnect(DisconnectReason.refused)
    expect(a, b.next_header(PacketKind.disconnect), PacketResult.fresh, LinkState.disconnected)
    expect(b, a.next_header(PacketKind.ack), PacketResult.fresh, LinkState.disconnected)
    assert_true(a.reason == DisconnectReason.refused)

    # `a` gives up before its `connect` arrives. The answer of `b` does not bring the session back.
    assert_true(a.connect(60, 10))
    late = a.next_header(PacketKind.connect)
    assert_true(not a.poll_timeout(109, 100) and a.poll_timeout(110, 100) and a.reason == DisconnectReason.timeout)
    expect(b, late, PacketResult.fresh, LinkState.connecting, 110)
    expect(a, b.next_header(b.control_kind().value()), PacketResult.wrong_session, LinkState.disconnected)
    # Now `b` asks too. The late `connect` has the higher id and takes over, and `a` accepts it as the wish of `b`.
    assert_true(b.connect(20, 110))
    expect(b, late, PacketResult.fresh, LinkState.connecting, 110)
    expect(a, b.next_header(b.control_kind().value()), PacketResult.fresh, LinkState.connecting)
    exchange_control(b, a)
    assert_true(a.state == LinkState.connected and b.state == LinkState.connected and a.session == 60)

    # Once that session has ended, its `connect` does not get in the way of the next one.
    a.reset()
    b.reset()
    assert_true(b.connect(30, 200))
    expect(b, late, PacketResult.wrong_session, LinkState.connecting)
    exchange_control(b, a)
    assert_true(a.state == LinkState.connected and b.state == LinkState.connected and a.session == 30)


struct LinkTrial:
    """Two links over a `Loopback` that send a packet in each tick, and what became of each one."""

    var net: Loopback
    var links: List[NetLink]
    var start: List[UInt32]
    var arrived: List[List[Bool]]  # By sender and packet: whether it was fresh at the other side.
    var reported: List[List[Bool]]  # By sender and packet: whether a receipt named it.
    var results: Array[Int, 4]
    var digest: UInt64
    var now: Int

    def __init__(out self, var net: Loopback, start: List[UInt32], digest: UInt64):
        self.net = net^
        self.links = [NetLink() for _ in range(2)]
        self.start = start.copy()
        self.arrived = [List[Bool](length=4000, fill=False) for _ in range(2)]
        self.reported = [List[Bool](length=4000, fill=False) for _ in range(2)]
        self.results = Array[Int, 4](fill=0)
        self.digest = digest
        self.now = 0
        for side in range(2):
            self.links[side].sequence = start[side]

    def both(self, state: LinkState) -> Bool:
        return self.links[0].state == state and self.links[1].state == state

    def sent(self, side: Int) -> Int:
        return Int(self.links[side].sequence - self.start[side])

    def send(mut self, me: Int, kind: PacketKind) raises:
        var packet = List[UInt8](length=25, fill=0)
        var w = BitWriter(Span(packet))
        var header = self.links[me].next_header(kind)
        write_packet_header(w, header)
        w.write_bits[32](header.session ^ header.sequence)  # A payload that names its packet
        assert_true(w.finish() > 0)
        self.net.send(self.now, 1 - me, packet)

    def receive(mut self, me: Int, session: UInt32) raises:
        while True:
            var packet = self.net.receive(self.now, me)
            if not packet:
                return
            var r = BitReader(Span(packet.value()))
            var header = read_packet_header(r).value()
            assert_equal(r.read_bits[32](), header.session ^ header.sequence)
            var receipt = self.links[me].receive(header, UInt64(self.now))
            var outcomes = [PacketResult.fresh, PacketResult.duplicate, PacketResult.stale, PacketResult.wrong_session]
            for i in range(4):
                self.results[i] += Int(receipt.result == outcomes[i])
                self.digest = (self.digest ^ UInt64(receipt.result == outcomes[i])) * 0x100000001B3
            for word in [UInt64(header.sequence), UInt64(receipt.acked.newest), receipt.acked.bits]:
                self.digest = (self.digest ^ word) * 0x100000001B3
            if receipt.result != PacketResult.fresh:
                continue
            assert_equal(header.session, session)
            ref arrived = self.arrived[1 - me][Int(header.sequence - self.start[1 - me])]
            assert_false(arrived)
            arrived = True
            for age in range(UInt32(64)):
                var sequence = receipt.acked.newest - age
                if sequence in receipt.acked:
                    var packet = Int(sequence - self.start[me])
                    assert_true(self.arrived[me][packet] and not self.reported[me][packet])
                    self.reported[me][packet] = True
            if header.kind == PacketKind.disconnect:
                self.send(me, PacketKind.ack)

    def tick(mut self, session: UInt32) raises:
        for me in range(2):
            self.receive(me, session)
            assert_false(self.links[me].poll_timeout(UInt64(self.now), 200))
            var control = self.links[me].control_kind()
            if control or self.links[me].state == LinkState.connected:
                self.send(me, control.or_else(PacketKind.input))
        self.now += 1
        assert_true(self.now < 9000, "The links never opened or closed")


def test_lossy_link_reports_exactly_what_arrived() raises:
    var digest = UInt64(0xCBF29CE484222325)
    # Percent lost, percent repeated, longest delay and length of an outage in every 600 ticks.
    for c in [(0, 0, 1, 0), (0, 60, 9, 0), (40, 0, 9, 0), (30, 30, 9, 20), (30, 30, 50, 20)]:
        # The numbers of one side wrap at once, and those of the other in the second session.
        var trial = LinkTrial(Loopback(29, c[0], c[1], c[2], c[3]), [UInt32.max - 1000, UInt32.max], digest)
        for session in [UInt32(50), 10, 30]:
            var opener = Int(session == 10)
            var first = [trial.sent(0), trial.sent(1)]
            assert_true(trial.links[opener].connect(session, UInt64(trial.now)))
            while not trial.both(LinkState.connected):
                trial.tick(session)
            for _ in range(700):
                trial.tick(session)
            var settled = [trial.sent(0) - 64, trial.sent(1) - 64]
            trial.links[opener].disconnect(DisconnectReason.requested)
            while not trial.both(LinkState.disconnected):
                trial.tick(session)
            for side in range(2):
                assert_true(trial.links[side].reason == DisconnectReason.requested)
                for packet in range(first[side], settled[side]):
                    # With delays past the window, a packet can arrive too late for any header to acknowledge it.
                    assert_true(trial.reported[side][packet] == trial.arrived[side][packet] or c[2] > 32)
        print(
            "  lossy link", c[0], c[1], c[2], c[3], "fresh", trial.results[0], "duplicate", trial.results[1], "stale",
            trial.results[2], "wrong session", trial.results[3],
        )
        assert_true(trial.results[3] > 0 and (trial.results[1] > 0) == (c[1] > 0))
        assert_equal(trial.results[2] > 0, c[2] > 32)
        digest = trial.digest
    print("  transport digest", digest)
    assert_equal(digest, 910851918100611551)  # The same at -O0 and -O3


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
