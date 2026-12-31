## packages/ecs and malphas_abi.h: worlds of 65,536 slots and host ABI 6

`DEFAULT_MAX_ENTITIES` is 65,536, up from 4,096. `World.create` without `max_entities` now reserves 2.3 MiB instead of 0.9 MiB, and a world with a hierarchy 7.5 MiB more for its relations. Code that creates many small worlds has to pass their size.

Before:

```mojo
var world = World.create(alloc_fn, free_fn)
```

After:

```mojo
var world = World.create(alloc_fn, free_fn, 4096)
```

The surface buffer of a frame grows from 295,424 to 4,726,784 bytes, so `MALPHAS_ABI_VERSION` is 6. Rebuild the host, the core and every project library together. A swarm now starts at GPU slot 65,536 instead of 4,096.

A host has to answer `read_file` with -2 and the length of the file in `out_size` when the buffer is too small, as the hosts of Malphas do. The scene loader asks for the length first.

Scenes and saved games of earlier releases load as before. An earlier release does not open a scene that uses the new room. It says `is too large` for one above 4 MiB, and `is damaged` for a smaller one with an entity slot from 4,096 on. The file is intact.
