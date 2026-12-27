# Project systems boundary takes owned `World`

Project `systems.tick` entrypoints now receive `mut world: World` (`from ecs import World`) instead of raw `EcsWorld`.

- The host ABI entrypoint `malphas_system_tick` still crosses the shared-library boundary via `EcsWorld*` and wraps it with `World.from_raw` / `World.into_raw` around each tick, updating `project_layout_hash()` to include `size_of[World]()`.
- `sim_physics`, `sim_hud`, and `sim_cues` accept both `World` and `EcsWorld`.
- External project templates (`blank`, `third-person`, `voxel`), `examples/project`, `examples/sanctum_demo`, and `samples/playable_slice` have been updated to `tick(mut world: World, keys: InputActionMap, dt: Float32)`.
