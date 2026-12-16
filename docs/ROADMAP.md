# Engine Roadmap

Milestone plan for Malphas Engine. Milestones are ordered by the dominant end-to-end frame cost across CPU simulation, CPU-to-GPU transfer, GPU culling and rendering, and real-time GI. Each milestone keeps the standalone libraries in `src/` isolated, follows the external library policy below, and closes only when every exit gate passes.

---

## Overview

| Milestone | Focus | Status | Benchmarks / Gates |
| :--- | :--- | :--- | :--- |
| **Baseline** | Standalone libraries (`math`, `ecs`, `vfs`, `ui`, `sirius`) + `.mojoc` & relocatable release packaging (`pixi run dist`), Planar ECS, GPU scene mirror, Sirius GI data path, Linux Wayland/XCB + Win32/Android core PAL, Malphas Workbench + Bilingual Agent Bus | **Shipped** | `pixi run test`, `pixi run dist`, `#01`–`#24` |
| **Phase 2A** | Offline glTF 2.0/GLB + BC7/ASTC KTX2 & mipmapped `.mtex` PBR baker (`scripts/malphas_baker.py`), C11 TLSF VRAM allocator, declarative render graph, 2-phase Hi-Z indirect culling, multi-mesh BDA pool, global bindless PBR textures (`SampleGrad`), real surface multi-bounce Sirius GI, native Win32 Vulkan 1.3 swapchain (`pal/vk_win32.c`), and non-blocking `io_uring` / Win32 Overlapped async `.mpak` streaming (`pal/pal_stream.c`) | **Shipped** (Android `VK_KHR_android_surface` / macOS MoltenVK swapchains remain platform backlog) | `PASS VK_MESH` (BC7/KTX2), `PASS PAL_STREAM` (`io_uring`, `0` leaks/50 cycles), `PASS BAKER`, `22/22` SPIR-V, Win64 MSVC `/W4 /WX`, `#25` (`286.2 us` Hi-Z cull @ 100k) |
| **Phase 2B** | Opt-in hybrid GPU-resident ECS (`GPU_SWARM`) in portable Vulkan 1.3 Slang compute with zero-cost opt-in, dynamic TLSF scaling up to 1M+ entities, O(1) `alive_bitset`, atomic GPU free-list, frame-budgeted incremental compaction, coherent `N+1` `GpuToCpuEventRing`, and Bit-31 Visibility Buffer picking | **Shipped** | `#27` (`551.9 us` @ 1M entities, `1.81B/s`, `0 B` when unused, Bit-31 pick + `GpuToCpuEventRing` live-verified; [`bench/GPU_RESULTS.md`](../bench/GPU_RESULTS.md)) |
| **Phase 3** | Multi-bounce Sirius GI: PBR visibility-buffer resolve (`SampleGrad`), **Tier 1 hardware `VK_KHR_ray_query` BLAS/TLAS** (`pal/vk_rt.c`), **Tier 0 `128^3` 3-cascade Global SDF Clipmap**, **half-res ReSTIR DI+PT & spatiotemporal bilateral denoiser** (`pal/vk_sirius.c`) | **Shipped** | `22/22` SPIR-V, Bench `#26` `>= 1.5x` MSE reduction, `< 0.001%` furnace bias, live Tier 1 RT & Tier 0 SDF 4K Wayland proofs |
| **Phase 4** | Workbench, typography & showcase: 3D Move/Rotate/Scale gizmos, VFS Asset Browser + viewport drag-and-drop 3D placement ghost previews, GPU/TLSF/ECS Profiler HUD + live `EcsSchedule` parallel DAG wave visualizer, offline `1024x1024` SDF font & 58-icon atlas (`deps/stolas/assets/ui_atlas.mui`), GPU Kawase backdrop blur + hover reveal, Blender-authored Sanctum `.glb` showcase | **Shipped** | `test_workbench_gizmos_assets_and_profiler`, `22/22` SPIR-V, live 4K Dark & Light Wayland proofs (`5.25 ms` @ 4K, `191 FPS`, `0` idle GPU frames) |
| **Phase 5** | Action/axis input (`malphas_input`), freestanding SoA physics (`malphas_physics`), Phoenix spatial audio & Vulkan FDTD room acoustics (`deps/phoenix`, `src/audio/`), standalone zero-editor zstd `.mpak` player shipping bundles (`dist/malphas-player-*.tar.gz`) | **Shipped** | `8/8` standalone crates & `.mojoc`, `10k` physics bodies in `1.24 ms/frame`, `64` FOA/HRTF voices + `-1.0 dBTP` limiter + Vulkan GPU FDTD, `PASS PLAYER DIST VERIFY` (`0` editor bytes + SHA-256 + zstd roundtrip) |
| **Phase 6** | AAA scene caps & headless cloud GPU rendering (`2,048` meshes/BLAS/textures, `512` materials, `8,192` TLAS, `2 GiB` `.mpak`, `KHR_texture_basisu` KTX2, `ALPHA_MASK`, `MINST001` instancing, `--headless-render`), **Amazon Lumberyard Bistro Exterior 3-camera benchmark (`2.83M` tris, `1,591` BLAS/instances, `132` mats, `264` BC7 KTX2)**, multi-light/emissive ReSTIR DI + HDRI IBL (Beeple Zero-Day), and open-world city streaming (Tokyo PLATEAU / Intel Sponza 2022) | **In Progress** (AAA caps, `--headless-render` & Amazon Bistro 3-camera benchmark shipped) | `PASS VK_MESH` (`minst`), `PASS BAKER`, **Bistro 1080p Tier-1 RT: `4.17–5.50 ms` (`182–240 FPS`, `750 MiB` VRAM; [`bench/BISTRO_RESULTS.md`](../bench/BISTRO_RESULTS.md))**, upcoming Zero-Day & City suites |

