# Engine Roadmap

## Current direction

Malphas Engine has shipped **`v0.1.0`** (freestanding Mojo 1.3.0 core, Vulkan 1.3 Visibility Buffer + Sirius GI + HW RT, Play/Player parity, `malphas` CLI, C11/Python/Rust SDK, and `MalphasSwarmTable` GPU-first voxel hook validated live with **Goetia**).

From `v0.2` through `v0.4`, the roadmap combines the strongest ideas from **Godot** (authoring ergonomics, nested prefab overrides, timeline cues, 1-click export) and **Bevy** (composable plugins, declarative schedules on `AccessSpec`, metadata-reflected Inspector, async typed `AssetServer`), while doubling down on Malphas's unique strengths: Mojo 1.3 freestanding Planar SoA SIMD, Vulkan 1.3 GPU-driven rendering, Phoenix modal/FDTD audio, and a **bilingual human + AI Workbench** backed by real game dogfooding (**Goetia**). Every new editor capability enters through the bilingual [command bus](../runtime/workbench/commands.mojo).

| Release | Focus | Exit criteria |
| --- | --- | --- |
| **`v0.1.0` · Foundation** *(Complete)* | Mojo 1.3.0 three-root layout (`packages/`, `modules/`, `runtime/`), `10/10` standalone `.mojoc` packages, lossless `.mscene`, Play rollback (`#82`), Sanctum demo, `malphas pack`, C11/Python/Rust SDK, native `pal_watcher.{h,c}`, `ReplayStream`, `MalphasSwarmTable` + sub-range scatter live with **Goetia**, probe-certified maturity radars (`schema: 2`), and 9-category footprint pipeline. | `pixi run test`, `pixi run dist`, `pixi run package-sdk`, Goetia live RTX 3070 Ti `GPU_SWARM mode=2`. |
| **`v0.2` · Dogfooding (`Goetia`) & Workbench Core** *(In progress)* | 1) **Hardware safety & GPU voxel bridge:** `maxDrawIndirectCount` clamp (`pal/vk_internal.h`, `pal/vk_device.c`, `pal/vk_hiz.c`, `pal/vk_frame_passes.c`) and `MalphasSwarmTable` sub-range scatter *(Done)*. 2) **Bilingual Workbench safety:** origin-aware Human/Agent Undo protecting later human edits and non-recycled monotonic `EditorId` (40 B PAL-backed, excluded from `state_hash`) *(Done)*; next: separate `.malphas/autosave` recovery and per-client IPC/MCP sessions. 3) **Mojo 1.3.0 / 1.4.0 ECS priority track:** typed named `PlanarView[T]` columns, `Span` access, `reflect[T].field_ref` scatter/gather, `@__annotation(EcsColdTag)`, `StorageClass`/`EcsStatus` enums, `ecs_for_each_planar` sweeps (`packages/ecs/typed_views.mojo`), annotation-driven UI metadata in `PlanarSchema`, `render_graph` typed enums + `match`, `Array[T, N]` in `packages/input/replay.mojo` + local audio arrays, and `origin_of(...)` `Span` views in `animation` *(Done)*. 4) **Zero-Python live reload & Goetia:** wire native `pal_watcher.{h,c}` into `ProjectIo` on Linux & Windows and close the full playable `Goetia` loop. | Edit `systems/*.mojo` live on Linux/Windows without Python, agent undo/restore never erases human edits, native MCP captures reduced-res viewport, Goetia playable loop verified. |
| **`v0.3` · Gameplay, Plugins & Godot/Bevy Ergonomics** | 1) **Bevy-inspired modularity:** composable project/package `Plugins`, declarative `States` + `FixedUpdate`/`Update` schedules built on `AccessSpec`, typed `Signals/Events`, and metadata-driven reflected Inspector (zero manual glue per component). 2) **Godot-inspired authoring:** nested `.mscene` prefab overrides, animation/audio timeline cue markers, and spline/light-volume viewport manipulators. 3) **Physics & Visual CI:** Continuous Collision Detection (CCD) + convex-hull decomposition in `packages/physics`, plus headless **Lavapipe** perceptual image regression in CI. | Plugins register components/systems/schedules cleanly, nested prefabs preserve overrides across reload, CCD prevents high-speed tunneling, Lavapipe visual CI green. |
| **`v0.4` · Native Assets, Web/WASM & Ecosystem** | 1) **Native asset pipeline:** in-engine C/Mojo drag-and-drop `.glb` importer (Python stays offline/benchmarks only) + async typed `AssetServer` with hot-reload handles. 2) **Web demo & 1-click export:** freestanding **WASM** demo (`packages/ecs` + `packages/physics`) and Workbench export profiles (Linux/Win64/Android) with signed release binaries. 3) **Rendering polish & soak:** evaluate `VK_KHR_opacity_micromap` + finer thin-occluder SDF proxies, and complete physical hardware soak runs on Windows 11, macOS (MoltenVK), and Android APK. | Native `.glb` import matches CI baker hash, public WASM demo live, signed releases & Win11/macOS/Android soak reports recorded. |

