# Technical Architecture

This document describes Malphas Engine's standalone Mojo libraries and layer graph, the C11 platform layer (`pal/` + external [`deps/stolas`](https://github.com/calinrus-dev/stolas) and [`deps/phoenix`](https://github.com/calinrus-dev/phoenix)), **Planar ECS** (`packages/ecs/`), **Pack & Scene Archive** (`packages/vfs/`), **Action/Axis Input** (`packages/input/`), **SoA Physics** (`packages/physics/`), **Spatial Audio & FDTD Acoustics** (`modules/audio/`), the Vulkan 1.3 RHI (`modules/renderer/`), **Sirius GI** (`packages/sirius/`), the **GPU-Agnostic SDF UI** (`deps/stolas/src/ui/`), and **Malphas Workbench** (`runtime/workbench/`). Naming follows [`NAMING_GUIDE.md`](NAMING_GUIDE.md).

---

## 1. Standalone Packages, Multi-Language SDK & Unidirectional Layering

Malphas splits its codebase into **four physically isolated layers**:
- **`packages/`** — Eight standalone Mojo libraries (`math`, `vfs`, `input`, `render_graph`, `sirius`, `ecs`, `physics`, `animation`) plus external **`stolas_ui`** (`deps/stolas/src/ui/`) and **`phoenix_audio`** (`deps/phoenix/src/phx_audio/`), all precompiled to `.mojoc` via `pixi run build-packages` with strictly `0` engine, ABI, or workbench imports.
- **`sdk/`** — Multi-language freestanding C11 ABI facades (`sdk/capi/malphas_{ecs,physics}_capi.mojo` -> `libmalphas_ecs.so` ~102 KiB & `libmalphas_physics.so` ~40 KiB) and pure `<stdint.h>` headers (`sdk/include/`) exposing zero-copy 64B-aligned Planar SoA slab views (`MecsSlabView`, `MphysSoaView`), exact-handle binary snapshots, raycast, CCD sphere sweep, and 3D character movement to C11, C++, Rust, Zig, and Python/NumPy (`pixi run test-sdk`).

  - Physics stores the aligned opaque handle followed by the body arrays in one block. The SDK frees only blocks it allocated. External storage includes space to align the handle from any starting address.
  - ECS slab views borrow the world's columns. Query and fill without structural mutations. Spawning, despawning or loading a snapshot requires a fresh query.
- **`modules/`** — Opt-in engine integration modules (`scene/`, `renderer/`, `anim_runtime/`, `audio/`) wiring standalone packages to ECS and the host ABI (`modules/scene/` depends only on `packages/{math,ecs}`, enabling headless servers without renderer/audio).
- **`runtime/`** — Final composition (`abi/` host C-ABI mirror, `player/entry_player.mojo` zero-workbench player, `workbench/` Malphas Workbench SDF editor & bilingual command bus). Offline asset baking (`scripts/malphas_baker.py`) and release bundling (`scripts/package_dist.py`) are never linked into runtime binaries.

```text
                        +---------------------------------------+
                        |            tools/ (offline)           |
                        | glTF / meshopt / KTX2 / shader baking |
                        +---------------------------------------+
                                            | (baked blobs / SPIR-V)
                                            v
+----------------------------------------------------------------------------------+
| deps/stolas/pal/ + deps/phoenix/pal/ + pal/                                      |
|  (C11 PAL: Wayland/XCB, Win32 Vulkan 1.3 swapchain, Android bootstrap, JobPool,  |
|   TLSF VRAM, io_uring/Overlapped streaming, PipeWire/ALSA/WASAPI + Vulkan FDTD,  |
|   Vulkan 1.3 Dynamic Rendering, File I/O, Schema-Checked Hot-Reload)             |
+----------------------------------------------------------------------------------+
                       ^                                      |
                       | MalphasHostTable (64 B)              | MalphasFrameState (192 B)
                       | MalphasHostIoTable (32 B)            | MalphasAudioTable (64 B)
                       | MalphasGpuTelemetry (128 B)          | MalphasHostRenderTable (64 B)
                       | (<= 4 scalar C-ABI args)             | MalphasSkinDesc (96 B)
                       v                                      v
+----------------------------------------------------------------------------------+
| Freestanding Mojo Core (libmalphas_core.{so,dylib} / .dll)                       |
|                                                                                  |
|   packages/ Layer 0 (0 internal deps)    ◄── sdk/ (C11 ABI -> Rust/C/Python):    |
|     math/   vfs/   input/   render_graph/       libmalphas_ecs.so                |
|     stolas/ui (ext)    phoenix/phx_audio (ext)  libmalphas_physics.so            |
|            |                                                                     |
|   packages/ Layer 1 (math only — 0 abi/pal/modules/workbench deps):              |
|     ecs/      sirius/      physics/      animation/                              |
|            |                                                                     |
|   modules/ (opt-in engine bridges, 0 workbench deps):                            |
|     scene/ (math,ecs) -> renderer/ (abi,scene,...)   anim_runtime/ (abi,scene)   |
|     audio/ (abi,math,phx_audio)                                                  |
|            |                                                                     |
|   runtime/ (composition):                                                        |
|     runtime/abi/  |  runtime/player/entry_player.mojo (0 B workbench)            |
|                   |  runtime/workbench/  --->  entry_editor.mojo                 |
+----------------------------------------------------------------------------------+
```

### Standalone Package & Module Matrix

Every standalone package compiles and passes its test suite inside a clean temporary `-I` directory containing **only** its allowed package(s) — verified by [`scripts/check_standalone_packages.py`](../scripts/check_standalone_packages.py) (`pixi run test-standalone`):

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
| **`malphas_physics`** *(Standalone + C11 SDK)* | `packages/physics/` + `sdk/` | `math`, `physics` | Depends only on `math`. 64B Planar SoA rigid-body dynamics, zero-FFI buffer-backed init, spatial hash broadphase, Sequential Impulse, joints, triggers, `TriMesh`, raycast, CCD sphere sweep & 3D Character Controller; C11 ABI (`libmalphas_physics.so`). |
| **`malphas_animation`** *(Standalone)* | `packages/animation/` | `math`, `animation` | Depends only on `math`. `SkeletonAsset` + `Mat3x4` Inverse Bind Matrices, SoA clips, Hermite/Ease/Linear curves, `PoseBuffer`, `BoneMask` partial-body/additive layers, root motion, `AnimStateMachine`, Two-Bone & LookAt IK. |
| **Platform ABI** | `runtime/abi/` | `abi` only | Binary ABI mirrors (`MalphasHostTable`, `MalphasHostIoTable`, `MalphasAudioTable`, `MalphasHostRenderTable`, `MalphasSkinDesc`, `MalphasAnimClipDesc`, `MalphasFrameState`, `MalphasVkCaps`, `MalphasInputEvent`) and `comptime` assertions. |
| **Scene Module** | `modules/scene/` | `math`, `ecs`, `scene` | 48B/64B Planar SoA scene components (`SceneLight`, `PbrMaterial`, `SceneCamera`, `SceneEnvironment`, `SceneAnimator`). Zero renderer/ABI dependency. |
| **Renderer Module** | `modules/renderer/` | `abi`, `math`, `ecs`, `sirius`, `render_graph`, `scene`, `renderer` | Zero-extract GPU scene mirror (`UploadRing[2]`), `FramePushConstants128`, camera projection, Visibility Buffer & 3D gizmo projection. Never imports `workbench`. |
| **Anim Runtime Module** | `modules/anim_runtime/` | `abi`, `math`, `ecs`, `animation`, `scene`, `anim_runtime` | `SkinRuntime` + `SkinAnimGraph` (per-slot `AnimStateMachine`, `BoneMask`/additive layers, Two-Bone/LookAt IK, ECS `SceneAnimator` sync). Never imports `workbench`. |
| **Spatial Audio Module** | `modules/audio/` | `abi`, `math`, `phx_audio`, `audio` | PAL-backed 64-voice FOA/HRTF spatial world, 4× modal material impact banks, Vulkan GPU / CPU FDTD room IR baking. Never imports `workbench`. |
| **Standalone Player** | `runtime/player/` | `packages/*`, `modules/*`, `abi`, `player` | Strictly **0 bytes** of `runtime/workbench/` in compiled player binaries. |
| **Visual Workbench** | `runtime/workbench/` | All runtime layers + `workbench` | Never imported by any package, module, or `runtime/player/`. |