---

## External Library Policy

| Location | Allowed Dependencies | Forbidden |
| :--- | :--- | :--- |
| **`src/` (Freestanding Mojo Core & Standalone Libraries)** | Mojo core/math/sys/bit/reflection intrinsics only. | Any C/C++/Python library, OS `stdlib` I/O, coroutine `parallelize`, CUDA/vendor-locked SDKs, JSON/image/mesh parsers, third-party GUI/physics/audio headers. |
| **`pal/` (C11 Platform Boundary)** | C11 stdlib, shared universal PAL submodule (`deps/stolas`: Wayland/XCB, lock-free `JobPool`, TLSF VRAM allocator, KGEN shim), dynamic Vulkan 1.3+ loader, and audited leaf C/C-ABI shims (`deps/phoenix` PipeWire/ALSA/WASAPI audio + FDTD, `zstd`, optional opaque physics bridge). | C++ STL/exceptions leaking across ABI, heavyweight frameworks (`SDL`, `Qt`, `Boost`), C++ VMA bloat, FreeType/HarfBuzz, `miniaudio`/FMOD/Wwise. |
| **`tools/` (Offline Build/Bake CLI)** | Offline converters and optimizers (`cgltf`, `meshoptimizer`, `Basis Universal`/`libktx`, `msdfgen`, `slangc`, `spirv-val`, `zstd`). | Linking any `tools/` artifact directly into `src/` or runtime `pal/` binaries. |
| **`bench/` (Comparative Harness)** | Ephemeral cached references (`Flecs`, `Bevy`) inside gitignored `bench/.cache/`. | Committing vendored third-party source trees, build artifacts, or host-private paths. |

---

## Baseline *(Shipped)*

