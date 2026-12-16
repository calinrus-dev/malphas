<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/malphas-github-header-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/brand/malphas-github-header-light.png" />
    <img src="docs/brand/malphas-github-header-dark.png" alt="Malphas Engine — Data-Oriented Mojo & Vulkan 1.3 Engine" width="100%" />
  </picture>
</p>

<p align="center">
  <a href="LICENSE-MIT"><img src="https://img.shields.io/badge/license-MIT%20OR%20Apache--2.0-10B981.svg" alt="License: MIT OR Apache-2.0" /></a>
  <img src="https://img.shields.io/badge/Mojo-1.2.0-11141A.svg" alt="Mojo 1.2.0" />
  <img src="https://img.shields.io/badge/Vulkan-1.3%20Dynamic%20Rendering-11141A.svg" alt="Vulkan 1.3" />
  <img src="https://img.shields.io/badge/SPIR--V-47%20Validated%20Modules-11141A.svg" alt="47 SPIR-V Modules" />
</p>

A data-oriented game engine written in **Mojo 1.2.0**, built around a freestanding shared-library core, a Vulkan 1.3 dynamic-rendering backend (`pal/`), **six physically isolated standalone Mojo systems libraries** (`math`, `vfs`, `input`, `sirius`, `ecs`, `physics`), the universal C11 PAL + GPU SDF UI submodule [**Stolas**](https://github.com/calinrus-dev/stolas) (`deps/stolas/`), and the real-time spatial audio & Vulkan FDTD acoustics submodule [**Phoenix**](https://github.com/calinrus-dev/phoenix) (`deps/phoenix/`).

> [!IMPORTANT]
> **Honest Project Status:** Malphas is an actively engineered systems engine under rapid development. The **portable Vulkan 1.3 renderer, Render Graph, Sirius GI, TLSF allocator, MPAK/KTX2 loaders, and Phoenix audio PAL** now compile cleanly across **all 4 target OSes in CI**: **Linux x64** (Wayland + XCB + `--headless-render`, live-verified on RTX 3070 Ti), **Windows x64** (`VK_KHR_win32_surface` + `--headless-render` + relocatable `.zip` verified under MSVC `/W4 /WX`), **macOS Apple Silicon ARM64** (Cocoa `NSWindow` + `CAMetalLayer` + `VK_EXT_metal_surface` + `VK_KHR_portability_subset` verified on `macos-latest`), and **Android ARM64 API 31+** (`VK_KHR_android_surface` + touch/lifecycle PAL + freestanding Mojo core linked into a `228.5 KiB` `libmalphas_android_pal.so` via Android NDK in CI). See [Platform & Capability Matrix](#platform--capability-matrix) and [`docs/ROADMAP.md`](docs/ROADMAP.md) for exact verified vs. planned scope.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/workbench_pbr_sirius.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/workbench_sanctum_light.png" />
    <img src="docs/assets/workbench_pbr_sirius.png" alt="Malphas Workbench rendering The Malphas Sanctum at 1080p with Punchy AgX, hardware VK_KHR_ray_query shadows, Sirius GI, and Kawase frosted-glass SDF UI on RTX 3070 Ti" width="32%" />
  </picture>
  <img src="docs/assets/bistro_exterior_rt1.jpg" alt="Amazon Lumberyard Bistro Exterior (2.83M tris, 1,591 BLAS/instances, 132 PBR materials, 264 BC7 KTX2 textures) rendered live on Malphas Sirius Render Core (ReSTIR GI, Area Sun Shadows, RTAO, GGX VNDF Specular RT, 270p Volumetrics, Halton TAA, 5-Mip Kawase Bloom, Auto-Exposure, AgX) at 151–210 FPS @ 1080p" width="32%" />
  <img src="docs/assets/sponza2022_atrium_rt1.jpg" alt="Intel Sponza 2022 (CC-BY 4.0, 3.74M tris, 401 BLAS/instances, 28 PBR materials, 49 BC7 KTX2 textures) rendered live on Malphas Sirius Render Core (ReSTIR GI, Vose 8K Emissives, Area Shadows, RTAO, GGX VNDF Specular RT, Volumetrics, TAA, Bloom, AgX) at 157–184 FPS @ 1080p in 619 MiB VRAM" width="32%" />
</p>
<p align="center">
  <sub><em>Vulkan captures on RTX 3070 Ti, from left to right — Malphas Workbench, <a href="bench/BISTRO_RESULTS.md">Bistro Exterior</a> and <a href="bench/SPONZA2022_RESULTS.md">Sponza 2022</a>. See also the <a href="bench/ZERODAY_RESULTS.md">Zero-Day stress test</a>. Headless GPU FPS equivalents exclude presentation.</em></sub>
</p>

---

## Platform & Capability Matrix

The [CI workflow](.github/workflows/ci.yml) checks builds, packaging and regression fixtures. Hardware measurements are separate runs with the machine and settings listed in each report.

| Area | Status | What Actually Works Today | Honest Limitations / Next |
| :--- | :--- | :--- | :--- |
| **8 Malphas Packages + Stolas UI + Phoenix Audio** (`math`, `vfs`, `input`, `render_graph`, `sirius`, `ecs`, `physics`, `animation`, `stolas/ui`, `phoenix/phx_audio`) | **Verified** | Isolated compilation (`pixi run test-standalone` — `10/10`), `--Werror` `.mojoc` precompilation (`pixi run build-packages`), zero-FFI buffer-backed initialization (`List[UInt8]` for `physics`/`animation`), out-of-tree external consumer import, source tarball (`malphas-libs-src-*.tar.gz`). | `.mojoc` binaries are pinned to the exact Mojo compiler version; use the source tarball across compiler upgrades. |
| **Planar ECS (`malphas_ecs`) + Opt-In `GPU_SWARM`** | **Verified** | Compile-time `PlanarSchema[T]` reflection, `STORAGE_TABLE_PLANAR_SOA`, `Cold[T]` sibling chunks, `AccessSpec` auto-DAG, `(IsA, Prefab)`, sparse sets, M:N relations, `SpatialGrid`, `AnimRigPool`, exact-handle binary snapshots. The archived CPU run led Flecs v4.2.0 on **19/22** and Bevy 0.20.1 on **22/22** by median ([`bench/RESULTS.md`](bench/RESULTS.md)). Opt-in Vulkan 1.3 compute `GPU_SWARM` (`--swarm N`) was tested up to **1,000,000 entities** (`49.71 MiB` SoA state VRAM, Bit-31 picking, O(1) `alive_bitset`, atomic free-list, incremental compaction, coherent `N+1` `GpuToCpuEventRing`, strictly `0 B` & `0` dispatches when unused; [`bench/GPU_RESULTS.md`](bench/GPU_RESULTS.md)). | Flecs led 3/22 in that run (`02_batch_insert_10k`, `03_simple_iter_10k`, `15_scale_iter_100k`). |
| **Offline glTF 2.0 / GLB, BC7/KTX2 Baker & Async Streaming** (`scripts/malphas_baker.py`, `pal/pal_stream.c`) | **Verified** | Full glTF 2.0 scene node `T*R*S`/matrix hierarchy traversal with **true glTF mesh instancing (`--instanced` -> `MINST001` `instances.minst`)**, **glTF 2.0 skeletal skinning, multi-clip animation & morph target baking (`MSKIN001` `skin/*.mskin`, `MANIM001` `anim/0..15.manim`, `MMORP001` `morph/*.mmorph` up to 8 targets/mesh)**, **`KHR_texture_basisu` raw KTX2 passthrough**, **`ALPHA_MASK`/`alphaCutoff`/`doubleSided`/`ALPHA_BLEND`/`KHR_materials_transmission` (`materials_flags.bin`)**, pure-stdlib PNG decoder (+ optional Pillow JPEG/WebP fallback), **pure-Python BC7 Mode 6 + KTX2 block-compressed emitter**, mipmapped `MTEX0001` & `KTX2` (BC7/ASTC4x4) GPU upload (`pal/vk_tex.c`), smooth normals/tangents, `64v/124t` spatial meshlets, zstd `.mpak.zst` compression (up to `1 GiB` `.mpak`), and **non-blocking async `.mpak` streaming** (`pal/pal_stream.c`: Linux `io_uring` direct syscall + POSIX fallback + Win32 Overlapped, `0` leaks over 50 cycles). Bakes [`assets/malphas_sanctum.glb`](assets/malphas_sanctum.glb) (`11` meshes, `26,884` tris, `10` PBR materials, `20` mipmapped textures) and Khronos `DamagedHelmet.glb`. | Automated PSNR/SSIM character showcase regression suite remains next. |
| **Vulkan 1.3 Sirius Render Core** (Linux Wayland/XCB/Headless + Win32 + macOS + Android) | **Verified** | C11 TLSF VRAM sub-allocator via [`deps/stolas`](https://github.com/calinrus-dev/stolas) (`0` leaks over 50 churn cycles), declarative 20-pass Render Graph (`synchronization2`, multi-stage reader tracking, transient aliasing, GPU timestamps), **display-less `--headless-render`**, **GPU Morph Targets (up to 8 targets/mesh, position + normal deltas) + Linear Blend Skinning compute pass + Dynamic BLAS Refit (`pal/vk_skin.c`, `pal/vk_rt.c`, `shaders/skinning.slang`, Mojo module `modules/anim_runtime/` driving `AnimStateMachine`, partial-body `BoneMask`/additive layers, analytic Two-Bone & LookAt IK, and 64B Planar SoA ECS `SceneAnimator` through `MalphasHostRenderTable`)**, **2-phase Hi-Z indirect culling (`<= 2` CPU draws)** + Visibility Buffer (near-plane Möller–Trumbore barycentric safety, 10-bit `material_id`, Turquin multi-scattering GGX, `1.0x` MikkTSpace normal maps, linear `B10G11R11` HDR), **Motion Vectors + Half-Res Packed G-Buffer (`pal/vk_post.c`)**, **Tier 1 HW `VK_KHR_ray_query` BLAS/TLAS (`pal/vk_rt.c`)** + **Tier 0 `128^3` 3-cascade Global SDF Clipmap (`6.0 MiB`)**, **Sirius GI (`pal/vk_sirius.c`)** with O(1) **Vose Alias Table 10K+ Emissive RIS**, motion-reprojected spatiotemporal ReSTIR PT, and 3-pass SVGF À-Trous denoiser, **SiriusSpecular (`pal/vk_specular.c`)** half-res Area Sun Shadows + RTAO/GTAO, Heitz GGX VNDF RT / Hi-Z SSR glossy reflections, and **back-to-front sorted Forward Alpha glass queue with zero-VRAM screen-space IOR 1.5 refraction (`shaders/forward_alpha.slang`, Beer-Lambert + Fresnel + subtle RGB dispersion over read-only VisBuffer depth)**, **HDRI Equirectangular IBL (`--hdri <path.hdr|studio>`, `pal/vk_ibl.c`, `shaders/ibl_prefilter.slang` 6-mip GGX prefilter)**, **SiriusPost (`pal/vk_taa_post.c`)** `270p` Volumetric Sun Shafts (Henyey-Greenstein `g=0.72`), `1080p` Halton(2,3) + Catmull-Rom + Karis `YCoCg` **TAA**, **5-Mip Kawase Physical Bloom**, **256-Bin Log-Luminance Auto-Exposure** with EV compensation, **AgX Punchy / ACES / Neutral** + R2 dither (`47/47` validated SPIR-V 1.5 modules), and 1/4-res GPU Kawase UI backdrop blur. | TLAS covers up to `8,192` active scene instances (`GPU_SWARM` bypasses TLAS rebuilds). |
| **Malphas Workbench & Bilingual Agent Bus** (`runtime/workbench/`) | **Verified** | Obsidian Dark & Alabaster Stone Light palettes with Sirius Emerald default accent, minimalist Raven emblem File/App dropdown menu top-left (no text wordmark), offline-baked **`1024x1024` R8 Euclidean SDF font (`FiraSans-Medium`) & 58 uniform-stroke technical SDF icons** (`deps/stolas/assets/ui_atlas.mui`, `1.0 MiB` `MUIA0001` with embedded `512x512` standalone fallback), real GPU **Kawase frosted-glass backdrop blur** & **hover proximity reveal lighting**, **data-oriented Dual-Lens Scene Outliner** (Hierarchy + Archetype/Component filter chips `All | Mesh | Light | Cam | Dyn` + Quick-Create Primitive/Light/Camera popover), **smart functional Inspector** (archetype signature summary, 1-click Reset Transform, live `FieldDesc` cards for `SceneLight`/`PbrMaterial`/`SceneCamera`/`SceneEnvironment`/`SceneAnimator`, unified `+ Add / Toggle Component` popover, **live Animation & Morphs card** wired to bilingual `CMD_SET_ANIM` / `set_animation` covering playback, clip crossfade, morph weights, FSM triggers, layers & IK), **`Ctrl+K` bilingual Command Palette**, smooth ease-out camera focus settling cleanly to `0.0%` CPU/GPU idle wait, **full 3D Move/Rotate/Scale gizmos**, **tabbed bottom Asset Browser over `malphas_vfs` (`B` / `Ctrl+3`) with viewport drag-and-drop 3D placement ghost previews**, **live GPU/TLSF/ECS Profiler HUD (`P`) with `EcsSchedule` parallel DAG wave visualization**, single 64B `EditorCommand` chokepoint, 8-slot RAM checkpoints (`auto:pre-agent`), `spatial_view` + on-demand viewport capture, `pixi run ctl`, `0` workbench symbols in `host-player` and `win64-player`. | Multi-window OS pop-out docking planned post-Phase 5. |
| **Linux x86_64 Runtime & Shipping Bundles** | **Verified** | Native Wayland + XCB fallback + **display-less `--headless-render` Vulkan 1.3 offscreen mode** (zero `WAYLAND_DISPLAY`/`DISPLAY` required), 16-thread lock-free `JobPool`, `0.0%` CPU idle wait, relocatable FHS SDK bundle (`dist/malphas-engine-*.tar.gz`) + **standalone zero-editor zstd player shipping bundle (`dist/malphas-player-*.tar.gz`, `showcase.mpak.zst`, `SHA256SUMS`, `0` bytes `runtime/workbench/`)** (`pixi run dist`). | Requires a Vulkan 1.3 GPU driver for live or `--headless-render` rendering (`--headless-check` works without a GPU). |
| **Windows x64 (`win64`)** | **Verified (Core + Win32 Vulkan 1.3 PAL + Zip)** | Cross-compiles freestanding zero-CRT `malphas_core.dll` (`44 KiB` player / `825 KiB` editor) from Linux via `pixi run build-win64`; native MSVC `/W4 /WX` CI compiles the full Vulkan 1.3 renderer, `VK_KHR_win32_surface` + `--headless-render` + `pal_bench` CLI parity (`pal/vk_win32.c`, `pal/vk_swapchain.c`, `pal/pal_win32.c`), Render Graph, TLSF, RT BLAS/TLAS, `GPU_SWARM`, MPAK/MMESH/KTX2 parsers, and verifies relocatable `dist/malphas-player-*-win64-x86_64.zip` (`SHA256SUMS` + `--headless-check`). | GitHub Actions `windows-latest` runners lack a physical GPU, so live interactive Win32 presentation is build-verified in CI and awaits physical Windows GPU soak testing. |
| **macOS Apple Silicon (`arm64`)** | **Verified (Stolas Cocoa + CoreAudio + MoltenVK in CI)** | Native Apple Clang `-Wall -Wextra -Werror` CI on `macos-latest` compiles `pal_posix` + pure C11 `pal/pal_macos_win.c` backed by upstream Stolas ARC Objective-C Cocoa/QuartzCore (`deps/stolas/pal/stolas_macos.{h,m}`, `CAMetalLayer`, Retina `backingScaleFactor`, `NSCursor`, `0.0%` `NSDate distantFuture` idle wait) + native Phoenix CoreAudio `AudioUnit` (`dlopen` `AudioToolbox.framework`, zero extra link flags) + MoltenVK FDTD & portable Vulkan 1.3/1.2 renderer (`pal/vk_surfaces.c`, `VK_EXT_metal_surface`, `VK_KHR_portability_subset`, `MVK_CONFIG_USE_METAL_ARGUMENT_BUFFERS=1`) + all C11 test suites (`test_abi_and_furnace`, `test_vk_alloc`, `test_pal_audio`, `test_pal_stream`, `test_pal_stress`, `--headless-check`). | Requires local MoltenVK ICD on macOS for live window rendering (GitHub `macos-latest` runners lack Vulkan/MoltenVK runtime); native Apple Silicon Mojo `.dylib` builds require macOS Mojo SDK. |
| **Android ARM64 (`api 31+`)** | **Verified (NDK PAL + AAudio + JobPool + Core `.so` in CI)** | Cross-compiles freestanding AArch64 Mojo core (`malphas_core_android.o`, `36 KiB`) AND full Android NDK API 31+ PAL + portable Vulkan 1.3 renderer (`pal/pal_android.{h,c}`, `pal/vk_surfaces.c` `VK_KHR_android_surface`, touch/scroll/resize lifecycle, multi-threaded Stolas Dekker `JobPool` on Bionic `pthread`s, native Phoenix `AAudio` low-latency backend via `dlopen("libaaudio.so")`, `android/CMakeLists.txt`, `scripts/build_android_pal.py`) linked into `libmalphas_android_pal.so` with `0` warnings in CI. | Android APK/Gradle wrapper activity & physical Adreno/Mali GPU soak test remain next. |
| **Action/Axis Input, SoA Physics & Phoenix Spatial Audio** (`packages/input/`, `packages/physics/`, `modules/audio/`, `deps/phoenix/`) | **Verified** | Zero-dependency context-layered `InputActionMap` (chords, 1D/2D axes, deadzones, input buffering, live rebinding) wired into Player; freestanding 64B Planar SoA `PhysicsWorld` (`10,000` bodies in `1.24 ms/frame` single-threaded, `0`-write sleeping islands, Static/Kinematic/Dynamic modes, `Fixed`/`Distance`/`Hinge` joints, `BODY_FLAG_TRIGGER` + Collision/Trigger ECS event buffer, deterministic fixed-timestep accumulator with smooth visual interpolation, `raycast`/`spherecast`/`overlap`, Möller–Trumbore `TriMesh` raycast & sphere collision resolution, plus live PIE viewport collider wireframe overlay); freestanding keyframe scalar/transform curves (`packages/ecs/keyframes.mojo`) + `AnimRigPool`; zero-heap **`phx_audio`** (`deps/phoenix`, zero `miniaudio`) 64-voice FOA/HRTF spatial audio, 4× `W=8` SIMD physical modal impact banks (Metal/Stone/Wood/Glass), ITU-R BS.1770-4 `-1.0 dBTP` true-peak limiter, wait-free C11 SPSC PipeWire/ALSA/WASAPI/CoreAudio/AAudio PAL (`pal/pal_audio.c`), and cross-platform Vulkan/MoltenVK GPU 2D/3D FDTD room IR baking (`phx_vk_fdtd`). | Networking & multiplayer replication planned post-Phase 5. |

---

## Standalone Mojo Libraries (Use Without the Engine)

Each library has a proper `__init__.mojo` package interface, compiles in strict isolation (`pixi run test-standalone`), and precompiles under `mojo precompile --Werror` into standalone `.mojoc` packages (`pixi run build-packages`).

```text
   Layer 0 (0 internal deps)             Layer 1 (depends on math only)
  +-------------------+                 +------------------+
  | malphas_math      |<----------------+ malphas_ecs      |  Planar ECS
  +-------------------+<-------+        +------------------+
  | malphas_vfs       |        +--------+ malphas_sirius   |  Sirius GI
  | malphas_input     |        |        +------------------+
  | malphas_render_graph |        +--------+ malphas_physics   |  SoA Physics
  | stolas/ui       (ext)|        |        +-------------------+
  | phoenix/audio   (ext)|        +--------+ malphas_animation |  Skeletal Anim & IK
  +----------------------+                 +-------------------+
                                Engine assembly (optional):
                                deps/{stolas,phoenix}/pal/ + pal/ <-> runtime/abi/
                                  -> modules/{scene,renderer,anim_runtime,audio}/
                                    -> runtime/player/entry_player.mojo
                                    \-> runtime/workbench/entry_editor.mojo
```

| Package | Path | Artifact | Depends On | Provides |
| :--- | :--- | :--- | :--- | :--- |
| **`malphas_math`** | [`packages/math/`](packages/math/) | `dist/packages/math.mojoc` | — | Scalar `Vec2f`/`Vec3f`/`Vec4f`/`Quat` (`slerp`, `from_euler_xyz`)/`Mat3x4`/`Mat4f` (`perspective_vk`, `orthographic_vk`, `look_at`, `inverse_affine`) + `W = 8` SIMD transforms (`QuatTile`, `Mat3x4Tile`, `AabbTile`, `FrustumSIMD`), floating origin, Clarberg equal-area oct, `RGB9E5`. |
| **`malphas_vfs`** | [`packages/vfs/`](packages/vfs/) | `dist/packages/vfs.mojoc` | — | `MPAK0001` archive reader/writer with sorted FNV-1a TOC and zero-copy slices, generational `AssetRegistry`, `.mscene` binary scene format. |
| **`malphas_input`** | [`packages/input/`](packages/input/) | `dist/packages/input.mojoc` | — | Context-layered Action/Axis input map: modifier chords, 1D/2D axes with unit clamping & deadzones, input buffering, live rebinding over 16B `RawInputEvent`. |
| **`malphas_render_graph`** | [`packages/render_graph/`](packages/render_graph/) | `dist/packages/render_graph.mojoc` | — | Pure Vulkan 1.3 `synchronization2` declarative Render Graph compiler: automatic image/buffer barrier synthesis, multi-stage reader tracking, transient VRAM aliasing intervals, pass culling. |
| **`stolas_ui`** *(external submodule)* | [`deps/stolas`](https://github.com/calinrus-dev/stolas) | `dist/packages/ui.mojoc` | — | GPU-agnostic 64B SDF primitives, `MUIA0001` `1024x1024` baked SDF font/icon atlas (`UiFontMetrics` + `512x512` embedded fallback), frosted-glass blur & hover reveal flags, flex layout, clipping, scroll, themes, color picker, widgets. |
| **`phoenix_audio`** *(external submodule)* | [`deps/phoenix`](https://github.com/calinrus-dev/phoenix) | `dist/packages/phx_audio.mojoc` | — | Freestanding zero-heap RT audio DSP: FOA Ambisonics + Woodworth ITD/HRTF binaural decoder, 8x8 Householder FDN reverb, `W=8` SIMD modal & waveguide physical synthesis, 2D/3D FDTD room acoustics, ITU-R BS.1770-4 4× true-peak limiter. |
| **`malphas_sirius`** | [`packages/sirius/`](packages/sirius/) | `dist/packages/sirius.mojoc` | `math` | 32B fused `LightGuideCell`, lossless invertible 64-bit spatial keys, 2-choice `fmix64` probing, EMA, Clarberg CDF + defensive MIS, 32B `SiriusReservoir` ReSTIR WRS, variance-guided bilateral denoiser math, Tier 0 `128^3` 3-cascade Global SDF Clipmap. |
| **`malphas_ecs`** | [`packages/ecs/`](packages/ecs/) | `dist/packages/ecs.mojoc` | `math` | Planar ECS: per-field SoA (`PlanarView[T]`), `Cold[T]`, `AccessSpec` auto-DAG, `(IsA, Prefab)`, sparse sets, M:N relations, `SpatialGrid`, `AnimRigPool`, binary snapshots. |
| **`malphas_physics`** | [`packages/physics/`](packages/physics/) | `dist/packages/physics.mojoc` | `math` | Freestanding 64B Planar SoA rigid-body dynamics (zero-FFI buffer-backed or custom allocator): Sphere/Box/Capsule/Plane/TriMesh, spatial-hash broadphase, Sequential Impulse + Coulomb friction, `Fixed`/`Distance`/`Hinge` joints, trigger/collision event buffers, fixed-timestep visual interpolation, zero-write sleeping islands, 3D raycast/spherecast/overlap, **CCD continuous sphere sweep (`physics_sweep_sphere`) & 3D kinematic Character Controller (`physics_move_character` with collide-and-slide + auto-step)**. |
| **`malphas_animation`** | [`packages/animation/`](packages/animation/) | `dist/packages/animation.mojoc` | `math` | Freestanding zero-FFI skeletal animation & IK: `SkeletonAsset` + `Mat3x4` Inverse Bind Matrices & skinning palette, SoA clips with Step/Linear/Ease/Cubic-Hermite curves, crossfade/BoneMask partial-body/additive pose blending, loop-continuous root motion, zero-heap `AnimStateMachine`, analytic Two-Bone IK & clamped LookAt IK. |

### Consuming Standalone Libraries

```bash
# Option A: Precompiled .mojoc packages (fast builds, same Mojo 1.2.x version)
pixi run build-packages
mojo run -I dist/packages my_app.mojo

# Option B: Version-independent source archive (generated by build-packages)
tar -xzf dist/malphas-libs-src-0.1.0.tar.gz
mojo run -I malphas-libs my_app.mojo

# Option C: Multi-language freestanding C11 ABI SDK (C, C++, Rust, Zig, Python/NumPy zero-copy)
# Linux x86-64-v3 alpha only. Build the archive and verify it after extraction.
pixi run package-sdk
# See sdk/README.md for the C11, Python and Rust commands.
# To test the development build on the host instead, run
pixi run test-sdk
# Produces build/sdk/libmalphas_ecs.so (~102 KiB) + build/sdk/libmalphas_physics.so (~40 KiB)
# with pure C11 headers in sdk/include/ and verified C11/Python/Rust examples in sdk/examples/.
```

**SDK memory.** Query `mphys_world_required_bytes` from the loaded library before creating a world. The size now includes its handle and alignment padding. Reuse an old buffer only if it still fits. Keep the entire buffer writable and exclusive through destruction. Passing `NULL` selects one internal allocation.

For ECS, call `mecs_iter_slabs` with a null output to size the array. The return value always counts all matching slabs. Read at most `max_views` entries and fetch fresh views after structural changes.

---

## Quick Start

Requires [`pixi`](https://pixi.sh/) (provisions Mojo 1.2, Clang/LLD, LLVM tools, Slang, and Python 3.11+). Clone with `--recursive` (or run `git submodule update --init --recursive`) to fetch [`deps/stolas`](https://github.com/calinrus-dev/stolas) and [`deps/phoenix`](https://github.com/calinrus-dev/phoenix). Live rendering requires a Linux desktop with a Vulkan 1.3 driver (Wayland or X11/XCB) or Windows x64 (`pal_win32.exe`).

```bash
# 1. Run the authoritative test suite (identical to GitHub Actions CI)
pixi run test

# 2. Bake the architectural glTF 2.0 showcase and launch the Workbench or Player
pixi run run-editor
pixi run run-player

# 3. Bake a .glb / .gltf asset into .mpak and inspect it.
# Joint animation accepts dense LINEAR keys (the glTF default).
# STEP and CUBICSPLINE stop the bake before replacing the output.
# Re-export affected source clips with sampled linear keys and check the poses.
pixi run baker --in path/to/model.glb --out build/assets/custom.mpak --normalize-unit
pixi run baker --inspect build/assets/custom.mpak

# 4. Build all targets + relocatable release tarball (dist/malphas-engine-*.tar.gz)
pixi run dist

# 5. Control a running Workbench instance from CLI or an external agent
pixi run ctl status
pixi run ctl spatial
pixi run ctl screenshot --out viewport.png

# 6. Run the comparative CPU ECS benchmark suite (Flecs v4.2.0 & Bevy 0.20.1), live GPU benchmarks (#25 & #27), and Amazon Bistro 3-camera benchmark
python3 bench/run_all.py --full
pixi run bench-gpu --headless
pixi run bench-bistro
```

---

## Android Vulkan shaders

Run `pixi run build-android-shaders` with SPIRV-Tools installed. Pass `build/android-arm64-player/shaders` as the Android shader directory. The [Adreno smoke test](bench/ANDROID.md) covers offscreen rendering on one physical device. Window presentation and APK packaging remain untested.

## Cross-Compilation & Release Packaging

All commands below are verified in CI (`pixi run dist`):

- **Linux Host (`x86_64`)**: `pixi run build-editor`, `pixi run build-player`, `pixi run build-pal` → `libmalphas_core.so` (`0` editor symbols in player) + `pal_posix`.
- **Windows x64 Freestanding Core & Player Zip**: `pixi run build-win64` / `pixi run build-win64-player` → zero-CRT `malphas_core.dll` (`44 KiB` player, `825 KiB` editor, 4 C ABI exports, `/NOENTRY`) cross-linked from Linux without a Windows SDK; `python3 scripts/package_dist.py --win64-zip` packages & SHA-256 verifies `dist/malphas-player-0.1.0-win64-x86_64.zip` on Windows CI.
- **Android arm64 (API 31+) Core & NDK PAL**: `pixi run build-android` + `pixi run build-android-pal` → freestanding `malphas_core_android.o` (`36 KiB`) linked with the full portable Vulkan 1.3 PAL (`pal_android.c` + `stolas_jobs.c` + `phx_audio_backends.c` AAudio + `vk_surfaces.c` `VK_KHR_android_surface`, `android/CMakeLists.txt`) into `libmalphas_android_pal.so` (verified by `llvm-nm` in CI). Use a null or empty `core_so_path` for the linked Player. An explicit path must load and provide the complete lifecycle. Check every `malphas_android_step` result.
- **macOS Apple Silicon (`arm64`) PAL**: `python3 scripts/verify_abi.py --compile-pal` on macOS compiles `pal_posix` + `pal_macos_win.c` + upstream `deps/stolas/pal/stolas_macos.m` (Cocoa `NSWindow` + `CAMetalLayer` + `VK_EXT_metal_surface` + `VK_KHR_portability_subset`) + CoreAudio/MoltenVK FDTD + all C11 verification suites natively in CI (`macos-latest`).
- **Relocatable SDK & Standalone Player Shipping Bundles (`pixi run dist`)**:
  - `dist/malphas-engine-0.1.0-linux-x86_64.tar.gz`: Full FHS SDK bundle containing relocatable launchers (`bin/malphas-editor`, `bin/malphas-player`, `bin/malphas-baker`, `bin/malphas-ctl`), shared cores, all 47 SPIR-V shaders (SiriusCore HDR + motion + half-G-buffer + tonemap, SiriusGI Vose emissive RIS + ReSTIR spatial + 3-pass SVGF, SiriusSpecular area sun shadows + RTAO/GTAO + GGX VNDF RT/SSR reflections + forward glass, GPU Kawase UI blur, Tier-1 `VK_KHR_ray_query` & Tier-0 Global SDF Clipmap variants), baked textured `showcase.mpak`, baked `1024x1024` `ui_atlas.mui`, all 8 `.mojoc` packages, C11 ABI SDK headers (including `pal_audio.h`, `pal_stream.h`, `stolas_*.h`, `phx_*.h`) + `lib/pkgconfig/malphas-abi.pc`, cross-compiled cores, `manifest.json`, and `SHA256SUMS`.
  - `dist/malphas-player-0.1.0-linux-x86_64.tar.gz`: Standalone zero-editor player shipping bundle with zstd-compressed `showcase.mpak.zst` (auto-hydrated on launch), all 47 SPIR-V shaders, `manifest.json`, `SHA256SUMS`, and strictly **`0` bytes / `0` symbols** of `runtime/workbench/` — automatically extracted, SHA-256 + round-trip decompressed, and `--headless-check` verified out-of-tree in `/tmp`.
  - On first run, zstd archives require the `zstd` command or Python with `compression.zstd`. Archives built with the zlib fallback require Python with `zlib`.
  - Both archive checks run `--check-player` to load the core, initialize a world, tick and shut down, then `--headless-check` to probe the PAL. Neither requires a display or GPU. Use `--headless-render` to exercise Vulkan.

---

## Restarting a Player world

A Player host owns one world per frame state. For a fresh start, call `malphas_shutdown` before `malphas_init`. For hot reload, pass the current world to `malphas_reload`. Starting another world on top of a live one returns `-5` and leaves the original world intact.

## Repository Layout & Documentation

| Path | Contents |
| :--- | :--- |
| [`deps/stolas/`](https://github.com/calinrus-dev/stolas) | Shared external C11 PAL & GPU SDF UI submodule: Wayland/XCB/macOS Cocoa windowing (`stolas_wayland.c`, `stolas_xcb.c`, `stolas_macos.m`), lock-free Dekker `JobPool` (`stolas_jobs.c` across Linux/macOS/Android), TLSF VRAM allocator (`stolas_vk_alloc.c`), Win64 `/NOENTRY` KGEN shim (`stolas_kgen_shim.c`), Mojo 1.2 SDF UI (`src/ui/` including tactile sliders/progress/easing), UI SDF/Kawase blur Slang shaders, and `1024x1024` `ui_atlas.mui`. |
| [`deps/phoenix/`](https://github.com/calinrus-dev/phoenix) | Shared external spatial audio & physical acoustics submodule: freestanding Mojo `phx_audio` DSP (FOA/HRTF, 8x8 FDN, modal/waveguide synthesis, FDTD, true-peak limiter) + C11 PipeWire/ALSA/WASAPI/CoreAudio/AAudio PAL (`phx_audio_io.c`, `phx_audio_backends.c`) + Vulkan/MoltenVK GPU FDTD IR baker (`phx_vk_fdtd.c`). |
| [`pal/`](pal/) | Engine-specific C11 platform host & Vulkan 1.3 renderer: POSIX/Win32/Android entry harnesses, native `VK_KHR_win32_surface` swapchain (`vk_win32.c`), modular swapchain/capture/image lifecycle (`vk_swapchain.c`), thin Stolas/Phoenix adapters (`pal_audio.c`), reproducible camera/percentile bench harness (`pal_bench.c`), non-blocking async `.mpak` streaming (`pal_stream.c`: Linux `io_uring` + Win32 Overlapped), render graph (`vk_graph.c`), MPAK/MMESH/MMAT/MTEX/KTX2(BC7/ASTC) loaders with batched 32 MiB staging uploads (`vk_mesh.c`, `vk_tex.c`), hardware `VK_KHR_acceleration_structure` BLAS/TLAS manager (`vk_rt.c`), Sirius Phase 3 ReSTIR/Denoiser/SDF Clipmap manager (`vk_sirius.c`), SiriusCore linear HDR/motion/half-G-buffer/tonemap manager (`vk_post.c`), SiriusSpecular shadow/RTAO/GGX reflection manager (`vk_specular.c`), opt-in `GPU_SWARM` manager (`vk_swarm.c`), dynamic renderer (`vk_renderer.c`), and hardened AI/IPC bridge (`pal_ai.c`, `pal_ai_tools.c`). |
| [`packages/`](packages/) | Freestanding standalone Mojo 1.2 libraries (`math/`, `vfs/`, `input/`, `render_graph/`, `sirius/`, `ecs/`, `physics/`, `animation/`) — strictly 0 engine/ABI/workbench dependencies. |
| [`sdk/`](sdk/) | Multi-language freestanding C11 ABI SDK (`include/malphas_{ecs,physics}.h`, `capi/`, and verified C11/Python/Rust zero-copy SoA consumers in `examples/`). |
| [`modules/`](modules/) | Opt-in engine integration modules (`scene/`, `renderer/`, `anim_runtime/`, `audio/`) wiring standalone packages to ECS and the host ABI. |
| [`runtime/`](runtime/) | Engine composition & tools (`abi/` host C-ABI mirror, `player/entry_player.mojo` zero-workbench player, `workbench/` Malphas Workbench SDF editor & bilingual command bus). |
| [`shaders/`](shaders/) | Modular engine Slang sources (`<= 800` lines/file hygiene-gated, compiled via pinned Slang `2026.14` + `spirv-opt -O` + `spirv-val` into 47 SPIR-V 1.5 modules): shared GPU structs, Punchy AgX/ACES/Neutral tone mappers, Turquin multi-scattering GGX, unprojected Rayleigh/Mie atmospheric sky & Sirius helpers (`scene_common.slang`), Visibility Buffer raster (`visibility.slang`), full-res motion vectors & half-res packed G-buffer (`motion_gbuf.slang`), half-res area sun shadows + RTAO/GTAO (`shadow_ao.slang`), Heitz GGX VNDF RT / Hi-Z SSR reflections (`specular_rt.slang`), forward translucent glass (`forward_alpha.slang`), RayQuery-free linear HDR resolve with shared `2x2` bilateral upsample (`visibility_resolve.slang`), sRGB-safe filmic display composite (`tonemap_post.slang`), scene scatter, GPU TLAS instance builder, `GPU_SWARM` compute, Hi-Z build + 2-phase indirect cull, and Sirius GI guide/invalidate/Vose emissive RIS + ReSTIR PT + spatial reuse/3-pass SVGF/Tier-0 Global SDF Clipmap. |
| [`assets/`](assets/) | Committed source showcase asset: [`malphas_sanctum.glb`](assets/malphas_sanctum.glb) (11-mesh Blender-authored showcase); baked `ui_atlas.mui` is sourced from `deps/stolas/assets/ui_atlas.mui`. |
| [`scripts/`](scripts/) | Build, baking, brand/scene authoring, packaging, CLI control, and static audit scripts (`build_core.py`, `build_shaders.py`, `malphas_baker.py`, `build_sanctum_scene.py`, `gen_brand_assets.py`, `package_dist.py`, `malphas_ctl.py`, `check_hygiene.py`, `verify_abi.py`, `check_standalone_packages.py`). |
| [`bench/`](bench/) | Reproducible 24-benchmark CPU ECS suite against Flecs v4.2.0 and Bevy 0.20.1 ([`bench/RESULTS.md`](bench/RESULTS.md)), live Vulkan 1.3 GPU benchmarks `#25` & `#27` up to 1,000,000 entities ([`bench/GPU_RESULTS.md`](bench/GPU_RESULTS.md)), and the 3-camera Amazon Lumberyard Bistro Exterior benchmark ([`bench/BISTRO_RESULTS.md`](bench/BISTRO_RESULTS.md), [`bench/colab_l4_bistro.sh`](bench/colab_l4_bistro.sh)). |
| [`docs/brand/`](docs/brand/) | Official minimalist Raven-Architect M brand suite: dark/light SVG & PNG marks, architectural circular seals, app icon, and GitHub hero headers. |
| [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) | Layer graph, binary C ABI, Planar ECS, VFS, RHI, Sirius GI, UI, and Workbench internals. |
| [`docs/ROADMAP.md`](docs/ROADMAP.md) | Shipped capabilities, honest remaining gaps, planned milestones, and external dependency policy. |
| [`docs/NAMING_GUIDE.md`](docs/NAMING_GUIDE.md) | Module names, symbol prefixes, Mojo idioms, and no-versioning rules. |
| [`docs/ENGINEERING_STANDARDS.md`](docs/ENGINEERING_STANDARDS.md) | File-size budgets (`<= 800` lines), isolation rules, cache discipline, and sanitizer requirements. |

## Contributing & License

See [`CONTRIBUTING.md`](CONTRIBUTING.md) (and [`AGENTS.md`](AGENTS.md) for automated contributors). Dual-licensed under either **MIT** ([`LICENSE-MIT`](LICENSE-MIT)) or **Apache-2.0** ([`LICENSE-APACHE`](LICENSE-APACHE)), at your option.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/malphas-seal-obsidian.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/brand/malphas-seal-light.png" />
    <img src="docs/brand/malphas-seal-obsidian.png" alt="Malphas Engine Official Architectural Seal" width="128" />
  </picture>
</p>
