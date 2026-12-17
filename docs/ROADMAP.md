# Engine Roadmap

## Dirección actual

The immediate goal is to build a scene in [Malphas Workbench](WORKBENCH.md) and run project code on its disposable Play copy. Finish A before starting B. C–E are proposed follow-ups.

| Phase | Exit check |
| --- | --- |
| A · Scene editing | Edit materials and lights with per-field undo and redo. Build a small Sanctum from primitives, lights and a camera in the editor. Save, close and reopen the `.mscene`. Verify byte-for-byte equality of the serialized ECS and materials. Add a current capture to the Workbench guide. |
| B · Projects and systems | Create a project with `pixi run new-project <path>`, open its schema-versioned `malphas.project` and run Spin and MoveWithInput. Edit a Mojo system during Play. Verify hot reload through `malphas_reload`. Log build and load errors without interrupting the editor. Stop must restore the original scene. |
| C · Gameplay components | Author physics, character movement, Phoenix audio, input mappings and animation through the inspector and command bus. |
| D · Playable sample | Play a third-person scene in Sanctum with the same project and systems in Workbench and the Player. |
| E · Distribution | Run the packaged sample on clean desktop installs and exercise input, audio and resume on Android hardware. |

Each editor action must be available to people and agents through [EditorCommand](../runtime/workbench/commands.mojo) and tested as a command sequence. Defer new Sirius features, scene benchmarks, subsystems and renames during A and B. Fix reproducible defects as needed.

## Deferred verification milestones

1. **Scene parity before performance claims.** Keep one source manifest for Amazon Bistro and Intel Sponza. Compare three poses per scene at native 1920 × 1080 with documented sun, exposure, transfer function, shadows, anti-aliasing and warmup. Pair a controlled profile with native features on each engine. Verify cameras and visible content from unretouched captures. Require complete, matched work before ranking frame times.
   - Make sun and ambient intensity, exposure, local lights, temporal accumulation and post effects controllable. Record their effective values. Check the sun vector in the opaque, shadow and sky passes against one reference. Verify material masks, normal handedness, transmission, emission and decals against the source scene.
   - Run a camera path for flicker, ghosting and disocclusion. Record wall intervals, GPU pass sums, p95/p99, memory and loading time separately. Validate another GPU and a fresh checkout. Preserve losses, failed imports and raw samples.
2. **Comparable measurements.** Validate equal work outside the clock. Separate ECS, CPU staging, GPU pass times and complete frame intervals. Track [CPU](../bench/RESULTS.md) and [GPU](../bench/GPU_RESULTS.md) results independently.
3. **Distribution.** Assemble a Windows ZIP with core and shaders and test an extracted Player. Test Linux editor dependencies and installed headers on a clean host. Exercise the Android surface, multitouch and suspend/resume on hardware.
4. **Playable sample.** Exercise input, animation, physics, audio, save and restart on desktop and Android. Use an external project to test the [Linux SDK](../sdk/README.md) before publishing.
5. **Rust bindings.** Cover the calls exercised by the sample and prevent structural changes while views are borrowed.

## Overview

