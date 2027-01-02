<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/malphas-github-header-dark.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/brand/malphas-github-header-light.png" />
    <img src="docs/brand/malphas-github-header-dark.png" alt="Malphas: Data-Oriented, Freestanding, Vulkan 1.3" width="100%" />
  </picture>
</p>

<p align="center">
  <a href="https://github.com/calinrus-dev/malphas/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/calinrus-dev/malphas/ci.yml?branch=main&style=flat-square&label=CI&labelColor=0b0e13" alt="CI status on main" /></a>
  <a href="https://github.com/calinrus-dev/malphas/releases"><img src="https://img.shields.io/github/v/release/calinrus-dev/malphas?style=flat-square&label=release&color=10b981&labelColor=0b0e13" alt="Latest release" /></a>
  <a href="docs/MOJO_1_3_MIGRATION.md"><img src="https://img.shields.io/badge/Mojo-1.3.0-f59e0b?style=flat-square&labelColor=0b0e13" alt="Mojo 1.3.0" /></a>
  <a href="LICENSE-MIT"><img src="https://img.shields.io/badge/license-MIT_%2F_Apache--2.0-475569?style=flat-square&labelColor=0b0e13" alt="Dual MIT / Apache-2.0" /></a>
</p>

<p align="center">
  <strong>Malphas</strong> is a data-oriented 3D engine with a freestanding Mojo 1.3.0 simulation core, a C11 Vulkan 1.3 platform layer, <a href="https://github.com/calinrus-dev/stolas">Stolas</a> SDF UI, and <a href="https://github.com/calinrus-dev/phoenix">Phoenix</a> spatial audio.
  Use the full runtime (Malphas Workbench and zero-editor Player) or import any of the 16 standalone Mojo packages and C11, Python, Rust, and WebAssembly SDK targets directly.
</p>

<p align="center">
  <a href="#quick-start">Quick Start</a> |
  <a href="#status">Status</a> |
  <a href="#benchmarks">Benchmarks</a> |
  <a href="#standalone-packages-16-packages">Packages</a> |
  <a href="#platforms">Platforms</a> |
  <a href="docs/GETTING_STARTED.md">Getting Started</a> |
  <a href="docs/ARCHITECTURE.md">Architecture</a> |
  <a href="docs/ROADMAP.md">Roadmap</a> |
  <a href="CHANGELOG.md">Changelog</a>
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/workbench_pbr_sirius.webp" />
    <source media="(prefers-color-scheme: light)" srcset="docs/assets/workbench_sanctum_light.webp" />
    <img src="docs/assets/workbench_pbr_sirius.webp" alt="Malphas Workbench rendering The Malphas Sanctum at 1080p with Sirius GI and Stolas SDF UI" width="100%" />
  </picture>
</p>
<p align="center">
  <img src="docs/assets/playable_slice.webp" alt="Playable slice in the packaged Player: the avatar collects a beacon in a burst of GPU particles, with the patrol drone, the checkpoint pad and the HUD in view" width="49%" />
  <img src="docs/assets/bistro_exterior_rt1.jpg" alt="Bistro Exterior rendered with Vulkan 1.3 Visibility Buffer, Sirius GI, and hardware ray queries" width="49%" />
</p>
<p align="center">
  <img src="docs/assets/sponza2022_atrium_rt1.jpg" alt="Intel Sponza 2022 atrium rendered with Sirius GI and hardware ray queries" width="49%" />
  <img src="docs/assets/bistro/cam3_intersection_rt.webp" alt="Bistro Exterior intersection camera rendered with Sirius GI and hardware ray queries" width="49%" />
</p>
<p align="center">
  <sub><em>1080p frames on an RTX 3070 Ti Laptop GPU with hardware ray queries and automatic exposure: <a href="bench/BISTRO_RESULTS.md">Bistro Exterior</a> and <a href="bench/SPONZA2022_RESULTS.md">Intel Sponza 2022</a> with the <code>v0.2.1</code> build, Malphas Workbench (Sanctum) and the <a href="samples/README.md">playable slice</a> during play with <code>v0.2.0</code>. The Bistro report compares its cameras with the SDF path. See also <a href="bench/ZERODAY_RESULTS.md">Emissive Hall</a> and <a href="docs/ROADMAP.md#sdf-coverage-limits">SDF coverage limits</a>.</em></sub>
</p>

---

## Quick Start

### Run the engine

