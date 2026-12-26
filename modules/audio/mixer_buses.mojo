"""Freestanding mixer bus graph: bus routing, mute/solo, snapshot crossfades, sidechain ducking and distance curves.

One bus per `AudioBusKind`, rooted at `master`. The graph owns no sample memory and holds no pointers, so it
can be copied and survives a core reload. Every change of gain reaches the output through one slew-limited ramp.
"""

from std.math import copysign, exp, isfinite, log, sqrt

comptime BUS_COUNT: Int = 8
comptime BUS_MAX_GAIN: Float32 = 4.0
comptime BUS_GAIN_SLEW_PER_S: Float32 = 100.0  # Full scale in 10 ms
comptime SOFT_CLIP_KNEE: Float32 = 0.8

comptime _MASTER: Int = 0
comptime _NO_BUS: Int = -1
# Keeps every sum and square of input samples finite.
comptime _SAMPLE_LIMIT: Float32 = 1.0e6
comptime _W: Int = 8


enum AudioBusKind(TrivialRegisterPassable, Equatable):
    """The fixed set of mixer buses."""

    case master
    case sfx
    case music
    case dialogue
    case ambience
    case ui
    case foley
    case reverb_aux

    @always_inline
    def index(self) -> Int:
        """Position of the bus in the planar input of `AudioMixerGraph.process_block`."""
        match self:
            case .master: return _MASTER
            case .sfx: return 1
            case .music: return 2
            case .dialogue: return 3
            case .ambience: return 4
            case .ui: return 5
            case .foley: return 6
            case .reverb_aux: return 7


enum AttenuationModel(TrivialRegisterPassable, Equatable):
    """Gain over distance between `ref_dist` and `max_dist`."""

    case inverse_distance
    case linear_clamped
    case logarithmic
    case none


@always_inline
def _is_gain(gain: Float32) -> Bool:
    return gain >= 0.0 and gain <= BUS_MAX_GAIN


@always_inline
def _is_duration(seconds: Float32) -> Bool:
    return isfinite(seconds) and seconds >= 0.0


def compute_distance_attenuation(
    dist: Float32, ref_dist: Float32, max_dist: Float32, rolloff: Float32, model: AttenuationModel
) -> Float32:
    """
    Gain in `[0, 1]` for a source at `dist`: 1 up to `ref_dist`, constant from `max_dist` on.

    `inverse_distance` is `ref / (ref + rolloff * (d - ref))` and stays audible past `max_dist`. `linear_clamped`
    and `logarithmic` fall by `rolloff` over the range, evenly in distance and in log distance; a rolloff of 1
    ends in silence. A NaN argument gives silence, except under `none`, which ignores its arguments.
    """
    if model == AttenuationModel.none:
        return 1.0
    if dist != dist or ref_dist != ref_dist or max_dist != max_dist or rolloff != rolloff:
        return 0.0
    var near = min(max(ref_dist, Float32(1.0e-4)), Float32.max_finite)
    var far = min(max(max_dist, near), Float32.max_finite)
    var slope = min(max(rolloff, Float32(0.0)), Float32.max_finite)
    if dist <= near:
        return 1.0
    var d = min(dist, far)
    if model == AttenuationModel.inverse_distance:
        return near / (near + slope * (d - near))
    var t: Float32 = 1.0
    if d < far:
        if model == AttenuationModel.linear_clamped:
            t = (d - near) / (far - near)
        else:
            # Float64 avoids 0/0 -> NaN -> 0.0 when near and far are only a few Float32 ULPs apart.
            var ln_near = log(Float64(near))
            var denom = log(Float64(far)) - ln_near
            t = Float32((log(Float64(d)) - ln_near) / denom) if denom > 0.0 else Float32(1.0)
    return min(max(Float32(1.0) - slope * t, Float32(0.0)), Float32(1.0))


struct MixerSnapshot(Copyable, Movable):
    """Gain and mute per bus, applied on top of the faders. A new snapshot is neutral."""

    var name_hash: UInt64
    var _gains: Array[Float32, BUS_COUNT]
    var _muted: Array[Bool, BUS_COUNT]

    def __init__(out self, name_hash: UInt64):
        self.name_hash = name_hash
        self._gains = Array[Float32, BUS_COUNT](fill=1.0)
        self._muted = Array[Bool, BUS_COUNT](fill=False)

    def set_bus(mut self, bus: AudioBusKind, gain: Float32, muted: Bool = False) -> Bool:
        """Returns False and changes nothing if `gain` is outside `[0, BUS_MAX_GAIN]`."""
        if not _is_gain(gain):
            return False
        self._gains[bus.index()] = gain
        self._muted[bus.index()] = muted
        return True

    @always_inline
    def _target(self, bus: Int) -> Float32:
        return Float32(0.0) if self._muted[bus] else self._gains[bus]


