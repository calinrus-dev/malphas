## ecs and audio: EcsWorld and MalphasAudioWorld are move-only

`EcsWorld` and `MalphasAudioWorld` no longer implement `Copyable`. A copy held the page addresses of the original, so destroying both freed the pages twice. `PlayerWorldState`, `EditorWorldState` and `SanctumDemoArena` own such a world and are move-only too. Functions that take `world: EcsWorld` or `mut world: EcsWorld` need no change.

Before:

```mojo
ecs_world_destroy(world, free_fn)
world = staged.copy()
```

After:

```mojo
ecs_world_destroy(world, free_fn)
world = staged^
```

To duplicate the contents of a world, load the output of `ecs_world_snapshot_save` into a second one with `ecs_world_snapshot_load`.
