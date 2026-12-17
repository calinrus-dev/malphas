# Malphas Engine

Malphas is a game engine in development. It uses Mojo for simulation and a Vulkan renderer for the workbench. [Phoenix](https://github.com/calinrus-dev/phoenix) provides audio. [Stolas](https://github.com/calinrus-dev/stolas) provides platform and UI code.

## Accessing simulation data

The [Python example](sdk/examples/example_numpy_zerocopy.py) creates 2,048 entities, maps their position and velocity columns into NumPy and writes directly into engine memory. It then reads the first position through the C interface to check that both views refer to the same data. The example uses ctypes when NumPy is unavailable.

With [Pixi](https://pixi.sh/) installed and the Git submodules initialized, run `pixi run test-sdk`. The output identifies which Python path ran. For the renderer, see [Quick Start](#quick-start). For the exact set of packages that can build independently, see the [isolation check](scripts/check_standalone_packages.py).

<details>
<summary>Vulkan build checks</summary>

<p align="center">
  <img src="https://img.shields.io/badge/Vulkan-1.3%20Dynamic%20Rendering-11141A.svg" alt="Vulkan 1.3" />
  <img src="https://img.shields.io/badge/SPIR--V-47%20Validated%20Modules-11141A.svg" alt="47 SPIR-V Modules" />
</p>

The [shader build](scripts/build_shaders.py) compiles and validates the modules for the Vulkan renderer. See the [CI runs](https://github.com/calinrus-dev/malphas-engine/actions/workflows/ci.yml) for the status of each target.

</details>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/workbench_pbr_sirius.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/workbench_sanctum_light.png" />
    <img src="docs/assets/workbench_pbr_sirius.png" alt="Malphas Workbench rendering The Malphas Sanctum at 1080p with Punchy AgX, hardware VK_KHR_ray_query shadows, Sirius GI, and Kawase frosted-glass SDF UI on RTX 3070 Ti" width="32%" />
  </picture>
  <img src="docs/assets/bistro_exterior_rt1.jpg" alt="Bistro Exterior rendered with Sirius GI and ray queries" width="32%" />
  <img src="docs/assets/sponza2022_atrium_rt1.jpg" alt="Intel Sponza 2022 atrium rendered with Sirius GI and ray queries" width="32%" />
</p>
<p align="center">
  <sub><em>Vulkan captures on RTX 3070 Ti, from left to right — Malphas Workbench, <a href="bench/BISTRO_RESULTS.md">Bistro Exterior</a> and <a href="bench/SPONZA2022_RESULTS.md">Sponza 2022</a>. See also the <a href="bench/ZERODAY_RESULTS.md">synthetic emissive stress test</a>. These historical captures predate the packed-scene ray coverage correction. See the <a href="docs/ROADMAP.md">SDF coverage limits</a> before comparing rendering paths.</em></sub>
</p>

---

## Platform & Capability Matrix

The [CI workflow](.github/workflows/ci.yml) checks builds, packaging and regression fixtures. Hardware measurements are separate runs with the machine and settings listed in each report.

| Area | Status | Scope | Limitations |
| :--- | :--- | :--- | :--- |
| **8 Malphas Packages + Stolas UI + Phoenix Audio** (`math`, `vfs`, `input`, `render_graph`, `sirius`, `ecs`, `physics`, `animation`, `stolas/ui`, `phoenix/phx_audio`) | **Verified** | Isolated compilation (`pixi run test-standalone` — `10/10`), `--Werror` `.mojoc` precompilation (`pixi run build-packages`), zero-FFI buffer-backed initialization (`List[UInt8]` for `physics`/`animation`), out-of-tree external consumer import, source tarball (`malphas-libs-src-*.tar.gz`). | `.mojoc` binaries are pinned to the exact Mojo compiler version; use the source tarball across compiler upgrades. |
| **Planar ECS and GPU swarm** | CPU microbenchmarks and Vulkan tests | [CPU results](bench/RESULTS.md) cover 22 shared cases against Flecs and Bevy ECS. Snapshot and animation cases are separate. [GPU tests](bench/GPU_RESULTS.md) exercise up to one million swarm instances. | The CPU comparison excludes renderers and presentation. |
| **Offline glTF 2.0 / GLB, BC7/KTX2 Baker & Async Streaming** (`scripts/malphas_baker.py`, `pal/pal_stream.c`) | **Verified** | Full glTF 2.0 scene node `T*R*S`/matrix hierarchy traversal with **true glTF mesh instancing (`--instanced` -> `MINST001` `instances.minst`)**, **glTF 2.0 skeletal skinning, multi-clip animation & morph target baking (`MSKIN001` `skin/*.mskin`, `MANIM001` `anim/0..15.manim`, `MMORP001` `morph/*.mmorph` up to 8 targets/mesh)**, **`KHR_texture_basisu` raw KTX2 passthrough**, **`ALPHA_MASK`/`alphaCutoff`/`doubleSided`/`ALPHA_BLEND`/`KHR_materials_transmission` (`materials_flags.bin`)**, pure-stdlib PNG decoder (+ optional Pillow JPEG/WebP fallback), **pure-Python BC7 Mode 6 + KTX2 block-compressed emitter**, mipmapped `MTEX0001` & `KTX2` (BC7/ASTC4x4) GPU upload (`pal/vk_tex.c`), smooth normals/tangents, `64v/124t` spatial meshlets, zstd `.mpak.zst` compression (up to `1 GiB` `.mpak`), and **non-blocking async `.mpak` streaming** (`pal/pal_stream.c`: Linux `io_uring` direct syscall + POSIX fallback + Win32 Overlapped, `0` leaks over 50 cycles). Bakes [`assets/malphas_sanctum.glb`](assets/malphas_sanctum.glb) (`11` meshes, `26,884` tris, `10` PBR materials, `20` mipmapped textures) and Khronos `DamagedHelmet.glb`. | Automated PSNR/SSIM character showcase regression suite remains next. |
| **Vulkan 1.3 and Sirius GI** | Hardware checks below | Visibility buffer, GPU skinning, sun shadows, SDF and ray queries, temporal filtering and HDR post-processing. | The opaque pass evaluates up to 1024 packed lights. ECS sync supplies up to 256. [Local shadows](bench/LIGHTS.md) use at most six hardware rays per pixel. SDF has no local shadows. Compare GPU reports only under matching scene and feature settings. |
| **Malphas Workbench & Bilingual Agent Bus** (`runtime/workbench/`) | **Verified** | Obsidian Dark & Alabaster Stone Light palettes with Sirius Emerald default accent, minimalist Raven emblem File/App dropdown menu top-left (no text wordmark), offline-baked **`1024x1024` R8 Euclidean SDF font (`FiraSans-Medium`) & 58 uniform-stroke technical SDF icons** (`deps/stolas/assets/ui_atlas.mui`, `1.0 MiB` `MUIA0001` with embedded `512x512` standalone fallback), real GPU **Kawase frosted-glass backdrop blur** & **hover proximity reveal lighting**, **data-oriented Dual-Lens Scene Outliner** (Hierarchy + Archetype/Component filter chips `All | Mesh | Light | Cam | Dyn` + Quick-Create Primitive/Light/Camera popover), **smart functional Inspector** (archetype signature summary, 1-click Reset Transform, live `FieldDesc` cards for `SceneLight`/`PbrMaterial`/`SceneCamera`/`SceneEnvironment`/`SceneAnimator`, unified `+ Add / Toggle Component` popover, **live Animation & Morphs card** wired to bilingual `CMD_SET_ANIM` / `set_animation` covering playback, clip crossfade, morph weights, FSM triggers, layers & IK), **`Ctrl+K` bilingual Command Palette**, smooth ease-out camera focus returning to an idle wait, **full 3D Move/Rotate/Scale gizmos**, **tabbed bottom Asset Browser over `malphas_vfs` (`B` / `Ctrl+3`) with viewport drag-and-drop 3D placement ghost previews**, **live GPU/TLSF/ECS Profiler HUD (`P`) with `EcsSchedule` parallel DAG wave visualization**, single 64B `EditorCommand` chokepoint, 8-slot RAM checkpoints (`auto:pre-agent`), `spatial_view` + on-demand viewport capture, `pixi run ctl`, `0` workbench symbols in `host-player` and `win64-player`. | Multi-window OS pop-out docking planned post-Phase 5. |
| **Linux x86_64** | Player verified | Wayland, XCB and headless rendering. Both extracted archives exercise Player initialization, one tick and shutdown. | Validate the editor runtime dependencies and installed headers outside Pixi. |
| **Windows x64** | Build and PAL check | Linux cross-builds the cores. Windows compiles the Vulkan host under MSVC and checks a ZIP manifest. | The ZIP job can pass without the core or shaders. Verify a complete extracted Player on Windows. |
| **macOS Apple Silicon** | Build check | Apple Clang compiles the Cocoa, Metal surface and Vulkan integration in CI. | Verify a rendered scene on hardware. |
| **Android ARM64** | Build and offscreen rendering | CI cross-compiles the NDK host and links the core. [Device tests](bench/ANDROID.md) cover both rendering paths on Adreno 830. | Native surface, touch, lifecycle and APK installation need device tests. |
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
# with pure C11 headers in sdk/include/ and C11, Python and optional Rust examples in sdk/examples/.
```

**SDK memory.** Query `mphys_world_required_bytes` from the loaded library before creating a world. The size now includes its handle and alignment padding. Reuse an old buffer only if it still fits. Keep the entire buffer writable and exclusive through destruction. Passing `NULL` selects one internal allocation.

For ECS, call `mecs_iter_slabs` with a null output to size the array. The return value always counts all matching slabs. Read at most `max_views` entries and fetch fresh views after structural changes.

---

## Quick Start

The [Workbench guide](docs/WORKBENCH.md) covers scene editing, file recovery, playback and host integration.

Requires [`pixi`](https://pixi.sh/) (provisions Mojo 1.2, Clang/LLD, LLVM tools, Slang, and Python 3.11+). Clone with `--recursive` (or run `git submodule update --init --recursive`) to fetch [`deps/stolas`](https://github.com/calinrus-dev/stolas) and [`deps/phoenix`](https://github.com/calinrus-dev/phoenix). Live rendering requires a Linux desktop with a Vulkan 1.3 driver (Wayland or X11/XCB) or Windows x64 (`pal_win32.exe`).

```bash
# 1. Run the authoritative test suite (identical to GitHub Actions CI)
pixi run test

# 2. Bake the architectural glTF 2.0 showcase and launch the Workbench or Player
pixi run run-editor
pixi run run-player

# 3. Bake a .glb / .gltf asset into .mpak and inspect it.
# Static KHR_lights_punctual nodes replace the Player spot and default sun.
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

The [CI workflow](.github/workflows/ci.yml) separates cross-compilation, packaging and platform-specific checks.

- **Linux Host (`x86_64`)**: `pixi run build-editor`, `pixi run build-player`, `pixi run build-pal` → `libmalphas_core.so` (`0` editor symbols in player) + `pal_posix`.
- **Windows x64:** `pixi run build-win64` and `pixi run build-win64-player` build the DLLs. Stage the DLL and shaders with the Windows host before running `python3 scripts/package_dist.py --win64-zip`. Inspect the archive for both resources.
- **Android arm64 (API 31+) Core & NDK PAL**: `pixi run build-android` + `pixi run build-android-pal` → freestanding `malphas_core_android.o` (`36 KiB`) linked with the full portable Vulkan 1.3 PAL (`pal_android.c` + `stolas_jobs.c` + `phx_audio_backends.c` AAudio + `vk_surfaces.c` `VK_KHR_android_surface`, `android/CMakeLists.txt`) into `libmalphas_android_pal.so` (verified by `llvm-nm` in CI). Use a null or empty `core_so_path` for the linked Player. An explicit path must load and provide the complete lifecycle. Check every `malphas_android_step` result.
- **macOS Apple Silicon (`arm64`) PAL**: `python3 scripts/verify_abi.py --compile-pal` on macOS compiles `pal_posix` + `pal_macos_win.c` + upstream `deps/stolas/pal/stolas_macos.m` (Cocoa `NSWindow` + `CAMetalLayer` + `VK_EXT_metal_surface` + `VK_KHR_portability_subset`) + CoreAudio/MoltenVK FDTD + all C11 verification suites natively in CI (`macos-latest`).
- **Linux archives (`pixi run dist`)**
  - `dist/malphas-engine-0.1.0-linux-x86_64.tar.gz` contains the editor, Player, tools, shaders, assets, packages, headers and checksums. For a simulation client, use the smaller [standalone C11 SDK](sdk/README.md).
  - `dist/malphas-player-0.1.0-linux-x86_64.tar.gz`: Standalone zero-editor player shipping bundle with zstd-compressed `showcase.mpak.zst` (auto-hydrated on launch), all 47 SPIR-V shaders, `manifest.json`, `SHA256SUMS`, and strictly **`0` bytes / `0` symbols** of `runtime/workbench/` — automatically extracted, SHA-256 + round-trip decompressed, and `--headless-check` verified out-of-tree in `/tmp`.
  - On first run, zstd archives require the `zstd` command or Python with `compression.zstd`. Archives built with the zlib fallback require Python with `zlib`.
  - Both archive checks run `--check-player` to load the core, initialize a world, tick and shut down, then `--headless-check` to probe the PAL. Neither requires a display or GPU. Use `--headless-render` to exercise Vulkan.

---

## Restarting a Player world

A Player host owns one world per frame state. For a fresh start, call `malphas_shutdown` before `malphas_init`. For hot reload, pass the current world to `malphas_reload`. Starting another world on top of a live one returns `-5` and leaves the original world intact.

## Repository Layout & Documentation

| Path | Contents |
| :--- | :--- |
| [`deps/stolas/`](https://github.com/calinrus-dev/stolas) | Shared external C11 PAL & GPU SDF UI submodule: Wayland/XCB/macOS Cocoa windowing (`stolas_wayland.c`, `stolas_xcb.c`, `stolas_macos.m`), worker pool (`stolas_jobs.c` across Linux/macOS/Android), TLSF VRAM allocator (`stolas_vk_alloc.c`), Win64 `/NOENTRY` KGEN shim (`stolas_kgen_shim.c`), Mojo 1.2 SDF UI (`src/ui/` including tactile sliders/progress/easing), UI SDF/Kawase blur Slang shaders, and `1024x1024` `ui_atlas.mui`. |
| [`deps/phoenix/`](https://github.com/calinrus-dev/phoenix) | Shared external spatial audio & physical acoustics submodule: freestanding Mojo `phx_audio` DSP (FOA/HRTF, 8x8 FDN, modal/waveguide synthesis, FDTD, true-peak limiter) + C11 PipeWire/ALSA/WASAPI/CoreAudio/AAudio PAL (`phx_audio_io.c`, `phx_audio_backends.c`) + Vulkan/MoltenVK GPU FDTD IR baker (`phx_vk_fdtd.c`). |
| [`pal/`](pal/) | Engine-specific C11 platform host & Vulkan 1.3 renderer: POSIX/Win32/Android entry harnesses, native `VK_KHR_win32_surface` swapchain (`vk_win32.c`), modular swapchain/capture/image lifecycle (`vk_swapchain.c`), thin Stolas/Phoenix adapters (`pal_audio.c`), reproducible camera/percentile bench harness (`pal_bench.c`), non-blocking async `.mpak` streaming (`pal_stream.c`: Linux `io_uring` + Win32 Overlapped), render graph (`vk_graph.c`), MPAK/MMESH/MMAT/MTEX/KTX2(BC7/ASTC) loaders with batched 32 MiB staging uploads (`vk_mesh.c`, `vk_tex.c`), hardware `VK_KHR_acceleration_structure` BLAS/TLAS manager (`vk_rt.c`), Sirius Phase 3 ReSTIR/Denoiser/SDF Clipmap manager (`vk_sirius.c`), SiriusCore linear HDR/motion/half-G-buffer/tonemap manager (`vk_post.c`), SiriusSpecular shadow/RTAO/GGX reflection manager (`vk_specular.c`), opt-in `GPU_SWARM` manager (`vk_swarm.c`), dynamic renderer (`vk_renderer.c`), and hardened AI/IPC bridge (`pal_ai.c`, `pal_ai_tools.c`). |
| [`packages/`](packages/) | Freestanding standalone Mojo 1.2 libraries (`math/`, `vfs/`, `input/`, `render_graph/`, `sirius/`, `ecs/`, `physics/`, `animation/`) — strictly 0 engine/ABI/workbench dependencies. |
| [`sdk/`](sdk/) | Multi-language freestanding C11 ABI SDK (`include/malphas_{ecs,physics}.h`, `capi/`, and C11, Python and Rust SoA consumers in `examples/`). |
| [`modules/`](modules/) | Opt-in engine integration modules (`scene/`, `renderer/`, `anim_runtime/`, `audio/`) wiring standalone packages to ECS and the host ABI. |
| [`runtime/`](runtime/) | Engine composition & tools (`abi/` host C-ABI mirror, `player/entry_player.mojo` zero-workbench player, `workbench/` Malphas Workbench SDF editor & bilingual command bus). |
| [`shaders/`](shaders/) | Modular engine Slang sources (`<= 800` lines/file hygiene-gated, compiled via pinned Slang `2026.14` + `spirv-opt -O` + `spirv-val` into 47 SPIR-V 1.5 modules): shared GPU structs, Punchy AgX/ACES/Neutral tone mappers, Turquin multi-scattering GGX, unprojected Rayleigh/Mie atmospheric sky & Sirius helpers (`scene_common.slang`), Visibility Buffer raster (`visibility.slang`), full-res motion vectors & half-res packed G-buffer (`motion_gbuf.slang`), half-res area sun shadows + RTAO/GTAO (`shadow_ao.slang`), Heitz GGX VNDF RT / Hi-Z SSR reflections (`specular_rt.slang`), forward translucent glass (`forward_alpha.slang`), RayQuery-free linear HDR resolve with shared `2x2` bilateral upsample (`visibility_resolve.slang`), sRGB-safe filmic display composite (`tonemap_post.slang`), scene scatter, GPU TLAS instance builder, `GPU_SWARM` compute, Hi-Z build + 2-phase indirect cull, and Sirius GI guide/invalidate/Vose emissive RIS + ReSTIR PT + spatial reuse/3-pass SVGF/Tier-0 Global SDF Clipmap. |
| [`assets/`](assets/) | Committed source showcase asset: [`malphas_sanctum.glb`](assets/malphas_sanctum.glb) (11-mesh Blender-authored showcase); baked `ui_atlas.mui` is sourced from `deps/stolas/assets/ui_atlas.mui`. |
| [`scripts/`](scripts/) | Build, baking, brand/scene authoring, packaging, CLI control, and static audit scripts (`build_core.py`, `build_shaders.py`, `malphas_baker.py`, `build_sanctum_scene.py`, `gen_brand_assets.py`, `package_dist.py`, `malphas_ctl.py`, `check_hygiene.py`, `verify_abi.py`, `check_standalone_packages.py`). |
| [`bench/`](bench/) | 24 CPU cases including 22 shared ECS microbenchmarks against Flecs v4.2.0 and Bevy 0.20.1 ([`bench/RESULTS.md`](bench/RESULTS.md)), live Vulkan 1.3 GPU benchmarks `#25` & `#27` up to 1,000,000 entities ([`bench/GPU_RESULTS.md`](bench/GPU_RESULTS.md)), and the 3-camera Amazon Lumberyard Bistro Exterior benchmark ([`bench/BISTRO_RESULTS.md`](bench/BISTRO_RESULTS.md), [`bench/colab_l4_bistro.sh`](bench/colab_l4_bistro.sh)). |
| [`docs/brand/`](docs/brand/) | Official minimalist Raven-Architect M brand suite: dark/light SVG & PNG marks, architectural circular seals, app icon, and GitHub hero headers. |
| [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) | Layer graph, binary C ABI, Planar ECS, VFS, RHI, Sirius GI, UI, and Workbench internals. |
| [`docs/ROADMAP.md`](docs/ROADMAP.md) | Shipped capabilities, honest remaining gaps, planned milestones, and external dependency policy. |
| [`docs/NAMING_GUIDE.md`](docs/NAMING_GUIDE.md) | Module names, symbol prefixes, Mojo idioms, and no-versioning rules. |
| [`docs/ENGINEERING_STANDARDS.md`](docs/ENGINEERING_STANDARDS.md) | File-size budgets (`<= 800` lines), isolation rules, cache discipline, and sanitizer requirements. |

## Contributing & License

Start with [the contribution guide](CONTRIBUTING.md). You can reproduce a bug, improve instructions, review a change or [pick a draft that needs implementation](https://github.com/calinrus-dev/malphas-engine/pulls?q=is%3Apr+is%3Aopen+draft%3Atrue+in%3Abody+%22Implementation+pending%22). Coordinate in the existing thread. [The first checks](CONTRIBUTING.md#choose-a-check) run with Python alone. AI agents should read [AGENTS.md](AGENTS.md) before editing.

Dual-licensed under either **MIT** ([`LICENSE-MIT`](LICENSE-MIT)) or **Apache-2.0** ([`LICENSE-APACHE`](LICENSE-APACHE)), at your option.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/malphas-seal-obsidian.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/brand/malphas-seal-light.png" />
    <img src="docs/brand/malphas-seal-obsidian.png" alt="Malphas Engine Official Architectural Seal" width="128" />
  </picture>
</p>
