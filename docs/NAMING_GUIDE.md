# Naming Guide

Canonical names for libraries, modules, symbols, files, and documentation in Malphas. When in doubt, prefer the longer descriptive name over a short opaque one. Rules marked **(gated)** are enforced by `scripts/check_hygiene.py` (`[5/6] Clean Nomenclature Gate`).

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
| `malphas_physics` | `packages/physics/` | **SoA Physics** | `physics_*` | SoA rigid bodies, sleeping islands, sub-stepped soft contacts, raycasts. |
| `malphas_animation` | `packages/animation/` | **Skeletal Animation & IK** | `skeleton_*`, `anim_*` | Bind/IBM skeletons, SoA clips, pose blending, root motion, state machine, Two-Bone & LookAt IK. |
| `malphas_nav` | `packages/nav/` | **Navigation** | `nav_*` | Walkable grid, terrain heights, dynamic obstacles, A* paths, crowd steering. |
| `malphas_hud` | `packages/hud/` | **Game HUD** | `draw_*`, `hud_*` / type-led | Anchored 2D layout, bars, minimap, world markers, 5x7 ASCII text. |
| `malphas_tween` | `packages/tween/` | **Motion Tweening** | *(type-led: `TweenPool`, `Spring*`, `ease_*`)* | Easing curves, damped springs, tween pool, timeline, time scale. |
| `malphas_foley` | `packages/foley/` | **Foley Synthesis** | *(type-led: `Foley*`)* | Procedural footsteps, jumps, landings, thuds and chimes with wall occlusion, one mono signal per voice. |
| `malphas_behavior` | `packages/behavior/` | **Behavior Trees & Utility AI** | *(type-led: `Bt*`, `Blackboard`, `UtilitySelector`)* | Shared behavior trees, per-agent state, typed blackboards, utility scoring. |
| `malphas_net` | `packages/net/` | **Rollback and Snapshot Replication** | *(type-led: `BitWriter`, `RollbackSession`, `NetLink`, `snapshot_*`)* | Bit streams, snapshot deltas, interest areas, input rollback, packet links (no socket I/O). |
| `malphas_procgen` | `packages/procgen/` | **Procedural Generation** | *(type-led: `Heightfield`, `Spline3D`, `*_noise`)* | Seeded noise, terrain heightfields, splines, blue-noise scatter. |
| `malphas_audio` | `modules/audio/` | **Audio Bridge** | `audio_*` | The only spatializer and mixer: 64 tone, 64 foley and 16 modal impact voices, FDTD room IR calibration. |
| `malphas_rhi` | `modules/renderer/` | Malphas RHI | `rhi_*` | Vulkan command planning, GPU scene mirror. |
| `scene` | `modules/scene/` | Scene Module | `scene_*`, `rhi_*` (component registration), `ecs_*` (role and mesh references) | Lights, materials, cameras, environment and prefabs on the ECS. |
| `anim_runtime` | `modules/anim_runtime/` | Anim Runtime Module | `skin_*` | Skin slots, animation graph, `SceneAnimator` sync. |
| `sim_runtime` | `modules/sim_runtime/` | Sim Runtime Module | `sim_*`, `replay_*` | Project lifecycle of Play and the Player, HUD and sound queues, replay. |
| `hud_overlay` | `modules/hud_overlay/` | HUD Overlay Module | `hud_draw_*` | `HudQuad` lists drawn with the UI pass. |
| `gameplay` | `modules/gameplay/` | Gameplay Module | *(type-led: `SpringArm*`, `Trigger*`, `JumpAssist`)* | Camera rig, trigger volumes, checkpoints, collectibles, jump timing. |
| `malphas_pal` | `pal/` | Malphas PAL | `malphas_*` (exported ABI), `pal_*`, `vk_*` (internal) | OS windowing, input, threads, file I/O, Vulkan backend. |
| — | `runtime/workbench/` | **Malphas Workbench** | `editor_*`, `undo_*`, `pie_*` | Editor shell; never linked into player builds. |

- The global-illumination system is always **Sirius** (Sirius GI). Legacy codenames and misspellings are rejected. **(gated)**
- Write product names exactly as above in prose: "Planar ECS", "Sirius GI", "Malphas Workbench". Do not invent alternates ("the new ECS", "GI system").

## 2. Symbols

