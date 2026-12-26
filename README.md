<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/malphas-github-header-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/brand/malphas-github-header-light.png" />
    <img src="docs/brand/malphas-github-header-dark.png" alt="Malphas: Data-Oriented, Freestanding, Vulkan 1.3" width="100%" />
  </picture>
</p>

<p align="center">
  <a href="CHANGELOG.md"><img src="https://img.shields.io/badge/release-v0.1.0-10b981?style=flat-square&labelColor=0b0e13" alt="Release v0.1.0" /></a>
  <a href="docs/MOJO_1_3_MIGRATION.md"><img src="https://img.shields.io/badge/Mojo-1.3.0-f59e0b?style=flat-square&labelColor=0b0e13" alt="Mojo 1.3.0" /></a>
  <a href="docs/ARCHITECTURE.md"><img src="https://img.shields.io/badge/Vulkan-1.3-0ea5e9?style=flat-square&labelColor=0b0e13" alt="Vulkan 1.3" /></a>
  <a href="docs/ARCHITECTURE.md"><img src="https://img.shields.io/badge/PAL-C11_Freestanding-334155?style=flat-square&labelColor=0b0e13" alt="C11 PAL" /></a>
  <a href="#standalone-mojo-libraries--sdk"><img src="https://img.shields.io/badge/packages-17_Standalone-10b981?style=flat-square&labelColor=0b0e13" alt="17 Standalone Packages" /></a>
  <a href="https://github.com/calinrus-dev/malphas/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/calinrus-dev/malphas/ci.yml?branch=main&style=flat-square&label=CI&labelColor=0b0e13" alt="CI status on main" /></a>
  <a href="LICENSE-MIT"><img src="https://img.shields.io/badge/license-MIT_%2F_Apache--2.0-475569?style=flat-square&labelColor=0b0e13" alt="Dual MIT / Apache-2.0" /></a>
</p>

<p align="center">
  <strong>Malphas</strong> is a data-oriented game engine built with a freestanding <strong>Mojo 1.3.0</strong> simulation core, a thin <strong>C11 Vulkan 1.3</strong> platform layer, <a href="https://github.com/calinrus-dev/stolas">Stolas</a> SDF UI/platform code, and <a href="https://github.com/calinrus-dev/phoenix">Phoenix</a> spatial audio. Author and playtest scenes in <strong>Malphas Workbench</strong>, ship zero-editor builds with <strong>Malphas Player</strong>, or embed any of the <strong>17 standalone Mojo packages and C11/Python/Rust SDK</strong> directly in your own process.
</p>

<p align="center">
  <a href="docs/GETTING_STARTED.md">Getting Started</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#engine--workbench-maturity">Maturity</a> ·
  <a href="#verified-performance--benchmarks">Benchmarks</a> ·
  <a href="#standalone-mojo-libraries--sdk">Libraries &amp; SDK</a> ·
  <a href="docs/WORKBENCH.md">Workbench</a> ·
  <a href="docs/ARCHITECTURE.md">Architecture</a> ·
  <a href="docs/ROADMAP.md">Roadmap</a> ·
  <a href="CHANGELOG.md">Changelog</a>
</p>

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
  <sub><em>Vulkan 1.3 captures on RTX 3070 Ti: Malphas Workbench, <a href="bench/BISTRO_RESULTS.md">Bistro Exterior</a>, and <a href="bench/SPONZA2022_RESULTS.md">Sponza 2022</a>. See also the <a href="bench/ZERODAY_RESULTS.md">emissive stress test</a> and <a href="docs/ROADMAP.md#sdf-coverage-limits">SDF coverage limits</a>.</em></sub>
</p>

