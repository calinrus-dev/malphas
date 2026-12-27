# Engine Roadmap

## Current direction

Malphas shipped **`v0.1.0`** with the freestanding Mojo 1.3.0 core, Vulkan 1.3 Visibility Buffer + Sirius GI + HW RT, Play/Player parity, `malphas` CLI, C11/Python/Rust SDK, and `MalphasSwarmTable` GPU-first voxel hook.

**`v0.3.0`** ships 16 standalone Mojo packages (after retiring the unconsumed `render_graph` package in `#548`), full engine and project migration onto owned `World` (`0` `EcsWorld` references outside `packages/ecs/` and pure-ECS tests), compile-time view invalidation (`tests/test_ecs_rejects.py`), `48` typed-accessor raw-address sites in `packages/ecs/` (down from `474`, locked by `ECS_RAW_ADDRESS_BUDGET`), `VectorizedWorld` batched physics with zero-copy NumPy/DLPack (`examples/sim_batch/`), parallel broadphase `find_pairs`, live joint sync and O(1) entity-to-body lookup, cross-platform gamepad input and Win32 job pool, `libmalphas_nav.so`, a `wasm32` ECS+physics C ABI build (`pixi run test-wasm`), and a full playable vertical slice (`samples/playable_slice/`) wired with `gameplay`, `foley`, `hud_overlay`, `tween`, `behavior`, and `nav` under headless Lavapipe visual CI (`tests/golden/`).

