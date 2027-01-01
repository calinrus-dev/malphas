"""Recorded clips and bus volumes that a project system asks for, as an ECS resource. The host acts on them after the tick."""

from std.math import isfinite
from std.sys import size_of
from abi.host import HostIoTable
from audio import (
    AUDIO_CLIP_BYTES, AUDIO_CLIP_VOICES, AUDIO_ERR_FULL, AudioBus, ClipId, MalphasAudioWorld, VoiceHandle, audio_find_clip,
    audio_load_wav_clip, audio_play_clip, audio_play_music, audio_replace_wav_clip, audio_set_bus_gain, audio_set_bus_mute,
    audio_stop_clip, audio_take_failed_music,
)
from ecs import World
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.world import ecs_register_resource
from scene.gpu_slots import scene_resource
from scene.scene_refs import MeshAssetRef
from sim_runtime.joint_resource import _alloc_of, _free_of
from sim_runtime.project_manifest import _bytes_eq, project_file_path
from vfs.archive import MpakReader, mpak_open_span, vfs_fnv1a_64_span

comptime RESOURCE_CLIPS_HASH: UInt64 = 0x4D4C5048434C4950  # "MLPHCLIP"
comptime CLIP_CAPACITY: Int = 32


@fieldwise_init
struct ClipPlay(TrivialRegisterPassable):
    """One play of a clip, to stop it with `sim_stop_clip`. `NONE` is a play that the queue refused."""

    var number: UInt32

    comptime NONE: Self = Self(0)


enum ClipOp(TrivialRegisterPassable, Equatable):
    case play
    case stop
    case bus_gain
    case bus_mute


@fieldwise_init
struct ClipRequest(TrivialRegisterPassable):
    """One call of a project system. `op` tells which fields count."""

    var path: StaticString
    """Text in the library of the project, so a request must not outlive its tick."""
    var play: ClipPlay
    var ended: ClipPlay
    """What fades out: the play to stop, or the track before new music."""
    var gain: Float32
    var pan: Float32
    var fade_ms: Float32
    var op: ClipOp
    var bus: AudioBus
    var on: Bool
    """Whether a clip loops, or a bus is muted."""


struct ClipQueue(Copyable, Movable):
    """Requests of one tick, in order, and the voice that each play got from the host."""

    var count: Int
    var requests: Array[ClipRequest, CLIP_CAPACITY]
    var plays: UInt32
    """Number of the last play."""
    var music: ClipPlay
    var music_path: UInt64
    """Hash of the path that `music` plays."""
    var voices: Array[VoiceHandle, AUDIO_CLIP_VOICES]
    var voice_plays: Array[ClipPlay, AUDIO_CLIP_VOICES]
    """The last play of each voice."""
    var dropped: Bool
    """A request, a play or a file did not fit."""
    var reported: Bool
    """Whether `sim_clips_overflowed` has told the host."""

    def __init__(out self):
        self.count = 0
        self.requests = Array[ClipRequest, CLIP_CAPACITY](
            fill=ClipRequest("", ClipPlay.NONE, ClipPlay.NONE, 0.0, 0.0, 0.0, ClipOp.stop, AudioBus.master, False)
        )
        self.plays = 0
        self.music = ClipPlay.NONE
        self.music_path = 0
        self.voices = Array[VoiceHandle, AUDIO_CLIP_VOICES](fill=VoiceHandle(-1, 0))
        self.voice_plays = Array[ClipPlay, AUDIO_CLIP_VOICES](fill=ClipPlay.NONE)
        self.dropped = False
        self.reported = False

    def push(mut self, request: ClipRequest) -> Bool:
        """Returns False when the queue is full."""
        if self.count == CLIP_CAPACITY:
            self.dropped = True
            return False
        self.requests[self.count] = request
        self.count += 1
        return True


def sim_bind_clip_resource(mut ecs: World):
    """Publishes an empty queue. `sim_tick_project_systems` binds it before each tick, and the host drains it after."""
    if not sim_clips(ecs):
        if ecs_register_resource(ecs.raw_mut(), RESOURCE_CLIPS_HASH, size_of[ClipQueue]()) < 0: return  # No memory
        sim_clips(ecs).value()[] = ClipQueue()
    sim_clips(ecs).value()[].count = 0


