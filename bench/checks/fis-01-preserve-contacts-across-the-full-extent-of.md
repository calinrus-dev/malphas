# Preserve contacts across the full extent of wide colliders

## Original behavior

With 2-unit grid cells, two spheres dropped on opposite sides of a platform finished at Y = 0.49094 and −17.12935. Both settled at Y = 0.49094 with 8-unit cells.

## Regression checks

Run `pixi run test-standalone` from the repository root. The physics tests cover wide floors, both creation orders and grid slot reuse. The sphere drops below are additional checks.

1. Use capacity 256 and a box centered at (0, -0.5, 0) with half-extents (10, 0.5, 1). Drop radius-0.5 spheres at (±5, 2, 0). After 120 steps at 60 Hz with cell sizes 2 and 8, both heights should be within 0.05 of 0.5.
2. Swap X and Z and repeat at cell size 2 with fewer free grid nodes than the box needs. Both spheres must stay on the platform and each sphere must report a single contact pair with it.

## Source references

- [`packages/physics/solver.mojo`](../../packages/physics/solver.mojo)
- [`packages/physics/world.mojo`](../../packages/physics/world.mojo)
- [`tests/test_physics_standalone.mojo`](../../tests/test_physics_standalone.mojo)
