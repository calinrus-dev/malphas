# Give hinge joints an explicit axis of rotation

## Observed behavior

With an offset anchor and initial tangential velocity, JOINT_HINGE and JOINT_FIXED both end 60 steps at (1, 1.9999999, 0) with Vy = 0.00056. The solver uses the same positional correction for both types.

## Acceptance criteria

1. Anchor a radius-0.1 sphere at (1, 2, 0) to a pivot at (0, 2, 0) using offsets (0, 0, 0) and (-1, 0, 0). With a Z hinge, Vy = 1, stiffness 0.92 and damping 0.3, verify angular travel in XY and a pivot distance near 1 over 60 steps at 60 Hz.
2. Repeat with Vz = 1 and require the Z hinge to keep the sphere in the pivot plane. A fixed joint with Vy = 1 should keep the original offset (1, 0, 0) within the solver tolerance.

## Source references

- [`packages/physics/constraints.mojo`](../../packages/physics/constraints.mojo)
- [`tests/test_physics_standalone.mojo`](../../tests/test_physics_standalone.mojo)
- [`README.md`](../../README.md)
