"""Deterministic input replay, FNV-64 checkpoints & Mojo 1.3 enum/union/guard tests."""

from std.benchmark import keep
from std.memory import bitcast
from std.testing import assert_equal, assert_true, TestSuite
from input import (
    INPUT_CTX_GAMEPLAY,
    INPUT_MOD_SHIFT,
    INPUT_EVENT_KEY,
    INPUT_EVENT_KEY_UP,
    INPUT_EVENT_POINTER_MOV,
    INPUT_KEY_SPACE,
    InputActionMap,
    RawInputEvent,
    ReplayMode,
    ReplayRecord,
    ReplayStatus,
    ReplayStream,
    fnv1a_64_init,
    fnv1a_64_mix_f32,
    fnv1a_64_mix_u32,
    fnv1a_64_mix_u8,
    verify_replay_layouts,
)

comptime ACT_JUMP: Int = 0
comptime AXIS_MOVE_X: Int = 0


struct SimBody(Copyable, Movable):
    var x: Float32
    var y: Float32
    var vx: Float32
    var vy: Float32
    var jumps: UInt32
    var on_ground: Bool

    def __init__(out self):
        self.x = 0.0
        self.y = 0.0
        self.vx = 0.0
        self.vy = 0.0
        self.jumps = 0
        self.on_ground = True

    def step(mut self, mut imap: InputActionMap, dt: Float32):
        self.vx = imap.axis(AXIS_MOVE_X) * Float32(6.0)
        if self.on_ground and imap.consume_buffered(ACT_JUMP):
            self.vy = 8.5
            self.on_ground = False
            self.jumps += 1
        self.vy -= Float32(20.0) * dt
        self.x += self.vx * dt
        self.y += self.vy * dt
        if self.y <= 0.0:
            self.y = 0.0
            self.vy = 0.0
            self.on_ground = True

    def state_hash(self) -> UInt64:
        var h = fnv1a_64_init()
        h = fnv1a_64_mix_f32(h, self.x)
        h = fnv1a_64_mix_f32(h, self.y)
        h = fnv1a_64_mix_f32(h, self.vx)
        h = fnv1a_64_mix_f32(h, self.vy)
        h = fnv1a_64_mix_u32(h, self.jumps)
        return h


def _make_gameplay_map() -> InputActionMap:
    var imap = InputActionMap()
    imap.set_context_enabled(INPUT_CTX_GAMEPLAY, True)
    _ = imap.bind_key_action(ACT_JUMP, INPUT_KEY_SPACE, INPUT_CTX_GAMEPLAY)
    imap.set_action_buffer_window(ACT_JUMP, Float32(0.12))
    _ = imap.bind_key_axis(AXIS_MOVE_X, UInt32(ord("D")), UInt32(ord("A")), INPUT_CTX_GAMEPLAY)
    return imap^


