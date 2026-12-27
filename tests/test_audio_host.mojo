"""Exercise the Workbench audio producer against the PAL null stream."""
from std.memory import OpaquePointer

from std.ffi import external_call
from std.testing import assert_equal, assert_true
from abi.host import AudioTable, AudioTelemetry, HostIoTable
from audio import (
    AUDIO_BACKEND_NULL, AUDIO_MAT_METAL, MalphasAudioWorld, audio_tick_host, audio_trigger_modal_impact, audio_world_destroy,
    audio_world_init,
)
from math.vec import Vec3f
from test_audio_integration import _test_alloc, _test_free
from test_core import _make_empty_frame, _mock_read_file, _mock_write_file


def _stats(tbl: AudioTable) raises -> AudioTelemetry:
    var tel = AudioTelemetry.empty()
    var ptr = Pointer(to=tel).unsafe_bitcast[NoneType]().unsafe_origin_cast[MutUntrackedOrigin]()
    assert_equal(tbl.get_telemetry(tbl.ctx, ptr), Int32(0))
    return ptr.unsafe_bitcast[AudioTelemetry]()[]


def _fail_stats(ctx: OpaquePointer[MutUntrackedOrigin], dst: OpaquePointer[MutUntrackedOrigin]) abi("C") -> Int32:
    dst.unsafe_bitcast[AudioTelemetry]()[] = AudioTelemetry.empty()
    return -1


def main() raises:
    for rate, cap in [(120, 4), (60, 8), (30, -1), (60, -1), (120, -1)]:
        var io = HostIoTable(_mock_read_file, _mock_write_file, 0, 0, 0)
        var io_ptr = Pointer(to=io)
        var host = external_call["pal_audio_attach", Int](io_ptr)
        assert_true(host != 0)
        var frame = _make_empty_frame()
        frame.dt_seconds = 1.0 / Float32(rate)
        if cap > 0:
            # Hold the target at 1024 frames. The null consumer still runs at the requested cadence.
            frame.dt_seconds = (1024 - 128) / Float32(48000)
        frame.io_table_ptr = UInt64(Int(io_ptr))
        var table = Pointer[AudioTable, MutUntrackedOrigin](unsafe_from_address=Int(io_ptr[].audio_table_ptr))
        var tbl = table[]
        var world = MalphasAudioWorld.empty()
        assert_equal(audio_world_init(world, _test_alloc, _test_free), Int32(0))
        # Its tail outlasts the two seconds of the longest case.
        assert_equal(audio_trigger_modal_impact(world, AUDIO_MAT_METAL, Vec3f(0, 0, -1)), AUDIO_MAT_METAL)
        assert_true(world.modal.value()[].ring_frames[0] > 96000)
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
            var accepted = UInt64(0)
            for tick in range(rate):
                var prefill = _stats(tbl).ring_fill_frames
                var pushed = audio_tick_host(world, frame, listener, 0, 0, max_blocks=cap)
                if cap > 0:
                    assert_equal(world.telemetry.ring_fill_frames, prefill)
                    assert_true(Int(pushed) <= cap * 128)
                accepted += UInt64(pushed)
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
            assert_equal(stats.sample_rate, UInt32(48000))
            assert_equal(stats.callbacks_total, UInt64(375))
            assert_equal(stats.frames_total, UInt64(48000))
            assert_equal(stats.xruns, UInt64(0))
            if cap > 0:
                assert_equal(accepted, UInt64(48128 if rate == 60 else 48512))
                assert_equal(world.blocks_rendered * 128, accepted)
                assert_equal(stats.frames_total + UInt64(stats.ring_fill_frames), accepted)
                print("PASS PREFILL | Hz", rate, "accepted", accepted, "queued", stats.ring_fill_frames)
            else:
                assert_true(peak <= 128 * ((375 + rate - 1) // rate + 1))
            assert_true(energy > 0)
            print("PASS PAL AUDIO | Hz", rate, "resume", cycle, "peak frames", peak, "energy", energy)
        # A failed read preserves the last valid sample and skips rendering and submission.
        table[].get_telemetry = _fail_stats
        var last_fill = world.telemetry.ring_fill_frames
        var blocks = world.blocks_rendered
        assert_equal(audio_tick_host(world, frame, listener, 0, 0), UInt32(0))
        assert_equal(world.telemetry.ring_fill_frames, last_fill)
        assert_equal(world.blocks_rendered, blocks)
        table[].get_telemetry = tbl.get_telemetry
        frame.dt_seconds = 1.0
        _ = audio_tick_host(world, frame, listener, 0, 0)
        assert_equal(_stats(tbl).ring_fill_frames, UInt32(8192))
        audio_world_destroy(world, _test_free)
        assert_true(io_ptr[].audio_table_ptr != 0)
        external_call["pal_audio_detach", NoneType](host)
