"""Recorded clips of the audio world: the ones it holds, the voices that play them and the buses."""

from std.math import sqrt
from std.memory import OpaquePointer
from std.sys import size_of
from std.utils import StaticTuple
from abi.host import StreamCompletion, StreamTable
from phx_audio.arena import AUDIO_ALIGN, AudioArena, PHX_AUD_ERR_FULL, PHX_AUD_ERR_OOM, PHX_AUD_OK, align_up, ptr_imm, ptr_mut
from phx_audio.clips import BUS_MASTER, BUS_MUSIC, BUS_SFX, ClipBank, ClipId, ClipMixer, GainRamp
from phx_audio.resampler import PolyphaseResampler, RESAMP_HALF
from phx_audio.voices import AudioClipDesc
from phx_audio.wav_mem import WavHeader
from .music_stream import MUSIC_DECK_BYTES, MUSIC_DECKS, MusicDeck

comptime AUDIO_CLIP_VOICES: Int = 32
comptime AUDIO_MAX_CLIPS: Int = 64
comptime AUDIO_CLIP_BYTES: Int = 32 * 1024 * 1024  # Decoded samples of all clips: 95 s of stereo at 44.1 kHz
comptime AUDIO_ERR_FULL: Int32 = PHX_AUD_ERR_FULL
comptime CLIP_PATH_BYTES: Int = 64  # With a zero at the end
comptime AUDIO_MUSIC_BYTES: Int = MUSIC_DECKS * MUSIC_DECK_BYTES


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
    var paths: Array[StaticTuple[UInt8, CLIP_PATH_BYTES], AUDIO_MAX_CLIPS]  # Empty for a clip without one, or if it is longer
    var count: Int
    var synth_gain: GainRamp  # Of the foley and modal voices, which the mixer never sees
    var decks: Array[MusicDeck, MUSIC_DECKS]
    var tracks: Int  # Started since the reset. The next one takes the deck that the last one did not
    var music_pages: Optional[OpaquePointer[MutUntrackedOrigin]]  # `AUDIO_MUSIC_BYTES` for the decks, from the first track on
    var stream: Optional[StreamTable]  # Of the host, also for the wait before the pages go

    def __init__(out self):
        self.mixer = ClipMixer()
        self.pages = None
        self.samples = AudioArena()
        self.keys = Array[UInt64, AUDIO_MAX_CLIPS](fill=0)
        self.loaded = Array[ClipId, AUDIO_MAX_CLIPS](fill=ClipId(0))
        self.paths = Array[StaticTuple[UInt8, CLIP_PATH_BYTES], AUDIO_MAX_CLIPS](fill=StaticTuple[UInt8, CLIP_PATH_BYTES](fill=0))
        self.count = 0
        self.synth_gain = GainRamp()
        self.decks = Array[MusicDeck, MUSIC_DECKS](fill=MusicDeck())
        self.tracks = 0
        self.music_pages = None
        self.stream = None

    @staticmethod
    def required_bytes(block_frames: Int) -> Int:
        return align_up(size_of[Self](), AUDIO_ALIGN) + ClipMixer.required_bytes(
            block_frames, AUDIO_CLIP_VOICES, max_clips=AUDIO_MAX_CLIPS + 1
        )

    def init_in_arena(mut self, mut arena: AudioArena, sample_rate: Int, block_frames: Int) -> Int32:
        """Starts without clips or voices and with every bus at full gain. Pages from an earlier start are reused."""
        self.samples.reset()
        self.count = 0
        self.synth_gain = GainRamp()
        self.tracks = 0
        for i in range(MUSIC_DECKS):
            self.decks[i].close()
            self.decks[i].unreported = False
        return self.mixer.init_in_arena(arena, sample_rate, block_frames, AUDIO_CLIP_VOICES, max_clips=AUDIO_MAX_CLIPS + 1)  # See `replace`

    def replace(mut self, slot: Int, header: WavHeader, wav: Span[UInt8, _]) -> Int32:
        """Puts a WAV that the mixer accepts in the slot of a loaded clip, through the spare one. Its voices go on at the
        same second. Without room for it once the old samples are gone, nothing changes."""
        var old = self.mixer.bank._clip_ptr(slot)[].desc
        var bytes = ClipBank.clip_bytes(old.num_frames, old.channels)
        var need = ClipBank.clip_bytes(header.num_frames, header.channels) + PolyphaseResampler.required_bytes(1)
        if self.samples.remaining_bytes() + bytes < need: return PHX_AUD_ERR_OOM
        var start = old.pcm_addr - RESAMP_HALF * old.channels * 4
        for at in range(start + bytes, self.samples.base_addr + self.samples.offset, AUDIO_ALIGN):
            ptr_mut[UInt8](at - bytes).unsafe_store(ptr_imm[UInt8](at).unsafe_load[width=AUDIO_ALIGN]())
        self.samples.offset -= bytes
        for i in range(self.mixer.bank.num_clips):
            ref clip = self.mixer.bank._clip_ptr(i)[]
            _move_down(clip.desc, clip.converter, start, bytes)
        for v in range(AUDIO_CLIP_VOICES):
            ref voice = self.mixer._voice_ptr(v)[]
            if self._plays_music(v): continue
            _move_down(voice.clip, voice.converter, start, bytes)
        _ = self.mixer.load_wav(self.samples, wav)  # The old slot still offers its filter.
        self.mixer.bank.num_clips -= 1
        var fresh = self.mixer.bank._clip_ptr(self.mixer.bank.num_clips)[]
        self.mixer.bank._clip_ptr(slot)[] = fresh
        var width = sqrt(Float32(fresh.desc.channels) / Float32(old.channels))  # The pan law differs for stereo.
        for v in range(AUDIO_CLIP_VOICES):
            ref voice = self.mixer._voice_ptr(v)[]
            if not voice.active or voice.clip.pcm_addr != 0 or self._plays_music(v): continue
            voice.frame = voice.frame * header.sample_rate // old.sample_rate
            voice.active = voice.clip.looping or voice.frame < header.num_frames
            voice.frame %= header.num_frames
            fresh.desc.looping = voice.clip.looping
            voice.clip = fresh.desc; voice.converter = fresh.converter
            voice.pan_l *= width; voice.pan_r *= width
        return PHX_AUD_OK

    def _plays_music(self, slot: Int) -> Bool:
        """Whether the voice reads the ring of a deck, which is outside of `samples`."""
        for i in range(MUSIC_DECKS):
            if Int(self.decks[i].voice.slot) == slot and self.decks[i].is_playing(self.mixer): return True
        return False

    def pump_music(mut self):
        """Decodes what the disk has read and asks for more. It never waits."""
        guard self.stream else:
            return
        self._take_reads(wait=False)
        for i in range(MUSIC_DECKS):
            self.decks[i].pump(self.mixer, self.stream.value(), UInt64(i))

    def finish_music_reads(mut self):
        """Waits until the queue has given every read buffer back."""
        while self.decks[0].reading or self.decks[1].reading:
            self._take_reads(wait=True)

    def _take_reads(mut self, wait: Bool):
        var reads = Array[StreamCompletion, MUSIC_DECKS](fill=StreamCompletion.empty())
        var table = self.stream.value()
        var count = table.wait(Span(reads)) if wait else table.poll(Span(reads))
        for i in range(Int(count)):
            self.decks[Int(reads[i].user_tag)].finish_read(self.mixer, reads[i])


def _move_down(mut clip: AudioClipDesc, mut filter: PolyphaseResampler, start: Int, bytes: Int):
    """Follows the arena when a block leaves it. A clip of that block gets the address 0."""
    if clip.pcm_addr > start:
        clip.pcm_addr = clip.pcm_addr - bytes if clip.pcm_addr > start + bytes else 0
    if filter.history_addr > start:
        filter.history_addr -= bytes; filter.table_addr -= bytes; filter.diff_addr -= bytes