def test_replay_record_binary_roundtrip_and_desync_detection() raises:
    assert_true(verify_replay_layouts())

    var dt = Float32(1.0 / 60.0)
    var rec_map = _make_gameplay_map()
    var rec_body = SimBody()
    var stream = ReplayStream()
    assert_true(stream.mode == ReplayMode.idle)
    assert_true(stream.record_event(0, 0, RawInputEvent(INPUT_EVENT_KEY, UInt32(ord("D")), 0.0, 0.0)) == ReplayStatus.not_ready)

    stream.start_recording(0x5EED1234ABCD5678)
    assert_true(stream.mode == ReplayMode.recording)

    for tick in range(120):
        rec_map.begin_frame(dt, 0)
        if tick == 5:
            var ev = RawInputEvent(INPUT_EVENT_KEY, UInt32(ord("D")), 0.0, 0.0)
            rec_map.push_event(ev.kind, ev.code, ev.x, ev.y)
            assert_true(stream.record_event(UInt32(tick), 0, ev) == ReplayStatus.ok)
        elif tick == 18:
            var ev = RawInputEvent(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0.0, 0.0)
            rec_map.push_event(ev.kind, ev.code, ev.x, ev.y)
            assert_true(stream.record_event(UInt32(tick), 0, ev) == ReplayStatus.ok)
        elif tick == 22:
            var ev = RawInputEvent(INPUT_EVENT_KEY_UP, INPUT_KEY_SPACE, 0.0, 0.0)
            rec_map.push_event(ev.kind, ev.code, ev.x, ev.y)
            assert_true(stream.record_event(UInt32(tick), 0, ev) == ReplayStatus.ok)
        elif tick == 60:
            var ev1 = RawInputEvent(INPUT_EVENT_KEY_UP, UInt32(ord("D")), 0.0, 0.0)
            var ev2 = RawInputEvent(INPUT_EVENT_KEY, UInt32(ord("A")), 0.0, 0.0)
            var ev3 = RawInputEvent(INPUT_EVENT_POINTER_MOV, 0, 12.5, -4.25)
            rec_map.push_event(ev1.kind, ev1.code, ev1.x, ev1.y)
            rec_map.push_event(ev2.kind, ev2.code, ev2.x, ev2.y)
            rec_map.push_event(ev3.kind, ev3.code, ev3.x, ev3.y)
            assert_true(stream.push_record(ReplayRecord.input_event(UInt32(tick), 0, ev1)) == ReplayStatus.ok)
            assert_true(stream.push_record(ReplayRecord.input_event(UInt32(tick), 0, ev2)) == ReplayStatus.ok)
            assert_true(stream.push_record(ReplayRecord.input_event(UInt32(tick), 0, ev3)) == ReplayStatus.ok)
        elif tick == 95:
            var ev = RawInputEvent(INPUT_EVENT_KEY, INPUT_KEY_SPACE, 0.0, 0.0)
            rec_map.push_event(ev.kind, ev.code, ev.x, ev.y)
            assert_true(stream.record_event(UInt32(tick), 0, ev) == ReplayStatus.ok)
        elif tick == 100:
            var ev1 = RawInputEvent(INPUT_EVENT_KEY_UP, UInt32(ord("A")), 0.0, 0.0)
            var ev2 = RawInputEvent(INPUT_EVENT_KEY_UP, INPUT_KEY_SPACE, 0.0, 0.0)
            rec_map.push_event(ev1.kind, ev1.code, ev1.x, ev1.y)
            rec_map.push_event(ev2.kind, ev2.code, ev2.x, ev2.y)
            assert_true(stream.record_event(UInt32(tick), 0, ev1) == ReplayStatus.ok)
            assert_true(stream.record_event(UInt32(tick), 0, ev2) == ReplayStatus.ok)

        rec_map.evaluate(dt)
        rec_body.step(rec_map, dt)

        if tick == 29 or tick == 59 or tick == 89 or tick == 119:
            assert_true(stream.record_checkpoint(UInt32(tick), rec_body.state_hash()) == ReplayStatus.ok)

    stream.finish_recording(120)
    assert_equal(stream.event_count, UInt32(9))
    assert_equal(stream.checkpoint_count, UInt32(4))
    assert_equal(rec_body.jumps, UInt32(2))

    # Binary encode -> decode roundtrip + corruption/header error checks
    var need = stream.encoded_size_bytes()
    var buf = List[UInt8](capacity=need)
    for _ in range(need):
        buf.append(0)
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    var src = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    assert_equal(stream.encode_binary(dst, need - 1), -1)
    assert_equal(stream.encode_binary(dst, need), need)

    var decoded = ReplayStream()
    assert_true(ReplayStream.decode_binary(src, 12, decoded) == ReplayStatus.truncated)
    assert_true(ReplayStream.decode_binary(src, need - 1, decoded) == ReplayStatus.truncated)

    # Corrupt 1 bit in payload -> FNV-64 catches it
    buf[need - 1] ^= 0x01
    assert_true(ReplayStream.decode_binary(src, need, decoded) == ReplayStatus.checksum_mismatch)
    buf[need - 1] ^= 0x01

    # Corrupt magic & version -> typed enum status
    buf[0] ^= 0xFF
    assert_true(ReplayStream.decode_binary(src, need, decoded) == ReplayStatus.bad_magic)
    buf[0] ^= 0xFF
    buf[4] = 99
    assert_true(ReplayStream.decode_binary(src, need, decoded) == ReplayStatus.bad_version)
    buf[4] = 1

    # Clean decode matches original stream bit-for-bit
    assert_true(ReplayStream.decode_binary(src, need, decoded) == ReplayStatus.ok)
    assert_equal(decoded.seed, stream.seed)
    assert_equal(decoded.payload_fnv64, stream.payload_fnv64)
    keep(buf)

    # Replay all 120 ticks on a fresh InputActionMap + SimBody -> bit-exact match
    var rep_map = _make_gameplay_map()
    var rep_body = SimBody()
    assert_true(decoded.start_replay() == ReplayStatus.ok)
    for tick in range(120):
        _ = decoded.step_tick(rep_map, UInt32(tick), dt)
        rep_body.step(rep_map, dt)
        assert_true(decoded.verify_checkpoint(UInt32(tick), rep_body.state_hash()) == ReplayStatus.ok)

    assert_equal(bitcast[DType.uint32, 1](rep_body.x), bitcast[DType.uint32, 1](rec_body.x))
    assert_equal(bitcast[DType.uint32, 1](rep_body.y), bitcast[DType.uint32, 1](rec_body.y))
    assert_equal(rep_body.jumps, rec_body.jumps)
    assert_equal(rep_body.state_hash(), rec_body.state_hash())

    # Inject 1-ULP desync during replay -> checkpoint verifier catches it immediately
    var bad_map = _make_gameplay_map()
    var bad_body = SimBody()
    assert_true(decoded.start_replay() == ReplayStatus.ok)
    var caught_desync = False
    for tick in range(120):
        _ = decoded.step_tick(bad_map, UInt32(tick), dt)
        bad_body.step(bad_map, dt)
        if tick == 45:
            bad_body.x += Float32(1e-4)
        var st = decoded.verify_checkpoint(UInt32(tick), bad_body.state_hash())
        if st == ReplayStatus.desync:
            assert_equal(tick, 59)
            caught_desync = True
            break
    assert_true(caught_desync)


