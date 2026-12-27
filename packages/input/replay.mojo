"""Deterministic input replay stream and FNV-64 state checkpoints in freestanding Mojo 1.3.

Zero internal dependencies (Layer 0 inside `packages/input`). Uses Mojo 1.3 native
`enum`, `union`, `match`/`case`, and `guard` to provide bit-exact record/replay
of `RawInputEvent` streams, binary round-trip encoding with FNV-64 integrity
verification, and tick-level desync detection without requiring a GPU.
"""

from std.memory import bitcast
from std.sys import size_of
from std.sys.intrinsics import likely, unlikely
from .input import INPUT_EVENT_NONE, RawInputEvent, InputActionMap

comptime REPLAY_MAGIC: UInt32 = 0x504C524D  # "MRLP"
comptime REPLAY_VERSION: UInt32 = 1
comptime REPLAY_MAX_EVENTS: Int = 1024
comptime REPLAY_MAX_CHECKPOINTS: Int = 128

comptime FNV64_OFFSET_BASIS: UInt64 = 0xCBF29CE484222325
comptime FNV64_PRIME: UInt64 = 0x100000001B3


enum ReplayMode(Copyable, Movable, Equatable):
    case idle
    case recording
    case replaying


enum ReplayStatus(Copyable, Movable, Equatable):
    case ok
    case bad_magic
    case bad_version
    case truncated
    case checksum_mismatch
    case capacity_exceeded
    case not_ready
    case desync


union ReplayRecord(Copyable, Movable):
    case input_event(UInt32, UInt32, RawInputEvent)
    case checkpoint(UInt32, UInt64)


@fieldwise_init
struct ReplayHeader(Copyable, Movable, TrivialRegisterPassable):
    """32-byte deterministic binary replay header."""

    var magic: UInt32
    var version: UInt32
    var seed: UInt64
    var tick_count: UInt32
    var event_count: UInt32
    var checkpoint_count: UInt32
    var flags: UInt32
    var payload_fnv64: UInt64

    @staticmethod
    def empty() -> Self:
        return Self(REPLAY_MAGIC, REPLAY_VERSION, 0, 0, 0, 0, 0, FNV64_OFFSET_BASIS)


@fieldwise_init
struct RecordedInput(Copyable, Movable, TrivialRegisterPassable):
    """24-byte tick-stamped input record."""

    var tick: UInt32
    var modifiers: UInt32
    var event: RawInputEvent

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, RawInputEvent(0, 0, 0.0, 0.0))


@fieldwise_init
struct ReplayCheckpoint(Copyable, Movable, TrivialRegisterPassable):
    """16-byte tick-stamped FNV-64 simulation state checkpoint."""

    var tick: UInt32
    var reserved: UInt32
    var state_hash: UInt64

    @staticmethod
    def empty() -> Self:
        return Self(0, 0, 0)


def fnv1a_64_init() -> UInt64:
    return FNV64_OFFSET_BASIS


def fnv1a_64_mix_u8(h: UInt64, b: UInt8) -> UInt64:
    return (h ^ UInt64(b)) * FNV64_PRIME


def fnv1a_64_mix_u32(h_in: UInt64, v: UInt32) -> UInt64:
    if unlikely(v < 256):  # A zero byte only multiplies, so the three high ones fold into the first.
        return (h_in ^ UInt64(v)) * (FNV64_PRIME * FNV64_PRIME * FNV64_PRIME * FNV64_PRIME)
    var h = fnv1a_64_mix_u8(h_in, UInt8(v & 0xFF))
    h = fnv1a_64_mix_u8(h, UInt8((v >> 8) & 0xFF))
    h = fnv1a_64_mix_u8(h, UInt8((v >> 16) & 0xFF))
    return fnv1a_64_mix_u8(h, UInt8((v >> 24) & 0xFF))


def _mix_short_u32(h: UInt64, v: UInt32) -> UInt64:
    """`fnv1a_64_mix_u32` for fields that are mostly one or two bytes: a zero byte only multiplies.

    `likely` keeps the branches. As selects, every field would wait for the four-byte chain.
    """
    if likely(v <= 0xFF):
        return (h ^ UInt64(v)) * (FNV64_PRIME * FNV64_PRIME * FNV64_PRIME * FNV64_PRIME)
    if likely(v <= 0xFFFF):
        return (fnv1a_64_mix_u8(h, UInt8(v & 0xFF)) ^ UInt64(v >> 8)) * (FNV64_PRIME * FNV64_PRIME * FNV64_PRIME)
    return fnv1a_64_mix_u32(h, v)


