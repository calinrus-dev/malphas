"""Recorded clips and buses, from a WAV in memory to the mix and from a project system to the host."""

from std.benchmark import keep
from std.ffi import external_call
from std.math import isfinite, log10, sin
from std.memory import OpaquePointer, bitcast
from std.os import remove
from std.sys import CompilationTarget
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true
from std.utils import StaticTuple
from abi.host import (
    AudioTable, AudioTelemetry, FileEntry, FileTable, FrameState, HostIoTable, StreamCompletion, StreamReadDesc, StreamTable,
)
from audio import (
    AUDIO_BLOCK_FRAMES, AUDIO_CLIP_VOICES, AUDIO_ERR_FULL, AUDIO_MAT_METAL, AUDIO_MAX_CLIPS, AudioBus, MalphasAudioWorld,
    audio_find_clip, audio_load_wav_clip, audio_play_clip, audio_render_block, audio_replace_wav_clip, audio_reset_playback,
    audio_set_bus_gain, audio_set_bus_mute, audio_stop_clip, audio_tick_host, audio_trigger_modal_impact, audio_world_destroy,
    audio_world_init,
)
from ecs import World
from math.vec import Vec3f
from phx_audio.wav_mem import (
    decode_wav_memory_to_f32, encode_wav_f32_to_memory, parse_wav_memory, wav_encoded_size, write_wav_header_memory,
)
from scene.scene_runtime import scene_world_init
from sim_runtime import (
    CLIP_CAPACITY, ClipPlay, LiveFiles, sim_bind_clip_resource, sim_clips, sim_clips_overflowed, sim_drain_clips, sim_play_clip,
    sim_play_music, sim_set_bus_gain, sim_set_bus_mute, sim_stop_clip, sim_world_destroy,
)
from vfs.archive import MPAK_MAGIC, vfs_fnv1a_64_span, vfs_wr_u64_span


def _page_count() -> Optional[Pointer[Int64, MutUntrackedOrigin]]:
    """Bytes of pages in use while a test counts them. The callbacks have no context, so the address is in the environment."""
    var text = external_call["getenv", Int](StaticString("CLIP_TEST_PAGES\0").unsafe_ptr())
    if text == 0:
        return None
    return Pointer[Int64, MutUntrackedOrigin](unsafe_from_address=external_call["strtoll", Int](text, Int(0), Int32(10)))


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(64), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    var count = _page_count()
    if count:
        count.value()[] += Int64(size)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)
    var count = _page_count()
    if count:
        count.value()[] -= Int64(size)


def _read_file(
    path: Pointer[UInt8, ImmAnyOrigin], dst: OpaquePointer[MutUntrackedOrigin], cap: UInt64, size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    """As the hosts do: a file longer than `cap` gives -2 and its length."""
    var file = external_call["fopen", Int](path, StaticString("rb\0").unsafe_ptr())
    if file == 0:
        return -1
    _ = external_call["fseek", Int32](file, Int64(0), Int32(2))
    size[] = UInt64(external_call["ftell", Int64](file))
    _ = external_call["fseek", Int32](file, Int64(0), Int32(0))
    var fits = size[] <= cap
    if fits:
        _ = external_call["fread", UInt64](dst, UInt64(1), size[], file)
    _ = external_call["fclose", Int32](file)
    return 0 if fits else -2


def _write_file(path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin], size: UInt64, flags: UInt32) abi("C") -> Int32:
    return -1


def _tone() raises -> List[UInt8]:
    """WAV of 0.1 s of a 750 Hz sine. A cycle takes half a block, so each block has the same energy."""
    comptime FRAMES = 4800
    var pcm = List[Float32](length=FRAMES, fill=0.0)
    for i in range(FRAMES):
        pcm[i] = 0.25 * sin(Float32(i % 64) * 6.2831853 / 64.0)
    var wav = List[UInt8](length=wav_encoded_size(FRAMES, 1, 16), fill=0)
    var size = len(wav)
    assert_equal(encode_wav_f32_to_memory(Int(pcm.unsafe_ptr()), FRAMES, 1, 48000, 16, Int(wav.unsafe_ptr()), size), size)
    keep(pcm)
    return wav^


def _dry_world() raises -> MalphasAudioWorld:
    """Without reflections or reverb, so only the direct sound comes out."""
    var world = MalphasAudioWorld.empty()
    assert_equal(audio_world_init(world, _alloc, _free), Int32(0))
    world.env_probe.early_gain = 0.0; world.env_probe.late_gain = 0.0
    return world^


def _energy(mut world: MalphasAudioWorld, blocks: Int) raises -> Float64:
    """Of both ears over the next blocks."""
    var out = List[Float32](length=AUDIO_BLOCK_FRAMES * 2, fill=0.0)
    var sum = Float64(0.0)
    for _ in range(blocks):
        assert_equal(audio_render_block(world, Vec3f(0.0, 0.0, 0.0), 0.0, 0.0, Int(out.unsafe_ptr())), Int32(AUDIO_BLOCK_FRAMES))
        for i in range(len(out)):
            sum += Float64(out[i]) ** 2
    return sum


def _voices(world: MalphasAudioWorld) -> Int:
    return world.clips.value()[].mixer.active_voices()


def _drain(mut world: World, mut audio: MalphasAudioWorld) -> Int:
    """What a host does after the tick of a project whose folder is `build`."""
    var io = HostIoTable(_read_file, _write_file, 0, 0, 0)
    return sim_drain_clips(world, audio, io, StaticString("build\0").unsafe_ptr().as_unsafe_any_origin())


def _start(mut world: MalphasAudioWorld, source: Int, wav: List[UInt8]) raises:
    """Music, an effect, or an impact of the engine, which sounds on the effects bus."""
    if source == 2:
        _ = audio_trigger_modal_impact(world, AUDIO_MAT_METAL, Vec3f(0.0, 0.0, -1.0), 0.5)
    else:
        var clip = audio_load_wav_clip(world, 1, Span(wav), _alloc)
        _ = audio_play_clip(world, clip, AudioBus.music if source == 0 else AudioBus.sfx, looping=True)


def test_a_bus_turns_down_what_it_carries() raises:
    var wav = _tone()
    for source in range(3):
        for bus in [AudioBus.master, AudioBus.music, AudioBus.sfx]:
            var world = _dry_world()
            var full = _dry_world()  # An impact fades, so the same sound with every bus at full gain is the reference.
            _start(world, source, wav)
            _start(full, source, wav)
            var carried = bus == AudioBus.master or (bus == AudioBus.music) == (source == 0)
            audio_set_bus_gain(world, bus, 0.5)
            _ = _energy(world, 8)  # The gain takes 10 ms, and the limiter holds back 3 ms.
            _ = _energy(full, 8)
            var level = _energy(full, 8)
            assert_true(level > 0.01, String(level))
            assert_almost_equal(10.0 * log10(_energy(world, 8) / level), Float64(-6.02) if carried else Float64(0.0), atol=0.1)
            audio_set_bus_mute(world, bus, True)
            _ = _energy(world, 8)
            assert_equal(_energy(world, 8) == 0.0, carried)
            audio_world_destroy(world, _free)
            audio_world_destroy(full, _free)