Prebuilt Linux x86-64 release archive ([releases](https://github.com/calinrus-dev/malphas/releases), [Getting Started](docs/GETTING_STARTED.md), Windows [`scripts/install.ps1`](scripts/install.ps1)). The engine cores need an `x86-64-v3` CPU, with AVX2, FMA and BMI2:

```bash
curl -fsSLO https://github.com/calinrus-dev/malphas/releases/download/v0.10.0/malphas-0.10.0-linux-x86_64.tar.gz
mkdir malphas-0.10.0 && tar -xzf malphas-0.10.0-linux-x86_64.tar.gz -C malphas-0.10.0 --strip-components=1 && cd malphas-0.10.0
./install.sh                                           # links malphas, malphas-editor, malphas-player, malphas-baker, malphas-ctl
malphas doctor                                         # verify Vulkan loader/ICDs, shaders, PAL and cores
malphas new ~/games/my-game --template third-person    # blank | third-person
malphas dev ~/games/my-game                            # open in Malphas Workbench
```

From `v0.3.0`, `malphas dev`, `play`, `build`, `check`, `playtest` (Linux) and `pack` compile the systems of a project from the extracted archive, with the Mojo version that built it (`mojo_version` in `manifest.json`), taken from `PATH` or through [Pixi](https://pixi.sh/). To work on the engine itself, use a source checkout (`Git`, `Python 3.11+`, [Pixi](https://pixi.sh/), pinned Mojo `1.3.0` in [`pixi.lock`](pixi.lock)):

```bash
git clone --recurse-submodules https://github.com/calinrus-dev/malphas.git
cd malphas && pixi install --locked
pixi run --frozen test-baker     # headless asset check (no window or GPU needed)
pixi run play-slice              # playable vertical slice (Player, HUD, foley, patrol drone)
pixi run run-player              # zero-editor Player on packed Sanctum showcase
pixi run run-editor              # Malphas Workbench on packed Sanctum showcase
```

### Use a package

Every standalone package compiles with zero dependency on Vulkan, the PAL, or Workbench ([full guide](docs/STANDALONE_PACKAGES.md)). For example, [`examples/sim_batch/`](examples/sim_batch/README.md) steps parallel `VectorizedWorld` physics environments from Python over zero-copy NumPy and DLPack arrays:

```bash
pixi run test-sim-batch          # build build/sim_batch/libsim_batch.so and verify NumPy/DLPack pointer identity
pixi run test-standalone         # compile and test all 16 isolated Mojo packages
pixi run test-sdk                # build and test libmalphas_ecs.so, libmalphas_physics.so, libmalphas_nav.so
pixi run test-wasm               # build and test the standalone wasm32 ECS + physics C ABI
```

```python
# Run with NumPy and PYTHONPATH=examples/sim_batch after `pixi run test-sim-batch`
import numpy as np
from sim_batch import SimBatch

sim = SimBatch("build/sim_batch/libsim_batch.so", 256)
arrays = sim.arrays()
obs, act, mask = (np.asarray(arrays[name]) for name in ("obs", "act", "reset_mask"))
act[:, 0] = 8.0       # Force along X, in newtons
sim.step(1 / 60)      # Writes obs in place and sets mask where an episode ended
mask[3] = 1           # Host can also request a reset
sim.reset()           # Restarts marked environments and clears mask
```

---

## Status

Subsystem status tracked in [`docs/maturity.json`](docs/maturity.json) with closed statuses (`CI verified`, `Measured manually`, `Experimental`). Refresh or verify every evidence link and repo check with `python3 scripts/update_status_charts.py --check`.

<!-- AUTO:STATUS_TABLE:START -->
| Subsystem | Status | Verified Evidence | Known Limit |
| --- | --- | --- | --- |
| Planar ECS and Data Plane | `CI verified` | [`packages/ecs`](packages/ecs/README.md), [`test_ecs_api`](tests/test_ecs_api.mojo), [`test_ecs_rejects`](tests/test_ecs_rejects.py), [`test_wasm_target`](tests/test_wasm_target.py) | Raw EcsWorld remains internal, but modules/ and runtime/ still reach it through World.raw() and World.raw_mut(); 44 typed-accessor raw-address sites remain (locked by ECS_RAW_ADDRESS_BUDGET). |
| Vulkan 1.3 and Sirius GI | `CI verified` | [`vk_sirius.c`](pal/vk_sirius.c), [`test_vk_render_gates`](tests/test_vk_render_gates.c), [`visual-ci.yml`](.github/workflows/visual-ci.yml), [`SIRIUS_CALIBRATION`](docs/SIRIUS_CALIBRATION.md) | Visual CI renders on Lavapipe only, mostly Tier 0 SDF. Ray query has two smoke tests and the voxel tests there, and no job runs on a hardware GPU. Tier 0 thin-occluder proxy fidelity lags hardware RT on narrow slits; VK_KHR_opacity_micromap remains open. Voxels light and shade only within 56 to 72 cells of the camera (depending on window position), each cell keeps only the two voxels with largest coverage, and at most 1,024 emissive voxels are sampled directly as lamps. |
| 3D Physics and Batched Sim | `CI verified` | [`packages/physics`](packages/physics/README.md), [`test_physics_batch`](tests/test_physics_batch.mojo), [`examples/sim_batch`](examples/sim_batch/README.md), [`bench/PHYSICS`](bench/PHYSICS.md) | Unbraced 40-box columns sag 108 mm with sleep disabled; threads share ball joints in loops from 512 on, at most four of them in the 870-net, and other joints in loops stay on one. Each edit of a voxel chunk rebuilds its whole collider, and after a load the chunk is a box of one voxel for one step, until the project sets it again. Voxel chunks, hulls and meshes share one table of geometry ids, a copy made with sim_spawn shares the id of its original, and the points of a despawned chunk stay allocated until the next sim_set_voxel_collider. |
| Animation and Spatial Audio | `CI verified` | [`packages/animation`](packages/animation/README.md), [`packages/foley`](packages/foley/README.md), [`test_skin_runtime`](tests/test_skin_runtime.mojo), [`test_audio_host`](tests/test_audio_host.mojo) | A scene stores the name of a custom cue as a hash, so Workbench lists it without its name, and an object holds 32 cues for all its clips. A pack plays at most 16 animated meshes and 16 clips. |
| Standalone Packages (16) and SDK | `CI verified` | [`STANDALONE_PACKAGES`](docs/STANDALONE_PACKAGES.md), [`sdk`](sdk/README.md), [`check_standalone_packages`](scripts/check_standalone_packages.py), [`sdk/wasm`](sdk/wasm/README.md) | net is verified standalone and via SDK tests without an engine-runtime consumer yet. |
| Playable Slice and Gameplay Kit | `CI verified` | [`samples`](samples/README.md), [`test_playable_slice`](tests/test_playable_slice.py), [`test_project_parity`](tests/test_project_play_player_parity.mojo) | Tests play the packaged slice only on Linux, under Xvfb and Lavapipe; none plays a project on Win64 or macOS. Android has no folder for project settings. In fps_integration, the body of a dead foe blocks its cells for one tick, the navigation grid is rebuilt every tick, and foes that stand still play the walk clip. |
| Malphas Workbench and Player | `CI verified` | [`WORKBENCH`](docs/WORKBENCH.md), [`test_player_lifecycle`](tests/test_player_lifecycle.c), [`test_malphas_mcp`](tests/test_malphas_mcp.py), [`test_pal_watcher`](tests/test_pal_watcher.c) | 14 typed-accessor raw-address sites remain in Workbench (locked by WORKBENCH_RAW_ADDRESS_BUDGET); Win32 assistant IPC remains open. A Play recording does not store the name of its scene, edits to objects during Play or moves of the editor camera, and keeps every gamepad axis event, so two moving sticks fill its 4 MiB in about 12 minutes at 60 Hz. Replays run at wall-clock speed, and the packaged Player does not record. |
| CLI, Packaging and CI Gates | `CI verified` | [`CONTRIBUTING`](CONTRIBUTING.md), [`test_malphas_cli`](tests/test_malphas_cli.py), [`check_hygiene`](scripts/check_hygiene.py), [`ci.yml`](.github/workflows/ci.yml) | Release binaries are not code-signed; an extracted release needs the Mojo version that built it to compile and pack projects. |
| Platforms: Linux x86-64 and Win64 | `CI verified` | [`test_linux_packaging`](tests/test_linux_packaging.py), [`test_win64_zip`](tests/test_win64_zip.py), [`test_win32_pal_gates`](tests/test_win32_pal_gates.c) | Win64 CI verifies MSVC /W4 /WX PAL build and extracted ZIP layout; physical Windows 11 GPU soak remains manual. |
| Platform: Android ARM64 | `Measured manually` | [`ANDROID`](docs/ANDROID.md), [`bench/ANDROID`](bench/ANDROID.md), [`test_android_lifecycle`](tests/test_android_lifecycle.c), [`build_android_pal`](scripts/build_android_pal.py) | CI links NDK API 31+ libmalphas_android_pal.so with 16 KiB pages; live APK surface, multitouch, and suspend/resume need device runs. |
| Platform: macOS Apple Silicon | `Experimental` | [`pal_macos_win.c`](pal/pal_macos_win.c), [`macos.yml`](.github/workflows/macos.yml), [`CI`](docs/CI.md) | macos.yml builds the PAL and runs the C gates outside pull requests; Cocoa/MoltenVK surface presentation and core loading require manual testing on Apple Silicon. |
<!-- AUTO:STATUS_TABLE:END -->

`pixi run update-footprint` writes the disk and token weight of the tracked files to `build/repo_footprint/`, and CI attaches the same report to each run. `pixi run footprint` adds local caches and builds.

---

## Benchmarks

Benchmarks are reported separately by hardware. Do not compare numbers or compute ratios across tables. Every harness checks deterministic checksums and discloses toolchains in [`bench/`](bench/README.md).

### Local Desktop (`i7-12700H` + `RTX 3070 Ti Laptop 8 GB`)

<!-- AUTO:BENCH_ECS:START -->
Planar ECS, measured on `2026-12-26` at commit `dcb7fe74` (modified working tree) on `12th Gen Intel(R) Core(TM) i7-12700H`, Linux 7.4.0-3-cachyos, `Mojo 1.3.0 (421b1046)`, CPUs `0,2,4,6,8,10`: `pixi run --frozen python3 bench/run_all.py --full --trials 18 --seed 0`. `24/24` checksums PASS. All cases are in [`bench/RESULTS.md`](bench/RESULTS.md).

| Compared with | Lower median | Faster rounds | Slower, or faster in under 3/4 of rounds (Malphas / other, us) |
| --- | --- | --- | --- |
| Flecs `v4.2.0` | `19/22` | `335/396` | `03_simple_iter_10k` 2.34 / 2.26, `09_random_lookup_10k` 49.35 / 41.02, `15_scale_iter_100k` 60.84 / 57.33, `16_scale_parallel_250k` 18.79 / 18.90 |
| Bevy ECS `0.20.1` | `22/22` | `392/396` | None |
<!-- AUTO:BENCH_ECS:END -->

The other workloads were measured on `2026-12-26` at commit `dcb7fe74` on Linux x86-64 (kernel `7.4.0-3-cachyos`, Mojo `1.3.0`, NVIDIA driver `620.85.02`), except the GPU swarm row, which is from `b4a43936` (`v0.2.0`) on the same day. The laptop ran on AC power with the `balanced` power profile and its desktop session open on the same GPU, which stays at its power limit under load (`97-104 W`).

| Workload | Command | Measured Result | Disclosed Limits and Losses | Source |
| --- | --- | --- | --- | --- |
| 3D Rigid-Body Physics (1T and 8T) | `taskset -c 4 bench/build/physics/scenes -r 6 -s ms` (1T) and `taskset -c 0-11 bench/build/physics/scenes -t 8 -r 6 -s ms` (8T) | 1T / 8T: `1000 Boxes` `2.877` / `1.217 ms`; `465 Pyramid` `1.059` / `0.564 ms`; `4096 Balls` `6.572` / `3.780 ms`; `2000 Pit` `3.778` / `2.141 ms` (worst step `4.207` / `2.935 ms`); `870 Net` `0.771` / `0.872 ms`; `4096 Free` `0.550` / `0.319 ms`; `1T == 8T` bit-identical in the pit | Box3D is faster on `4/7` scenes at 1T (`Pyramid`, `Balls`, `Pit`, `Free`) and `6/7` at 8T; `870 Net` gains nothing from 8T (`0.77 ms` alone) and is last of four at 8T. 40-box column topples (`12311 mm` drift); PhysX and MuJoCo not built here | [`bench/PHYSICS.md`](bench/PHYSICS.md) |
| GPU Swarm + 4K VisBuffer + HW RT (100k / 1M entities) | `pixi run --frozen python3 bench/run_gpu_bench.py --headless` | Mean / p99 at `3840x2160`: 100k entities: 21.37 / 24.89 ms GPU; 1M entities: 39.62 / 54.04 ms GPU | `1M` runs at `25 FPS`. The scene alone takes `19.01 ms` with HW RT and `21.70 ms` with the SDF path, with p99 at `26.23` and `32.76 ms` | [`bench/GPU_RESULTS.md`](bench/GPU_RESULTS.md) |
| Bistro Exterior (2.83M tris, 1080p, T0 SDF & T1 HW RT) | `pixi run --frozen python3 bench/run_scene_suite.py --require-rt --write-md` | GPU means of 3 cameras: T1 `10.00-12.07 ms (HW RT)` (`83-100 FPS`, `824.2 MiB` VRAM); T0 `7.40-8.60 ms (SDF)` (`116-135 FPS`, `697.2 MiB` VRAM) | p99 reaches `21.25 ms` on T1 and `13.64 ms` on T0. T0 differs visibly in contact shadows, foliage and reflections, and `cam1_street` loses most of its sunlit pavement | [`bench/BISTRO_RESULTS.md`](bench/BISTRO_RESULTS.md) |
| Intel Sponza 2022 (3.75M tris, 1080p, T0 SDF & T1 HW RT) | `pixi run --frozen python3 bench/run_scene_suite.py --require-rt --write-md` | GPU means of 3 cameras: T1 `7.17-9.16 ms (HW RT)` (`109-140 FPS`, `613.5 MiB` VRAM); T0 `7.32-8.48 ms (SDF)` (`118-137 FPS`, `414.4 MiB` VRAM) | T0 is 7% and 2% faster than T1 in `cam1_atrium` and `cam2_colonnade`, and 2% slower in `cam3_balcony`. p99 reaches `18.20 ms` on T1 and `14.96 ms` on T0 | [`bench/SPONZA2022_RESULTS.md`](bench/SPONZA2022_RESULTS.md) |
| 12-Scene Sirius Golden Master (128f, 960x540) | `python3 bench/run_golden_master.py --frames 128` and with `--disable-rt` | T1 HW RT: `28.80 dB` mean, `ROI_E 1.021`, `1.20 ms` (furnace `37.55 dB`); T0 SDF: `28.29 dB` mean, `ROI_E 1.003`, `1.83 ms` (furnace `36.73 dB`) | Narrow-slit color bleed remains weak (`06_color_bleed_corridor` `ROI_E 0.657` T1 / `0.506` T0), and `03_slit_aperture_indirect` is too bright (`1.181` / `1.177`) | [`bench/GPU_RESULTS.md`](bench/GPU_RESULTS.md#sirius-reference-scenes-on-nvidia-geforce-rtx-3070-ti-laptop-gpu) |
| `showcase.mpak` bake & Player / Editor cold boot | `python3 scripts/malphas_baker.py --generate-showcase` and `--headless-render --max-frames 1` at 1080p, median of 9 | Bake `0.560 s`; Player cold boot `589.9 ms`; Editor cold boot `757.0 ms` | Files are in the page cache. The process is not pinned, and the bake takes `0.36 s` on P-cores and `0.62 s` on E-cores. With an empty driver shader cache, as after an install, Player and Editor take `2.11` and `2.28 s` | [`bench/RESULTS.md`](bench/RESULTS.md#startup-and-asset-bake-on-the-rtx-3070-ti-laptop) |

### Datacenter (`AMD EPYC 9B45`, 8 physical cores + `RTX PRO 6000 Blackwell 96 GB`)

Measured on `2026-12-25` on Linux x86-64 (Mojo `1.3.0`, NVIDIA driver `580.82.07`, CPU benchmarks pinned to physical cores `16..23`, `0` competing workers). The `fe4f108` GPU and boot rows come from a modified working tree (`dirty=1`).

| Workload | Commit | Date | Command | Measured Result | Disclosed Limits and Losses |
| --- | --- | --- | --- | --- | --- |
| [Planar ECS](bench/RESULTS.md) (23 shared cases, safe generic user API) | `72a1595` | `2026-12-25` | `taskset -c 16-23 pixi run --frozen python3 bench/run_all.py --engines malphas,flecs,bevy --trials 18 --seed 0 --skip-build --no-write` | `24/24` checksums PASS; lower median on `21/23` vs Bevy `0.20.1` and `15/23` vs Flecs `4.2.0` | Slower than Flecs on `8/23` cases (`02` `45.21 vs 24.79`, `03` `1.83 vs 1.56`, `05` `6.97 vs 6.79`, `09` `38.00 vs 34.17`, `10` `2.49 vs 1.94`, `15` `23.78 vs 22.96`, `16` `9.13 vs 8.38`, `21` `34.19 vs 31.37 us`) and Bevy on `2/23` (`03` `1.83 vs 1.75`, `04` `0.16 vs 0.13 us`) |
| [3D Rigid-Body Physics](bench/PHYSICS.md) (1T and 8T) | `72a1595` | `2026-12-25` | `taskset -c 16-23 bench/build/physics/scenes -r 18` (1T) and `-t 8 -r 6` (8T) | `1000 Boxes` `2.371` / `0.635 ms`; `2000 Pit` worst-step `3.092 ms` (avg `2.822` / `0.952 ms`); `870 Net` 1T `0.634 ms` (`0.028 mm` max error); `4096 Free` `0.405` / `0.162 ms`; `1T == 8T` bit-identical | 40-box column topples (`12311 mm` vs Box3D `433.6`, Rapier `433.8`); 8T `870 Net` (`0.616 ms`) trails Box3D (`0.191`), Rapier (`0.208`), Jolt (`0.271`), PhysX (`0.298`); slower than Box3D in `Pyramid`, `Balls`, `Pit` avg, and `Free` |
| [`VectorizedWorld` & `examples/sim_batch/`](examples/sim_batch/README.md) | `a81f58a` (`#506`), `1bb10d2` (`#507`) | `2026-12-25` | `pixi run test-physics-batch` & `pixi run test-sim-batch` (8 physical cores, `-O3 --Werror`) | `N=64`: `294,308` (`7.87x`), `N=256`: `295,406` (`7.94x`), `N=1024`: `284,898 env-steps/s` (`7.99x`), `1T == 8T` bit-identical; zero-copy NumPy/DLPack pointer identity at `N=1024`; `libmalphas_nav.so` `33.1 KiB` (`13` exports, `0` allocs) | 1 `env-step` = `10 bodies + ground, 46 contacts/world`; `examples/sim_batch/` uses ~1.1 MiB per environment; `libsim_batch.so` links `libKGENCompilerRTShared.so` |
| [Bistro Exterior](bench/BISTRO_RESULTS.md#nvidia-rtx-pro-6000-blackwell-server-edition) (2.83M tris, 1080p, 3 cameras) | `fe4f108` | `2026-12-25` | `pixi run --frozen python3 bench/run_bistro_bench.py` | T1 HW RT: `1.64 / 1.43 / 1.76 ms` (`609.4 / 700.7 / 567.3 FPS`, `818.0 MiB` VRAM); T0 SDF: `2.09 / 1.64 / 2.06 ms` (`478.2 / 609.4 / 485.7 FPS`, `697.2 MiB` VRAM) | Datacenter Blackwell 96 GB GPU (`dirty=1` run); see [`bench/BISTRO_RESULTS.md`](bench/BISTRO_RESULTS.md#nvidia-rtx-pro-6000-blackwell-server-edition) for the committed `0b969b8` run |
| [12-Scene Sirius Golden Master](bench/GPU_RESULTS.md) (128f) | `fe4f108` | `2026-12-25` | `pixi run --frozen python3 bench/run_golden_master.py` | T1 HW RT: `28.83 dB` mean, `ROI_E 1.020`, `0.30 ms` (furnace `37.65 dB`); T0 SDF: `28.24 dB` mean, `ROI_E 1.005`, `0.54 ms` (furnace `36.71 dB`) | Narrow-slit color bleed remains weak (`06_color_bleed_corridor` `ROI_E 0.650` T1 / `0.487` T0); not comparable to `v0.1.0` scene lighting |
| [`showcase.mpak` bake & Cold Boot](bench/README.md) | `fe4f108` | `2026-12-25` | `pixi run bake-showcase` & cold-boot probe | Bake `0.2564 s`; Player cold boot `383.21 ms`; Editor cold boot `556.31 ms` | Datacenter EPYC + NVMe + Blackwell (`dirty=1` run) |

---

## Standalone Packages (16 Packages)

All 16 packages build independently with zero engine ABI or editor imports (`pixi run test-standalone`). See [`docs/STANDALONE_PACKAGES.md`](docs/STANDALONE_PACKAGES.md) for the dependency graph, `.mojoc` packaging, C11/Python/Rust SDK, and `wasm32` build details.

### Core Data and Math

| Import | Source | Requires | Capabilities |
| --- | --- | --- | --- |
| `math` | [`packages/math/`](packages/math/README.md) | - | Transforms, projections, quaternions, bounded SIMD trig and 8-lane tiles |
| `ecs` | [`packages/ecs/`](packages/ecs/README.md) | `math` | Planar SoA slabs, origin-tracked `World`/`Query`/`Commands`, relations, prefabs, snapshots, C11 & WASM SDK |
| `vfs` | [`packages/vfs/`](packages/vfs/README.md) | - | MPAK archives, `.mscene` binary scenes and prefab overrides |
| `input` | [`packages/input/`](packages/input/) | - | Actions, modifier chords, context priority, axes and the `RecordedInput` of replay files |

### Simulation, Navigation and Gameplay

| Import | Source | Requires | Capabilities |
| --- | --- | --- | --- |
| `physics` | [`packages/physics/`](packages/physics/README.md) | `math` | 3D rigid bodies, hulls, triangle meshes, CCD, joints, character controller, `VectorizedWorld`, C11 & WASM SDK |
| `animation` | [`packages/animation/`](packages/animation/README.md) | `math` | Skeletons/IBM, SIMD skinning, 1D/2D blendspaces, inertialization, state machine, IK and ragdoll blending |
| `nav` | [`packages/nav/`](packages/nav/README.md) | `math` | Walkable grid baked from boxes and terrain heights, dynamic obstacles, integer A* with string pulling, crowd steering, C11/Python/Rust SDK (`libmalphas_nav.so`) |
| `behavior` | [`packages/behavior/`](packages/behavior/README.md) | `math` | Shared flat behavior trees with per-agent runtime and halt hooks, and typed blackboards |
| `tween` | [`packages/tween/`](packages/tween/README.md) | `math` | Easing curves, closed-form damped springs, fixed-capacity `TweenPool`, timelines, hit stop and slow motion |
| `net` | [`packages/net/`](packages/net/README.md) | `math` | Bit packing, quantized entity delta snapshots, interest areas, input rollback, and packet links with selective ACKs (no socket I/O) |
| `procgen` | [`packages/procgen/`](packages/procgen/README.md) | `math` | Seeded PCG32, SIMD noise and fractals, terrain heightfields, Catmull-Rom splines and Poisson-disk scatter |

### Audio, HUD and Rendering Foundations

| Import | Source | Requires | Capabilities |
| --- | --- | --- | --- |
| `foley` | [`packages/foley/`](packages/foley/README.md) | `math` | Zero-heap 64-voice mono procedural foley synthesizer with wall-occlusion filtering |
| `hud` | [`packages/hud/`](packages/hud/README.md) | `math` | Renderer-agnostic anchored HUD layout, bars, minimap, world markers and proportional ASCII and Latin-1 text quad list |
| `sirius` | [`packages/sirius/`](packages/sirius/) | `math` | Light-guide cell layout and spatial key helpers |
| `ui` | [Stolas](https://github.com/calinrus-dev/stolas) | - | GPU-agnostic SDF UI primitives, layout, clipping and editor widgets (submodule) |
| `phx_audio` | [Phoenix](https://github.com/calinrus-dev/phoenix) | - | FOA/HRTF spatial audio, modal synth, FDTD room response and true-peak limiter (submodule) |

---

## Platforms

Current subsystem limits are tracked in [Status](#status) (`docs/maturity.json`, enforced by CI). The matrix below separates automated CI coverage from checks that require physical hardware.

| Platform | CI Coverage | Manual / Hardware Check Required |
| --- | --- | --- |
| Linux x86-64 | Full Mojo + C11 + ASan/UBSan + zero-RPATH archive + Player isolation + Lavapipe visual regression ([`ci.yml`](.github/workflows/ci.yml), [`visual-ci.yml`](.github/workflows/visual-ci.yml)) | Verify extracted Workbench and GPU benchmarks on target Vulkan hardware |
| Windows x64 | Linux cross-compiles cores; Windows CI builds PAL with MSVC `/W4 /WX` and validates extracted ZIP (`malphas_core.dll`, `.spv`, `showcase.mpak`, `run-player.bat --check-player`) | Physical Windows 11 GPU host soak run |
| Android ARM64 | Linux CI builds NDK API 31+ PAL with 16 KiB pages and links `libmalphas_android_pal.so` ([Adreno offscreen notes](bench/ANDROID.md)) | Physical device live surface, multitouch, suspend and resume |
| macOS Apple Silicon | PAL build and C gates on pushes to `main` and nightly; no pull request waits for them ([`macos.yml`](.github/workflows/macos.yml)) | Verify Cocoa/MoltenVK presentation and core loading manually on Apple Silicon |

---

## Reference Details

<details>
<summary><strong>Cross-Compilation, Release Packaging and Android Shaders</strong></summary>

See [Verifying a contribution](docs/CI.md) for CI scope selection and revision checks.

- Linux host and archives (`pixi run dist`): `pixi run build-editor` and `pixi run build-player` produce separate `libmalphas_core.so` libraries (CI verifies zero editor symbols in Player). Produces `dist/malphas-0.10.0-linux-x86_64.tar.gz` (editor, Player, tools, shaders, packages, `pkg-config` headers, checksums) and `dist/malphas-player-0.10.0-linux-x86_64.tar.gz` (zero-editor Player, compressed showcase, shaders, checksums). Archive checks verify zero build-tree `RPATH`/`NEEDED`, preserve caller working directory via `MALPHAS_RESOURCE_DIR`, and fail nonzero if `--headless-render` fails.
- Standalone Mojo packages: `pixi run build-packages` emits `.mojoc` artifacts (matching Mojo `1.3.0`) and `dist/malphas-libs-src-0.10.0.tar.gz`.
- Windows x64: `pixi run build-win64` and `pixi run build-win64-player` cross-compile the cores. On Windows, `python3 scripts/verify_abi.py --compile-pal` builds `build/verify/pal_win32.exe`; stage it with `build/win64-player/malphas_core.dll`, `build/shaders/*.spv`, and `build/assets/showcase.mpak` before `python3 scripts/package_dist.py --win64-zip`.
- Android ARM64: run `pixi run build-android`, `pixi run build-android-shaders` (requires SPIRV-Tools), and `python3 scripts/build_android_pal.py --api 31 --require-ndk` to link `libmalphas_android_pal.so`.
- macOS Apple Silicon (experimental): `python3 scripts/verify_abi.py --compile-pal` compiles `pal/pal_macos_win.c` + Stolas.
- C headers via `pkg-config`: from an extracted engine archive, run `export PKG_CONFIG_PATH="$PWD/lib/pkgconfig" && pkg-config --cflags malphas-abi`.

</details>

<details>
<summary><strong>SDK Memory Contracts, glTF Import and Player Lifecycle</strong></summary>

### Import a glTF / GLB Model

```bash
mkdir -p build/assets
pixi run baker --in assets/malphas_sanctum.glb --out build/assets/example.mpak
pixi run baker --inspect build/assets/example.mpak
```

Drop a `.glb` directly onto the Workbench window to use it without baking. A project keeps the file, and its objects collide as they look. Static `KHR_lights_punctual` nodes replace the Player spot and default sun, and joint animation accepts dense `LINEAR` keys. See [`docs/ASSETS.md`](docs/ASSETS.md), [`docs/VOXEL_GPU_SWARM.md`](docs/VOXEL_GPU_SWARM.md), [`docs/ARCHITECTURE.md#36-gpu-particles`](docs/ARCHITECTURE.md#36-gpu-particles), and [`docs/HOT_RELOAD.md`](docs/HOT_RELOAD.md).

### SDK Memory and Player Lifecycle Contracts

- Physics SDK: query `mphys_world_required_bytes` before creating a world; pass an exclusively owned writable buffer (or `NULL` for one internal allocation).
- Navigation SDK: query `mnav_grid_required_bytes` and `mnav_crowd_required_bytes` before initializing into caller-owned memory (`0` internal allocations).
- ECS SDK: call `mecs_iter_slabs` with a null output to size the array and fetch fresh views after structural changes. See [`sdk/README.md`](sdk/README.md), [`sdk/examples/example_numpy_zerocopy.py`](sdk/examples/example_numpy_zerocopy.py), and [`sdk/wasm/README.md`](sdk/wasm/README.md).
- Player world restart: a Player host owns one world per frame state. Call `malphas_shutdown` before `malphas_init` (or `malphas_reload` for hot-reload); initializing over a live world returns `-5` without clobbering state.

</details>

<details>
<summary><strong>Repository Layout and Documentation Index</strong></summary>

| Path | Contents |
| --- | --- |
| [`packages/`](packages/) | 16 standalone Mojo libraries (14 in-tree plus Stolas and Phoenix submodules) with zero engine ABI or editor imports |
| [`modules/`](modules/) | Engine integration modules (`scene`, `renderer`, `anim_runtime`, `audio`, `sim_runtime`, `hud_overlay`, `gameplay`) |
| [`runtime/`](runtime/) | Host binary ABI (`abi/`), zero-editor [Player](runtime/player/), and [Malphas Workbench](runtime/workbench/) |
| [`pal/`](pal/) & [`shaders/`](shaders/) | C11 platform hosts, Vulkan 1.3 renderer, native `AssetWatcher`, Slang shaders, and [submodules](.gitmodules) |
| [`samples/`](samples/) | [Playable vertical slice](samples/README.md), verified under Xvfb and Lavapipe visual CI |
| [`examples/`](examples/) | [`sim_batch/`](examples/sim_batch/README.md) zero-copy batched physics and Sanctum demo |
| [`sdk/`](sdk/) | C11 headers (`malphas_ecs.h`, `malphas_physics.h`, `malphas_nav.h`), Python/Rust examples, and [`sdk/wasm/`](sdk/wasm/README.md) |
| [`assets/`](assets/) & [`scripts/`](scripts/) | [Showcase GLB](assets/malphas_sanctum.glb), LUTs, acoustics tables, `malphas` CLI, baker, builds and packaging |
| [`bench/`](bench/README.md) | Reproducible CPU, physics, GPU and scene benchmarks plus [regression checks](bench/checks/) |
| Docs | [Getting Started](docs/GETTING_STARTED.md) \| [Standalone Packages](docs/STANDALONE_PACKAGES.md) \| [Setup](docs/SETUP.md) \| [Workbench](docs/WORKBENCH.md) \| [Architecture](docs/ARCHITECTURE.md) \| [API Policy](docs/API_POLICY.md) \| [Migration](docs/MIGRATION.md) \| [Android](docs/ANDROID.md) \| [Visual CI](docs/VISUAL_TESTING.md) \| [Updates](docs/UPDATE.md) \| [Naming](docs/NAMING_GUIDE.md) \| [Standards](docs/ENGINEERING_STANDARDS.md) \| [CI](docs/CI.md) |

</details>

---

## Contributing and License

Start with [CONTRIBUTING.md](CONTRIBUTING.md) and [open issues](https://github.com/calinrus-dev/malphas/issues); [the first checks](CONTRIBUTING.md#choose-a-check) run with Python alone. AI agents should read [AGENTS.md](AGENTS.md) before editing.

Dual-licensed under either **MIT** ([`LICENSE-MIT`](LICENSE-MIT)) or **Apache-2.0** ([`LICENSE-APACHE`](LICENSE-APACHE)), at your option. The font atlas holds glyphs of Fira Sans under the SIL Open Font License 1.1, whose text is in [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/malphas-seal-obsidian.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/brand/malphas-seal-light.png" />
    <img src="docs/brand/malphas-seal-obsidian.png" alt="Malphas Architectural Seal" width="112" />
  </picture>
</p>