def fnv1a_64_mix_u64(h_in: UInt64, v: UInt64) -> UInt64:
    var h = fnv1a_64_mix_u32(h_in, UInt32(v & 0xFFFFFFFF))
    return fnv1a_64_mix_u32(h, UInt32((v >> 32) & 0xFFFFFFFF))


def fnv1a_64_mix_f32(h_in: UInt64, v: Float32) -> UInt64:
    # Canonicalize -0.0 to +0.0 so IEEE-754 signed zero never causes false desync.
    var bits = bitcast[DType.uint32, 1](v)
    if bits == 0x80000000:
        bits = 0
    return fnv1a_64_mix_u32(h_in, bits)


def fnv1a_64_bytes(data: Span[UInt8, _]) -> UInt64:
    var h = FNV64_OFFSET_BASIS
    for b in data:
        h = fnv1a_64_mix_u8(h, b)
    return h


def _put_u32_le[o: MutOrigin](dst: Pointer[UInt8, o], off: Int, v: UInt32):
    dst[unsafe_offset=off + 0] = UInt8(v & 0xFF)
    dst[unsafe_offset=off + 1] = UInt8((v >> 8) & 0xFF)
    dst[unsafe_offset=off + 2] = UInt8((v >> 16) & 0xFF)
    dst[unsafe_offset=off + 3] = UInt8((v >> 24) & 0xFF)


def _put_u64_le[o: MutOrigin](dst: Pointer[UInt8, o], off: Int, v: UInt64):
    _put_u32_le(dst, off, UInt32(v & 0xFFFFFFFF))
    _put_u32_le(dst, off + 4, UInt32((v >> 32) & 0xFFFFFFFF))


def _get_u32_le(src: Pointer[UInt8, _], off: Int) -> UInt32:
    return (
        UInt32(src[unsafe_offset=off + 0])
        | (UInt32(src[unsafe_offset=off + 1]) << 8)
        | (UInt32(src[unsafe_offset=off + 2]) << 16)
        | (UInt32(src[unsafe_offset=off + 3]) << 24)
    )


def _get_u64_le(src: Pointer[UInt8, _], off: Int) -> UInt64:
    var lo = UInt64(_get_u32_le(src, off))
    var hi = UInt64(_get_u32_le(src, off + 4))
    return lo | (hi << 32)


