# Engine Roadmap

## Current direction

Malphas is moving from **renderer + ECS + beta editor** to **a complete game engine where you author, test, and ship a real game**. Every phase closes with a reproducible test or playable build, and every new editor capability enters through the bilingual [command bus](../runtime/workbench/commands.mojo) so humans and AI agents share the exact same contract.

| Phase | Focus | Exit criteria |
| --- | --- | --- |
| **Phase A · Editor foundation** *(Complete)* | Lossless `.mscene` save/reopen, per-instance PBR materials & lights, undo/redo, Play rollback (`#82`), project creation (`pixi run new-project`), Mojo 1.3.0 migration ([guide](MOJO_1_3_MIGRATION.md)). | `pixi run test`, `pixi run dist`, `pixi run package-sdk`, Sanctum authored and reopened byte-identical. |
| **Phase B · Native projects, visual CI & bilingual safety** *(In progress)* | 1) **Render fixes with numeric criteria:** `#207`, `#219`–`#222`, `#233` fixed and gated in `tests/test_vk_render_gates.c` + `scripts/build_shaders.py`; next: headless **Lavapipe** perceptual image regression in CI without duplicating a CPU rasterizer. 2) **Native project systems & `AssetWatcher`:** native non-blocking `pal/pal_watcher.{h,c}` (`inotify` / `ReadDirectoryChangesW` / `posix-stat`) landed and ASan-tested; next: wire it into `ProjectIo` to compile & hot-reload `systems/*.mojo` + assets asynchronously from the PAL without Python in the user loop. 3) **Bilingual Workbench hardening:** stable `EditorId` (never recycled, excluded from `state_hash`), origin-aware Undo (agent revert never erases later human edits), inspector field-typing coalescing, separate `.malphas/autosave` recovery, and per-client IPC/MCP sessions. | Open any project via *File → Open Project* on Linux & Windows, edit a Mojo system during Play with non-blocking reload, pass Lavapipe visual regression in CI. |
| **Phase C · Gameplay layer, deterministic replay & DevTools** | 1) **First-class gameplay components:** `RigidBody`/`Collider` (`physics`), `CharacterController`, `AudioSource`/`AudioListener` (`phoenix`), `InputMap` (`input`), `Animator` (clip scrubbing & cue markers) — all inspector-editable and command-bus accessible. 2) **Deterministic tick replay + checkpoints:** freestanding Mojo 1.3 `ReplayStream` + FNV-64 state checkpoints landed in `packages/input/replay.mojo` (`pixi run test-replay`); next: compressed snapshots and Workbench/Player transport hooks. 3) **Profiler & visual polish:** per-subsystem memory budget view (TLSF VRAM + ECS/Physics/Audio arenas), trace diff comparator (`--compare before.json after.json`), and fused post-TAA RCAS sharpening in `tonemap_post.slang`. | All gameplay components authored via Inspector and `EditorCommand`, deterministic replay hash verified in CI, memory & trace diff active in Workbench. |
| **Phase D · Playable Sanctum demo & single-command packaging** | 1) **Third-person playable demo** inside Sanctum using physics, character controller, animation, Phoenix spatial audio, and Sirius GI — running identically in Workbench Play and standalone Player. 2) **`build_profiles` & single-command `pack` task:** explicit `dev-loose` / `release-packed` profiles in `malphas.project`, single-command self-contained bundle (Player + `.mpak` + shaders + `MANIFEST.txt` SHA-256 + separate crash symbols). 3) **MCP server with spatial vision:** expose the command bus over MCP with reduced-res `capture_viewport(w, h)` and spatial ray/frustum queries. | Clone → run demo in Workbench & packaged Player, verify restart twice, and let an external agent inspect and edit the live scene safely. |
| **Phase E · Native asset import, Web demo & v0.1 release** | 1) **Native glTF/GLB importer** in Mojo/C inside the engine (drag-and-drop `.glb` in Workbench; Python stays offline/benchmarks only). 2) **Freestanding WASM web demo** (`packages/ecs` + `packages/physics` compiled to compact WASM) so visitors can test Malphas in-browser in seconds. 3) **Release v0.1:** current captures/video, physical hardware soak on Windows 11 / macOS (MoltenVK / KosmicKrisp) / Android APK, published SDK & `packages/` releases. | Native import matches CI baker hash, public web demo live, hardware soak reports recorded. |

### Frozen during Phases B–C

- Speculative Sirius GI research features or extra scene benchmark harnesses (only reproducible defects and `#207`, `#219`–`#222`).
- Expanding the engine/project self-updater (`docs/UPDATE.md`, `docs/PROJECT_UPDATES.md`) before a published release exists.
- Vendor-specific or early Vulkan extensions (`VK_EXT_descriptor_heap`, `VK_AMDX_multi_level_acceleration_structure`, `VK_NV_cluster_acceleration_structure`) — re-evaluate in `v0.2+`.
- New standalone subsystems, bulk renames, or extra process documentation.

## Workflow and verification

- **Backlog lives in GitHub Issues** (labeled by area: `render`, `workbench`, `physics`, `projects`, `linux`, `windows`, `macos`, `android`, `ci`). Do not open plan-only draft PRs or `queue/` branches.
- **PRs target `main` directly** with squash-only merges (`<= 600` lines where practical, at most 3 concurrent open PRs). See [CONTRIBUTING.md](../CONTRIBUTING.md#find-an-open-task) and [CI](CI.md).
- **Evidence before claims:** record commit SHA, host, exact commands (`pixi run test`, `pixi run dist`, or targeted suite), and observed output. Skipped device checks remain open issues.

## Current implementation and limits

| Area | Available today | What still needs work |
| --- | --- | --- |
| Core & SDK | Mojo 1.3.0 three-root layout (`packages/`, `modules/`, `runtime/`), `10/10` standalone `.mojoc` packages, freestanding C11 SDK (`libmalphas_ecs.so`, `libmalphas_physics.so`) with C11, Python/NumPy, and Rust consumers. | External-project validation of Linux SDK tarball and safe Rust borrow wrappers. |
| Rendering & Benchmarks | Vulkan 1.3 Visibility Buffer + HW RT + Sirius GI + glTF MASK/BLEND/transmission/emission/punctual lights, measured on [Bistro](../bench/BISTRO_RESULTS.md), [Sponza 2022](../bench/SPONZA2022_RESULTS.md), and [Emissive Hall](../bench/ZERODAY_RESULTS.md); `#207`, `#219`–`#222`, and `#233` gated in CI. | Add headless Lavapipe perceptual regression in CI; evaluate `VK_KHR_opacity_micromap` for dense foliage later. |
| Workbench & Projects | Lossless `.mscene`, Play rollback (`#82`), project generator (`pixi run new-project`), live Mojo systems reload via `scripts/project_editor.py` on Linux, native C11 `AssetWatcher` (`pal/pal_watcher.{h,c}`), and freestanding Mojo 1.3 deterministic `ReplayStream` (`packages/input/replay.mojo`). | Wire `pal_watcher` into `ProjectIo` for zero-Python reload on Linux & Windows; add stable `EditorId`, origin-aware Undo, and native `.glb` import. |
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