struct BusState(Copyable, Movable):
    """Controls and ramp state of one bus."""

    var gain: Float32
    var muted: Bool
    var soloed: Bool
    var parent: Int
    var snapshot_from: Float32
    var snapshot_to: Float32
    var snapshot_gain: Float32
    var duck_source: Int
    var duck_threshold: Float32
    var duck_ratio: Float32
    var duck_attack_s: Float32
    var duck_release_s: Float32
    var duck_envelope: Float32
    var output_gain: Float32  # At the last frame mixed

    def __init__(out self, parent: Int):
        self.gain = 1.0
        self.muted = False
        self.soloed = False
        self.parent = parent
        self.snapshot_from = 1.0
        self.snapshot_to = 1.0
        self.snapshot_gain = 1.0
        self.duck_source = _NO_BUS
        self.duck_threshold = 1.0
        self.duck_ratio = 1.0
        self.duck_attack_s = 0.0
        self.duck_release_s = 0.0
        self.duck_envelope = 0.0
        self.output_gain = 0.0

    def _advance_duck(mut self, level: Float32, block_s: Float32) -> Float32:
        """Follows the sidechain RMS `level` over one block and returns the compressor gain."""
        var tau = self.duck_attack_s if level > self.duck_envelope else self.duck_release_s
        var keep = exp(-block_s / tau) if tau > 0.0 else Float32(0.0)
        self.duck_envelope = level + (self.duck_envelope - level) * keep
        if self.duck_ratio <= 1.0 or self.duck_envelope <= self.duck_threshold:
            return 1.0
        var ratio = Float64(self.duck_envelope) / Float64(self.duck_threshold)
        var gain = Float32(exp((Float64(1.0) / Float64(self.duck_ratio) - Float64(1.0)) * log(ratio)))
        return gain if isfinite(gain) else Float32(1.0)


@always_inline
def _clean[w: SIMDLength](v: SIMD[DType.float32, w]) -> SIMD[DType.float32, w]:
    """Replaces non-finite samples with silence and bounds the rest."""
    var finite = isfinite(v).select(v, SIMD[DType.float32, w](0.0))
    return finite.clamp(-_SAMPLE_LIMIT, _SAMPLE_LIMIT)


@always_inline
def _soft_clip[w: SIMDLength](v: SIMD[DType.float32, w]) -> SIMD[DType.float32, w]:
    """Identity up to the knee, then a rational curve with matching slope that approaches 1."""
    comptime room = Float32(1.0) - SOFT_CLIP_KNEE
    var safe = isfinite(v).select(v, SIMD[DType.float32, w](0.0))
    var mag = abs(safe)
    var u = (mag - SOFT_CLIP_KNEE) / room
    var bent = SOFT_CLIP_KNEE + room * (u / (Float32(1.0) + u))
    return mag.gt(SOFT_CLIP_KNEE).select(copysign(bent, safe), safe)


def _mean_square[o: ImmOrigin](samples: Span[Float32, o]) -> Float32:
    var ptr = samples.unsafe_ptr()
    var full = len(samples) // _W * _W
    var acc = SIMD[DType.float32, _W](0.0)
    for i in range(0, full, _W):
        var v = _clean(ptr.unsafe_load[width=_W](i))
        acc += v * v
    var total = acc.reduce_add()
    for i in range(full, len(samples)):
        var v = _clean(samples[i])
        total += v * v
    return total / Float32(len(samples))


