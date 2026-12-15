# Malphas Engine

[![License: MIT OR Apache-2.0](https://img.shields.io/badge/license-MIT%20OR%20Apache--2.0-blue.svg)](LICENSE-MIT)

A data-oriented game engine written in **Mojo 1.2.0**, built around a freestanding shared-library core, a C11 platform layer (`pal/`), a Vulkan 1.3 dynamic-rendering backend, and **five physically isolated standalone Mojo systems libraries** (`math`, `vfs`, `ui`, `sirius`, `ecs`).

> [!IMPORTANT]
> **Honest Project Status:** Malphas is an actively engineered systems engine under rapid development. The **live Vulkan 1.3 visual renderer and Workbench currently run on Linux (native Wayland + XCB fallback)**. Windows x64 and Android arm64 have CI-verified freestanding Mojo cores (`malphas_core.dll` and `malphas_core_android.o`) and C11 host/input/I/O PAL harnesses (`pal_win32.c`, `pal_android.c`), **not** native Win32/Android Vulkan swapchains yet. See [Platform & Capability Matrix](#platform--capability-matrix) and [`docs/ROADMAP.md`](docs/ROADMAP.md) for exact verified vs. planned scope.

---

## Platform & Capability Matrix

Every row marked **Verified** is compiled and tested automatically by [`.github/workflows/ci.yml`](.github/workflows/ci.yml) (`pixi run test` and `pixi run dist`).

| Area | Status | What Actually Works Today | Honest Limitations / Next |
| :--- | :--- | :--- | :--- |
| **5 Standalone Mojo Libraries** (`math`, `vfs`, `ui`, `sirius`, `ecs`) | **Verified** | Isolated compilation (`pixi run test-standalone`), `--Werror` `.mojoc` precompilation (`pixi run build-packages`), out-of-tree external consumer import, source tarball (`malphas-libs-src-*.tar.gz`). | `.mojoc` binaries are pinned to the exact Mojo compiler version; use the source tarball across compiler upgrades. |
| **Planar ECS (`malphas_ecs`)** | **Verified** | Compile-time `PlanarSchema[T]` reflection, `STORAGE_TABLE_PLANAR_SOA`, `Cold[T]` sibling chunks, `AccessSpec` auto-DAG, `(IsA, Prefab)`, sparse sets, M:N relations, `SpatialGrid`, `AnimRigPool`, exact-handle binary snapshots. Leads Flecs v4.2.0 on **19/22** and Bevy 0.20.1 on **22/22** shared benchmarks ([`bench/RESULTS.md`](bench/RESULTS.md)). | Flecs still leads on 3/22 benchmarks: `02_batch_insert_10k` (AoS→SoA transpose + `out_eids` copy vs AoS `memcpy`), `03_simple_iter_10k` (`2.44` vs `2.26 us`), and `15_scale_iter_100k` (`63.24` vs `57.62 us`); opt-in `GPU_SWARM` Vulkan compute pools are next. |
| **Offline glTF 2.0 / GLB Baker** (`scripts/malphas_baker.py`) | **Verified** | Stdlib-only `.glb`/`.gltf` parser -> smooth normals/tangents, `64v/124t` spatial meshlets, PBR metallic-roughness + emissive `.mmat`, 64B-aligned `.mmesh`, canonical `MPAK0001` `.mpak` readable by both C11 (`pal/vk_mesh.c`) and Mojo (`src/vfs/archive.mojo`). | No KTX2/BC7 texture compression or skinned-mesh/animation baking yet; materials are scalar PBR factors + emissive. |
| **Vulkan 1.3 Renderer & Sirius GI** (Linux Wayland/XCB) | **Verified** | C11 TLSF VRAM sub-allocator (`0` leaks over 50 churn cycles), declarative 10-pass Render Graph (`synchronization2` + transient aliasing + GPU timestamps), 2-phase Hi-Z indirect culling (`<= 2` CPU draw calls), multi-mesh BDA pool (`--pak`), barycentric GGX PBR resolve, soft ray-OBB/sphere shadows, real surface multi-bounce Sirius GI (trilinear spatial + bilinear normal lookup, `DirtyWorldAabb[]` soft invalidation, `0.0003%` stratified furnace bias). | Secondary bounce rays currently trace analytical per-instance OBB/sphere proxies rather than hardware `VK_KHR_ray_query` TLAS/BLAS or `128^3` SDF clipmaps; no ReSTIR denoiser or bindless KTX2 textures yet. |
| **Malphas Workbench & Bilingual Agent Bus** (`src/editor/`) | **Verified** | Dark/light fluent themes, `512x512` embedded SDF font/icon atlas, dockable scene tree/viewport/inspector/AI panel (`F11` maximize), 3D gizmos, single 64B `EditorCommand` chokepoint, 8-slot RAM checkpoints (`auto:pre-agent`), `spatial_view` + on-demand viewport capture, `pixi run ctl`, `0` editor symbols in `host-player` and `win64-player`. | Gizmos cover translation (rotate/scale rings planned); no visual Asset Browser panel yet. |
| **Linux x86_64 Runtime & Release Bundle** | **Verified** | Native Wayland + XCB fallback, 16-thread lock-free `JobPool`, `0.0%` CPU idle wait, relocatable FHS `.tar.gz` bundle + `pkg-config` C ABI SDK + `SHA256SUMS` (`pixi run dist`). | Requires Vulkan 1.3 driver for live window rendering (`--headless-check` works without a GPU). |
| **Windows x64 (`win64`)** | **Partial (Core + Headless PAL)** | Cross-compiles freestanding zero-CRT `malphas_core.dll` (`44 KiB` player / `825 KiB` editor) from Linux via `pixi run build-win64`; native MSVC `/W4 /WX` CI compiles `pal_win32.c` + TLSF + Render Graph + MPAK/MMESH parsers and runs `--headless-check`. | Native `VK_KHR_win32_surface` swapchain presentation is **not wired yet** (`vk_renderer.c` is Linux-gated). |
| **Android arm64 & macOS** | **Partial (Bootstrap)** | `pixi run build-android` cross-compiles freestanding AArch64 `malphas_core_android.o` (`36 KiB`) verified by `llvm-nm -u`; `pal_android.c` provides host bootstrap. | No Android `VK_KHR_android_surface` or macOS MoltenVK swapchain yet. |
| **Physics, Audio & Networking** | **Planned** | Not implemented yet. | Jolt SoA physics bridge and `miniaudio` spatial audio are planned in Phase 5. |

---

## Standalone Mojo Libraries (Use Without the Engine)

Each library has a proper `__init__.mojo` package interface, compiles in strict isolation (`pixi run test-standalone`), and precompiles under `mojo precompile --Werror` into standalone `.mojoc` packages (`pixi run build-packages`).

```text
   Layer 0 (0 internal deps)           Layer 1 (depends on math only)
  +---------------+                   +----------------+
  | malphas_math  |<------------------+  malphas_ecs   |   Planar ECS
  +---------------+<---------+        +----------------+
                             |
  +---------------+          |        +----------------+
  | malphas_vfs   |          +--------+ malphas_sirius |   Sirius GI
  +---------------+                   +----------------+
  +---------------+
  | malphas_ui    |          Engine assembly (optional):
  +---------------+          pal/ <-> abi/ -> rhi/ -> entry_player.mojo
                                                  \-> editor/ -> entry_editor.mojo
```

| Package | Path | Artifact | Depends On | Provides |
| :--- | :--- | :--- | :--- | :--- |
| **`malphas_math`** | [`src/math/`](src/math/) | `dist/packages/math.mojoc` | — | `W = 8` SIMD transforms (`QuatTile`, `Mat3x4Tile`, `AabbTile`, `FrustumSIMD`), floating origin, Clarberg equal-area oct, `RGB9E5`. |
| **`malphas_vfs`** | [`src/vfs/`](src/vfs/) | `dist/packages/vfs.mojoc` | — | `MPAK0001` archive reader/writer with sorted FNV-1a TOC and zero-copy slices, generational `AssetRegistry`, `.mscene` binary scene format. |
| **`malphas_ui`** | [`src/ui/`](src/ui/) | `dist/packages/ui.mojoc` | — | GPU-agnostic 64B SDF primitives, `512x512` embedded SDF font/icon atlas, flex layout, clipping, scroll, themes, color picker, widgets. |
| **`malphas_sirius`** | [`src/sirius/`](src/sirius/) | `dist/packages/sirius.mojoc` | `math` | 32B fused `LightGuideCell`, lossless invertible 64-bit spatial keys, 2-choice `fmix64` probing, EMA, Clarberg CDF + defensive MIS. |
| **`malphas_ecs`** | [`src/ecs/`](src/ecs/) | `dist/packages/ecs.mojoc` | `math` | Planar ECS: per-field SoA (`PlanarView[T]`), `Cold[T]`, `AccessSpec` auto-DAG, `(IsA, Prefab)`, sparse sets, M:N relations, `SpatialGrid`, `AnimRigPool`, binary snapshots. |

### Consuming Standalone Libraries

```bash
# Option A: Precompiled .mojoc packages (fast builds, same Mojo 1.2.x version)
pixi run build-packages
mojo run -I dist/packages my_app.mojo

# Option B: Version-independent source archive (generated by build-packages)
tar -xzf dist/malphas-libs-src-0.1.0.tar.gz
mojo run -I malphas-libs my_app.mojo
```

---

## Quick Start

Requires [`pixi`](https://pixi.sh/) (provisions Mojo 1.2, Clang/LLD, LLVM tools, Slang, and Python 3.11+). Live rendering requires a Linux desktop with a Vulkan 1.3 driver (Wayland or X11/XCB).

```bash
# 1. Run the authoritative test suite (identical to GitHub Actions CI)
pixi run test

# 2. Bake the architectural glTF 2.0 showcase and launch the Workbench or Player
pixi run run-editor
pixi run run-player

# 3. Bake any custom .glb / .gltf asset into an .mpak and inspect it
pixi run baker --in path/to/model.glb --out build/assets/custom.mpak --normalize-unit
pixi run baker --inspect build/assets/custom.mpak

# 4. Build all targets + relocatable release tarball (dist/malphas-engine-*.tar.gz)
pixi run dist

# 5. Control a running Workbench instance from CLI or an external agent
pixi run ctl status
pixi run ctl spatial
pixi run ctl screenshot --out viewport.png

# 6. Run the comparative ECS benchmark suite against Flecs v4.2.0 and Bevy 0.20.1
python3 bench/run_all.py --full
```

---

## Cross-Compilation & Release Packaging

All commands below are verified in CI (`pixi run dist`):

- **Linux Host (`x86_64`)**: `pixi run build-editor`, `pixi run build-player`, `pixi run build-pal` → `libmalphas_core.so` (`0` editor symbols in player) + `pal_posix`.
- **Windows x64 Freestanding Core**: `pixi run build-win64` / `pixi run build-win64-player` → zero-CRT `malphas_core.dll` (`44 KiB` player, `825 KiB` editor, 4 C ABI exports, `/NOENTRY`) cross-linked from Linux without a Windows SDK.
- **Android arm64 (API 31+) Core**: `pixi run build-android` → freestanding `malphas_core_android.o` (`36 KiB` AArch64 PIC object verified by `llvm-nm -u`).
- **Relocatable Bundle (`pixi run dist`)**: Assembles `dist/malphas-engine-0.1.0-linux-x86_64.tar.gz` (`~2.3 MiB`) containing relocatable launchers (`bin/malphas-editor`, `bin/malphas-player`, `bin/malphas-baker`, `bin/malphas-ctl`), shared cores, 12 SPIR-V shaders, baked `showcase.mpak`, all 5 `.mojoc` packages, C11 ABI SDK headers + `lib/pkgconfig/malphas-abi.pc`, cross-compiled cores, `manifest.json`, and `SHA256SUMS` — automatically extracted and smoke-tested out-of-tree in `/tmp`.

---

## Repository Layout & Documentation

| Path | Contents |
| :--- | :--- |
| [`pal/`](pal/) | C11 platform boundary: Wayland/XCB/Win32/Android hosts, 16-thread `JobPool`, TLSF VRAM allocator (`vk_alloc.c`), render graph (`vk_graph.c`), MPAK/MMESH/MMAT loader (`vk_mesh.c`), Vulkan 1.3 dynamic renderer (`vk_renderer.c`), and hardened AI/IPC bridge (`pal_ai.c`, `pal_ai_tools.c`). |
| [`src/`](src/) | Freestanding Mojo 1.2 core (`abi/`, `math/`, `vfs/`, `ui/`, `sirius/`, `ecs/`, `rhi/`, `editor/`, `entry_player.mojo`, `entry_editor.mojo`). |
| [`shaders/`](shaders/) | Slang sources compiled to 12 `spirv-val`-verified SPIR-V 1.5 modules (UI SDF, Visibility Buffer + barycentric GGX PBR resolve, scene scatter, Hi-Z build + 2-phase indirect cull, Sirius GI update + invalidation). |
| [`scripts/`](scripts/) | Build, baking, packaging, CLI control, and static audit scripts (`build_core.py`, `build_shaders.py`, `malphas_baker.py`, `package_dist.py`, `malphas_ctl.py`, `check_hygiene.py`, `verify_abi.py`, `check_standalone_crates.py`). |
| [`bench/`](bench/) | Reproducible 24-benchmark comparative harness against Flecs v4.2.0 and Bevy 0.20.1 with 100% `Float64` checksum verification ([`bench/RESULTS.md`](bench/RESULTS.md)). |
| [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) | Layer graph, binary C ABI, Planar ECS, VFS, RHI, Sirius GI, UI, and Workbench internals. |
| [`docs/ROADMAP.md`](docs/ROADMAP.md) | Shipped capabilities, honest remaining gaps, planned milestones, and external dependency policy. |
| [`docs/NAMING_GUIDE.md`](docs/NAMING_GUIDE.md) | Module names, symbol prefixes, Mojo idioms, and no-versioning rules. |
| [`docs/ENGINEERING_STANDARDS.md`](docs/ENGINEERING_STANDARDS.md) | File-size budgets (`<= 800` lines), isolation rules, cache discipline, and sanitizer requirements. |

## Contributing & License

See [`CONTRIBUTING.md`](CONTRIBUTING.md) (and [`AGENTS.md`](AGENTS.md) for automated contributors). Dual-licensed under either **MIT** ([`LICENSE-MIT`](LICENSE-MIT)) or **Apache-2.0** ([`LICENSE-APACHE`](LICENSE-APACHE)), at your option.
