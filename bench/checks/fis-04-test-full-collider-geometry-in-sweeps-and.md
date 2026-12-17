# Test full collider geometry in sweeps and character movement

## Observed behavior

A sphere sweep hits the center of a vertical capsule at t = 0.35 and misses its cylindrical section at Y = 0.8. The humanoid controller also travels through a waist-high bar, and a box corner produces a false hit at t = 0.125.

## Acceptance criteria

1. Sweep a radius-0.1 sphere from X = -2 to 2 at Z = 0 across a capsule centered at the origin with radius 0.5 and half-height 1. At Y = 0 and 0.8 require t = 0.35 ± 0.001. An X ray at Y = 1.4 and Z = 0.4 must miss the cap.
2. Move the humanoid from (-2, 0, 0) by (4, 0, 0) toward a centered bar with half-extents (0.2, 0.1, 1). Require X ≤ -0.55. In separate worlds, a radius-0.5 sweep at Y = Z = 1.4 must miss a box of half-extent 1, and spheres of radii 1 and 0.1 at (0, 0, 0) and (0.9, 0.9, 0) must have zero overlaps.

## Source references

- [`packages/physics/character.mojo`](../../packages/physics/character.mojo)
- [`packages/physics/solver.mojo`](../../packages/physics/solver.mojo)
- [`tests/test_physics_standalone.mojo`](../../tests/test_physics_standalone.mojo)
