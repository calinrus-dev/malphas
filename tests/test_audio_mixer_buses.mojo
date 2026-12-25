"""Mixer bus graph: routing, mute/solo, snapshots, sidechain ducking, distance curves and stereo mixdown."""

from std.math import isfinite, nan, inf, sqrt
from std.testing import assert_almost_equal, assert_equal, assert_false, assert_true, TestSuite
from audio.mixer_buses import (
    AttenuationModel,
    AudioBusKind,
    AudioMixerGraph,
    BUS_COUNT,
    BUS_GAIN_SLEW_PER_S,
    MixerSnapshot,
    SOFT_CLIP_KNEE,
    compute_distance_attenuation,
)

comptime FRAMES: Int = 130  # Leaves a scalar tail after the SIMD loops
comptime SAMPLES: Int = 2 * FRAMES
comptime MAX_STEP: Float32 = BUS_GAIN_SLEW_PER_S / 48000.0
comptime Bus = AudioBusKind
comptime Curve = AttenuationModel


def silence() -> List[Float32]:
    return List[Float32](length=BUS_COUNT * SAMPLES, fill=0.0)


def fill(mut buses: List[Float32], bus: Bus, value: Float32):
    for i in range(SAMPLES):
        buses[bus.index() * SAMPLES + i] = value


def run(mut graph: AudioMixerGraph, buses: List[Float32], blocks: Int) raises -> List[Float32]:
    """Output of the last of `blocks` identical blocks."""
    var out = List[Float32](length=SAMPLES, fill=0.0)
    for _ in range(blocks):
        assert_true(graph.process_block(Span(buses), Span(out)))
    return out^


def assert_gains(mut graph: AudioMixerGraph, sfx: Float32, foley: Float32, music: Float32) raises:
    _ = run(graph, silence(), 40)
    assert_equal(graph.effective_gain(Bus.sfx), sfx)
    assert_equal(graph.effective_gain(Bus.foley), foley)
    assert_equal(graph.effective_gain(Bus.music), music)


def test_routes_reject_cycles_and_multiply_down_the_tree() raises:
    var graph = AudioMixerGraph()
    assert_true(graph.set_parent(Bus.sfx, Bus.ambience))  # The parent has the higher index
    assert_true(graph.set_parent(Bus.foley, Bus.sfx))
    assert_false(graph.set_parent(Bus.sfx, Bus.sfx))
    assert_false(graph.set_parent(Bus.ambience, Bus.foley))
    assert_false(graph.set_parent(Bus.master, Bus.ui))
    assert_true(graph.set_gain(Bus.master, 0.5))
    assert_true(graph.set_gain(Bus.ambience, 0.5))
    assert_true(graph.set_gain(Bus.sfx, 0.5))
    assert_true(graph.set_gain(Bus.foley, 2.0))
    assert_gains(graph, 0.125, 0.25, 0.5)
    for bad in [Float32(-0.1), Float32(4.5), nan[DType.float32](), inf[DType.float32]()]:
        assert_false(graph.set_gain(Bus.sfx, bad))
    assert_gains(graph, 0.125, 0.25, 0.5)


def test_mute_and_solo_cascade() raises:
    var graph = AudioMixerGraph()
    assert_true(graph.set_parent(Bus.foley, Bus.sfx))
    graph.set_mute(Bus.sfx, True)
    assert_gains(graph, 0.0, 0.0, 1.0)
    graph.set_mute(Bus.sfx, False)
    graph.set_solo(Bus.sfx, True)
    assert_gains(graph, 1.0, 1.0, 0.0)
    graph.set_solo(Bus.sfx, False)
    graph.set_solo(Bus.foley, True)  # The parent passes foley through but its own sounds are silent
    assert_gains(graph, 0.0, 1.0, 0.0)
    graph.set_mute(Bus.sfx, True)
    assert_gains(graph, 0.0, 0.0, 0.0)
    graph.set_mute(Bus.sfx, False)
    graph.set_solo(Bus.foley, False)
    assert_gains(graph, 1.0, 1.0, 1.0)