### Deliverables
- **Standalone libraries** (`scripts/check_standalone_crates.py` → `5/5 PASS`): `malphas_math`, `malphas_vfs`, and `malphas_ui` with no internal dependencies; `malphas_ecs` and `malphas_sirius` depending only on `math`.
- **Planar ECS:** `comptime` `PlanarSchema[T]` (`std.reflection.reflect`), True Per-Field SoA (`STORAGE_TABLE_PLANAR_SOA` + `PlanarView[T]`, bit-identical to `GpuPlanarLayoutDesc`), `Cold[T]` sibling chunks, fixed-tile chunks (`8 -> 64 -> 512`), `uniform_epoch` O(1) + 4-channel dirty masks, self-healing depth-wave hierarchy, non-fragmenting `SparsePool`, M:N `RelationStore`, compile-time `AccessSpec` scheduling, unfragmented `(IsA, Prefab)`, packed 32B `Aabb32` `SpatialGrid`, SoA `BoneStreamArena`, exact-handle binary snapshots (`SNAP_FLAG_EXACT_HANDLES` + `ecs_world_reset`), and `RESIDENCY_CPU_HOT` / `RESIDENCY_GPU_SWARM` archetype hooks.
- **GPU scene mirror:** `W = 8` SIMD transforms (`src/math/xform.mojo`), `FRAMES_IN_FLIGHT = 2`, ReBAR / `VK_QUEUE_TRANSFER_BIT` probing, write-only SIMD `UploadRing[2]`, split BDA tables (`GpuInstanceXform`, `GpuInstanceMeta`, `GpuMeshAsset`), and `shaders/scene_scatter.slang`.
- **Sirius GI:** lossless invertible 64-bit spatial key (`floor()`), 2-choice `fmix64` bucket hashing, bounded 4-peel wave-coalesced lookup, lock-free `cs_sirius_update` (2-choice LRU + temporal EMA + `>= 1` bin floor) and `cs_sirius_invalidate` (`DirtyWorldAabb[]` soft decay), 9/9 `spirv-val`-clean SPIR-V modules.
- **Cross-platform PAL (`pal/` + `deps/stolas/pal/`):** native Wayland (`stolas_wayland.c`) with XCB fallback (`stolas_xcb.c`), Win32 input/DPI/file I/O (`pal/pal_win32.c`), 16-thread lock-free `JobPool` (`stolas_jobs.c`), typed `192 B` `MalphasFrameState` + `32 B` `MalphasHostIoTable`, `2 MiB` (`65,536` cells) Sirius VRAM, `16,384` UI primitive capacity, and `pick_drain_frames` race-free `0.0%` idle wait.
- **Malphas Workbench (`src/editor/`):** dockable layout on `malphas_ui`, dark/light themes with selectable accent, DFS scene tree (`REL_CHILDOF`), `FieldDesc` inspector, 3D viewport camera + translation gizmos, snapshot undo/redo, Play-in-Editor sandbox, and `.mscene` save/load via `MalphasHostIoTable` — with `0` bytes in `src/entry_player.mojo`.

### Exit Gates *(Verified)*
- `python3 scripts/check_standalone_crates.py`: **5/5 PASS** (`math`, `vfs`, `ui`, `sirius`, `ecs`).
- `python3 scripts/check_hygiene.py`: **0** size, layering, freestanding, link, or nomenclature errors (`0` warnings).
- `python3 scripts/verify_abi.py --compile-pal`: **PASS** (Linux Clang/GCC and Win64 MSVC `-Werror`/`/WX`, ASan/UBSan 16-thread `test_pal_stress`, `< 0.001%` stratified and `< 0.01%` R2 Sirius furnace bias).
- `pixi run test`, `pixi run build-shaders`, `pixi run build-editor`, `pixi run build-player` (`0` editor symbols in player), and 24/24 `Float64` checksum benchmark parity (`tests/test_subsystems.mojo`, Benchmarks `#01`–`#24`).

---

## Phase 2A — Offline glTF/GLB + KTX2 Baker, TLSF Allocator, Render Graph, Hi-Z & Async Streaming *(Shipped)*