### Technical Debt, Optimization & Modernization Queues (Ordered)

| Queue | Priority | Area & Evidence | Concrete Deliverables & Exit Check |
| --- | --- | --- | --- |
| **A1** | **P0** | Structural hygiene — `scripts/malphas_baker.py` (`2,660 L`, sole engine/tooling `bael_audit` error) | Split into modular `scripts/baker/` (`gltf_loader.py`, `mesh_opt.py`, `texture_bc.py`, `mpak_writer.py`). Exit: `bael_audit` `0` engine errors + `test-baker` PASS. |
| **A2** | **P0** | Near-800 L ceiling & long functions (`pal/vk_types.h` `799 L`, `planar_meta.mojo` `794 L`, `state.mojo` `793 L`, `pal_ai.c` `793 L`, `vk_mesh.c` `792 L`, `package_dist.py` `785 L`, `sirius_guide.slang` `783 L`, `scene_common.slang` `778 L`, `world_mutate.mojo` `778 L`; `audio_render_block` `141 L`, `_rhi_sync_lights_and_env` `129 L`, `_pack_dirty_xform_packets_impl` `125 L`) | Extract cohesive submodules/functions so production files sit comfortably below `700 L` and functions below `120 L`. Exit: `check_hygiene.py` + `bael_audit` warning count drops cleanly. |
| **A3** | **P0** | Submodule bloat (`deps/phoenix`) | Remove duplicate nested `deps/phoenix/deps/stolas` (`1.44 MiB`) and split oversized C sources (`phx_gpu.c`, `phx_vk.c`, `phx_codecs.c`). Exit: `repo_footprint.py --with-submodules` shows reduced submodule footprint. |
| **A4** | **P0** | Workbench test compile time (`test-workbench` takes ~7.5 min / ~5 GB RSS compiling 19 modules at `-O0`) | Evaluate Mojo 1.3 `mojo precompile` (`.mojoc`) caching or sharded workbench test targets to cut local/CI edit-test latency. Exit: full workbench suite runs substantially faster under bounded memory. |
| **B1** | **P1** | ECS `02_batch_insert_10k` (`0.48× vs Flecs`, `87.77 µs` vs `41.90 µs`, `0/18` wins) | Direct slab block-allocation & contiguous SIMD/row-batch init (`ecs_spawn_batch` / `ecs_insert_batch`) in `packages/ecs/`. Exit: `bench/run_all.py` closes the gap against Flecs. |
| **B2** | **P1** | ECS iteration & hierarchy margins (`03_simple_iter_10k` `0.95×`, `07_hierarchy_4lvl_10k` `0.88×`, `15_scale_iter_100k` `0.96×`) | Trim slab-loop & hierarchy-propagation overhead to lift `18/22 → 21+/22 vs Flecs`. Exit: `bench/run_all.py` refreshed baseline. |
| **B3** | **P1** | Shaders & GPU visual CI (`sirius_guide.slang` `783 L`, `scene_common.slang` `778 L`) | Trim register/branch pressure and enable headless **Lavapipe** perceptual image regression in CI. Exit: `spirv-val` + CI visual diff green. |
| **C1** | **P1** | `packages/vfs/` (`45` `unsafe_from_address=`, `31` tags, `0` `Span`) | Bounds-checked `Span[UInt8]` readers/writers + `enum`/`match` chunk and error codes. Exit: `check_standalone_packages.py` `10/10`. |
| **C2** | **P1** | `packages/physics/` (`19` tags, `0` `union`/`guard`/`Span`) | `union ColliderShape` + exhaustive `match` (base for CCD & convex hulls) + `Span` over contacts/bodies. Exit: `check_standalone_packages.py` `10/10`. |
| **C3** | **P2** | `packages/animation/` + `modules/scene/` / `renderer/` / `anim_runtime/` (`65` `unsafe_from_address=`, `49` tags) | `enum`/`match`/`guard`, `origin_of(...)` `Span` over skinning/instance buffers, and `@__annotation(Ui*)` directly on scene components. Exit: standalone + `test-skin-runtime` + `test-mojo`. |
| **C4** | **P2** | `runtime/workbench/` (`310` `unsafe_from_address=`, `115` tags) | `enum`/`match` for modes/gizmos/errors, reflected Inspector driven by `PlanarSchema` `@__annotation(Ui*)` flags, and PAL-backed extraction of large embedded tables (keeping `EditorWorldState` compact via PAL-backed tables like `EditorIdTable`/`TreeSelection`). Exit: `test-workbench` + `check_hygiene.py`. |
| **C5** | **P2** | Cross-repo ownership & error hygiene (~`800` `unsafe_from_address=` total) | Progressively replace safe-boundary raw addresses with interior-origin `Span`/typed `Pointer`, adopt linear `@explicit_destroy` handles for critical arenas/locks, and typed `raises` outside hot paths. |
| **D1** | **P1** | `v0.2` immediate (`maturity.json` open criteria) | Wire `pal_watcher.{h,c}` → `ProjectIo` (zero-Python live reload Linux & Win64), dock layout persistence, `.malphas/autosave`, native MCP server with reduced-res viewport capture, and playable **Goetia** loop. |
| **D2** | **P2** | `v0.3` authoring & gameplay | Composable `Plugins`, declarative `States`/`FixedUpdate`/`Update` schedules, typed `Signals/Events`, nested `.mscene` prefab overrides, physics CCD + convex hulls, timeline cues + ragdoll/cloth, spline/split viewports. |
| **D3** | **P3** | `v0.4` native assets, WASM & hardware soak | Native C/Mojo drag-and-drop `.glb` importer + async `AssetServer`, freestanding WASM target + external SDK soak, signed release binaries, and physical Win11/macOS/Android soak matrix. |

