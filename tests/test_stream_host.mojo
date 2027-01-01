"""Play a whole song through the stream queue of the host, from a file on disk to the PCM of the device."""

from std.benchmark import keep
from std.ffi import external_call
from std.memory import OpaquePointer
from std.os import getenv, remove
from std.testing import assert_equal, assert_true
from std.time import perf_counter_ns
from abi.host import (
    AudioTable, AudioTelemetry, FrameState, HostIoTable, MALPHAS_ABI_VERSION, STREAM_BACKEND_NONE, verify_abi_sizes,
)
from audio import MalphasAudioWorld, audio_play_music, audio_take_failed_music, audio_tick_host, audio_world_destroy, audio_world_init
from math.vec import Vec3f

comptime RATE: Int = 48000


struct Device(Movable):
    """Compares what it plays with the song, frame by frame. A frame of silence is one that the disk was late for."""

    var song_frames: Int
    var heard: Int
    var silent: Int
    var wrong: Int

    def __init__(out self, song_frames: Int):
        self.song_frames = song_frames
        self.heard = 0; self.silent = 0; self.wrong = 0


def _alloc(size: UInt64, align: UInt32) abi("C") -> Optional[OpaquePointer[MutUntrackedOrigin]]:
    var bytes = (size + 63) & ~63
    var pages = external_call["aligned_alloc", OpaquePointer[MutUntrackedOrigin]](UInt64(64), bytes)
    _ = external_call["memset", Int](pages, Int32(0), bytes)
    return pages


def _free(ptr: OpaquePointer[MutUntrackedOrigin], size: UInt64) abi("C"):
    external_call["free", NoneType](ptr)


def _read_nothing(
    path: Pointer[UInt8, ImmAnyOrigin], dst: OpaquePointer[MutUntrackedOrigin], cap: UInt64, size: Pointer[UInt64, MutUntrackedOrigin],
) abi("C") -> Int32:
    size[] = 0
    return -1


def _write_nothing(path: Pointer[UInt8, ImmAnyOrigin], data: OpaquePointer[ImmAnyOrigin], size: UInt64, flags: UInt32) abi("C") -> Int32:
    return -1


def _level(sample: Int) -> Int:
    """Noise from 64 to 8255 that tells one sample of the song from its neighbors."""
    return 64 + Int((UInt32(sample) * 2654435761) >> 19)


def _open(ctx: OpaquePointer[MutUntrackedOrigin], rate: UInt32, channels: UInt32, backend: UInt32) abi("C") -> Int32:
    return 0


def _close(ctx: OpaquePointer[MutUntrackedOrigin]) abi("C"):
    pass


def _push(ctx: OpaquePointer[MutUntrackedOrigin], pcm: Pointer[Float32, ImmAnyOrigin], frames: UInt32) abi("C") -> UInt32:
    ref device = ctx.unsafe_bitcast[Device]()[]
    for i in range(Int(frames)):
        var left = pcm[unsafe_offset=2 * i]
        var right = pcm[unsafe_offset=2 * i + 1]
        if left == 0.0 and right == 0.0:
            device.silent += 1
            continue
        var at = 2 * (device.heard % device.song_frames)
        var off = abs(left * 32768.0 - Float32(_level(at))) + abs(right * 32768.0 - Float32(_level(at + 1)))
        device.wrong += Int(not off < 0.01)
        device.heard += 1
    return frames


def _stats(ctx: OpaquePointer[MutUntrackedOrigin], into: OpaquePointer[MutUntrackedOrigin]) abi("C") -> Int32:
    into.unsafe_bitcast[AudioTelemetry]()[] = AudioTelemetry.empty()
    return 0


