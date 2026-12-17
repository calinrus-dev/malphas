# Keep demo animation out of default ECS velocity integration

## Observed behavior

Entities starting with Vy = -5, 0 and 5 all end one second at Y = 0.20264 with Vy = 0.24170. The default simulation path writes a time- and lane-dependent oscillation into the velocity column.

## Acceptance criteria

1. Spawn an entity at the origin with transform, world and velocity components only. Set Vx = Vz = 1 and run 60 ticks at 60 Hz for each Vy in {-5, 0, 5}. Expect final positions (1, Vy, 1) within 0.001 and unchanged velocities.
2. Repeat with Vy = 5 after moving the entity from SIMD lane 0 to lane 7. Both runs must finish at Y = 5 within 0.001, with no unsolicited change to yaw.

## Source references

- [`packages/ecs/query.mojo`](../../packages/ecs/query.mojo)
- [`packages/ecs/world_runtime.mojo`](../../packages/ecs/world_runtime.mojo)
- [`tests/test_ecs_standalone.mojo`](../../tests/test_ecs_standalone.mojo)