def test_replay_keeps_a_modifier_change_without_events() raises:
    var live = InputActionMap()
    live.set_context_enabled(INPUT_CTX_GAMEPLAY, True)
    _ = live.bind_key_action(ACT_JUMP, UInt32(ord("W")), INPUT_CTX_GAMEPLAY, req_mods=INPUT_MOD_SHIFT)
    var replayed = live.copy()
    var stream = ReplayStream()
    stream.start_recording(1)
    var down = List[Bool]()
    for tick in range(4):  # Shift+W, then W alone from tick 2
        var mods = INPUT_MOD_SHIFT if tick < 2 else UInt32(0)
        live.begin_frame(Float32(0.016), mods)
        if tick == 0:
            var ev = RawInputEvent(INPUT_EVENT_KEY, UInt32(ord("W")), 0.0, 0.0)
            live.push_event(ev.kind, ev.code, ev.x, ev.y)
            assert_true(stream.record_event(0, mods, ev) == ReplayStatus.ok)
        assert_true(stream.record_modifiers(UInt32(tick), mods) == ReplayStatus.ok)
        live.evaluate(Float32(0.016))
        down.append(live.action_down(ACT_JUMP))
    stream.finish_recording()
    assert_equal(stream.event_count, UInt32(2))
    assert_true(down[1] and not down[2])
    assert_true(stream.start_replay() == ReplayStatus.ok)
    for tick in range(4):
        _ = stream.step_tick(replayed, UInt32(tick), Float32(0.016))
        assert_equal(replayed.action_down(ACT_JUMP), down[tick])


def test_replay_payload_hash_matches_the_encoded_bytes() raises:
    var stream = ReplayStream()
    stream.start_recording(0x0123456789ABCDEF)
    var edges: List[UInt32] = [0, 1, 0xFF, 0x100, 0xFFFF, 0x10000, 0xFFFFFFF0]
    for v in edges:
        assert_true(stream.record_event(v, v, RawInputEvent(v, v, 1.5, -2.25)) == ReplayStatus.ok)
    stream.finish_recording()
    var buf = List[UInt8](length=stream.encoded_size_bytes(), fill=0)
    var dst = Pointer[UInt8, MutUntrackedOrigin](unsafe_from_address=Int(buf.unsafe_ptr()))
    assert_equal(stream.encode_binary(dst, len(buf)), len(buf))
    var h = fnv1a_64_init()
    for i in range(8, len(buf)):
        if i < 28 or i >= 40:  # skip the flags and the digest
            h = fnv1a_64_mix_u8(h, buf[i])
    assert_equal(stream.payload_fnv64, h)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
