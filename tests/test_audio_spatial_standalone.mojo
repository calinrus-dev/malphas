"""Standalone isolated verification test for `malphas_audio_spatial` (depends ONLY on `math`)."""

from std.collections import List
from std.math import isfinite
from std.memory import bitcast
from std.testing import TestSuite, assert_almost_equal, assert_equal, assert_false, assert_true
from math import HALF_PI, PI, Quat, TileF32, Vec3f
from audio_spatial import (
    MAX_ITD_S,
    MAX_VOICES,
    SOFT_CLIP_CEILING,
    SPEED_OF_SOUND,
    BiquadTile,
    DistanceRolloff,
    EmitterLanes,
    FoleyKind,
    Listener3D,
    RolloffModel,
    SpatialCues,
    SpatialEmitter,
    SpatialMixer,
    VoiceHandle,
    doppler_pitch,
    soft_clip,
    spatialize,
)

comptime NAN: Float32 = Float32(0.0) / Float32(0.0)
comptime INF: Float32 = Float32(1.0) / Float32(0.0)
comptime AHEAD = Vec3f(0.0, 0.0, -1.0)


def _kinds() -> List[FoleyKind]:
    return [FoleyKind.footstep, FoleyKind.jump, FoleyKind.land, FoleyKind.wall_thud, FoleyKind.pickup_chime]


def _cues(emitter: SpatialEmitter, yaw: Float32 = 0.0) -> SpatialCues[1]:
    return spatialize(Listener3D(Vec3f(0.0, 0.0, 0.0), Quat.from_yaw(yaw)), EmitterLanes[1](emitter))


def _play_to_end(kind: FoleyKind, emitter: SpatialEmitter) raises -> List[Float32]:
    """Every rendered sample of one voice, interleaved."""
    var mixer = SpatialMixer(48000)
    assert_true(Bool(mixer.play(kind, emitter, 1.0, 7)))
    var samples = List[Float32]()
    var block = List[Float32](length=256, fill=0.0)
    while mixer.active_voices() > 0:
        assert_true(mixer.render(Span(block)))
        samples.extend(Span(block))
    return samples^


def _energy(samples: List[Float32], channel: Int) -> Float64:
    var sum = Float64(0.0)
    for i in range(channel, len(samples), 2):
        sum += Float64(samples[i]) * Float64(samples[i])
    return sum


def test_rolloff_values_and_monotonicity() raises:
    var models = [
        (DistanceRolloff(RolloffModel.inverse, 1.0, 11.0, 1.0), Float32(0.5), Float32(1.0 / 11.0)),
        (DistanceRolloff(RolloffModel.linear, 1.0, 11.0, 1.0), Float32(0.9), Float32(0.0)),
        (DistanceRolloff(RolloffModel.exponential, 1.0, 11.0, 2.0), Float32(0.25), Float32(1.0 / 121.0)),
    ]
    for entry in models:
        var lanes = EmitterLanes[1](SpatialEmitter(AHEAD, rolloff=entry[0]))
        assert_equal(lanes.attenuation(0.0), Float32(1.0))
        assert_equal(lanes.attenuation(1.0), Float32(1.0))
        assert_almost_equal(lanes.attenuation(2.0), entry[1], atol=1e-6)
        assert_almost_equal(lanes.attenuation(11.0), entry[2], atol=1e-6)
        assert_equal(lanes.attenuation(500.0), lanes.attenuation(11.0))
        var previous = Float32(1.0)
        for i in range(1, 401):
            var gain = lanes.attenuation(1.0 + Float32(i) * 0.025)
            assert_true(gain < previous and gain >= 0.0)
            previous = gain