struct ReplayStream(Copyable, Movable):
    """Freestanding fixed-capacity deterministic input replay & checkpoint stream."""

    var mode: ReplayMode
    var seed: UInt64
    var tick_count: UInt32
    var event_count: UInt32
    var checkpoint_count: UInt32
    var cursor_event: UInt32
    var cursor_checkpoint: UInt32
    var payload_fnv64: UInt64
    var events: Array[RecordedInput, REPLAY_MAX_EVENTS]
    var checkpoints: Array[ReplayCheckpoint, REPLAY_MAX_CHECKPOINTS]

    def __init__(out self):
        self.mode = ReplayMode.idle
        self.seed = 0
        self.tick_count = 0
        self.event_count = 0
        self.checkpoint_count = 0
        self.cursor_event = 0
        self.cursor_checkpoint = 0
        self.payload_fnv64 = FNV64_OFFSET_BASIS
        self.events = Array[RecordedInput, REPLAY_MAX_EVENTS](fill=RecordedInput.empty())
        self.checkpoints = Array[ReplayCheckpoint, REPLAY_MAX_CHECKPOINTS](fill=ReplayCheckpoint.empty())

    def start_recording(mut self, seed: UInt64):
        self.mode = ReplayMode.recording
        self.seed = seed
        self.tick_count = 0
        self.event_count = 0
        self.checkpoint_count = 0
        self.cursor_event = 0
        self.cursor_checkpoint = 0
        self.payload_fnv64 = FNV64_OFFSET_BASIS

    def push_record(mut self, rec: ReplayRecord) -> ReplayStatus:
        guard self.mode == ReplayMode.recording else:
            return ReplayStatus.not_ready
        match rec:
            case ReplayRecord.input_event(tick, modifiers, ev):
                guard Int(self.event_count) < REPLAY_MAX_EVENTS else:
                    return ReplayStatus.capacity_exceeded
                self.events[Int(self.event_count)] = RecordedInput(tick, modifiers, ev)
                self.event_count += 1
                if tick + 1 > self.tick_count:
                    self.tick_count = tick + 1
                return ReplayStatus.ok
            case ReplayRecord.checkpoint(tick, state_hash):
                guard Int(self.checkpoint_count) < REPLAY_MAX_CHECKPOINTS else:
                    return ReplayStatus.capacity_exceeded
                self.checkpoints[Int(self.checkpoint_count)] = ReplayCheckpoint(tick, 0, state_hash)
                self.checkpoint_count += 1
                if tick + 1 > self.tick_count:
                    self.tick_count = tick + 1
                return ReplayStatus.ok

    def record_event(mut self, tick: UInt32, modifiers: UInt32, ev: RawInputEvent) -> ReplayStatus:
        return self.push_record(ReplayRecord.input_event(tick, modifiers, ev))

    def record_modifiers(mut self, tick: UInt32, modifiers: UInt32) -> ReplayStatus:
        """Call once per tick after its events. A change of modifiers alone sends no event, so it gets its own record."""
        var last = self.events[Int(self.event_count) - 1].modifiers if self.event_count > 0 else UInt32(0)
        if modifiers == last:
            return ReplayStatus.ok
        return self.record_event(tick, modifiers, RawInputEvent(INPUT_EVENT_NONE, 0, 0.0, 0.0))

    def record_checkpoint(mut self, tick: UInt32, state_hash: UInt64) -> ReplayStatus:
        return self.push_record(ReplayRecord.checkpoint(tick, state_hash))

    def compute_payload_hash(self) -> UInt64:
        var h = fnv1a_64_mix_u64(FNV64_OFFSET_BASIS, self.seed)
        h = fnv1a_64_mix_u32(h, self.tick_count)
        h = fnv1a_64_mix_u32(h, self.event_count)
        h = fnv1a_64_mix_u32(h, self.checkpoint_count)
        for i in range(Int(self.event_count)):
            var rec = self.events[i]
            h = _mix_short_u32(h, rec.tick)
            h = _mix_short_u32(h, rec.modifiers)
            h = _mix_short_u32(h, rec.event.kind)
            h = _mix_short_u32(h, rec.event.code)
            h = fnv1a_64_mix_f32(h, rec.event.x)
            h = fnv1a_64_mix_f32(h, rec.event.y)
        for i in range(Int(self.checkpoint_count)):
            var cp = self.checkpoints[i]
            h = _mix_short_u32(h, cp.tick)
            h = fnv1a_64_mix_u64(h, cp.state_hash)
        return h

    def finish_recording(mut self, total_ticks: UInt32 = 0):
        if total_ticks > self.tick_count:
            self.tick_count = total_ticks
        self.payload_fnv64 = self.compute_payload_hash()
        self.mode = ReplayMode.idle

    def start_replay(mut self) -> ReplayStatus:
        guard self.mode != ReplayMode.recording else:
            return ReplayStatus.not_ready
        self.cursor_event = 0
        self.cursor_checkpoint = 0
        self.mode = ReplayMode.replaying
        return ReplayStatus.ok

    def step_tick(mut self, mut input_map: InputActionMap, tick: UInt32, dt: Float32) -> UInt32:
        """Applies all recorded events for `tick` to `input_map` deterministically."""
        guard self.mode == ReplayMode.replaying else:
            return 0
        var injected: UInt32 = 0
        var last_mods: UInt32 = 0
        var has_ev = False
        while self.cursor_event < self.event_count:
            var rec = self.events[Int(self.cursor_event)]
            if rec.tick > tick:
                break
            if rec.tick == tick:
                if not has_ev:
                    input_map.begin_frame(dt, rec.modifiers)
                    has_ev = True
                    last_mods = rec.modifiers
                elif rec.modifiers != last_mods:
                    input_map.modifiers = rec.modifiers
                    last_mods = rec.modifiers
                input_map.push_event(rec.event.kind, rec.event.code, rec.event.x, rec.event.y)
                injected += 1
            self.cursor_event += 1
        if not has_ev:
            input_map.begin_frame(dt, input_map.modifiers)
        input_map.evaluate(dt)
        return injected

    def verify_checkpoint(mut self, tick: UInt32, actual_state_hash: UInt64) -> ReplayStatus:
        """Checks the recorded FNV-64 checkpoint for `tick` if one exists."""
        guard self.mode == ReplayMode.replaying else:
            return ReplayStatus.not_ready
        while self.cursor_checkpoint < self.checkpoint_count:
            var cp = self.checkpoints[Int(self.cursor_checkpoint)]
            if cp.tick > tick:
                return ReplayStatus.ok
            self.cursor_checkpoint += 1
            if cp.tick == tick:
                guard cp.state_hash == actual_state_hash else:
                    return ReplayStatus.desync
                return ReplayStatus.ok
        return ReplayStatus.ok

    def encoded_size_bytes(self) -> Int:
        return 40 + Int(self.event_count) * 24 + Int(self.checkpoint_count) * 16

    def encode_binary[o: MutOrigin](self, dst: Pointer[UInt8, o], cap: Int) -> Int:
        """Encodes header + events + checkpoints in canonical little-endian format."""
        var total = self.encoded_size_bytes()
        guard total <= cap else:
            return -1
        var digest = self.compute_payload_hash()
        _put_u32_le(dst, 0, REPLAY_MAGIC)
        _put_u32_le(dst, 4, REPLAY_VERSION)
        _put_u64_le(dst, 8, self.seed)
        _put_u32_le(dst, 16, self.tick_count)
        _put_u32_le(dst, 20, self.event_count)
        _put_u32_le(dst, 24, self.checkpoint_count)
        _put_u32_le(dst, 28, 0)
        _put_u64_le(dst, 32, digest)
        var off = 40
        for i in range(Int(self.event_count)):
            var rec = self.events[i]
            _put_u32_le(dst, off + 0, rec.tick)
            _put_u32_le(dst, off + 4, rec.modifiers)
            _put_u32_le(dst, off + 8, rec.event.kind)
            _put_u32_le(dst, off + 12, rec.event.code)
            _put_u32_le(dst, off + 16, bitcast[DType.uint32, 1](rec.event.x))
            _put_u32_le(dst, off + 20, bitcast[DType.uint32, 1](rec.event.y))
            off += 24
        for i in range(Int(self.checkpoint_count)):
            var cp = self.checkpoints[i]
            _put_u32_le(dst, off + 0, cp.tick)
            _put_u32_le(dst, off + 4, cp.reserved)
            _put_u64_le(dst, off + 8, cp.state_hash)
            off += 16
        return off

    @staticmethod
    def decode_binary(
        src: Pointer[UInt8, _], byte_len: Int, mut out_stream: ReplayStream
    ) -> ReplayStatus:
        """Decodes and FNV-64-verifies a binary replay buffer."""
        guard byte_len >= 40 else:
            return ReplayStatus.truncated
        guard _get_u32_le(src, 0) == REPLAY_MAGIC else:
            return ReplayStatus.bad_magic
        guard _get_u32_le(src, 4) == REPLAY_VERSION else:
            return ReplayStatus.bad_version

        var seed = _get_u64_le(src, 8)
        var ticks = _get_u32_le(src, 16)
        var ev_cnt = _get_u32_le(src, 20)
        var cp_cnt = _get_u32_le(src, 24)
        var expected_hash = _get_u64_le(src, 32)

        guard Int(ev_cnt) <= REPLAY_MAX_EVENTS and Int(cp_cnt) <= REPLAY_MAX_CHECKPOINTS else:
            return ReplayStatus.capacity_exceeded
        var need_bytes = 40 + Int(ev_cnt) * 24 + Int(cp_cnt) * 16
        guard byte_len >= need_bytes else:
            return ReplayStatus.truncated

        out_stream = ReplayStream()
        out_stream.seed = seed
        out_stream.tick_count = ticks
        out_stream.event_count = ev_cnt
        out_stream.checkpoint_count = cp_cnt

        var off = 40
        for i in range(Int(ev_cnt)):
            var tk = _get_u32_le(src, off + 0)
            var md = _get_u32_le(src, off + 4)
            var kd = _get_u32_le(src, off + 8)
            var cd = _get_u32_le(src, off + 12)
            var fx = bitcast[DType.float32, 1](_get_u32_le(src, off + 16))
            var fy = bitcast[DType.float32, 1](_get_u32_le(src, off + 20))
            out_stream.events[i] = RecordedInput(tk, md, RawInputEvent(kd, cd, fx, fy))
            off += 24
        for i in range(Int(cp_cnt)):
            var tk = _get_u32_le(src, off + 0)
            var rsv = _get_u32_le(src, off + 4)
            var sh = _get_u64_le(src, off + 8)
            out_stream.checkpoints[i] = ReplayCheckpoint(tk, rsv, sh)
            off += 16

        var actual_hash = out_stream.compute_payload_hash()
        guard actual_hash == expected_hash else:
            return ReplayStatus.checksum_mismatch
        out_stream.payload_fnv64 = actual_hash
        return ReplayStatus.ok


def verify_replay_layouts() -> Bool:
    return (
        size_of[ReplayHeader]() == 40
        and size_of[RecordedInput]() == 24
        and size_of[ReplayCheckpoint]() == 16
    )
