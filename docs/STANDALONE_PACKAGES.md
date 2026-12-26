# Standalone Mojo Packages and SDK

Malphas ships 17 standalone Mojo 1.3.0 packages that compile and run with zero dependency on the editor, runtime hosts, Vulkan, Python, or OS stdlib I/O. Every package is checked in isolation by `pixi run test-standalone` (at `-O0` and `-O3` with `--Werror`) and exported as compiled `.mojoc` libraries and a source archive by `pixi run build-packages`.

Three packages (`ecs`, `physics`, and `nav`) also export freestanding C11 shared libraries (`libmalphas_ecs.so`, `libmalphas_physics.so`, and `libmalphas_nav.so`) with C11, Python (NumPy/ctypes/DLPack), and Rust bindings in [`sdk/`](../sdk/README.md). The ECS and physics C ABI also builds to standalone WebAssembly (`wasm32`) via [`sdk/wasm/`](../sdk/wasm/README.md).

## Package Catalog (17 Packages)

### Core Data and Math

| Package (`import`) | Source | Requires | Guide | Targets | Scope |
| --- | --- | --- | --- | --- | --- |
| `malphas_math` (`math`) | [`packages/math/`](../packages/math/) | none | [README](../packages/math/README.md) | Mojo | Vectors, quaternions, `Mat3x4`, `Mat4f`, 8-lane SIMD tiles, octahedral/RGB9E5 packing |
| `malphas_ecs` (`ecs`) | [`packages/ecs/`](../packages/ecs/) | `math` | [README](../packages/ecs/README.md) | Mojo, C11, Python, Rust, WASM | Planar SoA slabs, origin-tracked `World`/`Query`/`Commands`, DAG schedules, plugins/states, snapshots |
| `malphas_vfs` (`vfs`) | [`packages/vfs/`](../packages/vfs/) | none | [README](../packages/vfs/README.md) | Mojo | MPAK archives, binary `.mscene` scenes and prefab overrides, `AssetRegistry`, typed `AssetServer` |
| `malphas_input` (`input`) | [`packages/input/`](../packages/input/) | none | [`packages/input/`](../packages/input/) | Mojo | Actions, modifier chords, context priority, axes, deterministic FNV-64 `ReplayStream` |

### Simulation, Navigation and Gameplay

| Package (`import`) | Source | Requires | Guide | Targets | Scope |
| --- | --- | --- | --- | --- | --- |
| `malphas_physics` (`physics`) | [`packages/physics/`](../packages/physics/) | `math` | [README](../packages/physics/README.md) | Mojo, C11, Python, Rust, WASM | SoA 3D rigid bodies, convex hulls, static triangle meshes, CCD, joints, character controller, `VectorizedWorld` |
| `malphas_animation` (`animation`) | [`packages/animation/`](../packages/animation/) | `math` | [README](../packages/animation/README.md) | Mojo | Skeletons/IBM, SIMD skinning, 1D/2D blendspaces, inertialization, state machine, 2-bone/look-at IK, ragdoll blending, XPBD cloth |
| `malphas_nav` (`nav`) | [`packages/nav/`](../packages/nav/) | `math` | [README](../packages/nav/README.md) | Mojo, C11, Python, Rust | Walkable grid baked from AABBs and terrain heights, dynamic obstacles, integer A* with string pulling, caller-owned crowd avoidance |
| `malphas_behavior` (`behavior`) | [`packages/behavior/`](../packages/behavior/) | `math` | [README](../packages/behavior/README.md) | Mojo | Shared flat behavior trees with per-agent runtime and halt notifications, typed blackboards, utility scoring |
| `malphas_tween` (`tween`) | [`packages/tween/`](../packages/tween/) | `math` | [README](../packages/tween/README.md) | Mojo | Easing curves, closed-form damped springs, fixed-capacity `TweenPool`, timelines, hit stop and slow motion |
| `malphas_net` (`net`) | [`packages/net/`](../packages/net/) | `math` | [README](../packages/net/README.md) | Mojo | Bit reader/writer, quantized entity delta snapshots, interest areas, input rollback, packet links with selective ACKs (no socket I/O) |
| `malphas_procgen` (`procgen`) | [`packages/procgen/`](../packages/procgen/) | `math` | [README](../packages/procgen/README.md) | Mojo | Seeded PCG32, SIMD gradient/simplex/value/Worley noise, fractals, heightfields, Catmull-Rom splines, Poisson scatter |

### Audio, HUD and Rendering Foundations

