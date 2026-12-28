## ecs and SDK: a snapshot no longer invents components

`ecs_world_snapshot_load` returns -5 for a column that neither the world nor the schema section of the snapshot describes. `mecs_snapshot_load` returns `MECS_ERR_SCHEMA_MISMATCH` in that case, and the world does not change. It used to register the column as an unnamed component with the hash `0x5000 + id`, or `0x6000 + id` in cold storage, and the next save wrote that hash over the real one.

This only affects buffers from v0.1.0, which have no schema section. Register every component of such a buffer, with the ids it had when it was saved, before loading it.

Before:

```c
MecsWorld* world = mecs_world_create(&world_desc);
mecs_snapshot_load(world, buf, size); /* MECS_OK, with an unnamed component */
```

After:

```c
MecsWorld* world = mecs_world_create(&world_desc);
mecs_register_component(world, &health_desc);
mecs_snapshot_load(world, buf, size); /* MECS_ERR_SCHEMA_MISMATCH without the line above */
```

Snapshots from v0.2.0 on describe their components and load as before.