def _mix_ramp[
    do: MutOrigin, so: ImmOrigin
](dst: Span[Float32, do], src: Span[Float32, so], start: Float32, end: Float32):
    """Adds stereo `src` to `dst`, moving the gain linearly from `start` to exactly `end` on the last frame."""
    var frames = len(dst) // 2
    var step = (end - start) / Float32(frames)
    var dst_ptr = dst.unsafe_ptr()
    var src_ptr = src.unsafe_ptr()
    var full = len(dst) // _W * _W
    var lane_frame = SIMD[DType.float32, _W](1.0, 1.0, 2.0, 2.0, 3.0, 3.0, 4.0, 4.0)
    for i in range(0, full, _W):
        var gain = end - step * (Float32(frames - i // 2) - lane_frame)
        dst_ptr.unsafe_store(i, dst_ptr.unsafe_load[width=_W](i) + _clean(src_ptr.unsafe_load[width=_W](i)) * gain)
    for i in range(full, len(dst), 2):
        var gain = end - step * Float32(frames - i // 2 - 1)
        dst[i] += _clean(src[i]) * gain
        dst[i + 1] += _clean(src[i + 1]) * gain


struct AudioMixerGraph(Copyable, Movable):
    """Eight buses routed as a tree into `master`. Every bus starts at unity and routed to `master`."""

    var sample_rate: Float32
    var active_snapshot: UInt64  # `name_hash` of the last snapshot applied, 0 before the first
    var _buses: Array[BusState, BUS_COUNT]
    var _order: Array[Int, BUS_COUNT]  # Parents before children
    var _fade_s: Float32
    var _fade_elapsed_s: Float32

    def __init__(out self, sample_rate: Int = 48000):
        self.sample_rate = Float32(max(sample_rate, 1))
        self.active_snapshot = 0
        self._buses = Array[BusState, BUS_COUNT](fill=BusState(_MASTER))
        self._buses[_MASTER].parent = _NO_BUS
        self._order = Array[Int, BUS_COUNT](fill=_MASTER)
        self._fade_s = 0.0
        self._fade_elapsed_s = 0.0
        self._sort_buses()

    def set_parent(mut self, bus: AudioBusKind, parent: AudioBusKind) -> Bool:
        """Routes `bus` into `parent`. Returns False if `bus` is `master` or the route would close a cycle."""
        var at = parent.index()
        while at != _NO_BUS:
            if at == bus.index():
                return False
            at = self._buses[at].parent
        self._buses[bus.index()].parent = parent.index()
        self._sort_buses()
        return True

    def set_gain(mut self, bus: AudioBusKind, gain: Float32) -> Bool:
        """Moves the fader. Returns False and changes nothing if `gain` is outside `[0, BUS_MAX_GAIN]`."""
        if not _is_gain(gain):
            return False
        self._buses[bus.index()].gain = gain
        return True

    def set_mute(mut self, bus: AudioBusKind, muted: Bool):
        """Silences the bus and everything routed into it."""
        self._buses[bus.index()].muted = muted

    def set_solo(mut self, bus: AudioBusKind, soloed: Bool):
        """While any bus is soloed, only soloed buses and those routed into them are heard. Mute wins over solo."""
        self._buses[bus.index()].soloed = soloed

    def set_ducking(
        mut self,
        bus: AudioBusKind,
        source: AudioBusKind,
        threshold: Float32,
        ratio: Float32,
        attack_s: Float32,
        release_s: Float32,
    ) -> Bool:
        """
        Compresses `bus` by `ratio` while the RMS level of `source` exceeds the linear `threshold`.

        The level includes the buses routed into `source` and their faders, but not the `master` fader or any
        ducking, so a muted source ducks nothing. Returns False and changes nothing on an invalid parameter.
        """
        if bus == source or not isfinite(threshold) or not isfinite(ratio):
            return False
        if threshold <= 0.0 or ratio < 1.0 or not _is_duration(attack_s) or not _is_duration(release_s):
            return False
        ref state = self._buses[bus.index()]
        state.duck_source = source.index()
        state.duck_threshold = threshold
        state.duck_ratio = ratio
        state.duck_attack_s = attack_s
        state.duck_release_s = release_s
        return True

    def clear_ducking(mut self, bus: AudioBusKind):
        self._buses[bus.index()].duck_source = _NO_BUS
        self._buses[bus.index()].duck_envelope = 0.0

    def apply_snapshot(mut self, snap: MixerSnapshot, fade_s: Float32) -> Bool:
        """Starts a linear crossfade from the current snapshot gains. Returns False if `fade_s` is invalid."""
        if not _is_duration(fade_s):
            return False
        for b in range(BUS_COUNT):
            self._buses[b].snapshot_from = self._buses[b].snapshot_gain
            self._buses[b].snapshot_to = snap._target(b)
        self.active_snapshot = snap.name_hash
        self._fade_s = fade_s
        self._fade_elapsed_s = 0.0
        self.advance_snapshot(0.0)
        return True

    def advance_snapshot(mut self, dt_s: Float32):
        """Advances the crossfade and lands exactly on the snapshot gains. Ignores an invalid `dt_s`."""
        if not _is_duration(dt_s):
            return
        self._fade_elapsed_s = min(self._fade_elapsed_s + dt_s, self._fade_s)
        var done = self._fade_elapsed_s >= self._fade_s
        for b in range(BUS_COUNT):
            ref bus = self._buses[b]
            if done:
                bus.snapshot_gain = bus.snapshot_to
            else:
                var t = self._fade_elapsed_s / self._fade_s
                bus.snapshot_gain = bus.snapshot_from + (bus.snapshot_to - bus.snapshot_from) * t

    def snapshot_gain(self, bus: AudioBusKind) -> Float32:
        """Snapshot contribution to the gain of `bus` at the current point of the crossfade."""
        return self._buses[bus.index()].snapshot_gain

    def effective_gain(self, bus: AudioBusKind) -> Float32:
        """Gain from `bus` to the master output at the last frame mixed, before the soft clip."""
        return self._buses[bus.index()].output_gain

    def process_block[
        so: ImmOrigin, do: MutOrigin
    ](mut self, bus_samples: Span[Float32, so], master_out: Span[Float32, do]) -> Bool:
        """
        Mixes one block of interleaved stereo into `master_out`, overwriting it.

        `bus_samples` holds `BUS_COUNT` consecutive blocks of `len(master_out)` samples, ordered by
        `AudioBusKind.index`. Buses without sound must be zeroed. Returns False and writes nothing if
        `master_out` is empty or odd, or if the sizes do not match.
        """
        var n = len(master_out)
        if n == 0 or n % 2 != 0 or len(bus_samples) != BUS_COUNT * n:
            return False
        var frames = Float32(n // 2)
        var targets = self._target_gains(bus_samples, n, frames / self.sample_rate)
        var max_change = BUS_GAIN_SLEW_PER_S * frames / self.sample_rate

        for i in range(n):
            master_out[i] = 0.0
        for b in range(BUS_COUNT):
            var start = self._buses[b].output_gain
            var end = targets[b]
            if abs(end - start) > max_change:
                end = start + (max_change if end > start else -max_change)
            self._buses[b].output_gain = end
            if start != 0.0 or end != 0.0:
                _mix_ramp(master_out, bus_samples[b * n : (b + 1) * n], start, end)

        var ptr = master_out.unsafe_ptr()
        var full = n // _W * _W
        for i in range(0, full, _W):
            ptr.unsafe_store(i, _soft_clip(ptr.unsafe_load[width=_W](i)))
        for i in range(full, n):
            master_out[i] = _soft_clip(master_out[i])
        return True

    def _target_gains[
        so: ImmOrigin
    ](mut self, bus_samples: Span[Float32, so], n: Int, block_s: Float32) -> Array[Float32, BUS_COUNT]:
        """Resolves faders, snapshot, mute, solo and ducking down the tree. Advances the duck envelopes."""
        var any_solo = False
        var any_duck = False
        for b in range(BUS_COUNT):
            any_solo = any_solo or self._buses[b].soloed
            any_duck = any_duck or self._buses[b].duck_source != _NO_BUS

        # Path gains leave out the master fader, which must not change how hard a sidechain ducks.
        var path = Array[Float32, BUS_COUNT](fill=1.0)
        var heard = Array[Bool, BUS_COUNT](fill=not any_solo)
        for i in range(BUS_COUNT):
            var b = self._order[i]
            ref bus = self._buses[b]
            heard[b] = heard[b] or bus.soloed
            if b != _MASTER:
                heard[b] = heard[b] or heard[bus.parent]
                path[b] = path[bus.parent] * self._fader(b)

        var energy = Array[Float32, BUS_COUNT](fill=0.0)
        if any_duck:
            for i in reversed(range(BUS_COUNT)):
                var b = self._order[i]
                if heard[b] and path[b] > 0.0:
                    energy[b] += _mean_square(bus_samples[b * n : (b + 1) * n]) * path[b] * path[b]
                if b != _MASTER:
                    energy[self._buses[b].parent] += energy[b]

        var duck = Array[Float32, BUS_COUNT](fill=1.0)
        var targets = Array[Float32, BUS_COUNT](fill=0.0)
        var master_fader = self._fader(_MASTER)
        for i in range(BUS_COUNT):
            var b = self._order[i]
            ref bus = self._buses[b]
            if bus.duck_source != _NO_BUS:
                duck[b] = bus._advance_duck(sqrt(energy[bus.duck_source]), block_s)
            if b != _MASTER:
                duck[b] *= duck[bus.parent]
            if heard[b]:
                targets[b] = path[b] * duck[b] * master_fader
        return targets^

    @always_inline
    def _fader(self, bus: Int) -> Float32:
        ref state = self._buses[bus]
        return Float32(0.0) if state.muted else state.gain * state.snapshot_gain

    def _sort_buses(mut self):
        var placed = Array[Bool, BUS_COUNT](fill=False)
        placed[_MASTER] = True
        self._order[0] = _MASTER
        var count = 1
        while count < BUS_COUNT:
            for b in range(BUS_COUNT):
                if not placed[b] and placed[self._buses[b].parent]:
                    placed[b] = True
                    self._order[count] = b
                    count += 1
