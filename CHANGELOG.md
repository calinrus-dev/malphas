# Changelog

All notable changes to **Malphas Engine** are documented in this file.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and Semantic Versioning.

## [0.1.0] — 2026-12-21

Initial public preview release of Malphas Engine: a freestanding Mojo 1.3.0 simulation core paired with a C11 Vulkan 1.3 platform layer, 10 standalone libraries, Malphas Workbench, zero-editor Malphas Player, and cross-platform packaging.

### Core, Packages & SDK
- **Mojo 1.3.0 freestanding core:** Strict three-root unidirectional architecture (`packages/` -> `modules/` -> `runtime/`) with zero Python, OS stdlib I/O, or unmanaged FFI inside core Mojo sources, enforced by `scripts/check_hygiene.py`.
- **10 standalone Mojo packages:** `math`, `vfs`, `input`, `render_graph`, `ui` (Stolas), `phx_audio` (Phoenix), `sirius`, `ecs`, `physics`, and `animation`, each verified in isolation (`pixi run test-standalone`) and shipped as `.mojoc` and source archives.
- **Planar ECS & deterministic replay:** Archetype/slab SoA storage, 8-lane SIMD tiles, `AccessSpec` DAG scheduler, prefabs, binary snapshots (`868.2 MB/s` verified roundtrip on Mojo 1.3.0), and freestanding FNV-64 deterministic `ReplayStream` (`packages/input/replay.mojo`).
- **Freestanding C11, Python & Rust SDK:** `libmalphas_ecs.so` and `libmalphas_physics.so` with zero-copy NumPy/ctypes and Rust examples (`sdk/README.md`), explicit caller-sized memory contract, and relocatable Linux x86-64-v3 SDK archives (`pixi run package-sdk`).

### Rendering, Sirius GI & GPU Swarm
- **Vulkan 1.3 Visibility Buffer & Sirius GI:** Bindless visibility rasterization, 2-phase Hi-Z occlusion culling, ReSTIR light guiding, SDF clipmap + hardware `VK_KHR_ray_query` shadows, Punchy AgX tonemapping, TAA, bloom, and glTF 2.0 `MASK` / `BLEND` / transmission / emission / `KHR_lights_punctual` shading.
- **1M-entity GPU Swarm & external voxel hooks:** Dynamic GPU instance buffer growth up to `1,052,672` slots, bit-31 GPU visibility picking, and `MALPHAS_SWARM_MODE_EXTERNAL_VOXEL` (`docs/VOXEL_GPU_SWARM.md`) for GPU-first destructible voxel projects.
- **Headless Lavapipe visual CI:** Automated software-Vulkan visual regression workflow (`docs/VISUAL_TESTING.md`) without duplicating a CPU rasterizer.

### Physics, Animation, Audio & Gameplay
- **Full 3D physics & character dynamics:** SoA rigid-body solver with 3D rotational dynamics, exact OBB/capsule/sphere raycasts/sweeps/overlaps, fixed/distance/explicit-axis hinge joints, and full-capsule character motion (`packages/physics/`).
- **Animation & Phoenix audio:** Skeleton/IBM hierarchy, SIMD skinning, clip state machine (looping, exit-time detection, default clip routing), 2-bone IK, and Phoenix FOA/HRTF spatial audio with modal synthesis, FDTD room response, and verified null/native host audio delivery.
- **Freestanding third-person vertical slice:** Reusable `sim_runtime` gameplay module and Sanctum playable demo (`examples/sanctum_demo/`).

### Workbench, CLI, Packaging & Cross-Platform PAL
- **Malphas Workbench & Player parity:** Lossless `.mscene` save/reopen, DFS scene tree, multi-select, group/align/distribute, 3D transform gizmos, stable authored entity/mesh refs, shared `project_runtime` for Play/Player parity, clean Play audio reset, exact Stop rollback, per-subsystem memory HUD, trace comparator, welcome banner, filterable console, `F5`/`F`/`Ctrl+K` shortcuts, and bilingual command bus / `malphas-ctl` IPC.
- **Native C11 multi-dir `AssetWatcher`:** Non-blocking file watching (`inotify` / `ReadDirectoryChangesW` / POSIX fallback) with ASan/UBSan test coverage for live hot-reload (`docs/HOT_RELOAD.md`).
- **Unified `malphas` CLI & zero-Pixi installers:** `malphas doctor`, `malphas new` (`blank`, `third-person`, `voxel`), `malphas dev`, `malphas play`, and `malphas pack --profile debug|release`, plus `./install.sh` and `scripts/install.ps1` (`docs/GETTING_STARTED.md`).
- **Cross-platform PAL & 7/7 CI gates:** Linux x86-64 zero-RPATH bundles (with verified zero-editor-symbol Player isolation), Win64 MSVC `/W4 /WX` ZIP packaging, macOS Apple Silicon Cocoa + MoltenVK PAL, and Android ARM64 NDK API 31+ linked shared library.
- **Auto-updating maturity radar charts:** Stdlib SVG generator (`scripts/update_status_charts.py`) backed by `docs/maturity.json` with zero-drift `--check` verification.