| Release | Focus | Exit criteria |
| --- | --- | --- |
| `v0.1.0` (Complete) | Mojo 1.3.0 three-root layout (`packages/`, `modules/`, `runtime/`), `10/10` standalone `.mojoc` packages, lossless `.mscene`, Play rollback, Sanctum demo, `malphas pack`, C11/Python/Rust SDK, native `pal_watcher.{h,c}`, `ReplayStream`, `MalphasSwarmTable` sub-range scatter, and 9-category footprint pipeline. | `pixi run test`, `pixi run dist`, `pixi run package-sdk`. |
| `v0.2.0` (Complete) | 17 standalone packages (`nav`, `hud`, `tween`, `foley`, `behavior`, `net`, `procgen` added), safe `World`/`Query`/`Commands`/`Plugin`/`State`/`Signals` with compile-time view rejection and `48` ECS raw-address sites, convex hulls + static triangle meshes + CCD + `VectorizedWorld`, `libmalphas_nav.so` + `wasm32` C ABI, native `.glb` drop import + nested `.mscene` prefab overrides + `AssetServer`, playable slice with `foley`/`hud_overlay`/`behavior`/`nav`/`tween`, Lavapipe golden-image visual CI, `API-001`, `TEST-001` & `VER-001` gates, and honest 4-column `Status` + separated hardware benchmarks. | Benchmarks and captures on `i7-12700H` + `RTX 3070 Ti Laptop 8 GB` ([results](../README.md#benchmarks)), [migration guide](MIGRATION.md), CI gates on the release commit. |
| `v0.3.0` (Ready for release) | Engine runtime and projects moved onto owned `World`; unconsumed modules retired (`render_graph`, `splines`, `viewport_split`, `ecs/signals`, `ecs/reflect_ui`, `behavior/utility`); physics hulls, triangle meshes, joints, and body impulse queue wired; per-entity acoustic materials, camera-eye audio listener, and audio output device recovery; Win32 job pool, cross-platform gamepad, and symbol-level `REACH-001` / `REACH-002` / `DOCS-001` gates. | Zero `EcsWorld` in `modules/` and `runtime/`, global unsafe and cycle budgets locked, `check_docs.py` + `check_invariants.py` green, P1 project defects fixed (`#568`, `#570`, `#572`). |
| `v0.4.0` (Next) | Usable CLI loop (`malphas dev`/`play`/`build`/`check`), typed project API (`0` `.raw()` in templates), recorded audio clips and buses, `SceneCamera` + relative pointer capture, multi-scene flow, `.glb` textures and collider persistence, per-entity skinning, second playable game in CI, Win64 packaging, public WASM demo, and physical Win11/macOS/Android hardware soak reports. | End-to-end user journey (`new`, `cd`, `play`) and second playable game pass in CI; Win11/macOS/Android physical device soak reports recorded. |

### Completed and Active Engineering Queues

| Queue | Status | Area and Verified State |
| --- | --- | --- |
| A1 | Done | Split `scripts/malphas_baker.py` (`2,660 L`) into `scripts/baker/`. |
| A2 | Partial | Largest source files kept `<= 800 L` (`check_hygiene.py` `0` warnings/failures); remaining long functions include `_ensure_slab_capacity` and `ecs_propagate_waves`. |
| A3 | Done | Split oversized Phoenix PAL C sources under `<= 800 L` (`calinrus-dev/phoenix#6`) and enforced the PAL file-size gate. |
| A4 | Done | Sharded parallel `scripts/run_workbench_tests.py` with `.mojoc` caching (`7000 MiB` shard cap). |
| E1-E4 | Done for `v0.2.0` | Owned `World` + compile-time view invalidation (`tests/test_ecs_rejects.py`, 31 rejected programs), `packages/ecs/` `unsafe_from_address` reduced `474 -> 48` (`ECS_RAW_ADDRESS_BUDGET`), `0` engine/demo leakage, safe generic user-struct benchmark suite (`24/24` checksums PASS). `modules/`, `runtime/`, `samples/`, and `examples/` migrated to `World` (`0` `EcsWorld` references remain outside `packages/ecs/` and pure-ECS tests). |
| B3 | Done for `v0.2.0` | GPU LUT bank (`assets/luts/`), startup FEM/FDTD acoustics (`assets/acoustics/`), single-sided emitters, off-screen bounce-2 NEE, Lavapipe golden-image visual CI (`tests/golden/`). Thin-occluder slit energy loss and `VK_KHR_opacity_micromap` remain open. |
| C1-C2 | Done | `packages/vfs/` origin-tracked spans + typed `VfsStatus`; `packages/physics/` `ColliderShape` union, hulls, triangle meshes, CCD, joints, `VectorizedWorld`. |
| C3-C5 | Done for `v0.3.0` | `packages/animation/`, `modules/anim_runtime/`, `modules/scene/`, `modules/renderer/`, `modules/sim_runtime/`, and `runtime/` migrated to `World` with locked unsafe and import-cycle budgets (`0` cycles, `0` `EcsWorld` outside `packages/ecs/`). |

### Explicitly kept out during `v0.2` - `v0.3`

- Custom scripting VMs or GDScript clones: Malphas uses hot-reloaded native freestanding Mojo.
- Multi-backend renderer sprawl: Vulkan 1.3 (+ MoltenVK on Apple Silicon) remains the single graphics contract.
- Speculative GPU extensions (`VK_EXT_descriptor_heap`, `VK_AMDX_multi_level_acceleration_structure`, `VK_NV_cluster_acceleration_structure`) ahead of real game needs.
- Expanding the engine/project self-updater (`docs/UPDATE.md`, `docs/PROJECT_UPDATES.md`) before signed release binaries exist.

## Workflow and verification

- Backlog lives in GitHub Issues (labeled by area: `render`, `workbench`, `physics`, `projects`, `linux`, `windows`, `macos`, `android`, `ci`). Do not open plan-only draft PRs or `queue/` branches.
- PRs target `main` directly with squash-only merges. See [CONTRIBUTING.md](../CONTRIBUTING.md#find-an-open-task) and [CI](CI.md).
- Evidence before claims: record commit SHA, host, exact commands (`pixi run test`, `pixi run dist`, or targeted suite), and observed output. Skipped device checks remain open issues.

## Current implementation and limits

| Area | Available today | What still needs work |
| --- | --- | --- |
| Core and SDK | Mojo 1.3.0 three-root layout, `16/16` standalone `.mojoc` packages, freestanding C11 SDK (`libmalphas_ecs.so`, `libmalphas_physics.so`, `libmalphas_nav.so`) with C11/Python/Rust consumers, `VectorizedWorld` + zero-copy `examples/sim_batch/`, `Plugin`/`State`, external SDK soak, and `wasm32` ECS + physics C ABI (`pixi run test-wasm`). | Public WASM demo; dropping `World.raw()` / `World.raw_mut()` bridges outside `packages/ecs/`; product consumers for `net`, `procgen`, `NavCrowd`, and `AssetServer`. |
| Rendering and Benchmarks | Vulkan 1.3 Visibility Buffer + HW RT + Sirius GI + `MalphasSwarmTable` sub-range scatter + `maxDrawIndirectCount` clamp + glTF MASK/BLEND/transmission/emission/punctual lights + GPU LUT bank + FDTD/FEM modal acoustics + Lavapipe golden-image visual CI (`tests/golden/`). | Narrow-slit multi-bounce energy loss (`06_color_bleed_corridor`) & Tier-0 SDF parity; `VK_KHR_opacity_micromap`. |
| Workbench and Projects | Lossless `.mscene` + nested prefab overrides, Play rollback, origin-aware human/agent Undo, PAL-backed monotonic `EditorId`, native drag-and-drop `.glb` import with its PNG and JPEG textures, project generator + unified `build_project_systems` + `project_layout_hash()`, `hud_overlay` + `sim_cues`, WAV clips and buses, Play timeline cues, native `pal_watcher.{h,c}`, Win32 zero-Python `ProjectIo`, dock persistence, recovery copies, `15` raw-address sites (locked by `WORKBENCH_RAW_ADDRESS_BUDGET`), `0` import cycles, and stdio MCP server with viewport capture. | `.mscene` persistence for imported meshes, their textures and timeline cues; Win32 assistant IPC; live mid-Play scrubbing. |
| Platforms | Linux native (Wayland/XCB + Vulkan 1.3 + `io_uring`), Win64 MSVC `/W4 /WX` & Android ARM64 NDK CI gates (`16 KiB` pages). macOS Cocoa + MoltenVK (`pal/pal_macos_win.c`) builds and runs the C gates in a separate workflow. | Physical hardware soak tests on Windows 11, macOS, and Android APK surface/multitouch/suspend/resume (`bench/ANDROID.md`). |

### SDF coverage limits

The [regional builder and GPU probe](../bench/SCENES.md#sdf-coverage) cover packed geometry beyond the original 48-instance limit. The clipmap represents imported meshes with distance volumes, and boxes and spheres with their exact shape. Compare openings, thin occluders, and shadow boundaries with triangle visibility before claiming equivalent quality. Historical captures can predate the coverage change.

## External Library Policy

| Location | Allowed Dependencies | Forbidden |
| :--- | :--- | :--- |
| `packages/`, `modules/` and `runtime/` (Mojo core and libraries) | Freestanding Mojo 1.3.0+ and [permitted package imports](ARCHITECTURE.md#package-and-module-matrix). | Any C/C++/Python library, OS `stdlib` I/O, coroutine `parallelize`, CUDA/vendor-locked SDKs, JSON/image/mesh parsers, third-party GUI/physics/audio headers. |
| `pal/` (C11 Platform Boundary) | C11 stdlib, shared universal PAL submodule (`deps/stolas`: Wayland/XCB/macOS Cocoa, lock-free `JobPool`, TLSF VRAM allocator, KGEN shim), dynamic Vulkan 1.3+ loader, and audited leaf C/C-ABI shims (`deps/phoenix` audio + FDTD, `zstd`, optional opaque physics bridge). | C++ STL/exceptions leaking across ABI, heavyweight frameworks (`SDL`, `Qt`, `Boost`), C++ VMA, FreeType/HarfBuzz, `miniaudio`/FMOD/Wwise. |
| `scripts/` (offline build and bake tools) | Offline converters and optimizers (`slangc`, `spirv-val`, `zstd`, build/packaging scripts). | Linking offline tools into the Mojo core or runtime `pal/` binaries. |
| `bench/` (Comparative Harness) | The [CPU harness](../bench/README.md#cpu-comparison) caches Flecs under `bench/.cache/` and builds Bevy through Cargo using its lockfile. | Committing vendored third-party source trees, build artifacts, or host-private paths. |