| Package (`import`) | Source | Requires | Guide | Targets | Scope |
| --- | --- | --- | --- | --- | --- |
| `malphas_foley` (`foley`) | [`packages/foley/`](../packages/foley/) | `math` | [README](../packages/foley/README.md) | Mojo | Zero-heap 64-voice mono procedural foley synthesizer with occlusion filtering |
| `malphas_hud` (`hud`) | [`packages/hud/`](../packages/hud/) | `math` | [README](../packages/hud/README.md) | Mojo | Renderer-agnostic anchored HUD layout, bars, minimap, world markers and 5x7 ASCII text as a quad list |
| `malphas_render_graph` (`render_graph`) | [`packages/render_graph/`](../packages/render_graph/) | none | [`packages/render_graph/`](../packages/render_graph/) | Mojo | Pass dependency compiler, reader-stage barriers and transient resource aliasing |
| `malphas_sirius` (`sirius`) | [`packages/sirius/`](../packages/sirius/) | `math` | [`packages/sirius/`](../packages/sirius/) | Mojo | ReSTIR reservoirs, spatiotemporal denoising, light guiding and SDF clipmap helpers |
| `stolas_ui` (`ui`) | [Stolas](https://github.com/calinrus-dev/stolas) (`deps/stolas/src`) | none | [`docs/ARCHITECTURE.md`](ARCHITECTURE.md) | Mojo | SDF UI primitives, layout, clipping and tool widgets (submodule) |
| `phoenix_audio` (`phx_audio`) | [Phoenix](https://github.com/calinrus-dev/phoenix) (`deps/phoenix/src`) | none | [`docs/ARCHITECTURE.md`](ARCHITECTURE.md) | Mojo | FOA/HRTF spatializer, modal synthesis, FDTD room response and true-peak limiter (submodule) |

## Layering and Dependency Graph

Import rules are enforced by `scripts/check_hygiene.py` and `scripts/check_standalone_packages.py`:

```text
Layer 0 (no internal dependencies):
  math, vfs, input, render_graph, ui (Stolas), phx_audio (Phoenix)

Layer 1 (depends only on math):
  ecs, physics, animation, sirius, nav, hud, tween, foley, behavior, net, procgen

Forbidden inside all packages/:
  modules/*, runtime/*, pal/*, Python interop, OS stdlib I/O
```

Current runtime adoption note: `math`, `ecs`, `vfs`, `input`, `physics`, `animation`, `sirius`, `ui`, `phx_audio`, `foley`, `hud`, `tween`, `nav` (`NavGrid`/`nav_find_path`), and `behavior` are wired into engine modules or the playable slice (`samples/playable_slice/`). `net`, `procgen`, `NavCrowd` (inside `nav`) and `AssetServer` (inside `vfs`) are verified by their standalone test suites and C SDK tests where applicable, and do not have an engine-runtime consumer yet. Neither does `render_graph`: only tests build the frame graph of `modules/renderer/graph.mojo`, and the renderer compiles its own in `pal/vk_graph.c`.

## Consuming Packages

### From Mojo

```bash
# Run isolated compilation and unit tests across all 17 packages
pixi run test-standalone

# Build .mojoc artifacts and the standalone source archive
pixi run build-packages
pixi run mojo run -I dist/packages tests/test_input_standalone.mojo
```

`.mojoc` binary artifacts match the exact Mojo compiler version that built them (`1.3.0`). For cross-version source consumption, extract `dist/malphas-libs-src-<version>.tar.gz` and pass `-I <extracted>/malphas-libs`.

### From C11, Python and Rust (C ABI SDK)

```bash
# Build and test libmalphas_ecs.so, libmalphas_physics.so, and libmalphas_nav.so
pixi run test-sdk

# Build the relocatable Linux x86-64-v3 SDK archive
pixi run package-sdk
```

Headers live in [`sdk/include/`](../sdk/include/) (`malphas_ecs.h`, `malphas_physics.h`, `malphas_nav.h`), with C11, Python, and Rust examples in [`sdk/README.md`](../sdk/README.md). Every SDK library uses caller-owned memory or an explicit create/destroy contract (`mphys_world_required_bytes`, `mnav_grid_required_bytes`, `mnav_crowd_required_bytes`).

### From WebAssembly (`wasm32`)

```bash
pixi run test-wasm
```

[`scripts/build_wasm.py`](../scripts/build_wasm.py) builds the freestanding ECS and physics C ABI to a zero-import `wasm32` module and runs the unmodified C SDK tests inside Node. See [`sdk/wasm/README.md`](../sdk/wasm/README.md).

### Zero-Copy Batched Physics for Python, NumPy, DLPack and RL

`packages/physics` includes `VectorizedWorld` for stepping `N` independent physics worlds over contiguous caller-readable observation, action, and reset-mask arrays. [`examples/sim_batch/`](../examples/sim_batch/README.md) packages `VectorizedWorld` plus per-environment ECS episode state into `libsim_batch.so` and exposes zero-copy NumPy (`__array_interface__`) and DLPack 1.0 (`__dlpack__`) views:

```bash
pixi run test-physics-batch
pixi run test-sim-batch
```

```python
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

All three buffers are 64-byte aligned, C-contiguous, and share the exact pointer owned by `libsim_batch.so` (`data_ptr == asarray.ctypes.data == from_dlpack.ctypes.data`, verified at `N=1024`). `step` and `reset` overwrite `obs` in place, so copy any rows you retain across steps.

## Measured Datacenter Standalone Performance

Measurements below were collected on a single datacenter host (`AMD EPYC 9B45`, 8 physical cores pinned to `16..23`, Linux x86-64, Mojo `1.3.0`, `-O3 --Werror`) on `2026-12-25`. The [README](../README.md#benchmarks) lists the local desktop runs (`i7-12700H`) of the ECS and rigid-body rows. The `VectorizedWorld` throughput was not repeated there.

| Workload | Commit | Command | Result | Disclosed Limits |
| --- | --- | --- | --- | --- |
| Planar ECS (23 shared cases, safe generic user API) | `72a1595` | `taskset -c 16-23 pixi run --frozen python3 bench/run_all.py --engines malphas,flecs,bevy --trials 18 --seed 0 --skip-build --no-write` | Lower median on `21/23` vs Bevy `0.20.1` and `15/23` vs Flecs `4.2.0` (`24/24` checksums PASS) | Slower than Flecs on `8/23` cases (`02_batch_insert_10k`, `03_simple_iter_10k`, `05_heavy_math_10k`, `09_random_lookup_10k`, `10_parallel_iter_64k`, `15_scale_iter_100k`, `16_scale_parallel_250k`, `21_complex_entity_24comp_hot_cold_50k`) and slower than Bevy on `2/23` (`03_simple_iter_10k`, `04_frag_iter_26x64`) |
| 3D Rigid-Body Physics (1T and 8T) | `72a1595` | `taskset -c 16-23 bench/build/physics/scenes -r 18` (1T) and `-t 8 -r 6` (8T) | `1000 Boxes` `2.371 ms` (1T) / `0.635 ms` (8T); `2000 Pit` worst-step `3.092 ms` (avg `2.822 ms` 1T / `0.952 ms` 8T); `870 Net` `0.634 ms` (1T, `0.028 mm` worst-joint error); `1T == 8T` bit-identical (`1.000`) | 40-box column topples (`12311 mm` drift vs Box3D `433.6 mm`, Rapier `433.8 mm`); 8T single-island `870 Net` (`0.616 ms`) is slower than Box3D (`0.191 ms`), Rapier (`0.208 ms`), Jolt (`0.271 ms`), and PhysX (`0.298 ms`) |
| `VectorizedWorld` batched physics | `a81f58a` (merged `#506`) | `pixi run test-physics-batch` + 1T/8T throughput harness | `N=64`: `294,308` (`7.87x`), `N=256`: `295,406` (`7.94x`), `N=1024`: `284,898` env-steps/s (`7.99x`), `1T == 8T` bit-identical | 1 env-step = 10 dynamic bodies + ground (`46` contacts/world); ~1.1 MiB per environment in `examples/sim_batch/` |
| `libmalphas_nav.so` C ABI | `1bb10d2` (merged `#507`) | `pixi run test-sdk` | `33.1 KiB` shared library, `13` C-ABI exports, `0` internal heap allocations (`memset`-only runtime symbol whitelist) | Caller allocates grid, scratch, path, and crowd buffers; `NavCrowd` stops agents touching `NAV_MAX_NEIGHBORS` until neighbors clear |

## API Stability

See [`docs/API_POLICY.md`](API_POLICY.md) for what constitutes a public symbol, how `scripts/check_invariants.py` (`API-001`) checks changes against `origin/main`, and how breaking changes are recorded in [`docs/migration.d/`](migration.d/). [`docs/MIGRATION.md`](MIGRATION.md) collects them per release.
