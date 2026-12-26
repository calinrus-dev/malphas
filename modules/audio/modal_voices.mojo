"""Modal impacts of the audio world: a few resonators per material, so that a new strike leaves the ringing ones in place."""

from std.math import ceil, exp, log
from std.sys import size_of
from math.vec import Vec3f
from phx_audio.ambisonics import FoaBus
from phx_audio.arena import AUDIO_ALIGN, AudioArena, PHX_AUD_OK, align_up, zero_bytes
from phx_audio.physics_synth import ModalSynthSimd
from .impact_material import ImpactMaterial
from .source_placement import distance_gain, encode_source

comptime AUDIO_MODAL_MODES: Int = 32
comptime AUDIO_IMPACT_MATERIALS: Int = 4
comptime MODAL_VOICES_PER_MATERIAL: Int = 4
comptime MODAL_MAX_VOICES: Int = AUDIO_IMPACT_MATERIALS * MODAL_VOICES_PER_MATERIAL
comptime _RING_NEPERS: Float64 = 6.907755278982137  # A voice stops 60 dB below its strike.


struct ModalVoices(Copyable, Movable):
    """The voices of material `m` start at `m * MODAL_VOICES_PER_MATERIAL`, and each has the partials of its material."""

    var synths: Array[ModalSynthSimd, MODAL_MAX_VOICES]
    var positions: Array[Vec3f, MODAL_MAX_VOICES]
    var ring_frames: Array[Int32, MODAL_MAX_VOICES]  # Length of the whole tail
    var frames_left: Array[Int32, MODAL_MAX_VOICES]  # 0 in a silent voice

    def __init__(out self):
        self.synths = Array[ModalSynthSimd, MODAL_MAX_VOICES](fill=ModalSynthSimd())
        self.positions = Array[Vec3f, MODAL_MAX_VOICES](fill=Vec3f(0.0, 0.0, 0.0))
        self.ring_frames = Array[Int32, MODAL_MAX_VOICES](fill=0)
        self.frames_left = Array[Int32, MODAL_MAX_VOICES](fill=0)

    @staticmethod
    def required_bytes() -> Int:
        return align_up(size_of[Self](), AUDIO_ALIGN) + MODAL_MAX_VOICES * ModalSynthSimd.required_bytes(AUDIO_MODAL_MODES)

    def init_in_arena(mut self, mut arena: AudioArena, sample_rate: Int) -> Int32:
        for voice in range(MODAL_MAX_VOICES):
            var material = Int32(voice // MODAL_VOICES_PER_MATERIAL)
            var rc = self.synths[voice].init_in_arena(arena, sample_rate, AUDIO_MODAL_MODES, material)
            if rc != PHX_AUD_OK:
                return rc
        return PHX_AUD_OK

    def silence(mut self):
        """Stops every tail and keeps the partials."""
        self.frames_left = Array[Int32, MODAL_MAX_VOICES](fill=0)

    def strike(mut self, material: ImpactMaterial, pos: Vec3f, velocity: Float64, pitch_scale: Float64, listener: Vec3f):
        """Rings the least audible voice of `material` at `pos`. That is a silent one, unless all of them ring."""
        var first = Int(material.to_i32()) * MODAL_VOICES_PER_MATERIAL
        var voice = first
        for other in range(first + 1, first + MODAL_VOICES_PER_MATERIAL):
            if self._level(other, listener) < self._level(voice, listener):
                voice = other
        ref synth = self.synths[voice]
        synth.reset()  # Or the last samples of its previous tail would ring on
        synth.strike(velocity, material.hit_position(), pitch_scale)
        self.positions[voice] = pos
        self.ring_frames[voice] = _ring_frames(synth)
        self.frames_left[voice] = self.ring_frames[voice]

    def _level(self, voice: Int, listener: Vec3f) -> Float64:
        """Estimated level at the listener now, to compare voices of one material."""
        if self.frames_left[voice] == 0:
            return 0.0
        var decay = _RING_NEPERS * (Float64(self.frames_left[voice]) / Float64(self.ring_frames[voice]) - 1.0)
        return Float64(self.synths[voice].exc_vel) * exp(decay) * distance_gain(self.positions[voice], listener)

    def render(mut self, foa: FoaBus, room_feed_addr: Int, mono_addr: Int, frames: Int, listener: Vec3f) -> UInt32:
        """Encodes the next `frames` of each tail from its own position and returns how many go on after them."""
        var ringing: UInt32 = 0
        for voice in range(MODAL_MAX_VOICES):
            var left = Int(self.frames_left[voice])
            if left == 0:
                continue
            var live = min(frames, left)  # The tail can end inside the block.
            zero_bytes(mono_addr, frames * 4)
            self.synths[voice].process_mono(mono_addr, live)
            encode_source(foa, room_feed_addr, mono_addr, frames, self.positions[voice], listener)
            self.frames_left[voice] = Int32(left - live)
            ringing += UInt32(live < left)
        return ringing


def _ring_frames(synth: ModalSynthSimd) -> Int32:
    """Frames until the slowest mode of a struck resonator has decayed by 60 dB."""
    var a2 = Pointer[Float32, ImmAnyOrigin](unsafe_from_address=synth.a2_addr)
    var min_a2 = Float32(0.0)  # a2 = -r^2 per sample
    for k in range(synth.num_modes):
        min_a2 = min(min_a2, a2[unsafe_offset=k])
    if min_a2 >= Float32(0.0):
        return 0
    return Int32(ceil(_RING_NEPERS / (-0.5 * log(-Float64(min_a2)))))
