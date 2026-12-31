"""Loads and plays recorded clips, plays music from disk, and sets the volume of the buses."""

from abi.host import AllocPagesFn, StreamTable
from phx_audio.arena import AudioArena, PHX_AUD_ERR_FORMAT, PHX_AUD_ERR_NOT_READY, PHX_AUD_ERR_OOM
from phx_audio.clips import BUS_MASTER, BUS_SFX, ClipId, VoiceHandle
from phx_audio.wav_mem import _rd_u32_le, parse_wav_memory
from .audio import MalphasAudioWorld
from .clip_voices import (
    AUDIO_CLIP_BYTES, AUDIO_CLIP_VOICES, AUDIO_ERR_FULL, AUDIO_MAX_CLIPS, AUDIO_MUSIC_BYTES, CLIP_PATH_BYTES, AudioBus,
)
from .music_stream import MUSIC_DECK_BYTES, MUSIC_DECKS


def audio_find_clip(world: MalphasAudioWorld, key: UInt64) -> Optional[ClipId]:
    """The clip that was loaded as `key`, or the error that refused it. None while it can still be loaded."""
    guard world.clips else:
        return ClipId(PHX_AUD_ERR_NOT_READY)
    ref clips = world.clips.value()[]
    for i in range(clips.count):
        if clips.keys[i] == key:
            return clips.loaded[i]
    if clips.count == AUDIO_MAX_CLIPS:
        return ClipId(AUDIO_ERR_FULL)
    return None


def audio_load_wav_clip(
    mut world: MalphasAudioWorld, key: UInt64, wav: Span[UInt8, _], alloc_fn: AllocPagesFn, path: StringSpan = "",
) -> ClipId:
    """Decodes a mono or stereo PCM16 or Float32 WAV from memory, which the caller can release afterwards.

    `key` names the clip, such as the hash of its path. A key that was loaded before returns the same clip or error. The
    first clip allocates `AUDIO_CLIP_BYTES` for the samples of all of them. `audio_reset_playback` forgets the clips.
    A copy of `path` stays with the clip, also with a refused one, to reload it.
    """
    var known = audio_find_clip(world, key)
    if known:
        return known.value()
    ref clips = world.clips.value()[]
    if not clips.pages:
        clips.pages = alloc_fn(UInt64(AUDIO_CLIP_BYTES), 64)
        if clips.pages:
            clips.samples = AudioArena(Int(clips.pages.value()), AUDIO_CLIP_BYTES)
    var clip = clips.mixer.load_wav(clips.samples, wav)
    clips.keys[clips.count] = key
    clips.loaded[clips.count] = clip
    var name = path.as_bytes()
    for i in range(CLIP_PATH_BYTES):
        clips.paths[clips.count][i] = name[i] if i < len(name) and len(name) < CLIP_PATH_BYTES else 0
    clips.count += 1
    return clip


def audio_replace_wav_clip(mut world: MalphasAudioWorld, key: UInt64, wav: Span[UInt8, _]) -> Int32:
    """Gives the clip that was loaded as `key`, or refused, another WAV. Handles of its voices stay valid. A negative
    `PHX_AUD_ERR_*` code leaves the old version. Unlike a first load, it refuses a file that ends before its samples."""
    var known = audio_find_clip(world, key)
    var header = parse_wav_memory(Int(wav.unsafe_ptr()), len(wav))
    if not world.clips or not known or not header.is_ok() or header.channels > 2 or header.num_frames == 0: return PHX_AUD_ERR_FORMAT
    var size = _rd_u32_le(wav.unsafe_ptr().as_imm(), header.data_offset - 4)  # Encoders that stream leave 0xFFFFFFFF.
    if size != 0xFFFFFFFF and Int(size) > len(wav) - header.data_offset: return PHX_AUD_ERR_FORMAT
    ref clips = world.clips.value()[]
    if known.value().is_ok(): return clips.replace(Int(known.value().slot), header, wav)
    var clip = clips.mixer.load_wav(clips.samples, wav)
    for i in range(clips.count):
        if clip.is_ok() and clips.keys[i] == key: clips.loaded[i] = clip
    return clip.status()


def audio_play_clip(
    mut world: MalphasAudioWorld, clip: ClipId, bus: AudioBus, gain: Float32 = 1.0, pan: Float32 = 0.0,
    looping: Bool = False, fade_ms: Float32 = 0.0,
) -> VoiceHandle:
    """Plays a clip without a place in the world. `pan` goes from -1 (left) to 1 (right), and `fade_ms` fades it in.

    A refused clip gives a handle with the same error, and `AUDIO_ERR_FULL` also means that all voices are busy.
    """
    guard world.clips else:
        return VoiceHandle(PHX_AUD_ERR_NOT_READY, 0)
    guard clip.is_ok() else:
        return VoiceHandle(clip.slot, 0)
    ref mixer = world.clips.value()[].mixer
    var start = Float64(0.0) if fade_ms > 0.0 else Float64(gain)
    var voice = mixer.play_clip(clip, start, Float64(pan), bus.index(), looping)
    if fade_ms > 0.0:
        _ = mixer.fade_voice(voice, Float64(gain), Float64(fade_ms))
    world.active_voice_count = max(world.active_voice_count, 1)  # As in `audio_play_foley`
    return voice


