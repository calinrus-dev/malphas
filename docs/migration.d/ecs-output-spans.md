## ecs: output spans must be mutable, and slab callbacks refuse structural changes

`World.spawn_empty_batch`, `spawn_batch_into`, `relation_targets`, `relation_sources`, `instantiate_prefab` and `save_snapshot` take `Span[mut=True, ...]` for the buffer that they fill. They accepted a read-only span and wrote through it. A call that passes a `List`, or a `Span` over one, compiles unchanged. A function of yours that forwards a `Span[T, _]` has to ask for a mutable one.

Before:

```mojo
def save(world: World, buffer: Span[UInt8, _]) -> Int:
    return world.save_snapshot(buffer)
```

After:

```mojo
def save(world: World, buffer: Span[mut=True, UInt8, _]) -> Int:
    return world.save_snapshot(buffer)
```

`Query.each_slab`, `each_slab_ctx` and `par_each_slab` now count as query loops, as `slabs`, `tiles` and `iter` do. While a callback runs, `despawn`, `remove`, `flush_commands`, `load_snapshot` and `insert` of a new component refuse instead of moving the rows under it. Record those changes with `world.commands()` and flush after the call.

`EcsWorld.comp_planar_layouts_addr()` is gone. `comp_planar_layouts()` returns the same table as a typed pointer.