def sim_clips(ref world: World) -> Optional[Pointer[ClipQueue, origin_of(world)]]:
    """The requests of this tick. None before the first one."""
    return scene_resource[ClipQueue](world, RESOURCE_CLIPS_HASH)


def sim_play_clip(
    mut world: World, path: StaticString, gain: Float32 = 1.0, pan: Float32 = 0.0, looping: Bool = False
) -> ClipPlay:
    """Plays a WAV of the project on the effects bus. `pan` goes from -1 (left) to 1 (right), and `gain` is linear.

    `path` starts at the project folder, such as `assets/door.wav`. In `assets/sounds.mpak/door.wav` it names an entry of a
    pack. The host reads the clip before its first play. Returns `NONE` when the queue is full or a number is not finite.
    """
    return _queue_play(world, path, ClipPlay.NONE, AudioBus.sfx, gain, pan, looping, 0.0)


def sim_play_music(mut world: World, path: StaticString, gain: Float32 = 1.0, fade_ms: Float32 = 500.0) -> ClipPlay:
    """Loops a WAV on the music bus, and fades it in while the track before it fades out.

    The track that already plays goes on, so a system can ask for its music in every tick. A call that returns `NONE`
    leaves it playing too.
    """
    var queue = sim_clips(world)
    guard queue else:
        return ClipPlay.NONE
    var before = queue.value()[].music
    var hash = vfs_fnv1a_64_span(path.as_bytes())
    if before.number != 0 and queue.value()[].music_path == hash:
        return before
    var play = _queue_play(world, path, before, AudioBus.music, gain, 0.0, True, fade_ms)
    if play.number != 0:
        sim_clips(world).value()[].music = play
        sim_clips(world).value()[].music_path = hash
    return play


def sim_stop_clip(mut world: World, play: ClipPlay, fade_ms: Float32 = 5.0) -> Bool:
    """Fades out one play, also of music. Returns False for `NONE`, with a full queue or when `fade_ms` is not finite."""
    guard play.number != 0 and _request(
        world, ClipRequest("", ClipPlay.NONE, play, 0.0, 0.0, fade_ms, ClipOp.stop, AudioBus.master, False)
    ) else:
        return False
    ref queue = sim_clips(world).value()[]
    if queue.music.number == play.number:
        queue.music = ClipPlay.NONE
    return True


def sim_set_bus_gain(mut world: World, bus: AudioBus, gain: Float32, fade_ms: Float32 = 10.0) -> Bool:
    """Sets the linear gain of a bus. Foley and impacts follow the effects bus, and everything follows the master.

    Returns False when the queue is full or a number is not finite. A restart brings every bus back to 1.
    """
    return _request(world, ClipRequest("", ClipPlay.NONE, ClipPlay.NONE, gain, 0.0, fade_ms, ClipOp.bus_gain, bus, False))


def sim_set_bus_mute(mut world: World, bus: AudioBus, muted: Bool, fade_ms: Float32 = 10.0) -> Bool:
    """Silences a bus, or gives it back the gain that it has. Its clips go on unheard. Otherwise as `sim_set_bus_gain`."""
    return _request(world, ClipRequest("", ClipPlay.NONE, ClipPlay.NONE, 0.0, 0.0, fade_ms, ClipOp.bus_mute, bus, muted))


def _queue_play(
    mut world: World, path: StaticString, before: ClipPlay, bus: AudioBus, gain: Float32, pan: Float32, looping: Bool,
    fade_ms: Float32,
) -> ClipPlay:
    var queue = sim_clips(world)
    guard queue else:
        return ClipPlay.NONE
    var play = ClipPlay(queue.value()[].plays + 1)
    guard _request(world, ClipRequest(path, play, before, gain, pan, fade_ms, ClipOp.play, bus, looping)) else:
        return ClipPlay.NONE
    sim_clips(world).value()[].plays = play.number
    return play


