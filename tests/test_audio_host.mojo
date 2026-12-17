"""Exercise the Workbench audio producer against the PAL null stream."""

from std.ffi import external_call
from std.testing import assert_equal, assert_true
from abi.host import AudioTable, AudioTelemetry, HostIoTable
from audio import (
    AUDIO_BACKEND_NULL, MalphasAudioWorld, audio_spawn_voice_3d, audio_tick_host,
    audio_world_destroy, audio_world_init,
)
from math.vec import Vec3f
from test_audio_integration import _test_alloc, _test_free
from test_core import _make_empty_frame, _mock_read_file, _mock_write_file


def _stats(tbl: AudioTable) raises -> AudioTelemetry:
    var tel = AudioTelemetry.empty()
    var ptr = Pointer(to=tel).unsafe_bitcast[NoneType]().unsafe_origin_cast[MutUntrackedOrigin]()
    assert_equal(tbl.get_telemetry(tbl.ctx, ptr), Int32(0))
    return ptr.unsafe_bitcast[AudioTelemetry]()[]


def main() raises:
    for rate in [30, 60, 120]:
        var io = HostIoTable(_mock_read_file, _mock_write_file, 0, 0)
        var io_ptr = Pointer(to=io)
        var host = external_call["pal_audio_attach", Int](io_ptr)
        assert_true(host != 0)
        var frame = _make_empty_frame()
        frame.dt_seconds = 1.0 / Float32(rate)
        frame.io_table_ptr = UInt64(Int(io_ptr))
        var tbl = Pointer[AudioTable, ImmutAnyOrigin](unsafe_from_address=Int(io_ptr[].audio_table_ptr))[]
        var world = MalphasAudioWorld.empty()
        assert_equal(audio_world_init(world, _test_alloc, _test_free), Int32(0))
        assert_equal(audio_spawn_voice_3d(world, 1, Vec3f(0, 0, -1), 440, looping=True), Int32(0))
        var out = Pointer[Float32, MutUntrackedOrigin](unsafe_from_address=world.interleaved_addr)
        var listener = Vec3f(0, 0, 0)
        for cycle in range(2 if rate == 30 else 1):
            if cycle:
                var rendered = world.blocks_rendered
                for _ in range(3):
                    _ = audio_tick_host(world, frame, listener, 0, 0, paused=True)
                    assert_equal(_stats(tbl).is_running, UInt32(0))
                assert_equal(world.blocks_rendered, rendered)
            var energy = Float64(0)
            var peak = 0
            for tick in range(rate):
                _ = audio_tick_host(world, frame, listener, 0, 0)
                peak = max(peak, Int(_stats(tbl).ring_fill_frames))
                for block in range(tick * 375 // rate, (tick + 1) * 375 // rate):
                    assert_equal(tbl.pump_null(tbl.ctx, out, 128), Int32(0))
                    for i in range(256):
                        var x = Float64(out[unsafe_offset=i])
                        energy += x * x
                    if cycle and block == 0:
                        assert_true(energy > 0)
            var stats = _stats(tbl)
            assert_equal(stats.backend_id, AUDIO_BACKEND_NULL)
            assert_equal(stats.callbacks_total, UInt64(375))
            assert_equal(stats.frames_total, UInt64(48000))
            assert_equal(stats.xruns, UInt64(0))
            assert_true(energy > 0 and peak <= 128 * ((375 + rate - 1) // rate + 1))
            print("PASS PAL AUDIO | Hz", rate, "resume", cycle, "peak frames", peak, "energy", energy)
        frame.dt_seconds = 1.0
        _ = audio_tick_host(world, frame, listener, 0, 0)
        assert_equal(_stats(tbl).ring_fill_frames, UInt32(8192))
        audio_world_destroy(world, _test_free)
        assert_true(io_ptr[].audio_table_ptr != 0)
        external_call["pal_audio_detach", NoneType](host)
