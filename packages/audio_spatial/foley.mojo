"""Procedural one-shots: two decaying partials and a band of enveloped noise, eight voices per tile."""

from math import PI, TileF32, sincos_tile_fast
from math.xform import TileBool, TileI32, TileU32
from .dsp import BiquadTile, exp2_lanes

# Pitch, filters and layer onsets change on this grid. The output does not depend on the block size.
comptime FOLEY_CONTROL_FRAMES: Int = 32
comptime MAX_OMEGA: Float32 = 0.9 * PI
comptime _INT32_TO_UNIT: Float32 = 1.0 / 2147483648.0
comptime _NEVER: Int32 = Int32.max


enum FoleyKind(TrivialRegisterPassable, Equatable):
    case footstep
    case jump
    case land
    case wall_thud
    case pickup_chime


@fieldwise_init
struct FoleyPatch(TrivialRegisterPassable):
    """Recipe of a one-shot. Decays are half-lives in seconds."""
    var body_hz: Float32
    var body_level: Float32
    var body_decay_s: Float32
    # The second partial starts `tail_onset_s` later and strikes the noise again: toe after heel, second note of a chime.
    var tail_hz: Float32
    var tail_level: Float32
    var tail_decay_s: Float32
    var tail_onset_s: Float32
    var noise_hz: Float32
    var noise_half_inv_q: Float32
    var noise_level: Float32
    var noise_attack_s: Float32
    var noise_decay_s: Float32
    var noise_tail_level: Float32
    # Every frequency starts at `1 + glide` times its value and settles with `glide_decay_s`.
    var glide: Float32
    var glide_decay_s: Float32
    var duration_s: Float32

    @staticmethod
    def of(kind: FoleyKind) -> Self:
        match kind:
            case FoleyKind.footstep:
                return Self(
                    body_hz=82.0, body_level=0.50, body_decay_s=0.014,
                    tail_hz=128.0, tail_level=0.20, tail_decay_s=0.010, tail_onset_s=0.060,
                    noise_hz=1150.0, noise_half_inv_q=0.8, noise_level=0.55, noise_attack_s=0.0006,
                    noise_decay_s=0.009, noise_tail_level=0.30, glide=0.45, glide_decay_s=0.010, duration_s=0.22,
                )
            case FoleyKind.jump:
                return Self(
                    body_hz=170.0, body_level=0.08, body_decay_s=0.030,
                    tail_hz=0.0, tail_level=0.0, tail_decay_s=0.010, tail_onset_s=0.0,
                    noise_hz=1700.0, noise_half_inv_q=0.45, noise_level=3.6, noise_attack_s=0.035,
                    noise_decay_s=0.055, noise_tail_level=3.6, glide=-0.75, glide_decay_s=0.070, duration_s=0.70,
                )
            case FoleyKind.land:
                return Self(
                    body_hz=58.0, body_level=0.85, body_decay_s=0.032,
                    tail_hz=96.0, tail_level=0.30, tail_decay_s=0.018, tail_onset_s=0.028,
                    noise_hz=620.0, noise_half_inv_q=0.8, noise_level=0.75, noise_attack_s=0.001,
                    noise_decay_s=0.018, noise_tail_level=0.45, glide=0.60, glide_decay_s=0.014, duration_s=0.45,
                )
            case FoleyKind.wall_thud:
                return Self(
                    body_hz=71.0, body_level=0.75, body_decay_s=0.026,
                    tail_hz=163.0, tail_level=0.35, tail_decay_s=0.012, tail_onset_s=0.0,
                    noise_hz=310.0, noise_half_inv_q=0.9, noise_level=0.70, noise_attack_s=0.0004,
                    noise_decay_s=0.010, noise_tail_level=0.70, glide=0.35, glide_decay_s=0.008, duration_s=0.36,
                )
            case FoleyKind.pickup_chime:
                return Self(
                    body_hz=1318.51, body_level=0.32, body_decay_s=0.060,
                    tail_hz=1975.53, tail_level=0.32, tail_decay_s=0.090, tail_onset_s=0.075,
                    noise_hz=6000.0, noise_half_inv_q=0.2, noise_level=0.03, noise_attack_s=0.0005,
                    noise_decay_s=0.008, noise_tail_level=0.03, glide=0.0, glide_decay_s=0.010, duration_s=1.30,
                )


@fieldwise_init
struct PartialTile(TrivialRegisterPassable):
    """Eight decaying sines, each a phasor that turns by `omega` per sample."""
    var omega: TileF32
    var decay: TileF32
    var re: TileF32
    var im: TileF32
    var turn_re: TileF32
    var turn_im: TileF32

    @staticmethod
    def silent() -> Self:
        var zero = TileF32(0.0)
        return Self(zero, zero, zero, zero, zero, zero)

    @always_inline
    def tune(mut self, scale: TileF32):
        var sc = sincos_tile_fast(min(self.omega * scale, TileF32(MAX_OMEGA)))
        self.turn_re = self.decay * sc[1]
        self.turn_im = self.decay * sc[0]

    @always_inline
    def step(mut self) -> TileF32:
        var re = self.turn_re.fma(self.re, -(self.turn_im * self.im))
        self.im = self.turn_im.fma(self.re, self.turn_re * self.im)
        self.re = re
        return self.im


@always_inline
def _hash_u32(x_in: UInt32) -> UInt32:
    """MurmurHash3 finalizer."""
    var x = (x_in ^ (x_in >> 16)) * 0x85EBCA6B
    x = (x ^ (x >> 13)) * 0xC2B2AE35
    return x ^ (x >> 16)


