"""In-memory two-peer loopback sample exercising malphas_net (transport, bitstream, rollback, snapshot delta)."""

from std.testing import assert_equal, assert_true
from math import Quat, Vec3f
from net import (
    BitReader,
    BitWriter,
    ChecksumResult,
    FrameNumber,
    InputResult,
    InterestArea,
    LinkState,
    NetEntityState,
    NetLink,
    NetStatus,
    PacketHeader,
    PacketKind,
    PacketResult,
    RollbackSession,
    decode_snapshot,
    encode_snapshot,
    pack_quat,
    read_packet_header,
    read_snapshot_header,
    select_relevant,
    snapshot_checksum,
    unpack_quat,
    write_packet_header,
)


def _step_positions(mut p0: Vec3f, mut p1: Vec3f, in0: UInt32, in1: UInt32) -> UInt64:
    """Deterministic simulation step returning a quantized snapshot checksum."""
    var dx0 = Float32(1.0) if (in0 & 1) != 0 else (Float32(-1.0) if (in0 & 2) != 0 else Float32(0.0))
    var dz0 = Float32(1.0) if (in0 & 4) != 0 else Float32(0.0)
    var dx1 = Float32(1.0) if (in1 & 1) != 0 else (Float32(-1.0) if (in1 & 2) != 0 else Float32(0.0))
    var dz1 = Float32(1.0) if (in1 & 4) != 0 else Float32(0.0)
    p0 = p0 + Vec3f(dx0 * 0.25, 0.0, dz0 * 0.25)
    p1 = p1 + Vec3f(dx1 * 0.25, 0.0, dz1 * 0.25)
    var states: List[NetEntityState] = [
        NetEntityState.quantize(1, p0, Quat.identity(), Vec3f(dx0, 0.0, dz0), 100),
        NetEntityState.quantize(2, p1, Quat.identity(), Vec3f(dx1, 0.0, dz1), 100),
    ]
    return snapshot_checksum(Span(states))


def _deliver_header(mut dst: NetLink, header: PacketHeader, now_ms: UInt64) raises -> PacketResult:
    var raw = Array[UInt8, 24](fill=0)
    var w = BitWriter(Span(raw))
    write_packet_header(w, header)
    var n = w.finish()
    assert_true(w.status == NetStatus.ok and n > 0)
    var r = BitReader(Span(raw)[:n])
    var parsed = read_packet_header(r).value()
    return dst.receive(parsed, now_ms).result