def test_panning_balance_and_interaural_cues() raises:
    for i in range(33):
        var angle = Float32(i) * PI / 16.0
        var source = Quat.from_yaw(angle).rotate_vec3(AHEAD)
        var cues = _cues(SpatialEmitter(source))
        var mirrored = _cues(SpatialEmitter(Vec3f(-source.x, source.y, source.z)))
        assert_almost_equal(cues.gain_left * cues.gain_left + cues.gain_right * cues.gain_right, Float32(1.0), atol=2e-6)
        assert_equal(cues.gain_left, mirrored.gain_right)
        assert_equal(cues.itd_s, -mirrored.itd_s)
        assert_true(abs(cues.itd_s) <= MAX_ITD_S * 1.000001)

    var right = _cues(SpatialEmitter(Vec3f(1.0, 0.0, 0.0)))
    assert_true(right.gain_right > 3.0 * right.gain_left and right.gain_left > 0.0)
    assert_almost_equal(right.itd_s, MAX_ITD_S, atol=1e-9)
    # A quarter turn to the left puts what was ahead at the right ear.
    var turned = _cues(SpatialEmitter(AHEAD), HALF_PI)
    assert_almost_equal(turned.gain_right, right.gain_right, atol=1e-6)
    for centered in [AHEAD, Vec3f(0.0, 3.0, 0.0), Vec3f(0.0, 0.0, 0.0)]:
        var cues = _cues(SpatialEmitter(centered))
        assert_equal(cues.gain_left, cues.gain_right)
        assert_equal(cues.itd_s, Float32(0.0))

    # 0.65 ms is 31.2 frames at 48 kHz: the far ear hears the attack 31 frames late.
    var samples = _play_to_end(FoleyKind.wall_thud, SpatialEmitter(Vec3f(1.0, 0.0, 0.0)))
    var first = [-1, -1]
    for i in range(len(samples)):
        if first[i % 2] < 0 and samples[i] != 0.0:
            first[i % 2] = i // 2
    assert_equal(first[0] - first[1], 31)
    assert_true(_energy(samples, 1) > 9.0 * _energy(samples, 0))


def test_doppler_clamp_and_rejected_values() raises:
    var c = SPEED_OF_SOUND
    assert_equal(doppler_pitch[1](0.0, 0.0), Float32(1.0))
    assert_almost_equal(doppler_pitch[1](0.0, 34.3), Float32(1.0 / 0.9), atol=1e-6)
    assert_almost_equal(doppler_pitch[1](-34.3, 0.0), Float32(0.9), atol=1e-6)
    for speed in [c * 0.5, c, c * 4.0, INF]:
        assert_equal(doppler_pitch[1](speed, speed), Float32(2.0))
        assert_equal(doppler_pitch[1](-speed, -speed), Float32(0.5))
    assert_equal(doppler_pitch[1](NAN, NAN), Float32(1.0))
    var closing = _cues(SpatialEmitter(Vec3f(0.0, 0.0, -9.0), Vec3f(0.0, 0.0, 20.0)))
    var leaving = _cues(SpatialEmitter(Vec3f(0.0, 0.0, -9.0), Vec3f(0.0, 0.0, -20.0)))
    assert_true(closing.pitch > 1.05 and leaving.pitch < 0.95)

    var mixer = SpatialMixer(48000)
    var here = Vec3f(0.0, 0.0, 0.0)
    var voice = mixer.play(FoleyKind.land, SpatialEmitter(AHEAD)).value()
    for bad in [NAN, INF, -INF]:
        var rejected = [
            SpatialEmitter(Vec3f(0.0, bad, 0.0)),
            SpatialEmitter(AHEAD, Vec3f(bad, 0.0, 0.0)),
            SpatialEmitter(AHEAD, gain=bad),
            SpatialEmitter(AHEAD, occlusion=bad),
            SpatialEmitter(AHEAD, rolloff=DistanceRolloff(RolloffModel.linear, 1.0, bad, 1.0)),
        ]
        for emitter in rejected:
            assert_false(Bool(mixer.play(FoleyKind.land, emitter)))
            assert_false(mixer.update_emitter(voice, emitter))
        assert_false(Bool(mixer.play(FoleyKind.land, SpatialEmitter(AHEAD), bad)))
        assert_false(mixer.set_listener(Listener3D(Vec3f(bad, 0.0, 0.0), Quat.identity())))
        assert_false(mixer.set_listener(Listener3D(here, Quat.identity(), Vec3f(0.0, 0.0, bad))))
        assert_false(mixer.set_listener(Listener3D(here, Quat(bad, 0.0, 0.0, 1.0))))
    assert_false(mixer.set_listener(Listener3D(here, Quat(0.0, 0.0, 0.0, 0.0))))
    assert_false(Bool(mixer.play(FoleyKind.land, SpatialEmitter(AHEAD, rolloff=DistanceRolloff(RolloffModel.linear, 5.0, 5.0, 1.0)))))
    assert_equal(mixer.active_voices(), 1)
    assert_equal(mixer.listener.right.x, Float32(1.0))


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
            var samples = _play_to_end(kind, SpatialEmitter(AHEAD, occlusion=occlusion))
            var energy = _energy(samples, 0)
            var slope = Float64(0.0)
            for i in range(2, len(samples), 2):
                var step = Float64(samples[i] - samples[i - 2])
                slope += step * step
            assert_true(energy > 0.0 and energy < 0.8 * previous_energy)
            assert_true(slope / energy < previous_treble)
            previous_energy = energy
            previous_treble = slope / energy