def _request(mut world: World, request: ClipRequest) -> Bool:
    var queue = sim_clips(world)
    guard queue and isfinite(request.gain + request.pan + request.fade_ms) else:
        return False
    return queue.value()[].push(request)


def sim_drain_clips(
    mut ecs: World, mut audio: MalphasAudioWorld, io: HostIoTable, root: Pointer[UInt8, ImmAnyOrigin]
) -> Int:
    """Carries out the requests of a project tick and empties the queue. The host calls it right after the tick, while the
    library that holds the paths is open. `root` is the folder of the project as a C string.

    Returns how many files could not be loaded, with the music that failed since the last tick. Their requests are now the
    first ones of `sim_clips(ecs)`, for the log. Each one comes up once.
    """
    var alloc_fn = _alloc_of(ecs)
    var free_fn = _free_of(ecs)
    var found = sim_clips(ecs)
    if not found:
        return 0
    ref queue = found.value()[]
    var refused = 0
    for i in range(queue.count):
        var request = queue.requests[i]
        match request.op:
            case ClipOp.play:
                _fade_out(audio, queue, request.ended, request.fade_ms)
                var key = vfs_fnv1a_64_span(request.path.as_bytes())
                var streams = _streams(io, request)
                var streamed = _stream_music(audio, io, root, request, key, alloc_fn) if streams else None
                if not streamed:
                    var clip = audio_find_clip(audio, key)
                    if streams and (not clip or not clip.value().is_ok()):
                        # The refusal has its own key and no path. Under those of the file, a reload would load the whole
                        # song once it appears.
                        key = ~key
                        clip = audio_find_clip(audio, key)
                    if not clip:
                        if streams: clip = audio_load_wav_clip(audio, key, request.path.as_bytes()[:0], alloc_fn)
                        else: clip = _load_clip(audio, io, root, request.path, key, alloc_fn, free_fn)
                        if not clip.value().is_ok():
                            queue.requests[refused] = request
                            refused += 1
                    streamed = audio_play_clip(
                        audio, clip.value(), request.bus, request.gain, request.pan, request.on, request.fade_ms
                    )
                var voice = streamed.value()
                if voice.is_ok():
                    queue.voices[Int(voice.slot)] = voice
                    queue.voice_plays[Int(voice.slot)] = request.play
                else:
                    queue.dropped = queue.dropped or voice.slot == AUDIO_ERR_FULL
                    if queue.music.number == request.play.number:
                        queue.music = ClipPlay.NONE  # The next `sim_play_music` tries again.
            case ClipOp.stop: _fade_out(audio, queue, request.ended, request.fade_ms)
            case ClipOp.bus_gain: audio_set_bus_gain(audio, request.bus, request.gain, request.fade_ms)
            case ClipOp.bus_mute: audio_set_bus_mute(audio, request.bus, request.on, request.fade_ms)
    queue.count = 0
    while refused < CLIP_CAPACITY:
        var failed = audio_take_failed_music(audio)
        if not failed: break
        queue.requests[refused].path = failed.value()
        refused += 1
    return refused


def _streams(io: HostIoTable, request: ClipRequest) -> Bool:
    """Whether music comes from disk: a loose file, and not an entry of a pack, on a host with a stream table."""
    var name = request.path.as_bytes()
    return request.bus == AudioBus.music and Bool(io.stream_table()) and _file_length(name) == len(name)


def _stream_music(
    mut audio: MalphasAudioWorld, io: HostIoTable, root: Pointer[UInt8, ImmAnyOrigin], request: ClipRequest, key: UInt64,
    alloc_fn: AllocPagesFn,
) -> Optional[VoiceHandle]:
    """Plays what `_streams` accepts. None for a file that is missing or gets no memory."""
    var file = project_file_path(root, request.path.as_bytes())
    var size = io.file_size(file.unsafe_ptr().as_imm())
    if size == 0: return None
    var folder = 0
    while folder < 240 and root[unsafe_offset=folder] != 0: folder += 1  # Matches project_file_path and avoids LLVM lowering to strlen.
    var voice = audio_play_music(
        audio, io.stream_table().value(), Span(file), folder + 1, key, Int(size), request.gain, request.fade_ms, alloc_fn
    )
    if voice.is_ok() or voice.slot == AUDIO_ERR_FULL: return voice
    return None