def test_clips_and_voices_run_out_and_a_reset_starts_over() raises:
    var world = _dry_world()
    var wav = _tone()
    var tone = audio_load_wav_clip(world, 1, Span(wav), _alloc)
    assert_true(tone.is_ok())
    # A key keeps its clip or its error, whatever comes with it later.
    assert_equal(audio_load_wav_clip(world, 1, Span(wav)[1:], _alloc).slot, tone.slot)
    var refused = audio_load_wav_clip(world, 2, Span(wav)[1:], _alloc)
    assert_false(refused.is_ok())
    assert_equal(audio_load_wav_clip(world, 2, Span(wav), _alloc).slot, refused.slot)
    assert_equal(audio_play_clip(world, refused, AudioBus.sfx).slot, refused.slot)
    for key in range(3, AUDIO_MAX_CLIPS + 1):
        assert_true(audio_load_wav_clip(world, UInt64(key), Span(wav), _alloc).is_ok())
    assert_equal(audio_load_wav_clip(world, 0, Span(wav), _alloc).slot, AUDIO_ERR_FULL)

    for i in range(AUDIO_CLIP_VOICES + 1):
        var voice = audio_play_clip(world, tone, AudioBus.sfx, looping=True)
        assert_equal(voice.slot, Int32(i) if i < AUDIO_CLIP_VOICES else AUDIO_ERR_FULL)
    _ = _energy(world, 8)
    assert_equal(world.active_voice_count, UInt32(AUDIO_CLIP_VOICES))
    # Without the limiter they would add up to 5.7.
    assert_true(world.last_peak_lin > 0.5 and world.last_peak_lin < 0.8913, String(world.last_peak_lin))

    audio_set_bus_gain(world, AudioBus.master, 0.0)
    audio_reset_playback(world)
    assert_equal(_energy(world, 8), 0.0)
    assert_equal(world.active_voice_count, UInt32(0))
    assert_true(not audio_find_clip(world, 1))
    # Every bus is back at full gain, for synthesized voices and for clips.
    _start(world, 2, wav)
    assert_true(_energy(world, 8) > 0.01)
    audio_reset_playback(world)
    tone = audio_load_wav_clip(world, 1, Span(wav), _alloc)
    _ = audio_play_clip(world, tone, AudioBus.music)
    assert_true(_energy(world, 8) > 1.0)
    audio_world_destroy(world, _free)


def _wave(period: Int, frames: Int, rate: Int = 48000) raises -> List[UInt8]:
    """A mono WAV of a sine that takes `period` frames for a cycle."""
    var pcm = List[Float32](length=frames, fill=0.0)
    for i in range(frames):
        pcm[i] = 0.25 * sin(Float32(i % period) * 6.2831853 / Float32(period))
    var wav = List[UInt8](length=wav_encoded_size(frames, 1, 16), fill=0)
    var size = len(wav)
    assert_equal(encode_wav_f32_to_memory(Int(pcm.unsafe_ptr()), frames, 1, rate, 16, Int(wav.unsafe_ptr()), size), size)
    keep(pcm)
    return wav^


def _used(world: MalphasAudioWorld) -> Int:
    return world.clips.value()[].samples.used_bytes()