def test_soft_clip_ceiling() raises:
    var previous = Float32(-1.0)
    for i in range(-800, 801):
        var x = Float32(i) * 0.005
        var y = soft_clip[1](x)
        assert_true(y >= previous - 1e-6 and abs(y) < 1.0)
        assert_equal(y, -soft_clip[1](-x))
        previous = y
    assert_almost_equal(soft_clip[1](0.01), Float32(0.00999), atol=1e-6)
    for loud in [Float32(3.0), Float32(1e30), INF]:
        assert_almost_equal(soft_clip[1](loud), SOFT_CLIP_CEILING, atol=1e-6)

    var mixer = SpatialMixer(48000)
    for i in range(MAX_VOICES):
        _ = mixer.play(_kinds()[i % 5], SpatialEmitter(AHEAD, gain=1e9), 1.0, UInt32(i))
    var block = List[Float32](length=512, fill=0.0)
    var peak = Float32(0.0)
    for _ in range(8):
        assert_true(mixer.render(Span(block)))
        for s in block:
            assert_true(isfinite(s) and abs(s) < 1.0)
            peak = max(peak, abs(s))
    assert_true(peak > 0.99)


def test_voice_lifetime_and_block_sizes() raises:
    var mixer = SpatialMixer(48000)
    var voices = List[VoiceHandle]()
    for i in range(MAX_VOICES):
        voices.append(mixer.play(_kinds()[i % 5], SpatialEmitter(AHEAD), 0.5, UInt32(i)).value())
    assert_false(Bool(mixer.play(FoleyKind.footstep, SpatialEmitter(AHEAD))))
    assert_equal(mixer.active_voices(), MAX_VOICES)

    var twin = mixer.copy()
    var whole = List[Float32](length=512, fill=0.0)
    var halves = List[Float32](length=512, fill=0.0)
    for _ in range(300):
        assert_true(mixer.render(Span(whole)))
        assert_true(twin.render(Span(halves)[0:256]))
        assert_true(twin.render(Span(halves)[256:512]))
        for i in range(512):
            assert_equal(whole[i], halves[i])
    assert_equal(mixer.active_voices(), 0)
    for s in whole:
        assert_equal(s, Float32(0.0))
    assert_false(mixer.render(Span(whole)[0:100]))

    # Slot 0 is free again, and the old handle does not reach its next voice.
    var reused = mixer.play(FoleyKind.footstep, SpatialEmitter(AHEAD)).value()
    assert_equal(reused.slot, voices[0].slot)
    assert_true(mixer.is_playing(reused) and not mixer.is_playing(voices[0]))
    assert_false(mixer.update_emitter(voices[0], SpatialEmitter(AHEAD)))
    assert_true(mixer.update_emitter(reused, SpatialEmitter(Vec3f(4.0, 0.0, 0.0), occlusion=1.0)))