### Shipped in This Milestone
- **Offline glTF 2.0 / GLB Asset Baker (`scripts/malphas_baker.py`):** Stdlib-only offline CLI parsing real `.glb` and `.gltf` 2.0 scenes, generating smooth vertex normals & tangents, 64-vertex/124-triangle spatial meshlet clusters, and PBR metallic-roughness + emissive materials into 64B-aligned `.mmesh` (`MMSH0001`), `.mmat` (`MMAT0001`), and canonical `MPAK0001` `.mpak` archives bit-compatible with `src/vfs/archive.mojo` (`pixi run bake-showcase`).
- **C11 TLSF VRAM Allocator (`deps/stolas/pal/stolas_vk_alloc.c`):** Pure C11 Two-Level Segregated Fit GPU sub-allocator (`50`-cycle churn, `0` leaks) replacing per-resource `vkAllocateMemory` calls (zero C++ VMA dependency).
- **Declarative Render Graph (`src/rhi/`, `pal/vk_graph.c`):** Compiles 10–11 frame passes into minimal Vulkan 1.3 `synchronization2` (`VkDependencyInfo`) barriers with dead-pass culling, transient VRAM aliasing (`33%` reduction verified), GPU pass timestamps, and global `UPDATE_AFTER_BIND` bindless descriptors.
- **2-Phase Hi-Z Indirect GPU Culling (`shaders/hiz_build.slang`, `shaders/cull_hiz.slang`):** Compute frustum + two-phase Hi-Z occlusion culling emitting multi-mesh `vkCmdDrawIndexedIndirectCount` draws (`<= 2` CPU indirect calls/frame).
- **Multi-Mesh BDA Pool, Global Bindless Mipmapped PBR Textures & Real Multi-Bounce Sirius GI (`pal/vk_mesh.c`, `pal/vk_tex.c`, `shaders/visibility.slang`, `shaders/sirius_guide.slang`):** Streams baked `.mpak` meshes, PBR material tables, and full mipmapped `MTEX0001` RGBA8_SRGB/UNORM textures (`20` textures in `showcase.mpak`) into TLSF VRAM + global `UPDATE_AFTER_BIND` bindless descriptors; resolves exact per-pixel perspective-correct barycentric world position/normals/tangents + analytic UV gradients (`SampleGrad`, zero Visibility Buffer triangle-edge mip halos), Cook-Torrance GGX PBR + soft shadows + ACES Filmic sRGB, and real surface multi-bounce Sirius GI with `N_geom` trilinear spatial + adaptive curved-surface bilinear normal filtering.
- **Benchmark `#25` Verified on RTX 3070 Ti (`bench/GPU_RESULTS.md`):** `100,000` live animated PBR instances culled in `286.2 us` (`98.8%` culled: frustum + `15,238` Hi-Z occluded) using `<= 2` CPU indirect draws (`12.02 ms` full 4K frame with full Sirius ReSTIR PT + denoiser).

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
- **Benchmark `#27` Verified on RTX 3070 Ti (`bench/GPU_RESULTS.md`):** `100k` (`72.7 us`, `1.38B/s`), `250k` (`161.8 us`, `1.55B/s`), and **`1,000,000` GPU-resident entities (`551.9 us`, `1.81B` entity-steps/s, `49.71 MiB` SoA state VRAM including `alive_bitset` + atomic free-list + `GpuToCpuEventRing`, `31.96 ms` full 4K frame)**.

- **Dynamic GPU Lifecycle & Non-Blocking CPU Coupling (`pal/vk_swarm.c`, `shaders/gpu_swarm.slang`):** O(1) `alive_bitset` + atomic GPU free-list + frame-budgeted incremental compaction/recycling (`64 B` `GpuSwarmControl64`) and double-buffered `HOST_VISIBLE | HOST_COHERENT | HOST_CACHED` `N+1` `GpuToCpuEventRing` (`32 B` `GpuSwarmEvent32`, `0` WC BAR reads, live-verified at `100k` entities on RTX 3070 Ti).

### Exit Gates
- `RESIDENCY_CPU_HOT`-only worlds show `0.0%` regression across Benchmarks `#01`–`#25` and `0` GPU swarm allocations.
- Benchmark `#27` simulates and renders `1,000,000` `GPU_SWARM` entities at `<= 2.0 ms` GPU compute time with p99 spike `< 0.3 ms` under sustained spawn/despawn churn; all 3 transfer tiers pass validation with `0` WC BAR reads and `0` sync stalls.

---

## Phase 3 — Full Sirius Multi-Bounce Ray/SDF GI *(Shipped)*