def test_gain_changes_never_click() raises:
    var graph = AudioMixerGraph()
    var buses = silence()
    fill(buses, Bus.music, 0.5)
    var out = run(graph, buses, 40)
    var last = out[SAMPLES - 1]
    var lowest = last
    assert_equal(last, 0.5)
    for block in range(60):
        if block % 15 == 0:
            graph.set_mute(Bus.music, block % 30 == 0)
        out = run(graph, buses, 1)
        for i in range(FRAMES):
            assert_equal(out[2 * i], out[2 * i + 1])
            assert_true(abs(out[2 * i] - last) <= 0.5 * MAX_STEP * 1.001)
            last = out[2 * i]
            lowest = min(lowest, last)
        assert_equal(last, 0.5 * graph.effective_gain(Bus.music))
    assert_equal(lowest, 0.0)
    assert_equal(last, 0.5)


def fade(mut graph: AudioMixerGraph, snap: MixerSnapshot, target: Float32) raises:
    """Runs a half-second crossfade and checks that the music gain moves monotonically onto `target`."""
    assert_true(graph.apply_snapshot(snap, 0.5))
    assert_equal(graph.active_snapshot, snap.name_hash)
    var start = graph.snapshot_gain(Bus.music)
    var last = start
    for step in range(1, 33):
        graph.advance_snapshot(1.0 / 64.0)
        var now = graph.snapshot_gain(Bus.music)
        assert_true((now - last) * (target - start) > 0.0)
        assert_almost_equal(now, start + (target - start) * Float32(step) / 32.0, atol=1e-6)
        last = now
    assert_equal(last, target)


def test_snapshots_crossfade_to_exact_endpoints() raises:
    var gameplay = MixerSnapshot(1)
    var pause = MixerSnapshot(2)
    assert_true(pause.set_bus(Bus.music, 0.3))
    assert_true(pause.set_bus(Bus.sfx, 1.0, muted=True))
    assert_false(pause.set_bus(Bus.ui, nan[DType.float32]()))
    var graph = AudioMixerGraph()
    assert_true(graph.set_gain(Bus.music, 0.5))
    fade(graph, pause, 0.3)
    assert_gains(graph, 0.0, 1.0, Float32(0.5) * Float32(0.3))
    fade(graph, gameplay, 1.0)
    assert_gains(graph, 1.0, 1.0, 0.5)

    # A fade that interrupts another starts from the gain it finds.
    assert_true(graph.apply_snapshot(pause, 1.0))
    graph.advance_snapshot(0.5)
    var midway = graph.snapshot_gain(Bus.music)
    assert_almost_equal(midway, 0.65, atol=1e-6)
    assert_true(graph.apply_snapshot(gameplay, 1.0))
    assert_equal(graph.snapshot_gain(Bus.music), midway)
    for bad in [Float32(-1.0), nan[DType.float32](), inf[DType.float32]()]:
        assert_false(graph.apply_snapshot(pause, bad))
        graph.advance_snapshot(bad)
    assert_equal(graph.snapshot_gain(Bus.music), midway)
    assert_true(graph.apply_snapshot(pause, 0.0))
    assert_equal(graph.snapshot_gain(Bus.music), 0.3)