| Milestone | Focus | Status | Benchmarks / Gates |
| :--- | :--- | :--- | :--- |
| **Baseline** | Standalone libraries (`math`, `ecs`, `vfs`, `ui`, `sirius`) + `.mojoc` & relocatable release packaging (`pixi run dist`), Planar ECS, GPU scene mirror, Sirius GI data path, Linux Wayland/XCB + Win32/Android core PAL, Malphas Workbench + Bilingual Agent Bus | **Shipped** | `pixi run test`, `pixi run dist`, `#01`–`#24` |
| **Phase 2A** | Offline glTF 2.0/GLB + BC7/ASTC KTX2 & mipmapped `.mtex` PBR baker (`scripts/malphas_baker.py`), C11 TLSF VRAM allocator, declarative render graph, 2-phase Hi-Z indirect culling, multi-mesh BDA pool, global bindless PBR textures (`SampleGrad`), real surface multi-bounce Sirius GI, native Win32 Vulkan 1.3 swapchain (`pal/vk_win32.c`), and non-blocking `io_uring` / Win32 Overlapped async `.mpak` streaming (`pal/pal_stream.c`) | **Shipped** (Android `VK_KHR_android_surface` / macOS MoltenVK swapchains remain platform backlog) | `PASS VK_MESH` (BC7/KTX2), `PASS PAL_STREAM` (`io_uring`, `0` leaks/50 cycles), `PASS BAKER`, `pixi run build-shaders`, Win64 MSVC `/W4 /WX`, `#25` (`286.2 us` Hi-Z cull @ 100k) |
| **Phase 2B** | Opt-in hybrid GPU-resident ECS (`GPU_SWARM`) in portable Vulkan 1.3 Slang compute with zero-cost opt-in, dynamic TLSF scaling up to 1M+ entities, O(1) `alive_bitset`, atomic GPU free-list, frame-budgeted incremental compaction, coherent `N+1` `GpuToCpuEventRing`, and Bit-31 Visibility Buffer picking | **Shipped** | `#27` (1M entities, `0 B` when unused, Bit-31 pick + `GpuToCpuEventRing` live-verified; [`bench/GPU_RESULTS.md`](../bench/GPU_RESULTS.md)) |
| **Phase 3** | Multi-bounce Sirius GI: PBR visibility-buffer resolve (`SampleGrad`), **Tier 1 hardware `VK_KHR_ray_query` BLAS/TLAS** (`pal/vk_rt.c`), **Tier 0 `128^3` 3-cascade Global SDF Clipmap**, **half-res ReSTIR DI+PT & spatiotemporal bilateral denoiser** (`pal/vk_sirius.c`) | **Shipped** | `pixi run build-shaders`, Bench `#26` `>= 1.5x` MSE reduction, `< 0.001%` furnace bias, live Tier 1 RT & Tier 0 SDF 4K Wayland proofs |
| **Phase 4** | Workbench, typography & showcase: 3D Move/Rotate/Scale gizmos, VFS Asset Browser + viewport drag-and-drop 3D placement ghost previews, GPU/TLSF/ECS Profiler HUD + live `EcsSchedule` parallel DAG wave visualizer, offline `1024x1024` SDF font & 58-icon atlas (`deps/stolas/assets/ui_atlas.mui`), GPU Kawase backdrop blur + hover reveal, Blender-authored Sanctum `.glb` showcase | **Shipped** | `test_workbench_gizmos_assets_and_profiler`, `pixi run build-shaders`, Wayland dark and light captures |
| **Phase 5** | Action/axis input (`malphas_input`), freestanding SoA physics (`malphas_physics`), Phoenix spatial audio & Vulkan FDTD room acoustics (`deps/phoenix`, `modules/audio/`), standalone zero-editor zstd `.mpak` player shipping bundles (`dist/malphas-player-*.tar.gz`) | **Shipped** | `10/10` standalone Mojo packages & `.mojoc` (`+malphas_animation`, `+malphas_render_graph`), `10k` physics bodies in `1.24 ms/frame`, `64` FOA/HRTF voices + `-1.0 dBTP` limiter + Vulkan GPU FDTD, `PASS PLAYER DIST VERIFY` (`0` editor bytes + SHA-256 + zstd roundtrip) |
| **Phase 6** | Instanced scenes, offscreen rendering and platform integration | Partial | See the [platform matrix](../README.md#platform--capability-matrix) for build and runtime coverage. |
| **Phase 7** | HDR, Sirius GI, reflections, denoising and post-processing | Implemented paths | See the [Bistro report](../bench/BISTRO_RESULTS.md) for GPU and wall measurements. |

---

## External Library Policy

| Location | Allowed Dependencies | Forbidden |
| :--- | :--- | :--- |
| **`src/` (Freestanding Mojo Core & Standalone Libraries)** | Mojo core/math/sys/bit/reflection intrinsics only. | Any C/C++/Python library, OS `stdlib` I/O, coroutine `parallelize`, CUDA/vendor-locked SDKs, JSON/image/mesh parsers, third-party GUI/physics/audio headers. |
| **`pal/` (C11 Platform Boundary)** | C11 stdlib, shared universal PAL submodule (`deps/stolas`: Wayland/XCB/macOS Cocoa, lock-free `JobPool` on Linux/macOS/Android, TLSF VRAM allocator, KGEN shim), dynamic Vulkan 1.3+ loader, and audited leaf C/C-ABI shims (`deps/phoenix` PipeWire/ALSA/WASAPI/CoreAudio/AAudio audio + Vulkan/MoltenVK FDTD, `zstd`, optional opaque physics bridge). | C++ STL/exceptions leaking across ABI, heavyweight frameworks (`SDL`, `Qt`, `Boost`), C++ VMA bloat, FreeType/HarfBuzz, `miniaudio`/FMOD/Wwise. |
| **`tools/` (Offline Build/Bake CLI)** | Offline converters and optimizers (`cgltf`, `meshoptimizer`, `Basis Universal`/`libktx`, `msdfgen`, `slangc`, `spirv-val`, `zstd`). | Linking any `tools/` artifact directly into `src/` or runtime `pal/` binaries. |
| **`bench/` (Comparative Harness)** | Ephemeral cached references (`Flecs`, `Bevy`) inside gitignored `bench/.cache/`. | Committing vendored third-party source trees, build artifacts, or host-private paths. |

---

## Baseline *(Shipped)*

### Deliverables
- **Standalone Mojo packages** (`scripts/check_standalone_packages.py` → `10/10 PASS`): `malphas_math`, `malphas_vfs`, `malphas_input`, `malphas_render_graph`, `stolas_ui`, `phoenix_audio` with no internal dependencies; `malphas_ecs`, `malphas_sirius`, `malphas_physics`, and `malphas_animation` depending only on `math`.
- **Planar ECS:** `comptime` `PlanarSchema[T]` (`std.reflection.reflect`), True Per-Field SoA (`STORAGE_TABLE_PLANAR_SOA` + `PlanarView[T]`, bit-identical to `GpuPlanarLayoutDesc`), `Cold[T]` sibling chunks, fixed-tile chunks (`8 -> 64 -> 512`), `uniform_epoch` O(1) + 4-channel dirty masks, self-healing depth-wave hierarchy, non-fragmenting `SparsePool`, M:N `RelationStore`, compile-time `AccessSpec` scheduling, unfragmented `(IsA, Prefab)`, packed 32B `Aabb32` `SpatialGrid`, SoA `BoneStreamArena`, exact-handle binary snapshots (`SNAP_FLAG_EXACT_HANDLES` + `ecs_world_reset`), and `RESIDENCY_CPU_HOT` / `RESIDENCY_GPU_SWARM` archetype hooks.
- **GPU scene mirror:** `W = 8` SIMD transforms (`packages/math/xform.mojo`), `FRAMES_IN_FLIGHT = 2`, ReBAR / `VK_QUEUE_TRANSFER_BIT` probing, write-only SIMD `UploadRing[2]`, split BDA tables (`GpuInstanceXform`, `GpuInstanceMeta`, `GpuMeshAsset`), and `shaders/scene_scatter.slang`.
- **Sirius GI:** lossless invertible 64-bit spatial key (`floor()`), 2-choice `fmix64` bucket hashing, bounded 4-peel wave-coalesced lookup, lock-free `cs_sirius_update` (2-choice LRU + temporal EMA + `>= 1` bin floor) and `cs_sirius_invalidate` (`DirtyWorldAabb[]` soft decay), 9/9 `spirv-val`-clean SPIR-V modules.
- **Cross-platform PAL (`pal/` + `deps/stolas/pal/`):** native Wayland (`stolas_wayland.c`) with XCB fallback (`stolas_xcb.c`), Win32 input/DPI/file I/O (`pal/pal_win32.c`), 16-thread lock-free `JobPool` (`stolas_jobs.c`), typed `192 B` `MalphasFrameState` + `32 B` `MalphasHostIoTable`, `2 MiB` (`65,536` cells) Sirius VRAM, `16,384` UI primitive capacity, and `pick_drain_frames` race-free `0.0%` idle wait.
- **Malphas Workbench (`runtime/workbench/`):** dockable layout on `malphas_ui`, dark/light themes with selectable accent, DFS scene tree (`REL_CHILDOF`), `FieldDesc` inspector, 3D viewport camera + translation gizmos, snapshot undo/redo, Play-in-Editor sandbox, and `.mscene` save/load via `MalphasHostIoTable` — with `0` bytes in `runtime/player/entry_player.mojo`.

### Exit Gates *(Verified)*
- `python3 scripts/check_standalone_packages.py`: **10/10 PASS** (`math`, `vfs`, `input`, `ui`, `phx_audio`, `sirius`, `ecs`, `physics`, `animation`, `render_graph`).
- `python3 scripts/check_hygiene.py`: **0** size, layering, freestanding, link, or nomenclature errors (`0` warnings).
- `python3 scripts/verify_abi.py --compile-pal`: **PASS** (Linux Clang/GCC and Win64 MSVC `-Werror`/`/WX`, ASan/UBSan 16-thread `test_pal_stress`, `< 0.001%` stratified and `< 0.01%` R2 Sirius furnace bias).
- `pixi run test`, `pixi run build-shaders`, `pixi run build-editor`, `pixi run build-player` (`0` editor symbols in player), and 24/24 `Float64` checksum benchmark parity (`tests/test_subsystems.mojo`, Benchmarks `#01`–`#24`).

---

## Phase 2A — Offline glTF/GLB + KTX2 Baker, TLSF Allocator, Render Graph, Hi-Z & Async Streaming *(Shipped)*

### Shipped in This Milestone
- **Offline glTF 2.0 / GLB Asset Baker (`scripts/malphas_baker.py`):** Stdlib-only offline CLI parsing real `.glb` and `.gltf` 2.0 scenes, generating smooth vertex normals & tangents, 64-vertex/124-triangle spatial meshlet clusters, and PBR metallic-roughness + emissive materials into 64B-aligned `.mmesh` (`MMSH0001`), `.mmat` (`MMAT0001`), and canonical `MPAK0001` `.mpak` archives bit-compatible with `packages/vfs/archive.mojo` (`pixi run bake-showcase`).
- **C11 TLSF VRAM Allocator (`deps/stolas/pal/stolas_vk_alloc.c`):** Pure C11 Two-Level Segregated Fit GPU sub-allocator (`50`-cycle churn, `0` leaks) replacing per-resource `vkAllocateMemory` calls (zero C++ VMA dependency).
- **Declarative Render Graph (`modules/renderer/`, `pal/vk_graph.c`):** Compiles 10–11 frame passes into minimal Vulkan 1.3 `synchronization2` (`VkDependencyInfo`) barriers with dead-pass culling, transient VRAM aliasing (`33%` reduction verified), GPU pass timestamps, and global `UPDATE_AFTER_BIND` bindless descriptors.
- **2-Phase Hi-Z Indirect GPU Culling (`shaders/hiz_build.slang`, `shaders/cull_hiz.slang`):** Compute frustum + two-phase Hi-Z occlusion culling emitting multi-mesh `vkCmdDrawIndexedIndirectCount` draws (`<= 2` CPU indirect calls/frame).
- **Multi-Mesh BDA Pool, Global Bindless Mipmapped PBR Textures & Real Multi-Bounce Sirius GI (`pal/vk_mesh.c`, `pal/vk_tex.c`, `shaders/visibility.slang`, `shaders/sirius_guide.slang`):** Streams baked `.mpak` meshes, PBR material tables, and full mipmapped `MTEX0001` RGBA8_SRGB/UNORM textures (`20` textures in `showcase.mpak`) into TLSF VRAM + global `UPDATE_AFTER_BIND` bindless descriptors; resolves exact per-pixel perspective-correct barycentric world position/normals/tangents + analytic UV gradients (`SampleGrad`, zero Visibility Buffer triangle-edge mip halos), Cook-Torrance GGX PBR + soft shadows + ACES Filmic sRGB, and real surface multi-bounce Sirius GI with `N_geom` trilinear spatial + adaptive curved-surface bilinear normal filtering.
- **Benchmark `#25`.** Verify 100,000 active instances and report culling, visibility raster and frame times at the observed resolution in [GPU results](../bench/GPU_RESULTS.md).

- **BC7/ASTC KTX2 Block Compression & Async `.mpak` Streaming (`pal/vk_tex.c`, `pal/pal_stream.c`, `scripts/malphas_baker.py`):** Offline Khronos BC7 Mode 6 + KTX2 encoder alongside `MTEX0001`, native `VK_FORMAT_BC7_SRGB/UNORM_BLOCK` & `ASTC_4x4` GPU upload with hardware feature probing (`pal/vk_device.c`), and non-blocking async `.mpak` streaming (`pal/pal_stream.c`: Linux kernel `io_uring` direct syscall + POSIX fallback + Win32 `FILE_FLAG_OVERLAPPED`, verified `0` leaks over 50 load/unload cycles under ASan/UBSan).
- **Native Win32 Swapchain (`pal/vk_win32.c`, `pal/pal_win32.c`):** Full Vulkan 1.3 renderer and `VK_KHR_win32_surface` swapchain compiled under Win64 MSVC `/W4 /WX`. *(Remaining platform backlog: Android `VK_KHR_android_surface` and macOS MoltenVK swapchains.)*

### Exit Gates
- Baking and async-streaming a `>= 1M`-triangle glTF scene (Sponza/Bistro) loads warm from NVMe in `< 250 ms` (`< 2 ms` peak main-thread hitch) with `0` byte growth across 50 load/unload cycles.
- Opaque geometry pass submits `<= 2` CPU indirect calls; combined 2-phase Hi-Z culling + Visibility Buffer raster runs in `< 1.0 ms` at `1440p` on mid-range desktop GPU with `0` Vulkan validation warnings on Linux (Wayland + XCB) and Win32.

---

## Phase 2B — Experimental Opt-In: Hybrid GPU-Resident ECS (`GPU_SWARM`) *(Shipped)*

### Shipped in This Milestone
- **Explicit Dual-Residency Model (Opt-In, Verified Zero Cost When Unused):** `RESIDENCY_CPU_HOT` remains the default; opt-in `--swarm N` (`pal/vk_swarm.c`, `shaders/gpu_swarm.slang`) allocates 3× `float4` SoA BDA buffers (`pos_scale`, `vel_phase`, `meta`) dynamically in TLSF VRAM and inserts the `GpuSwarmStep` Render Graph pass only when `swarm_count > 0` (strictly `0 B` VRAM and `0` dispatches at `swarm=0`, verified by `bench/run_gpu_bench.py`).
- **Portable Vulkan 1.3 Compute & Direct Hi-Z/VisBuffer Integration:** `cs_swarm_init` + `cs_swarm_step` write `GpuInstanceXform` (64 B) + `GpuInstanceMeta` (16 B) directly in VRAM (no CPU round-trip) with `VIS_ENTITY_GPU_SWARM_BIT` (`bit 31`) entity IDs feeding directly into 2-phase Hi-Z indirect culling, Visibility Buffer resolve, and zero-latency Bit-31 picking (`0x8009A06F` verified at `1,000,000` entities).
- **Benchmark `#27`.** Check swarm buffer state and compute pass presence from zero to one million entities. Verify that a pick maps to an active swarm slot.

- **Dynamic GPU Lifecycle & Non-Blocking CPU Coupling (`pal/vk_swarm.c`, `shaders/gpu_swarm.slang`):** O(1) `alive_bitset` + atomic GPU free-list + frame-budgeted incremental compaction/recycling (`64 B` `GpuSwarmControl64`) and double-buffered `HOST_VISIBLE | HOST_COHERENT | HOST_CACHED` `N+1` `GpuToCpuEventRing` (`32 B` `GpuSwarmEvent32`, `0` WC BAR reads, live-verified at `100k` entities on RTX 3070 Ti).

### Exit Gates
- `RESIDENCY_CPU_HOT`-only worlds show `0.0%` regression across Benchmarks `#01`–`#25` and `0` GPU swarm allocations.
- Benchmark `#27` simulates and renders `1,000,000` `GPU_SWARM` entities at `<= 2.0 ms` GPU compute time with p99 spike `< 0.3 ms` under sustained spawn/despawn churn; all 3 transfer tiers pass validation with `0` WC BAR reads and `0` sync stalls.

---

## Phase 3 — Full Sirius Multi-Bounce Ray/SDF GI *(Shipped)*

### Shipped Deliverables
- **PBR Visibility Buffer Resolve (`shaders/visibility.slang`, `pal/vk_tex.c`, `scripts/malphas_baker.py`):** Exact perspective-correct barycentric world position/normal/tangent + analytic screen-space UV gradients (`SampleGrad`, zero triangle-edge mip halos), Cook-Torrance GGX metallic-roughness BRDF, tangent normal mapping, and global `UPDATE_AFTER_BIND` bindless mipmapped `MTEX0001` sampling — including full glTF 2.0 node hierarchy `T*R*S` + embedded PNG/JPEG PBR texture extraction (verified on Khronos `DamagedHelmet.glb`).
- **Tier 1 Hardware `VK_KHR_acceleration_structure` + `VK_KHR_ray_query` (`pal/vk_rt.c`, `shaders/rt_tlas_instances.slang`, `shaders/sirius_guide.slang`, `shaders/sirius_restir.slang`, `shaders/visibility.slang`):** Builds hardware BLASes directly from the TLSF BDA mesh pool (zero duplicate vertices), runs GPU-driven per-frame `TlasBuild` (`54.3 us`), and traces real per-triangle hardware RT sun shadows and multi-bounce Sirius GI secondary rays, with automatic Tier 0 fallback (`MALPHAS_DISABLE_RT=1` or non-RT GPUs).
- **Tier 0 (`SPEC_HW_RAY_QUERY = 0`) Incremental Global SDF Clipmap (`packages/sirius/sdf_clipmap.mojo`, `shaders/sdf_clipmap.slang`, `pal/vk_sirius.c`):** `64 B` `SdfClipmapHeader` + `128^3` 3-cascade SNORM8 volume (`6.0 MiB` VRAM, rotating Z-slice incremental rebuilds) supporting hardware-free sphere-tracing on non-RT and mobile GPUs.
- **ReSTIR DI + Guided ReSTIR PT & Spatiotemporal Variance-Guided Denoiser (`packages/sirius/restir.mojo`, `shaders/sirius_restir.slang`, `shaders/sirius_denoise.slang`, `pal/vk_sirius.c`):** Binary-compatible 32 B `SiriusReservoir` ping-pong temporal resampling (`M <= 20`) steered by 32 B `LightGuideCell` (`4x4` Clarberg + defensive MIS, zero-cost `SPEC_SIRIUS_GUIDING = 0` specialization constant), 16 B `DenoiseMomentState` spatiotemporal variance tracking, 3×3 À-Trous bilateral edge-stopping denoiser writing to a global bindless `R16G16B16A16_SFLOAT` slot, and Benchmark `#26` (`>= 1.5x` equal-time MSE reduction over unguided path tracing) verified in `tests/test_sirius_standalone.mojo`.

### Exit Gates
- White-furnace relative bias `< 0.001%` (stratified) / `< 0.01%` (R2), spherical PDF integral $= 1.0 \pm 10^{-5}$, and `0` `NaN`/`Inf` pixels across a 10,000-frame soak test.
- `SPEC_SIRIUS_GUIDING = 0` compiles out guiding reads with bit-identical unguided output and zero overhead.
- Benchmark `#26` achieves `>= 1.5x` equal-time MSE reduction over unguided path tracing on indirect-dominant dynamic scenes within `<= 4.5 ms` GI GPU budget at `1080p` internal resolution.

---

## Phase 4 — Advanced Workbench & Assets *(Shipped)*

### Shipped in This Milestone
- **Full 3D Gizmos (`runtime/workbench/gizmos.mojo`):** Mode-distinct 3D viewport gizmos all routed strictly through `EditorCommand` (`CMD_SET_TRANSFORM` + Undo coalescing + live drag readout): Move (chevron arrowheads + dual-axis XY/XZ/YZ plane quads), Rotate (3 depth-cued 3D circular gimbal rings, 45° ticks, trackball rim, screen-space `atan2` angular drag with `Shift` fine / `Ctrl` 15° snap), and Scale (sharp cube handles per axis + center uniform-scale cube).
- **Asset Browser over `malphas_vfs` (`runtime/workbench/asset_browser.mojo`):** Collapsible tabbed bottom drawer (`Console` | `Assets`, `B` / `Ctrl+3`) inspecting live `MPAK0001` archives via `HostIoTable` + `mpak_load_via_io` (zero resident RAM kept), category filters (`All`, `Meshes`, `Orbs`, `Studio`), GPU pool readouts, and 1-click prefab instantiation via bilingual `CMD_SPAWN`.
- **Offline `1024x1024` SDF Font & 58-Icon Atlas (`deps/stolas/scripts/bake_ui_atlas.py` -> `deps/stolas/assets/ui_atlas.mui`):** Compact `1.0 MiB` R8 `MUIA0001` Euclidean SDF atlas baking `FiraSans-Medium` proportional text + tabular numeric glyphs and 58 uniform-stroke technical icons (including `ICON_BRAND` Raven-Architect M mark), loaded via `HostIoTable` with zero runtime font library dependencies and automatic `512x512` embedded standalone fallback.
- **GPU Kawase Frosted-Glass Backdrop Blur & Hover Proximity Reveal (`deps/stolas/shaders/ui_blur.slang`, `deps/stolas/shaders/ui_sdf.slang`, `deps/stolas/src/ui/theme.mojo`):** 1/4-res `vkCmdBlitImage` + Kawase compute blur (`g_ui_backdrop`) behind floating overlays, cursor-tracking GPU hover proximity reveal lighting, Obsidian Dark & Alabaster Stone Light themes with Sirius Emerald default accent, and Blender-authored 11-mesh / `26,884`-tri showcase (`assets/malphas_sanctum.glb`, baked without Blender in CI).
- **Live Vulkan 1.3 GPU Timestamp & Planar ECS Profiler HUD (`pal/malphas_abi.h`, `pal/vk_graph.c`, `runtime/workbench/profiler_overlay.mojo`):** Typed 128B `MalphasGpuTelemetry` ABI (`MalphasFrameState.gpu_telemetry_ptr` preserving strict 192B size) streaming real hardware Vulkan 1.3 per-pass timestamps (`TlasBuild`, `HiZCull`, `VisRaster`, `HiZBuild`, `SiriusGI`, `Resolve+UI`, `GpuSwarm`), TLSF VRAM allocation/block bars, Hi-Z culling counts, RT Tier-1 BLAS badges, and Planar ECS stats into a compact frosted-glass telemetry pill that expands into the full HUD (`P`) while preserving `0.0%` idle wait.

- **Drag-and-Drop Viewport Ghost Previews & Live `EcsSchedule` DAG Wave Visualizer (`runtime/workbench/asset_browser.mojo`, `runtime/workbench/profiler_overlay.mojo`):** Dragging any card from the Asset Browser into the 3D/2D viewport projects a live 3D wireframe placement footprint + floating cursor pill and commits via bilingual `CMD_SPAWN` + Undo; the expanded Profiler HUD (`P`) compiles and visualizes the live `EcsSchedule` conflict-free parallel DAG waves (`W0..Wn`).

### Exit Gates
- `0.00 ms` CPU UI work when `ch3_editor == 0` and `pick_drain_frames == 0`; entire Workbench UI renders in a single instanced draw call.
- Sharp subpixel MTSDF text across `0.5x`–`4.0x` DPI scale; `500`-step randomized Undo/Redo fuzz test across planar, `STORAGE_TABLE_PLANAR_SOA`, cold, sparse, and M:N relations restores byte-identical binary snapshot state.

---

## Phase 5 — Action/Axis Input, SoA Physics, Phoenix Spatial Audio & `.mpak` Shipping *(Shipped)*

### Deliverables
- **Action/Axis Input (`packages/input/` — `malphas_input`, 0 internal deps):** Context-layered bindings across keyboard and mouse (over 16-byte Stolas/Malphas `InputEvent` stream) with chords, 1D/2D axes, deadzones, input buffering, and live rebinding.
- **Freestanding SoA Rigid-Body Physics (`packages/physics/` — `malphas_physics`, `math` only):** 64B-aligned Planar SoA rigid-body simulation (Sphere, Box, Capsule, StaticPlane; SIMD broadphase, Sequential Impulse solver with Baumgarte stabilization and Coulomb friction, raycasts/sphere-casts, sleeping islands) with bulk 64B SoA ECS sync honoring `ch0_xform` dirty masks so **sleeping bodies consume 0 CPU sync cycles**, plus live Play-in-Editor Workbench simulation.
- **Spatial Audio & Physical Room Acoustics (`deps/phoenix` `phx_audio` + `phx_vk_fdtd`):** Zero-heap freestanding Mojo RT audio engine + C11 PipeWire/ALSA/WASAPI `dlopen` PAL (`phx_audio_abi.h`, `<= 4` scalar args, zero `miniaudio`) driving 3D FOA/HRTF spatial voices, DAW bus mixing, and 2D/3D Vulkan FDTD room impulse-response baking from `.mpak` scene geometry.
- **Player restart.** The Linux C lifecycle test covers duplicate initialization, live reload, conflicting world pointers and a fresh start after shutdown with balanced page allocations.
- **Standalone `.mpak` Shipping Bundles (`scripts/malphas_baker.py` + `pal/`):** Extends `malphas_vfs` `.mpak` archives with zstd frame compression, SHA-256 integrity manifests, and memory-mapped PAL loading to produce distributable player bundles with strictly **0 bytes of `runtime/workbench/`** and zero Mojo SDK requirement.

### Exit Gates
- `10,000` active rigid bodies step and synchronize bidirectionally with ECS (`100,000` sleeping bodies incur `0` sync writes) with `0` leaks and deterministic stacking/raycast parity.
- `64` concurrent FOA/HRTF spatial audio voices stream via `phx_audio` with `0` buffer underruns during asset streaming and physics bursts.
- Both POSIX archives exercise Player initialization, one tick and shutdown through their extracted launchers. Linux checks the runtime dependencies of both the PAL and Player. Windows uses a separate PAL probe.

---

## Phase 6 — Scene benchmarks and platform support

### Shipped in This Milestone
- **AAA Scene Capacity Scaling (`pal/vk_internal.h`, `pal/vk_mesh.*`, `pal/vk_rt.*`, `pal/vk_tex.*`, `shaders/*.slang`):** Scaled heap-allocated GPU resource pools to `2,048` unique meshes/BLASes, `512` PBR materials, `2,048` bindless textures, `8,192` TLAS instances, `1 GiB` `.mpak` archives, and 10-bit `material_id` (`prim_id[21:0] | material_id[9:0] << 22`) in the Visibility Buffer with zero stack blowup.
- **glTF 2.0 KTX2 Passthrough, `ALPHA_MASK` Cutout & True Instancing (`scripts/malphas_baker.py`, `pal/vk_mesh.c`, `pal/vk_tex.c`, `shaders/visibility.slang`):** Added `KHR_texture_basisu` zero-reencode KTX2 passthrough, per-material `ALPHA_MASK`/`alphaCutoff`/`doubleSided` (`materials_flags.bin`) cutout discard in the Visibility Buffer pass, and `--instanced` scene deduplication emitting `MINST001` (`instances.minst`, `64 B` `MinstRecord64`).
- **Display-Less Vulkan 1.3 Offscreen Renderer (`pal/vk_device.c`, `pal/vk_renderer.c`, `pal/pal_posix.c`):** Added `malphas_vk_renderer_create_headless` (`--headless-render --width W --height H`) bypassing Wayland/XCB/`VK_KHR_swapchain` entirely to run full Tier-1 RT + Sirius GI + Workbench/Player benchmarks on headless cloud/server GPUs (e.g., Google Colab NVIDIA L4 24 GB) — live-verified at `1920x1080` (`3.62 ms`) and `1280x720` player (`2.38 ms`) with `WAYLAND_DISPLAY` and `DISPLAY` unset.
- **Android Vulkan:** [Offscreen rendering on Adreno 830](../bench/ANDROID.md) covers the hardware ray-query and SDF paths. Test a native surface, suspend and resume, audio and touch separately.

- **Amazon Lumberyard Bistro Exterior 3-Camera Benchmark (`scripts/fetch_bistro.py`, `pal/pal_bench.{h,c}`, `pal/vk_mesh.c`, `bench/run_bistro_bench.py`, `bench/colab_l4_bistro.sh`):** Ephemeral CC-BY 4.0 downloader + 12-thread Khronos `ktx` mipmapped BC7 transcoder (`bench/.cache/bistro/bistro_exterior.mpak`, `447.8 MiB`), runtime `MINST001` instanced scene seeding (`1,591` instances/BLASes, `2,829,226` tris, `132` materials, `264` BC7 KTX2 textures uploaded in 10 batched GPU submits), Bevy-compatible quaternion camera (`--cam-quat`) + sun (`--sun`) + atmospheric gradient `--outdoor-sky` + leaf-accurate RT `ALPHA_MASK` shadows (`CANDIDATE_NON_OPAQUE_TRIANGLE`) + per-frame GPU timestamp percentile stats (`BENCH_SUMMARY`). GPU pass durations and Linux frame intervals are reported separately ([`bench/BISTRO_RESULTS.md`](../bench/BISTRO_RESULTS.md)).
- **Shader/PAL Technical Debt Hardening:** Pinned `shader-slang ==2026.14` (eliminates upstream `2026.24` `E99998` ICE), split monolithic shaders into `scene_common.slang` + `visibility.slang` + `visibility_resolve.slang` + `sirius_guide.slang` under the `<= 800` lines/file hygiene gate, gated studio-only shader paths behind `SIRIUS_FLAG_SMALL_STUDIO`, extracted `pal/vk_swapchain.c` + `pal/vk_pipeline_types.h` + `packages/ecs/world_layout.mojo` + `runtime/workbench/state_fmt.mojo`, eliminated redundant default `.mpak` loads, added Win32 `--headless-render`/`pal_bench` parity, and added ASan/UBSan `pal_bench` unit tests.

- **Android Player startup.** Require the complete core lifecycle before accepting a session. Propagate a failed tick without counting a frame. APK packaging and physical-device tests remain pending.
- **4-OS Multiplatform Production PAL (Linux, Windows, macOS, Android):** Unlocked the entire portable Vulkan 1.3/1.2 renderer (`pal/vk_*.c`) across all 4 OSes (`pal/vk_surfaces.c` with `VK_KHR_android_surface`, `VK_EXT_metal_surface`, `VK_KHR_portability_subset`, and Vulkan 1.2 KHR feature fallback), added ARC Objective-C Cocoa + `CAMetalLayer` windowing (`pal/pal_macos_win.{h,m}`), upgraded Android ARM64 NDK API 31+ PAL + CMake + cross-link (`pal/pal_android.{h,c}`, `android/CMakeLists.txt`, `scripts/build_android_pal.py` -> `228.5 KiB` `libmalphas_android_pal.so`), added Win64 relocatable `.zip` packaging (`package_dist.py --win64-zip`), and enabled a 4-OS GitHub Actions CI matrix (`ubuntu-latest` Linux + Android NDK, `windows-latest` MSVC `/W4 /WX`, `macos-latest` Apple Silicon ARM64).
- **Local lights.** Each frame the Player packs up to 256 enabled `SceneLight` components. The active opaque shader iterates the list. Only the sun uses a dedicated shadow pass. See the [renderer](ARCHITECTURE.md).
  - The optional `rhi_sync_lights_and_env_counts` call reports requested, packed and discarded lights. Tests cover zero, one, 16, 64, 256 and overflow at 257. Measure light selection separately from shading. Test lists per tile or cluster with dense and sparse scenes.
  - Add animated light transforms and editable ECS light entities to the [static glTF import](../bench/LIGHTS.md). Extend the [local shadow test](../bench/LIGHTS.md) to cover the SDF fallback and stable light selection beyond six shadow rays. Measure the cost separately from the unshadowed grid.
- **Data-Oriented Workbench UX/UI Redesign (`runtime/workbench/docking.mojo`, `runtime/workbench/scene_tree.mojo`, `runtime/workbench/inspector.mojo`, `runtime/workbench/command_palette.mojo`):** Replaced top-left text wordmark with interactive minimalist Raven emblem File/App dropdown menu; added Dual-Lens Scene Outliner (`All | Mesh | Light | Cam | Dyn` component filter chips + 11-item Quick-Create popover dispatching `CMD_SPAWN_PRIMITIVE`); upgraded Inspector with archetype signature header, 1-click Reset Position, component-specific icons, and unified `+ Add / Toggle Component` popover; added bilingual `Ctrl+K` Command Palette; added smooth ease-out camera focus settling cleanly to `0.0%` CPU/GPU idle wait; enforced strict semantic cursor invariant (`CURSOR_DEFAULT` over 3D viewport).
- **Production SoA Physics & Keyframe Animation (`packages/physics/constraints.mojo`, `packages/ecs/keyframes.mojo`, `runtime/workbench/play_session.mojo`):** Added `Fixed`/`Distance`/`Hinge` joint pool & Gauss-Seidel solver, `BODY_FLAG_TRIGGER` + `PhysicsEvent` collision/trigger buffer, deterministic `PhysicsFixedStepper` accumulator with smooth visual transform interpolation, `physics_spherecast`, Möller–Trumbore `TriMesh` raycast & closest-point sphere penetration resolver, PIE viewport collider debug wireframe overlay, and freestanding `ScalarKeyframe` / `TransformKeyframe` curves (`Step`, `Linear`, `EaseInOut`, `CubicHermite`; `Clamp`/`Loop`/`PingPong`) driving ECS transforms directly.
- **Additional GPU scenes**
  - **Intel Sponza 2022.** Record the [three camera results](../bench/SPONZA2022_RESULTS.md) separately from the optional swarm stress case.
  - **Emissive hall.** The default command builds a procedural scene. Keep external assets separate. Verify the number of indexed triangles before comparing [results](../bench/ZERODAY_RESULTS.md).

---

## Phase 7 — Sirius Render Core (4-PR Visual Leap) *(Shipped)*

### Shipped in This Milestone
- **PR-1 `SiriusCore` (`pal/vk_post.{h,c}`, `shaders/motion_gbuf.slang`, `shaders/tonemap_post.slang`):** Expanded Render Graph (`64` resources, `256` accesses/barriers, multi-stage reader sync), zero-ABI-churn `FrameExt320GPU` (`320 B`), full-res linear HDR `B10G11R11_UFLOAT_PACK32`, jitter-free `R16G16_SFLOAT` motion vectors, double-buffered half-res `R32_UINT` packed G-Buffer, true camera-unprojected physical Rayleigh/Mie sky, Turquin (2019) multi-scattering GGX energy compensation, and full-strength `1.0x` MikkTSpace normal mapping (`0 B` ABI cost).
- **PR-2 `SiriusGI` (`pal/vk_sirius.c`, `shaders/sirius_restir.slang`, `shaders/sirius_denoise.slang`):** Fixed solid-angle PDF normalization and reservoir energy conservation, added O(N) host **Vose Alias Table** builder + O(1) GPU 10K+ emissive triangle RIS (`M=8`, unbiased estimator), `ALPHA_MASK` secondary/visibility rays with bindless albedo + sun NEE + Sirius World Cache infinite bounce, motion-reprojected temporal + 4-tap R2 spatial reuse, 3-pass SVGF À-Trous denoiser with packed 8B fp16 moments, and viewport-exact `2x2` joint bilateral upsampling.

- **PR-3 `SiriusSpecular` (`pal/vk_specular.{h,c}`, `shaders/shadow_ao.slang`, `shaders/specular_rt.slang`, `shaders/forward_alpha.slang`):** Half-res 1-ray spatiotemporal blue-noise Vogel-disk area sun shadows (`TMax=256m`, `ALPHA_MASK`) + 1-ray `1.75m` RTAO (Tier-1) / 4-dir Hi-Z GTAO (Tier-0) + 3x3 bilateral filter, roughness-gated (`<= 0.65`) Heitz (2018) GGX VNDF RT / 24-step Hi-Z SSR reflections with roughness-adaptive 5x5 denoiser preserving sharp mirrors (`< 0.07`), and RayQuery-free high-occupancy `ResolveOpaque`.
- **PR-4 `SiriusPost` (`pal/vk_taa_post.{h,c}`, `shaders/taa.slang`, `shaders/bloom.slang`, `shaders/exposure.slang`, `shaders/volumetrics.slang`):** Halton(2,3) 16-sample camera jitter, near-plane clipped Visibility Buffer Möller–Trumbore barycentric safety (`compute_vis_bary_safe`), `1080p` `B10G11R11` TAA (3x3 closest-depth velocity dilation, 5-tap Catmull-Rom history, Karis-weighted `YCoCg` variance clip), 5-mip Dual-Filter Kawase physical bloom (Karis firefly suppression + additive tent upsample), 256-bin trimmed log-luminance auto-exposure with multiplicative EV compensation, `270p` Henyey-Greenstein (`g=0.72`) volumetric sun shafts, and R2 dithering.
- **Scene measurements.** Report [Bistro](../bench/BISTRO_RESULTS.md), [Sponza](../bench/SPONZA2022_RESULTS.md) and the [synthetic emissive hall](../bench/ZERODAY_RESULTS.md) with separate GPU pass sums and frame intervals.
- **SDF coverage.** Volumetrics, shadowing and indirect lighting read the same signed clipmap bytes. The [regional builder and GPU probe](../bench/SCENES.md#sdf-coverage) cover slots beyond the former 48-instance limit. Compare the analytic proxies against triangle visibility at reference points, including openings and thin occluders, before claiming equivalent quality.
- **Cross-engine validation.** Check fixed exposure, a neutral material, zero sun, shared shadows and imported material coverage before timing. Separate a matched rendering profile from each engine's native defaults. Keep the original frames and loss cases alongside the measurements.

---

## Phase 8 — Standalone Mojo Packages, Skeletal Skinning, Forward Alpha Glass & HDRI IBL *(Shipped)*

### Shipped in This Milestone
- **10/10 Standalone Mojo Packages & Zero-FFI Ergonomics (`packages/animation/`, `packages/render_graph/`, `packages/math/`, `packages/physics/`, `packages/ecs/`, `scripts/check_standalone_packages.py`):** Extracted `malphas_animation` (Layer 1: `SkeletonAsset` + `Mat3x4` Inverse Bind Matrices, SoA `AnimClipAsset`, Hermite/Ease/Linear curves, crossfade/`BoneMask`/additive blending, loop-continuous root motion, zero-heap `AnimStateMachine`, analytic Two-Bone & LookAt IK) and `malphas_render_graph` (Layer 0: pure Vulkan 1.3 `synchronization2` DAG compiler); added zero-FFI `List[UInt8]` buffer-backed init to `malphas_physics` & `malphas_animation`, full scalar `Vec2f`/`Vec3f`/`Quat`/`Mat3x4` operators to `malphas_math`, and Mojo-native nomenclature enforcement (`10/10` `.mojoc` packages compiled under `--Werror`).
- **glTF 2.0 Skeletal Skinning & Animation Baker + GPU LBS (`scripts/malphas_baker.py`, `pal/vk_skin.{h,c}`, `shaders/skinning.slang`):** Parses glTF `skins` (`joints`, `inverseBindMatrices`), `JOINTS_0`/`WEIGHTS_0` -> `MSKIN001` (`skin/*.mskin`), and `animations` -> `MANIM001` (`anim/0.manim`); evaluates bone hierarchies + keyframes per frame and dispatches GPU Linear Blend Skinning compute directly into live `GpuMeshAsset` vertex buffers feeding the Visibility Buffer.
- **Sorted Forward Alpha Translucent/Glass Queue (`scripts/malphas_baker.py`, `pal/vk_mesh.c`, `pal/vk_specular.c`, `shaders/cull_hiz.slang`, `shaders/forward_alpha.slang`):** Bakes `alphaMode == "BLEND"` and `KHR_materials_transmission` (`MAT_FLAG_ALPHA_BLEND = 16`), excludes translucent instances from opaque Hi-Z/VisBuffer passes, sorts back-to-front per frame (zero heap allocations), and blends over `hdr_scene` against read-only `D32_SFLOAT` depth with Beer-Lambert absorption, Fresnel Schlick, GGX sun specular, and IBL reflections.
- **HDRI Equirectangular IBL (`pal/vk_ibl.{h,c}`, `shaders/ibl_prefilter.slang`, `pal/pal_bench.{h,c}`):** Pure C11 Radiance `.hdr` (RGBE RLE + uncompressed) loader plus procedural `--hdri studio`, GPU 6-mip GGX Hammersley prefilter (`512x256` `RGBA16F`), wired into `visibility_resolve.slang`, `specular_rt.slang`, and `forward_alpha.slang` (`47/47` validated SPIR-V 1.5 modules, `0` Vulkan validation errors).

- **Dynamic Skinned BLAS Refit, Screen-Space Refraction & `malphas_math`/`malphas_physics` Upgrades (`pal/vk_rt.c`, `pal/vk_skin.c`, `pal/vk_specular.c`, `shaders/forward_alpha.slang`, `packages/math/mat4.mojo`, `packages/physics/character.mojo`):** Added GPU `VK_BUILD_ACCELERATION_STRUCTURE_MODE_UPDATE_KHR` BLAS refit after `skinning.comp.spv` (live deformed HW RT shadows & reflections), external Mojo `malphas_animation` bone-palette bridge (`malphas_vk_renderer_set_skin_palette`), zero-VRAM half-res screen-space IOR 1.5 refraction with subtle RGB dispersion in `forward_alpha.slang`, `Vec4f`/`Mat4f`/`Quat.slerp`/`smoothstep_f32` in `malphas_math`, and continuous CCD sphere sweep (`physics_sweep_sphere`) + 3D collide-and-slide auto-step `CharacterController` (`physics_move_character`) in `malphas_physics`.

- **Core-Driven Skeletal Animation (`pal/malphas_abi.h`, `pal/vk_skin.c`, `modules/anim_runtime/skin_runtime.mojo`):** `MalphasHostIoTable.reserved1` becomes `render_table_ptr` -> `64 B` `MalphasHostRenderTable` (`skin_slot_count`, `skin_describe` -> `96 B` `MalphasSkinDesc`, `skin_set_palette`, `skin_generation`) with zero size change; the Mojo core now samples baked clips with `malphas_animation`, exposes `skin_runtime_sample_pose` / `skin_runtime_submit_pose` for IK and procedural bones, uploads palettes every frame from Player and Workbench, and keeps skinned scenes out of the idle gate. `malphas_animation` pose access is now freestanding (no bounds-check `fprintf` pulled into `libmalphas_core`).

- **Multi-Clip Crossfade Blending, GPU Morph Targets (`MMORP001`) & Bilingual Workbench Animation Controls (`scripts/malphas_baker.py`, `pal/malphas_abi.h`, `pal/vk_skin.{h,c}`, `shaders/skinning.slang`, `modules/anim_runtime/skin_runtime.mojo`, `runtime/workbench/{commands,ai_bridge,inspector}.mojo`):** Baker exports up to 16 glTF animation clips (`anim/0..15.manim`) and up to 8 mesh morph targets (`MMORP001` `morph/*.mmorph` with position + normal deltas + default weights); `MalphasHostRenderTable` gains `skin_set_morph_weights` and `MalphasAnimClipDesc` (`40 B`) with zero ABI struct size churn; `shaders/skinning.slang` (`SkinPush128`) applies additive GPU morph targets prior to optional 4-bone LBS (supporting both skinned+morphed and morph-only meshes, inheriting Dynamic BLAS Refit for RT shadows/reflections); `SkinRuntime` adds smooth crossfade blending (`anim_pose_blend`) and dirty morph-weight upload; Workbench Inspector & AI agents share bilingual `CMD_SET_ANIM` (`set_animation`) for play/pause, speed, clip crossfade, and morph target weights.

- **Per-Slot `AnimStateMachine`, Partial-Body `BoneMask`/Additive Layers, Analytic IK & ECS `SceneAnimator` (`modules/anim_runtime/skin_anim_graph.mojo`, `modules/anim_runtime/skin_runtime.mojo`, `modules/scene/scene_components.mojo`, `deps/stolas`):** Wired zero-heap `AnimStateMachine` (triggers + exit-time transitions + crossfade), `BoneMask` partial-body & additive layers, analytic Two-Bone IK and clamped LookAt IK directly into `SkinRuntime`'s single host-page block; added 64B Planar SoA ECS component `SceneAnimator` synced every frame by Player & Workbench (and attachable via Inspector `+ Add / Toggle Component` or bilingual `CMD_ATTACH_SCENE_COMP` / `CMD_SET_ANIM`); bumped `deps/stolas` with the `JobPool` generation-barrier race fix verified under ThreadSanitizer & ARM64 macOS CI.

- **Three-Root Architecture (`packages/`, `modules/`, `runtime/`) & Multi-Language C11 ABI SDK (`sdk/`):** Separated standalone libraries (`packages/`), opt-in engine bridges (`modules/{scene,renderer,anim_runtime,audio}`), and composition (`runtime/{abi,player,workbench}`); shipped freestanding `libmalphas_ecs.so` (~102 KiB) and `libmalphas_physics.so` (~40 KiB) with pure `<stdint.h>` headers (`sdk/include/`), `pkg-config` descriptors, zero-copy 64B-aligned Planar SoA slab views (`MecsSlabView`, `MphysSoaView`), and verified C11, Python/NumPy, and Rust external consumers in CI (`pixi run test-sdk`).

- **C11 SDK storage.** Caller-supplied Physics storage covers the handle and aligned arrays. The C11 consumer exercises short buffers and partial ECS queries. Rust and Python size view arrays with a count query.

- **Linux SDK alpha.** `pixi run package-sdk` builds and verifies a standalone x86-64-v3 archive. Release publication and testing by external projects remain pending.

### Future Horizon (Post-Phase 8)
- **Real Character Showcase & Automated Visual Regression Suite:** CC0 rigged glTF character + Poly Haven `.hdr` showcase with automated PSNR/SSIM visual regression diffs.
- **Android APK Wrapper, Physical macOS/Win32 GPU Soak & Networking:** Gradle/APK packaging around `libmalphas_android_pal.so`, physical hardware soak testing on macOS MoltenVK & Windows 11 Vulkan 1.3, and rollback/snapshot multiplayer replication.