def _song(frames: Int) -> List[UInt8]:
    """A stereo PCM16 WAV."""
    var data = UInt32(frames * 4)
    var wav = List[UInt8](length=44 + frames * 4, fill=0)
    var tags: List[StaticString] = ["RIFF", "WAVEfmt ", "data"]
    var places: List[Int] = [0, 8, 36]
    for i in range(3):
        var tag = tags[i].as_bytes()
        for k in range(len(tag)):
            wav[places[i] + k] = tag[k]
    # Offset and value: sizes, then PCM with 2 channels, the rate, bytes per second, bytes per frame and 16 bits.
    var fields: List[Int] = [4, 36 + Int(data), 16, 16, 20, 0x20001, 24, RATE, 28, 4 * RATE, 32, 0x100004, 40, Int(data)]
    for i in range(0, len(fields), 2):
        for k in range(4):
            wav[fields[i] + k] = UInt8((fields[i + 1] >> (8 * k)) & 0xFF)
    for i in range(2 * frames):
        var level = _level(i)
        wav[44 + 2 * i] = UInt8(level & 0xFF)
        wav[45 + 2 * i] = UInt8(level >> 8)
    return wav^


def main() raises:
    verify_abi_sizes()
    assert_equal(MALPHAS_ABI_VERSION, UInt32(7))
    var seconds = Int(getenv("MUSIC_SECONDS", "180"))
    var frames = seconds * RATE
    var path = String("build/test_stream_song.wav")
    var wav = _song(frames)
    var size = len(wav)
    with open(path, "w") as f:
        f.write_bytes(wav)

    var io = HostIoTable(_read_nothing, _write_nothing, 0, 0, 0)
    var stream_host = external_call["pal_stream_attach", Int](Int(Pointer(to=io)))
    assert_true(stream_host != 0)
    var maybe_table = io.stream_table()
    assert_true(Bool(maybe_table))
    var table = maybe_table.value()
    assert_equal(table.ring_depth, UInt32(16))
    assert_true(table.backend_kind != STREAM_BACKEND_NONE)

    var device = Device(frames)
    var words = Array[UInt64, 8](fill=UInt64(Int(Pointer(to=device))))  # The other callbacks are not called.
    var sound = Pointer(to=words).unsafe_bitcast[AudioTable]()[]
    sound.open_stream = _open; sound.close_stream = _close
    sound.push_pcm = _push; sound.get_telemetry = _stats
    io.audio_table_ptr = UInt64(Int(Pointer(to=sound)))
    var frame = FrameState(
        0, 1.0 / 60.0, 0.0, 0, 0, 1.0, 0, 0.0, 0.0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0,
        0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
    )
    frame.io_table_ptr = UInt64(Int(Pointer(to=io)))

    var world = MalphasAudioWorld.empty()
    assert_equal(audio_world_init(world, _alloc, _free), Int32(0))
    world.env_probe.early_gain = 0.0; world.env_probe.late_gain = 0.0
    var path_c = path + "\0"
    assert_true(audio_play_music(world, table, path_c.as_bytes(), 0, 1, size, 1.0, 0.0, _alloc).is_ok())
    # The loop runs faster than the song, so it also shows that a late disk loses no frame.
    var longest = UInt64(0)
    var start = perf_counter_ns()
    while device.heard < frames + 2 * RATE:
        var before = perf_counter_ns()
        _ = audio_tick_host(world, frame, Vec3f(0.0, 0.0, 0.0), 0.0, 0.0)
        longest = max(longest, UInt64(perf_counter_ns() - before))
        assert_true(not audio_take_failed_music(world))
        assert_true(perf_counter_ns() - start < 300_000_000_000, "the song does not go on")
    assert_equal(device.wrong, 0)
    audio_world_destroy(world, _free)
    keep(words); keep(sound); keep(io)

    remove(path)
    external_call["pal_stream_detach", NoneType](stream_host)
    print(
        "PASS STREAM HOST | ABI=", MALPHAS_ABI_VERSION, " backend=", table.backend_kind, " frames=", device.heard,
        " silent=", device.silent, " longest_tick_us=", longest // 1000, sep="",
    )