def test_a_new_version_of_a_clip_takes_its_place() raises:
    var world = _dry_world()
    var first = _wave(64, 4800)
    var slower = _wave(48, 3000, 44100)
    var tone = audio_load_wav_clip(world, 1, Span(first), _alloc)
    var other = audio_load_wav_clip(world, 2, Span(slower), _alloc)
    var loop = audio_play_clip(world, tone, AudioBus.sfx, looping=True)
    for step in range(100):
        var version = _wave(32, 4901 + step)
        assert_equal(audio_replace_wav_clip(world, 1, Span(version)), 0)
        assert_equal(audio_replace_wav_clip(world, 2, Span(slower)), 0)
        _ = _energy(world, 1)
    assert_equal(audio_find_clip(world, 1).value().slot, tone.slot)
    assert_true(world.clips.value()[].mixer.is_playing(loop))

    var fresh = _dry_world()
    var last = _wave(32, 5000)
    var again = audio_load_wav_clip(fresh, 1, Span(last), _alloc)
    var same = audio_load_wav_clip(fresh, 2, Span(slower), _alloc)
    assert_equal(_used(world), _used(fresh))
    audio_stop_clip(world, loop, 0.0)
    _ = _energy(world, 40)  # Both worlds start from silence.
    _ = _energy(fresh, 40)
    _ = audio_play_clip(world, tone, AudioBus.sfx); _ = audio_play_clip(world, other, AudioBus.sfx)
    _ = audio_play_clip(fresh, again, AudioBus.sfx); _ = audio_play_clip(fresh, same, AudioBus.sfx)
    var level = _energy(fresh, 8)
    assert_true(level > 0.01, String(level))
    assert_almost_equal(_energy(world, 8), level, atol=1e-4)

    # A file that its writer has not finished, or that is no WAV, changes nothing.
    var used = _used(world)
    var wav = _wave(64, 9600)
    assert_true(audio_replace_wav_clip(world, 1, Span(wav)[: len(wav) // 2]) < 0)
    assert_true(audio_replace_wav_clip(world, 1, Span(wav)[1:]) < 0)
    assert_true(audio_replace_wav_clip(world, 1, Span(wav)[:0]) < 0)
    assert_equal(_used(world), used)
    for i in range(40, 44):  # Encoders that stream leave this size.
        wav[i] = 0xFF
    assert_equal(audio_replace_wav_clip(world, 1, Span(wav)), 0)

    # The voice of a one-shot ends with a version that is shorter than what it has played.
    var shot = audio_play_clip(world, tone, AudioBus.sfx)
    _ = _energy(world, 8)
    var short = _wave(64, 256)
    assert_equal(audio_replace_wav_clip(world, 1, Span(short)), 0)
    assert_false(world.clips.value()[].mixer.is_playing(shot))
    audio_world_destroy(world, _free)
    audio_world_destroy(fresh, _free)


def test_clips_are_replaced_when_the_bank_or_the_arena_is_full() raises:
    var world = _dry_world()
    var wav = _tone()
    for key in range(1, AUDIO_MAX_CLIPS + 1):
        assert_true(audio_load_wav_clip(world, UInt64(key), Span(wav), _alloc).is_ok())
    for key in range(1, AUDIO_MAX_CLIPS + 1):
        assert_equal(audio_replace_wav_clip(world, UInt64(key), Span(wav)), 0)
    audio_reset_playback(world)

    comptime FRAMES = 5 * 1024 * 1024  # 20 MiB once decoded, so that two do not fit
    var big = List[UInt8](length=wav_encoded_size(FRAMES, 1, 16), fill=0)
    assert_equal(write_wav_header_memory(Int(big.unsafe_ptr()), len(big), 48000, 1, 16, 2 * FRAMES), 44)
    assert_true(audio_load_wav_clip(world, 1, Span(big), _alloc).is_ok())
    assert_false(audio_load_wav_clip(world, 2, Span(big), _alloc).is_ok())
    for _ in range(2):
        assert_equal(audio_replace_wav_clip(world, 1, Span(big)), 0)
    assert_true(audio_replace_wav_clip(world, 2, Span(big)) < 0)
    audio_world_destroy(world, _free)


def _list_files(
    root: Pointer[UInt8, ImmAnyOrigin], folder: Pointer[UInt8, ImmAnyOrigin], entries: Optional[Pointer[FileEntry, MutUntrackedOrigin]],
    capacity: UInt32,
) abi("C") -> Int32:
    """The folder `build` with the one file of the test below. Its size alone tells its versions apart."""
    var size = UInt64(0)
    var rc = _read_file(
        StaticString("build/clip_live.wav\0").unsafe_ptr(), entries.value().unsafe_bitcast[NoneType](), 0,
        Pointer(to=size).unsafe_origin_cast[MutUntrackedOrigin](),
    )
    keep(size)
    var entry = FileEntry(StaticTuple[UInt8, 64](fill=0), size, 1)
    var name = StaticString("clip_live.wav").as_bytes()
    for i in range(len(name)):
        entry.name[i] = name[i]
    entries.value()[] = entry
    return 0 if rc == -1 else 1


def test_a_changed_file_loads_once_it_is_complete() raises:
    var root = StaticString("build\0").unsafe_ptr().as_unsafe_any_origin()
    var words = Array[UInt64, 4](fill=UInt64(Int(root)))  # Only `list_files_fn` may be called.
    var files = Pointer(to=words).unsafe_bitcast[FileTable]()[]
    files.list_files_fn = _list_files
    var io = HostIoTable(_read_file, _write_file, 0, 0, 0, UInt64(Int(Pointer(to=files))))
    var frame = _frame()
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var audio = _dry_world()
    var world = World.empty(); var authored = World.empty()
    assert_equal(scene_world_init(world, _alloc, 1, 64, _free), Int32(0))
    sim_bind_clip_resource(world)
    _ = sim_play_music(world, "clip_live.wav")
    assert_equal(_drain(world, audio), 1)  # The file does not exist yet.

    var live = LiveFiles()
    var wav = _wave(64, 4800)
    # What the disk holds from a time on, and the notes that follow: a missing file appears, one half of a version, which
    # is refused once, then all of it, the same file again and none.
    var notes = List[String]()
    var steps: List[Int] = [0, len(wav), len(wav) // 2, len(wav), len(wav), -1]
    for step in steps:
        if step > 0:
            with open("build/clip_live.wav", "w") as f:
                f.write_bytes(Span(wav)[:step])
        elif step < 0:
            remove("build/clip_live.wav")
        for _ in range(20):
            frame.time_seconds += 0.05
            assert_true(not live.reload(world, authored, audio, frame, root, True, _alloc, _free))
            if live.note.view():
                notes.append(String(live.note.view()))
                assert_equal(live.failed, step == len(wav) // 2)
                if len(notes) == 1:  # The failed music request must be accepted once the file appears.
                    _ = sim_play_music(world, "clip_live.wav", fade_ms=0.0)
                    assert_equal(_drain(world, audio), 0)
                    assert_equal(_voices(audio), 1)
                    assert_true(_energy(audio, 2) > 0)
        assert_false(live.settling)  # The host can sleep.
    assert_equal(len(notes), 3)
    assert_equal(notes[0], "Reloaded clip_live.wav")
    assert_true(notes[1].startswith("clip_live.wav keeps its last version: "))
    assert_equal(notes[2], "Reloaded clip_live.wav")

    # Without polling, a check waits for a reason.
    var longer = _wave(64, 6000)
    with open("build/clip_live.wav", "w") as f:
        f.write_bytes(longer)
    for _ in range(20):
        frame.time_seconds += 0.05
        _ = live.reload(world, authored, audio, frame, root, False, _alloc, _free)
        assert_false(live.settling)
    live.woken = True
    _ = live.reload(world, authored, audio, frame, root, False, _alloc, _free)
    assert_true(live.settling)
    frame.time_seconds += 0.05
    _ = live.reload(world, authored, audio, frame, root, False, _alloc, _free)
    assert_equal(live.note.view(), "")
    frame.time_seconds += 0.06
    _ = live.reload(world, authored, audio, frame, root, False, _alloc, _free)
    assert_equal(live.note.view(), "Reloaded clip_live.wav")
    assert_false(live.settling)

    remove("build/clip_live.wav")
    keep(words); keep(files); keep(io)
    audio_world_destroy(audio, _free)
    sim_world_destroy(world, _free)


def _pack(name: StaticString, data: List[UInt8]) -> List[UInt8]:
    """An archive of one entry: the header, its table and the bytes."""
    var out = List[UInt8](length=96, fill=0)
    var entry = [vfs_fnv1a_64_span(name.as_bytes()), UInt64(96), UInt64(len(data)), UInt64(0)]
    for i in range(4): _ = vfs_wr_u64_span(Span(out), 64 + 8 * i, entry[i])
    var header = [
        MPAK_MAGIC, UInt64(1), UInt64(1), UInt64(64), UInt64(96), UInt64(96 + len(data)), vfs_fnv1a_64_span(Span(out)[64:].as_imm()),
    ]
    for i in range(7): _ = vfs_wr_u64_span(Span(out), 8 * i, header[i])
    out.extend(Span(data))
    return out^


def test_a_project_plays_its_files_and_the_entries_of_its_packs() raises:
    var wav = _tone()
    with open("build/clip_tone.wav", "w") as f:
        f.write_bytes(wav)
    with open("build/clip_pack.mpak", "w") as f:
        f.write_bytes(_pack("hit.wav", wav))

    var audio = _dry_world()
    var world = World.empty()
    assert_equal(scene_world_init(world, _alloc, 1, 64, _free), Int32(0))
    assert_equal(sim_play_clip(world, "clip_tone.wav").number, UInt32(0))  # No project has ticked yet.
    sim_bind_clip_resource(world)

    var loop = sim_play_clip(world, "clip_tone.wav", looping=True)
    _ = sim_play_clip(world, "clip_pack.mpak/hit.wav", 0.5, -1.0)
    _ = sim_play_clip(world, "clip_pack.mpak/none.wav")
    _ = sim_play_clip(world, "none.wav")
    assert_equal(_drain(world, audio), 2)  # The host logs both.
    assert_true(sim_clips(world).value()[].requests[0].path == "clip_pack.mpak/none.wav")
    assert_true(sim_clips(world).value()[].requests[1].path == "none.wav")
    assert_equal(_voices(audio), 2)
    _ = sim_play_clip(world, "none.wav")
    assert_equal(_drain(world, audio), 0)  # Once is enough.
    _ = _energy(audio, 40)  # The entry of the pack lasts 0.1 s, and the loop goes on.
    assert_equal(_voices(audio), 1)
    assert_true(sim_stop_clip(world, loop, 0.0))
    _ = _drain(world, audio)
    assert_equal(_voices(audio), 0)

    # Music that finds every voice busy plays once the project asks for it again.
    for _ in range(AUDIO_CLIP_VOICES):
        _ = sim_play_clip(world, "clip_tone.wav")
    _ = _drain(world, audio)
    _ = sim_play_music(world, "clip_tone.wav")
    _ = _drain(world, audio)
    assert_true(sim_clips(world).value()[].dropped)
    sim_clips(world).value()[].dropped = False
    _ = _energy(audio, 40)
    assert_equal(_voices(audio), 0)

    # Asking for the track that already plays changes nothing. Another one takes its place in 0.5 s.
    var first = sim_play_music(world, "clip_tone.wav")
    assert_equal(sim_play_music(world, "clip_tone.wav").number, first.number)
    assert_equal(sim_clips(world).value()[].count, 1)
    _ = _drain(world, audio)
    assert_equal(_voices(audio), 1)
    var second = sim_play_music(world, "clip_pack.mpak/hit.wav")
    assert_true(second.number > first.number)
    _ = _drain(world, audio)
    assert_equal(_voices(audio), 2)
    _ = _energy(audio, 200)
    assert_equal(_voices(audio), 1)
    assert_true(sim_stop_clip(world, second))
    var third = sim_play_music(world, "clip_pack.mpak/hit.wav")
    assert_true(third.number > second.number)
    _ = _drain(world, audio)

    var nan = Float32(0.0) / Float32(0.0)
    assert_equal(sim_play_clip(world, "clip_tone.wav", nan).number, UInt32(0))
    assert_false(sim_set_bus_gain(world, AudioBus.sfx, 1.0, nan))
    assert_false(sim_clips_overflowed(world))
    for i in range(CLIP_CAPACITY + 1):
        assert_equal(sim_set_bus_mute(world, AudioBus.master, True), i < CLIP_CAPACITY)
    assert_true(sim_clips_overflowed(world))
    assert_false(sim_clips_overflowed(world))
    # A track that does not fit leaves the one that plays, which the next one can then still end.
    assert_equal(sim_play_music(world, "clip_tone.wav").number, UInt32(0))
    assert_equal(sim_play_music(world, "clip_pack.mpak/hit.wav").number, third.number)
    _ = _drain(world, audio)
    _ = _energy(audio, 8)
    assert_equal(_energy(audio, 8), 0.0)

    remove("build/clip_tone.wav")
    remove("build/clip_pack.mpak")
    audio_world_destroy(audio, _free)
    sim_world_destroy(world, _free)


comptime NEVER: Int = 1 << 30
comptime TICK_FRAMES: Int = 1024  # What `audio_tick_host` renders for a frame of 1/60 s on an empty device


@fieldwise_init
struct FakeRead(TrivialRegisterPassable):
    var desc: StreamReadDesc
    var file: Int
    var polls: Int


struct FakeHost(Movable):
    """The disk and the sound device of a host. A read ends at the first poll after `delay` others."""

    var reads: List[FakeRead]
    var delay: Int
    var full: Bool
    var broken: Bool
    var waits: Int
    var misuse: Int  # Reads over 64 KiB, or into the buffer of another read
    var pcm: List[Float32]

    def __init__(out self):
        self.reads = List[FakeRead]()
        self.delay = 0
        self.full = False; self.broken = False
        self.waits = 0; self.misuse = 0
        self.pcm = List[Float32]()


def _submit(ctx: OpaquePointer[MutUntrackedOrigin], desc: OpaquePointer[ImmAnyOrigin]) abi("C") -> Int32:
    """Opens the file at once, as the hosts do, and leaves noise in the buffer."""
    ref host = ctx.unsafe_bitcast[FakeHost]()[]
    if host.full:
        return -2
    var read = desc.unsafe_bitcast[StreamReadDesc]()[]
    host.misuse += Int(read.byte_count > 65536)
    for i in range(len(host.reads)):
        host.misuse += Int(Int(host.reads[i].desc.dst_buf) == Int(read.dst_buf))
    var path = Pointer[UInt8, ImmAnyOrigin](unsafe_from_address=Int(read.path_ptr))
    var file = external_call["fopen", Int](path, StaticString("rb\0").unsafe_ptr())
    if file == 0:
        return -3
    _ = external_call["memset", Int](read.dst_buf, Int32(0x5A), read.byte_count)
    host.reads.append(FakeRead(read, file, 0))
    return 0


def _finish(req: FakeRead, broken: Bool, into: OpaquePointer[MutUntrackedOrigin], at: Int):
    _ = external_call["fseek", Int32](req.file, Int64(req.desc.file_offset), Int32(0))
    var size = UInt64(0)
    if not broken:
        size = external_call["fread", UInt64](req.desc.dst_buf, UInt64(1), req.desc.byte_count, req.file)
    _ = external_call["fclose", Int32](req.file)
    var status = Int32(-3) if broken else Int32(0)
    into.unsafe_bitcast[StreamCompletion]()[unsafe_offset=at] = StreamCompletion(req.desc.user_tag, size, status, 0)


def _poll(ctx: OpaquePointer[MutUntrackedOrigin], into: OpaquePointer[MutUntrackedOrigin], capacity: UInt32) abi("C") -> UInt32:
    ref host = ctx.unsafe_bitcast[FakeHost]()[]
    var left = List[FakeRead]()
    var done = 0
    for i in range(len(host.reads)):
        var read = host.reads[i]
        read.polls += 1
        if read.polls > host.delay and done < Int(capacity):
            _finish(read, host.broken, into, done)
            done += 1
        else:
            left.append(read)
    host.reads = left^
    return UInt32(done)


def _wait(ctx: OpaquePointer[MutUntrackedOrigin], into: OpaquePointer[MutUntrackedOrigin], capacity: UInt32) abi("C") -> UInt32:
    ref host = ctx.unsafe_bitcast[FakeHost]()[]
    host.waits += 1
    if len(host.reads) == 0:
        return 0
    _finish(host.reads.pop(), host.broken, into, 0)
    return 1


def _open(ctx: OpaquePointer[MutUntrackedOrigin], rate: UInt32, channels: UInt32, backend: UInt32) abi("C") -> Int32:
    return 0


def _close(ctx: OpaquePointer[MutUntrackedOrigin]) abi("C"):
    pass


def _push(ctx: OpaquePointer[MutUntrackedOrigin], pcm: Pointer[Float32, ImmAnyOrigin], frames: UInt32) abi("C") -> UInt32:
    ref host = ctx.unsafe_bitcast[FakeHost]()[]
    for i in range(2 * Int(frames)):
        host.pcm.append(pcm[unsafe_offset=i])
    return frames


def _stats(ctx: OpaquePointer[MutUntrackedOrigin], into: OpaquePointer[MutUntrackedOrigin]) abi("C") -> Int32:
    into.unsafe_bitcast[AudioTelemetry]()[] = AudioTelemetry.empty()
    return 0


def _length_of(
    path: Pointer[UInt8, ImmAnyOrigin], dst: OpaquePointer[MutUntrackedOrigin], cap: UInt64, size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    """Never gives the bytes of a file, so music has to come through the stream table."""
    return _read_file(path, dst, 0, size)


def _frame() -> FrameState:
    return FrameState(
        0, 1.0 / 60.0, 0.0, 0, 0, 1.0, 0, 0.0, 0.0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    )


def _tick(mut world: World, mut audio: MalphasAudioWorld, mut host: FakeHost, paused: Bool = False) -> Int:
    """What a host does after a tick of the project in `build`. Returns how many files it has to log."""
    var ctx = Pointer(to=host).unsafe_origin_cast[MutUntrackedOrigin]().unsafe_bitcast[NoneType]()
    var stream = StreamTable(ctx, _submit, _poll, _wait, 16, 1)
    var words = Array[UInt64, 8](fill=UInt64(Int(ctx)))  # The other callbacks are not called.
    var device = Pointer(to=words).unsafe_bitcast[AudioTable]()[]
    device.open_stream = _open; device.close_stream = _close
    device.push_pcm = _push; device.get_telemetry = _stats
    var io = HostIoTable(
        _length_of, _write_file, UInt64(Int(Pointer(to=device))), 0, UInt64(Int(Pointer(to=stream))),
    )
    var logged = sim_drain_clips(world, audio, io, StaticString("build\0").unsafe_ptr().as_unsafe_any_origin())
    var frame = _frame()
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    _ = audio_tick_host(audio, frame, Vec3f(0.0, 0.0, 0.0), 0.0, 0.0, paused=paused)
    keep(words); keep(device); keep(stream); keep(io)
    return logged


def _project() raises -> World:
    var world = World.empty()
    assert_equal(scene_world_init(world, _alloc, 1, 64, _free), Int32(0))
    sim_bind_clip_resource(world)
    return world^


def _write_wav(name: String, wav: Span[UInt8, _]) raises:
    with open("build/" + name, "w") as f:
        f.write_bytes(wav)


def _song(frames: Int, channels: Int = 2, rate: Int = 48000, bits: Int = 16, filled: Int = NEVER) raises -> List[UInt8]:
    """A WAV of noise up to a quarter of full scale, without a silent frame among the first `filled`."""
    var bytes = bits // 8
    var wav = List[UInt8](length=wav_encoded_size(frames, channels, bits), fill=0)
    assert_equal(write_wav_header_memory(Int(wav.unsafe_ptr()), len(wav), rate, channels, bits, frames * channels * bytes), 44)
    var state = UInt32(0x9E3779B9)
    for i in range(min(frames, filled) * channels):
        var level = 64 + _random_below(state, 8000)
        _put(wav, 44 + i * bytes, UInt32(level) if bits == 16 else bitcast[DType.uint32](Float32(level) / 32768.0), bytes)
    return wav^


def _heard(pcm: List[Float32]) -> List[Float32]:
    """The frames that are not silent."""
    var heard = List[Float32]()
    for i in range(len(pcm) // 2):
        if pcm[2 * i] != 0.0 or pcm[2 * i + 1] != 0.0:
            heard.append(pcm[2 * i]); heard.append(pcm[2 * i + 1])
    return heard^


def _whole_clip(wav: List[UInt8], frames: Int) raises -> List[Float32]:
    """The first `frames` that are heard when the same file loops as a clip in memory."""
    var world = _dry_world()
    _ = audio_play_clip(world, audio_load_wav_clip(world, 1, Span(wav), _alloc), AudioBus.music, looping=True)
    var pcm = List[Float32]()
    var out = List[Float32](length=AUDIO_BLOCK_FRAMES * 2, fill=0.0)
    while len(pcm) < 2 * (frames + 2 * AUDIO_BLOCK_FRAMES):  # The limiter holds back 150 frames.
        assert_equal(audio_render_block(world, Vec3f(0.0, 0.0, 0.0), 0.0, 0.0, Int(out.unsafe_ptr())), Int32(AUDIO_BLOCK_FRAMES))
        for i in range(len(out)):
            pcm.append(out[i])
    audio_world_destroy(world, _free)
    return _heard(pcm)


def _assert_same(pcm: List[Float32], whole: List[Float32], first: Int, frames: Int, label: String = "") raises:
    var heard = _heard(pcm)
    assert_true(len(heard) >= 2 * (first + frames) and len(whole) >= 2 * (first + frames), label + ": too short")
    for i in range(2 * first, 2 * (first + frames)):
        if heard[i] != whole[i]:
            raise Error(label, ": frame ", i // 2, " is ", heard[i], " and not ", whole[i])


def test_a_song_of_three_minutes_plays_from_disk() raises:
    var song = _song(8640000, filled=3 * 48000)
    assert_equal(len(song), 34560044)
    _write_wav("clip_song.wav", Span(song))
    var whole = _whole_clip(_song(3 * 48000), 96000)
    for stalled in [0, 600]:
        var world = _project(); var audio = _dry_world(); var host = FakeHost()
        host.delay = NEVER if stalled > 0 else 0
        _ = sim_play_music(world, "clip_song.wav", fade_ms=0.0)
        for _ in range(stalled):
            assert_equal(_tick(world, audio, host), 0)
        assert_equal(len(_heard(host.pcm)), 0)
        host.delay = 0
        for _ in range(100):
            assert_equal(_tick(world, audio, host), 0)
        _assert_same(host.pcm, whole, 0, 96000)
        assert_equal(host.misuse + host.waits, 0)
        audio_world_destroy(audio, _free)
        assert_equal(len(host.reads), 0)
        sim_world_destroy(world, _free)
    remove("build/clip_song.wav")


def test_music_loops_as_a_clip_in_memory() raises:
    for rate in [8000, 44100, 48000, 96000]:
        for format in range(4):
            var channels = 1 + format % 2
            var bits = 16 * (1 + format // 2)
            for frames in [1, rate // 10, 71680 // (channels * bits // 8)]:
                if frames > rate: continue  # More than a second
                var label = String(rate, " Hz, ", channels, " channels, ", bits, " bits, ", frames, " frames")
                var wav = _song(frames, channels, rate, bits)
                _write_wav("clip_loop.wav", Span(wav))
                # Before the first frame a track has silence, and a clip has its last frames.
                var second = frames * 48000 // rate + 64
                var length = frames * 48000 // rate + 512
                var world = _project(); var audio = _dry_world(); var host = FakeHost()
                _ = sim_play_music(world, "clip_loop.wav", fade_ms=0.0)
                for _ in range((second + length) // TICK_FRAMES + 4):
                    assert_equal(_tick(world, audio, host), 0, label)
                _assert_same(host.pcm, _whole_clip(wav, second + length), second, length, label)
                assert_equal(host.misuse + host.waits, 0, label)
                audio_world_destroy(audio, _free)
                assert_equal(len(host.reads), 0)
                sim_world_destroy(world, _free)
    remove("build/clip_loop.wav")


def test_a_slow_read_delays_music_without_loss() raises:
    var song = _song(8 * 48000)
    _write_wav("clip_slow.wav", Span(song))
    var whole = _whole_clip(song, 100000)
    for polls, gap in [(56, False), (141, True)]:  # 1.2 s and 3 s. The ring holds 1.36 s.
        var world = _project(); var audio = _dry_world(); var host = FakeHost()
        _ = sim_play_music(world, "clip_slow.wav", fade_ms=0.0)
        for _ in range(20):
            _ = _tick(world, audio, host)
        host.delay = polls
        for _ in range(polls + 16):  # The next read starts within 16 ticks.
            _ = _tick(world, audio, host)
        host.delay = 0
        for _ in range(30):
            _ = _tick(world, audio, host)
        var silent = (len(host.pcm) - len(_heard(host.pcm))) // 2
        assert_equal(silent > 4 * TICK_FRAMES, gap, String(silent))
        _assert_same(host.pcm, whole, 0, 100000)
        assert_equal(host.waits, 0)
        audio_world_destroy(audio, _free)
        assert_equal(len(host.reads), 0)
        sim_world_destroy(world, _free)
    remove("build/clip_slow.wav")


def test_a_new_version_of_a_clip_leaves_the_music_alone() raises:
    var song = _song(4 * 48000)
    _write_wav("clip_song.wav", Span(song))
    var whole = _whole_clip(song, 35000)
    var versions = [_wave(64, 4800), _wave(48, 9600)]
    for waits in [False, True]:  # Until the header is read, the voice of a track has no samples.
        var world = _project(); var audio = _dry_world(); var host = FakeHost()
        assert_true(audio_load_wav_clip(audio, 1, Span(versions[0]), _alloc).is_ok())
        host.delay = NEVER if waits else 0
        _ = sim_play_music(world, "clip_song.wav", fade_ms=0.0)
        for tick in range(65):
            if tick == 20:
                assert_equal(len(_heard(host.pcm)) == 0, waits)
                host.delay = 0
            _ = _tick(world, audio, host)
            if tick < 20:
                assert_equal(audio_replace_wav_clip(audio, 1, Span(versions[(tick + 1) % 2])), 0)
                assert_equal(_voices(audio), 1)
        _assert_same(host.pcm, whole, 0, 35000)
        audio_world_destroy(audio, _free)
        assert_equal(len(host.reads), 0)
        sim_world_destroy(world, _free)
    remove("build/clip_song.wav")


def test_music_stops_restarts_and_closes_with_reads_in_flight() raises:
    var pages = external_call["calloc", Pointer[Int64, MutUntrackedOrigin]](UInt64(1), UInt64(8))
    var address = String(Int(pages), "\0")
    _ = external_call["setenv", Int32](StaticString("CLIP_TEST_PAGES\0").unsafe_ptr(), address.unsafe_ptr(), Int32(1))
    keep(address)
    var song = _song(4 * 48000)
    var names: List[StaticString] = ["clip_a.wav", "clip_b.wav", "clip_c.wav"]
    for name in names:
        _write_wav(String(name), Span(song))
    var whole = _whole_clip(song, 35000)
    var world = _project(); var audio = _dry_world(); var host = FakeHost()

    # A pause stops the song between two frames.
    var play = sim_play_music(world, names[0], fade_ms=0.0)
    for tick in range(45):
        var before = len(host.pcm)
        var paused = tick >= 20 and tick < 25
        _ = _tick(world, audio, host, paused)
        assert_equal(len(host.pcm) == before, paused)
    _assert_same(host.pcm, whole, 0, 35000)
    assert_true(sim_stop_clip(world, play, 0.0))
    _ = _tick(world, audio, host)
    assert_equal(_voices(audio), 0)

    # Each track fades for 0.5 s, and the third one cuts the first.
    for name in names:
        _ = sim_play_music(world, name)
        for _ in range(4):
            _ = _tick(world, audio, host)
        assert_equal(_voices(audio), 1 if name == names[0] else 2)
    for _ in range(30):
        _ = _tick(world, audio, host)
    assert_equal(_voices(audio), 1)

    # A restart does not wait for the reads of either deck, and nothing reuses their buffers before they end.
    host.delay = NEVER
    _ = sim_play_music(world, names[0])  # The track before it reads on while it fades.
    for _ in range(20):
        _ = _tick(world, audio, host)
    assert_equal(len(host.reads), 2)
    audio_reset_playback(audio)
    sim_clips(world).value()[].music = ClipPlay.NONE
    assert_equal(_voices(audio), 0)
    host.pcm = List[Float32]()
    _ = sim_play_music(world, names[1], fade_ms=0.0)
    _ = sim_play_music(world, names[0], fade_ms=0.0)
    for _ in range(3):
        _ = _tick(world, audio, host)
    assert_equal(len(host.reads), 2)
    host.delay = 0
    for _ in range(45):
        _ = _tick(world, audio, host)
    _assert_same(host.pcm, whole, 0, 35000)
    assert_equal(host.misuse + host.waits, 0)

    host.delay = NEVER
    _ = sim_play_music(world, names[2])
    _ = _tick(world, audio, host)
    assert_true(len(host.reads) > 0)
    audio_world_destroy(audio, _free)
    assert_equal(len(host.reads), 0)
    assert_true(host.waits > 0)
    sim_world_destroy(world, _free)
    assert_equal(pages[], Int64(0))
    _ = external_call["unsetenv", Int32](StaticString("CLIP_TEST_PAGES\0").unsafe_ptr())
    for name in names:
        remove("build/" + String(name))


def test_a_track_that_fails_is_logged_once() raises:
    var good = _song(48000)
    var whole = _whole_clip(good, 10000)
    _put(good, 40, 0xFFFFFFFF, 4)  # As an encoder that streams leaves it. The file ends the song.
    _write_wav("clip_good.wav", Span(good))
    var bad = List[List[UInt8]]()
    for _ in range(4):
        bad.append(_small_wav(2, 16))
    bad[0][0] = 0
    _put(bad[1], 24, 200000, 4)  # Rate
    _put(bad[2], 40, 0, 4)  # Size of the samples
    _put(bad[3], 34, 24, 2)  # Bits
    bad.append(_small_wav(3, 16))
    bad.append(_small_wav(2, 16, 70000))  # The samples start after the first read.
    var damaged = len(bad)
    for _ in range(2):  # A read error while the song plays, and a file that is cut.
        bad.append(good.copy())
    for case_ in range(len(bad)):
        var label = String("case ", case_)
        var world = _project(); var audio = _dry_world(); var host = FakeHost()
        _write_wav("clip_bad.wav", Span(bad[case_]))
        var logged = 0
        for tick in range(130):
            host.broken = case_ == damaged and tick >= 10
            if case_ > damaged and tick == 10:
                _write_wav("clip_bad.wav", Span(good)[: len(good) // 2])
            _ = sim_play_music(world, "clip_bad.wav", fade_ms=0.0)  # As a system that asks in every tick
            var failed = _tick(world, audio, host)
            assert_true(failed == 0 or sim_clips(world).value()[].requests[0].path == "clip_bad.wav", label)
            logged += failed
        assert_equal(logged, 1, label)
        assert_equal(len(_heard(host.pcm)) > 0, case_ >= damaged, label)  # What the ring held
        for i in range(2 * TICK_FRAMES):
            assert_equal(host.pcm[len(host.pcm) - 1 - i], Float32(0.0), label)

        host.broken = False
        host.pcm = List[Float32]()
        _ = sim_play_music(world, "clip_good.wav", fade_ms=0.0)
        for _ in range(15):
            assert_equal(_tick(world, audio, host), 0, label)
        _assert_same(host.pcm, whole, 0, 10000, label)
        assert_equal(_voices(audio), 1, label)
        assert_equal(host.misuse + host.waits, 0, label)
        audio_world_destroy(audio, _free)
        assert_equal(len(host.reads), 0)
        sim_world_destroy(world, _free)

    # A missing file is refused at once, and a full queue only delays a song.
    var world = _project(); var audio = _dry_world(); var host = FakeHost()
    for tick in range(3):
        _ = sim_play_music(world, "clip_none.wav")
        assert_equal(_tick(world, audio, host), Int(tick == 0))
    host.full = True
    _ = sim_play_music(world, "clip_good.wav", fade_ms=0.0)
    for tick in range(20):
        host.full = tick < 5
        assert_equal(_tick(world, audio, host), 0)
    _assert_same(host.pcm, whole, 0, 10000)
    audio_world_destroy(audio, _free)
    assert_equal(len(host.reads), 0)
    sim_world_destroy(world, _free)
    remove("build/clip_good.wav")
    remove("build/clip_bad.wav")


def test_a_failed_track_is_logged_after_others_take_its_deck() raises:
    var good = _song(48000)
    var bad = _small_wav(2, 16)
    bad[0] = 0
    _write_wav("clip_bad.wav", Span(bad))
    _write_wav("clip_good.wav", Span(good))
    _write_wav("clip_next.wav", Span(good))
    var world = _project(); var audio = _dry_world(); var host = FakeHost()
    _ = sim_play_music(world, "clip_bad.wav")
    for _ in range(4):
        if audio.clips.value()[].decks[0].unreported: break
        assert_equal(_tick(world, audio, host), 0)
    assert_true(audio.clips.value()[].decks[0].unreported)
    _ = sim_play_music(world, "clip_good.wav")
    _ = sim_play_music(world, "clip_next.wav")  # On the deck of the first one, before the host has asked for failures
    assert_equal(_tick(world, audio, host), 1)
    assert_true(sim_clips(world).value()[].requests[0].path == "clip_bad.wav")
    for _ in range(10):
        assert_equal(_tick(world, audio, host), 0)
    assert_true(len(_heard(host.pcm)) > 0)
    audio_world_destroy(audio, _free)
    assert_equal(len(host.reads), 0)
    sim_world_destroy(world, _free)
    remove("build/clip_bad.wav")
    remove("build/clip_good.wav")
    remove("build/clip_next.wav")


def test_missing_music_that_appears_is_not_loaded_as_a_clip() raises:
    var root = StaticString("build\0").unsafe_ptr().as_unsafe_any_origin()
    var words = Array[UInt64, 4](fill=UInt64(Int(root)))  # Only `list_files_fn` may be called.
    var files = Pointer(to=words).unsafe_bitcast[FileTable]()[]
    files.list_files_fn = _list_files
    var io = HostIoTable(_read_file, _write_file, 0, 0, 0, UInt64(Int(Pointer(to=files))))
    var frame = _frame()
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var world = _project(); var authored = World.empty(); var audio = _dry_world(); var host = FakeHost()
    _ = sim_play_music(world, "clip_live.wav")
    assert_equal(_tick(world, audio, host), 1)
    _ = sim_play_music(world, "clip_live.wav")
    assert_equal(_tick(world, audio, host), 0)  # Logged once

    # Nobody asks for it while it appears, as in a pause.
    var live = LiveFiles()
    var song = _song(48000)
    for step in range(20):
        if step == 5: _write_wav("clip_live.wav", Span(song))
        live.woken = True
        frame.time_seconds += 0.1
        _ = live.reload(world, authored, audio, frame, root, True, _alloc, _free)
        assert_equal(live.note.view(), "")
    assert_equal(_used(audio), 0)

    _ = sim_play_music(world, "clip_live.wav", fade_ms=0.0)
    for _ in range(10):
        assert_equal(_tick(world, audio, host), 0)
    assert_true(len(_heard(host.pcm)) > 0)
    assert_equal(_used(audio), 0)
    _ = sim_play_clip(world, "clip_live.wav")  # An effect still loads the file, next to the track.
    assert_equal(_drain(world, audio), 0)
    assert_equal(_voices(audio), 2)
    assert_true(_used(audio) > 0)

    remove("build/clip_live.wav")
    keep(words); keep(files); keep(io)
    audio_world_destroy(audio, _free)
    assert_equal(len(host.reads), 0)
    sim_world_destroy(world, _free)


def _ramp(seconds: Int, rate: Int, slope: Float32) raises -> List[UInt8]:
    """A mono WAV whose level tells the second."""
    var pcm = List[Float32](length=seconds * rate, fill=0.0)
    for i in range(len(pcm)):
        pcm[i] = slope * Float32(i) / Float32(rate)
    var wav = List[UInt8](length=wav_encoded_size(len(pcm), 1, 16), fill=0)
    assert_equal(encode_wav_f32_to_memory(Int(pcm.unsafe_ptr()), len(pcm), 1, rate, 16, Int(wav.unsafe_ptr()), len(wav)), len(wav))
    keep(pcm)
    return wav^


def test_a_changed_song_goes_on_at_the_same_second() raises:
    var root = StaticString("build\0").unsafe_ptr().as_unsafe_any_origin()
    var words = Array[UInt64, 4](fill=UInt64(Int(root)))  # Only `list_files_fn` may be called.
    var files = Pointer(to=words).unsafe_bitcast[FileTable]()[]
    files.list_files_fn = _list_files
    var io = HostIoTable(_length_of, _write_file, 0, 0, 0, UInt64(Int(Pointer(to=files))))
    var frame = _frame()
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))
    var world = _project(); var authored = World.empty(); var audio = _dry_world(); var host = FakeHost()
    var live = LiveFiles()
    var first = _ramp(4, 48000, 0.0625)
    var changed = _ramp(5, 44100, -0.0625)
    _write_wav("clip_live.wav", Span(first))
    _ = sim_play_music(world, "clip_live.wav", fade_ms=0.0)
    var reloads = 0
    var logged = 0
    for step in range(3):
        if step > 0:  # Half of the new version is silent and logged. The rest brings the song back.
            _write_wav("clip_live.wav", Span(changed)[: len(changed) * step // 2])
            live.woken = True
        if step == 1:
            _ = sim_play_clip(world, "clip_live.wav")  # Refused, as `io` gives no bytes. Reload must not report it.
        for _ in range(30):
            logged += _tick(world, audio, host)
            frame.time_seconds += 0.02
            _ = live.reload(world, authored, audio, frame, root, True, _alloc, _free)
            reloads += Int(live.note.view() == "Reloaded clip_live.wav")
    assert_equal(reloads, 2)
    assert_equal(logged, 2)  # Refused clip (1) + truncated music reload (1); same-tick old read failure is replaced by reload.
    var heard = _heard(host.pcm)
    var seconds = Float32(len(heard) // 2) / 48000.0
    assert_true(seconds > 0.8, String(seconds))
    # A mono file has -3 dB on each side. The tolerance is 0.01 s.
    assert_almost_equal(heard[len(heard) - 1], Float32(-0.0625 * 0.70710678) * seconds, atol=4.5e-4)

    remove("build/clip_live.wav")
    keep(words); keep(files); keep(io)
    audio_world_destroy(audio, _free)
    assert_equal(len(host.reads), 0)
    sim_world_destroy(world, _free)


comptime GUARD_BYTES: Int = 16384  # A whole number of pages on every host.
comptime MAP_PRIVATE_ANON: Int32 = 0x1002 if CompilationTarget.is_macos() else 0x22


def _guarded() raises -> Int:
    """End of writable memory. The byte at this address and the ones after it fault."""
    var base = external_call["mmap", Int](Int(0), 2 * GUARD_BYTES, Int32(3), MAP_PRIVATE_ANON, Int32(-1), Int(0))
    assert_true(base != -1)
    assert_equal(external_call["mprotect", Int32](base + GUARD_BYTES, GUARD_BYTES, Int32(0)), Int32(0))
    return base + GUARD_BYTES


def _put(mut wav: List[UInt8], at: Int, value: UInt32, bytes: Int):
    for i in range(bytes):
        wav[at + i] = UInt8((value >> UInt32(8 * i)) & 0xFF)


def _get(wav: List[UInt8], at: Int, bytes: Int) -> UInt32:
    var value = UInt32(0)
    for i in range(bytes):
        value |= UInt32(wav[at + i]) << UInt32(8 * i)
    return value


def _small_wav(channels: Int, bits: Int, extra: Int = 0) raises -> List[UInt8]:
    """Sixty bytes of samples. With `extra`, a chunk of that many bytes comes before them."""
    var samples = 480 // bits
    var pcm = List[Float32](length=samples, fill=0.0)
    for i in range(samples):
        pcm[i] = Float32(i - samples // 2) / Float32(samples)
    var size = wav_encoded_size(samples // channels, channels, bits)
    var plain = List[UInt8](length=size, fill=0)
    assert_equal(
        encode_wav_f32_to_memory(Int(pcm.unsafe_ptr()), samples // channels, channels, 48000, bits, Int(plain.unsafe_ptr()), size), size
    )
    keep(pcm)
    if bits == 32:
        _put(plain, 48, 0x7FC00000, 4)  # NaN
        _put(plain, 52, 0xFF800000, 4)  # -Inf
    if extra == 0:
        return plain^
    var wav = List[UInt8]()
    wav.extend(Span(plain)[:36])
    wav.extend("LIST".as_bytes())
    wav.resize(44 + extra + (extra & 1), 0)
    _put(wav, 40, UInt32(extra), 4)
    wav.extend(Span(plain)[36:])
    return wav^


def _decoded_frames(wav: List[UInt8], src_end: Int, dst_end: Int) raises -> Int:
    """Frames of an accepted file, or -1. The file and the samples both end where memory does."""
    var size = len(wav)
    var src = src_end - size
    _ = external_call["memcpy", Int](src, Int(wav.unsafe_ptr()), size)
    keep(wav)
    var hdr = parse_wav_memory(src, size)
    if not hdr.is_ok():
        assert_false(decode_wav_memory_to_f32(src, size, dst_end - GUARD_BYTES, GUARD_BYTES // 4).is_ok())
        return -1
    var bytes = hdr.bits_per_sample // 8
    var samples = hdr.num_frames * hdr.channels
    assert_true(hdr.sample_rate > 0 and hdr.channels > 0 and hdr.num_frames >= 0)
    assert_true(hdr.data_offset >= 44 and hdr.data_offset + samples * bytes <= size)
    var dst = dst_end - samples * 4
    if samples > 0:
        assert_false(decode_wav_memory_to_f32(src, size, dst, samples - 1).is_ok())
    assert_true(decode_wav_memory_to_f32(src, size, dst, samples).is_ok())
    var out = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=dst)
    for i in range(samples):
        var stored = _get(wav, hdr.data_offset + i * bytes, bytes)
        if hdr.is_float32():  # Bit for bit: the clip bank is what clears NaN and infinity.
            assert_equal(bitcast[DType.uint32](out[unsafe_offset=i]), stored)
        else:
            assert_equal(out[unsafe_offset=i], Float32(bitcast[DType.int16](UInt16(stored))) / 32768.0)
    return hdr.num_frames


@fieldwise_init
struct WavEdit(Copyable, Movable):
    var at: Int
    var bytes: Int
    var value: UInt32
    var frames: Int  # -1 for a refused file.


def test_damaged_wav_fields_keep_reads_inside_the_file() raises:
    var src_end = _guarded()
    var dst_end = _guarded()
    var edits: List[WavEdit] = [
        WavEdit(0, 4, 0, -1), WavEdit(8, 4, 0, -1), WavEdit(12, 4, 0, -1), WavEdit(36, 4, 0, -1),  # Tags.
        WavEdit(4, 4, 0xFFFFFFFF, 15),
        WavEdit(16, 4, 0, -1), WavEdit(16, 4, 15, -1), WavEdit(16, 4, 0x7FFFFFFF, -1), WavEdit(16, 4, 0xFFFFFFFF, -1),
        WavEdit(20, 2, 0, -1), WavEdit(20, 2, 3, -1), WavEdit(20, 2, 0xFFFE, -1),
        WavEdit(22, 2, 0, -1), WavEdit(22, 2, 0xFFFF, 0),
        WavEdit(24, 4, 0, -1), WavEdit(24, 4, 0xFFFFFFFF, 15),
        WavEdit(32, 2, 0, 15), WavEdit(32, 2, 0xFFFF, 15),  # Frames follow from the channels and the format.
        WavEdit(34, 2, 0, -1), WavEdit(34, 2, 24, -1), WavEdit(34, 2, 0xFFFF, -1),
        WavEdit(40, 4, 0, 0), WavEdit(40, 4, 3, 0), WavEdit(40, 4, 7, 1),
        WavEdit(40, 4, 61, 15), WavEdit(40, 4, 0x80000000, 15), WavEdit(40, 4, 0xFFFFFFFF, 15),
    ]
    for edit in edits:
        var wav = _small_wav(2, 16)
        _put(wav, edit.at, edit.value, edit.bytes)
        assert_equal(_decoded_frames(wav, src_end, dst_end), edit.frames, String("offset ", edit.at, ", value ", edit.value))


def _random_below(mut state: UInt32, bound: Int) -> Int:
    state ^= state << 13
    state ^= state >> 17
    state ^= state << 5
    return Int(state % UInt32(bound))


def test_mutated_wav_files_decode_inside_their_buffers() raises:
    """Every prefix, then the whole file with one to four random bytes, most of them in the header."""
    comptime ROUNDS = 4000
    var src_end = _guarded()
    var dst_end = _guarded()
    var world = _dry_world()
    var state = UInt32(0x9E3779B9)
    # A chunk of one byte and its padding leaves the Float32 samples two bytes off their alignment.
    for seed in [_small_wav(2, 16), _small_wav(1, 32), _small_wav(2, 16, 3), _small_wav(1, 32, 1)]:
        var size = len(seed)
        var accepted = 0
        for i in range(size + ROUNDS):
            var wav = seed.copy()
            if i < size:
                wav.shrink(i)
            else:
                for _ in range(1 + _random_below(state, 4)):
                    var at = _random_below(state, size - 60 if _random_below(state, 4) > 0 else size)
                    wav[at] = UInt8(_random_below(state, 256)) if _random_below(state, 4) > 0 else 0xFF
            try:
                var frames = _decoded_frames(wav, src_end, dst_end)
                accepted += Int(frames >= 0)
                var clip = audio_load_wav_clip(world, 1, Span(wav), _alloc)
                assert_true(frames > 0 or not clip.is_ok())
                if clip.is_ok():
                    _ = audio_play_clip(world, clip, AudioBus.sfx, looping=True)
                    assert_true(isfinite(_energy(world, 1)))
                audio_reset_playback(world)
            except e:
                raise Error("seed of ", size, " bytes, round ", i, ": ", e)
        assert_true(accepted > 0 and accepted < size + ROUNDS)
        print("WAV seed of", size, "bytes:", size + ROUNDS, "inputs,", accepted, "accepted")
    audio_world_destroy(world, _free)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