### Shipped Deliverables
- **PBR Visibility Buffer Resolve (`shaders/visibility.slang`, `pal/vk_tex.c`, `scripts/malphas_baker.py`):** Exact perspective-correct barycentric world position/normal/tangent + analytic screen-space UV gradients (`SampleGrad`, zero triangle-edge mip halos), Cook-Torrance GGX metallic-roughness BRDF, tangent normal mapping, and global `UPDATE_AFTER_BIND` bindless mipmapped `MTEX0001` sampling — including full glTF 2.0 node hierarchy `T*R*S` + embedded PNG/JPEG PBR texture extraction (verified on Khronos `DamagedHelmet.glb`).
- **Tier 1 Hardware `VK_KHR_acceleration_structure` + `VK_KHR_ray_query` (`pal/vk_rt.c`, `shaders/rt_tlas_instances.slang`, `shaders/sirius_guide.slang`, `shaders/sirius_restir.slang`, `shaders/visibility.slang`):** Builds hardware BLASes directly from the TLSF BDA mesh pool (zero duplicate vertices), runs GPU-driven per-frame `TlasBuild` (`54.3 us`), and traces real per-triangle hardware RT sun shadows and multi-bounce Sirius GI secondary rays, with automatic Tier 0 fallback (`MALPHAS_DISABLE_RT=1` or non-RT GPUs).
- **Tier 0 (`SPEC_HW_RAY_QUERY = 0`) Incremental Global SDF Clipmap (`src/sirius/sdf_clipmap.mojo`, `shaders/sdf_clipmap.slang`, `pal/vk_sirius.c`):** `64 B` `SdfClipmapHeader` + `128^3` 3-cascade SNORM8 volume (`6.0 MiB` VRAM, rotating Z-slice incremental rebuilds) supporting hardware-free sphere-tracing on non-RT and mobile GPUs.
- **ReSTIR DI + Guided ReSTIR PT & Spatiotemporal Variance-Guided Denoiser (`src/sirius/restir.mojo`, `shaders/sirius_restir.slang`, `shaders/sirius_denoise.slang`, `pal/vk_sirius.c`):** Binary-compatible 32 B `SiriusReservoir` ping-pong temporal resampling (`M <= 20`) steered by 32 B `LightGuideCell` (`4x4` Clarberg + defensive MIS, zero-cost `SPEC_SIRIUS_GUIDING = 0` specialization constant), 16 B `DenoiseMomentState` spatiotemporal variance tracking, 3×3 À-Trous bilateral edge-stopping denoiser writing to a global bindless `R16G16B16A16_SFLOAT` slot, and Benchmark `#26` (`>= 1.5x` equal-time MSE reduction over unguided path tracing) verified in `tests/test_sirius_standalone.mojo`.

### Exit Gates
- White-furnace relative bias `< 0.001%` (stratified) / `< 0.01%` (R2), spherical PDF integral $= 1.0 \pm 10^{-5}$, and `0` `NaN`/`Inf` pixels across a 10,000-frame soak test.
- `SPEC_SIRIUS_GUIDING = 0` compiles out guiding reads with bit-identical unguided output and zero overhead.
- Benchmark `#26` achieves `>= 1.5x` equal-time MSE reduction over unguided path tracing on indirect-dominant dynamic scenes within `<= 4.5 ms` GI GPU budget at `1080p` internal resolution.

---

## Phase 4 — Advanced Workbench & Assets *(Shipped)*

### Shipped in This Milestone
- **Full 3D Gizmos (`src/editor/gizmos.mojo`):** Mode-distinct 3D viewport gizmos all routed strictly through `EditorCommand` (`CMD_SET_TRANSFORM` + Undo coalescing + live drag readout): Move (chevron arrowheads + dual-axis XY/XZ/YZ plane quads), Rotate (3 depth-cued 3D circular gimbal rings, 45° ticks, trackball rim, screen-space `atan2` angular drag with `Shift` fine / `Ctrl` 15° snap), and Scale (sharp cube handles per axis + center uniform-scale cube).
- **Asset Browser over `malphas_vfs` (`src/editor/asset_browser.mojo`):** Collapsible tabbed bottom drawer (`Console` | `Assets`, `B` / `Ctrl+3`) inspecting live `MPAK0001` archives via `HostIoTable` + `mpak_load_via_io` (zero resident RAM kept), category filters (`All`, `Meshes`, `Orbs`, `Studio`), GPU pool readouts, and 1-click prefab instantiation via bilingual `CMD_SPAWN`.
- **Offline `1024x1024` SDF Font & 58-Icon Atlas (`deps/stolas/scripts/bake_ui_atlas.py` -> `deps/stolas/assets/ui_atlas.mui`):** Compact `1.0 MiB` R8 `MUIA0001` Euclidean SDF atlas baking `FiraSans-Medium` proportional text + tabular numeric glyphs and 58 uniform-stroke technical icons (including `ICON_BRAND` Raven-Architect M mark), loaded via `HostIoTable` with zero runtime font library dependencies and automatic `512x512` embedded standalone fallback.
- **GPU Kawase Frosted-Glass Backdrop Blur & Hover Proximity Reveal (`deps/stolas/shaders/ui_blur.slang`, `deps/stolas/shaders/ui_sdf.slang`, `deps/stolas/src/ui/theme.mojo`):** 1/4-res `vkCmdBlitImage` + Kawase compute blur (`g_ui_backdrop`) behind floating overlays, cursor-tracking GPU hover proximity reveal lighting, Obsidian Dark & Alabaster Stone Light themes with Sirius Emerald default accent, and Blender-authored 11-mesh / `26,884`-tri showcase (`assets/malphas_sanctum.glb`, baked without Blender in CI).
- **Live Vulkan 1.3 GPU Timestamp & Planar ECS Profiler HUD (`pal/malphas_abi.h`, `pal/vk_graph.c`, `src/editor/profiler_overlay.mojo`):** Typed 128B `MalphasGpuTelemetry` ABI (`MalphasFrameState.gpu_telemetry_ptr` preserving strict 192B size) streaming real hardware Vulkan 1.3 per-pass timestamps (`TlasBuild`, `HiZCull`, `VisRaster`, `HiZBuild`, `SiriusGI`, `Resolve+UI`, `GpuSwarm`), TLSF VRAM allocation/block bars, Hi-Z culling counts, RT Tier-1 BLAS badges, and Planar ECS stats into a compact frosted-glass telemetry pill that expands into the full HUD (`P`) while preserving `0.0%` idle wait.

