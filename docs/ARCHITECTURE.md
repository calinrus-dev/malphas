# Technical Architecture

Use the [Workbench guide](WORKBENCH.md) to edit a scene, the [SDK guide](../sdk/README.md) to embed Planar ECS or physics, and the [benchmark guide](../bench/README.md) to interpret measurements. Names follow [NAMING_GUIDE.md](NAMING_GUIDE.md).

[Linux frame](#follow-a-frame) · [Data ownership](#follow-data-across-boundaries) · [Verification](#choose-a-verification-path) · [Import rules](#package-and-module-matrix) · [Host ABI](#2-cross-platform-pal-and-binary-abi)

## Follow a frame

On Linux, the platform abstraction layer (PAL) owns the native window, device and host services. The selected Mojo core owns the world referenced by `MalphasFrameState.world_state_ptr`.

1. **Enter the host.** [pal_posix.c](../pal/pal_posix.c) initializes `MalphasHostTable`, attaches file and audio services and loads the core. The renderer publishes its service table through `MalphasHostIoTable.render_table_ptr`. Each frame the host supplies input, time, dimensions and the current upload, camera, UI and telemetry pointers before calling `malphas_tick`.
2. **Choose the core.** [build_core.py](../scripts/build_core.py) selects one entry point at build time. The [Player](../runtime/player/entry_player.mojo) creates a default Planar ECS scene and lighting, synchronizes the scene and ticks skin animation. Without `--project`, it handles camera input. With it, the Player also steps physics, runs the project tick and services audio; the view starts at the saved orbit camera and only project systems move it. It never imports Workbench.
3. **Trace the editor branch.** With a UI buffer, [entry_editor.mojo](../runtime/workbench/entry_editor.mojo) calls [step_workbench_world](../runtime/workbench/app.mojo). During Play, [physics](../runtime/workbench/play_session.mojo) runs before the optional [project tick](../runtime/workbench/project_systems.mojo). The editor services active [audio](../modules/audio/audio.mojo) before scene synchronization. A paused single step uses 1/60 s and returns to Pause.
4. **Publish the scene.** Both cores call [rhi_step_and_sync](../modules/renderer/planner.mojo). This function calls [ecs_step_simulation](../packages/ecs/world_runtime.mojo) before packing dirty transform tiles. When investigating unexpected motion, compare the local and world transforms before and after this call. Follow `rhi_sync_frame_inputs` to [scene components](../modules/scene/scene_components.mojo) for lights and environment.
5. **Record and submit.** [vk_renderer.c](../pal/vk_renderer.c) builds the native pass plan, emits barriers and records work including [scene scatter](../shaders/scene_scatter.slang). Read [vk_graph.c](../pal/vk_graph.c) for the C planner and [vk_sirius.c](../pal/vk_sirius.c) for guide updates. Passes depend on renderer state and device capabilities.

### Follow data across boundaries

| Starting point | Producer and consumer | Lifetime or constraint |
|---|---|---|
| A project opens | [Project parser](../runtime/workbench/project.mojo) → [document and Play code](../runtime/workbench/play_session.mojo) → [scene format](../packages/vfs/scene_fmt.mojo) | The first manifest basename selects a `.mscene` beside the manifest. The file wraps an [ECS snapshot](../packages/ecs/world_snapshot.mojo), camera and schema table. The active mesh pool must match the saved slots. |
| A system changes during Play | [Linux project launcher](../scripts/project_editor.py) → [native loader](../pal/pal_project.h) → [project tick](../runtime/workbench/project_systems.mojo) | The launcher builds trusted Mojo code separately. The host checks a complete candidate before replacing the module. The active project path must match the launch path. Stop discards the simulated world. |
| An asset reaches the GPU | [Baker](../scripts/malphas_baker.py) → `.mpak` → [meshes](../pal/vk_mesh.c), [textures](../pal/vk_tex.c) and [skins](../pal/vk_skin.c) | Pack resources and authored scene entities have separate lifetimes. Follow [skin_runtime_sync](../modules/anim_runtime/skin_runtime.mojo) to see how the core handles generation changes. |
| A client borrows ECS columns | [C header](../sdk/include/malphas_ecs.h) → [Mojo facade](../sdk/capi/malphas_ecs_capi.mojo) → [Planar ECS](../packages/ecs/) | `mecs_iter_slabs` returns the total match count. Read at most `max_views` entries. Query again after spawn, despawn or snapshot load. Destroying the world invalidates all views. |
| A client provides physics memory | [C header](../sdk/include/malphas_physics.h) → [Mojo facade](../sdk/capi/malphas_physics_capi.mojo) → [physics world](../packages/physics/world.mojo) | Query `mphys_world_required_bytes` from the loaded library. Keep external storage writable and exclusive through destroy. A null buffer requests one internal allocation. |

### Choose a verification path

Run tasks from the repository root with recursive submodules. [pixi.toml](../pixi.toml) defines the task graph. [CI](../.github/workflows/ci.yml) runs additional build, packaging and lifecycle checks.

| Question | Check | Scope |
|---|---|---|
| Can each library stand alone? | `pixi run test-standalone` and `pixi run test-packages` | The first copies each package and allowed dependencies to a temporary include tree. The second precompiles archives and runs an external consumer. Neither starts the native editor. |
| Does the host contract still match? | `pixi run test-abi` | [verify_abi.py](../scripts/verify_abi.py) checks imports, selected C types and entry signatures, then builds platform-specific C tests. A POSIX `--headless-check` can succeed after reporting a failed Vulkan probe. It returns before loading the core. |
| Does the Player start outside the checkout? | `pixi run dist` on Linux | [Bundle verification](../scripts/package_dist.py) runs `--check-player` for init, one tick and shutdown without drawing. CI separately links [the lifecycle test](../tests/test_player_lifecycle.c) against the built Linux core to exercise re-entry and reload. |
| Do scene edits and systems work? | `pixi run test-workbench` and `pixi run test-project-systems` | [Editor tests](../tests/test_workbench.mojo) exercise commands and in-memory state. The [systems test](../scripts/test_project_systems.py) builds two modules from a generated project. Native window close and visible rendering require separate checks. |
| Which SDK consumers ran? | `pixi run test-sdk` and `pixi run package-sdk` | [Consumer tests](../scripts/build_sdk.py) run C11 and Python, with NumPy when available. Rust is optional in the checkout and required for the extracted Linux SDK. C++ and Zig have no consumer test in these tasks. |
| Does audio reach a consumer? | `pixi run test-audio` and the C tests in `pixi run test-abi` | [Mojo audio tests](../tests/test_audio_integration.mojo) exercise voices, impacts and room response. The [PAL test](../tests/test_pal_audio.c) pushes and reads equal blocks of 128 frames on the null backend. These checks leave device latency and uneven producer timing unmeasured. |
| Did the GPU execute a frame? | `pixi run build-shaders` for compilation, then [scene checks](../bench/SCENES.md) or [light checks](../bench/LIGHTS.md) on a Vulkan device | Shader compilation and the CPU graph tests leave rasterization, device features and timing untested. `--headless-render` still requires a GPU or a compatible Vulkan implementation. |

---

## 1. Standalone Packages, Multi-Language SDK & Unidirectional Layering

The SDK builds independently of the editor and Player cores.

- **`packages/`** — Eight standalone Mojo libraries (`math`, `vfs`, `input`, `render_graph`, `sirius`, `ecs`, `physics`, `animation`) plus external **`stolas_ui`** (`deps/stolas/src/ui/`) and **`phoenix_audio`** (`deps/phoenix/src/phx_audio/`), all precompiled to `.mojoc` via `pixi run build-packages` with strictly `0` engine, ABI, or workbench imports.
- **`sdk/`** — Two C interfaces for Planar ECS and physics. The public headers cover borrowed storage views, snapshots, raycasts, sphere sweeps and character movement.
- **`modules/`** — Opt-in engine integration modules (`scene/`, `renderer/`, `anim_runtime/`, `audio/`) wiring standalone packages to ECS and the host ABI (`modules/scene/` depends only on `packages/{math,ecs}`, enabling headless servers without renderer/audio).
- **`runtime/`** — Final composition (`abi/` host C-ABI mirror, `runtime/player/entry_player.mojo` standalone Player, `workbench/` Malphas Workbench SDF editor & bilingual command bus). Offline asset baking (`scripts/malphas_baker.py`) and release bundling (`scripts/package_dist.py`) are never linked into runtime binaries.

```text
Offline build                         Runtime data
scripts/malphas_baker.py  ----------> .mpak     ----+
scripts/build_shaders.py  ----------> SPIR-V    ----+--> pal/ + Stolas + Phoenix
                                                          |
                                     Host callbacks, frame state and GPU buffers
                                                          |
                                      +-------------------+-------------------+
                                      |                                       |
                          runtime/player/entry_player.mojo       runtime/workbench/entry_editor.mojo
                                      |                                       |
                                      +-------------------+-------------------+
                                                          |
                                                modules/ + runtime/abi/
                                                          |
                                           packages/ + external libraries

Independent SDK builds
sdk/include/malphas_ecs.h      <--> sdk/capi/malphas_ecs_capi.mojo      --> packages/ecs/
sdk/include/malphas_physics.h  <--> sdk/capi/malphas_physics_capi.mojo  --> packages/physics/
```

### Package and module matrix

The matrix lists permitted imports, including the package itself. For the ten standalone libraries, [check_standalone_packages.py](../scripts/check_standalone_packages.py) runs one isolated program per entry. The math check uses an inline smoke test. [check_hygiene.py](../scripts/check_hygiene.py) defines the module and runtime import rules.

| Package / Module | Path | Allowed Engine Imports | Isolation Contract |
| :--- | :--- | :--- | :--- |
| **`malphas_math`** *(Standalone)* | `packages/math/` | `math` only | Zero internal deps. Deterministic `W = 8` SIMD math, floating-origin, Clarberg oct, `RGB9E5`. |
| **`malphas_vfs`** *(Standalone)* | `packages/vfs/` | `vfs` only | Zero internal deps. `.mpak` archives, generational `AssetRegistry`, `.mscene` binary scenes (uses caller-supplied C-ABI alloc/IO fn pointers). |
| **`malphas_input`** *(Standalone)* | `packages/input/` | `input` only | Zero internal deps. Context-layered Action/Axis input, chords, deadzones, buffering, live rebinding over 16B `RawInputEvent`. |
| **`malphas_render_graph`** *(Standalone)* | `packages/render_graph/` | `render_graph` only | Zero internal deps. Zero-heap declarative Render Graph DAG compiler (`synchronization2` barriers, dead-pass culling, transient VRAM aliasing). |
| **`stolas_ui`** *(External Submodule)* | `deps/stolas/src/ui/` | `ui` only | Zero internal deps. GPU-agnostic 64B SDF primitives (`UI_FLAG_BACKDROP_BLUR`, `UI_FLAG_HOVER_REVEAL`), `MUIA0001` `1024x1024` baked SDF font/icon atlas (`UiFontMetrics` + `512x512` embedded fallback), flex layout, scroll, splitters, `#RRGGBB`+HSV color picker, widgets, Z-overlays. |
| **`phoenix_audio`** *(External Submodule)* | `deps/phoenix/src/phx_audio/` | `phx_audio` only | Zero internal deps. Zero-heap FOA/HRTF spatial DSP, 8x8 FDN reverb, `W=8` SIMD modal/waveguide physical synthesis, 2D/3D FDTD room acoustics, ITU-R BS.1770-4 true-peak limiter. |
| **`malphas_sirius`** *(Standalone)* | `packages/sirius/` | `math`, `sirius` | Depends only on `math`. 32B `LightGuideCell`, lossless invertible spatial key, 2-choice `fmix64`, EMA, defensive MIS, 32B `SiriusReservoir` ReSTIR WRS, bilateral denoiser weights, Tier 0 `128^3` 3-cascade Global SDF Clipmap. |
| **`malphas_ecs`** *(Standalone + C11 SDK)* | `packages/ecs/` + `sdk/` | `math`, `ecs` | Depends only on `math`. Planar SoA ECS, `AccessSpec` auto-DAG, `(IsA, Prefab)`, `SpatialGrid`, `BoneStreamArena`, binary snapshots; C11 ABI (`libmalphas_ecs.so`). |
| **`malphas_physics`** *(Standalone + C11 SDK)* | `packages/physics/` + `sdk/` | `math`, `physics` | Depends only on `math`. SoA rigid bodies in one caller-owned buffer, sort-and-sweep broadphase, [sub-stepped soft contacts](#rigid-body-step-packagesphysics), Fixed/Distance/Hinge/Slider joints with limits and motors, island sleep, continuous collision, triggers, convex hulls, static triangle meshes, raycast/overlap/sweep queries, 3D Character Controller; C11 ABI (`libmalphas_physics.so`). |
| **`malphas_animation`** *(Standalone)* | `packages/animation/` | `math`, `animation` | Depends only on `math`. `SkeletonAsset` + `Mat3x4` Inverse Bind Matrices, SoA clips, Hermite/Ease/Linear curves, `PoseBuffer`, `BoneMask` partial-body/additive layers, root motion, `AnimStateMachine`, Two-Bone & LookAt IK. |
| **Platform ABI** | `runtime/abi/` | `abi` only | Binary ABI mirrors (`MalphasHostTable`, `MalphasHostIoTable`, `MalphasAudioTable`, `MalphasHostRenderTable`, `MalphasSkinDesc`, `MalphasAnimClipDesc`, `MalphasFrameState`, `MalphasVkCaps`, `MalphasInputEvent`) and `comptime` assertions. |
| **Scene Module** | `modules/scene/` | `math`, `ecs`, `scene` | 48B/64B Planar SoA scene components (`SceneLight`, `PbrMaterial`, `SceneCamera`, `SceneEnvironment`, `SceneAnimator`). Zero renderer/ABI dependency. |
| **Renderer Module** | `modules/renderer/` | `abi`, `math`, `ecs`, `sirius`, `render_graph`, `scene`, `renderer` | Zero-extract GPU scene mirror (`UploadRing[2]`), `FramePushConstants128`, camera projection, Visibility Buffer & 3D gizmo projection. Never imports `workbench`. |
| **Anim Runtime Module** | `modules/anim_runtime/` | `abi`, `math`, `ecs`, `animation`, `scene`, `anim_runtime` | `SkinRuntime` + `SkinAnimGraph` (per-slot `AnimStateMachine`, `BoneMask`/additive layers, Two-Bone/LookAt IK, ECS `SceneAnimator` sync). Never imports `workbench`. |
| **Spatial Audio Module** | `modules/audio/` | `abi`, `math`, `phx_audio`, `audio` | PAL-backed 64-voice FOA/HRTF spatial world, 4× modal material impact banks, Vulkan GPU / CPU FDTD room IR baking. Never imports `workbench`. |
| **Standalone Player** | `runtime/player/` | Standalone libraries, engine modules, `abi`, `player` | No Workbench imports. CI checks the Linux Player shared library and the Win64 Player object for editor symbols. |
| **Malphas Workbench** | `runtime/workbench/` | Standalone libraries, engine modules, `abi`, `workbench` | Editor entry point and project adapter. Neither the Player nor the engine modules may import Workbench. |

Static import layering, freestanding rules, file-size caps, and clean nomenclature are audited automatically by [`scripts/check_hygiene.py`](../scripts/check_hygiene.py), [`scripts/verify_abi.py`](../scripts/verify_abi.py), and [`scripts/check_standalone_packages.py`](../scripts/check_standalone_packages.py).

---

## 2. Cross-platform PAL and binary ABI

### 2.1. Freestanding Core Contract & Typed ABI Layouts
[malphas_abi.h](../pal/malphas_abi.h) defines the host contract. [host.mojo](../runtime/abi/host.mojo) mirrors it in Mojo. The desktop host dynamically loads the selected core. Android links the Player object into the native library.

The Player stores the owning world pointer in the host frame state. Initialization requires an empty slot. A null reload uses the same rule. Reloading the current pointer preserves its storage and points its scene hooks at the new image, because the host then unmaps the old one, while replacing a different live pointer fails before registration or allocation. Shutdown clears the slot.

1. **Core entry points.** `malphas_init`, `malphas_tick`, `malphas_reload` and `malphas_shutdown` use the C ABI with at most four scalar integer or pointer arguments. The same argument limit applies to host callbacks. Use the return type declared by each typedef. In particular, `MalphasAllocPagesFn` returns a pointer, and the skin slot count and audio push callbacks return `uint32_t`. The SDK has separate exported signatures, including floating-point parameters such as the time delta passed to `mphys_step`.
2. **Portable declarations.** [verify_abi.py](../scripts/verify_abi.py) scans headers in `pal/` and `sdk/include/` for `long`, `bool`, `_Bool` and `wchar_t`. It checks the argument count and C ABI annotation on exports in both core entry files. Keep fixed-width integers at the boundary and check structure size and field offsets on both sides.
3. **Linkage.** [build_core.py](../scripts/build_core.py) inspects undefined symbols with `llvm-nm` or `nm` against its prefix list and weak runtime exceptions. The Linux Player additionally checks the final ELF for library search paths and unexpected dependencies. That final dependency check has a narrower scope than the symbol check.
4. **Verified ABI Struct Sizes (`pal/malphas_abi.h` <-> `runtime/abi/host.mojo`):**
   - `MalphasHostTable` (64 B, aligned to 64) stores `abi_version`, `platform_id`, the five callbacks (`alloc_pages`, `free_pages`, `dispatch_jobs`, `register_schema`, `log_msg`), then `vk_caps` and `frame_state` on 64-bit targets.
   - `MalphasHostIoTable` (32 B) contains file callbacks followed by `audio_table_ptr` at byte 16 and `render_table_ptr` at byte 24 on 64-bit targets. The latter is zero until a renderer is available. `MalphasHostRenderTable` (64 B) supplies skin descriptors, palette and morph callbacks, and the skin generation.
   - `MalphasAudioTable` / `MalphasAudioTelemetry` / `MalphasFdtdBakeDesc`: `64 B` each (`alignas(8)`, pointed to by `io_table->audio_table_ptr`: bridges `modules/audio/` to `deps/phoenix` wait-free 64B-aligned SPSC PipeWire/ALSA/WASAPI hardware audio & Vulkan 1.1+ SPIR-V compute 2D/3D FDTD IR baking with strict `<= 4` scalar args)
   - `MalphasFrameState`: `192 B` (`alignas(64)`, zero `reserved` bit-packing):
     - `0..95`: `frame_index`, `dt_seconds`, `time_seconds`, `fb_width`, `fb_height`, `dpi_scale`, `input_count`, `mouse_x`, `mouse_y`, `request_idle_wait`, `ui_primitive_count`, `active_entity_count`, `sirius_guiding_enabled` (`@52`), `ray_tier`, `frame_flags`, `world_state_ptr` (`@64`), `input_events_ptr`, `ui_primitives_ptr`, `light_guides_ptr`
     - `96..191`: `upload_ring_ptr`, `camera_gpu_ptr`, `io_table_ptr`, `ui_atlas_rgba_ptr`, `upload_ring_capacity`, `dirty_packet_count`, `ui_primitive_capacity`, `selected_entity_id`, `vp_x`, `vp_y`, `vp_w`, `vp_h`, `cursor_shape`, `key_modifiers`, `pick_drain_frames`, `ui_atlas_dirty`, `ai_bridge_ptr`, `gpu_telemetry_ptr`
   - `MalphasGpuTelemetry`: `128 B` (`alignas(64)`, pointed to by `frame_state->gpu_telemetry_ptr`: live Vulkan 1.3 per-pass timestamps, TLSF VRAM allocated/capacity/blocks, Hi-Z culled/drawn counts, RT BLAS/TLAS counts, and `GPU_SWARM` count)
   - `MalphasAiBridgeTable` / `MalphasAiStatus`: `64 B` each (`alignas(8)`, NULL in standalone Player; connects Editor to non-blocking PAL AI worker + local Unix-domain IPC server)
   - `MalphasVkCaps`: `64 B` (`alignas(64)`, probes `hw_ray_query`, `subgroup_size`, `unified_memory`, `vram_bytes`, `ReBAR` / `VK_QUEUE_TRANSFER_BIT` flags, `max_gpu_instances`)
   - `MalphasUIPrimitive`: `64 B` (`alignas(64)`)
   - `MalphasLightGuideCell`: `32 B` (`alignas(32)`)
   - `MalphasComponentSchema`: `32 B` (binary-identical to standalone `ecs.types.PlanarSchemaInfo`)
   - `MalphasInputEvent` (16 B) aliases `StolasInputEvent`. [malphas_abi.h](../pal/malphas_abi.h) forwards the event, key, modifier and cursor constants. [pal_keys.h](../pal/pal_keys.h) maps the evdev conversion helpers.

### 2.2. Native windows, idle waits and platform checks
- **Linux.** [pal_posix.c](../pal/pal_posix.c) selects Wayland when requested by the environment and falls back to XCB. `MALPHAS_BACKEND=xcb` selects XCB explicitly. The event loop coordinates window input, core reload notifications and assistant wakeups. A core idle request lets the host wait when no pending work needs another frame.
- **Windows.** [pal_win32.c](../pal/pal_win32.c) handles input, window sizing, the Win32 Vulkan surface and dynamic core loading. The Windows CI job builds the native host and C tests. A successful host build alone leaves the packaged Player and visible interaction untested.
- **macOS.** [pal_macos_win.c](../pal/pal_macos_win.c) delegates window handling to Stolas and uses a Metal surface for Vulkan. No CI job builds or tests it. The host core builder emits `.dylib` on Darwin, while the repository launch tasks in `pixi.toml` use Linux `.so` paths.
- **Android.** [pal_android.c](../pal/pal_android.c) manages creation, input, resize, window loss, stepping and destruction. The [Android guide](ANDROID.md) has a minimal activity. [build_android_pal.py](../scripts/build_android_pal.py) targets ARM64 with the NDK. The [lifecycle test](../tests/test_android_lifecycle.c), shader ordering check and cross-link are separate from running the result on a device.
- **Picking.** The host keeps rendering while `pick_drain_frames` is nonzero so in-flight selection readbacks can finish before an idle wait. Check this counter together with `request_idle_wait` when debugging a delayed selection.

### 2.3. Job dispatch, reload and target builds
- **Job dispatch.** [pal_jobs.h](../pal/pal_jobs.h) adapts the [Stolas pool](https://github.com/calinrus-dev/stolas/blob/51a71f6c27ad04fb959c555c90df2232e1bee98b/pal/stolas_jobs.c) to Malphas. The adapter caps the total at 16 threads including the caller. On POSIX it checks `MALPHAS_MAX_THREADS`, falls back to `STOLAS_MAX_THREADS` when unset or empty, and otherwise derives a default from online CPUs. The [Win32 host](../pal/pal_win32.c) uses its own serial dispatch loop.
- **Core builds and reload.** [build_core.py](../scripts/build_core.py) selects the target and entry file.
  - The Linux Player links a freestanding object through the C linker. Both the Player and its POSIX host are checked for build-time library paths and unexpected runtime dependencies. The extracted launcher runs `--check-player` without rendering.
  - On Linux, `inotify` signals core changes. The host stages a separate library and calls `malphas_reload` before swapping the active module. Project systems use a separate loader and generation counter.
  - **Windows x86-64.** The build rewrites the emitted LLVM IR for `x86_64-pc-windows-msvc`, compiles the core and `deps/stolas/pal/stolas_kgen_shim.c` with Clang and links the four exported entry points into `malphas_core.dll`.
  - **Android ARM64.** The core builder emits `malphas_core_android.o` for the Android target. The NDK step links the object and PAL into `libmalphas_android_pal.so`. See the [Android checks](../bench/ANDROID.md) for the scope of device measurements.

---

## 3. Planar ECS (`packages/ecs/`, `malphas_ecs`)

`malphas_ecs` separates the **cold control plane** (compile-time reflection registration, edge-cached O(1) archetype graph, schema migration, DAG scheduling) from the **hot SIMD data plane** (64B-aligned True Per-Field SoA columns, fixed `W = 8` vector tiles, Hot/Cold sibling chunk splitting, contiguous chunk pointer arrays). It imports **only** `std.*`, `math.*`, and `ecs.*` — zero coupling to `abi`, `pal`, `rhi`, `sirius`, `ui`, `vfs`, or `editor`.

### 3.1. True Per-Field SoA (`STORAGE_TABLE_PLANAR_SOA`) & Compile-Time `PlanarSchema[T]`
- **`PlanarSchema[T]` (`packages/ecs/planar_meta.mojo`, `packages/ecs/planar_typed.mojo`):** Uses Mojo `comptime` reflection (`std.reflection.reflect`) to recursively flatten arbitrary user structs into typed leaf scalar columns (`Float32`, `Float64`, `Int32`, `UInt32`, `Int64`, `UInt64`, `Int16`, `UInt16`, `Int8`, `UInt8`, `Bool`), emitting:
  - Deterministic compile-time FNV-1a 64-bit `schema_hash_of[T]()` (`PlanarSchemaInfo` `32 B` matching `MalphasComponentSchema`).
  - Dotted nested `FieldDesc` reflection metadata (`pos.x`, `FIELD_FLAG_PLANAR_SOA`, `FIELD_FLAG_UI_SLIDER/COLOR/ANGLE/READONLY/VEC3_GROUP/CHECKBOX`) + `CompNameEntry` (`256 * 32 B`) for zero-boilerplate Workbench Property Inspector introspection.
  - `GpuPlanarLayoutDesc` stores leaf offsets in 64-byte blocks. Each column occupies `align_up_64(entity_cap * leaf_size)` bytes.
- **Stored types:** components and resources are copied as bytes, so their copy and destructor must be trivial (zero-size tags excepted). A type that owns memory, such as a `String`, a `List` or an `Array[String, 4]` field, fails to compile.
- **Automatic Per-Field SoA (`STORAGE_TABLE_PLANAR_SOA = 5`) & `PlanarView[T]`:**
  - `ecs_register_typed[T]` automatically routes hot scalar POD structs (`LEAF_COUNT <= 16`) into **True Per-Field SoA** columns (`CompPlanarLayout` side-table inside `POOL_ARCHETYPES_BYTES`, preserving `Archetype == 512 B` and `SlabHeader == 128 B`).
  - `ecs_arch_planar_view[T](arch, slab_addr, comp_id) -> PlanarView[T]` returns 64B-aligned per-leaf column pointers (`col_f32/u32/i32`, `load_f32_tile`, `store_f32_tile`, `load_tile`, `store_tile`) with layout bit-identical to `GpuPlanarLayoutDesc`.
  - The slab views `planar[T]()` and `mut_planar[T]()` check the tile index of `load_tile`, `store_tile` and their `_idx` forms: outside the view a load returns zeros and a store does nothing. The `unsafe_` forms skip the check. `PlanarView[T]` does not check.
- **Six Storage Backends + `CompMask256` (`MAX_COMPONENTS = 256`):**
  1. `STORAGE_PLANAR_SOA`: Built-in 64B-aligned `W = 8` SIMD core columns (`Transform`, `Velocity`, `WorldTransform`, `Render`, `Data`).
  2. `STORAGE_TABLE_PLANAR_SOA`: User-defined True Per-Field SoA structs with `W = 8` SIMD leaf columns.
  3. `STORAGE_TABLE_BLOB`: Hot inline dynamic columns stored inside the primary archetype chunk.
  4. `STORAGE_TABLE_COLD`: Cold dynamic columns tagged with `Cold[T]` in a lazily allocated **sibling cold chunk** (`cold_slab_ptr`) so hot sweeps touch zero cold cache lines.
  5. `STORAGE_SPARSE_SET`: Non-fragmenting paged `SparsePool` (`64 B` header) for O(1) insert/remove/get/dense-iteration with zero archetype fragmentation.
  6. `STORAGE_TAG_ZERO`: Zero-byte marker tags (`COMP_PREFAB`, `COMP_DISABLED`, user tags).

### 3.2. Compile-Time `AccessSpec` Auto-DAG (`packages/ecs/access.mojo`)
- Typed system/query access tokens (`Read[T]`, `Mut[T]`, `With[T]`, `Without[T]`, `CoreTransform..CoreData`) validate aliasing **at compile time** via `assert_disjoint_access[*Ts]` — rejecting `Mut+Read`, `Mut+Mut`, and `With+Without` conflicts before codegen.
- `ecs_schedule_add_typed[*Ts]` and `ecs_make_query_typed[*Ts]` derive exact read/write/filter `CompMask256` masks automatically, feeding `schedule_build` conflict-free parallel DAG waves submitted through the host job dispatcher.

### 3.3. Fixed-Tile Chunks (`8 -> 64 -> 512`), Unfragmented `(IsA, Prefab)` & M:N Relations
- **Fixed-Tile Chunks (`8 -> 64 -> 512`):** Every chunk holds `1`, `8`, or `64` `W = 8` SIMD tiles so one `UInt64` bitmask always covers the entire chunk. Lightweight chunks (`<= 16 KiB`) carve from `64 KiB` `SlabArena` super-blocks; complex 20–30 component chunks allocate exact 64B-aligned PAL pages directly (zero `16 KiB` collapse cliff, zero leaks). Contiguous per-archetype `slab_ptrs` arrays eliminate linked-list walks and the `4096`-slab cap.
- **Unfragmented Lazy Prefabs (`(IsA, Prefab)`, `packages/ecs/world_prefab.mojo`):** `ecs_instantiate_prefab` strips `COMP_PREFAB` and `STORAGE_TABLE_COLD`, spawns instances into a single dense unfragmented archetype, and links `(inst, REL_ISA, prefab)` (`REL_FLAG_EXCLUSIVE | REL_FLAG_ON_DELETE_REMOVE`). `ecs_get_inherited[T]` resolves instance overrides first, then walks the O(1) `REL_ISA` chain (copy-on-write via `ecs_set_typed[T]`).
- **Bidirectional M:N `RelationStore`:** Up to `32` relation types backed by `48 B` `RelationEdge` pools with intrusive source/target chains, `REL_FLAG_EXCLUSIVE`, `REL_FLAG_ON_DELETE_REMOVE`, and `REL_FLAG_ON_DELETE_CASCADE` — zero archetype fragmentation.

### 3.4. `uniform_epoch` O(1), 4-Channel Dirty Masks, Depth-Wave Hierarchy, SpatialGrid & BoneStreamArena
- **`uniform_epoch` O(1) + 4-Channel Dirty Masks:** `SlabHeader` stamps whole-chunk sweeps in `8 B` O(1) (`max(uniform_epoch, tile_epoch[t])` preserves per-tile `0.5 B/entity` granularity). Four `UInt64` tile bitmasks (`ch0_xform`, `ch1_kinematics`, `ch2_render`, `ch3_editor`) wake only affected consumers.
- **`Changed[T]`:** reading a query with `Changed[T]` advances the world epoch, so a write that follows the read in the same frame gets a newer stamp. The read needs a mutable `World`. The first read in a world sees every row. After that read, `propagate_hierarchy` stamps the tiles whose world position moved. Before the 32-bit epoch wraps, a `Changed` read restarts it and every query sees all rows once. Epochs held outside a `Query` (`world.epoch()`, `SystemCtx.last_epoch`, readers over `world.raw()`) are not adjusted and do not enable propagation stamps. Tags have no column to stamp, so `Changed[Tag]` does not compile.
- **Changing the world inside a loop:** rows, tiles, slabs and their spans borrow the storage of the world. Using one after a call that takes a mutable `World` does not compile, inside the loop or after it: `use of invalidated interior reference`, with a note at the call. The compiler does not know which calls move rows, so `spawn`, `set` and `commands` end a view as `despawn` and `load_snapshot` do. Take `Commands`, `EventWriter` and `ResMut` before the loop, use them inside it, write values with `row.set` and flush after it. `get`, `is_alive` and other loops, nested ones too, leave views valid. `StorageOrigin[origin_of(world)]` names the borrow in a declared type. A view cast to `MutAnyOrigin` loses it, and code that reaches the world by address, such as an observer, never had it. For that code, while a loop over `iter`, `slabs` or `tiles` is alive, `despawn`, `insert` of a new component and `remove` return false, `load_snapshot` raises `EcsError.world_in_use`, and `flush_commands` leaves its commands for later.
- **Self-Healing 32-Level Depth-Wave Hierarchy:** `(ChildOf, parent)` never splits archetypes. `depth_clean[d]` recomputes contiguous sibling runs in `HierarchyNode.flags` after structural churn so subsequent frames recover full `W = 8` SIMD propagation. In the typed API, `ChildOf` as a relation type names this hierarchy: `add_relation[ChildOf]` is `reparent`, and it refuses cascade policies and payloads.
- **Rotation and scale:** by default an entity turns only about the Y axis (`yaw`), and a child takes only the position of its parent. `ecs_set_rotation` gives an entity a quaternion (`LocalRotation`) and a `WorldBasis`, and `ecs_add_basis` gives only the second. `ecs_propagate_waves` fills `WorldBasis` with the three axes of the entity in the world, scale included, and the planner copies them into its instance. A child takes the rotation and the scale of its parent when both have a basis, or the rotation alone if it was added with `keep_scale`. `ecs_turn_children` lets a whole tree turn with its root from where it stands. `ecs_frame` gives the position, rotation and axes of an entity in the world without waiting for a propagation, and `ecs_place_entity` moves it there with its tree. A spot or directional light aims with its entity. A parent with a different scale on each axis can shear a turned child. A world without these components runs the same code as before and gives the same packets.
- **Packed 32B `Aabb32` `SpatialGrid` (`packages/physics/spatial.mojo`):** Tile-dirty incremental spatial broadphase (15% Fat-AABB hysteresis, static bodies incur `0` update cycles) storing 2 packed `32 B` `Aabb32` entries per 64B cache line with 8-wide SIMD AABB and sphere overlap queries.
- **SoA `BoneStreamArena` (`packages/animation/rig_pool.mojo`):** Contiguous 64B-aligned `AnimRigPool` skeleton streams with 8-wide SIMD frustum culling (`anim_cull_rigs_frustum_simd`) and batched shortest-path quaternion NLERP skinning (`anim_evaluate_visible_rigs_simd`) — never entity-per-bone.
- **Binary Snapshots (`"MALPSNAP"`) & `ecs_world_reset`:** Two-pass validated binary serialization covering planar SoA columns, `STORAGE_TABLE_PLANAR_SOA` leaves, hot blobs, cold sibling blobs, `SparsePool`s, and M:N `RelationStore`. `SNAP_FLAG_EXACT_HANDLES` preserves exact `(index, generation)` handles and free-list state across `ecs_world_reset` for lossless Undo/Redo and Play-in-Editor. A snapshot that uses component ids of 64 or more ends with a schema section (`SNAP_FLAG_HAS_SCHEMAS`): id, schema hash, storage and planar layout of each one. The load finds the components by hash, registers those that the world lacks and refuses the file if a saved id belongs to another component. Files without the section keep their ids.

### 3.5. GPU-resident simulation (`GPU_SWARM`)

> **Opt-in path.** `--swarm N` enables GPU-resident simulation through [vk_swarm.c](../pal/vk_swarm.c) and [gpu_swarm.slang](../shaders/gpu_swarm.slang). The [GPU results](../bench/GPU_RESULTS.md) record the tested GPU, swarm sizes, memory use, pass counts and pick result. Swarm state memory is one part of the frame’s total VRAM use.

- [vk_swarm.c](../pal/vk_swarm.c) allocates separate position, velocity and metadata buffers. [gpu_swarm.slang](../shaders/gpu_swarm.slang) writes the instance transforms and metadata consumed by culling.
- [vk_bootstrap.c](../pal/vk_bootstrap.c) reports UMA, ReBAR and dedicated transfer capability. [vk_device.c](../pal/vk_device.c) prefers coherent, host-visible device-local memory for the upload ring and falls back to coherent host-visible memory. The transfer capability flag alone does not establish asynchronous DMA.
- The high bit of the visibility ID distinguishes a swarm slot from a CPU entity. Check the [swarm protocol](../bench/README.md#swarm-and-visibility) before interpreting a pick or comparing the pass cost.

### 3.6. GPU particles

[vk_particles.c](../pal/vk_particles.c) and [particles_vfx.slang](../shaders/particles_vfx.slang) run bursts of additive billboards. One compute pass emits, applies gravity and drag, bounces the particles and lists the live ones for an indirect draw after the forward alpha pass, before TAA. The first burst allocates a ring of 131,072 particles, 8.5 MiB. A frame without live particles records no pass.

- A project system calls `host_emit_particles` ([host.mojo](../runtime/abi/host.mojo)) with the address in `RESOURCE_HOST_SWARM_HASH` and a `ParticleEmitter`. The host finds `MalphasParticleTable` at `particle_table_offset` bytes from `MalphasSwarmTable`. It takes 32 bursts per frame.
- Every particle bounces on the `floor_y` plane of its emitter. Particles collide with the rest of the scene only where the SDF clipmap exists: without ray tracing, or with `MALPHAS_FORCE_SDF_CLIPMAP=1`.
- Particles write no motion vectors, so TAA can blur the fast ones. There is no sorting, so there is no smoke or other opaque particle.
- `--particles N` fires one burst above the origin, and `MALPHAS_GPU_TELEMETRY=1` prints the live count at exit. [test_particles.py](../tests/test_particles.py) renders that burst in a dark scene and checks that it is visible and spreads.

---

## 4. Pack & Scene Archive (`packages/vfs/`, `malphas_vfs`)

Zero-dependency freestanding binary asset & scene layer communicating exclusively through caller-provided `VfsAllocFn`/`VfsFreeFn`/`VfsReadFn`/`VfsWriteFn` pointers (binary-compatible with `MalphasHostTable` and `MalphasHostIoTable`):

- **`.mpak` Binary Archive & Non-Blocking Streaming (`packages/vfs/archive.mojo`, `pal/pal_stream.c`, `pal/vk_mesh.c`, `pal/vk_tex.c`):** `64 B` `MpakHeader` (`MPAK_MAGIC`) + FNV-1a-sorted `32 B` `MpakTocEntry` table + TOC checksum (up to `2 GiB` per `.mpak`), O(log N) binary lookup, zero-copy bounds-checked `MpakSlice`, strict rejection of corrupt archives, `MINST001` (`instances.minst`, `32 B` header + `64 B` `MinstRecord64[]`) true glTF instanced scene seeding (`malphas_vk_mesh_seed_pak_instances`), optional `materials_flags.bin` (`ALPHA_MASK`, `alphaCutoff`, `DOUBLE_SIDED`), native KTX2 (`KHR_texture_basisu` + BC7 Mode 6 / `ASTC_4x4`) + `MTEX0001` texture parsing/upload, zstd shipping compression (`showcase.mpak.zst`), and non-blocking async streaming via Linux kernel `io_uring` direct syscalls (with POSIX fallback) and Win32 `FILE_FLAG_OVERLAPPED` (`0` leaks across 50 load/unload cycles).
- **Mesh proxies.** MMSH flags select a radius-0.5 sphere (bit 2) or a light-admitting skylight (bit 3). Scatter copies these bits from mesh bounds to instance metadata for the SDF, TLAS and Sirius guide. Ordinary imports use the full ray mask regardless of mesh order or count. Without ray queries, a mesh whose triangles do not cover its box gets a distance volume when its pack loads ([vk_mesh_volume.h](../pal/vk_mesh_volume.h)): one byte per cell of 0.125 m or more, 96³ cells and 64 MiB at most in all. The SDF clipmap and the World Cache rays read it. The box stays for full boxes, for meshes that would need cells above 0.5 m and for instances stretched to twice their size along one axis. Only the showcase bake supplies its named overrides. Regenerate older showcase packs with `pixi run bake-showcase` to opt in.
- **Albedo factor.** The glTF baker applies the linear RGB factor when producing native MTEX albedo, including the procedural textures of the showcase. An omitted [glTF base color factor](https://github.com/KhronosGroup/glTF/blob/main/specification/2.0/schema/material.pbrMetallicRoughness.schema.json) defaults to white. KTX2 carries the source texels. The loader sets `MALPHAS_MAT_FLAG_RAW_ALBEDO` for raw color so opaque, translucent, reflected and indirect samples multiply by the material factor exactly once. Alpha is separate. Existing packs need no conversion. Rebuild older imports that used the previous implicit gray factor.
- **Alpha masks.** Raster visibility and hardware rays for shadows, AO, Sirius GI, reflections and volumetrics keep a sample when `base alpha × texture alpha >= cutoff`. The two material values are UNORM8 in `materials_flags.bin`. Coverage samples mip zero or uses texture alpha 1 when no albedo texture is available. The raster and ray tests share the same rule, though different sample locations can still produce different edges. SDF and software GI skip surfaces with provably empty coverage, including all-zero RGBA8 alpha at mip zero. Mixed and compressed textures keep the full proxy unless the base factor alone rules out visibility. Hardware rays reject BLEND hits with zero coverage and treat nonzero coverage as solid. Rebuild Bistro and Sponza scene packs to pick up non-unit mask factors.
- **Forward transparency.** The general glTF importer ignores alpha for OPAQUE. BLEND uses straight alpha from the base factor and texel, including both endpoints. The separate scalar `KHR_materials_transmission` factor occupies bits 24–31 of the material flags when bit 6 is set. Only these materials request a scene copy for approximate screen-space refraction. Rebuild older glass packs to carry this distinction. Transmission maps, sorted intersections and colored transparent shadows remain unsupported. Blended and transmissive surfaces are shaded as dielectrics with the sun, the sky or IBL and emission. They take the sun shadow and the bounced light of the opaque surface behind ([half_res_lighting.slang](../shaders/half_res_lighting.slang)), which is exact for a decal. Metallic, clearcoat, normal maps and point and spot lights do not apply to them.
- **Generational `AssetRegistry` (`packages/vfs/handles.mojo`):** `8 B` `AssetHandle(index, generation, kind, flags)` + `64 B` `AssetSlot` with open-addressed hash lookup, tombstone reuse, automatic rehash, reference counting, ABA stale-handle rejection, and `ASSET_FLAG_RELOADED` hot-reload signaling.
- **`.mscene` Binary Scene Format (`packages/vfs/scene_fmt.mojo`):** `96 B` `MsceneHeader` (`"MSCENE01"`, the `40 B` `MsceneCamera`, FNV-1a body checksum, `sirius_flags`, `env_flags`), `48 B` `MsceneSchemaEntry[]` table, optional prefab override section, and opaque ECS binary snapshot payload. `MSCENE_FLAG_PREFAB_OVERRIDES` marks the section: a `16 B` header (`"MSCNOVR1"`, record count, data bytes), `48 B` records and their paths and payloads, padded to `16 B`. Records apply in table order. The body checksum covers the section, and files without the flag keep their previous bytes.

---

## 5. Vulkan 1.3+ RHI & Slang Pipeline (`pal/vk_*`, `modules/renderer/`, `shaders/`)

- The Linux benchmark pairs GPU readback for frame N−2 with the interval between starts N−2 and N−1. A retry preserves the first start. The wall interval includes stalls. The GPU total sums timestamped passes and excludes presentation.
- **Offscreen rendering.** [vk_renderer.c](../pal/vk_renderer.c) implements `malphas_vk_renderer_create_headless`. `--headless-render --width W --height H` uses offscreen targets without a display swapchain. [pal_bench.c](../pal/pal_bench.c) handles camera and light overrides and benchmark statistics. The [C tests](../tests/test_vk_alloc.c) check argument handling and statistics on CPU inputs.
- **Shading and motion.** [vk_post.c](../pal/vk_post.c) and [vk_specular.c](../pal/vk_specular.c) prepare motion vectors, a half-resolution G-buffer, sun shadows, ambient occlusion and specular reflections. The ray-query path and the screen-space fallback have different coverage. [The opaque resolve](../shaders/visibility_resolve.slang) writes linear HDR before [tone mapping](../shaders/tonemap_post.slang) and UI composition.
- **Camera and lights.** Each [camera buffer](../pal/vk_internal.h) holds a 96-byte camera, a 32-byte environment and up to 1,024 packed 64-byte lights. [ECS sync](../modules/scene/scene_components.mojo) has a separate limit of 256 because the host camera pointer carries no capacity.
  - The Player seeds a spot light and a global sun. The first 256 enabled lights in entity order reach the camera buffer. The opaque pass uses `visibility_resolve_rt.frag.spv` only with a complete, nonempty TLAS, an enabled shadow caster and environment permission. Other frames use the ray-free resolve. The first six eligible lights per pixel get binary shadows, excluding swarm receivers. See [local shadow checks](../bench/LIGHTS.md). The sun shadow pass and the Sirius emissive triangle table are independent.
  - The general glTF baker writes referenced static `KHR_lights_punctual` nodes in scene traversal order as `lights.bin` (kind 10, little-endian `GpuLight64` records). The renderer owns the records until the next pack load. Each frame they replace the mapped light list before benchmark overrides. They do not create editable ECS entities. An explicit `--sun` keeps the additional sun, otherwise the pack suppresses it. Packs without this chunk keep existing scene lighting.
  - `SceneEnvironment.sun_intensity` is a relative scale. Scene sync writes both intensities with `ENV_FLAG_AMBIENT`. A missing environment defaults to 1. A zero-filled or exposure-only header also retains that default. An explicit zero removes new solar contributions from opaque and translucent surfaces, Sirius GI, reflections, procedural sun discs and halos, fog and volumetric scattering. Positive scales below 0.001 remain valid. Sky gradients, image-based lighting, ambient light, emissive materials and local lights remain active. `ambient_intensity` scales only the fallback sky diffuse, the environment specular and the clearcoat environment term, so where Sirius GI covers an opaque surface it has little effect. Temporal history and cached radiance can persist after a change. The shadow pass still computes visibility.
  - `SceneEnvironment.sun_azimuth_deg` and `sun_elevation_deg` point toward the sun: azimuth from +Z to +X, elevation from the horizon. They use two words of the camera block. `--sun` has priority over them. Without an environment the sun stands at -55.56° and 31.49°, which are also the angles of a new environment.
- **Android SPIR-V:** `scripts/android_spirv.py` resolves acyclic forward pointer declarations offline. The module retains its IDs, memory layout and function bodies. Sirius converts the guide cell address through a 64-bit integer before interpreting it as four-cell buckets. The device requests the arithmetic and rasterization features used by the shaders and skips SDF volumetrics if `shaderInt8` is unavailable.
- **Descriptor layout.** [vk_pipelines.c](../pal/vk_pipelines.c) builds descriptor set 0. Bindings 0 and 1 hold the visibility image and UI atlas. The [global capacities](../pal/vk_graph.h) for bindings 2, 3 and 4 are 4,096 sampled images, 16 samplers and 64 storage images. Only ray-enabled layouts include the TLAS at binding 5. The [PBR asset pool](../pal/vk_tex.h) has its own limit of 2,048 textures.
- **Push constants.** [vk_internal.h](../pal/vk_internal.h) defines `FramePushConstants128GPU` and the separate 32-byte `UIPushGPU`. The last UI field, `backdrop_tex_slot`, indexes the sampled image array at binding 2.
- **Two render graph implementations.** [modules/renderer/graph.mojo](../modules/renderer/graph.mojo) builds the canonical 11-pass graph for the [standalone Mojo compiler](../packages/render_graph/graph.mojo), which allows 32 passes, 48 resources, 128 accesses and 128 barriers. [test_render_graph.mojo](../tests/test_render_graph.mojo) checks culling, cycles, barriers and aliasing. The native renderer builds its own plan in [vk_renderer.c](../pal/vk_renderer.c) and calls `malphas_rg_compile` in [vk_graph.c](../pal/vk_graph.c). [vk_graph.h](../pal/vk_graph.h) caps that plan at 32 passes, 64 resources, 256 accesses and 256 barriers. The [C fixture](../tests/test_vk_alloc.c) reduces transient allocation from 6 MiB to 4 MiB for one synthetic graph. Actual frame allocation depends on the active passes and lifetimes.
- **Scene mirror.** [planner.mojo](../modules/renderer/planner.mojo) packs `DirtyXformPacket` records of 80 bytes into the current upload buffer and reports `dirty_packet_count`. The host records the scatter dispatch. [scene_scatter.slang](../shaders/scene_scatter.slang) writes instance transforms and metadata, and emits dirty world bounds for Sirius invalidation.
- **Visibility Buffer, 2-Phase Hi-Z Indirect Culling & Entity ID Bit Partition (`shaders/visibility.slang`, `shaders/hiz_build.slang`, `shaders/cull_hiz.slang`):** 2-phase Hi-Z indirect culling submits `<= 2` CPU `vkCmdDrawIndexedIndirectCount` draws into a single `R32G32_UINT` (`x = entity_id`, `y = (prim_id & 0x3FFFFF) | ((material_id & 0x3FF) << 22)`) + `D32_SFLOAT` buffer with bindless `ALPHA_MASK` cutout (`alphaCutoff`), asynchronous cursor picking (`bda_pick_readback[0]`), and perspective-correct barycentric Cook-Torrance + Turquin multi-scattering GGX PBR + bindless `SampleGrad` + hardware `VK_KHR_ray_query` soft shadows (`pal/vk_rt.c`, automatic Tier-0 fallback):
  - `bit 31 = 1`: `GPU_SWARM` handle (opt-in Vulkan compute swarm)
  - `bit 30 = 1`: `EDITOR_GIZMO` overlay (unlit axis tint bypassing filmic tonemapping in `tonemap_post.slang`)
  - `bits 0..29`: `CPU_HOT` ECS entity index
- **Shader builds.** [build_shaders.py](../scripts/build_shaders.py) defines 54 SPIR-V targets, including the IBL prefilter, skinning, UI and ray-query variants. Follow `TARGETS` for each source, entry point, stage, output name and capability flag. The compiler requests SPIR-V 1.5 with scalar layout. If Slang cannot load its downstream optimizer, the script retries at `-O0` and runs external `spirv-opt -O` when available. It runs `spirv-val` only when found on the build path.
- **Post-processing.** [vk_taa_post.c](../pal/vk_taa_post.c) sizes the volumetric target to a quarter of the framebuffer width and height, rounded up. TAA runs at framebuffer resolution. The bloom chain uses five levels. The exposure stage supports automatic exposure and [fixed-exposure runs](../bench/README.md#ten-camera-scene-suite).
- **Exposure and sky.** [exposure.slang](../shaders/exposure.slang) measures the image and covers 70 % of the stops to its target, from 0.25 to 16 times, so a dim place is shown dimmer than a bright one. `exposure_ev100` shifts the result, and `--fixed-ev100` turns the measurement off. `eval_physical_sky` gives the background, the bounces, the reflections and the fog the same sky. Only the background and mirror reflections add the disc of the sun, which has its own shadow ray elsewhere.

---

## 6. Sirius GI (`packages/sirius/`, `shaders/sirius_guide.slang`)

Sirius GI uses radiance-cached path guiding. Compare [the Mojo implementation](../packages/sirius/) with [the Slang guide](../shaders/sirius_guide.slang) when changing key packing, bin weights or sampling.

### 6.1. Lossless Invertible 64-Bit Spatial Key & 2-Choice `fmix64` Hashing
- **Invertible Spatial Key (`64 bit`, `key == 0` reserved for empty):**
  - `bit 0`: `1` (occupied sentinel)
  - `bits 1..6`: 6-bit quantized surface normal (`nx | (ny << 3)`). The bins meet at the axes, so a normal within 11 degrees of an axis counts as the axis.
  - `bits 7..9`: 3-bit cascade index (`0..7`)
  - `bits 10..27`, `28..45`, `46..63`: signed 18-bit `iz`, `iy`, `ix` cell coordinates computed via true `floor()` (zero sign discontinuity across origin)
  - `unpack_spatial_guide_key` recovers exact `(ix, iy, iz, cascade)` on GPU so `cs_sirius_invalidate` can test cell bounds directly against `DirtyWorldAabb[]` with zero auxiliary coordinate storage.
- **2-Choice `fmix64` & Wave-Coalesced Lookup:** `sirius_hash_bucket_pair` maps keys to two `128 B` buckets (`4` x `32 B` `LightGuideCell` slots = 1 GPU L2 sector each) across a `2 MiB` (`65,536` cells) `DEVICE_LOCAL` table. `lookup_light_guide_cell` uses a bounded 4-peel subgroup-size-agnostic loop (`WaveReadLaneFirst` + `WaveActiveBallot` + `WaveIsFirstLane`) to coalesce identical-key memory transactions across the wave.

### 6.2. 32-Byte Unified Cell (`LightGuideCell`, `alignas(32)`) & 2-Stage GPU Update

| Byte Range | Type | Field & Invariant |
| :--- | :--- | :--- |
| `0..7` | `uint64_t` | `key`: lossless invertible `(ix \| iy \| iz \| cascade \| normal6) \| 1ULL` (`0ULL` = empty). |
| `8..9` | `uint16_t` | `sample_count`: accumulated sample count (guiding activates at `>= 16`; soft-decayed to `min(N, 4)` inside `DirtyWorldAabb[]`). |
| `10..11` | `uint16_t` | `frame_age`: last touched frame for 2-choice 4-way approximate LRU eviction. |
| `12..27` | `uint32_t[4]` (`uint8_t[16]`) | `bins_u8x16`: `4x4` world-space **Clarberg (2008) equal-area octahedral** weights ($J \equiv 4\pi$), clamped to `>= 1` (`total_sum` $\in [16, 4080]$). |
| `28..31` | `uint32_t` | `radiance_rgb9e5`: fused diffuse world-cache radiance estimate (1 read for World Cache + Light Guide). |

- **Guide ray coverage.** The last 12 bytes of the guide update push contain the seeded scene count at byte 116 and a device address at byte 120. Hardware rays use the TLAS. For software rays, a preorder BVH covers the immutable instance transforms of a loaded pack. A subtree miss jumps to its escape index. The index takes `32 × (2N − 1)` bytes for N instances. Software queries scan all initialized slots when no index is available, including dynamic scenes. A second index of the same layout keeps the instances whose box or sphere is their whole shape. ReSTIR, reflections and sun shadows follow their rays in it past the border of the SDF clipmap. Both paths exclude the optional swarm from anchor selection. Up to 256 instances get their own probes in a frame. In larger scenes that budget rotates, independently of the ray search.
- **2-Stage Lock-Free Update & Invalidation:**
  1. `cs_sirius_invalidate`: Unpacks `(ix, iy, iz, cascade)` for active cells, tests overlap against `DirtyWorldAabb[]` emitted by `scene_scatter.slang`, and soft-decays `sample_count = min(N, 4)` without wiping directional history.
  2. `cs_sirius_update`: Performs 2-choice LRU insertion/update as a running mean with step $\alpha = \max(4 / \max(N + 4, 32), 0.04)$, enforces the `>= 1` bin floor, and mirrors telemetry cells to `bda_guide_readback`. A probe claims its slot with a compare-and-swap on the count and age, so one probe writes each cell per frame and no cell mixes two. Six probes sit on the sides of each built-in shape. The others start from the screen, at the one of four pixels whose cell has the fewest samples. Half of them, and all that imported meshes leave free, move to where a path from there ends ([guide_placement.slang](../shaders/guide_placement.slang)).
- **ReSTIR PT, Spatiotemporal Denoiser & Tier 0 Global SDF Clipmap (`packages/sirius/restir.mojo`, `packages/sirius/sdf_clipmap.mojo`, `pal/vk_sirius.c`, `shaders/sdf_clipmap.slang`, `shaders/sirius_restir.slang`, `shaders/sirius_denoise.slang`):**
  - Half-res ping-pong `32 B` `SiriusReservoir` buffers run guided ReSTIR PT (`2` bounce candidates + temporal reuse clamped to `M <= 20`) over Tier 1 hardware `VK_KHR_ray_query` BVH or Tier 0 incremental `128^3` 3-cascade Global SDF Clipmap (`18 MiB` VRAM: a SNORM8 distance and the slot of the closest instance per voxel, rotating Z-slice updates). A march ends at a voxel, and the box or sphere that it names gives the exact point, normal and material ([sdf_surface.slang](../shaders/sdf_surface.slang)). The clipmap and the World Cache cascades follow the camera on a `2 m` grid, one axis per frame. Voxel slots wrap, so a move fills only the 16-voxel slab that it exposes.
  - The standalone [Mojo reference](../packages/sirius/restir.mojo) stores four `Float32` values in a 16-byte `DenoiseMomentState`. The [GPU denoiser](../shaders/sirius_denoise.slang) packs the moments into an 8-byte `uint2` per half-resolution pixel. [vk_sirius.c](../pal/vk_sirius.c) allocates two moment buffers and runs three filter passes at steps 1, 2 and 4.

- **Sampling checks.** [The Mojo furnace test](../tests/test_sirius_standalone.mojo) and [the C reference](../tests/test_abi_and_furnace.c) require relative bias below 0.001% for stratified sampling and 0.01% for the R2 sequence. These are CPU checks of the sampling distribution. Image error, temporal behavior and GPU cost require separate scene measurements.
- **Sampling contract.** Integer row sums give each equal-area bin density $p(\omega) = \frac{\text{bin}_{r,c}}{\text{total\_sum}} \cdot \frac{16}{4\pi}$. The defensive mixture uses $\alpha_{\text{BSDF}} = 0.25$ and detached `rr_throughput`. The shader specialization constants are `SPEC_HW_RAY_QUERY` (ID 0) and `SPEC_SIRIUS_GUIDING` (ID 1).

---

## 7. GPU-Agnostic SDF UI & Malphas Workbench (`deps/stolas/src/ui/`, `runtime/workbench/`)

- **External Standalone `stolas_ui` (`deps/stolas/src/ui/`, 0 deps):**
  - Emits `64 B` instanced `UIPrimitive` records (`UI_KIND_RECT_SDF = 0`, `UI_KIND_GLYPH_MTSDF = 1`, `UI_KIND_VIEWPORT_HOLE = 2`, `UI_KIND_LINE_SDF = 3`, `UI_KIND_IMAGE_TEX = 4`, flags: `UI_FLAG_CLIP_ACTIVE = 1`, `UI_FLAG_BACKDROP_BLUR = 4`, `UI_FLAG_HOVER_REVEAL = 8`) rendered in a single instanced draw call (vertex stage in `deps/stolas/shaders/ui_sdf.slang`, fragment stage in `shaders/workbench_ui.slang`, capacity `16,384` primitives).
  - Supports both the offline-baked `1024x1024` (`16x16` cells of `64x64` px) compact R8 Euclidean SDF font & icon atlas (`deps/stolas/assets/ui_atlas.mui`, `MUIA0001`, `1.0 MiB` on disk, `FiraSans-Medium` proportional text + tabular digits + 58 uniform-stroke technical SDF icons including `ICON_BRAND`, loaded via `HostIoTable` and expanded in-place with `UiFontMetrics`) and the zero-dependency analytic `512x512` embedded fallback (`ui_build_embedded_sdf_atlas`), auto-uploaded by PAL to `g_ui_atlas` (`set 0, binding 1`) using packed `(h << 16) | w` dimensions whenever `frame.ui_atlas_dirty != 0`.
  - The [Stolas UI shader](https://github.com/calinrus-dev/stolas/blob/51a71f6c27ad04fb959c555c90df2232e1bee98b/shaders/ui_sdf.slang) samples the backdrop through `backdrop_tex_slot` for eligible translucent rectangles. The UI push constants also carry the pointer position for hover effects.
  - `UiTheme` supplies dark and light palettes. The color picker accepts `#RRGGBB` and HSV input.
  - Complete retained/immediate toolkit: flex Row/Col layout (`ui_begin_col/row`), 16-level `UiClipStack`, `UiScrollState`, `ui_splitter`, `ui_float_scrubber` (drag + Shift 0.1x precision + click numeric edit + Undo coalescing), `ui_vec3_row`, `ui_checkbox`, `ui_text_input`, `ui_color_picker`, `ui_segmented_3`, `ui_tree_row`, `ui_tab_bar`, `ui_context_menu_item`, `ui_line_2d`, and deferred Z-overlays.
- **Malphas Workbench (`runtime/workbench/`):**
  - **Resizable, Collapsible & Maximizable Dock (`runtime/workbench/docking.mojo`, `runtime/workbench/command_palette.mojo`):** Minimalist top-left Raven emblem File/App dropdown menu (zero text wordmark), draggable splitters for Scene Outliner, Inspector, AI Assistant side panel, and tabbed Console / Asset Browser drawer (`B` / `Ctrl+3`); panel collapse buttons (`Ctrl+1`, `Ctrl+2`, `Ctrl+I`), bilingual `Ctrl+K` Command Palette, fullscreen viewport maximize (`F11` / `Shift+Space`), and Keyboard Shortcuts overlay (`F1`).
  - **Data-Oriented Dual-Lens Scene Outliner (`runtime/workbench/scene_tree.mojo`):** Pre-order DFS traversal over `RelationStore` (`REL_CHILDOF`) paired with 1-click **Component / Archetype Filter Chips** (`All | Mesh | Light | Cam | Dyn`), component-aware entity iconography (`SceneLight`, `SceneCamera`, `SceneEnvironment`), scroll virtualization, search filter, GPU pick sync, visibility toggles, Quick-Create Primitive/Light/Camera popover (`CMD_SPAWN_PRIMITIVE`), and right-click Z-overlay context menu.
  - **Smart Functional `FieldDesc` Inspector (`runtime/workbench/inspector.mojo`):** Entity header with live archetype signature summary and 1-click Reset Position, collapsible component cards with technical SDF icons (`Transform`, `Velocity`, `WorldTransform`, `Render`, `SceneLight`, `PbrMaterial`, `SceneCamera`, `SceneEnvironment`) auto-generated from `ecs_get_comp_name` + `FieldDesc`, unified `+ Add / Toggle Component` popover (`CMD_ATTACH_SCENE_COMP` / `CMD_TOGGLE_*`), `#RRGGBB`/HSV color picker, and live Sirius GI & Planar ECS telemetry.
  - **Frosted-Glass Telemetry Pill, Live Profiler HUD & `EcsSchedule` DAG Visualizer (`runtime/workbench/profiler_overlay.mojo`):** Compact translucent Kawase frosted-glass telemetry pill (`ms | FPS | RT-1`) clicking open into a full Vulkan 1.3 GPU timestamp, TLSF VRAM, Hi-Z culling, Planar ECS, and live compiled `EcsSchedule` parallel DAG wave visualizer (`P`) backed by `MalphasGpuTelemetry` (`128 B`).
  - **VFS Asset Browser & Viewport Drag-and-Drop (`runtime/workbench/asset_browser.mojo`):** Inspects live `MPAK0001` archives via `HostIoTable` + `mpak_load_via_io`, renders recessed thumbnail wells with category filters (`All`, `Meshes`, `Orbs`, `Studio`), supports 1-click spawn and viewport drag-and-drop with live 3D wireframe placement ghost preview routed through bilingual `CMD_SPAWN`.
  - **3D / 2D / UI Viewport & Full 3D Gizmos (`runtime/workbench/gizmos.mojo`):** Perspective 3D navigation (Orbit, Pan, Dolly, `WASD+QE` Fly, `F` Focus), true Orthographic 2D mode (`2`/`3` switcher + world grid + ortho pan/zoom), UI `16:9` safe-canvas view, and mode-distinct Move (dual-axis planes), Rotate (3D depth-cued gimbal rings + snap), and Scale (per-axis + uniform cube) gizmos with `bit 31` (`GPU_SWARM`) / `bit 30` (`EDITOR_GIZMO`) pick decoding.
  - **Editor command routing.** [commands.mojo](../runtime/workbench/commands.mojo) dispatches 64-byte `EditorCommand` values. [ai_bridge.mojo](../runtime/workbench/ai_bridge.mojo) maps supported tool requests explicitly. Check the source, mode and history handling of each command. For example, [the palette](../runtime/workbench/command_palette.mojo) sets `pie_step_once` directly for a paused frame. Adding a palette action alone does not expose an agent tool.
  - **Session state and persistence.** [documents.mojo](../runtime/workbench/documents.mojo) resolves file actions. [recovery.mojo](../runtime/workbench/recovery.mojo) keeps one recovery copy beside each scene and provides close helpers. See [Workbench file handling](WORKBENCH.md#files-and-playback).
    - **Checkpoints.** [undo.mojo](../runtime/workbench/undo.mojo) keeps the eight-slot checkpoint bank separate from the 32-entry undo history. When armed, the command dispatcher captures the pre-agent checkpoint in slot 0 before an eligible mutation. Failed capture blocks that command. Checkpoints remain in memory.
    - **Workspace files.** [pal_ai_tools.c](../pal/pal_ai_tools.c) maintains a separate in-memory file history for workspace writes. Scene snapshots, editor checkpoints and workspace file history have different restore paths.
  - **On-demand viewport inspection.**
    - `spatial_view` (`runtime/workbench/ai_bridge.mojo`): CPU projection emitting normalized `[0,1]` viewport screen rects, NDC depth, frustum visibility, and a `24x12` z-buffered ASCII entity composition grid for text-only and multimodal agents alike. It lists up to 24 entities, those in view first, and sets `truncated` when it leaves any out.
    - `capture_viewport` requests a viewport or window capture from [the Linux host](../pal/pal_posix.c). [pal_ai.c](../pal/pal_ai.c) defaults to a maximum width of 640 pixels and clamps requests to 64–1,920. [malphas_ctl.py](../scripts/malphas_ctl.py) supports `screenshot --max-w` and converts PPM output to PNG.
  - **Assistant and IPC.** [ai_panel.mojo](../runtime/workbench/ai_panel.mojo) owns the assistant panel. [The control CLI](../scripts/malphas_ctl.py) uses the local socket selected by `--ipc` or `MALPHAS_AI_IPC`. See the [Workbench guide](WORKBENCH.md) for supported operations. Its Git checkpoints are distinct from the in-memory editor checkpoints.
  - **Player isolation.** The Player entry file does not import Workbench. The CI symbol scan checks the Linux Player shared library and the Win64 Player object. The Linux host separately skips assistant initialization in Player mode. These checks address different parts of the distribution.

## Rigid-Body Step (`packages/physics/`)

`physics_step(world, bank, dt)` advances bodies, contacts and joints together. The variant without `bank` is for worlds without joints. A step takes nothing from the heap and depends only on the state of the world, so the same calls give the same bits on one build.

Given the job dispatch of the host as last argument, a step splits its loops over up to 16 threads (`jobs.mojo`). The host starts one job per thread for the whole step. The first to arrive runs the step and the others help with each loop it opens, so a dispatch that runs its jobs one after another also works. No block of a loop writes what another reads, so the bits do not depend on the number of threads. Each thread takes numbers below 1e-38 as zero during the step and then gets its float mode back. Trees of joints that touch nothing are split too. Pairs, colors, the other joints, continuous collision and sleep stay on one thread, and so does a step with little work.

| Stage | File | What it does |
| --- | --- | --- |
| Bounds | `bounds.mojo` | Stretches each box over the motion of the step plus a contact margin. |
| Pairs | `broadphase.mojo` | Sorts bounds along the widest axis and sweeps them eight at a time. When the pair or contact buffer is full, pairs between moving bodies are dropped before pairs with fixed ones, and `stats.dropped_pairs` counts them. |
| Contacts | `narrowphase.mojo`, `box_contact.mojo`, `hull_contact.mojo`, `mesh_contact.mojo` | Up to four points per pair with a signed separation, so a contact exists before the bodies touch. Boxes that meet only along an edge or at a corner have none until they overlap by 0.1 % of their half extent. A body has up to four contacts with a mesh, one for each normal. |
| Warm start | `contact_cache.mojo` | Finds the patch of the pair in the last step and carries its impulses by feature id. |
| Substeps | `impacts.mojo`, `contact_solver.mojo`, `point_contact.mojo`, `joints.mojo` | Rounds of impacts, velocity, warm start, soft solve, position and relaxation, `solver_substeps` (8) for each 1/60 s, so a longer step takes more rounds of the same length. Bodies that hit bounce at the start of the substep in which they meet, and the blow travels on through contacts and joints without adding energy. Each sweep takes the mass, the arms and the inertia of an impulse from the same pose. Contacts are colored into tiles of eight and solved in their own axes, or in world axes if each has one point, as between balls; bodies past 23 contacts go to a serial group. |
| Free flight | `dynamics.mojo` | Bodies without contact or joint follow the closed-form solution of `v' = g - c v`, whatever the step length. |
| Continuous collision | `ccd.mojo` | A body that moved more than half its inner radius is swept against fixed bodies and planes, and against dynamic ones with `BODY_FLAG_CCD`. It stops at the first touch. Rotation is not swept: a body that turned into its obstacle is swept as the ball inside it. |
| Sleep | `islands.mojo` | An island of touching or joined bodies sleeps when all of them have been slow for `sleep_delay_sec`, by their velocity and by the distance they covered. With gravity, one of them also has to touch something fixed or be joined to it. Removing, moving or waking one body wakes the rest, and so does a change to a joint, its limits or motor, or a trigger flag. |

- Bodies held by a joint do not collide with each other.
- Hinges and sliders take limits and a motor (`physics_joint_set_limits`, `physics_joint_set_motor`), and ball joints a cone. Each adds a row to its joint only while it acts, so a limit holds as firmly as the joint.
- Joints that close no loop are solved together, from the leaves to the root and back (`joint_tree.mojo`), so a chain holds a load a thousand times as heavy as its links. The contacts of their bodies feel the whole tree (`tree_contact.mojo`). The joints of a loop, and those that hang from one, get one Gauss-Seidel sweep per pass and give a little under such a load.
- `physics_hull_build` wraps a cloud of points in a convex hull of up to 64 vertices, for loading time. `physics_spawn_hull` gives that shape to a body, which sits at the center of mass and along the principal axes of the hull. The hull belongs to the caller and has to outlive its bodies and the snapshots that hold them.
- `physics_mesh_build` puts a list of triangles in a tree while a scene loads, and `physics_spawn_mesh` gives it to a fixed or kinematic body. Bodies touch the side from which the corners of a triangle run counterclockwise. An edge inside the surface pushes only where the surface bends away from it by 5 degrees or more, so nothing trips over the triangles of a floor. The mesh belongs to the caller and has to outlive its bodies and the snapshots that hold them.
- Two bodies touch if each is in a layer of the other's mask (`physics_set_layers`). A new body is in layer 1 and touches all. Rays, sweeps, overlaps and the character take a mask of the layers they see.
- `physics_snapshot_save` copies what a step reads from the one before into a buffer of the caller, and `physics_snapshot_load` puts it back into a world of the same capacity. Stepping again gives the same bits.
- A joined body gets its contacts with fixed bodies for the whole way it can move in a step. If one still crosses something, all that are joined to it go back to the moment of the touch.
- An impulse carried over from the last substep fades when the bodies turned too far under it (`WARM_ERROR`), so it adds no energy. Known exceptions, all rare: joint chains of bodies of a few centimetres or less, and contacts above 1000 m/s.
- `types.mojo` holds the limits of a body: position and half extents up to 1e6 m, half extents from 0.1 mm, mass up to 1e12 kg and 1e6 m/s or rad/s at the start of a step. Spawning and joints reject values outside, `physics_set_position` ignores them.
- A step longer than 50 ms is cut to 50 ms. `physics_step_fixed` turns frame times into fixed steps and `physics_stepper_interp_pos` blends the last two positions.
- `ContactManifold` lists the points that pushed or overlap at the end of the step, in pair order, with the impulse of the whole step. `physics_contact_began` tells a new contact from a resting one.
- Contacts are soft: a load `F` on a contact of effective mass `m` rests `F / (m w^2)` deep, with `w = 2 pi CONTACT_HERTZ`, or twice that against a fixed body. The depth does not depend on the frame rate.

## Skeletal & Morph-Target Animation Data Flow

The baker uses glTF node weights when present and mesh defaults otherwise. Instances share a primitive only when their initial weights match. Flattening transforms position deltas without translation and applies the base normal's inverse transpose and normalization factor to normal deltas. The baker rejects more than eight targets per primitive or 16 animated meshes per scene. Split larger scenes before export.

Each joint channel stores one time and one four-float value per key. A three-component translation or scale has a zero fourth component. This layout carries neither an interpolation tag nor cubic tangents. The baker accepts dense linear channels only. The C and Mojo samplers normalize linearly blended rotation quaternions.

```text
.mpak (MSKIN001 skin/*.mskin + MANIM001 anim/0..15.manim + MMORP001 morph/*.mmorph)
   -> pal/vk_skin.c: loads skeletons, up to 16 clips (MalphasAnimClipDesc 40 B), up to 8 morph
        targets per mesh (pos + normal deltas), and rest vertices; exposes MalphasHostRenderTable
        via MalphasHostIoTable.render_table_ptr (skin_slot_count / skin_describe /
        skin_set_palette / skin_set_morph_weights)
   -> modules/anim_runtime/skin_runtime.mojo + modules/anim_runtime/skin_anim_graph.mojo: builds malphas_animation
        SkeletonAssets and per-slot AnimStateMachine graphs, syncs 64B Planar SoA ECS
        SceneAnimator entities, applies partial-body BoneMask / additive layers and analytic
        Two-Bone / LookAt IK, computes FK * inverse bind palettes and uploads them
   -> shaders/skinning.slang (SkinPush128: additive GPU morph targets + optional 4-bone LBS
        into GpuMeshAsset vertex buffers) -> Dynamic BLAS refit -> TLAS -> VisBuffer
```

- The core is the animation authority for every slot it submits; slots it never submits (or releases with a `NULL` palette) keep playing the baked clip inside the PAL, so tools without a Mojo core still animate.
- Both skinned+morphed and morph-only meshes flow through `shaders/skinning.slang` and automatically trigger Dynamic BLAS Refit for live RT shadows and reflections.
- `MalphasHostRenderTable.skin_generation` changes whenever skins reload; `skin_runtime_sync` compares it each frame without a C call and rebuilds against the new pointers.
- Player and Workbench sync ECS `SceneAnimator` entities every frame before `skin_runtime_tick` and report animated slots to the idle gate; Workbench Inspector & AI agents share `CMD_SET_ANIM` (`set_animation`) for playback, clip crossfade, morph weights, FSM triggers, partial-body layers, and IK targets.
