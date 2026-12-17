# Malphas Engine

Malphas is a game engine in development. Build a scene in **Malphas Workbench**, run a simulation in **Player**, or use the **ECS and physics libraries** in your own process. Simulation runs in Mojo. A C11 host connects the core to Vulkan, [Stolas](https://github.com/calinrus-dev/stolas) supplies platform and UI code, and [Phoenix](https://github.com/calinrus-dev/phoenix) provides audio.

[Quick Start](#quick-start) · [Edit a scene](docs/WORKBENCH.md) · [Use the C11 SDK](sdk/README.md) · [Architecture](docs/ARCHITECTURE.md) · [Benchmarks](bench/README.md) · [Roadmap](docs/ROADMAP.md)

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

**Starting on Linux?** Follow [setup from a clone or pull request](docs/SETUP.md). Run `python3 scripts/setup_workbench.py --check` to see the plan before installing or building.

---

## Quick Start

Use a Linux x86-64 checkout for this walkthrough. Install Git and [Pixi](https://pixi.sh/). Start with an asset check that needs neither a window nor a GPU. The workspace requires Mojo 1.2.0 or later. [pixi.lock](pixi.lock) selects the exact compiler used for the build.

```bash
git clone --recurse-submodules https://github.com/calinrus-dev/malphas-engine.git
cd malphas-engine
pixi install --locked
pixi run --frozen mojo --version
pixi run --frozen test-baker
```

Look for `PASS BAKER SELF-TEST`, `PASS BAKER` and `MPAK OK`. The archive reader checks `build/assets/showcase.mpak` after the baker converts [Malphas Sanctum](assets/malphas_sanctum.glb). You can now choose a path.

| Goal | Command from the repository root | What to check |
| --- | --- | --- |
| Make a scene | `pixi run project-editor` | Open the [Workbench guide](docs/WORKBENCH.md) and try the save and reopen exercise with built-in meshes. |
| Explore the showcase | `pixi run run-editor` | Inspect the packed scene. Save work explicitly before closing. |
| Run the showcase without editor code | `pixi run run-player` | Check for a visible frame and responsive input. This task uses the packaged scene data, separate from a project's Play session. |
| Work with simulation data | `pixi run test-sdk` | The [Python example](sdk/examples/example_numpy_zerocopy.py) maps columns for 2,048 entities and checks a write through the C interface. Output identifies NumPy or the ctypes fallback. |
| Import the libraries in Mojo | `pixi run test-standalone` | Check for ten isolated package builds. See [using the libraries](#consuming-standalone-libraries). |
| Validate a contribution | `pixi run test` followed by `pixi run dist` | Review the [contributor checks](CONTRIBUTING.md) and the [separate CI jobs](.github/workflows/ci.yml) for native targets. |

The windowed commands need a Vulkan 1.3 driver and a Wayland or X11/XCB session. For an existing checkout, run `git submodule update --init --recursive` before a build. If the editor cannot start, run `pixi run build-shaders`, `pixi run build-pal` and `pixi run build-editor` separately. Check for `slangc` in the Pixi environment and install SPIRV-Tools for independent `spirv-val` validation. Rebuild compiled Mojo packages after changing compilers.

### Accessing simulation data

Use [the SDK examples](sdk/README.md) to create a world and borrow its columns. For a build outside the source tree, run `pixi run package-sdk` on Linux x86-64 and extract the standalone archive. It targets glibc and x86-64-v3. Keep the header and library from the same package.

## Platform & Capability Matrix

The [CI jobs](.github/workflows/ci.yml) cover different layers. Check the [run for your revision](https://github.com/calinrus-dev/malphas-engine/actions/workflows/ci.yml) before attributing a result to a build.

| Platform | Automated evidence | Separate runtime check |
| --- | --- | --- |
| Linux x86-64 | `pixi run dist` extracts both archives and runs a Player lifecycle and host probe. CI also runs [Player restart](tests/test_player_lifecycle.c). | Launch the extracted editor outside the checkout. Verify dependencies, a rendered frame, input and save/reopen on the target machine. |
| Windows x64 | Linux builds the cores. The Windows job compiles the host with MSVC and checks a ZIP created in a separate workspace. | Inspect the ZIP for a matching Player DLL, shaders and assets. A host probe can pass without the DLL and shaders. Launch the extracted bundle. |
| macOS Apple Silicon | The macOS job builds the native host and runs C checks. | Verify native library selection and a visible Metal surface through MoltenVK with both cores. |
| Android ARM64 | The Linux jobs build the NDK host and link the Player core. [Device measurements](bench/ANDROID.md) document offscreen runs. | Exercise a real surface, multitouch, suspend and resume on the target device. |

### What the checks cover

- **Assets.** [The baker](scripts/malphas_baker.py) imports glTF and GLB into MPAK. Its fixtures cover hierarchy, textures, instancing, skinning, clips and morphs. Compare material factors, UV selection and transformed geometry against the source before shipping a new asset.
- **Rendering.** [Shader compilation](scripts/build_shaders.py) and the Sirius white-furnace tests address different questions. Verify visibility, light sampling and temporal stability on the GPU. A successful host exit alone cannot establish that an image was produced.
- **Simulation and sound.** See the [package boundaries](docs/ARCHITECTURE.md) and [test tasks](pixi.toml). Follow up isolated tests with a Play session that exercises input, collision, animation, audio and Stop together.
- **Performance.** The [CPU comparison](bench/RESULTS.md) covers 22 shared ECS cases. [GPU results](bench/GPU_RESULTS.md) report separate workloads. Compare runs with matching hardware, scene, settings and timing scope.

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

From the repository root, build the ten packages and run the [input tests](tests/test_input_standalone.mojo) against the compiled libraries. Use the same Mojo compiler build that produced the `.mojoc` files.

```bash
pixi run build-packages
pixi run mojo run -I dist/packages tests/test_input_standalone.mojo
```

To compile from source, extract the archive from the same build into a fresh directory and change the include path.

```bash
sources="$(mktemp -d)" &&
tar -xzf dist/malphas-libs-src-0.1.0.tar.gz -C "$sources" &&
pixi run mojo run -I "$sources/malphas-libs" tests/test_input_standalone.mojo
```

Expect two passing tests in each run, covering input chords, buffering, context priority and axes. To try your own program, replace the test path with your Mojo entry file. You can remove the temporary directory after the source test.

For C11, Python or Rust, follow the [SDK examples](sdk/README.md). Run `pixi run test-sdk` for the host build or `pixi run package-sdk` to build and verify the Linux x86-64-v3 archive.

**SDK memory.** Query `mphys_world_required_bytes` from the loaded library before creating a world. The size now includes its handle and alignment padding. Reuse an old buffer only if it still fits. Keep the entire buffer writable and exclusive through destruction. Passing `NULL` selects one internal allocation.

For ECS, call `mecs_iter_slabs` with a null output to size the array. The return value always counts all matching slabs. Read at most `max_views` entries and fetch fresh views after structural changes.

---

## Import a model

For a first import, keep the source units. Place external buffers and images beside the glTF file at their referenced paths. Use a fresh output name.

```bash
mkdir -p build/assets
pixi run baker --in assets/malphas_sanctum.glb --out build/assets/example.mpak
pixi run baker --inspect build/assets/example.mpak
```

Static `KHR_lights_punctual` nodes replace the Player spot and default sun. Joint animation accepts dense `LINEAR` keys. For `STEP` or `CUBICSPLINE`, re-export sampled linear keys and check the poses. To inspect a running Workbench, see [the control commands](docs/WORKBENCH.md).

## Android Vulkan shaders

Run `pixi run build-android-shaders` with SPIRV-Tools installed. Pass `build/android-arm64-player/shaders` as the Android shader directory. The [Adreno smoke test](bench/ANDROID.md) covers offscreen rendering on one physical device. Window presentation and APK packaging remain untested.

## Cross-Compilation & Release Packaging

The [CI workflow](.github/workflows/ci.yml) separates cross-compilation, packaging and platform-specific checks.

- **Linux host** · `pixi run build-editor` and `pixi run build-player` generate separate `libmalphas_core.so` files. `pixi run build-pal` builds the host. CI inspects the Linux Player library and Win64 Player object for editor symbols.
- **Windows x64** · `pixi run build-win64` and `pixi run build-win64-player` build the cores. Stage the DLL and shaders with the Windows host before running `python3 scripts/package_dist.py --win64-zip`. Inspect the archive for both resources.
- **Android ARM64** · Run `pixi run build-android` first, then `python3 scripts/build_android_pal.py --api 31 --require-ndk` with an NDK available. Check the linked `libmalphas_android_pal.so`. Use a null or empty `core_so_path` for the linked Player. Check every `malphas_android_step` result.
- **macOS Apple Silicon** · On macOS, `python3 scripts/verify_abi.py --compile-pal` builds the Cocoa host with the Stolas platform code. Check the native core and MoltenVK at launch.
- **Linux archives (`pixi run dist`)**
  - `dist/malphas-engine-0.1.0-linux-x86_64.tar.gz` contains the editor, Player, tools, shaders, assets, packages, headers and checksums. For a simulation client, use the smaller [standalone C11 SDK](sdk/README.md).
  - `dist/malphas-player-0.1.0-linux-x86_64.tar.gz` contains the Player, compressed showcase, shaders, manifest and checksums.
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
| [`docs/SETUP.md`](docs/SETUP.md) | Clone, check prerequisites, try a PR in isolation and launch a new or existing Workbench project on Linux. |
| [`docs/brand/`](docs/brand/) | Official minimalist Raven-Architect M brand suite: dark/light SVG & PNG marks, architectural circular seals, app icon, and GitHub hero headers. |
| [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) | Layer graph, binary C ABI, Planar ECS, VFS, RHI, Sirius GI, UI, and Workbench internals. |
| [`docs/UPDATE.md`](docs/UPDATE.md) | Check upstream releases, advance a clean engine checkout and [update starter systems](docs/PROJECT_UPDATES.md) without replacing scenes. |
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