def test_dialogue_ducks_music_and_releases() raises:
    var graph = AudioMixerGraph()
    assert_true(graph.set_parent(Bus.foley, Bus.dialogue))
    assert_true(graph.set_parent(Bus.ui, Bus.music))
    assert_true(graph.set_ducking(Bus.music, Bus.dialogue, 0.1, 2.0, 0.02, 0.2))
    assert_false(graph.set_ducking(Bus.music, Bus.music, 0.1, 2.0, 0.02, 0.2))
    assert_false(graph.set_ducking(Bus.music, Bus.dialogue, 0.0, 2.0, 0.02, 0.2))
    assert_false(graph.set_ducking(Bus.music, Bus.dialogue, 0.1, 0.5, 0.02, 0.2))
    assert_false(graph.set_ducking(Bus.music, Bus.dialogue, 0.1, 2.0, nan[DType.float32](), 0.2))
    assert_gains(graph, 1.0, 1.0, 1.0)

    var speech = silence()
    fill(speech, Bus.dialogue, 0.4)
    var last = graph.effective_gain(Bus.music)
    for _ in range(100):
        _ = run(graph, speech, 1)
        assert_true(graph.effective_gain(Bus.music) <= last)
        last = graph.effective_gain(Bus.music)
    assert_almost_equal(last, 0.5, atol=1e-4)  # 4x over the threshold at 2:1
    assert_equal(graph.effective_gain(Bus.ui), last)
    assert_equal(graph.effective_gain(Bus.dialogue), 1.0)

    # 0.2 s release: the level needs ln(4) time constants, 103 blocks, to fall back to the threshold.
    for block in range(110):
        _ = run(graph, silence(), 1)
        assert_true(graph.effective_gain(Bus.music) >= last)
        last = graph.effective_gain(Bus.music)
        assert_equal(last == 1.0, block >= 102)

    # Buses routed into the source count, an unheard source does not, and the master fader has no say.
    var steps = silence()
    fill(steps, Bus.foley, 0.4)
    assert_true(graph.set_gain(Bus.master, 0.25))
    _ = run(graph, steps, 100)
    assert_almost_equal(graph.effective_gain(Bus.music), 0.125, atol=1e-4)
    graph.set_mute(Bus.dialogue, True)
    _ = run(graph, steps, 120)
    assert_equal(graph.effective_gain(Bus.music), 0.25)
    graph.set_mute(Bus.dialogue, False)
    graph.set_solo(Bus.music, True)
    _ = run(graph, steps, 20)
    assert_equal(graph.effective_gain(Bus.music), 0.25)


def test_distance_curves() raises:
    var nan32 = nan[DType.float32]()
    var inf32 = inf[DType.float32]()
    # Gains halfway in distance (5.5) and in log distance (sqrt(10)), then at and past max_dist.
    var curves = [Curve.inverse_distance, Curve.linear_clamped, Curve.logarithmic, Curve.none]
    var at_mid = [Float32(1.0 / 5.5), Float32(0.5), Float32(0.25963731), Float32(1.0)]
    var at_log_mid = [Float32(0.31622777), Float32(0.75974693), Float32(0.5), Float32(1.0)]
    var at_far = [Float32(0.1), Float32(0.0), Float32(0.0), Float32(1.0)]
    for c in range(4):
        var m = curves[c]
        for d in [Float32(-1.0), Float32(0.0), Float32(1.0), -inf32]:
            assert_equal(compute_distance_attenuation(d, 1.0, 10.0, 1.0, m), 1.0)
        assert_almost_equal(compute_distance_attenuation(5.5, 1.0, 10.0, 1.0, m), at_mid[c], atol=1e-6)
        var log_mid = compute_distance_attenuation(sqrt(Float32(10.0)), 1.0, 10.0, 1.0, m)
        assert_almost_equal(log_mid, at_log_mid[c], atol=1e-6)
        for d in [Float32(10.0), Float32(50.0), inf32]:
            assert_almost_equal(compute_distance_attenuation(d, 1.0, 10.0, 1.0, m), at_far[c], atol=1e-6)
        var on_nan = Float32(1.0) if m == Curve.none else Float32(0.0)
        assert_equal(compute_distance_attenuation(nan32, 1.0, 10.0, 1.0, m), on_nan)
        assert_equal(compute_distance_attenuation(2.0, nan32, 10.0, 1.0, m), on_nan)

        var last: Float32 = 1.0
        for i in range(200):
            var gain = compute_distance_attenuation(Float32(i) * 0.1, 1.0, 10.0, 0.7, m)
            assert_true(gain <= last and gain >= 0.0)
            last = gain
        var extremes = [-inf32, Float32(-1.0), Float32(0.0), Float32(1.0), Float32(3e38), inf32]
        for d in extremes:
            for near in extremes:
                for far in extremes:
                    for rolloff in extremes:
                        var gain = compute_distance_attenuation(d, near, far, rolloff, m)
                        assert_true(gain >= 0.0 and gain <= 1.0)