def test_mix_checksum() raises:
    """64 voices, a moving listener and 128-frame blocks give one FNV-1a value at every optimization level."""
    var mixer = SpatialMixer(48000)
    var models = [RolloffModel.inverse, RolloffModel.linear, RolloffModel.exponential]
    var block = List[Float32](length=256, fill=0.0)
    var hash = UInt64(0xCBF29CE484222325)
    var seed = 0
    for n in range(96):
        while mixer.active_voices() < MAX_VOICES:
            var x = Float32((seed * 37) % 41) - 20.0
            var z = Float32((seed * 23) % 31) - 15.0
            var emitter = SpatialEmitter(
                Vec3f(x, Float32(seed % 3), z), Vec3f(z, 0.0, -x), 0.4, Float32(seed % 5) * 0.25,
                DistanceRolloff(models[seed % 3], 1.0, 40.0, 0.9),
            )
            assert_true(Bool(mixer.play(_kinds()[seed % 5], emitter, Float32(seed % 4 + 1) * 0.25, UInt32(seed))))
            seed += 1
        var t = Float32(n) / 96.0
        assert_true(mixer.set_listener(Listener3D(Vec3f(t * 6.0, 1.7, 0.0), Quat(0.0, t, 0.0, 1.0 - t), Vec3f(6.0, 0.0, 0.0))))
        assert_true(mixer.render(Span(block)))
        for s in block:
            hash = (hash ^ UInt64(bitcast[DType.uint32, 1](s))) * 0x100000001B3
    assert_equal(hash, UInt64(9683850802698359951))



def test_nan_clip_overflow_listener_and_boundary_rates() raises:
    assert_equal(soft_clip[1](NAN), Float32(0.0))
    assert_almost_equal(soft_clip[1](-INF), -SOFT_CLIP_CEILING, atol=1e-6)
    assert_almost_equal(soft_clip[1](INF), SOFT_CLIP_CEILING, atol=1e-6)

    var l_x = Listener3D(Vec3f(0.0, 0.0, 0.0), Quat(Float32(1.0e20), 0.0, 0.0, 0.0))
    var l_y = Listener3D(Vec3f(0.0, 0.0, 0.0), Quat(0.0, Float32(1.0e20), 0.0, 0.0))
    var l_xy = Listener3D(Vec3f(0.0, 0.0, 0.0), Quat(Float32(1.0e20), Float32(1.0e20), 0.0, 0.0))
    assert_true(l_x.is_valid() and l_y.is_valid() and l_xy.is_valid())
    assert_almost_equal(l_x.right.x, Float32(1.0), atol=1e-5)
    assert_almost_equal(l_y.right.x, Float32(-1.0), atol=1e-5)
    assert_almost_equal(l_xy.right.y, Float32(1.0), atol=1e-5)

    var l_zero = Listener3D(Vec3f(0.0, 0.0, 0.0), Quat(0.0, 0.0, 0.0, 0.0))
    var l_inf = Listener3D(Vec3f(0.0, 0.0, 0.0), Quat(INF, 0.0, 0.0, 0.0))
    assert_false(l_zero.is_valid())
    assert_false(l_inf.is_valid())

    var block = List[Float32](length=256, fill=0.0)
    var listener = Listener3D(Vec3f(0.0, 0.0, 0.0), Quat.identity())
    for side in [Float32(-5.0), Float32(5.0)]:
        var cues = spatialize(listener, EmitterLanes[8](SpatialEmitter(Vec3f(side, 0.0, 0.0))))
        var itd_frames = cues.itd_s[0] * Float32(192000.0)
        assert_almost_equal(itd_frames, Float32(124.8) if side > 0.0 else Float32(-124.8), atol=1e-2)
        for sr in [8000, 192000]:
            var silent_mix = SpatialMixer(sr)
            var loud_mix = SpatialMixer(sr)
            for kind in _kinds():
                assert_true(Bool(silent_mix.play(kind, SpatialEmitter(Vec3f(side, 0.0, 0.0)), 0.0, UInt32(0x61C88647))))
                assert_true(Bool(loud_mix.play(kind, SpatialEmitter(Vec3f(side, 0.0, 0.0)), 1.0, UInt32(0x61C88647))))
            var left_e = Float64(0.0)
            var right_e = Float64(0.0)
            for _ in range(16):
                assert_true(silent_mix.render(Span(block)))
                for s in block:
                    assert_equal(s, Float32(0.0))
                assert_true(loud_mix.render(Span(block)))
                for i in range(0, len(block), 2):
                    assert_true(isfinite(block[i]) and abs(block[i]) < 1.0)
                    assert_true(isfinite(block[i + 1]) and abs(block[i + 1]) < 1.0)
                    left_e += Float64(block[i]) * Float64(block[i])
                    right_e += Float64(block[i + 1]) * Float64(block[i + 1])
            assert_true(left_e > 0.0 and right_e > 0.0)
            assert_true(right_e > left_e if side > 0.0 else left_e > right_e)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
