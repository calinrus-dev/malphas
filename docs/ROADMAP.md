# Engine Roadmap

## Current direction

Malphas goes from an engine that runs its own demo to one that finishes small games: one path from `malphas new` to a packed game, the same result in Play and in the Player, and no work lost in the editor.

This page has the direction and the exit criteria of each release. The state of each subsystem and its limits are in the [README status table](../README.md#status), generated from [maturity.json](maturity.json). Shipped changes are in the [changelog](../CHANGELOG.md), and open tasks in [GitHub Issues](https://github.com/calinrus-dev/malphas/issues).

| Release | Focus | Exit criteria |
| --- | --- | --- |
| `v0.1.0` (Complete) | Mojo 1.3.0 three-root layout (`packages/`, `modules/`, `runtime/`), `10/10` standalone `.mojoc` packages, lossless `.mscene`, Play rollback, Sanctum demo, `malphas pack`, C11/Python/Rust SDK, native `pal_watcher.{h,c}`, `ReplayStream`, `MalphasSwarmTable` sub-range scatter, and 9-category footprint pipeline. | `pixi run test`, `pixi run dist`, `pixi run package-sdk`. |
| `v0.2.0` (Complete) | 17 standalone packages (`nav`, `hud`, `tween`, `foley`, `behavior`, `net`, `procgen` added), safe `World`/`Query`/`Commands`/`Plugin`/`State`/`Signals` with compile-time view rejection and `48` ECS raw-address sites, convex hulls + static triangle meshes + CCD + `VectorizedWorld`, `libmalphas_nav.so` + `wasm32` C ABI, native `.glb` drop import + nested `.mscene` prefab overrides + `AssetServer`, playable slice with `foley`/`hud_overlay`/`behavior`/`nav`/`tween`, Lavapipe golden-image visual CI, `API-001`, `TEST-001` & `VER-001` gates, and honest 4-column `Status` + separated hardware benchmarks. | Benchmarks and captures on `i7-12700H` + `RTX 3070 Ti Laptop 8 GB` ([results](../README.md#benchmarks)), [migration guide](MIGRATION.md), CI gates on the release commit. |
| `v0.3.0` (Complete) | Engine runtime and projects moved onto owned `World`; unconsumed modules retired (`render_graph`, `splines`, `viewport_split`, `ecs/signals`, `ecs/reflect_ui`, `behavior/utility`); physics hulls, triangle meshes, joints, and body impulse queue wired; per-entity acoustic materials, camera-eye audio listener, and audio output device recovery; Win32 job pool, cross-platform gamepad, and symbol-level `REACH-001` / `REACH-002` / `DOCS-001` gates. | Zero `EcsWorld` in `modules/` and `runtime/`, global unsafe and cycle budgets locked, `check_docs.py` + `check_invariants.py` green, P1 project defects fixed (`#568`, `#570`, `#572`). |
| `v0.4.0` (Complete) | A small game from start to finish: several animated characters, blend graphs, animation cues in the Player, scene changes, HUD buttons, saved games, project state without a size cap, and stable stacks of 40 boxes. | End-to-end user journey (`new`, `cd`, `play`) and a second playable game pass in CI; physical Windows 11 and Android device soak reports recorded. |
| `v0.5.0` (Complete) | Larger scenes and shorter iteration: 65,536 world slots, live reload of `.glb` and `.wav` files, music streamed from disk, Player and Workbench Play HUD text from the font atlas with the Fira Sans license notice in each bundle that ships it, measured uneven 40-body stack stability, parallel loop joints, and projects packed from a release archive without a checkout. | `new`, `check`, `build` and `pack` pass in CI from an extracted release. |
| `v0.6.0` (Complete) | Cues and large scenes: timeline cues scoped to their clip and custom cues that a project can read ([#761](https://github.com/calinrus-dev/malphas/issues/761)), open defects in the reload of large scenes and in streamed music, Tier 0 SDF clipmap limits, `deps/stolas` bumped to `f238c7d`, and balanced strips of loop joints. | A cue fires only in its own clip and a project reads a custom cue, in Workbench Play and the Player; Goetia, an external game, builds and runs on the published `v0.5.0` archive. |
| `v0.7.0` (Complete) | Morph animation and SDK UX: glTF morph weight clips over baked pack weights (ABI 7, [#641](https://github.com/calinrus-dev/malphas/issues/641)), `malphas test` and archive `pack -o` ([#765](https://github.com/calinrus-dev/malphas/issues/765)), typed project voxel/particle calls with world-scoped cleanup ([#653](https://github.com/calinrus-dev/malphas/issues/653)), and Stolas grain-0 selective wake ([#766](https://github.com/calinrus-dev/malphas/issues/766)). | A glTF morph clip plays in Play and the Player, `malphas test` and `pack -o game.tar.gz` pass in CI from the release archive, and a scene change drops voxels owned by the previous scene. |
| `v0.8.0` (Complete) | Games that change while they run: project systems create objects from a template, every skin and rigid node of a glTF pack animates, and a project has its own input map and settings. | The first-person sample plays waves of foes copied from one template, and a key that the player rebinds is still bound after a restart, in Play and in the Player. |
| `v0.9.0` (Complete) | Worlds that a game can dig and enemies that find their way: bodies, characters and rays touch the voxels of a project, spawned characters walk around obstacles, and a recorded session plays again tick by tick. | In the voxel sample, fragments come to rest in a crater that a blast opened. In the first-person sample, a foe walks around the cover to where it last saw the player. `malphas playtest` plays a recorded session with mouse input and ends in the same state. |
| `v0.10.0` (Complete) | Worlds whose voxels take part in the light, and bodies that fall: the voxels of a project cast and receive shadows and close a cave to sun and sky, a killed foe falls with the bodies of its bones, and Goetia plays its own game on a published archive. | A closed room of voxels is dark with and without ray query. In the first-person sample, a killed foe falls and comes to rest. On the v0.9.0 archive, Goetia digs, its debris rests on its terrain, and a recorded session ends in the same state. |
| `v0.11.0` (Complete) | Voxel worlds that reflect and glow, bodies that a game can tell apart, and a public API without unused symbols: reflections, fog, local lights and lamps see the voxels of a project, a project sets collision layers and reads the contacts of each tick, and every exported symbol has a product or a place in the stable tier. | A closed room of glossy voxels is dark under sun and sky. In the first-person sample, shots and the player pass through corpses. On the v0.10.0 archive, Goetia keeps what the player built in a saved game. `reach_exceptions.json` holds only the stable tier. |
| Gate before `1.0.0` (Next) | Evidence on real hardware: benchmarks, captures and docs refreshed, a physical Android run over USB, and a Windows 11 soak. | Each result is recorded with its commit, host, commands and output. |

### Kept out until after `1.0.0`

- Custom scripting VMs or GDScript clones: Malphas uses hot-reloaded native freestanding Mojo.
- Multi-backend renderer sprawl: Vulkan 1.3 (+ MoltenVK on Apple Silicon) remains the single graphics contract.
- Speculative GPU extensions (`VK_EXT_descriptor_heap`, `VK_AMDX_multi_level_acceleration_structure`, `VK_NV_cluster_acceleration_structure`) ahead of real game needs.
- A public WASM demo and a macOS device report. `pixi run test-wasm` covers the wasm32 C ABI, and the macOS workflow builds the PAL and runs its C gates.
- Networking. No game has needed it, and the tag `v0.10.0` keeps the retired `net` package.
- Expanding the engine/project self-updater (`docs/UPDATE.md`, `docs/PROJECT_UPDATES.md`) before signed release binaries exist.

## Workflow and verification

- Backlog lives in GitHub Issues (labeled by area: `render`, `workbench`, `physics`, `projects`, `linux`, `windows`, `macos`, `android`, `ci`). Do not open plan-only draft PRs or `queue/` branches.
- PRs target `main` directly with squash-only merges. See [CONTRIBUTING.md](../CONTRIBUTING.md#find-an-open-task) and [CI](CI.md).
- Evidence before claims: record commit SHA, host, exact commands (`pixi run test`, `pixi run dist`, or targeted suite), and observed output. Skipped device checks remain open issues.

## SDF coverage limits

The [regional builder and GPU probe](../bench/SCENES.md#sdf-coverage) cover packed geometry beyond the original 48-instance limit. The clipmap represents imported meshes with distance volumes, and boxes and spheres with their exact shape. Compare openings, thin occluders, and shadow boundaries with triangle visibility before claiming equivalent quality. Historical captures can predate the coverage change.

## External Library Policy

| Location | Allowed Dependencies | Forbidden |
| :--- | :--- | :--- |
| `packages/`, `modules/` and `runtime/` (Mojo core and libraries) | Freestanding Mojo 1.3.0+ and [permitted package imports](ARCHITECTURE.md#package-and-module-matrix). | Any C/C++/Python library, OS `stdlib` I/O, coroutine `parallelize`, CUDA/vendor-locked SDKs, JSON/image/mesh parsers, third-party GUI/physics/audio headers. |
| `pal/` (C11 Platform Boundary) | C11 stdlib, shared universal PAL submodule (`deps/stolas`: Wayland/XCB/macOS Cocoa, lock-free `JobPool`, TLSF VRAM allocator, KGEN shim), dynamic Vulkan 1.3+ loader, and audited leaf C/C-ABI shims (`deps/phoenix` audio + FDTD, `zstd`, optional opaque physics bridge). | C++ STL/exceptions leaking across ABI, heavyweight frameworks (`SDL`, `Qt`, `Boost`), C++ VMA, FreeType/HarfBuzz, `miniaudio`/FMOD/Wwise. |
| `scripts/` (offline build and bake tools) | Offline converters and optimizers (`slangc`, `spirv-val`, `zstd`, build/packaging scripts). | Linking offline tools into the Mojo core or runtime `pal/` binaries. |
| `bench/` (Comparative Harness) | The [CPU harness](../bench/README.md#cpu-comparison) caches Flecs under `bench/.cache/` and builds Bevy through Cargo using its lockfile. | Committing vendored third-party source trees, build artifacts, or host-private paths. |
