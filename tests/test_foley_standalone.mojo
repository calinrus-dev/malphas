"""Standalone isolated verification test for `malphas_foley` (depends ONLY on `math`)."""

from std.collections import List
from std.math import isfinite
from std.memory import bitcast
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true
from math import PI, Quat, TILE_WIDTH, TileF32
from foley import FOLEY_CONTROL_FRAMES, FOLEY_MAX_VOICES, FoleyBank, FoleyKind
from foley.dsp import BiquadTile

comptime NAN: Float32 = Float32(0.0) / Float32(0.0)
comptime INF: Float32 = Float32(1.0) / Float32(0.0)
comptime BLOCK: Int = 128


def _kinds() -> List[FoleyKind]:
    return [FoleyKind.footstep, FoleyKind.jump, FoleyKind.land, FoleyKind.wall_thud, FoleyKind.pickup_chime]


def _signals(frames: Int = BLOCK) -> List[Float32]:
    """Room for one mono signal per voice of a tile."""
    return List[Float32](length=TILE_WIDTH * frames, fill=0.0)


def _play_to_end(kind: FoleyKind, occlusion: Float32) raises -> List[Float32]:
    """Every sample of one voice."""
    var bank = FoleyBank(48000)
    assert_true(bank.start(3, kind, 1.0, 7, occlusion))
    var samples = List[Float32]()
    var signals = _signals()
    while bank.active_voices() > 0:
        assert_true(bank.render_tile(0, Span(signals)))
        samples.extend(Span(signals)[3 * BLOCK : 4 * BLOCK])
    return samples^


def test_occlusion_drops_energy_and_treble() raises:
    # Butterworth gain at a cutoff of 0.1 of the sample rate: 1 at DC and sqrt(1/2) at the cutoff.
    var omega = Float32(0.2) * PI
    var dc = BiquadTile.identity()
    var tone = BiquadTile.identity()
    dc.set_low_pass(TileF32(omega))
    tone.set_low_pass(TileF32(omega))
    var peak = Float32(0.0)
    var settled = Float32(0.0)
    var phasor = Quat.identity()
    var turn = Quat.from_yaw(2.0 * omega)
    for i in range(400):
        settled = dc.step(TileF32(1.0))[0]
        var y = tone.step(TileF32(phasor.y))[0]
        phasor = phasor.mul(turn)
        if i >= 200:
            peak = max(peak, abs(y))
    assert_almost_equal(settled, Float32(1.0), atol=1e-5)
    assert_almost_equal(peak, Float32(0.70710678), atol=4e-3)

    for kind in _kinds():
        var previous_energy = Float64(1e9)
        var previous_treble = Float64(1e9)
        for occlusion in [Float32(0.0), Float32(0.5), Float32(1.0)]:
            var samples = _play_to_end(kind, occlusion)
            var energy = Float64(0.0)
            var slope = Float64(0.0)
            for i in range(1, len(samples)):
                var step = Float64(samples[i] - samples[i - 1])
                energy += Float64(samples[i]) * Float64(samples[i])
                slope += step * step
            assert_true(energy > 0.0 and energy < 0.8 * previous_energy)
            assert_true(slope / energy < previous_treble)
            previous_energy = energy
            previous_treble = slope / energy


def test_rejected_arguments_change_nothing() raises:
    var bank = FoleyBank(48000)
    assert_true(bank.start(5, FoleyKind.land, 0.5))
    var before = bank.loudness(5)
    for bad in [NAN, INF, -INF, Float32(-0.01), Float32(1.01)]:
        assert_false(bank.start(5, FoleyKind.jump, bad))
        assert_false(bank.start(5, FoleyKind.jump, 1.0, 0, bad))
    assert_false(bank.start(-1, FoleyKind.jump) or bank.start(FOLEY_MAX_VOICES, FoleyKind.jump))
    assert_true(bank.active_voices() == 1 and bank.loudness(5) == before)
    var signals = _signals()
    for short in [1, TILE_WIDTH * FOLEY_CONTROL_FRAMES - 1, TILE_WIDTH * (FOLEY_CONTROL_FRAMES + 5)]:
        assert_false(bank.render_tile(0, Span(signals)[0:short]))
    assert_equal(bank.loudness(5), before)