- **Drag-and-Drop Viewport Ghost Previews & Live `EcsSchedule` DAG Wave Visualizer (`src/editor/asset_browser.mojo`, `src/editor/profiler_overlay.mojo`):** Dragging any card from the Asset Browser into the 3D/2D viewport projects a live 3D wireframe placement footprint + floating cursor pill and commits via bilingual `CMD_SPAWN` + Undo; the expanded Profiler HUD (`P`) compiles and visualizes the live `EcsSchedule` conflict-free parallel DAG waves (`W0..Wn`).

### Exit Gates
- `0.00 ms` CPU UI work when `ch3_editor == 0` and `pick_drain_frames == 0`; entire Workbench UI renders in a single instanced draw call.
- Sharp subpixel MTSDF text across `0.5x`–`4.0x` DPI scale; `500`-step randomized Undo/Redo fuzz test across planar, `STORAGE_TABLE_PLANAR_SOA`, cold, sparse, and M:N relations restores byte-identical binary snapshot state.

---

## Phase 5 — Action/Axis Input, SoA Physics, Phoenix Spatial Audio & `.mpak` Shipping *(Shipped)*

### Deliverables
- **Action/Axis Input (`src/input/` — `malphas_input`, 0 internal deps):** Context-layered bindings across keyboard and mouse (over 16-byte Stolas/Malphas `InputEvent` stream) with chords, 1D/2D axes, deadzones, input buffering, and live rebinding.
- **Freestanding SoA Rigid-Body Physics (`src/physics/` — `malphas_physics`, `math` only):** 64B-aligned Planar SoA rigid-body simulation (Sphere, Box, Capsule, StaticPlane; SIMD broadphase, Sequential Impulse solver with Baumgarte stabilization and Coulomb friction, raycasts/sphere-casts, sleeping islands) with bulk 64B SoA ECS sync honoring `ch0_xform` dirty masks so **sleeping bodies consume 0 CPU sync cycles**, plus live Play-in-Editor Workbench simulation.
- **Spatial Audio & Physical Room Acoustics (`deps/phoenix` `phx_audio` + `phx_vk_fdtd`):** Zero-heap freestanding Mojo RT audio engine + C11 PipeWire/ALSA/WASAPI `dlopen` PAL (`phx_audio_abi.h`, `<= 4` scalar args, zero `miniaudio`) driving 3D FOA/HRTF spatial voices, DAW bus mixing, and 2D/3D Vulkan FDTD room impulse-response baking from `.mpak` scene geometry.
- **Standalone `.mpak` Shipping Bundles (`scripts/malphas_baker.py` + `pal/`):** Extends `malphas_vfs` `.mpak` archives with zstd frame compression, SHA-256 integrity manifests, and memory-mapped PAL loading to produce distributable player bundles with strictly **0 bytes of `src/editor/`** and zero Mojo SDK requirement.

### Exit Gates
- `10,000` active rigid bodies step and synchronize bidirectionally with ECS (`100,000` sleeping bodies incur `0` sync writes) with `0` leaks and deterministic stacking/raycast parity.
- `64` concurrent FOA/HRTF spatial audio voices stream via `phx_audio` with `0` buffer underruns during asset streaming and physics bursts.
- Standalone `.mpak` bundle boots cleanly on fresh Linux and Windows machines with zero Mojo SDK, `0` editor symbols/bytes, and verified SHA-256 manifest integrity.

---

## Phase 6 — AAA Scene Benchmarks & Headless Cloud GPU Harness *(In Progress)*

