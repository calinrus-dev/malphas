"""Recorded clips and buses, from a WAV in memory to the mix and from a project system to the host."""

from std.benchmark import keep
from std.ffi import external_call
from std.math import log10, sin
from std.memory import OpaquePointer
from std.os import remove
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true
from abi.host import HostIoTable
from audio import (
    AUDIO_BLOCK_FRAMES, AUDIO_CLIP_VOICES, AUDIO_ERR_FULL, AUDIO_MAT_METAL, AUDIO_MAX_CLIPS, AudioBus, MalphasAudioWorld,
    audio_find_clip, audio_load_wav_clip, audio_play_clip, audio_render_block, audio_reset_playback, audio_set_bus_gain,
    audio_set_bus_mute, audio_trigger_modal_impact, audio_world_destroy, audio_world_init,
)
from ecs import World
from math.vec import Vec3f
from phx_audio.wav_mem import encode_wav_f32_to_memory, wav_encoded_size
from scene.scene_runtime import scene_world_init
from sim_runtime import (
    CLIP_CAPACITY, sim_bind_clip_resource, sim_clips, sim_clips_overflowed, sim_drain_clips, sim_play_clip, sim_play_music,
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


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