Static import layering, freestanding rules, file-size caps, and clean nomenclature are audited automatically by [`scripts/check_hygiene.py`](../scripts/check_hygiene.py), [`scripts/verify_abi.py`](../scripts/verify_abi.py), and [`scripts/check_standalone_packages.py`](../scripts/check_standalone_packages.py).

---

## 2. Cross-Platform PAL & Binary ABI (`pal/` <-> `src/`)

### 2.1. Freestanding Core Contract & Typed ABI Layouts
All engine logic in `src/` compiles into a freestanding shared library (`libmalphas_core.so`, `libmalphas_core.dylib`, or `malphas_core.dll`) loaded dynamically by `pal/`:

The Player stores the owning world pointer in the host frame state. Initialization requires an empty slot. A null reload uses the same rule. Reloading the current pointer preserves its storage, while replacing a different live pointer fails before registration or allocation. Shutdown clears the slot.

1. **4-Register Cross-ABI Invariant:** Every `@export(..., ABI="C")` entrypoint (`malphas_init`, `malphas_tick`, `malphas_reload`, `malphas_shutdown`) and every callback in `MalphasHostTable` / `MalphasHostIoTable` takes **at most 4 integer/pointer scalar arguments** (`void*`, `uint64_t`, `uint32_t`, `int32_t`) and returns `int32_t` or `void`. Structs and floats never cross register boundaries by value.
2. **LP64 / LLP64 Header Portability:** Headers in `pal/*.h` (`malphas_abi.h`, `pal_audio.h`, `pal_stream.h`, `pal_keys.h`, `pal_jobs.h`, `pal_wayland.h`, `pal_xcb.h`, `vk_bootstrap.h`, `vk_types.h`, `vk_internal.h`, `vk_sirius.h`, `vk_post.h`, `vk_specular.h`, `vk_taa_post.h`, `vk_swarm.h`, `vk_tex.h`, `vk_mesh.h`, `vk_rt.h`, `vk_graph.h`, `vk_alloc.h`) and external `deps/stolas/pal/stolas_*.h` / `deps/phoenix/pal/phx_*.h` use `<stdint.h>` fixed-width types exclusively. `long`, `bool`, `_Bool`, `wchar_t`, raw C `enum`, and bitfields are rejected by `scripts/verify_abi.py`.
3. **Freestanding Symbol Whitelist (`llvm-nm -u`):** `src/` never calls Python interop, OS `stdlib` I/O, or Mojo's coroutine `parallelize`. Undefined symbols are restricted to `memcpy`/`memset`/`memmove`, LLVM math intrinsics, and `KGEN_CompilerRT_AlignedAlloc`/`KGEN_CompilerRT_AlignedFree` (provided by `deps/stolas/pal/stolas_kgen_shim.c`).
4. **Verified ABI Struct Sizes (`pal/malphas_abi.h` <-> `runtime/abi/host.mojo`):**
   - `MalphasHostTable`: `64 B` (`alignas(64)`, 1 cache line: `alloc_pages`, `free_pages`, `dispatch_jobs`, `register_schema`, `log_msg`, `frame_state`, `vk_caps`)
   - `MalphasHostIoTable`: `32 B` (`alignas(8)`, pointed to by `frame_state->io_table_ptr`: `read_file`, `write_file`, `audio_table_ptr` `@16` — query size with `out_buf == NULL`, returns `-2` on buffer overflow)
   - `MalphasAudioTable` / `MalphasAudioTelemetry` / `MalphasFdtdBakeDesc`: `64 B` each (`alignas(8)`, pointed to by `io_table->audio_table_ptr`: bridges `modules/audio/` to `deps/phoenix` wait-free 64B-aligned SPSC PipeWire/ALSA/WASAPI hardware audio & Vulkan 1.1+ SPIR-V compute 2D/3D FDTD IR baking with strict `<= 4` scalar args)
   - `MalphasFrameState`: `192 B` (`alignas(64)`, zero `reserved` bit-packing):
     - `0..95`: `frame_index`, `dt_seconds`, `time_seconds`, `fb_width`, `fb_height`, `dpi_scale`, `input_count`, `mouse_x`, `mouse_y`, `request_idle_wait`, `ui_primitive_count`, `active_entity_count`, `sirius_guiding_enabled` (`@52`), `ray_tier`, `frame_flags`, `world_state_ptr` (`@64`), `input_events_ptr`, `ui_primitives_ptr`, `light_guides_ptr`
     - `96..191`: `upload_ring_ptr`, `camera_gpu_ptr`, `io_table_ptr`, `ui_atlas_rgba_ptr`, `upload_ring_capacity`, `dirty_packet_count`, `ui_primitive_capacity`, `selected_entity_id`, `vp_x`, `vp_y`, `vp_w`, `vp_h`, `cursor_shape`, `key_modifiers`, `pick_drain_frames`, `ui_atlas_dirty`, `ai_bridge_ptr`, `gpu_telemetry_ptr`
   - `MalphasGpuTelemetry`: `128 B` (`alignas(64)`, pointed to by `frame_state->gpu_telemetry_ptr`: live Vulkan 1.3 per-pass timestamps, TLSF VRAM allocated/capacity/blocks, Hi-Z culled/drawn counts, RT BLAS/TLAS counts, and `GPU_SWARM` count)
   - `MalphasAiBridgeTable` / `MalphasAiStatus`: `64 B` each (`alignas(8)`, NULL in standalone Player; connects Editor to non-blocking PAL AI worker + local Unix-domain IPC server)
   - `MalphasVkCaps`: `64 B` (`alignas(64)`, probes `hw_ray_query`, `subgroup_size`, `unified_memory`, `vram_bytes`, `ReBAR` / `VK_QUEUE_TRANSFER_BIT` flags, `max_instances`)
   - `MalphasUIPrimitive`: `64 B` (`alignas(64)`)
   - `MalphasLightGuideCell`: `32 B` (`alignas(32)`)
   - `MalphasComponentSchema`: `32 B` (binary-identical to standalone `ecs.types.PlanarSchemaInfo`)
   - `MalphasInputEvent`: `16 B` (`TEXT_CHAR = 5`, `POINTER_SCROLL = 6`, `KEY_UP = 7`, cross-platform `MALPHAS_KEY_*` / `MALPHAS_MOD_*` / `MALPHAS_CURSOR_*` in `pal/pal_keys.h`)

