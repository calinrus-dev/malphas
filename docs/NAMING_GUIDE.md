# Naming Guide

Canonical names for libraries, modules, symbols, files, and documentation in Malphas Engine. When in doubt, prefer the longer descriptive name over a short opaque one. Rules marked **(gated)** are enforced by `scripts/check_hygiene.py` (`[5/5] Clean Nomenclature Gate`).

---

## 1. Libraries and Subsystems

| Library | Path | Product name | Symbol prefix | Scope |
| :--- | :--- | :--- | :--- | :--- |
| `malphas_math` | `packages/math/` | Malphas Math | *(type-led: `QuatTile`, `aabb_*`, `clarberg_*`)* | `W = 8` SIMD math, floating origin, octahedral mapping, `RGB9E5`. |
| `malphas_ecs` | `packages/ecs/` | **Planar ECS** | `ecs_*` (`slab_*`, `spatial_*`, `anim_*`, `relation_*` internally) | Entities, archetypes, planar SoA storage, scheduling, snapshots. |
| `malphas_vfs` | `packages/vfs/` | **Pack & Scene Archive** | `vfs_*`, `mpak_*`, `mscene_*`, `asset_*` | `.mpak` archives, `AssetRegistry`, `.mscene` scenes. |
| `malphas_input` | `packages/input/` | **Action/Axis Input** | `input_*` | Context-layered input maps, chords, 1D/2D axes, buffering, rebinding. |
| `stolas_ui` *(external)* | `deps/stolas/src/ui/` | **GPU-Agnostic SDF UI** | `ui_*` | Layout, widgets, themes, SDF primitive emission (via `deps/stolas`). |
| `phoenix_audio` *(external)* | `deps/phoenix/src/phx_audio/` | **Phoenix Spatial Audio** | `phx_*` / type-led | Zero-heap FOA/HRTF DSP, modal/waveguide synth, FDTD, true-peak limiter (via `deps/phoenix`). |
| `malphas_render_graph` | `packages/render_graph/` | **Declarative Render Graph** | `rg_*` | Pure Vulkan 1.3 `synchronization2` DAG compiler, barrier synthesis, transient aliasing. |
| `malphas_sirius` | `packages/sirius/` | **Sirius GI** | `sirius_*`, `sdf_*` | Radiance cache, ReSTIR DI/PT, denoiser, Global SDF Clipmap. |
| `malphas_physics` | `packages/physics/` | **SoA Physics** | `physics_*` | 64B Planar SoA rigid bodies, sleeping islands, Sequential Impulse, raycasts. |
| `malphas_animation` | `packages/animation/` | **Skeletal Animation & IK** | `skeleton_*`, `anim_*` | Bind/IBM skeletons, SoA clips, pose blending, root motion, state machine, Two-Bone & LookAt IK. |
| `malphas_audio` | `modules/audio/` | **Audio Bridge** | `audio_*` | 64-voice spatial audio world, PIE modal contacts, FDTD room IR calibration. |
| `malphas_rhi` | `modules/renderer/` | Malphas RHI | `rhi_*` | Vulkan command planning, GPU scene mirror. |
| `malphas_pal` | `pal/` | Malphas PAL | `malphas_*` (exported ABI), `pal_*`, `vk_*` (internal) | OS windowing, input, threads, file I/O, Vulkan backend. |
| — | `runtime/workbench/` | **Malphas Workbench** | `editor_*`, `undo_*`, `pie_*` | Editor shell; never linked into player builds. |

- The global-illumination system is always **Sirius** (Sirius GI). Legacy codenames and misspellings are rejected. **(gated)**
- Write product names exactly as above in prose: "Planar ECS", "Sirius GI", "Malphas Workbench". Do not invent alternates ("the new ECS", "GI system").

## 2. Symbols

| Kind | Style | Example |
| :--- | :--- | :--- |
| Functions, variables, fields, modules | `snake_case` | `ecs_spawn_batch_pos_vel`, `frame_index`, `scene_fmt.mojo` |
| Structs and traits | `PascalCase` | `PlanarView`, `LightGuideCell`, `AccessMarker` |
| Compile-time constants | `UPPER_SNAKE_CASE` via `comptime` | `comptime FRAMES_IN_FLIGHT = 2` |
| C ABI types (`pal/*.h`) | `Malphas` + `PascalCase` | `MalphasHostTable`, `MalphasFrameState` |
| C ABI constants and macros | `MALPHAS_` + `UPPER_SNAKE_CASE` | `MALPHAS_KEY_ESC`, `MALPHAS_MAX_THREADS` |
| Shader entry points | `vs_*`, `fs_*`, `cs_*` | `cs_sirius_update`, `cs_sirius_denoise`, `vs_ui` |