### Explicitly kept out during `v0.2`–`v0.3`

- Custom scripting VMs or GDScript clones — Malphas uses hot-reloaded native freestanding Mojo.
- Multi-backend renderer sprawl — Vulkan 1.3 (+ MoltenVK on Apple Silicon) remains the single graphics contract.
- Speculative GPU extensions (`VK_EXT_descriptor_heap`, `VK_AMDX_multi_level_acceleration_structure`, `VK_NV_cluster_acceleration_structure`) ahead of real game dogfooding needs.
- Expanding the engine/project self-updater (`docs/UPDATE.md`, `docs/PROJECT_UPDATES.md`) before signed release binaries exist.

## Workflow and verification

- **Backlog lives in GitHub Issues** (labeled by area: `render`, `workbench`, `physics`, `projects`, `linux`, `windows`, `macos`, `android`, `ci`). Do not open plan-only draft PRs or `queue/` branches.
- **PRs target `main` directly** with squash-only merges (`<= 600` lines where practical, at most 3 concurrent open PRs). See [CONTRIBUTING.md](../CONTRIBUTING.md#find-an-open-task) and [CI](CI.md).
- **Evidence before claims:** record commit SHA, host, exact commands (`pixi run test`, `pixi run dist`, or targeted suite), and observed output. Skipped device checks remain open issues.

## Current implementation and limits

| Area | Available today | What still needs work |
| --- | --- | --- |
| Core & SDK | Mojo 1.3.0 three-root layout (`packages/`, `modules/`, `runtime/`), `10/10` standalone `.mojoc` packages, freestanding C11 SDK (`libmalphas_ecs.so`, `libmalphas_physics.so`) with C11, Python/NumPy, and Rust consumers. | `Plugins`, declarative `States`/schedules, external Linux SDK soak, and standalone WASM target. |
| Rendering & Benchmarks | Vulkan 1.3 Visibility Buffer + HW RT + Sirius GI + `MalphasSwarmTable` sub-range scatter + `maxDrawIndirectCount` clamp + glTF MASK/BLEND/transmission/emission/punctual lights, measured on [Bistro](../bench/BISTRO_RESULTS.md), [Sponza 2022](../bench/SPONZA2022_RESULTS.md), and [Emissive Hall](../bench/ZERODAY_RESULTS.md). | Headless Lavapipe perceptual regression in CI; `VK_KHR_opacity_micromap` and finer thin-occluder SDF proxies. |
| Workbench & Projects | Lossless `.mscene`, Play rollback (`#82`), origin-aware human/agent Undo, project generator (`pixi run new-project`), live Mojo systems reload via `scripts/project_editor.py` on Linux, native `pal_watcher.{h,c}`, and deterministic `ReplayStream`. | Wire `pal_watcher` into `ProjectIo` (zero-Python reload on Linux & Windows), stable `EditorId`, native MCP server, reflected Inspector, nested prefab overrides, and native `.glb` import / `AssetServer`. |
| Platforms | Linux native (Wayland/XCB + Vulkan 1.3 + `io_uring`), Win64 MSVC `/W4 /WX` & Android ARM64 NDK CI gates, macOS Cocoa + MoltenVK PAL. | Physical hardware soak tests on Windows 11, macOS, and Android surface/suspend/resume (`bench/ANDROID.md`). |

### SDF coverage limits

The [regional builder and GPU probe](../bench/SCENES.md#sdf-coverage) cover packed geometry beyond the original 48-instance limit. The clipmap still represents imported meshes with analytic proxies. Compare openings, thin occluders, and shadow boundaries with triangle visibility before claiming equivalent quality. Historical captures can predate the coverage change.

## External Library Policy

| Location | Allowed Dependencies | Forbidden |
| :--- | :--- | :--- |
| **`packages/`, `modules/` and `runtime/` (Mojo core and libraries)** | Freestanding Mojo 1.3.0+ and [permitted package imports](ARCHITECTURE.md#package-and-module-matrix). | Any C/C++/Python library, OS `stdlib` I/O, coroutine `parallelize`, CUDA/vendor-locked SDKs, JSON/image/mesh parsers, third-party GUI/physics/audio headers. |
| **`pal/` (C11 Platform Boundary)** | C11 stdlib, shared universal PAL submodule (`deps/stolas`: Wayland/XCB/macOS Cocoa, lock-free `JobPool`, TLSF VRAM allocator, KGEN shim), dynamic Vulkan 1.3+ loader, and audited leaf C/C-ABI shims (`deps/phoenix` audio + FDTD, `zstd`, optional opaque physics bridge). | C++ STL/exceptions leaking across ABI, heavyweight frameworks (`SDL`, `Qt`, `Boost`), C++ VMA, FreeType/HarfBuzz, `miniaudio`/FMOD/Wwise. |
| **`scripts/` (offline build and bake tools)** | Offline converters and optimizers (`slangc`, `spirv-val`, `zstd`, build/packaging scripts). | Linking offline tools into the Mojo core or runtime `pal/` binaries. |
| **`bench/` (Comparative Harness)** | The [CPU harness](../bench/README.md#cpu-comparison) caches Flecs under `bench/.cache/` and builds Bevy through Cargo using its lockfile. | Committing vendored third-party source trees, build artifacts, or host-private paths. |
