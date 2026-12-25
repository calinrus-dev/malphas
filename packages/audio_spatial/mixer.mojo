"""64-voice mixer: foley synthesis, wall occlusion, interaural delay and panning into stereo."""

from std.bit import count_trailing_zeros, pop_count
from math import PI, Quat, TILE_WIDTH, TileF32, Vec3f
from .dsp import BiquadTile, OnePoleTile, exp2_lanes, smooth_toward, soft_clip
from .foley import FOLEY_CONTROL_FRAMES, MAX_OMEGA, FoleyKind, FoleyPatch, FoleyTile
from .spatial import EmitterLanes, Listener3D, SpatialEmitter, spatialize

comptime MAX_VOICES: Int = 64
comptime _TILES: Int = MAX_VOICES // TILE_WIDTH
# Covers MAX_ITD_S at the highest sample rate.
comptime _DELAY_FRAMES: Int = 128
comptime _SILENT_EMITTER = SpatialEmitter(Vec3f(0.0, 0.0, 0.0), gain=0.0)
comptime _Bus = Array[TileF32, FOLEY_CONTROL_FRAMES]
comptime _GAIN_SMOOTHING_S: Float32 = 0.005
comptime _OCCLUSION_SMOOTHING_S: Float32 = 0.020
comptime _OPEN_CUTOFF_HZ: Float32 = 20000.0
# 20 kHz in the open falls to 500 Hz behind a wall.
comptime _OCCLUSION_OCTAVES: Float32 = 5.3219281


@fieldwise_init
struct VoiceHandle(TrivialRegisterPassable, Equatable):
    """Names one playback. It stops matching when the voice ends."""
    var slot: UInt32
    var generation: UInt32


struct _VoiceTile(Copyable, Movable):
    var synth: FoleyTile
    var emitters: EmitterLanes[TILE_WIDTH]
    var muffle: OnePoleTile
    var wall: BiquadTile
    var occlusion: TileF32
    var gain_left: TileF32
    var gain_right: TileF32
    var itd: TileF32  # Frames, signed as in SpatialCues
    var delay: Array[TileF32, _DELAY_FRAMES]

    def __init__(out self):
        self.synth = FoleyTile.silent()
        self.emitters = EmitterLanes[TILE_WIDTH](_SILENT_EMITTER)
        self.muffle = OnePoleTile()
        self.wall = BiquadTile.identity()
        self.occlusion = TileF32(0.0)
        self.gain_left = TileF32(0.0)
        self.gain_right = TileF32(0.0)
        self.itd = TileF32(0.0)
        self.delay = Array[TileF32, _DELAY_FRAMES](fill=TileF32(0.0))

    def clear(mut self, lane: Int):
        self.synth.clear(lane)
        self.emitters.set_lane(lane, _SILENT_EMITTER)
        self.muffle.state[lane] = 0.0
        self.wall.z1[lane] = 0.0
        self.wall.z2[lane] = 0.0
        self.gain_left[lane] = 0.0
        self.gain_right[lane] = 0.0
        for i in range(_DELAY_FRAMES):
            self.delay[i][lane] = 0.0

    @always_inline
    def delayed(self, cursor: Int, frames: TileF32) -> TileF32:
        """Each lane `frames` behind the sample at `cursor`, interpolated between neighbors."""
        comptime MASK = Int32(_DELAY_FRAMES - 1)
        var whole = frames.cast[DType.int32]()
        var lanes = SIMD[DType.int32, TILE_WIDTH](0, 1, 2, 3, 4, 5, 6, 7)
        var newer = ((Int32(cursor) - whole) & MASK) * Int32(TILE_WIDTH) + lanes
        var older = ((Int32(cursor) - whole - 1) & MASK) * Int32(TILE_WIDTH) + lanes
        var samples = self.delay.unsafe_ptr().unsafe_bitcast[Float32]()
        var a = samples.unsafe_gather(newer)
        var b = samples.unsafe_gather(older)
        return (frames - whole.cast[DType.float32]()).fma(b - a, a)


