# Invalidate world transforms when reparenting a clean subtree

## Original behavior

Reparenting succeeded but the next simulation tick left the child and grandchild at X = 11 and 13. A forced propagation changed them to 101 and 103.

## Regression checks

Run `pixi run test-stress` from the repository root. Look for `test_incremental_reparent_updates_render_packets`.

1. Create roots at X = 10 and 100 with local child offsets +1 and +2 under the first root. Propagate, clear slab channel 0, then reparent the child to the second root. A normal 0.016 s tick at frame 1 must expose X = 101 and 103.
2. Clear the channel again and move the branch back to X = 10. After one ordinary tick, check X = 11 and 13 in world transforms and render data without calling forced propagation.

## Source references

- [`packages/ecs/world_hierarchy.mojo`](../../packages/ecs/world_hierarchy.mojo)
- [`packages/ecs/world_runtime.mojo`](../../packages/ecs/world_runtime.mojo)
- [`tests/test_ecs_stress.mojo`](../../tests/test_ecs_stress.mojo)