def _fade_out(mut audio: MalphasAudioWorld, queue: ClipQueue, play: ClipPlay, fade_ms: Float32):
    """Stops the voice of `play`. Without one, as in `NONE`, nothing happens."""
    for v in range(AUDIO_CLIP_VOICES):
        if queue.voice_plays[v].number == play.number:
            audio_stop_clip(audio, queue.voices[v], fade_ms)


def _load_clip(
    mut audio: MalphasAudioWorld, io: HostIoTable, root: Pointer[UInt8, ImmAnyOrigin], path: StringSpan, key: UInt64,
    alloc_fn: AllocPagesFn, free_fn: FreePagesFn, replaces: Bool = False,
) -> ClipId:
    """Reads a file of the project and decodes it, or its entry when the path goes on after a pack. What cannot be read
    counts as an empty WAV, which the mixer refuses. With `replaces`, that keeps the version loaded before."""
    var name = path.as_bytes()
    var file_len = _file_length(name)
    var file = project_file_path(root, name[:file_len])
    var size = io.file_size(file.unsafe_ptr().as_imm())
    var pages = alloc_fn(size, 64) if size > 0 and size <= UInt64(AUDIO_CLIP_BYTES) else None
    if not pages:
        return ClipId(-1) if replaces else audio_load_wav_clip(audio, key, name[:0], alloc_fn, path)
    var bytes = Span(unsafe_ptr=pages.value().unsafe_bitcast[UInt8](), length=Int(size))
    var wav = bytes.as_imm()
    if io.read_file(file.unsafe_ptr().as_imm(), bytes, size) != 0 or size != UInt64(len(bytes)):
        wav = wav[:0]
    elif file_len < len(name):
        var pack = MpakReader.empty()
        _ = mpak_open_span(wav, pack)  # One that does not open has no entries.
        wav = pack.slice_span_hash(wav, vfs_fnv1a_64_span(name[file_len + 1 :])).or_else(wav[:0])
    var clip = ClipId(audio_replace_wav_clip(audio, key, wav)) if replaces else audio_load_wav_clip(audio, key, wav, alloc_fn, path)
    free_fn(pages.value(), UInt64(len(bytes)))
    return clip


def sim_reload_clips(
    mut audio: MalphasAudioWorld, io: HostIoTable, root: Pointer[UInt8, ImmAnyOrigin], file: UInt64, alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn, streamed: Bool,
) -> Bool:
    """Reads the clips of a changed file again, whose path has the hash `file`. False if one keeps its last version. When a
    deck plays the file (`streamed`), a clip that is refused again, such as a whole song, is no failure."""
    var ok = True
    for i in range(audio.clips.value()[].count):
        var clip = MeshAssetRef(audio.clips.value()[].paths[i], 0, 0, 0)  # For its `file`
        if vfs_fnv1a_64_span(clip.file()[: _file_length(clip.file())]) == file:
            var optional = streamed and not audio.clips.value()[].loaded[i].is_ok()
            var fresh = _load_clip(audio, io, root, StringSpan(unsafe_from_utf8=clip.file()), audio.clips.value()[].keys[i], alloc_fn, free_fn, True)
            ok = ok and (optional or fresh.is_ok())
    return ok


def _file_length(path: Span[UInt8, _]) -> Int:
    """Length of the path up to the end of a pack, or of all of it when it names no entry."""
    for dot in range(len(path) - 6):
        if _bytes_eq(path[dot : dot + 6], ".mpak/"):
            return dot + 5
    return len(path)


def sim_clips_overflowed(mut ecs: World) -> Bool:
    """Whether a clip was not played because there were too many at once. True once per world, so that the host logs it once."""
    var found = sim_clips(ecs)
    if not found or not found.value()[].dropped or found.value()[].reported:
        return False
    found.value()[].reported = True
    return True
