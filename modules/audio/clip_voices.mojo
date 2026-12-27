"""Recorded clips of the audio world: the ones it holds, the voices that play them and the buses."""

from std.memory import OpaquePointer
from std.sys import size_of
from phx_audio.arena import AUDIO_ALIGN, AudioArena, PHX_AUD_ERR_FULL, align_up
from phx_audio.clips import BUS_MASTER, BUS_MUSIC, BUS_SFX, ClipId, ClipMixer, GainRamp

comptime AUDIO_CLIP_VOICES: Int = 32
comptime AUDIO_MAX_CLIPS: Int = 64
comptime AUDIO_CLIP_BYTES: Int = 32 * 1024 * 1024  # Decoded samples of all clips: 95 s of stereo at 44.1 kHz
comptime AUDIO_ERR_FULL: Int32 = PHX_AUD_ERR_FULL


enum AudioBus(TrivialRegisterPassable, Equatable):
    """Volume group of a sound. Music and effects both go through the master."""

    case master
    case music
    case sfx

    @always_inline
    def index(self) -> Int:
        match self:
            case AudioBus.master: return BUS_MASTER
            case AudioBus.music: return BUS_MUSIC
            case AudioBus.sfx: return BUS_SFX


struct ClipVoices(Copyable, Movable):
    """The mixer, the clips by the key that each one was loaded under, and the gain of the synthesized voices."""

    var mixer: ClipMixer
    var pages: Optional[OpaquePointer[MutUntrackedOrigin]]  # `AUDIO_CLIP_BYTES` for `samples`, from the first clip on
    var samples: AudioArena
    var keys: Array[UInt64, AUDIO_MAX_CLIPS]
    var loaded: Array[ClipId, AUDIO_MAX_CLIPS]  # The clip of each key, or the error that refused it
    var count: Int
    var synth_gain: GainRamp  # Of the tone, foley and modal voices, which the mixer never sees

    def __init__(out self):
        self.mixer = ClipMixer()
        self.pages = None
        self.samples = AudioArena()
        self.keys = Array[UInt64, AUDIO_MAX_CLIPS](fill=0)
        self.loaded = Array[ClipId, AUDIO_MAX_CLIPS](fill=ClipId(0))
        self.count = 0
        self.synth_gain = GainRamp()

    @staticmethod
    def required_bytes(block_frames: Int) -> Int:
        return align_up(size_of[Self](), AUDIO_ALIGN) + ClipMixer.required_bytes(
            block_frames, AUDIO_CLIP_VOICES, max_clips=AUDIO_MAX_CLIPS
        )

    def init_in_arena(mut self, mut arena: AudioArena, sample_rate: Int, block_frames: Int) -> Int32:
        """Starts without clips or voices and with every bus at full gain. Pages from an earlier start are reused."""
        self.samples.reset()
        self.count = 0
        self.synth_gain = GainRamp()
        return self.mixer.init_in_arena(arena, sample_rate, block_frames, AUDIO_CLIP_VOICES, max_clips=AUDIO_MAX_CLIPS)
