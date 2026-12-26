"""Foley one-shots of the audio world: the synthesizer bank and the place of each voice."""

from std.math import isfinite
from foley import FOLEY_MAX_VOICES, FoleyBank, FoleyKind
from math import TILE_WIDTH
from math.vec import Vec3f
from phx_audio.ambisonics import FoaBus
from .source_placement import distance_gain, encode_source


def foley_kind_from_u32(code: UInt32) -> FoleyKind:
    """Codes count the kinds in order from 0. Unknown ones sound like a footstep."""
    match code:
        case 1: return FoleyKind.jump
        case 2: return FoleyKind.land
        case 3: return FoleyKind.wall_thud
        case 4: return FoleyKind.pickup_chime
        case _: return FoleyKind.footstep


struct FoleyVoices(Copyable, Movable):
    """About 12 KB. It lives in the audio arena, since the whole state of the Player must fit 16 KiB."""

    var bank: FoleyBank
    var positions: Array[Vec3f, FOLEY_MAX_VOICES]

    def __init__(out self, sample_rate: Int):
        self.bank = FoleyBank(sample_rate)
        self.positions = Array[Vec3f, FOLEY_MAX_VOICES](fill=Vec3f(0.0, 0.0, 0.0))

    def play(
        mut self, kind: FoleyKind, pos: Vec3f, intensity: Float32, seed: UInt32, occlusion: Float32, listener: Vec3f
    ) -> Optional[Int]:
        """Returns the slot, or None for an argument out of range. With no free slot, the least audible voice stops."""
        var slot = self.bank.free_slot().or_else(-1)
        if slot < 0:
            slot = self._least_audible(listener)
        guard isfinite(pos.x + pos.y + pos.z) and self.bank.start(slot, kind, intensity, seed, occlusion) else:
            return None
        self.positions[slot] = pos
        return slot

    def _least_audible(self, listener: Vec3f) -> Int:
        var least = 0
        var least_level = Float64.max_finite
        for slot in range(FOLEY_MAX_VOICES):
            var level = Float64(self.bank.loudness(slot)) * distance_gain(self.positions[slot], listener)
            if level < least_level:
                least = slot
                least_level = level
        return least

    def render(
        mut self, foa: FoaBus, room_feed_addr: Int, signals_addr: Int, frames: Int, listener: Vec3f
    ) -> UInt32:
        """Encodes the next `frames` of each voice and returns how many sounded. `signals_addr` has room for 8 blocks."""
        var signals = Span(
            unsafe_ptr=Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=signals_addr), length=TILE_WIDTH * frames
        )
        var sounded: UInt32 = 0
        for first in range(0, FOLEY_MAX_VOICES, TILE_WIDTH):
            var playing = (self.bank.active >> UInt64(first)) & 0xFF
            if playing == 0:
                continue
            _ = self.bank.render_tile(first // TILE_WIDTH, signals)
            for lane in range(TILE_WIDTH):
                if (playing >> UInt64(lane)) & 1 == 1:
                    encode_source(foa, room_feed_addr, signals_addr + lane * frames * 4, frames, self.positions[first + lane], listener)
                    sounded += 1
        return sounded
