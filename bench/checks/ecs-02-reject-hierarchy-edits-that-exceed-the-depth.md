# Reject hierarchy edits that exceed the depth limit

## Observed behavior

Two consecutive descendants can both receive depth 31. After moving the branch, one full propagation produces X = 42 and 33, while a second pass produces 42 and 43.

## Acceptance criteria

1. Spawn a chain of 32 nodes with local X = 1. Require depths 0 through 31 and leaf X = 32 after one propagation. Reject node 33 with no change to the live count or child links.
2. Move a two-node branch with offsets +1 and +2 under a parent at depth 30. Reject the resulting depth 32 and preserve both world positions. Moving it under a depth-29 parent must succeed and produce depths 30 and 31 in one pass.

## Source references

- [`packages/ecs/world_spawn.mojo`](../../packages/ecs/world_spawn.mojo)
- [`packages/ecs/world_hierarchy.mojo`](../../packages/ecs/world_hierarchy.mojo)
- [`tests/test_ecs_stress.mojo`](../../tests/test_ecs_stress.mojo)