| Kind | Style | Example |
| :--- | :--- | :--- |
| Functions, variables, fields, modules | `snake_case` | `ecs_spawn_batch_from_buffers`, `frame_index`, `scene_fmt.mojo` |
| Structs and traits | `PascalCase` | `PlanarView`, `LightGuideCell`, `AccessMarker` |
| Compile-time constants | `UPPER_SNAKE_CASE` via `comptime` | `comptime TILE_WIDTH: Int = 8` |
| C ABI types (`pal/*.h`) | `Malphas` + `PascalCase` | `MalphasHostTable`, `MalphasFrameState` |
| C ABI constants and macros | `MALPHAS_` + `UPPER_SNAKE_CASE` | `MALPHAS_KEY_ESC`, `MALPHAS_JOB_POOL_MAX_THREADS` |
| Shader entry points | `vs_*`, `fs_*`, `cs_*` | `cs_sirius_update`, `vs_ui` |

- Use `mecs_*`, `mphys_*`, and `mnav_*` for the C11 SDK, and `malphas-ecs`, `malphas-physics`, and `malphas-nav` for pkg-config.
- **Prefix by owner.** Public free functions carry their library prefix (`ecs_`, `ui_`, `sirius_`, `rhi_`, `vfs_`/`mpak_`/`mscene_`). Exported C ABI symbols use `malphas_`.
- **Name the unit or layout when it matters.** Sizes and layouts are part of the name only when they are part of the contract: `FramePushConstants128`, `LightGuideBucket128`, `Aabb32`, `CompMask256`.
- **No opaque abbreviations.** Do not use `Mgr`, `Manager`, `Util`, `Helper`, `Misc`, `FS`, `Tmp`, or `Data2`. Use what the thing does: `AssetRegistry`, not `AssetMgr`; `vfs`, not `FS`. Established domain acronyms (`SoA`, `AABB`, `BDA`, `SDF`, `MTSDF`, `PIE`, `DAG`, `LRU`, `EMA`, `MIS`) are allowed.
- **No version or age suffixes.** Identifiers never end in `_v2`, `_v5`, `_new`, `_old`, `_tmp`, or `_legacy`. Replace the old symbol instead of adding a sibling. **(gated for `_vN`)**
- **Qualifiers describe the algorithm, not its speed.** Prefer `_approx`, `_minimax`, `_simd`, `_tile` to `_fast`. Existing `_fast` names (`sincos_tile_fast`) are kept for API stability; do not add new ones.
- **Format magics and version fields are data, not names.** `"MSCENE01"`, `"MALPSNAP"`, and `SNAPSHOT_VERSION` encode on-disk format revisions and are allowed.

## 3. Mojo Idioms (Mojo 1.3.0+)

- Declare constants and compile-time parameters with `comptime`; never `alias`.
- Use `comptime assert size_of[T]() == N` for every layout contract.
- Use `mut`, `out`, `read`, and `deinit` argument conventions; never the legacy `inout`, `borrowed`, or `owned`.
- Reflect with `std.reflection.reflect` (as in `PlanarSchema[T]`); never hand-maintain parallel field tables.
- Use Mojo ecosystem terminology (**package**, `.mojoc`) everywhere — never Rust/Cargo packaging terms. **(gated)**
- Keep Python interop, OS stdlib I/O and `parallelize` out of `packages/`, `modules/` and `runtime/`. Reach platform services through the [host ABI](ARCHITECTURE.md#2-cross-platform-pal-and-binary-abi).

## 4. Files and Directories

- Keep each local library in its own directory under `packages/`. Public facades include `packages/ecs/world.mojo`, `packages/sirius/sirius.mojo` and `packages/vfs/vfs.mojo`. The external UI facade is `deps/stolas/src/ui/ui.mojo`.
- Name files after what they contain (`world_snapshot.mojo`, `vk_renderer.c`), never after a version, milestone, or date (`*_v2.mojo`, `*_new.c`, `test_<milestone>_*.mojo`).
- Tests are named for the library or behavior they cover: `tests/test_ecs_standalone.mojo`, `tests/test_subsystems.mojo`.

## 5. Documentation and Comments

- Concise technical English. Describe what the code does and the contract it holds, not its history.
- **No internal version labels** (`<Subsystem> vN`, e.g. "ECS vN" or "Snapshot vN") and **no devlog milestone labels or codenames** in code, shaders, tests, scripts, or docs. **(gated)** Forward-looking milestones live only in [`ROADMAP.md`](ROADMAP.md).
- Keep external tool and standard versions explicit when relevant. Take tool versions from [Pixi](../pixi.toml) and benchmark dependency versions from the [harness](../bench/README.md#cpu-comparison).
- Avoid marketing adjectives and style comparisons. Link numeric performance claims to the matching [benchmark report](../bench/README.md) and identify the workload.
