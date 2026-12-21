# Malphas Engine

Malphas is a game engine in development. Build a scene in **Malphas Workbench**, run a simulation in **Player**, or use the **ECS and physics libraries** in your own process. Simulation runs in Mojo. A C11 host connects the core to Vulkan, [Stolas](https://github.com/calinrus-dev/stolas) supplies platform and UI code, and [Phoenix](https://github.com/calinrus-dev/phoenix) provides audio.

[Getting Started](docs/GETTING_STARTED.md) · [Quick Start](#quick-start) · [Edit a scene](docs/WORKBENCH.md) · [Use the C11 SDK](sdk/README.md) · [Architecture](docs/ARCHITECTURE.md) · [Benchmarks](bench/README.md) · [Roadmap](docs/ROADMAP.md)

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
  <sub><em>Vulkan captures on RTX 3070 Ti, from left to right — Malphas Workbench, <a href="bench/BISTRO_RESULTS.md">Bistro Exterior</a> and <a href="bench/SPONZA2022_RESULTS.md">Sponza 2022</a>. See also the <a href="bench/ZERODAY_RESULTS.md">synthetic emissive stress test</a>. These historical captures predate the packed-scene ray coverage correction. See the <a href="docs/ROADMAP.md#sdf-coverage-limits">SDF coverage limits</a> before comparing rendering paths.</em></sub>
</p>

**New to Malphas?** Start with the [2-Minute Getting Started Guide](docs/GETTING_STARTED.md) (`install.sh` / `install.ps1`, `malphas doctor`, `malphas new`, `malphas dev`, `malphas play`, `malphas pack`). Building from a clone or PR? Follow [setup from a clone](docs/SETUP.md) or run `python3 scripts/setup_workbench.py --check`.

---

## Quick Start

Use a Linux x86-64 checkout for this walkthrough. Install Git, Python 3.11 or later and [Pixi](https://pixi.sh/). Start with an asset check that needs neither a window nor a GPU. The workspace requires Mojo 1.3.0 or later. [pixi.lock](pixi.lock) selects the exact compiler used for the build.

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

Use the names below in Mojo imports. For example, `from input import InputActionMap` uses `dist/packages/input.mojoc` after `pixi run build-packages`. The [package builder](scripts/package_dist.py) also produces a source archive. The [isolation check](scripts/check_standalone_packages.py) builds each package with only its declared dependencies.

| Import | Source | Requires | Use it for |
| --- | --- | --- | --- |
| `math` | [Math](packages/math/) | — | Transforms, projections, quaternions and eight-lane SIMD tiles |
| `vfs` | [VFS](packages/vfs/) | — | MPAK archives, asset handles and binary scenes |
| `input` | [Input](packages/input/) | — | Actions, modifier chords, context priority and axes |
| `render_graph` | [Render graph](packages/render_graph/) | — | Compile pass dependencies, barriers and aliasing intervals |
| `ui` | [Stolas submodule](https://github.com/calinrus-dev/stolas) | — | SDF primitives, layout, clipping and widgets |
| `phx_audio` | [Phoenix submodule](https://github.com/calinrus-dev/phoenix) | — | Spatial audio, synthesis, room response and limiting |
| `sirius` | [Sirius](packages/sirius/) | `math` | Light guiding, reservoirs, denoising and SDF clipmaps |
| `ecs` | [Planar ECS](packages/ecs/) | `math` | Entity storage, queries, scheduling, hierarchies and snapshots |
| `physics` | [Physics](packages/physics/) | `math` | Rigid bodies, contacts, fixed/distance/axis-hinge joints, exact collider casts/overlaps and full-capsule character motion |
| `animation` | [Animation](packages/animation/) | `math` | Skeletons, clips, pose blending, state machines and IK |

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

Both runs should pass the same input tests, including chords, buffering, context priority and axes. If the archive name differs, use the `malphas-libs-src-*.tar.gz` produced by this build. To try your own program, replace the test path with your Mojo entry file. You can remove the temporary directory after the source test.

For C11, Python or Rust, follow the [SDK examples](sdk/README.md). Run `pixi run test-sdk` for the host build or `pixi run package-sdk` to build and verify the Linux x86-64-v3 archive.

**SDK memory.** Query `mphys_world_required_bytes` from the loaded library before creating a world. The size includes the handle and alignment padding. Reuse an old buffer only if it still fits. Keep the entire buffer writable and exclusive through destruction. Passing `NULL` selects one internal allocation.

For ECS, call `mecs_iter_slabs` with a null output to size the array. The return value always counts all matching slabs. Read at most `max_views` entries and fetch fresh views after structural changes.

---

## Import a model

For a first import, keep the source units. Place external buffers and images beside the glTF file at their referenced paths. Use a fresh output name.

```bash
mkdir -p build/assets
pixi run baker --in assets/malphas_sanctum.glb --out build/assets/example.mpak
pixi run baker --inspect build/assets/example.mpak
```

Static `KHR_lights_punctual` nodes replace the Player spot and default sun. Joint animation accepts dense `LINEAR` keys. For `STEP` or `CUBICSPLINE`, re-export sampled linear keys and check the poses. To inspect a running Workbench, see [the control commands](docs/WORKBENCH.md). For instancing, morph weights and unsupported primitives, see [the import guide](docs/ASSETS.md).

## Android Vulkan shaders

Run `pixi run build-android-shaders` with SPIRV-Tools installed. Pass `build/android-arm64-player/shaders` as the Android shader directory. The [Adreno smoke test](bench/ANDROID.md) covers offscreen rendering on one physical device. Window presentation and APK packaging remain untested.

## Cross-Compilation & Release Packaging

See [Verifying a contribution](docs/CI.md) for the checks selected by the [CI workflow](.github/workflows/ci.yml), the tested revision and how to investigate a failure.

- **Linux host** · `pixi run build-editor` and `pixi run build-player` generate separate `libmalphas_core.so` files. `pixi run build-pal` builds the host. CI inspects the Linux Player library and Win64 Player object for editor symbols.
- **Windows x64** · `pixi run build-win64` and `pixi run build-win64-player` build the cores. Stage `build/win64-player/malphas_core.dll`, all compiled `build/shaders/*.spv` targets and `build/assets/showcase.mpak` with the Windows host before running `python3 scripts/package_dist.py --win64-zip`; missing staging inputs fail naming the missing file, and `run-player.bat` forwards arguments cleanly (for example `--headless-render --width 1280 --height 720 --max-frames 3 --screenshot frame.ppm`).
- **Android ARM64** · Run `pixi run build-android` first, then `python3 scripts/build_android_pal.py --api 31 --require-ndk` with an NDK available. Check the linked `libmalphas_android_pal.so`. Use a null or empty `core_so_path` for the linked Player. Check every `malphas_android_step` result.
- **macOS Apple Silicon** · On macOS, `python3 scripts/verify_abi.py --compile-pal` builds the Cocoa host with the Stolas platform code. Check the native core and MoltenVK at launch.
- **Linux archives (`pixi run dist`)**
  - `dist/malphas-engine-0.1.0-linux-x86_64.tar.gz` contains the editor, Player, tools, shaders, assets, packages, headers and checksums. For a simulation client, use the smaller [standalone C11 SDK](sdk/README.md).
  - From the extracted engine root, run `export PKG_CONFIG_PATH="$PWD/lib/pkgconfig"` then `pkg-config --cflags malphas-abi`. The include path points to `include/malphas`, including `pal_bench.h` and `vk_types.h`. Packaging checks each header independently with `cc -std=c11 -fsyntax-only`.
  - `dist/malphas-player-0.1.0-linux-x86_64.tar.gz` contains the Player, compressed showcase, shaders, manifest and checksums.
  - On first run, zstd archives require the `zstd` command or Python with `compression.zstd`. Archives built with the zlib fallback require Python with `zlib`.
  - Both archive checks verify zero build-tree `RPATH`/`NEEDED` entries, run `--check-player` and `--headless-check` without a display, and verify that `--headless-render` fails nonzero when Vulkan init, drawing, or screenshot capture fails. Launchers preserve the caller's working directory (locating read-only bundled resources via `MALPHAS_RESOURCE_DIR`) so saved `.mscene` documents stay outside the installation directory.

---

## Restarting a Player world

A Player host owns one world per frame state. For a fresh start, call `malphas_shutdown` before `malphas_init`. For hot reload, pass the current world to `malphas_reload`. Starting another world on top of a live one returns `-5` and leaves the original world intact.

## Repository Layout & Documentation

| Path | Contents |
| :--- | :--- |
| [`packages/`](packages/) | [Standalone libraries](#standalone-mojo-libraries-use-without-the-engine) with no dependency on the editor or engine ABI. |
| [`modules/`](modules/) | Adapt scenes, rendering, animation and audio to the engine. |
| [`runtime/`](runtime/) | Host ABI, [Player](runtime/player/) and [Workbench](runtime/workbench/) entry points. |
| [`pal/`](pal/) and [`shaders/`](shaders/) | C11 platform hosts, Vulkan renderer and Slang shaders. The pinned [submodules](.gitmodules) supply Stolas and Phoenix. |
| [`sdk/`](sdk/) | C headers, bindings and [examples in C, Python and Rust](sdk/README.md). |
| [`assets/`](assets/) and [`scripts/`](scripts/) | [Showcase GLB](assets/malphas_sanctum.glb), [import tools](docs/ASSETS.md), builds and packaging. |
| [`bench/`](bench/README.md) | Reproducible workloads, published measurements and [regression cases](bench/checks/). |
| [Setup](docs/SETUP.md) and [Workbench](docs/WORKBENCH.md) | Install from a clone or PR, create a project, save it and reopen it. |
| [Engine updates](docs/UPDATE.md) | Check releases and advance a clean engine checkout. Preview [starter file updates](docs/PROJECT_UPDATES.md) from the CLI or [Workbench](docs/WORKBENCH_UPDATE.md). |
| [Architecture](docs/ARCHITECTURE.md) and [roadmap](docs/ROADMAP.md) | Module boundaries, runtime data flow, current limitations and next checks. |
| [Naming](docs/NAMING_GUIDE.md), [engineering standards](docs/ENGINEERING_STANDARDS.md) and [CI](docs/CI.md) | Source conventions, budgets and revision checks. |

## Contributing & License

Start with [the contribution guide](CONTRIBUTING.md) and [open issues](https://github.com/calinrus-dev/malphas-engine/issues). You can reproduce a bug, improve instructions, review a change, or implement a tracked issue against `main`. [The first checks](CONTRIBUTING.md#choose-a-check) run with Python alone. AI agents should read [AGENTS.md](AGENTS.md) before editing. See [the Mojo 1.3.0 migration guide](docs/MOJO_1_3_MIGRATION.md) for compiler details.

Dual-licensed under either **MIT** ([`LICENSE-MIT`](LICENSE-MIT)) or **Apache-2.0** ([`LICENSE-APACHE`](LICENSE-APACHE)), at your option.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/brand/malphas-seal-obsidian.png" />
    <source media="(prefers-color-scheme: light)" srcset="docs/brand/malphas-seal-light.png" />
    <img src="docs/brand/malphas-seal-obsidian.png" alt="Malphas Engine Official Architectural Seal" width="128" />
  </picture>
</p>
