"""Fractal sums and domain warp over any `NoiseBasis`."""

from .noise import NoiseBasis
from .random import F32Lanes

# Added after each octave's scale. Without it an integer lacunarity keeps the origin and every lattice
# point fixed, and gradient noise would be zero there in all octaves.
comptime OCTAVE_SHIFT_X: Float32 = 0.7548777
comptime OCTAVE_SHIFT_Y: Float32 = 0.5698403
comptime OCTAVE_SHIFT_Z: Float32 = 0.6710436
comptime OCTAVE_SEED_STEP: UInt32 = 0x9E3779B9


@fieldwise_init
struct FractalParams(TrivialRegisterPassable):
    """Octave count (at least 1), and the frequency and amplitude ratio between octaves.

    A negative `gain` flips the sign of every other octave, which can take `ridged_fbm` below 0.
    """

    var octaves: Int
    var lacunarity: Float32
    var gain: Float32

    @staticmethod
    def default() -> Self:
        return Self(5, 2.0, 0.5)


@always_inline
def fbm[N: NoiseBasis, W: SIMDLength](
    seed: UInt32, x: F32Lanes[W], y: F32Lanes[W], params: FractalParams
) -> F32Lanes[W]:
    """Octave sum over the total amplitude, in [-1, 1]."""
    var px = x
    var py = y
    var sum = F32Lanes[W](0.0)
    var amplitude = Float32(1.0)
    var total = Float32(0.0)
    for octave in range(params.octaves):
        sum = N.eval(seed + OCTAVE_SEED_STEP * UInt32(octave), px, py).fma(amplitude, sum)
        total = total.fma(abs(params.gain), 1.0)
        amplitude *= params.gain
        px = px.fma(params.lacunarity, OCTAVE_SHIFT_X)
        py = py.fma(params.lacunarity, OCTAVE_SHIFT_Y)
    return sum / total if params.octaves > 0 else F32Lanes[W](0.0)


@always_inline
def fbm[N: NoiseBasis, W: SIMDLength](
    seed: UInt32, x: F32Lanes[W], y: F32Lanes[W], z: F32Lanes[W], params: FractalParams
) -> F32Lanes[W]:
    """Octave sum over the total amplitude, in [-1, 1]."""
    var px = x
    var py = y
    var pz = z
    var sum = F32Lanes[W](0.0)
    var amplitude = Float32(1.0)
    var total = Float32(0.0)
    for octave in range(params.octaves):
        sum = N.eval(seed + OCTAVE_SEED_STEP * UInt32(octave), px, py, pz).fma(amplitude, sum)
        total = total.fma(abs(params.gain), 1.0)
        amplitude *= params.gain
        px = px.fma(params.lacunarity, OCTAVE_SHIFT_X)
        py = py.fma(params.lacunarity, OCTAVE_SHIFT_Y)
        pz = pz.fma(params.lacunarity, OCTAVE_SHIFT_Z)
    return sum / total if params.octaves > 0 else F32Lanes[W](0.0)


@always_inline
def ridged_fbm[N: NoiseBasis, W: SIMDLength](
    seed: UInt32, x: F32Lanes[W], y: F32Lanes[W], params: FractalParams
) -> F32Lanes[W]:
    """Ridged multifractal in [0, 1]: crests where the noise crosses zero, with detail fading in the valleys."""
    var px = x
    var py = y
    var sum = F32Lanes[W](0.0)
    var weight = F32Lanes[W](1.0)
    var amplitude = Float32(1.0)
    var total = Float32(0.0)
    for octave in range(params.octaves):
        var crest = 1.0 - abs(N.eval(seed + OCTAVE_SEED_STEP * UInt32(octave), px, py))
        var signal = crest * crest * weight
        sum = signal.fma(amplitude, sum)
        weight = min(signal * 2.0, F32Lanes[W](1.0))
        total = total.fma(abs(params.gain), 1.0)
        amplitude *= params.gain
        px = px.fma(params.lacunarity, OCTAVE_SHIFT_X)
        py = py.fma(params.lacunarity, OCTAVE_SHIFT_Y)
    return sum / total if params.octaves > 0 else F32Lanes[W](0.0)


@always_inline
def domain_warp[N: NoiseBasis, W: SIMDLength](
    seed: UInt32, x: F32Lanes[W], y: F32Lanes[W], strength: Float32
) -> Tuple[F32Lanes[W], F32Lanes[W]]:
    """Moves each coordinate by up to `strength` cells along its own noise field."""
    return (N.eval(seed ^ 0x5BD1E995, x, y).fma(strength, x), N.eval(seed ^ 0x1B873593, x, y).fma(strength, y))