@always_inline
def _decay_per(steps_per_s: Float32, half_life_s: Float32) -> Float32:
    return exp2_lanes[1](-1.0 / (half_life_s * steps_per_s))


@fieldwise_init
struct FoleyTile(TrivialRegisterPassable):
    """Eight foley voices. A cleared lane is silent and never finishes."""
    var body: PartialTile
    var tail: PartialTile
    var band: BiquadTile
    var noise_state: TileU32
    var noise_omega: TileF32
    var noise_half_inv_q: TileF32
    # The noise envelope is the difference of two exponentials, which sets its attack and its decay.
    var env_slow: TileF32
    var env_fast: TileF32
    var env_slow_decay: TileF32
    var env_fast_decay: TileF32
    var glide: TileF32
    var glide_decay: TileF32
    var tail_level: TileF32
    var noise_tail_level: TileF32
    var tail_onset: TileI32
    var age: TileI32
    var duration: TileI32

    @staticmethod
    def silent() -> Self:
        var zero = TileF32(0.0)
        return Self(
            PartialTile.silent(), PartialTile.silent(), BiquadTile.identity(), TileU32(0), zero, zero,
            zero, zero, zero, zero, zero, zero, zero, zero, TileI32(_NEVER), TileI32(0), TileI32(_NEVER),
        )

    def clear(mut self, lane: Int):
        self.body.re[lane] = 0.0
        self.body.im[lane] = 0.0
        self.tail.re[lane] = 0.0
        self.tail.im[lane] = 0.0
        self.band.z1[lane] = 0.0
        self.band.z2[lane] = 0.0
        self.noise_state[lane] = 0
        self.env_slow[lane] = 0.0
        self.env_fast[lane] = 0.0
        self.tail_onset[lane] = _NEVER
        self.age[lane] = 0
        self.duration[lane] = _NEVER

    def start(mut self, lane: Int, patch: FoleyPatch, intensity: Float32, seed: UInt32, sample_rate: Float32):
        """`seed` varies pitch by up to 6 % and level by up to 12 %. A softer `intensity` is also duller."""
        self.clear(lane)
        var h = _hash_u32(seed + 0x9E3779B9)
        var pitch_draw = Float32(h.cast[DType.int32]()) * _INT32_TO_UNIT
        var level_draw = Float32(_hash_u32(h).cast[DType.int32]()) * _INT32_TO_UNIT
        var omega_per_hz = 2.0 * PI / sample_rate * pitch_draw.fma(0.06, 1.0)
        var level = intensity * level_draw.fma(0.12, 1.0)

        self.body.omega[lane] = patch.body_hz * omega_per_hz
        self.body.decay[lane] = _decay_per(sample_rate, patch.body_decay_s)
        self.body.re[lane] = patch.body_level * level
        self.tail.omega[lane] = patch.tail_hz * omega_per_hz
        self.tail.decay[lane] = _decay_per(sample_rate, patch.tail_decay_s)
        self.tail_level[lane] = patch.tail_level * level
        self.noise_state[lane] = h | 1
        self.noise_omega[lane] = patch.noise_hz * omega_per_hz * intensity.fma(0.4, 0.6)
        self.noise_half_inv_q[lane] = patch.noise_half_inv_q
        self.env_slow[lane] = patch.noise_level * level
        self.env_fast[lane] = patch.noise_level * level
        self.env_slow_decay[lane] = _decay_per(sample_rate, patch.noise_decay_s)
        self.env_fast_decay[lane] = _decay_per(sample_rate, patch.noise_attack_s)
        self.noise_tail_level[lane] = patch.noise_tail_level * level
        self.glide[lane] = patch.glide
        self.glide_decay[lane] = _decay_per(sample_rate / Float32(FOLEY_CONTROL_FRAMES), patch.glide_decay_s)
        var onset_steps = round(patch.tail_onset_s * sample_rate / Float32(FOLEY_CONTROL_FRAMES))
        self.tail_onset[lane] = Int32(onset_steps) * Int32(FOLEY_CONTROL_FRAMES)
        self.duration[lane] = Int32(patch.duration_s * sample_rate)

    @always_inline
    def begin_control_step(mut self, pitch: TileF32):
        """Retunes the voices for the next `FOLEY_CONTROL_FRAMES` samples."""
        var struck = self.age.eq(self.tail_onset)
        self.tail.re = struck.select(self.tail_level, self.tail.re)
        self.env_slow = struck.select(self.noise_tail_level, self.env_slow)
        self.env_fast = struck.select(self.noise_tail_level, self.env_fast)

        var scale = self.glide.fma(pitch, pitch)
        self.glide *= self.glide_decay
        self.body.tune(scale)
        self.tail.tune(scale)
        self.band.set_band_pass(min(self.noise_omega * scale, TileF32(MAX_OMEGA)), self.noise_half_inv_q)
        self.age += Int32(FOLEY_CONTROL_FRAMES)

    @always_inline
    def finished(self) -> TileBool:
        return self.age.ge(self.duration)

    @always_inline
    def step(mut self) -> TileF32:
        var x = self.noise_state
        x ^= x << 13
        x ^= x >> 17
        x ^= x << 5
        self.noise_state = x
        var white = x.cast[DType.int32]().cast[DType.float32]() * _INT32_TO_UNIT
        var envelope = self.env_slow.fma(self.env_slow_decay, -(self.env_fast * self.env_fast_decay))
        self.env_slow *= self.env_slow_decay
        self.env_fast *= self.env_fast_decay
        return self.band.step(white).fma(envelope, self.body.step() + self.tail.step())