### 2.2. Native Cross-Platform Windowing & Race-Free `0.0%` Idle
- **Linux Native Wayland + XCB Fallback (`pal/pal_posix.c`, `deps/stolas/pal/stolas_wayland.c`, `deps/stolas/pal/stolas_xcb.c`):** Automatically selects native Wayland (`wl_display` + `xdg_wm_base` + `VK_KHR_wayland_surface`) when `WAYLAND_DISPLAY` is set (unless `MALPHAS_BACKEND=xcb`) and falls back silently to XCB (`VK_KHR_xcb_surface`). Applies native OS cursor shapes (`wp_cursor_shape_manager_v1` with `libwayland-cursor.so.0` fallback on Wayland, X11 glyph cursors on XCB, `WM_SETCURSOR` on Win32). Uses `epoll` multiplexing (`inotify` + `pal_ai` wake pipe) with `wl_display_prepare_read`/`flush`/`poll` for true `0.0%` CPU idle wait; `Escape` is never intercepted as app exit.
- **Win32 (`pal/pal_win32.c`, `pal/vk_win32.c`, `pal/vk_swapchain.c`, `pal/pal_bench.c`):** Full normalized keyboard/text/mouse/scroll input, per-monitor DPI (`GetDpiForWindow`), Win32 `CreateFileA` binary `MalphasHostIoTable`, WASAPI `MalphasAudioTable` via `deps/phoenix`, native `VK_KHR_win32_surface` swapchain + display-less `--headless-render` + `--pak`/`--cam-quat`/`--sun`/`--bench-frames` CLI parity, `CopyFileA` + `LoadLibraryA` hot-reload, `WaitMessage()` `0.0%` idle wait, and relocatable Win64 `.zip` packaging (`package_dist.py --win64-zip`, verified under MSVC `/W4 /WX` in CI).
- **macOS Apple Silicon (`pal/pal_macos_win.{h,c}`, `deps/stolas/pal/stolas_macos.{h,m}`, `pal/vk_surfaces.c`):** Pure C11 runner over upstream Stolas ARC Objective-C Cocoa `NSWindow` + QuartzCore `CAMetalLayer` (`VK_EXT_metal_surface`) with Retina `backingScaleFactor`, `NSCursor` shape mapping, `[NSDate distantFuture]` `0.0%` CPU idle wait, native Phoenix CoreAudio `AudioUnit` (`dlopen` `AudioToolbox.framework`), automatic `VK_KHR_portability_subset` + Vulkan 1.2/1.3 dynamic-rendering/synchronization2 negotiation for MoltenVK (`MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS=1`), and `--headless-render` support (verified natively on `macos-latest` CI).
- **Android ARM64 API 31+ (`pal/pal_android.{h,c}`, `deps/stolas/pal/stolas_jobs.c`, `deps/phoenix/pal/phx_audio_backends.c`, `pal/vk_surfaces.c`, `android/CMakeLists.txt`, `scripts/build_android_pal.py`):** Full `ANativeWindow` + `VK_KHR_android_surface` swapchain lifecycle (`malphas_android_create/push_touch/resize/step/destroy`), `MalphasHostIoTable`, multi-threaded Stolas Dekker `JobPool` on Bionic `pthread`s, native Phoenix `AAudio` low-latency audio (`dlopen("libaaudio.so")`), POSIX async stream worker (bypassing SELinux-restricted `io_uring`), and Android NDK `aarch64-linux-android31-clang` cross-link with freestanding `malphas_core_android.o` into `libmalphas_android_pal.so` (verified in CI). Creation requires `malphas_init`, `malphas_tick` and `malphas_shutdown`. A failed tick returns its error before drawing, retains pending input and restores frame time. Only an initialized core receives shutdown.
- **`pick_drain_frames` Idle Race Fix:** Under `FRAMES_IN_FLIGHT = 2`, PAL never enters blocking `poll(-1)` / `WaitMessage()` while `frame.pick_drain_frames > 0`, decrementing it once per presented frame so Visibility Buffer pick readbacks always land cleanly before idling.

### 2.3. Lock-Free 16-Thread `JobPool` (`deps/stolas/pal/stolas_jobs.c`) & Target Lowering
- **16-Thread Work-Stealing Pool:** Scales up to `16` concurrent execution threads (`JOB_POOL_MAX_WORKERS = 15` background workers + calling main thread as worker `0`), auto-detected from `sysconf(_SC_NPROCESSORS_ONLN)` and clampable via `MALPHAS_MAX_THREADS`. Uses a 64B-isolated `_Atomic uint64_t next_item` cursor and C11 `memory_order_seq_cst` Dekker spin-then-park (`0.0%` idle CPU), verified race-free under Clang/GCC ASan+UBSan and Clang TSan.
- **Schema-Checked Hot-Reload & Cross-Compilation (`scripts/build_core.py`):**
  - The Linux Player links a freestanding object through the C linker. Both the Player and its POSIX host are checked for build-time library paths and unexpected runtime dependencies. The extracted launcher runs `--check-player` without rendering.
  - Linux `inotify` + private `/tmp/malphas_core_<pid>_<gen>.so` staging validates 64-bit `schema_hash` descriptors before swapping function pointers in place.
  - **Windows (`x86_64`):** Freestanding LLVM IR (`-D ASSERT=none`, portable `x86-64-v3` attributes) scrubbed to `x86_64-pc-windows-msvc` (`m:w` COFF datalayout, zero `@__gxx_personality`), compiled via `clang` + `lld-link /DLL /NOENTRY` + freestanding `kgen_rt_shim.c` (`-DMALPHAS_WIN64_FREESTANDING_DLL`) into zero-CRT `malphas_core.dll` (`44 KiB` player / `825 KiB` editor) directly from Linux without a Windows SDK (verified in CI).
  - **Android (`arm64-v8a`, API 31+):** Freestanding LLVM IR scrubbed to `aarch64-unknown-linux-android31` (portable `generic` CPU, AArch64 datalayout) and compiled to `malphas_core_android.o` (`36 KiB` PIC object), then cross-linked by `scripts/build_android_pal.py` (`aarch64-linux-android31-clang`) with the full portable Vulkan 1.3 PAL (`pal/pal_android.c`, `deps/stolas/pal/stolas_jobs.c`, `deps/phoenix/pal/phx_audio_backends.c` AAudio, `pal/vk_surfaces.c` `VK_KHR_android_surface`) into `libmalphas_android_pal.so` (verified in CI).

---

## 3. Planar ECS (`packages/ecs/`, `malphas_ecs`)

`malphas_ecs` separates the **cold control plane** (compile-time reflection registration, edge-cached O(1) archetype graph, schema migration, DAG scheduling) from the **hot SIMD data plane** (64B-aligned True Per-Field SoA columns, fixed `W = 8` vector tiles, Hot/Cold sibling chunk splitting, contiguous chunk pointer arrays). It imports **only** `std.*`, `math.*`, and `ecs.*` — zero coupling to `abi`, `pal`, `rhi`, `sirius`, `ui`, `vfs`, or `editor`.

### 3.1. True Per-Field SoA (`STORAGE_TABLE_PLANAR_SOA`) & Compile-Time `PlanarSchema[T]`
- **`PlanarSchema[T]` (`packages/ecs/planar_meta.mojo`, `packages/ecs/planar_typed.mojo`):** Uses Mojo `comptime` reflection (`std.reflection.reflect`) to recursively flatten arbitrary user structs into typed leaf scalar columns (`Float32`, `Float64`, `Int32`, `UInt32`, `Int64`, `UInt64`, `Int16`, `UInt16`, `Int8`, `UInt8`, `Bool`), emitting:
  - Deterministic compile-time FNV-1a 64-bit `schema_hash_of[T]()` (`PlanarSchemaInfo` `32 B` matching `MalphasComponentSchema`).
  - Dotted nested `FieldDesc` reflection metadata (`pos.x`, `FIELD_FLAG_PLANAR_SOA`, `FIELD_FLAG_UI_SLIDER/COLOR/ANGLE/READONLY/VEC3_GROUP/CHECKBOX`) + `CompNameEntry` (`256 * 32 B`) for zero-boilerplate Workbench Property Inspector introspection.
  - **`GpuPlanarLayoutDesc` (`col_offsets_64` in 64B blocks):** Overflow-safe per-leaf `align_up_64(entity_cap * leaf_size)` layout serving as the exact shared CPU/GPU contract for the planned `GPU_SWARM` residency.
