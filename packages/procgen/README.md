# `malphas_procgen` (`packages/procgen`)

Standalone freestanding Mojo 1.3.0 seeded procedural generation library (depends only on `math`): PCG32 RNG, SIMD noise and fractals, terrain heightfields, Catmull-Rom splines, and Poisson-disk scatter.

## Quick Start

```mojo
from math import Vec2f
from procgen import Heightfield, TerrainParams

var heights = List[Float32](length=129 * 129, fill=0.0)
var field = Heightfield.over(Span(heights), 129, 129, Vec2f(-64.0, -64.0), 1.0).value()
field.generate(TerrainParams.rolling_hills(seed=7))
var ground = field.sample(3.5, -12.0)  # ground.height, ground.normal
```

## Main Exports

- Deterministic randomness and noise (`random.mojo`, `noise.mojo`): `Pcg32`, `hash_mix`, `NoiseBasis`, `GradientNoise`, `SimplexNoise`, `ValueNoise`, `WorleySample`, `worley_noise`.
- Fractals (`fractal.mojo`): `FractalParams`, `fbm`, `ridged_fbm`, `domain_warp`.
- Terrain, curves and scatter (`heightfield.mojo`, `spline.mojo`, `scatter.mojo`): `Heightfield`, `HeightSample`, `TerrainParams`, `terrain_height`, `Spline3D`, `poisson_disk_capacity`, `poisson_disk_scatter`.

## Test and Build

```bash
pixi run test-standalone
```

Verified at `-O0` and `-O3` with `--Werror` (`tests/test_procgen_standalone.mojo`).

## Limits

- Every output is a pure function of its seed and inputs; all heightfield and scatter buffers belong to the caller.
- Seamless chunk stitching in `Heightfield` is guaranteed for power-of-two cell sizes.
- `Spline3D.tangent` returns `-Z` (`(0, 0, -1)`, engine forward) on a degenerate zero-velocity segment.
- Currently tested standalone without an engine-runtime terrain or foliage consumer yet.
