"""Recorded clips and buses, from a WAV in memory to the mix and from a project system to the host."""

from std.benchmark import keep
from std.ffi import external_call
from std.math import isfinite, log10, sin
from std.memory import OpaquePointer, bitcast
from std.os import remove
from std.sys import CompilationTarget
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true
from std.utils import StaticTuple
from abi.host import FileEntry, FileTable, FrameState, HostIoTable
from audio import (
    AUDIO_BLOCK_FRAMES, AUDIO_CLIP_VOICES, AUDIO_ERR_FULL, AUDIO_MAT_METAL, AUDIO_MAX_CLIPS, AudioBus, MalphasAudioWorld,
    audio_find_clip, audio_load_wav_clip, audio_play_clip, audio_render_block, audio_replace_wav_clip, audio_reset_playback,
    audio_set_bus_gain, audio_set_bus_mute, audio_stop_clip, audio_trigger_modal_impact, audio_world_destroy, audio_world_init,
)
from ecs import World
from math.vec import Vec3f
from phx_audio.wav_mem import (
    decode_wav_memory_to_f32, encode_wav_f32_to_memory, parse_wav_memory, wav_encoded_size, write_wav_header_memory,
)
from scene.scene_runtime import scene_world_init
from sim_runtime import (
    CLIP_CAPACITY, LiveFiles, sim_bind_clip_resource, sim_clips, sim_clips_overflowed, sim_drain_clips, sim_play_clip, sim_play_music,
    sim_set_bus_gain, sim_set_bus_mute, sim_stop_clip, sim_world_destroy,
)
from vfs.archive import MpakEntryMode, MpakWriter, mpak_write_add_span, mpak_write_begin_span, mpak_write_finish_status


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var p = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(64), bytes)
    _ = external_call["memset", Int](p, Int32(0), bytes)
    return p


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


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
    var frame = FrameState(
        0, 0.0, 0.0, 0, 0, 1.0, 0, 0.0, 0.0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    )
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


def test_a_project_plays_its_files_and_the_entries_of_its_packs() raises:
    var wav = _tone()
    var pack = List[UInt8](length=65536, fill=0)
    var writer = MpakWriter.empty()
    var packed = UInt64(0)
    assert_true(mpak_write_begin_span(writer, Span(pack), 1, _alloc).is_ok())
    assert_true(mpak_write_add_span(writer, String("hit.wav"), 0, MpakEntryMode.raw, Span(wav)).is_ok())
    assert_true(mpak_write_finish_status(writer, _free, packed).is_ok())
    with open("build/clip_tone.wav", "w") as f:
        f.write_bytes(wav)
    with open("build/clip_pack.mpak", "w") as f:
        f.write_bytes(Span(pack)[: Int(packed)])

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