### Shipped in This Milestone
- **AAA Scene Capacity Scaling (`pal/vk_internal.h`, `pal/vk_mesh.*`, `pal/vk_rt.*`, `pal/vk_tex.*`, `shaders/*.slang`):** Scaled heap-allocated GPU resource pools to `2,048` unique meshes/BLASes, `512` PBR materials, `2,048` bindless textures, `8,192` TLAS instances, `1 GiB` `.mpak` archives, and 10-bit `material_id` (`prim_id[21:0] | material_id[9:0] << 22`) in the Visibility Buffer with zero stack blowup.
- **glTF 2.0 KTX2 Passthrough, `ALPHA_MASK` Cutout & True Instancing (`scripts/malphas_baker.py`, `pal/vk_mesh.c`, `pal/vk_tex.c`, `shaders/visibility.slang`):** Added `KHR_texture_basisu` zero-reencode KTX2 passthrough, per-material `ALPHA_MASK`/`alphaCutoff`/`doubleSided` (`materials_flags.bin`) cutout discard in the Visibility Buffer pass, and `--instanced` scene deduplication emitting `MINST001` (`instances.minst`, `64 B` `MinstRecord64`).
- **Display-Less Vulkan 1.3 Offscreen Renderer (`pal/vk_device.c`, `pal/vk_renderer.c`, `pal/pal_posix.c`):** Added `malphas_vk_renderer_create_headless` (`--headless-render --width W --height H`) bypassing Wayland/XCB/`VK_KHR_swapchain` entirely to run full Tier-1 RT + Sirius GI + Workbench/Player benchmarks on headless cloud/server GPUs (e.g., Google Colab NVIDIA L4 24 GB) — live-verified at `1920x1080` (`3.62 ms`) and `1280x720` player (`2.38 ms`) with `WAYLAND_DISPLAY` and `DISPLAY` unset.

- **Amazon Lumberyard Bistro Exterior 3-Camera Benchmark (`scripts/fetch_bistro.py`, `pal/pal_bench.{h,c}`, `pal/vk_mesh.c`, `bench/run_bistro_bench.py`, `bench/colab_l4_bistro.sh`):** Ephemeral CC-BY 4.0 downloader + 12-thread Khronos `ktx` mipmapped BC7 transcoder (`bench/.cache/bistro/bistro_exterior.mpak`, `447.8 MiB`), runtime `MINST001` instanced scene seeding (`1,591` instances/BLASes, `2,829,226` tris, `132` materials, `264` BC7 KTX2 textures uploaded in 10 batched GPU submits), Bevy-compatible quaternion camera (`--cam-quat`) + sun (`--sun`) + atmospheric gradient `--outdoor-sky` + leaf-accurate RT `ALPHA_MASK` shadows (`CANDIDATE_NON_OPAQUE_TRIANGLE`) + per-frame GPU timestamp percentile stats (`BENCH_SUMMARY`). Live-verified headless at `1920x1080` on RTX 3070 Ti: **Tier-1 HW RayQuery + Sirius GI = `4.24–5.86 ms` (`170.8–236.1 FPS`, `58 us` `TlasBuild`, `10.2–12.3 us` `HiZCull`, `750.1 MiB` TLSF VRAM)** and **Tier-0 SDF Clipmap = `6.15–8.20 ms` (`121.9–162.5 FPS`, `560.3 MiB` VRAM)** ([`bench/BISTRO_RESULTS.md`](../bench/BISTRO_RESULTS.md)).
- **Shader/PAL Technical Debt Hardening:** Pinned `shader-slang ==2026.14` (eliminates upstream `2026.24` `E99998` ICE), split monolithic shaders into `scene_common.slang` + `visibility.slang` + `visibility_resolve.slang` + `sirius_guide.slang` under the `<= 800` lines/file hygiene gate, gated studio-only shader paths behind `SIRIUS_FLAG_SMALL_STUDIO`, extracted `pal/vk_swapchain.c` + `pal/vk_pipeline_types.h` + `src/ecs/world_layout.mojo` + `src/editor/state_fmt.mojo`, eliminated redundant default `.mpak` loads, added Win32 `--headless-render`/`pal_bench` parity, and added ASan/UBSan `pal_bench` unit tests.

