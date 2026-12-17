# Scope physics events to each fixed-step call

## Observed behavior

After one solid contact at 60 Hz, a 1/120 s call runs zero substeps yet still exposes the previous event. Each collection inside a multi-step call resets the count again.

## Acceptance criteria

1. Set a 1/60 s fixed step. Drop a radius-0.5 sphere from Y = 0.51 at Vy = -2 onto a solid floor at Y = 0. Check one event after 1/60 s and zero events after a further 1/120 s with zero substeps.
2. Run that contact for 1/30 s with a substep limit of 4. Require two substeps and the same ordered events as the concatenated results of two 1/60 s calls from the same initial world.

## Source references

- [`packages/physics/constraints.mojo`](../../packages/physics/constraints.mojo)
- [`tests/test_physics_standalone.mojo`](../../tests/test_physics_standalone.mojo)
