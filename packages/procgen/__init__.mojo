"""Standalone Malphas Procedural Generation Library (`malphas_procgen`, depends only on `math`).

Every result is a pure function of its seed and arguments. Storage belongs to the caller.

Quick-start:
    from math import Vec2f
    from procgen import Heightfield, TerrainParams
    var heights = List[Float32](length=129 * 129, fill=0.0)
    var field = Heightfield.over(Span(heights), 129, 129, Vec2f(-64.0, -64.0), 1.0).value()
    field.generate(TerrainParams.rolling_hills(seed=7))
    var ground = field.sample(3.5, -12.0)  # ground.height, ground.normal
"""

from .random import Pcg32, hash_mix, layer_seed
from .noise import GradientNoise, NoiseBasis, SimplexNoise, ValueNoise, WorleySample, worley_noise
from .fractal import FractalParams, domain_warp, fbm, ridged_fbm
from .heightfield import Heightfield, HeightSample, TerrainParams, terrain_height
from .scatter import poisson_disk_capacity, poisson_disk_scatter
from .spline import Spline3D