- **4-OS Multiplatform Production PAL (Linux, Windows, macOS, Android):** Unlocked the entire portable Vulkan 1.3/1.2 renderer (`pal/vk_*.c`) across all 4 OSes (`pal/vk_surfaces.c` with `VK_KHR_android_surface`, `VK_EXT_metal_surface`, `VK_KHR_portability_subset`, and Vulkan 1.2 KHR feature fallback), added ARC Objective-C Cocoa + `CAMetalLayer` windowing (`pal/pal_macos_win.{h,m}`), upgraded Android ARM64 NDK API 31+ PAL + CMake + cross-link (`pal/pal_android.{h,c}`, `android/CMakeLists.txt`, `scripts/build_android_pal.py` -> `228.5 KiB` `libmalphas_android_pal.so`), added Win64 relocatable `.zip` packaging (`package_dist.py --win64-zip`), and enabled a 4-OS GitHub Actions CI matrix (`ubuntu-latest` Linux + Android NDK, `windows-latest` MSVC `/W4 /WX`, `macos-latest` Apple Silicon ARM64).
- **Competitive Lighting, PBR, Camera & Data-Oriented Scenes (`src/rhi/scene_components.mojo`, `shaders/scene_common.slang`, `shaders/visibility_resolve.slang`, `pal/vk_device.c`):** Added compile-time reflected 48B Planar SoA `SceneLight`, `PbrMaterial`, `SceneCamera` (Perspective & Orthographic + EV100 exposure), and `SceneEnvironment` components; zero-ABI-churn `16,512 B` BDA camera+environment+256-light buffer (`GpuLightEnvHeader32` + `GpuLight64[256]`) supporting Directional/Point/Spot lights with glTF `KHR_lights_punctual` attenuation, spot cones, and distance-bounded hardware `VK_KHR_ray_query` local shadows; display-space Punchy AgX Filmic tone mapping (default) + ACES + Khronos Neutral; Physical Rayleigh/Mie atmospheric sky + sun disc + exponential fog; 11 1-click data-oriented primitive spawners (`ecs_spawn_primitive`) wired into the bilingual command bus (`CMD_SPAWN_PRIMITIVE`, `CMD_ATTACH_SCENE_COMP`), with full binary snapshot round-trip parity.
- **Data-Oriented Workbench UX/UI Redesign (`src/editor/docking.mojo`, `src/editor/scene_tree.mojo`, `src/editor/inspector.mojo`, `src/editor/command_palette.mojo`):** Replaced top-left text wordmark with interactive minimalist Raven emblem File/App dropdown menu; added Dual-Lens Scene Outliner (`All | Mesh | Light | Cam | Dyn` component filter chips + 11-item Quick-Create popover dispatching `CMD_SPAWN_PRIMITIVE`); upgraded Inspector with archetype signature header, 1-click Reset Position, component-specific icons, and unified `+ Add / Toggle Component` popover; added bilingual `Ctrl+K` Command Palette; added smooth ease-out camera focus settling cleanly to `0.0%` CPU/GPU idle wait; enforced strict semantic cursor invariant (`CURSOR_DEFAULT` over 3D viewport).
- **Production SoA Physics & Keyframe Animation (`src/physics/constraints.mojo`, `src/ecs/keyframes.mojo`, `src/editor/play_session.mojo`):** Added `Fixed`/`Distance`/`Hinge` joint pool & Gauss-Seidel solver, `BODY_FLAG_TRIGGER` + `PhysicsEvent` collision/trigger buffer, deterministic `PhysicsFixedStepper` accumulator with smooth visual transform interpolation, `physics_spherecast`, Möller–Trumbore `TriMesh` raycast & closest-point sphere penetration resolver, PIE viewport collider debug wireframe overlay, and freestanding `ScalarKeyframe` / `TransformKeyframe` curves (`Step`, `Linear`, `EaseInOut`, `CubicHermite`; `Clamp`/`Loop`/`PingPong`) driving ECS transforms directly.

### Next Deliverables (Active Production Queue)
- **AAA Benchmarks — Beeple Zero-Day & Intel Sponza 2022:** Reproducible fetchers & headless/Colab L4 harnesses for **Beeple Zero-Day** (CC-BY 4.0, ~10k emissive triangles + Emissive Triangle ReSTIR DI) and **Intel Sponza 2022** (CC-BY 4.0, 3.7M–8.8M tris showcasing `io_uring` streaming, Hi-Z culling, Sirius GI, and `GPU_SWARM`).