def audio_play_music(
    mut world: MalphasAudioWorld, table: StreamTable, path: Span[UInt8, _], name_at: Int, key: UInt64, file_bytes: Int,
    gain: Float32, fade_ms: Float32, alloc_fn: AllocPagesFn,
) -> VoiceHandle:
    """Loops a WAV of any length on the music bus while `audio_tick_host` reads it through `table`.

    `path` is a C string whose part from `name_at` on names the file in the log. The deck keeps a copy. The first track
    allocates `AUDIO_MUSIC_BYTES`. Two tracks can sound at once, and a third one cuts the oldest.
    """
    guard world.clips else:
        return VoiceHandle(PHX_AUD_ERR_NOT_READY, 0)
    ref clips = world.clips.value()[]
    if not clips.music_pages:
        clips.music_pages = alloc_fn(UInt64(AUDIO_MUSIC_BYTES), 64)
        guard clips.music_pages else:
            return VoiceHandle(PHX_AUD_ERR_OOM, 0)
        for i in range(MUSIC_DECKS):
            clips.decks[i].memory = Int(clips.music_pages.value()) + i * MUSIC_DECK_BYTES
    ref deck = clips.decks[clips.tracks % MUSIC_DECKS]
    if deck.is_playing(clips.mixer):
        clips.mixer._voice_ptr(Int(deck.voice.slot))[].active = False
    var slot = 0
    while slot < AUDIO_CLIP_VOICES and clips.mixer._voice_ptr(slot)[].active:
        slot += 1
    if slot == AUDIO_CLIP_VOICES:
        return VoiceHandle(AUDIO_ERR_FULL, 0)
    clips.stream = table
    clips.tracks += 1
    deck.start(clips.mixer, slot, path, name_at, key, file_bytes)
    _ = clips.mixer.fade_voice(deck.voice, Float64(gain), Float64(fade_ms))
    world.active_voice_count = max(world.active_voice_count, 1)  # As in `audio_play_foley`
    return deck.voice


def audio_reload_music(mut world: MalphasAudioWorld, key: UInt64, file_bytes: Int) -> Bool:
    """Opens the changed file of the track `key` again, at the same second. False if no deck plays it."""
    var found = False
    if world.clips:
        ref clips = world.clips.value()[]
        for i in range(MUSIC_DECKS):
            if clips.decks[i].key == key and clips.decks[i].is_playing(clips.mixer):
                clips.decks[i].reload(clips.mixer, file_bytes)
                found = True
    return found


def audio_take_failed_music(mut world: MalphasAudioWorld) -> Optional[StaticString]:
    """The path of a track that could not be read, once per failure. The text lasts until another track takes its deck."""
    if world.clips:
        for i in range(MUSIC_DECKS):
            ref deck = world.clips.value()[].decks[i]
            if deck.unreported:
                deck.unreported = False
                var name = deck.name()
                var text = Span(unsafe_ptr=name.unsafe_ptr().as_imm().unsafe_origin_cast[ImmStaticOrigin](), length=len(name))
                return StaticString(unsafe_from_utf8=text)
    return None


def audio_stop_clip(mut world: MalphasAudioWorld, voice: VoiceHandle, fade_ms: Float32 = 5.0):
    """Fades a voice out. Nothing happens once it has ended, even if another clip took its place."""
    if world.clips:
        _ = world.clips.value()[].mixer.stop_voice(voice, Float64(fade_ms))


def audio_set_bus_gain(mut world: MalphasAudioWorld, bus: AudioBus, gain: Float32, fade_ms: Float32 = 10.0):
    """Sets a linear gain. The effects bus also carries foley and impacts, and the master carries everything."""
    if world.clips:
        _ = world.clips.value()[].mixer.set_bus_gain(bus.index(), Float64(gain), Float64(fade_ms))
        _follow_buses(world, bus, fade_ms)


def audio_set_bus_mute(mut world: MalphasAudioWorld, bus: AudioBus, muted: Bool, fade_ms: Float32 = 10.0):
    """Silences a bus or brings its gain back. What it carries goes on unheard."""
    if world.clips:
        _ = world.clips.value()[].mixer.set_bus_mute(bus.index(), muted, Float64(fade_ms))
        _follow_buses(world, bus, fade_ms)


def _follow_buses(mut world: MalphasAudioWorld, changed: AudioBus, fade_ms: Float32):
    """Takes the synthesized voices to the gain that a clip gets on the effects bus."""
    if changed == AudioBus.music:
        return
    ref clips = world.clips.value()[]
    var gain = clips.mixer._bus_ptr(BUS_SFX)[].ramp.target * clips.mixer._bus_ptr(BUS_MASTER)[].ramp.target
    clips.synth_gain.glide_to(gain, clips.mixer._fade_frames(Float64(fade_ms)))
