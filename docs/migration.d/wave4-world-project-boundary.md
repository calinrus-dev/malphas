# Project systems boundary takes owned `World`

Project `systems.tick` entrypoints now receive `mut world: World` (`from ecs import World`) instead of raw `EcsWorld`.

- The host ABI entrypoint `malphas_system_tick` still crosses the shared-library boundary via `EcsWorld*` and wraps it with `World.from_raw` / `World.into_raw` around each tick, updating `project_layout_hash()` to include `size_of[World]()`.
- The functions of `scene`, `renderer`, `anim_runtime` and `sim_runtime` that took an `EcsWorld` now take the `World`. Pass `world`, not `world.raw()` or `world.raw_mut()`.
- External project templates (`blank`, `third-person`, `voxel`), `examples/project`, `examples/sanctum_demo`, and `samples/playable_slice` have been updated to `tick(mut world: World, keys: InputActionMap, dt: Float32)`.
