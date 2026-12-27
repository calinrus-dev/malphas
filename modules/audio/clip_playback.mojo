"""Loads and plays recorded clips, and sets the volume of the buses."""

from abi.host import AllocPagesFn
from phx_audio.arena import AudioArena, PHX_AUD_ERR_NOT_READY
from phx_audio.clips import BUS_MASTER, BUS_SFX, ClipId, VoiceHandle
from .audio import MalphasAudioWorld
from .clip_voices import AUDIO_CLIP_BYTES, AUDIO_ERR_FULL, AUDIO_MAX_CLIPS, AudioBus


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


def audio_load_wav_clip(mut world: MalphasAudioWorld, key: UInt64, wav: Span[UInt8, _], alloc_fn: AllocPagesFn) -> ClipId:
    """Decodes a mono or stereo PCM16 or Float32 WAV from memory, which the caller can release afterwards.

    `key` names the clip, such as the hash of its path. A key that was loaded before returns the same clip or error. The
    first clip allocates `AUDIO_CLIP_BYTES` for the samples of all of them. `audio_reset_playback` forgets the clips.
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
    clips.count += 1
    return clip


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


def audio_stop_clip(mut world: MalphasAudioWorld, voice: VoiceHandle, fade_ms: Float32 = 5.0):
    """Fades a voice out. Nothing happens once it has ended, even if another clip took its place."""
    if world.clips:
        _ = world.clips.value()[].mixer.stop_voice(voice, Float64(fade_ms))


def audio_set_bus_gain(mut world: MalphasAudioWorld, bus: AudioBus, gain: Float32, fade_ms: Float32 = 10.0):
    """Sets a linear gain. The effects bus also carries tones, foley and impacts, and the master carries everything."""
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
