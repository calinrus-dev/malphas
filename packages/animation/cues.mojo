"""Timeline cue markers: sorted records on a clip and the ones a playback step crosses."""

from std.math import ceil, floor, isfinite
from std.sys import size_of


enum CurveWrap(TrivialRegisterPassable, Equatable):
    """How a clip continues outside its range."""

    case clamp
    case loop
    case ping_pong


comptime WRAP_CLAMP = CurveWrap.clamp
comptime WRAP_LOOP = CurveWrap.loop
comptime WRAP_PING_PONG = CurveWrap.ping_pong


enum CueKind(TrivialRegisterPassable, Equatable):
    """What a cue drives. `AnimCue.kind` stores its `to_u32` code."""

    case audio
    case vfx
    case gameplay
    case custom

    @always_inline
    def to_u32(self) -> UInt32:
        match self:
            case CueKind.audio: return 0
            case CueKind.vfx: return 1
            case CueKind.gameplay: return 2
            case CueKind.custom: return 3

    @staticmethod
    @always_inline
    def from_u32(code: UInt32) -> Self:
        """Codes without a case of their own read as `custom`."""
        match code:
            case 0: return CueKind.audio
            case 1: return CueKind.vfx
            case 2: return CueKind.gameplay
            case _: return CueKind.custom


struct AnimCue(Copyable, Movable, TrivialRegisterPassable):
    """32-byte cue record. The payloads belong to whoever handles the tag."""
    var tag_hash: UInt64
    var time_s: Float32
    var kind: UInt32
    var payload_u32: UInt32
    var payload_f32: Float32
    var clip: UInt32  # 0 for every clip, n + 1 for clip n

    def __init__(
        out self, tag_hash: UInt64, time_s: Float32, kind: UInt32, payload_u32: UInt32, payload_f32: Float32, clip: UInt32 = 0
    ):
        self.tag_hash = tag_hash; self.time_s = time_s; self.kind = kind
        self.payload_u32 = payload_u32; self.payload_f32 = payload_f32; self.clip = clip


struct AnimCueTrack[origin: MutOrigin](Copyable, Movable):
    """Cues sorted by time in caller-owned storage. Cues at the same time keep their insertion order."""
    var storage: Span[AnimCue, Self.origin]
    var count: Int

    def __init__(out self, storage: Span[AnimCue, Self.origin]):
        """Starts an empty track that holds up to `len(storage)` cues."""
        self.storage = storage
        self.count = 0

    def insert(mut self, cue: AnimCue) -> Bool:
        """Returns False when the storage is full or the time is negative or not finite."""
        if self.count >= len(self.storage) or not isfinite(cue.time_s) or cue.time_s < 0.0:
            return False
        var at = self._first_after(Float64(cue.time_s))
        for i in range(self.count, at, -1):
            self.storage[i] = self.storage[i - 1]
        self.storage[at] = cue
        self.count += 1
        return True

    def _first_from(self, time_s: Float64) -> Int:
        """Index of the first cue at or after `time_s`."""
        var lo = 0
        var hi = self.count
        while lo < hi:
            var mid = (lo + hi) >> 1
            if Float64(self.storage[mid].time_s) < time_s:
                lo = mid + 1
            else:
                hi = mid
        return lo

    def _first_after(self, time_s: Float64) -> Int:
        """Index of the first cue after `time_s`."""
        var lo = 0
        var hi = self.count
        while lo < hi:
            var mid = (lo + hi) >> 1
            if Float64(self.storage[mid].time_s) <= time_s:
                lo = mid + 1
            else:
                hi = mid
        return lo


def _collect_segment[to: MutOrigin, oo: MutOrigin](
    track: AnimCueTrack[to],
    start: Float64,
    end: Float64,
    duration: Float64,
    fire_at_end: Bool,
    out_cues: Span[AnimCue, oo],
    written: Int,
) -> Int:
    """Appends the cues from `start` up to `end`, in the direction of travel, and returns the new count.
    The cue at `end` is left for the next segment unless `fire_at_end` is set and `end` is an end of the clip."""
    var n = written
    if start < end:
        var stop = track._first_after(end) if fire_at_end and end == duration else track._first_from(end)
        for i in range(track._first_from(start), stop):
            if n == len(out_cues):
                break
            out_cues[n] = track.storage[i]
            n += 1
    elif start > end:
        var stop = track._first_from(end) if fire_at_end and end == 0.0 else track._first_after(end)
        for i in range(track._first_after(start) - 1, stop - 1, -1):
            if n == len(out_cues):
                break
            out_cues[n] = track.storage[i]
            n += 1
    return n


def collect_cues_in_step[to: MutOrigin, oo: MutOrigin](
    track: AnimCueTrack[to],
    prev_t: Float32,
    curr_t: Float32,
    duration: Float32,
    wrap: CurveWrap,
    out_cues: Span[AnimCue, oo],
) -> Int:
    """
    Writes the cues crossed from `prev_t` to `curr_t` in playback order and returns how many were written.

    Both times are playback times before wrapping: a 1 s loop that wraps from 0.9 s to 0.1 s passes 0.9 and 1.1.
    `curr_t < prev_t` plays backwards. A step fires the cue it starts on and leaves the one it stops on to
    the next step, so adjacent steps never repeat a cue. The end of a clamped clip or of a loop cycle fires on
    arrival instead, because no later step starts there. A ping-pong turn fires once, on the step that leaves it.

    Cues after `duration` never fire. Cues that do not fit in `out_cues` are dropped, latest first.
    """
    if not (isfinite(prev_t) and isfinite(curr_t) and isfinite(duration)) or duration <= Float32(1e-6):
        return 0
    if prev_t == curr_t or track.count == 0 or track.storage[0].time_s > duration:
        return 0
    # Float64 keeps the phase of long playback times, so both steps that share a time place it alike.
    var length = Float64(duration)
    var start = Float64(prev_t)
    var end = Float64(curr_t)
    if wrap == WRAP_CLAMP:
        return _collect_segment(
            track, min(max(start, 0.0), length), min(max(end, 0.0), length), length, True, out_cues, 0
        )

    var forward = start < end
    var ping_pong = wrap == WRAP_PING_PONG
    var cycle = floor(start / length) if forward else ceil(start / length) - 1.0
    var last = ceil(end / length) - 1.0 if forward else floor(end / length)
    var mirrored = ping_pong and cycle - 2.0 * floor(cycle * 0.5) != 0.0
    var enter = min(max(start - cycle * length, 0.0), length)
    var written = 0
    # Every whole cycle or pair of ping-pong cycles fires a cue, so a full `out_cues` bounds the loop.
    while written < len(out_cues):
        var is_last = cycle == last
        var leave = length if forward else 0.0
        if is_last:
            leave = min(max(end - cycle * length, 0.0), length)
        var a = length - enter if mirrored else enter
        var b = length - leave if mirrored else leave
        written = _collect_segment(track, a, b, length, not ping_pong, out_cues, written)
        if is_last:
            break
        cycle += 1.0 if forward else -1.0
        mirrored = ping_pong and not mirrored
        enter = 0.0 if forward else length
    return written


def verify_cue_layouts():
    comptime assert size_of[AnimCue]() == 32