def main() raises:
    # 1. Handshake two NetLink endpoints over serialized packet headers.
    var client = NetLink()
    var server = NetLink()
    assert_true(client.connect(0x4D4C5048, 0))
    assert_true(_deliver_header(server, client.next_header(PacketKind.connect), 10) == PacketResult.fresh)
    assert_true(_deliver_header(client, server.next_header(PacketKind.connect_ack), 20) == PacketResult.fresh)
    assert_true(_deliver_header(server, client.next_header(PacketKind.input), 30) == PacketResult.fresh)
    assert_true(client.state == LinkState.connected and server.state == LinkState.connected)

    # 2. Verify quantized quaternion round-trip through BitWriter / BitReader.
    var rot = Quat.from_axis_angle(Vec3f(0.0, 1.0, 0.0), 0.75)
    var packed_q = pack_quat(rot)
    var restored_q = unpack_quat(packed_q).value()
    assert_true(abs(restored_q.dot(rot.normalized())) > 0.99999)

    # 3. Run a deterministic 2-player RollbackSession with delayed remote input and misprediction rollback.
    var sim_a = RollbackSession[UInt32, 2, 16]()
    var sim_b = RollbackSession[UInt32, 2, 16]()
    var hist_a0 = Array[Vec3f, 16](fill=Vec3f(-2.0, 0.0, 0.0))
    var hist_a1 = Array[Vec3f, 16](fill=Vec3f(2.0, 0.0, 0.0))
    var hist_b0 = Array[Vec3f, 16](fill=Vec3f(-2.0, 0.0, 0.0))
    var hist_b1 = Array[Vec3f, 16](fill=Vec3f(2.0, 0.0, 0.0))
    var hist_b_chk = Array[UInt64, 16](fill=0)
    var a0 = Vec3f(-2.0, 0.0, 0.0); var a1 = Vec3f(2.0, 0.0, 0.0)
    var b0 = Vec3f(-2.0, 0.0, 0.0); var b1 = Vec3f(2.0, 0.0, 0.0)
    var rollbacks = 0

    for frame in range(FrameNumber(32)):
        var in0: UInt32 = UInt32(1) | (UInt32(4) if (frame % 6) < 3 else UInt32(0))
        var in1: UInt32 = UInt32(2) | (UInt32(4) if (frame % 8) < 4 else UInt32(0))
        assert_true(sim_a.add_input(0, frame, in0) == InputResult.accepted)
        assert_true(sim_b.add_input(1, frame, in1) == InputResult.accepted)

        # Deliver remote inputs with a 2-frame simulated latency so prediction & rollback both trigger.
        if frame >= 2:
            var delayed = frame - 2
            var d_in0: UInt32 = UInt32(1) | (UInt32(4) if (delayed % 6) < 3 else UInt32(0))
            var d_in1: UInt32 = UInt32(2) | (UInt32(4) if (delayed % 8) < 4 else UInt32(0))
            _ = sim_a.add_input(1, delayed, d_in1)
            _ = sim_b.add_input(0, delayed, d_in0)

        var rb_a = sim_a.take_rollback()
        if rb_a > 0:
            rollbacks += 1
            var slot = Int(sim_a.current_frame & 15)
            a0 = hist_a0[slot]; a1 = hist_a1[slot]
            while sim_a.current_frame < frame:
                var s = Int(sim_a.current_frame & 15)
                hist_a0[s] = a0; hist_a1[s] = a1
                var inp = sim_a.begin_frame().value().copy()
                sim_a.end_frame(_step_positions(a0, a1, inp[0], inp[1]))

        var rb_b = sim_b.take_rollback()
        if rb_b > 0:
            var slot = Int(sim_b.current_frame & 15)
            b0 = hist_b0[slot]; b1 = hist_b1[slot]
            while sim_b.current_frame < frame:
                var s = Int(sim_b.current_frame & 15)
                hist_b0[s] = b0; hist_b1[s] = b1
                var inp = sim_b.begin_frame().value().copy()
                var c = _step_positions(b0, b1, inp[0], inp[1])
                hist_b_chk[s] = c
                sim_b.end_frame(c)

        var sa = Int(sim_a.current_frame & 15)
        hist_a0[sa] = a0; hist_a1[sa] = a1
        var inp_a = sim_a.begin_frame().value().copy()
        var chk_a = _step_positions(a0, a1, inp_a[0], inp_a[1])
        sim_a.end_frame(chk_a)

        var sb = Int(sim_b.current_frame & 15)
        hist_b0[sb] = b0; hist_b1[sb] = b1
        var inp_b = sim_b.begin_frame().value().copy()
        var chk_b = _step_positions(b0, b1, inp_b[0], inp_b[1])
        hist_b_chk[sb] = chk_b
        sim_b.end_frame(chk_b)

    assert_true(rollbacks > 0)
    var confirmed = sim_a.confirmed_frame().value()
    assert_true(sim_a.compare_checksum(confirmed, hist_b_chk[Int(confirmed & 15)]) == ChecksumResult.equal)

    # 4. Replicate a delta-compressed snapshot filtered by an InterestArea over the loopback link.
    var baseline: List[NetEntityState] = [
        NetEntityState.quantize(1, Vec3f(-2.0, 0.0, 0.0), Quat.identity(), Vec3f(0.0, 0.0, 0.0), 100),
        NetEntityState.quantize(2, Vec3f(2.0, 0.0, 0.0), Quat.identity(), Vec3f(0.0, 0.0, 0.0), 100),
        NetEntityState.quantize(3, Vec3f(250.0, 0.0, 250.0), Quat.identity(), Vec3f(0.0, 0.0, 0.0), 100),
    ]
    var latest: List[NetEntityState] = [
        NetEntityState.quantize(1, a0, rot, Vec3f(1.0, 0.0, 0.0), 100),
        NetEntityState.quantize(2, a1, Quat.identity(), Vec3f(-1.0, 0.0, 0.0), 95),
        NetEntityState.quantize(3, Vec3f(251.0, 0.0, 250.0), Quat.identity(), Vec3f(0.0, 0.0, 0.0), 100),
    ]
    var relevant = List[NetEntityState](length=3, fill=baseline[0])
    var rel_count = select_relevant(InterestArea.around(a0, 8.0, 40.0), Span(latest), Span(relevant)).value()
    assert_equal(rel_count, 2)

    var packet = Array[UInt8, 512](fill=0)
    var pw = BitWriter(Span(packet))
    write_packet_header(pw, server.next_header(PacketKind.snapshot))
    assert_true(encode_snapshot(pw, 32, 0, Span(baseline)[:2], Span(relevant)[:rel_count]) == NetStatus.ok)
    var pkt_len = pw.finish()
    assert_true(pkt_len > 0)

    var pr = BitReader(Span(packet)[:pkt_len])
    var hdr = read_packet_header(pr).value()
    assert_true(client.receive(hdr, 600).result == PacketResult.fresh)
    var snap_hdr = read_snapshot_header(pr)
    assert_equal(snap_hdr[0], UInt32(32))
    var decoded = List[NetEntityState](length=4, fill=baseline[0])
    var dec_count = decode_snapshot(pr, Span(baseline)[:2], Span(decoded)).value()
    assert_equal(dec_count, 2)
    assert_equal(snapshot_checksum(Span(decoded)[:dec_count]), snapshot_checksum(Span(relevant)[:rel_count]))
    print("NET_LOOPBACK PASS | rollbacks=", rollbacks, "confirmed=", confirmed, "snapshot_bytes=", pkt_len)
