"""64 foley voices, each with its own wall filter and mono output. The owner places them in the world."""

from std.bit import count_trailing_zeros, pop_count
from math import PI, TILE_WIDTH, TileF32
from .dsp import BiquadTile, OnePoleTile, exp2_lanes
from .foley import FOLEY_CONTROL_FRAMES, MAX_OMEGA, FoleyKind, FoleyPatch, FoleyTile

comptime FOLEY_MAX_VOICES: Int = 64
comptime _OPEN_CUTOFF_HZ: Float32 = 20000.0
# 20 kHz in the open falls to 500 Hz behind a wall, which also takes half of the level.
comptime _OCCLUSION_OCTAVES: Float32 = 5.3219281
comptime _OCCLUDED_LEVEL_LOSS: Float32 = 0.5
# The slowest layer of every patch halves about this many times before the voice ends.
comptime _HALF_LIVES: Float32 = 14.0


struct _VoiceTile(Copyable, Movable):
    var synth: FoleyTile
    var muffle: OnePoleTile
    var wall: BiquadTile
    var intensity: TileF32
    var occlusion: TileF32

    def __init__(out self):
        self.synth = FoleyTile.silent()
        self.muffle = OnePoleTile()
        self.wall = BiquadTile.identity()
        self.intensity = TileF32(0.0)
        self.occlusion = TileF32(0.0)

    def clear(mut self, lane: Int):
        self.synth.clear(lane)
        self.muffle.state[lane] = 0.0
        self.wall.z1[lane] = 0.0
        self.wall.z2[lane] = 0.0
        self.intensity[lane] = 0.0

    @always_inline
    def level(self) -> TileF32:
        """What the walls let through."""
        return (-self.occlusion).fma(TileF32(_OCCLUDED_LEVEL_LOSS), TileF32(1.0))


struct FoleyBank(Copyable, Movable):
    """Synthesizes up to 64 one-shots into one mono signal each. Holds all of its state inline, about 11 KB."""

    var sample_rate: Float32
    var active: UInt64
    """Bit per slot that plays."""
    var _tiles: Array[_VoiceTile, FOLEY_MAX_VOICES // TILE_WIDTH]

    def __init__(out self, sample_rate: Int = 48000):
        """`sample_rate` clamps to 8000..192000 Hz."""
        self.sample_rate = Float32(min(max(sample_rate, 8000), 192000))
        self.active = 0
        self._tiles = Array[_VoiceTile, FOLEY_MAX_VOICES // TILE_WIDTH](fill=_VoiceTile())

    def active_voices(self) -> Int:
        return Int(pop_count(self.active))

    def free_slot(self) -> Optional[Int]:
        """The lowest free slot, or None when all 64 play."""
        return Optional(Int(count_trailing_zeros(~self.active))) if ~self.active != 0 else None

    def loudness(self, slot: Int) -> Float32:
        """Estimated level of the voice in `slot` now, to choose which one to replace. A free slot gives 0."""
        ref tile = self._tiles[slot // TILE_WIDTH]
        var lane = slot % TILE_WIDTH
        var elapsed = Float32(tile.synth.age[lane]) / Float32(tile.synth.duration[lane])
        return tile.intensity[lane] * tile.level()[lane] * exp2_lanes[1](elapsed * -_HALF_LIVES)

    def start(
        mut self, slot: Int, kind: FoleyKind, intensity: Float32 = 1.0, seed: UInt32 = 0, occlusion: Float32 = 0.0
    ) -> Bool:
        """Plays `kind` in `slot` from the next render on, in place of what played there.

        A voice gets louder and brighter as `intensity` goes from 0 to 1, and quieter and duller as `occlusion` goes
        from 0, in the open, to 1, behind a wall. Equal seeds give equal samples. Returns False and changes nothing
        when an argument is out of range.
        """
        guard (
            slot >= 0 and slot < FOLEY_MAX_VOICES
            and intensity >= 0.0 and intensity <= 1.0 and occlusion >= 0.0 and occlusion <= 1.0
        ) else:
            return False
        var lane = slot % TILE_WIDTH
        ref tile = self._tiles[slot // TILE_WIDTH]
        tile.clear(lane)
        tile.synth.start(lane, FoleyPatch.of(kind), intensity, seed, self.sample_rate)
        tile.intensity[lane] = intensity
        tile.occlusion[lane] = occlusion
        var open_omega = 2.0 * PI * _OPEN_CUTOFF_HZ / self.sample_rate
        var cutoff = min(exp2_lanes(tile.occlusion * -_OCCLUSION_OCTAVES) * open_omega, TileF32(MAX_OMEGA))
        tile.muffle.set_low_pass(cutoff)
        tile.wall.set_low_pass(cutoff)
        self.active |= UInt64(1) << UInt64(slot)
        return True

    def render_tile(mut self, tile: Int, signals: Span[mut=True, Float32, _]) -> Bool:
        """Overwrites `signals` with the next samples of slots `8 * tile` to `8 * tile + 7`, one mono signal after another.

        Returns False without writing when a signal does not hold a multiple of `FOLEY_CONTROL_FRAMES` frames.
        """
        guard len(signals) % (TILE_WIDTH * FOLEY_CONTROL_FRAMES) == 0 else:
            return False
        var frames = len(signals) // TILE_WIDTH
        ref voices = self._tiles[tile]
        var level = voices.level()
        for first in range(0, frames, FOLEY_CONTROL_FRAMES):
            voices.synth.begin_control_step()
            for i in range(first, first + FOLEY_CONTROL_FRAMES):
                var frame = voices.wall.step(voices.muffle.step(voices.synth.step())) * level
                for lane in range(TILE_WIDTH):
                    signals[lane * frames + i] = frame[lane]
            var finished = voices.synth.finished()
            if finished.reduce_or():
                for lane in range(TILE_WIDTH):
                    if finished[lane]:
                        voices.clear(lane)
                        self.active &= ~(UInt64(1) << UInt64(tile * TILE_WIDTH + lane))
        return True
