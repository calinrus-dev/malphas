## ecs and scene: resource borrows and acoustic materials without raw handles

`ResMut` loses `is_changed`, and its constructor takes only the pointer. `World.resource_mut` stamps the resource when it lends it, so the method never told anything about earlier writes. Call `is_changed` on the `Res` of `World.resource`. `ecs_set_acoustic_material` of `scene` is gone, because `World.insert` does the same with the allocator of the world.

Before:

```mojo
var changed = world.resource_mut[Score]().value().is_changed(since)
_ = ecs_set_acoustic_material(world, alloc_fn, free_fn, entity, AcousticMaterial.wood())
```

After:

```mojo
var changed = world.resource[Score]().value().is_changed(since)
_ = world.insert(Entity.from_raw(entity), AcousticMaterial.wood())
```

Projects keep compiling with `.raw()`. To move one to the typed calls, see "Write systems" in `docs/GETTING_STARTED.md`.