- **Automatic Per-Field SoA (`STORAGE_TABLE_PLANAR_SOA = 5`) & `PlanarView[T]`:**
  - `ecs_register_typed[T]` automatically routes hot scalar POD structs (`LEAF_COUNT <= 16`) into **True Per-Field SoA** columns (`CompPlanarLayout` side-table inside `POOL_ARCHETYPES_BYTES`, preserving `Archetype == 512 B` and `SlabHeader == 128 B`).
  - `ecs_arch_planar_view[T](arch, slab_addr, comp_id) -> PlanarView[T]` returns 64B-aligned per-leaf column pointers (`col_f32/u32/i32`, `load_f32_tile`, `store_f32_tile`, `load_tile`, `store_tile`) with layout bit-identical to `GpuPlanarLayoutDesc`.
- **Six Storage Backends + `CompMask256` (`MAX_COMPONENTS = 256`):**
  1. `STORAGE_PLANAR_SOA`: Built-in 64B-aligned `W = 8` SIMD core columns (`Transform`, `Velocity`, `WorldTransform`, `Render`, `Data`).
  2. `STORAGE_TABLE_PLANAR_SOA`: User-defined True Per-Field SoA structs with `W = 8` SIMD leaf columns.
  3. `STORAGE_TABLE_BLOB`: Hot inline dynamic columns stored inside the primary archetype chunk.
  4. `STORAGE_TABLE_COLD`: Cold dynamic columns tagged with `Cold[T]` in a lazily allocated **sibling cold chunk** (`cold_slab_ptr`) so hot sweeps touch zero cold cache lines.
  5. `STORAGE_SPARSE_SET`: Non-fragmenting paged `SparsePool` (`64 B` header) for O(1) insert/remove/get/dense-iteration with zero archetype fragmentation.
  6. `STORAGE_TAG_ZERO`: Zero-byte marker tags (`COMP_PREFAB`, `COMP_DISABLED`, user tags).

### 3.2. Compile-Time `AccessSpec` Auto-DAG (`packages/ecs/access.mojo`)
- Typed system/query access tokens (`Read[T]`, `Mut[T]`, `With[T]`, `Without[T]`, `CoreTransform..CoreData`) validate aliasing **at compile time** via `assert_disjoint_access[*Ts]` — rejecting `Mut+Read`, `Mut+Mut`, and `With+Without` conflicts before codegen.
- `ecs_schedule_add_typed[*Ts]` and `ecs_make_query_typed[*Ts]` derive exact read/write/filter `CompMask256` masks automatically, feeding `schedule_build` conflict-free parallel DAG waves dispatched across the 16-thread `JobPool`.

### 3.3. Fixed-Tile Chunks (`8 -> 64 -> 512`), Unfragmented `(IsA, Prefab)` & M:N Relations
- **Fixed-Tile Chunks (`8 -> 64 -> 512`):** Every chunk holds `1`, `8`, or `64` `W = 8` SIMD tiles so one `UInt64` bitmask always covers the entire chunk. Lightweight chunks (`<= 16 KiB`) carve from `64 KiB` `SlabArena` super-blocks; complex 20–30 component chunks allocate exact 64B-aligned PAL pages directly (zero `16 KiB` collapse cliff, zero leaks). Contiguous per-archetype `slab_ptrs` arrays eliminate linked-list walks and the `4096`-slab cap.
- **Unfragmented Lazy Prefabs (`(IsA, Prefab)`, `packages/ecs/world_prefab.mojo`):** `ecs_instantiate_prefab` strips `COMP_PREFAB` and `STORAGE_TABLE_COLD`, spawns instances into a single dense unfragmented archetype, and links `(inst, REL_ISA, prefab)` (`REL_FLAG_EXCLUSIVE | REL_FLAG_ON_DELETE_REMOVE`). `ecs_get_inherited[T]` resolves instance overrides first, then walks the O(1) `REL_ISA` chain (copy-on-write via `ecs_set_typed[T]`).
- **Bidirectional M:N `RelationStore`:** Up to `32` relation types backed by `48 B` `RelationEdge` pools with intrusive source/target chains, `REL_FLAG_EXCLUSIVE`, `REL_FLAG_ON_DELETE_REMOVE`, and `REL_FLAG_ON_DELETE_CASCADE` — zero archetype fragmentation.

### 3.4. `uniform_epoch` O(1), 4-Channel Dirty Masks, Depth-Wave Hierarchy, SpatialGrid & BoneStreamArena
- **`uniform_epoch` O(1) + 4-Channel Dirty Masks:** `SlabHeader` stamps whole-chunk sweeps in `8 B` O(1) (`max(uniform_epoch, tile_epoch[t])` preserves per-tile `0.5 B/entity` granularity). Four `UInt64` tile bitmasks (`ch0_xform`, `ch1_kinematics`, `ch2_render`, `ch3_editor`) wake only affected consumers.
- **Self-Healing 32-Level Depth-Wave Hierarchy:** `(ChildOf, parent)` never splits archetypes. `depth_clean[d]` recomputes contiguous sibling runs in `HierarchyNode.flags` after structural churn so subsequent frames recover full `W = 8` SIMD propagation.
- **Packed 32B `Aabb32` `SpatialGrid` (`packages/ecs/spatial.mojo`):** Tile-dirty incremental spatial broadphase (15% Fat-AABB hysteresis, static bodies incur `0` update cycles) storing 2 packed `32 B` `Aabb32` entries per 64B cache line with 8-wide SIMD AABB and sphere overlap queries.
- **SoA `BoneStreamArena` (`packages/ecs/anim.mojo`):** Contiguous 64B-aligned `AnimRigPool` skeleton streams with 8-wide SIMD frustum culling (`anim_cull_rigs_frustum_simd`) and batched shortest-path quaternion NLERP skinning (`anim_evaluate_visible_rigs_simd`) — never entity-per-bone.
- **Binary Snapshots (`"MALPSNAP"`) & `ecs_world_reset`:** Two-pass validated binary serialization covering planar SoA columns, `STORAGE_TABLE_PLANAR_SOA` leaves, hot blobs, cold sibling blobs, `SparsePool`s, and M:N `RelationStore`. `SNAP_FLAG_EXACT_HANDLES` preserves exact `(index, generation)` handles and free-list state across `ecs_world_reset` for lossless Undo/Redo and Play-in-Editor.

### 3.5. Hybrid CPU+GPU ECS (`GPU_SWARM`) *(Shipped, Opt-In)*

> **Status:** Opt-in Vulkan 1.3 compute simulation (`pal/vk_swarm.c`, `shaders/gpu_swarm.slang`, `--swarm N`) is shipped and verified up to `1,000,000` GPU-resident entities (`49.71 MiB` SoA state VRAM, Bit-31 picking; [`bench/GPU_RESULTS.md`](../bench/GPU_RESULTS.md)), including O(1) `alive_bitset`, atomic GPU free-list + frame-budgeted incremental compaction, and double-buffered coherent `N+1` `GpuToCpuEventRing` (`32 B` `GpuSwarmEvent32`, `0` WC BAR reads). When `swarm_count == 0`, `RESIDENCY_CPU_HOT` incurs strictly `0 B` VRAM and `0` compute dispatches.

- **Single `PlanarSchema[T]` Contract (Portable Vulkan 1.3 Compute — Zero CUDA Lock-In):** Identical 64B-aligned scalar-layout SoA views in Mojo (CPU) and Slang (GPU BDA compute) across NVIDIA, AMD, Intel, Apple (MoltenVK), and mobile GPUs.
- **Adaptive 3-Tier Hardware Transfer (from `MalphasVkCaps`):** (A) UMA zero-copy (`unified_memory == 1`), (B) Discrete + ReBAR write-only SIMD `UploadRing[2]` (zero WC BAR reads), (C) Discrete staging + dedicated `VK_QUEUE_TRANSFER_BIT` timeline-semaphore async DMA.
- **Direct Hi-Z, Dynamic GPU Lifecycle & Unified Visibility Picking:** `cs_swarm_step` maintains a `DEVICE_LOCAL` O(1) `alive_bitset` + atomic `free_stack` for frame-budgeted incremental despawn/recycle, emits non-blocking `N+1` gameplay events into coherent `GpuToCpuEventRing[2]`, and writes `GpuInstanceXform` (64 B) and `GpuInstanceMeta` (16 B) directly in VRAM with `VIS_ENTITY_GPU_SWARM_BIT` (`bit 31 = 1`) feeding 2-phase Hi-Z indirect culling and zero-latency cursor picking.

