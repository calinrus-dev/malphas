# Let bodies pass through triggers and emit one event per pair

## Observed behavior

A radius-0.5 sphere moving downward at 2 units/s stops on a trigger. The first step reports both (11, 10) and (10, 11) for the same overlap.

## Acceptance criteria

1. Mark a kinematic box (ID 10) at (0, -0.5, 0) with half-extents (1, 0.5, 1) as a trigger. Drop sphere 11 from Y = 0.51 with Vy = -2. Expect one trigger event at 1/60 s and Vy within 0.001 of -2.16170. After 60 steps, match the empty world at Y ≈ -6.34190.
2. Clear the trigger flag and repeat with restitution 0. Expect one solid event and Vy ≈ 0 on the first step, then Y within 0.05 of 0.5 at step 60.

## Source references

- [`packages/physics/constraints.mojo`](../../packages/physics/constraints.mojo)
- [`packages/physics/solver.mojo`](../../packages/physics/solver.mojo)
- [`tests/test_physics_standalone.mojo`](../../tests/test_physics_standalone.mojo)