def test_mixdown_matches_a_float64_sum_with_odd_block_sizes() raises:
    for frames in [1, 3, 4, 129]:
        var n = 2 * frames
        var graph = AudioMixerGraph()
        var idle = List[Float32](length=BUS_COUNT * n, fill=0.0)
        var buses = idle.copy()
        var out = List[Float32](length=n, fill=9.0)
        for b in range(BUS_COUNT):
            for i in range(n):
                buses[b * n + i] = Float32((b * 37 + i * 11) % 19 - 9) * 0.01
        assert_true(graph.set_gain(Bus.sfx, 0.7))
        assert_true(graph.set_gain(Bus.music, 0.3))
        for _ in range(480 // frames + 1):  # Past the opening ramp
            assert_true(graph.process_block(Span(idle), Span(out)))
        assert_true(graph.process_block(Span(buses), Span(out)))
        for i in range(n):
            var expected: Float64 = 0.0
            for b in range(BUS_COUNT):
                var gain = 0.7 if b == Bus.sfx.index() else (0.3 if b == Bus.music.index() else 1.0)
                expected += Float64(buses[b * n + i]) * gain
            assert_almost_equal(Float64(out[i]), expected, atol=2e-7)
        assert_false(graph.process_block(Span(buses)[: BUS_COUNT * n - 1], Span(out)))
        assert_false(graph.process_block(Span(buses), Span(out)[: n - 1]))
        assert_false(graph.process_block(Span(buses)[:0], Span(out)[:0]))


def test_output_is_finite_and_bounded() raises:
    var graph = AudioMixerGraph()
    assert_true(graph.set_ducking(Bus.music, Bus.dialogue, 0.1, 4.0, 0.0, 0.01))
    var buses = silence()
    fill(buses, Bus.dialogue, 3e38)
    fill(buses, Bus.sfx, -3e38)
    fill(buses, Bus.ui, nan[DType.float32]())
    fill(buses, Bus.music, inf[DType.float32]())
    for _ in range(20):
        for v in run(graph, buses, 1):
            assert_true(isfinite(v) and abs(v) <= 1.0)

    # The envelope comes back down after the bad block, and the clip is odd, monotonic and exact below the knee.
    _ = run(graph, silence(), 80)
    assert_equal(graph.effective_gain(Bus.music), 1.0)
    var last: Float32 = 0.0
    for i in range(1, 60):
        var level = Float32(i) * 0.05
        buses = silence()
        fill(buses, Bus.sfx, level)
        for frame in range(FRAMES):
            buses[Bus.sfx.index() * SAMPLES + 2 * frame + 1] = -level
        var out = run(graph, buses, 1)
        assert_equal(out[0], -out[1])
        assert_true(out[0] > last and out[0] < 1.0)
        if level <= SOFT_CLIP_KNEE:
            assert_equal(out[0], level)
        elif i == 20:
            assert_almost_equal(out[0], 0.9, atol=1e-6)  # A unit input lands halfway between the knee and 1
        last = out[0]


def test_non_positive_sample_rate_and_extreme_ducking_stay_finite() raises:
    for sr in [0, -48000]:
        var graph = AudioMixerGraph(sample_rate=sr)
        var buses = silence()
        fill(buses, Bus.sfx, 0.5)
        for v in run(graph, buses, 4):
            assert_true(isfinite(v) and abs(v) <= 1.0)
        assert_true(isfinite(graph.effective_gain(Bus.sfx)))

    var graph = AudioMixerGraph()
    assert_true(graph.set_gain(Bus.dialogue, 4.0))
    var snap = MixerSnapshot(1)
    assert_true(snap.set_bus(Bus.dialogue, 4.0))
    assert_true(graph.apply_snapshot(snap, 0.0))
    assert_true(graph.set_ducking(Bus.music, Bus.dialogue, Float32(1e-32), 1.0, 0.0, 0.01))
    var buses = silence()
    fill(buses, Bus.dialogue, Float32(1e6))
    fill(buses, Bus.music, 0.5)
    for _ in range(10):
        for v in run(graph, buses, 1):
            assert_true(isfinite(v) and abs(v) <= 1.0)
        assert_true(isfinite(graph.effective_gain(Bus.music)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