def test_voice_lifetime_and_block_sizes() raises:
    var bank = FoleyBank(48000)
    for i in range(FOLEY_MAX_VOICES):
        assert_equal(bank.free_slot().value(), i)
        assert_true(bank.start(i, _kinds()[i % 5], 0.5, UInt32(i)))
    assert_true(not bank.free_slot() and bank.active_voices() == FOLEY_MAX_VOICES)

    # Every slot has a signal of its own, and two blocks of 128 frames give the samples of one of 256.
    var twin = bank.copy()
    var whole = _signals(2 * BLOCK)
    var halves = [_signals(), _signals()]
    for block in range(300):
        for tile in range(FOLEY_MAX_VOICES // TILE_WIDTH):
            assert_true(bank.render_tile(tile, Span(whole)))
            for half in range(2):
                assert_true(twin.render_tile(tile, Span(halves[half])))
            for i in range(len(whole)):
                var frame = i % (2 * BLOCK)
                assert_equal(whole[i], halves[frame // BLOCK][i // (2 * BLOCK) * BLOCK + frame % BLOCK])
            if block == 0:
                for lane in range(TILE_WIDTH):
                    var peak = Float32(0.0)
                    for i in range(lane * 2 * BLOCK, (lane + 1) * 2 * BLOCK):
                        peak = max(peak, abs(whole[i]))
                    assert_true(peak > 0.01)
    assert_equal(bank.active_voices(), 0)
    for s in whole:
        assert_equal(s, Float32(0.0))


def test_loudness_ranks_voices_to_replace() raises:
    var bank = FoleyBank(48000)
    var signals = _signals()
    assert_equal(bank.loudness(0), Float32(0.0))
    assert_true(bank.start(0, FoleyKind.pickup_chime))
    for _ in range(100):  # The first 0.27 s of a chime of 1.3 s
        assert_true(bank.render_tile(0, Span(signals)))
    assert_true(bank.start(1, FoleyKind.footstep, 0.1) and bank.start(2, FoleyKind.land, 1.0, 0, 1.0))
    assert_true(bank.start(3, FoleyKind.wall_thud))
    # Soft, late in its decay, behind a wall and just struck.
    assert_true(bank.loudness(1) < bank.loudness(0) and bank.loudness(0) < bank.loudness(2))
    assert_true(bank.loudness(2) < bank.loudness(3) and bank.loudness(3) == 1.0)

    # A new voice in a busy slot keeps nothing of the one before.
    var fresh = FoleyBank(48000)
    assert_true(bank.start(0, FoleyKind.jump, 0.8, 3) and fresh.start(0, FoleyKind.jump, 0.8, 3))
    var reference = _signals()
    assert_true(bank.render_tile(0, Span(signals)) and fresh.render_tile(0, Span(reference)))
    for i in range(BLOCK):
        assert_equal(signals[i], reference[i])


def test_render_checksum() raises:
    """64 voices in blocks of 128 frames give one FNV-1a value at every optimization level."""
    var bank = FoleyBank(48000)
    var signals = _signals()
    var hash = UInt64(0xCBF29CE484222325)
    var seed = 0
    for _ in range(96):
        while bank.free_slot():
            assert_true(bank.start(
                bank.free_slot().value(), _kinds()[seed % 5], Float32(seed % 4 + 1) * 0.25, UInt32(seed),
                Float32(seed % 5) * 0.25,
            ))
            seed += 1
        for tile in range(FOLEY_MAX_VOICES // TILE_WIDTH):
            assert_true(bank.render_tile(tile, Span(signals)))
            for s in signals:
                hash = (hash ^ UInt64(bitcast[DType.uint32, 1](s))) * 0x100000001B3
            hash = (hash ^ UInt64(bitcast[DType.uint32, 1](bank.loudness(tile)))) * 0x100000001B3
    assert_equal(hash, UInt64(9673080888122872256))


def test_boundary_rates_and_silence() raises:
    for rate in [8000, 192000]:
        var silent = FoleyBank(rate)
        var loud = FoleyBank(rate)
        for i in range(5):
            # The seed whose hash is 0, which would leave the noise generator stuck.
            assert_true(silent.start(i, _kinds()[i], 0.0, 0x61C88647) and loud.start(i, _kinds()[i], 1.0, 0x61C88647))
        var signals = _signals()
        var energy = Float64(0.0)
        for _ in range(16):
            assert_true(silent.render_tile(0, Span(signals)))
            for s in signals:
                assert_equal(s, Float32(0.0))
            assert_true(loud.render_tile(0, Span(signals)))
            for s in signals:
                assert_true(isfinite(s) and abs(s) < 4.0)
                energy += Float64(s) * Float64(s)
        assert_true(energy > 0.0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
