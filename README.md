# Malphas Engine

[![License: MIT OR Apache-2.0](https://img.shields.io/badge/license-MIT%20OR%20Apache--2.0-blue.svg)](LICENSE-MIT)

A data-oriented game engine written in **Mojo 1.2.0**, with a freestanding core, a C11 platform layer, and a Vulkan 1.3 renderer.

Malphas is also **five standalone Mojo systems libraries** — `math`, `ecs`, `vfs`, `ui`, and `sirius` — that have no dependency on the platform layer, Vulkan, or the editor. Use any of them on its own.

> [!NOTE]
> Malphas is under active development. APIs change without notice. See the [roadmap](docs/ROADMAP.md) for what ships today and what is planned.

## Highlights

- **Planar ECS** (`malphas_ecs`): compile-time per-field SoA from `std.reflection.reflect`, `Cold[T]` hot/cold chunk splitting, and a compile-time `AccessSpec` scheduler that builds the system DAG from declared access. Leads Flecs v4.2.0 on **14/22** and Bevy ECS 0.20.1 on **20/22** shared ECS benchmarks (all matching `Float64` checksums; Flecs uses its idiomatic `ecs_new_w_table`, `EcsDontFragment`, `EcsParentDepth`, and `ecs_worker_iter` fast paths — [results](bench/RESULTS.md)).
- **Sirius GI** (`malphas_sirius`): a 32-byte radiance-cache cell fused with 4x4 Clarberg equal-area path-guiding bins. White-furnace bias stays under `0.001%`.
- **Cross-platform PAL** (`pal/`): native Wayland with XCB fallback, Win32, and an Android bootstrap. Includes a 16-thread lock-free job pool and blocking idle wait (`0.0%` CPU when idle).
- **Malphas Workbench** (`src/editor/`): Fluent-style dark and light themes with `#RRGGBB`/HSV accent picker, `512x512` SDF iconography, `3D | 2D | UI` views, resizable/maximizable dock (`F11`), scene tree with context menu, `FieldDesc`-driven inspector, 3D gizmos, bilingual 64B Human+Agent `EditorCommand` bus with 8-slot RAM checkpoints (`auto:pre-agent`), on-demand agent spatial vision (`spatial_view` + `capture_viewport`), and `pixi run ctl` CLI. Player builds contain **0 bytes** of editor code.

## Standalone Libraries

Each library compiles and passes its test suite in an isolated include directory that contains only its allowed packages. CI checks this with `pixi run test-standalone`.

```text
   No internal dependencies             Depends on math only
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

| Library | Path | Depends on | Provides |
| :--- | :--- | :--- | :--- |
| `malphas_math` | [`src/math/`](src/math/) | — | `W = 8` SIMD transforms (`QuatTile`, `Mat3x4Tile`, `AabbTile`, `FrustumSIMD`), floating origin, Clarberg octahedral mapping, `RGB9E5`. |
| `malphas_ecs` | [`src/ecs/`](src/ecs/) | `math` | Planar ECS: per-field SoA (`PlanarView[T]`), `AccessSpec` scheduling, `(IsA, Prefab)` inheritance, sparse sets, M:N relations, `SpatialGrid`, `BoneStreamArena`, exact-handle binary snapshots. |
| `malphas_vfs` | [`src/vfs/`](src/vfs/) | — | Pack & Scene Archive: `.mpak` archives with sorted TOC and zero-copy slices, generational `AssetRegistry`, `.mscene` scene format. |
| `malphas_ui` | [`src/ui/`](src/ui/) | — | GPU-agnostic SDF UI: 64-byte draw primitives, embedded SDF font and icon atlas, flex layout, clipping, scrolling, themes, widgets. |
| `malphas_sirius` | [`src/sirius/`](src/sirius/) | `math` | Sirius GI: invertible 64-bit spatial keys, 2-choice bucket hashing, 32-byte `LightGuideCell`, EMA update, defensive MIS. |

To use a library in your own project, copy its directory (and `src/math/` if required) into your include path:

```bash
mojo run -I path/to/libs my_app.mojo   # libs/ contains ecs/ and math/
```

## Engine Layout

| Path | Contents |
| :--- | :--- |
| [`pal/`](pal/) | C11 platform layer: windowing, input, DPI, file I/O, job pool, hot reload, Vulkan 1.3 dynamic-rendering backend. Shares typed ABI tables with the core (`MalphasHostTable` 64 B, `MalphasHostIoTable` 32 B, `MalphasFrameState` 192 B). |
| [`src/abi/`](src/abi/) | Mojo mirrors of the C ABI with compile-time layout assertions. |
| [`src/rhi/`](src/rhi/) | Bindless Vulkan command planning: buffer device addresses, double-buffered upload ring, GPU scene mirror, visibility buffer. |
| [`src/editor/`](src/editor/) | Malphas Workbench. Never imported by runtime code. |
| [`shaders/`](shaders/) | Slang sources compiled to 12 validated SPIR-V 1.5 modules (including 2-phase Hi-Z indirect culling and Sirius GI). |
| [`bench/`](bench/) | Reproducible 24-benchmark suite (22 shared ECS + 2 specialized subsystems) against Flecs v4.2.0 and Bevy 0.20.1. |

## Quick Start

Requires [`pixi`](https://pixi.sh/), which provisions Mojo, Clang/LLD, Slang, and Python. Running the engine requires a Vulkan 1.3 driver.

```bash
# Verify: hygiene, C ABI + PAL, standalone libraries, full test suite
pixi run test

# Build shaders and the core library
pixi run build-shaders
pixi run build-editor        # or: pixi run build-player

# Run the Workbench or the standalone player
pixi run run-editor
pixi run run-player

# Run the ECS benchmark suite (add --perf for hardware counters)
python3 bench/run_all.py --full
```

Cross-compilation targets:

- **Linux / macOS:** `pixi run build-editor`, `pixi run build-player` → `libmalphas_core.so` / `.dylib`.
- **Windows x64:** `pixi run build-win64` → `malphas_core.dll`, hosted by `pal/pal_win32.c`.
- **Android arm64 (API 31+):** `pixi run build-android` → PIC object linked with `pal/pal_android.c`.

## Documentation

| Document | Covers |
| :--- | :--- |
| [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) | Layer graph, C ABI, Planar ECS, VFS, RHI, Sirius GI, UI and Workbench. |
| [`docs/NAMING_GUIDE.md`](docs/NAMING_GUIDE.md) | Library names, symbol prefixes, Mojo idioms, versioning rules. |
| [`docs/ENGINEERING_STANDARDS.md`](docs/ENGINEERING_STANDARDS.md) | File-size budgets, isolation rules, cache and transfer discipline, memory arenas, sanitizers. |
| [`docs/ROADMAP.md`](docs/ROADMAP.md) | Shipped baseline, planned milestones, exit gates, dependency policy. |
| [`bench/RESULTS.md`](bench/RESULTS.md) | Benchmark results, hardware, and methodology. |

## Contributing

See [`CONTRIBUTING.md`](CONTRIBUTING.md). Automated contributors must also follow [`AGENTS.md`](AGENTS.md).

## License

Dual-licensed under either of:

- **MIT License** ([`LICENSE-MIT`](LICENSE-MIT))
- **Apache License, Version 2.0** ([`LICENSE-APACHE`](LICENSE-APACHE))

at your option.
