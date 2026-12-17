# Integrate physics-owned positions once per Play tick

## Observed behavior

In an unoptimized Workbench run, a box starting at X = 0 with Vx = 6 reaches X = 0.09991667 in physics and 0.19991668 in ECS after the first 60 Hz tick. The renderer’s simulation step advances the velocity row after Play publishes the physics position.

## Acceptance criteria

1. In a fresh scene with a floor at Y = 0 and no project systems, create a unit box at (0, 0.60, 0) with Vx = 6. At 60 Hz require physics, ECS and uploaded world X to agree within 0.0001 on every tick, starting near 0.09991667.
2. Repeat at 120 Hz and check first X ≈ 0.04997917. Pause for two ticks and verify no movement, then single-step once and require matching positions across physics, ECS and render data.

## Source references

- [`runtime/workbench/app.mojo`](../../runtime/workbench/app.mojo)
- [`runtime/workbench/play_session.mojo`](../../runtime/workbench/play_session.mojo)
- [`modules/renderer/planner.mojo`](../../modules/renderer/planner.mojo)
- [`packages/ecs/world_runtime.mojo`](../../packages/ecs/world_runtime.mojo)
- [`tests/test_workbench_play_recovery.mojo`](../../tests/test_workbench_play_recovery.mojo)
