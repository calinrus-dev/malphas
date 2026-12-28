## ecs: a resource can own memory and has no size cap

`World.insert_resource` and `App.insert_resource` take the value instead of a copy, so a variable of a type without implicit copies needs `^`. A resource type no longer has to be `Copyable`. `World.take_resource` moves a value out, for a system that changes it and the world.

Before:

```mojo
if not world.resource[Player]():
    _ = world.insert_resource(Player())
var player = world.resource[Player]().value().get().copy()
player.step(world)
_ = world.insert_resource(player)
```

After:

```mojo
var kept = world.take_resource[Player]()
if not kept:
    kept = Player()
var player = kept.take()
player.step(world)
_ = world.insert_resource(player^)
```

A hot reload keeps plain state with the same type name and fields. State that owns memory, such as a `List` or a `String`, starts anew at every hot reload.

`PhysicsWorld` and `MalphasAudioWorld` have trivial destructors. A state that holds one has to free its pages in a `__deinit__` of its own. `RESOURCE_ARENA_BYTES`, `OFF_RESOURCE_ARENA` and `EcsWorld.resource_arena_addr` are gone.

Build project libraries again. The `malphas` commands do it by themselves, and a host refuses an old library with `Incompatible project module`. The `state_hash` of `play_state` differs from that of earlier builds during Play, also without a `Hashable` resource. Do not compare the two.