struct SpatialMixer(Copyable, Movable):
    """Plays foley one-shots around one listener. Holds all of its state inline, about 48 KB."""
    var listener: Listener3D
    var sample_rate: Float32
    var gain_rate: Float32
    var occlusion_rate: Float32
    var cursor: Int
    var active: UInt64  # Bit per slot
    var starting: UInt64  # Slots that have not rendered yet
    var generations: Array[UInt32, MAX_VOICES]
    var tiles: Array[_VoiceTile, _TILES]

    def __init__(out self, sample_rate: Int = 48000):
        """`sample_rate` clamps to 8000..192000 Hz."""
        self.listener = Listener3D(Vec3f(0.0, 0.0, 0.0), Quat.identity())
        self.sample_rate = Float32(min(max(sample_rate, 8000), 192000))
        self.gain_rate = 1.0 - exp2_lanes[1](-1.0 / (_GAIN_SMOOTHING_S * self.sample_rate))
        self.occlusion_rate = 1.0 - exp2_lanes[1](-Float32(FOLEY_CONTROL_FRAMES) / (_OCCLUSION_SMOOTHING_S * self.sample_rate))
        self.cursor = 0
        self.active = 0
        self.starting = 0
        self.generations = Array[UInt32, MAX_VOICES](fill=0)
        self.tiles = Array[_VoiceTile, _TILES](fill=_VoiceTile())

    def set_listener(mut self, listener: Listener3D) -> Bool:
        """Keeps the previous listener and returns False when `listener` is not valid."""
        guard listener.is_valid() else:
            return False
        self.listener = listener
        return True

    def play(
        mut self, kind: FoleyKind, emitter: SpatialEmitter, intensity: Float32 = 1.0, seed: UInt32 = 0
    ) -> Optional[VoiceHandle]:
        """Starts `kind` at the next `render`, louder and brighter as `intensity` goes from 0 to 1.

        Equal seeds give equal samples. Returns None when all voices are busy or an argument is out of range.
        """
        guard ~self.active != 0 and emitter.is_valid() and intensity >= 0.0 and intensity <= 1.0 else:
            return None
        var slot = Int(count_trailing_zeros(~self.active))
        var lane = slot % TILE_WIDTH
        ref tile = self.tiles[slot // TILE_WIDTH]
        tile.emitters.set_lane(lane, emitter)
        tile.synth.start(lane, FoleyPatch.of(kind), intensity, seed, self.sample_rate)
        self.active |= UInt64(1) << UInt64(slot)
        self.starting |= UInt64(1) << UInt64(slot)
        self.generations[slot] += 1
        return VoiceHandle(UInt32(slot), self.generations[slot])

    def is_playing(self, voice: VoiceHandle) -> Bool:
        return (
            voice.slot < UInt32(MAX_VOICES)
            and (self.active >> UInt64(voice.slot)) & 1 == 1
            and self.generations[Int(voice.slot)] == voice.generation
        )

    def active_voices(self) -> Int:
        return Int(pop_count(self.active))

    def update_emitter(mut self, voice: VoiceHandle, emitter: SpatialEmitter) -> Bool:
        """Moves or occludes a voice. Changes nothing and returns False if it has ended or `emitter` is not valid."""
        guard self.is_playing(voice) and emitter.is_valid() else:
            return False
        self.tiles[Int(voice.slot) // TILE_WIDTH].emitters.set_lane(Int(voice.slot) % TILE_WIDTH, emitter)
        return True

    def render(mut self, out_stereo: Span[mut=True, Float32, _]) -> Bool:
        """Overwrites `out_stereo` with interleaved frames inside [-1, 1].

        Returns False without writing when the frame count is not a multiple of `FOLEY_CONTROL_FRAMES`.
        """
        guard len(out_stereo) % (2 * FOLEY_CONTROL_FRAMES) == 0 else:
            return False
        for first in range(0, len(out_stereo), 2 * FOLEY_CONTROL_FRAMES):
            var left = _Bus(fill=TileF32(0.0))
            var right = _Bus(fill=TileF32(0.0))
            for t in range(_TILES):
                if (self.active >> UInt64(t * TILE_WIDTH)) & 0xFF != 0:
                    self._render_tile(t, left, right)
            for i in range(FOLEY_CONTROL_FRAMES):
                var frame = soft_clip(SIMD[DType.float32, 2](_sum_lanes(left[i]), _sum_lanes(right[i])))
                out_stereo[first + 2 * i] = frame[0]
                out_stereo[first + 2 * i + 1] = frame[1]
            self.cursor = (self.cursor + FOLEY_CONTROL_FRAMES) % _DELAY_FRAMES
        return True

    def _render_tile(mut self, t: Int, mut left: _Bus, mut right: _Bus):
        ref tile = self.tiles[t]
        var cues = spatialize(self.listener, tile.emitters)
        var itd = cues.itd_s * self.sample_rate
        for lane in range(TILE_WIDTH):
            var bit = UInt64(1) << UInt64(t * TILE_WIDTH + lane)
            if self.starting & bit != 0:
                self.starting &= ~bit
                tile.gain_left[lane] = cues.gain_left[lane]
                tile.gain_right[lane] = cues.gain_right[lane]
                tile.itd[lane] = itd[lane]
                tile.occlusion[lane] = tile.emitters.occlusion[lane]

        tile.occlusion = smooth_toward(tile.occlusion, tile.emitters.occlusion, self.occlusion_rate)
        var open_omega = 2.0 * PI * _OPEN_CUTOFF_HZ / self.sample_rate
        var cutoff = min(exp2_lanes(tile.occlusion * -_OCCLUSION_OCTAVES) * open_omega, TileF32(MAX_OMEGA))
        tile.muffle.set_low_pass(cutoff)
        tile.wall.set_low_pass(cutoff)
        tile.synth.begin_control_step(cues.pitch)

        for i in range(FOLEY_CONTROL_FRAMES):
            var direct = tile.wall.step(tile.muffle.step(tile.synth.step()))
            tile.delay[self.cursor + i] = direct
            tile.itd = smooth_toward(tile.itd, itd, self.gain_rate)
            tile.gain_left = smooth_toward(tile.gain_left, cues.gain_left, self.gain_rate)
            tile.gain_right = smooth_toward(tile.gain_right, cues.gain_right, self.gain_rate)
            var far = tile.delayed(self.cursor + i, abs(tile.itd))
            var from_right = tile.itd.gt(TileF32(0.0))
            left[i] = tile.gain_left.fma(from_right.select(far, direct), left[i])
            right[i] = tile.gain_right.fma(from_right.select(direct, far), right[i])

        var finished = tile.synth.finished()
        if finished.reduce_or():
            for lane in range(TILE_WIDTH):
                if finished[lane]:
                    tile.clear(lane)
                    self.active &= ~(UInt64(1) << UInt64(t * TILE_WIDTH + lane))


@always_inline
def _sum_lanes(v: TileF32) -> Float32:
    """Adds in a fixed order, unlike a horizontal reduction that LLVM may reassociate."""
    var q = v.slice[4, offset=0]() + v.slice[4, offset=4]()
    var d = q.slice[2, offset=0]() + q.slice[2, offset=2]()
    return d[0] + d[1]
