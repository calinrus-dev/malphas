## ecs: components have a name of 1 to 31 bytes in files

A scene file identifies a component by name. The default is the type name without its module, and `Cold[T]` and `Sparse[T]` use that of `T`. A type with parameters, or with a name over 31 bytes, no longer compiles as a component until it declares one. The prefix `malphas.` is reserved for the types of the engine.

Before:

```mojo
@fieldwise_init
struct Slots[count: Int](Copyable, Movable):
    var used: UInt32
```

After:

```mojo
from ecs import PersistedComponent

@fieldwise_init
struct Slots[count: Int](Copyable, Movable, PersistedComponent):
    comptime COMPONENT_NAME: StaticString = "Slots"
    var used: UInt32
```

`sim_load_mscene` takes one more output argument, a `Bool` that tells whether objects of .glb files show as cubes for lack of memory. `sim_enter_scene` now also requires `save_note`, a `LogText` that names the records of a saved game that do not fit. In the Inspector, a field called `value` of an annotated cold struct keeps `value.` in the names of its own fields.