| **Planar ECS** | **Vulkan 1.3 &amp; Sirius GI** | **Physics &amp; Standalone SDK** | **Platforms &amp; CI** |
| :---: | :---: | :---: | :---: |
| **18/22** vs Flecs / **22/22** vs Bevy | **1M** GPU Swarm / **4K** VisBuffer | **6-DOF** Physics / **17** Standalone Packages | **4** Platforms / **7** CI Gates |
| <sub>3,329.1 MB/s snapshots · 45.71 µs GPU mirror</sub> | <sub>Bindless Hi-Z · ReSTIR/SDF + HW RT</sub> | <sub>C11 / Python / Rust zero-copy SDK</sub> | <sub>Linux · Win64 · macOS ARM64 · Android</sub> |

---

## Quick Start

### 30-Second CLI Flow (Release Bundle, No Pixi Required)

Download the Linux x86-64 bundle from the [releases](https://github.com/calinrus-dev/malphas/releases) or follow the [2-Minute Getting Started Guide](docs/GETTING_STARTED.md) (Linux/macOS `./install.sh` or Windows [`scripts/install.ps1`](scripts/install.ps1)):

```bash
mkdir malphas-0.1.0 && tar -xzf malphas-engine-0.1.0-linux-x86_64.tar.gz -C malphas-0.1.0 --strip-components=1 && cd malphas-0.1.0
./install.sh                                           # links malphas, malphas-editor, malphas-player, malphas-baker, malphas-ctl
malphas doctor                                         # verify Vulkan loader/ICDs, shaders, PAL & cores
malphas new ~/games/my-game --template third-person    # blank | third-person | voxel
malphas dev ~/games/my-game                            # open in Malphas Workbench
```

The release bundle does not compile a project's Mojo systems and cannot run `malphas pack`. Both need a [source checkout](docs/GETTING_STARTED.md#5-package-for-distribution-malphas-pack).

### Build & Verify from a Source Checkout (Linux x86-64)

Requires Git, Python 3.11+, [Pixi](https://pixi.sh/), and Mojo 1.3.0+ (pinned in [`pixi.lock`](pixi.lock)). Start with a headless asset check that needs neither a window nor a GPU:

```bash
git clone --recurse-submodules https://github.com/calinrus-dev/malphas.git
cd malphas
pixi install --locked
pixi run --frozen mojo --version
pixi run --frozen test-baker
```

| Goal | Command | Notes |
| --- | --- | --- |
| Author a project | `pixi run project-editor` | Opens Workbench for external projects ([guide](docs/WORKBENCH.md)). |
| Explore Sanctum showcase | `pixi run run-editor` | Loads packed [Malphas Sanctum](assets/malphas_sanctum.glb) in Workbench. |
| Run zero-editor Player | `pixi run run-player` | Standalone runtime with zero editor symbols. |
| Play the vertical slice | `pixi run play-slice` | Walk, run and jump in a physics room, collect beacons, reach a checkpoint and meet a patrol drone, with a HUD, a spring-arm camera and GPU particle bursts. [Controls, Xvfb smoke test and extension points](samples/README.md). |
| Run C11 / Python / Rust SDK | `pixi run test-sdk` | Maps 2,048 entities zero-copy via NumPy/ctypes ([SDK guide](sdk/README.md)). |
| Build 17 isolated Mojo packages | `pixi run test-standalone` | Verifies strict layer isolation across all 17 packages. |
| Validate a contribution | `pixi run test` && `pixi run dist` | Full suite + relocatable archives ([CONTRIBUTING.md](CONTRIBUTING.md), [setup](docs/SETUP.md)). |

---

## Engine & Workbench Maturity

Engineering maturity across 12 axes tracked in [`docs/maturity.json`](docs/maturity.json) (weighted criteria verified by automated repo checks). Refresh both SVG radar charts and the breakdown table below with `python3 scripts/update_status_charts.py` (or verify zero drift and checks with `python3 scripts/update_status_charts.py --check`).

<!-- AUTO:RADAR_CHARTS:START -->
<p align="center">
  <img src="docs/assets/radar_engine.svg" alt="Engine Maturity radar chart (89% overall)" width="49%" />
  <img src="docs/assets/radar_workbench.svg" alt="Workbench Maturity radar chart (95% overall)" width="49%" />
</p>
<!-- AUTO:RADAR_CHARTS:END -->

<details>
<summary><strong>Explore full 12-axis evidence &amp; next milestones</strong></summary>

<!-- AUTO:MATURITY_TABLE:START -->
| Track | Axis | Score | Verified | Verified Capabilities | Next Milestone |
| --- | --- | ---: | :---: | --- | --- |
| **Engine** (89%) | **ECS & Data Plane** | **100%** | `5/5` | Planar SoA slabs, SIMD query plane & Mojo 1.3 typed Span/annotation views; AccessSpec DAG, relations & prefabs; Binary snapshots & validated roundtrip; FNV-64 deterministic ReplayStream; Standalone WASM target & external SDK soak | 100% verified (Plugins/States/Schedules, external SDK soak and WASM target complete) |
|  | **Vulkan 1.3 & Sirius GI** | **90%** | `4/5` | Bindless Visibility Buffer & 2-phase Hi-Z culling; GPU Swarm, MalphasSwarmTable, sub-range scatter & maxDrawIndirectCount clamp; Sirius ReSTIR/SDF clipmap & HW RT; C11 RenderGraph/barrier gates & visual diff | Finer SDF proxy fidelity on thin occluders and opacity micromaps |
|  | **Physics & Dynamics** | **100%** | `6/6` | SoA rigid-body solver & 3D inertia tensors; Exact OBB/capsule/sphere casts & overlaps; Joint constraints & capsule character controller; Continuous collision detection (CCD); Convex-hull colliders; Static triangle-mesh colliders | 100% verified (static meshes, convex hulls, CCD and joints complete) |
|  | **Animation & Audio** | **80%** | `2/3` | Skeleton/IBM, SIMD skinning, state machine & 2-bone IK; Phoenix spatial audio bridge & null-backend host test | Timeline clip cue authoring and ragdoll/cloth pose blending |
|  | **Cross-Platform PAL & SDK** | **75%** | `4/6` | Linux Wayland/XCB + zero-RPATH bundles; Win64 MSVC /W4 /WX PAL & relocatable ZIP; Android NDK ARM64 PAL; C11 / Python / Rust SDK verified outside checkout | Physical hardware soak runs on Windows 11, macOS, and Android APK presentation |
|  | **Tooling, CLI & CI** | **90%** | `4/5` | Unified malphas CLI & cross-platform installers; Hygiene, naming, layers & status radar gates; 9-category disk/AI-token footprint auditor & CI gate; Bael rules/memory presets & 0-editor Player CI check | Signed release binaries |
| **Workbench** (95%) | **Scene & Hierarchy** | **100%** | `5/5` | Lossless .mscene save/reopen & documents; DFS tree, multi-select, group/align/distribute; Undo/redo & authored refs history; Origin-aware human/agent undo & checkpoint guard; Nested .mscene prefab overrides & stable EditorId | Metadata-reflected Inspector ranges and prefab diff authoring |
|  | **Viewport & Gizmos** | **80%** | `3/4` | 3D translate/rotate/scale gizmos & spatial drag; Bit-31 GPU visibility picking & viewport icons; Live Sirius PBR material & light inspection | Spline/light-volume manipulators and split multi-viewport layouts |
|  | **Assets & glTF/MPAK** | **100%** | `3/3` | glTF 2.0/GLB conformant MPAK baker; Searchable Asset Browser & catalog; Native in-engine drag-and-drop .glb importer | Textures of dropped .glb files and .mscene scenes that keep imported meshes |
|  | **PIE & Player Parity** | **90%** | `4/5` | Shared sim_runtime across Play & Player; PIE/Player parity & external systems tests; Generic ECS host MalphasSwarmTable binding; Player restart lifecycle & zero-editor check | Live mid-Play ECS inspector scrubbing and multi-client preview |
|  | **Profiler & AI IPC** | **100%** | `4/4` | Per-subsystem memory HUD & profiler history; JSON trace comparator & tests; Bilingual command bus, AI panel & malphas-ctl IPC; Native MCP server with reduced-res viewport capture | Win32 assistant IPC and viewport capture |
|  | **UX, Setup & Hot-Reload** | **100%** | `4/4` | Welcome banner, console UX, command palette & docking; Project generator, setup & update flows; Native C11 multi-dir AssetWatcher hot-reload; Windows zero-Python ProjectIo & dock layout persistence | 100% verified (Win32 ProjectIo hot-reload, AssetWatcher, and dock layout persistence complete) |
<!-- AUTO:MATURITY_TABLE:END -->

</details>

> **Tracked weight & AI-context budget:** Automated disk and token audit in [`docs/REPO_FOOTPRINT.md`](docs/REPO_FOOTPRINT.md) ([SVG](docs/assets/repo_footprint.svg)); inspect local caches/builds in GB with `pixi run footprint`.

---

## Verified Performance & Benchmarks

Every number below comes from reproducible harnesses with checksum verification and disclosed scope in [`bench/`](bench/README.md).

| Workload | Hardware & Scope | Verified Result | Source |
| --- | --- | --- | --- |
| **Planar ECS (22 shared cases)** | i7-12700H · Linux x86-64 · 18 rounds · Mojo 1.3.0 (`421b1046` at `3e5f705`) · safe user-struct API | Lower median on **18/22** vs Flecs v4.2.0 & **22/22** vs Bevy ECS 0.20.1 (`01_simple_insert_10k`: **98.83 µs**, **2.50×** / **6.18×**; `02_batch_insert_10k`: **19.67 µs**, **2.12×** / **13.41×**; `06_sparse_changed`: **29.24×** / **21.98×**; `13_mn_relations`: **19.06×** vs Flecs; `24_ecs_to_gpu_mirror_100k`: **45.71 µs**, **1.26×** / **3.00×**) | [`bench/RESULTS.md`](bench/RESULTS.md) |
| **ECS Snapshot Roundtrip (50k)** | i7-12700H · Mojo 1.3.0 (`3e5f705`) · native binary snapshot | **660.87 µs** (**3,329.1 MB/s** verified roundtrip) · SIMD skinning (`2k` rigs): **3.57×** vs Flecs / **3.82×** vs Bevy | [`bench/RESULTS.md`](bench/RESULTS.md) |
| **GPU Swarm + 4K VisBuffer + RT** | RTX 3070 Ti Laptop · `3840×2160` headless · mean / p99 *(noisy run, see variance note)* | **100k** entities: **30.05 / 71.52 ms** GPU (**4.97 MiB** swarm, 98,933 culled) · **1M** entities: **93.05 / 155.05 ms** GPU (**49.71 MiB** swarm, **787.35 MiB** TLSF, 989,650 culled, bit-31 pick verified) | [`bench/GPU_RESULTS.md`](bench/GPU_RESULTS.md) |
| **Bistro Exterior (`2.83M` tris)** | RTX 3070 Ti Laptop · `1920×1080` · 132 PBR materials, MASK/BLEND/transmission | **9.07–11.96 ms** (SDF) · **13.17–16.65 ms** (HW RT) across 3 cameras | [`bench/BISTRO_RESULTS.md`](bench/BISTRO_RESULTS.md) |
| **Intel Sponza 2022 (`3.75M` tris)** | RTX 3070 Ti Laptop · `1920×1080` · 28 materials, Vose lights | **7.36–8.24 ms** (SDF) · **9.24–16.32 ms** (HW RT) across 3 cameras | [`bench/SPONZA2022_RESULTS.md`](bench/SPONZA2022_RESULTS.md) |

---

## Standalone Mojo Libraries & SDK

All 17 Mojo packages compile independently with zero dependency on the editor or engine ABI (`pixi run test-standalone`). Use them directly in Mojo, or consume `libmalphas_ecs.so`, `libmalphas_physics.so` and `libmalphas_nav.so` from **C11, Python (NumPy/ctypes), or Rust** via [`sdk/`](sdk/README.md).

| Import | Source | Requires | Capabilities |
| --- | --- | --- | --- |
| `math` | [`packages/math/`](packages/math/) | - | Transforms, projections, quaternions, bounded SIMD trig & 8-lane tiles |
| `vfs` | [`packages/vfs/`](packages/vfs/) | - | MPAK archives, asset handles, binary scenes & typed `VfsStatus` |
| `input` | [`packages/input/`](packages/input/) | - | Actions, modifier chords, context priority, axes & FNV-64 `ReplayStream` |
| `render_graph` | [`packages/render_graph/`](packages/render_graph/) | - | Pass dependency compiler, reader-stage barriers & resource aliasing |
| `ui` | [Stolas](https://github.com/calinrus-dev/stolas) | - | SDF primitives, layout, clipping & widgets |
| `phx_audio` | [Phoenix](https://github.com/calinrus-dev/phoenix) | - | FOA/HRTF spatial audio, modal synth, FDTD room response & limiter |
| `sirius` | [`packages/sirius/`](packages/sirius/) | `math` | Light guiding, ReSTIR reservoirs, spatiotemporal denoising & SDF clipmaps |
| `ecs` | [`packages/ecs/`](packages/ecs/) | `math` | Planar SoA storage, `AccessSpec` DAG, hierarchies, prefabs & snapshots |
| `physics` | [`packages/physics/`](packages/physics/) | `math` | Rigid bodies, 3D rotational dynamics, exact OBB/capsule sweeps, joints & character motion |
| `animation` | [`packages/animation/`](packages/animation/) | `math` | Skeletons/IBM, SIMD skinning, state machines, pose blending & 2-bone IK |
| `nav` | [`packages/nav/`](packages/nav/) | `math` | Walkable grid from AABB obstacles, integer A* with string pulling & crowd avoidance |
| `hud` | [`packages/hud/`](packages/hud/) | `math` | Anchored layout, bars, minimap, world markers & 5x7 text as a bounded quad list |
| `tween` | [`packages/tween/`](packages/tween/) | `math` | Easing curves, closed-form damped springs, fixed-capacity tween pool, hit stop & slow motion |
| `foley` | [`packages/foley/`](packages/foley/) | `math` | Zero-heap bank of 64 synthesized footsteps, jumps, landings, thuds & chimes with wall occlusion, one mono signal per voice |
| `behavior` | [`packages/behavior/`](packages/behavior/) | `math` | Flat behavior trees with per-agent state, typed blackboards & utility scoring with hysteresis |
| `net` | [`packages/net/`](packages/net/) | `math` | Bit packing, entity delta snapshots, interest areas & input rollback |
| `procgen` | [`packages/procgen/`](packages/procgen/) | `math` | SIMD noise & fractals, terrain heightfields, Catmull-Rom splines & Poisson-disk scatter |

### Consuming Standalone Libraries

```bash
# Compiled Mojo packages (.mojoc; match the Mojo compiler version)
pixi run build-packages
pixi run mojo run -I dist/packages tests/test_input_standalone.mojo

# Or build the standalone C11 / Python / Rust SDK archive (Linux x86-64-v3)
pixi run test-sdk
pixi run package-sdk
```

---

## Reference Details

<details>
<summary><strong>Platform &amp; Capability Matrix (Linux, Windows x64, macOS Apple Silicon, Android ARM64)</strong></summary>

The [CI workflows](.github/workflows/ci.yml) validate 7 automated gates across host platforms and headless Lavapipe visual regression. Check the [run for your revision](https://github.com/calinrus-dev/malphas/actions/workflows/ci.yml) before attributing a result to a build.

| Platform | Automated CI Evidence | Separate Device / Runtime Check |
| --- | --- | --- |
| **Linux x86-64** | `pixi run dist` extracts both archives, checks zero-RPATH, runs Player lifecycle & host probes; [Player restart](tests/test_player_lifecycle.c) and [Lavapipe visual CI](docs/VISUAL_TESTING.md). | Launch extracted Workbench outside the checkout; verify live frame, input, and save/reopen on target GPU. |
| **Windows x64** | Linux cross-builds cores; Windows CI builds PAL with MSVC `/W4 /WX` and verifies the complete extracted ZIP (`malphas_core.dll`, `.spv`, `showcase.mpak`, `run-player.bat --check-player`). | Launch the extracted bundle on a physical Windows 11 GPU host. |
| **macOS Apple Silicon** | None: not tested. The Cocoa/QuartzCore + Vulkan PAL has no CI job. | Build it, then verify native library selection and a visible Metal surface via MoltenVK with both cores. |
| **Android ARM64** | Linux CI builds the NDK API 31+ PAL and links the Player core into `libmalphas_android_pal.so`. [Adreno offscreen measurements](bench/ANDROID.md) recorded. | Exercise live surface, multitouch, suspend, and resume on a physical Android device. |

</details>

<details>
<summary><strong>Cross-Compilation, Release Packaging &amp; Android Shaders</strong></summary>

See [Verifying a contribution](docs/CI.md) for CI scope selection and revision checks.

- **Linux host & archives (`pixi run dist`)**: `pixi run build-editor` and `pixi run build-player` produce separate `libmalphas_core.so` libraries (CI verifies zero editor symbols in Player). Produces `dist/malphas-0.1.0-linux-x86_64.tar.gz` (editor, Player, tools, shaders, packages, `pkg-config` headers, checksums) and `dist/malphas-player-0.1.0-linux-x86_64.tar.gz` (zero-editor Player, compressed showcase, shaders, checksums). Both archive tests verify zero build-tree `RPATH`/`NEEDED`, preserve caller working directory via `MALPHAS_RESOURCE_DIR`, and fail nonzero if `--headless-render` fails.
- **Standalone Mojo source archive**: `sources=$(mktemp -d) && tar -xzf dist/malphas-libs-src-0.1.0.tar.gz -C "$sources" && pixi run mojo run -I "$sources/malphas-libs" tests/test_input_standalone.mojo`.
- **Windows x64**: `pixi run build-win64` and `pixi run build-win64-player` cross-compile the cores. On Windows, `python3 scripts/verify_abi.py --compile-pal` builds `build/verify/pal_win32.exe`. Stage it with `build/win64-player/malphas_core.dll`, `build/shaders/*.spv`, and `build/assets/showcase.mpak` before `python3 scripts/package_dist.py --win64-zip`.
- **Android ARM64**: Run `pixi run build-android`, `pixi run build-android-shaders` (requires SPIRV-Tools), and `python3 scripts/build_android_pal.py --api 31 --require-ndk` to link `libmalphas_android_pal.so`.
- **macOS Apple Silicon (not tested)**: `python3 scripts/verify_abi.py --compile-pal` compiles the Cocoa + Stolas host.
- **C headers via `pkg-config`**: From an extracted engine archive, run `export PKG_CONFIG_PATH="$PWD/lib/pkgconfig" && pkg-config --cflags malphas-abi` (headers validated with `cc -std=c11 -fsyntax-only`).

</details>

<details>
<summary><strong>Advanced Workflows: glTF Import, GPU-First Voxels, SDK Memory Contract, Player Lifecycle &amp; Repo Layout</strong></summary>

### Import a glTF / GLB Model

```bash
mkdir -p build/assets
pixi run baker --in assets/malphas_sanctum.glb --out build/assets/example.mpak
pixi run baker --inspect build/assets/example.mpak
```

To look at a `.glb` without a bake, drop it on the Workbench window. Static `KHR_lights_punctual` nodes replace the Player spot and default sun. Joint animation accepts dense `LINEAR` keys. See [the import guide](docs/ASSETS.md), [external voxel GPU Swarm contract](docs/VOXEL_GPU_SWARM.md), [GPU particles](docs/ARCHITECTURE.md#36-gpu-particles), and [native hot-reload](docs/HOT_RELOAD.md).

### SDK Memory &amp; Player Lifecycle Contracts

- **Physics SDK:** Query `mphys_world_required_bytes` before creating a world; pass an exclusively owned writable buffer (or `NULL` for one internal allocation).
- **ECS SDK:** Call `mecs_iter_slabs` with a null output to size the array and fetch fresh views after structural changes. See [`sdk/README.md`](sdk/README.md) and [`sdk/examples/example_numpy_zerocopy.py`](sdk/examples/example_numpy_zerocopy.py).
- **Player world restart:** A Player host owns one world per frame state. Call `malphas_shutdown` before `malphas_init` (or `malphas_reload` for hot-reload); initializing over a live world returns `-5` without clobbering state.

### Repository Layout &amp; Documentation

| Path | Contents |
| --- | --- |
| [`packages/`](packages/) | 17 standalone Mojo libraries with zero engine ABI or editor dependency. |
| [`modules/`](modules/) | Scene, renderer, animation, audio, freestanding gameplay adapters (`sim_runtime`), the HUD of a project (`hud_overlay`), and a gameplay kit (`gameplay`) with a wall-aware spring-arm camera, triggers, checkpoints, collectibles, and jump timing. |
| [`runtime/`](runtime/) | Host binary ABI, [Player](runtime/player/), and [Workbench](runtime/workbench/). |
| [`pal/`](pal/) &amp; [`shaders/`](shaders/) | C11 platform hosts, Vulkan 1.3 renderer, native `AssetWatcher`, Slang shaders, and [submodules](.gitmodules) (Stolas &amp; Phoenix). |
| [`samples/`](samples/) | [Playable vertical slice](samples/README.md), run by an Xvfb smoke test. |
| [`sdk/`](sdk/) | C11 headers, bindings, and [C / Python / Rust examples](sdk/README.md). |
| [`assets/`](assets/) &amp; [`scripts/`](scripts/) | [Showcase GLB](assets/malphas_sanctum.glb), `malphas` CLI, baker, builds, and packaging. |
| [`bench/`](bench/README.md) | Reproducible CPU/GPU/scene benchmarks and [regression checks](bench/checks/). |
| Docs | [Getting Started](docs/GETTING_STARTED.md) · [Setup](docs/SETUP.md) · [Workbench](docs/WORKBENCH.md) · [Architecture](docs/ARCHITECTURE.md) · [Android](docs/ANDROID.md) · [Visual CI](docs/VISUAL_TESTING.md) · [Engine Updates](docs/UPDATE.md) · [Project Updates](docs/PROJECT_UPDATES.md) · [Workbench Updates](docs/WORKBENCH_UPDATE.md) · [Naming](docs/NAMING_GUIDE.md) · [Standards](docs/ENGINEERING_STANDARDS.md) · [CI](docs/CI.md) |

</details>

---

## Contributing & License

Start with [CONTRIBUTING.md](CONTRIBUTING.md) and [open issues](https://github.com/calinrus-dev/malphas/issues); [the first checks](CONTRIBUTING.md#choose-a-check) run with Python alone. AI agents should read [AGENTS.md](AGENTS.md) before editing.

Dual-licensed under either **MIT** ([`LICENSE-MIT`](LICENSE-MIT)) or **Apache-2.0** ([`LICENSE-APACHE`](LICENSE-APACHE)), at your option.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/malphas-seal-obsidian.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/brand/malphas-seal-light.png" />
    <img src="docs/brand/malphas-seal-obsidian.png" alt="Malphas Official Architectural Seal" width="112" />
  </picture>
</p>