---

## 4. Pack & Scene Archive (`packages/vfs/`, `malphas_vfs`)

Zero-dependency freestanding binary asset & scene layer communicating exclusively through caller-provided `VfsAllocFn`/`VfsFreeFn`/`VfsReadFn`/`VfsWriteFn` pointers (binary-compatible with `MalphasHostTable` and `MalphasHostIoTable`):

- **`.mpak` Binary Archive & Non-Blocking Streaming (`packages/vfs/archive.mojo`, `pal/pal_stream.c`, `pal/vk_mesh.c`, `pal/vk_tex.c`):** `64 B` `MpakHeader` (`MPAK_MAGIC`) + FNV-1a-sorted `32 B` `MpakTocEntry` table + TOC checksum (up to `2 GiB` per `.mpak`), O(log N) binary lookup, zero-copy bounds-checked `MpakSlice`, strict rejection of corrupt archives, `MINST001` (`instances.minst`, `32 B` header + `64 B` `MinstRecord64[]`) true glTF instanced scene seeding (`malphas_vk_mesh_seed_pak_instances`), optional `materials_flags.bin` (`ALPHA_MASK`, `alphaCutoff`, `DOUBLE_SIDED`), native KTX2 (`KHR_texture_basisu` + BC7 Mode 6 / `ASTC_4x4`) + `MTEX0001` texture parsing/upload, zstd shipping compression (`showcase.mpak.zst`), and non-blocking async streaming via Linux kernel `io_uring` direct syscalls (with POSIX fallback) and Win32 `FILE_FLAG_OVERLAPPED` (`0` leaks across 50 load/unload cycles).
- **Mesh proxies.** MMSH flags select a radius-0.5 sphere (bit 2) or a light-admitting skylight (bit 3). Scatter copies these bits from mesh bounds to instance metadata for the SDF, TLAS and Sirius guide. Ordinary imports use box proxies and the full ray mask regardless of mesh order or count. Only the showcase bake supplies its named overrides. Regenerate older showcase packs with `pixi run bake-showcase` to opt in.
- **Albedo factor.** The glTF baker applies the linear RGB factor when producing native MTEX albedo, including procedural textures. An omitted [glTF base color factor](https://github.com/KhronosGroup/glTF/blob/main/specification/2.0/schema/material.pbrMetallicRoughness.schema.json) defaults to white. KTX2 carries the source texels. The loader sets `MALPHAS_MAT_FLAG_RAW_ALBEDO` for raw color so opaque, translucent, reflected and indirect samples multiply by the material factor exactly once. Alpha is separate. Existing packs need no conversion. Rebuild older imports that used the previous implicit gray factor.
- **Alpha masks.** Raster visibility and hardware rays for shadows, AO, Sirius GI, reflections and volumetrics keep a sample when `base alpha × texture alpha >= cutoff`. The two material values are UNORM8 in `materials_flags.bin`. Coverage samples mip zero or uses texture alpha 1 when no albedo texture is available. The raster and ray tests share the same rule, though different sample locations can still produce different edges. SDF and software GI skip surfaces with provably empty coverage, including all-zero RGBA8 alpha at mip zero. Mixed and compressed textures keep the full proxy unless the base factor alone rules out visibility. Hardware rays reject BLEND hits with zero coverage and treat nonzero coverage as solid. Rebuild Bistro and Sponza scene packs to pick up non-unit mask factors.
- **Forward transparency.** The general glTF importer ignores alpha for OPAQUE. BLEND uses straight alpha from the base factor and texel, including both endpoints. The separate scalar `KHR_materials_transmission` factor occupies bits 24–31 of the material flags when bit 6 is set. Only these materials request a scene copy for approximate screen-space refraction. Rebuild older glass packs to carry this distinction. Transmission maps, sorted intersections and colored transparent shadows remain unsupported.
- **Generational `AssetRegistry` (`packages/vfs/handles.mojo`):** `8 B` `AssetHandle(index, generation, kind, flags)` + `64 B` `AssetSlot` with open-addressed hash lookup, tombstone reuse, automatic rehash, reference counting, ABA stale-handle rejection, and `ASSET_FLAG_RELOADED` hot-reload signaling.
- **`.mscene` Binary Scene Format (`packages/vfs/scene_fmt.mojo`):** `96 B` `MsceneHeader` (`"MSCENE01"`, FNV-1a body checksum, `sirius_flags`, `env_flags`), `40 B` `MsceneCamera`, `48 B` `MsceneSchemaEntry[]` table, and opaque ECS binary snapshot payload.

---

## 5. Vulkan 1.3+ RHI & Slang Pipeline (`pal/vk_*`, `modules/renderer/`, `shaders/`)

- The Linux benchmark pairs GPU readback for frame N−2 with the interval between starts N−2 and N−1. A retry preserves the first start. The wall interval includes stalls. The GPU total sums timestamped passes and excludes presentation.
- **Baseline, Headless Offscreen & Benchmark Harness (`pal/vk_device.c`, `pal/vk_swapchain.c`, `pal/vk_pipeline_types.h`, `pal/pal_bench.{h,c}`):** Vulkan 1.3 (or 1.2 + `dynamic_rendering`, `synchronization2`, `buffer_device_address`, `descriptor_indexing`; `MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS=1` on macOS). `malphas_vk_renderer_create_headless` (`--headless-render --width W --height H`) bypasses `VK_KHR_swapchain` and display servers entirely, allocating `FRAMES_IN_FLIGHT` TLSF `B8G8R8A8_UNORM` offscreen color targets for headless cloud/server GPUs (e.g., Colab NVIDIA L4), paired with `--cam-quat` / `--cam-lookat`, `--sun`, `--outdoor-sky`, `--hide-ui`, and `--bench-frames` hardware GPU timestamp percentile reporting (`avg`/`p50`/`p95`/`p99`/`1% low`, ASan/UBSan unit-tested in `tests/test_vk_alloc.c`).
- **SiriusCore Linear HDR Pipeline, Motion Vectors, Half-Res G-Buffer & Physical PBR (`pal/vk_post.{h,c}`, `pal/vk_specular.{h,c}`, `shaders/scene_common.slang`, `motion_gbuf.slang`, `shadow_ao.slang`, `specular_rt.slang`, `forward_alpha.slang`, `visibility_resolve.slang`, `tonemap_post.slang`, `modules/scene/scene_components.mojo`, `pal/vk_tex.c`):** Pinned `shader-slang ==2026.14` compiles all `shaders/*.slang` (hygiene-gated `<= 800` lines/file) with zero compiler warnings into 47 `spirv-opt -O` + `spirv-val`-verified SPIR-V 1.5 modules. `FrameExt320GPU` (`320 B`, double-buffered via `SiriusGlobalsGPU::bda_radiance_staging` with **zero changes to `MalphasFrameState` `192 B` or `FramePushConstants128` `128 B`**) supplies `unjit_view_proj`, `inv_unjit_view_proj`, double-precision sector-shifted `prev_vp_from_curr_cam`, bindless HDR/motion/specular slots, Vose emissive triangle table BDAs (`EmissiveTri32GPU`), shadow/RTAO BDAs, and double-buffered half-res packed G-buffer BDAs (`R32_UINT`: `oct_nrm16 | f16_depth`). `MotionVecs`, `HalfGBuf`, `ShadowAndRTAO` (half-res blue-noise area sun shadow `TMax=256m` + 1-ray `1.75m` RTAO on Tier-1 / 4-dir Hi-Z GTAO on Tier-0 + motion-reprojected EMA + 3x3 bilateral), `SpecularRT` (half-res Heitz GGX VNDF RT reflections on Tier-1 / 24-step Hi-Z SSR on Tier-0 with `roughness <= 0.65` gate + roughness-adaptive 5x5 bilateral), linear HDR `ResolveOpaque` (`B10G11R11_UFLOAT_PACK32`, `RGBA16F` fallback) with Turquin multi-scattering GGX, `1.0x` MikkTSpace normal maps, true unprojected Rayleigh/Mie sky, and shared `2x2` joint bilateral upsampling (`GI + Shadow/AO + Specular`), and `TonemapAndUI` (`vs_tonemap`/`fs_tonemap` with Punchy AgX/ACES/Neutral + `swap_is_srgb` guard) cleanly decouple linear scene shading from display compositing. `buf_camera[FRAMES_IN_FLIGHT]` (`65,664 B` per frame) holds the 96-byte camera, a 32-byte environment and up to 1024 packed lights. The unsized camera pointer in the host ABI still guarantees space for 256 ECS lights.
  - The Player seeds a spot light and a global sun. The first 256 enabled lights in entity order reach the camera buffer. The opaque pass uses `visibility_resolve_rt.frag.spv` only with a complete, nonempty TLAS, an enabled shadow caster and environment permission. Other frames use the ray-free resolve. The first six eligible lights per pixel get binary shadows, excluding swarm receivers. See [local shadow checks](../bench/LIGHTS.md). The sun shadow pass and the Sirius emissive triangle table are independent.
  - The general glTF baker writes referenced static `KHR_lights_punctual` nodes in scene traversal order as `lights.bin` (kind 10, little-endian `GpuLight64` records). The renderer owns the records until the next pack load. Each frame they replace the mapped light list before benchmark overrides. They do not create editable ECS entities. An explicit `--sun` keeps the additional sun, otherwise the pack suppresses it. Packs without this chunk keep existing scene lighting.
  - `SceneEnvironment.sun_intensity` is a relative scale. Scene sync writes both intensities with `ENV_FLAG_AMBIENT`. A missing environment defaults to 1. A zero-filled or exposure-only header also retains that default. An explicit zero removes new solar contributions from opaque and translucent surfaces, Sirius GI, reflections, procedural sun discs and halos, fog and volumetric scattering. Positive scales below 0.001 remain valid. Sky gradients, image-based lighting, ambient light, emissive materials and local lights remain active. Temporal history and cached radiance can persist after a change. The shadow pass still computes visibility.
- **Android SPIR-V:** `scripts/android_spirv.py` resolves acyclic forward pointer declarations offline. The module retains its IDs, memory layout and function bodies. Sirius converts the guide cell address through a 64-bit integer before interpreting it as four-cell buckets. The device requests the arithmetic and rasterization features used by the shaders and skips SDF volumetrics if `shaderInt8` is unavailable.
- **Zero Legacy RenderPass / Zero Descriptor Churn:** `128 B` `FramePushConstants128` passes 64-bit `VkDeviceAddress` pointers (`bda_camera`, `bda_instances`, `bda_materials`, `bda_sirius_globals` `@48`, `bda_reservoirs`, `bda_sdf_clipmap`, `bda_ui_primitives`, `bda_pick_readback`, `sirius_guiding_enabled` `@88`); UI passes use `32 B` `UIPushGPU` (`bda_ui_primitives`, `fb_width`, `fb_height`, `mouse_x`, `mouse_y`, `flags`, `pad`). Global `UPDATE_AFTER_BIND` descriptor set `0` binds `0: g_vis_buffer`, `1: g_ui_atlas`, `2: g_bindless_textures[]` (up to `2,048` heap-pooled mipmapped PBR `.mtex`/`.ktx2` slots across `512` materials and `2,048` meshes/BLASes), `3: g_bindless_samplers[16]`, `4: g_ui_backdrop` (1/4-res Kawase blurred scene), and `5: g_tlas` (Tier-1 hardware `VK_KHR_acceleration_structure`, up to `8,192` instances).
- **TLSF VRAM Allocator & Declarative Render Graph (`deps/stolas/pal/stolas_vk_alloc.c`, `pal/vk_graph.c`):** Pure C11 Two-Level Segregated Fit sub-allocator (`0` leaks across 50 churn cycles) paired with a 14–16 pass declarative Render Graph (`64` resource slots / `256` accesses / `256` barriers) emitting minimal `synchronization2` barriers (including multi-stage reader synchronization), transient image aliasing (`33%` reduction), and per-pass GPU timestamps mirrored into `MalphasGpuTelemetry` (`128 B`).
- **Zero-Extract GPU Scene Mirror (`FRAMES_IN_FLIGHT = 2`):** `rhi_step_and_sync` scans `ch0_xform` / `ch2_render` via hardware CTZ, writes sequential 64B-aligned SIMD `DirtyXformPacket`s write-only into double-buffered `UploadRing[2]` (zero WC BAR reads), and dispatches `scene_scatter.comp.spv` (`shaders/scene_scatter.slang`) to update split BDA tables (`GpuInstanceXform` `64 B`, `GpuInstanceMeta` `16 B`, `GpuMeshAsset` `48 B`) while emitting Arvo prev+curr `DirtyWorldAabb[]` (`32 B`) for Sirius invalidation.
- **Visibility Buffer, 2-Phase Hi-Z Indirect Culling & Entity ID Bit Partition (`shaders/visibility.slang`, `shaders/hiz_build.slang`, `shaders/cull_hiz.slang`):** 2-phase Hi-Z indirect culling submits `<= 2` CPU `vkCmdDrawIndexedIndirectCount` draws into a single `R32G32_UINT` (`x = entity_id`, `y = (prim_id & 0x3FFFFF) | ((material_id & 0x3FF) << 22)`) + `D32_SFLOAT` buffer with bindless `ALPHA_MASK` cutout (`alphaCutoff`), `0.00 ms` cursor picking (`bda_pick_readback[0]`), and perspective-correct barycentric Cook-Torrance + Turquin multi-scattering GGX PBR + bindless `SampleGrad` + hardware `VK_KHR_ray_query` soft shadows (`pal/vk_rt.c`, automatic Tier-0 fallback):
  - `bit 31 = 1`: `GPU_SWARM` handle (opt-in Vulkan compute swarm)
  - `bit 30 = 1`: `EDITOR_GIZMO` overlay (unlit axis tint bypassing filmic tonemapping in `tonemap_post.slang`)
  - `bits 0..29`: `CPU_HOT` ECS entity index
- **47 Validated Slang -> SPIR-V 1.5 Modules (`scripts/build_shaders.py`):** `ui_sdf.{vert,frag}`, `ui_blur.comp`, `visibility.{vert,frag}`, `visibility_resolve.{vert,frag}`, `visibility_resolve_rt.frag`, `motion_gbuf.{vert,frag}`, `half_gbuf.comp`, `tonemap_post.{vert,frag}`, `taa.{vert,frag}`, `bloom.vert`, `bloom_down.frag`, `bloom_up.frag`, `exposure_hist.comp`, `exposure_adapt.comp`, `volumetrics.comp`, `volumetrics_rt.comp`, `scene_scatter.comp`, `hiz_build.comp`, `cull_hiz_p1.comp`, `cull_hiz_p2.comp`, `sirius_guide.comp`, `sirius_guide_rt.comp`, `sirius_invalidate.comp`, `sdf_clipmap.comp`, `sirius_restir.comp`, `sirius_restir_rt.comp`, `sirius_spatial.comp`, `sirius_denoise.comp`, `shadow_ao.comp`, `shadow_ao_rt.comp`, `shadow_ao_filter.comp`, `specular_ssr.comp`, `specular_rt.comp`, `specular_denoise.comp`, `forward_alpha.{vert,frag}`, `gpu_swarm_init.comp`, `gpu_swarm_step.comp`, `rt_tlas_instances.comp` — compiled with `-profile spirv_1_5 -emit-spirv-directly -fvk-use-scalar-layout`, optimized via `slangc -O2` / `spirv-opt -O`, and validated with `spirv-val --target-env vulkan1.3 --scalar-block-layout`.
- **20-Pass Sirius Render Core Pipeline (`pal/vk_post.c`, `pal/vk_sirius.c`, `pal/vk_specular.c`, `pal/vk_taa_post.c`):** Zero-ABI-churn `FrameExt320GPU` (`320 B`) links linear HDR `B10G11R11` (`hdr_scene`), full-res `R16G16_SFLOAT` jitter-free `motion_vel`, ping-pong half-res `R32_UINT` packed G-Buffer (`oct_nrm16 | f16_depth`), Vose Alias Table 10K+ emissive RIS + spatiotemporal ReSTIR GI + 3-pass SVGF À-Trous denoiser, half-res 1-ray area sun shadows + RTAO/GTAO, Heitz GGX VNDF RT / Hi-Z SSR glossy reflections, RayQuery-free high-occupancy `ResolveOpaque` (near-plane Möller–Trumbore barycentric safety), `270p` Henyey-Greenstein volumetric sun shafts, `1080p` Halton(2,3) + Catmull-Rom + Karis `YCoCg` TAA, 5-mip Dual-Filter Kawase physical bloom, 256-bin trimmed log-luminance auto-exposure with EV compensation, and AgX Punchy / ACES / Neutral + R2 dithering.

---

## 6. Sirius GI (`packages/sirius/`, `shaders/sirius_guide.slang`)

Sirius is Malphas's **Radiance-Cached Path Guiding (RCPG)** system, authored with bit-identical math in standalone `malphas_sirius` (Mojo) and `shaders/sirius_guide.slang` (Slang SPIR-V):

### 6.1. Lossless Invertible 64-Bit Spatial Key & 2-Choice `fmix64` Hashing
- **Invertible Spatial Key (`64 bit`, `key == 0` reserved for empty):**
  - `bit 0`: `1` (occupied sentinel)
  - `bits 1..6`: 6-bit quantized surface normal (`nx | (ny << 3)`)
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

- **Guide ray coverage.** The last 12 bytes of the guide update push contain the seeded scene count at byte 116 and a device address at byte 120. Hardware rays use the TLAS. For software rays, a preorder BVH covers the immutable instance transforms of a loaded pack. A subtree miss jumps to its escape index. The index takes `32 × (2N − 1)` bytes for N instances. Software queries scan all initialized slots when no index is available, including dynamic scenes. Both paths exclude the optional swarm from anchor selection. The per-frame budget of 4,096 anchors rotates across the initialized scene independently of the ray search.
- **2-Stage Lock-Free Update & Invalidation:**
  1. `cs_sirius_invalidate`: Unpacks `(ix, iy, iz, cascade)` for active cells, tests overlap against `DirtyWorldAabb[]` emitted by `scene_scatter.slang`, and soft-decays `sample_count = min(N, 4)` without wiping directional history.
  2. `cs_sirius_update`: Performs 2-choice LRU insertion/update with temporal EMA $\alpha = \max(1 / \min(N + k, 32), 0.04)$, enforces the `>= 1` bin floor, and mirrors telemetry cells to `bda_guide_readback`.
- **ReSTIR PT, Spatiotemporal Denoiser & Tier 0 Global SDF Clipmap (`packages/sirius/restir.mojo`, `packages/sirius/sdf_clipmap.mojo`, `pal/vk_sirius.c`, `shaders/sdf_clipmap.slang`, `shaders/sirius_restir.slang`, `shaders/sirius_denoise.slang`):**
  - Half-res ping-pong `32 B` `SiriusReservoir` buffers run guided ReSTIR PT (`2` bounce candidates + temporal reuse clamped to `M <= 20`) over Tier 1 hardware `VK_KHR_ray_query` BVH or Tier 0 incremental `128^3` 3-cascade SNORM8 Global SDF Clipmap (`6.0 MiB` VRAM, rotating Z-slice updates).
  - Spatiotemporal variance-guided `3x3` À-Trous bilateral denoiser updates `16 B` `DenoiseMomentState` (`mean_lum`, `mean_lum2`, `history_len`, `variance`) and writes NaN-free HDR indirect GI into a bindless `R16G16B16A16_SFLOAT` slot blended in `fs_resolve` when `sirius_guiding_enabled != 0`.

  - Benchmark `#26` verifies unbiasedness and `>= 1.5x` equal-time MSE reduction over unguided path tracing on an online-trained `LightGuideCell`.
- **Radiometric Guarantees:** Exact integer row sums yield `0.0000%` quantization bias with $p(\omega) = \frac{\text{bin}_{r,c}}{\text{total\_sum}} \cdot \frac{16}{4\pi}$, defensive MIS weight $\alpha_{\text{BSDF}} = 0.25$, detached `rr_throughput` (`PathThroughput`), and specialization constants `SPEC_HW_RAY_QUERY` (id 0) and `SPEC_SIRIUS_GUIDING` (id 1, zero-cost `OFF` parity). Verified to **`< 0.001%` stratified Hammersley** (`0.000300%`) and **`< 0.01%` R2** (`0.000526%`) white-furnace bias in `tests/test_sirius_standalone.mojo` and `tests/test_abi_and_furnace.c`.

---

## 7. GPU-Agnostic SDF UI & Malphas Workbench (`deps/stolas/src/ui/`, `runtime/workbench/`)

- **External Standalone `stolas_ui` (`deps/stolas/src/ui/`, 0 deps):**
  - Emits `64 B` instanced `UIPrimitive` records (`UI_KIND_RECT_SDF = 0`, `UI_KIND_GLYPH_MTSDF = 1`, `UI_KIND_VIEWPORT_HOLE = 2`, `UI_KIND_LINE_SDF = 3`, `UI_KIND_IMAGE_TEX = 4`, flags: `UI_FLAG_CLIP_ACTIVE = 1`, `UI_FLAG_BACKDROP_BLUR = 4`, `UI_FLAG_HOVER_REVEAL = 8`) rendered in a single instanced draw call (`deps/stolas/shaders/ui_sdf.slang`, capacity `16,384` primitives).
  - Supports both the offline-baked `1024x1024` (`16x16` cells of `64x64` px) compact R8 Euclidean SDF font & icon atlas (`deps/stolas/assets/ui_atlas.mui`, `MUIA0001`, `1.0 MiB` on disk, `FiraSans-Medium` proportional text + tabular digits + 58 uniform-stroke technical SDF icons including `ICON_BRAND`, loaded via `HostIoTable` and expanded in-place with `UiFontMetrics`) and the zero-dependency analytic `512x512` embedded fallback (`ui_build_embedded_sdf_atlas`), auto-uploaded by PAL to `g_ui_atlas` (`set 0, binding 1`) using packed `(h << 16) | w` dimensions whenever `frame.ui_atlas_dirty != 0`.
  - Real GPU **1/4-res Kawase Backdrop Blur** (`deps/stolas/shaders/ui_blur.slang` + `vkCmdBlitImage` into `g_ui_backdrop` `set 0, binding 4`) behind translucent frosted-glass overlays (`UI_FLAG_BACKDROP_BLUR`) plus **GPU Hover Proximity Reveal Lighting** (`UI_FLAG_HOVER_REVEAL`) driven by `UIPushGPU.mouse_xy`, 1 px top catchlight, and micro-grain dither.
  - `UiTheme` Obsidian Dark and Alabaster Stone Light palettes with Sirius Emerald default accent (`#10B981` / `#059669`), AAA ink contrast on active fills, and custom `#RRGGBB` / visual HSV accent selection (`ui_color_picker`); every widget reads colors from the active theme.
  - Complete retained/immediate toolkit: flex Row/Col layout (`ui_begin_col/row`), 16-level `UiClipStack`, `UiScrollState`, `ui_splitter`, `ui_float_scrubber` (drag + Shift 0.1x precision + click numeric edit + Undo coalescing), `ui_vec3_row`, `ui_checkbox`, `ui_text_input`, `ui_color_picker`, `ui_segmented_3`, `ui_tree_row`, `ui_tab_bar`, `ui_context_menu_item`, `ui_line_2d`, and deferred Z-overlays.
- **Malphas Workbench (`runtime/workbench/`):**
  - **Resizable, Collapsible & Maximizable Dock (`runtime/workbench/docking.mojo`, `runtime/workbench/command_palette.mojo`):** Minimalist top-left Raven emblem File/App dropdown menu (zero text wordmark), draggable splitters for Scene Outliner, Inspector, AI Assistant side panel, and tabbed Console / Asset Browser drawer (`B` / `Ctrl+3`); panel collapse buttons (`Ctrl+1`, `Ctrl+2`, `Ctrl+I`), bilingual `Ctrl+K` Command Palette, fullscreen viewport maximize (`F11` / `Shift+Space`), and Keyboard Shortcuts overlay (`F1`).
  - **Data-Oriented Dual-Lens Scene Outliner (`runtime/workbench/scene_tree.mojo`):** Pre-order DFS traversal over `RelationStore` (`REL_CHILDOF`) paired with 1-click **Component / Archetype Filter Chips** (`All | Mesh | Light | Cam | Dyn`), component-aware entity iconography (`SceneLight`, `SceneCamera`, `SceneEnvironment`), scroll virtualization, search filter, GPU pick sync, visibility toggles, Quick-Create Primitive/Light/Camera popover (`CMD_SPAWN_PRIMITIVE`), and right-click Z-overlay context menu.
  - **Smart Functional `FieldDesc` Inspector (`runtime/workbench/inspector.mojo`):** Entity header with live archetype signature summary and 1-click Reset Position, collapsible component cards with technical SDF icons (`Transform`, `Velocity`, `WorldTransform`, `Render`, `SceneLight`, `PbrMaterial`, `SceneCamera`, `SceneEnvironment`) auto-generated from `ecs_get_comp_name` + `FieldDesc`, unified `+ Add / Toggle Component` popover (`CMD_ATTACH_SCENE_COMP` / `CMD_TOGGLE_*`), `#RRGGBB`/HSV color picker, and live Sirius GI & Planar ECS telemetry.
  - **Frosted-Glass Telemetry Pill, Live Profiler HUD & `EcsSchedule` DAG Visualizer (`runtime/workbench/profiler_overlay.mojo`):** Compact translucent Kawase frosted-glass telemetry pill (`ms | FPS | RT-1`) clicking open into a full Vulkan 1.3 GPU timestamp, TLSF VRAM, Hi-Z culling, Planar ECS, and live compiled `EcsSchedule` parallel DAG wave visualizer (`P`) backed by `MalphasGpuTelemetry` (`128 B`).
  - **VFS Asset Browser & Viewport Drag-and-Drop (`runtime/workbench/asset_browser.mojo`):** Inspects live `MPAK0001` archives via `HostIoTable` + `mpak_load_via_io`, renders recessed thumbnail wells with category filters (`All`, `Meshes`, `Orbs`, `Studio`), supports 1-click spawn and viewport drag-and-drop with live 3D wireframe placement ghost preview routed through bilingual `CMD_SPAWN`.
  - **3D / 2D / UI Viewport & Full 3D Gizmos (`runtime/workbench/gizmos.mojo`):** Perspective 3D navigation (Orbit, Pan, Dolly, `WASD+QE` Fly, `F` Focus), true Orthographic 2D mode (`2`/`3` switcher + world grid + ortho pan/zoom), UI `16:9` safe-canvas view, and mode-distinct Move (dual-axis planes), Rotate (3D depth-cued gimbal rings + snap), and Scale (per-axis + uniform cube) gizmos with `bit 31` (`GPU_SWARM`) / `bit 30` (`EDITOR_GIZMO`) pick decoding.
  - **Bilingual Human + Agent Command Bus (`runtime/workbench/commands.mojo`):** No UI widget or shortcut mutates an ECS slab directly; human UI controls, keyboard shortcuts, AI/IPC tools, and headless tests all dispatch the exact same `64 B` POD `EditorCommand` through one single chokepoint (`editor_dispatch_command`). Every future editor tool automatically gains agent support, `NaN`/`Inf` sanitization, PIE protection, `writes_locked` enforcement, atomic Undo coalescing, and headless UI testing with zero duplicate glue code.
  - **Anchored RAM Time-Travel & Workspace File Safety (`runtime/workbench/undo.mojo`, `pal/pal_ai_tools.c`):**
    - **8-Slot `CheckpointBank`:** Slot `0` is an un-evictable `"auto:pre-agent"` snapshot (ECS + camera + view mode) captured automatically before any AI/IPC agent's first mutation, surviving even if an agent overflows the 32-slot linear Undo ring. Slots `1..7` hold named non-destructive checkpoints for jumping backward and forward freely.
    - **Lossless RAM File Rollback Ring:** Workspace `write_file` enforces strict path sandboxing (blocking `.git/`, `..`, dangling symlinks, `O_NOFOLLOW`), captures lossless pre-edit snapshots in a 32-slot RAM ring (aborting writes on oversize/OOM rather than truncating), uses atomic temp-file + `rename()`, and exposes instant `file_history` / `file_rollback` + one-click UI rollback (`File Undo`) and `Lock AI` read-only kill-switch.
  - **On-Demand Agent Spatial Vision (`0.00 ms` idle cost):**
    - `spatial_view` (`runtime/workbench/ai_bridge.mojo`): CPU `< 0.05 ms` projection emitting normalized `[0,1]` viewport screen rects, NDC depth, frustum visibility, and a `24x12` z-buffered ASCII entity composition grid for text-only and multimodal agents alike.
    - `capture_viewport` (`pal/pal_posix.c`, `pal/pal_ai.c`): Wakes the idle loop for 1 frame on demand, crops the existing Vulkan capture buffer to the live viewport (or full window), and box-downsamples to `<= 640 px` PPM (converted to lossless PNG by `scripts/malphas_ctl.py`).
  - **Native Agentic Assistant, Local IPC & Agent Arena (`runtime/workbench/ai_panel.mojo`, `pal/pal_ai.c`, `scripts/malphas_ctl.py`):** Non-blocking dockable assistant (`Ctrl+I`) with provider/model selector (OpenRouter, OpenAI, Anthropic, Gemini, Ollama, Codex CLI, Claude Code, Antigravity IPC, Custom OpenAI-compatible URL), live token telemetry, prompt queue (`Enter`) + steer (`Ctrl+Enter`), and private `0600` Unix-domain JSON IPC (`$XDG_RUNTIME_DIR/malphas-ai.sock`). The stdlib-only CLI (`pixi run ctl`) provides live scene/vision/checkpoint commands, non-destructive Git checkpoints (`refs/malphas/checkpoints/*` via isolated temp `GIT_INDEX_FILE` without touching the user's working tree or stash), and an isolated `tmux -L malphas-arena` multi-agent terminal workspace.
  - **Strict Runtime Exclusion:** `runtime/player/entry_player.mojo` never imports `runtime/workbench/`, shipping `0` bytes of workbench, command bus, or AI assistant code in standalone player binaries.

## Skeletal & Morph-Target Animation Data Flow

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
