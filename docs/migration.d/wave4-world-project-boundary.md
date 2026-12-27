# Project systems boundary takes owned `World`

Project `systems.tick` entrypoints now receive `mut world: World` (`from ecs import World`) instead of raw `EcsWorld`.

- `malphas_system_tick` receives the address of the `World` that the host keeps, so its identity, epoch and job pool last from tick to tick. `project_layout_hash()` covers the size and the fields of `World` and of the joints, hulls and meshes of the level. Build the systems again with the host.
- The host rotates the events after each tick. Remove `world.swap_events()` from project systems: with two rotations, an event is gone before the next tick can read it.
- `par_each_slab` and `Schedule.run` now use the threads of the host. They ran on one thread in project systems, so check kernels that write shared state.
- `World.observe` keeps one entry when the same callback observes the same component and trigger again. Call it in every tick, because a reload drops the observers and hooks of the previous build. `docs/HOT_RELOAD.md` has the rules.
- The functions of `scene`, `renderer`, `anim_runtime` and `sim_runtime` that took an `EcsWorld` now take the `World`. Pass `world`, not `world.raw()` or `world.raw_mut()`.
- External project templates (`blank`, `third-person`, `voxel`), `examples/project`, `examples/sanctum_demo`, and `samples/playable_slice` have been updated to `tick(mut world: World, keys: InputActionMap, dt: Float32)`.