- Use `mecs_*` and `mphys_*` for the external C11 SDK. A `View` borrows storage from its world. A `required_bytes` query includes alignment and control storage.
- **Prefix by owner.** Public free functions carry their library prefix (`ecs_`, `ui_`, `sirius_`, `rhi_`, `vfs_`/`mpak_`/`mscene_`). Exported C ABI symbols use `malphas_`.
- Use `malphas_android_*` for Android host functions. Keep Player exports platform-independent (`malphas_init`, `malphas_tick`, `malphas_shutdown`).
- **Name the unit or layout when it matters.** Sizes and layouts are part of the name only when they are part of the contract: `FramePushConstants128`, `LightGuideBucket128`, `Aabb32`, `CompMask256`.
- In the Player ABI, `reload` preserves an existing world. A fresh restart means `shutdown` followed by `init`.
- **No opaque abbreviations.** Do not use `Mgr`, `Manager`, `Util`, `Helper`, `Misc`, `FS`, `Tmp`, or `Data2`. Use what the thing does: `AssetRegistry`, not `AssetMgr`; `vfs`, not `FS`. Established domain acronyms (`SoA`, `AABB`, `BDA`, `SDF`, `MTSDF`, `PIE`, `DAG`, `LRU`, `EMA`, `MIS`) are allowed.
- **No version or age suffixes.** Identifiers never end in `_v2`, `_v5`, `_new`, `_old`, `_tmp`, or `_legacy`. Replace the old symbol instead of adding a sibling. **(gated for `_vN`)**
- **Qualifiers describe the algorithm, not its speed.** Prefer `_approx`, `_minimax`, `_simd`, `_tile` to `_fast`. Existing `_fast` names (`sincos_tile_fast`) are kept for API stability; do not add new ones.
- Use `--headless-check` for a PAL probe, `--check-player` for the POSIX Player lifecycle and `--headless-render` for GPU rendering without a window.
- **Format magics and version fields are data, not names.** `"MSCENE01"`, `"MALPSNAP"`, and `SNAPSHOT_VERSION` encode on-disk format revisions and are allowed.

## 3. Mojo Idioms (Mojo 1.2.0+)

- Declare constants and compile-time parameters with `comptime`; never `alias`.
- Use `comptime assert size_of[T]() == N` for every layout contract.
- Use `mut`, `out`, `read`, and `deinit` argument conventions; never the legacy `inout`, `borrowed`, or `owned`.
- Reflect with `std.reflection.reflect` (as in `PlanarSchema[T]`); never hand-maintain parallel field tables.
- Use Mojo ecosystem terminology (**package**, `.mojoc`) everywhere — never Rust/Cargo packaging terms. **(gated)**
- No Python interop, OS stdlib I/O, or `parallelize` in `src/`. All platform services go through `MalphasHostTable` / `MalphasHostIoTable`.

Benchmark fields use `_us` for per-pass microseconds and `_ms` for frame milliseconds. Label rates derived from GPU pass sums as GPU FPS equivalents.

## 4. Files and Directories

- One library per directory under `src/`; the facade file matches the library (`packages/ecs/world.mojo`, `packages/sirius/sirius.mojo`, `packages/vfs/vfs.mojo`; external UI facade at `deps/stolas/src/ui/ui.mojo`).
- Name files after what they contain (`world_snapshot.mojo`, `vk_renderer.c`), never after a version, milestone, or date (`*_v2.mojo`, `*_new.c`, `test_<milestone>_*.mojo`).
- Use `malphas-ecs` and `malphas-physics` as pkg-config names. Their linker names use underscores. Include the CPU baseline in archive names.
- Tests are named for the library or behavior they cover: `tests/test_ecs_standalone.mojo`, `tests/test_subsystems.mojo`.
- **Shader assets.** Keep identical entry points and filenames across platforms. The Android variants live under `build/android-arm64-player/shaders/`.

## 5. Documentation and Comments

Use the glTF sampler names `LINEAR`, `STEP` and `CUBICSPLINE` verbatim in import errors. Include the animation and channel indices so artists can locate unnamed clips.

- Concise technical English. Describe what the code does and the contract it holds, not its history.
- **No internal version labels** (`<Subsystem> vN`, e.g. "ECS vN" or "Snapshot vN") and **no devlog milestone labels or codenames** in code, shaders, tests, scripts, or docs. **(gated)** Forward-looking milestones live only in [`ROADMAP.md`](ROADMAP.md).
- External tool and standard versions are facts and stay explicit: `Vulkan 1.3`, `SPIR-V 1.5`, `C11`, `Mojo 1.2.0`, `glTF 2.0`, `Flecs v4.2.0`, `Bevy 0.20.1`.
- No marketing adjectives ("revolutionary", "blazing", "ultimate") or style-by-association labels ("Swiss-watch", "X-class"). State numbers with their benchmark or test: "19/22 shared ECS benchmarks vs Flecs v4.2.0 and 22/22 vs Bevy 0.20.1 ([`RESULTS.md`](../bench/RESULTS.md))".
