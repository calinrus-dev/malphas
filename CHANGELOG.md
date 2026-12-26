# Changelog

All notable changes to **Malphas** are documented in this file.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and Semantic Versioning.

## [Unreleased]

### Added
- **Tier 0:** imported meshes light and shade with their own shape, stretched ones too. Without ray tracing every mesh stood in as a solid box, so the inside of a building was black. Reflections that leave the screen show the walls and their light. Flat walls pass on the light they get, and a flat lamp shines from its front only. Bounced light and reflections take the color of the surface they come from, where they took a fixed grey. The Golden Master mean rises from 21.6 to 26.3 dB. The distance field takes 18 MiB of video memory, 12 more.
- **Physics:** convex hulls, collision layers, and snapshots that go back to a moment with the same bits. A step splits over the threads of the host. Joints have limits, motors, cones and sliders, and those that close no loop hold loads a thousand times their weight. Bodies, rays and characters collide with static triangle meshes.
- **ECS:** `ecs_set_rotation` turns an entity about any axis, and children with a basis (`ecs_add_basis`) inherit the rotation and the scale of their parent.
- **C SDK:** 61 functions for components, change tracking, relations, prefabs, world settings, fixed steps and queries. Existing structs and ABI versions do not change.
- **Navigation SDK:** `libmalphas_nav` finds paths on a grid and steers crowds from C11, Python and Rust, inside buffers of the caller.
- **Batched worlds:** `examples/sim_batch/` steps parallel physics worlds from Python through NumPy and DLPack arrays that share the memory of the library.
- **Colliders:** in Play and in the player, spheres roll as balls and tall spheres stand as capsules. A Collider component sets the shape, size, friction, restitution and mass of an object, or takes it out of the collisions.
- **Workbench:** objects turn about their three axes, with rings in the viewport, degrees in the inspector and `set_rotation` for agents. What hangs from an object turns with it. Reparenting and grouping keep the rotation.
- **Workbench:** a recovery copy beside each scene, offered in a banner after a crash.
- **Projects:** `pak=` in `malphas.project` names a scene pack that `malphas pack` ships with the game.
- **Navigation:** `packages/nav` bakes a walkable grid from boxes, finds paths and steers crowds around each other. It depends only on `math` and works in memory that the caller owns.
- **HUD:** `packages/hud` builds bars, a minimap, world markers and bitmap text as a list of quads that any renderer can draw. It depends only on `math`. A project draws up to 512 quads through `sim_hud(world)`. The Player shows them over the frame and Workbench inside the viewport.
- **Project sounds:** systems queue foley and strikes on metal, stone, wood or glass through `sim_cues(world)`, up to 32 per tick. Play and the Player place them in the spatial mix.
- **Foley:** `packages/foley` is a standalone library that synthesizes footsteps, jumps, landings, wall thuds and pickup chimes, up to 64 at a time and with walls in between. `audio_play_foley` places them in the spatial mix of the engine.
- **Behavior:** `packages/behavior` is a standalone library for game AI: behavior trees that many agents share and that report the actions they cancel, typed blackboards, and utility scores with response curves and hysteresis.
- **Networking:** `packages/net` packs entity snapshots as deltas, selects the entities near a viewer and rolls back mispredicted inputs, also those that arrive while their frame runs. It depends only on `math`, and the caller sends the packets.
- **Procedural generation:** `packages/procgen` has seeded noise and fractals, terrain with height and normal queries, splines sampled by distance, and Poisson-disk scatter. It depends only on `math` and works in memory that the caller owns.

### Changed
- **Physics:** `physics_step` solves contacts and joints together in substeps, with friction cones, persistent contacts and sleeping islands. Most scenes cost 2.3 to 4 times more than before and dense piles of small bodies a fifth. `cell_size` is gone from `physics_world_init*`, and `PhysicsEvent.pad0` is now `began`.
- **Animation:** `RootMotionDelta` is in the frame of the root at the start of the step. Transitions play only the target clip and decay the offset to the pose on screen. One with a trigger and an exit time needs both, and keeps the trigger until the exit.
- **ECS:** `despawn`, `remove`, `load_snapshot`, `flush_commands` and `insert` of a new component refuse while a query loop is alive. They moved rows under it, and a loop that despawned its entities skipped most of them. The callbacks of `each_slab`, `each_slab_ctx` and `par_each_slab` count as query loops too. A row, tile, slab or span used after a call that takes a mutable `World` no longer compiles: take `world.commands()` before the loop and flush after it. `StorageOrigin[origin_of(world)]` replaces `origin_of(world)` in the type of a kept span. `ecs_world_reset` keeps entity generations, so ids after a reset are not those of a new world. `Schedule` is movable and no longer trivially copyable. `add_system` registers a component that the world does not know. A component or resource type that owns memory no longer compiles, and `add_relation[ChildOf]` sets the parent of the hierarchy. Calls that fill a buffer of the caller take `Span[mut=True, ...]`, where they wrote through a read-only one.
- **Golden Master:** scenes are lit like their references, so the figures do not compare with those of 0.1.0.
- **Sky and exposure:** the sky on screen is the one that lights and reflects. It was twice as bright as its light, so it is now darker and lit surfaces stay as they were. Automatic exposure follows dim scenes up to 4 stops, where it stopped after 1.
- **macOS:** CI no longer builds or tests it.
- **Builds:** host cores and packed projects target `x86-64-v3`. `clang` and `llvm-tools` need version 23.
- **C SDK:** `mecs_despawn` and `mphys_despawn_body` return -2 for a stale handle, a failed `mecs_spawn` returns `MECS_INVALID_ENTITY`, and invalid physics queries return -1.
- **Workbench:** Open refuses while the scene has unsaved changes, and Save refuses if the file changed on disk.

### Fixed
- **Tier 0:** walls and floors made of boxes and spheres keep out the sky, the sun and lamps at any distance. Without ray tracing they stopped nothing beyond 30 m from the camera, and a thin wall close to a lamp let its light through. Imported meshes of other shapes and objects outside the scene pack still block nothing beyond 30 m.
- **Projects:** a systems library built from other engine sources is refused when the physics world, the HUD or the sound queue differ. Only the sizes of the ECS world and the input map counted, so it read the wrong memory. The Player logs the refusal, where it went on without systems and said nothing.
- **Play and player:** bodies tip over and roll on screen, and the parts of an object turn with it. They were drawn upright whatever the simulation did.
- **Voxels:** edits far apart in one frame copy and update only what changed. Two in a world of a million took 0.7 ms of GPU time and a copy of 32 MiB.
- **Physics:** long rays, rays at the shared edges of a mesh and capsule sweeps against turned boxes hit where they should. Spinning bodies stop at thin walls, a fast top stays up, and a crowd of impacts adds no energy. Joined bodies stay together when one of them hits the floor. A thrown body no longer falls asleep in the air under weak gravity, and the spin of a ball no longer depends on what an empty slot of its world holds.
- **Math:** octahedral, RGB9E5, inverse and projection helpers at small scales and range edges, equal on CPU and GPU.
- **Input:** F5 starts and stops Play in the Workbench. Keys held while the window loses focus are released on every platform.
- **Input replay:** a modifier released without another event is recorded.
- **Render graph:** the first use of reused transient memory waits for the resource that held it before.
- **Sirius GI:** surfaces off the screen light the visible ones over several bounces. The Golden Master means rise from 25.5 to 28.4 dB with ray tracing and from 20.1 to 21.6 dB without. Reuse counts samples that found no light, so it no longer brightens shadowed regions. Emissive shadow rays end at the light sample. A light in a mirrored instance, or with vertex normals that point to its back, shines from its front face. The SDF clipmap and World Cache follow the camera. Noise in the normals of a flat wall no longer spreads it over up to four World Cache cells. Its probes look in every direction, where they skipped half of them and rooms came out 3 % too bright. In a scene of imported meshes such as Sponza, the light is as settled after 64 frames as it was after 128.
- **Edges and closed rooms:** a pixel at an edge takes the light and shadow of its neighbours instead of an open sky, and an HDRI no longer shines into rooms without windows. A World Cache cell no longer keeps the light of another place when two probes want one slot. Without ray tracing, a ray that skims a wall ends there and no longer sees the sky.
- **Tier 0:** walls thinner than a voxel block light in the SDF clipmap, at least one voxel thick. The Golden Master mean rises from 18.3 to 20.0 dB. A stretched box holds distances in metres along every axis. They came out as many times too short as its longest side has its shortest.
- **Rendering:** invalid barriers, and entities or scene data lost when a table grows or a pack fails to reload. Hidden entities leave the image, and a small window no longer stops the renderer. The view reaches 1,000 m, and an imported mesh no longer vanishes while part of it is in view. The sun angles of the Environment turn the sun. Under an authored sky, fog density 0 draws no haze. Decals, glass and other blended surfaces take the shadow and the bounced light of what is behind them, so they no longer glow in the shade.
- **Play:** scenes keep real time down to 4 fps, colliders follow the entities that a project moves, spawns or despawns, and a jump press is buffered once. The third-person camera and the direction of sounds match the view.
- **Animation:** IK reach and chains, Hermite tangents, root motion over several cycles and clocks that stopped after days. Characters of 129 to 256 joints play the clip they are told to, where they always looped the first one.
- **ECS:** observers that change entities, `Changed[T]` after a row moves, exact snapshots and incomplete hierarchies. A handle from before a reset stays dead, tile loads stay inside the column, and `add_tag` honours `CoreDisabled` and `CorePrefab`. A snapshot finds its runtime components by schema hash, whatever the order in which the world registered them.
- **Audio:** the volume of an impact follows the speed that the lighter body loses, so heavy bodies no longer always strike at full volume. Impact sound banks load with the right layout, survive a reset and ring out. Rooms use their baked reverb time, and a full mixer drops the least audible voice.
- **Hot reload:** scene hooks point at the new core. The watcher notices replaced directories and dropped events.
- **Workbench:** Duplicate copies lights, materials and cameras, Undo keeps the edited object selected, the rotate ring follows the pointer, and a typed value survives a click on another row. Assets drop under the pointer. Pause holds the skeletal pose, and a surface needs a mesh. Animation commands change the entity and can be undone, and the last layout change is saved. Delete and Duplicate act on the whole selection, a second Environment is refused, and the AI panel shows only the settings its provider uses. In a narrow viewport the recovery banner no longer lies under the orientation axes, which took the click.
- **Windows:** games and projects open from folders with any letters, from Windows 10 1903 on.
- **Projects:** `malphas pack` refuses assets that link to files outside the project. `malphas dev` and `malphas play` open the scene of the project. An update compares `third-person` and `voxel` projects with their own template. The `third-person` template drives its avatar with a character controller that collides with the scene, jumps with J and carries a spring-arm camera. Before, the avatar ignored input.
- **Scene files:** a load matches components by schema, so a scene edited over two sessions loads in the Player.
- **Assistant tools:** `read_file` refuses `.env*`, escaped text is decoded, unknown names are refused, and `spatial_view` lists the entities in view first.
- **Hosts:** the Linux host exits when the X server dies. The Win32 host asks before closing, keeps drags that leave the window, releases keys on focus loss, handles Alt+F4 and scales with the display.
- **glTF import:** normal maps without authored tangents are no longer inverted. Bake those packs again. Sparse accessors and shared texture transforms are applied, and a missing image or an oversized mesh stops the bake. A material without textures keeps its factors, and a skinned mesh stays under a moved armature. A primitive keeps only the vertices it uses, so its bounds are its own.
- **Android:** the library is linked with 16 KiB pages. The picture stays upright on a turned screen, a frame lost to an outdated swapchain is drawn again, and a new touch no longer jumps the camera.
- **Window:** a failed swapchain rebuild is tried again on the next frame instead of drawing without one.
- **Packaged games:** the bundles ship the acoustic tables.
- **Windows Player:** the zip has the acoustic tables, and the host finds its files when it starts from another folder.
- **Windows installer:** `install.ps1` leaves a `runtime` folder that is not its own alone, and keeps variables in the user PATH.
- **C SDK:** wrong error values, a plane that launched bodies and a growing world that lost capacity.

## [0.1.0] — 2026-12-21

Initial public preview release of Malphas: a freestanding Mojo 1.3.0 simulation core paired with a C11 Vulkan 1.3 platform layer, 10 standalone libraries, Malphas Workbench, zero-editor Malphas Player, and cross-platform packaging.

### Core, Packages & SDK
- **Mojo 1.3.0 freestanding core:** Strict three-root unidirectional architecture (`packages/` -> `modules/` -> `runtime/`) with zero Python, OS stdlib I/O, or unmanaged FFI inside core Mojo sources, enforced by `scripts/check_hygiene.py`.
- **10 standalone Mojo packages:** `math`, `vfs`, `input`, `render_graph`, `ui` (Stolas), `phx_audio` (Phoenix), `sirius`, `ecs`, `physics`, and `animation`, each verified in isolation (`pixi run test-standalone`) and shipped as `.mojoc` and source archives.
- **Planar ECS & deterministic replay:** Archetype/slab SoA storage, 8-lane SIMD tiles, `AccessSpec` DAG scheduler, prefabs, binary snapshots (`868.2 MB/s` verified roundtrip on Mojo 1.3.0), and freestanding FNV-64 deterministic `ReplayStream` (`packages/input/replay.mojo`).
- **Freestanding C11, Python & Rust SDK:** `libmalphas_ecs.so` and `libmalphas_physics.so` with zero-copy NumPy/ctypes and Rust examples (`sdk/README.md`), explicit caller-sized memory contract, and relocatable Linux x86-64-v3 SDK archives (`pixi run package-sdk`).

### Rendering, Sirius GI & GPU Swarm
- **Vulkan 1.3 Visibility Buffer & Sirius GI:** Bindless visibility rasterization, 2-phase Hi-Z occlusion culling, ReSTIR light guiding, SDF clipmap + hardware `VK_KHR_ray_query` shadows, Punchy AgX tonemapping, TAA, bloom, and glTF 2.0 `MASK` / `BLEND` / transmission / emission / `KHR_lights_punctual` shading.
- **1M-entity GPU Swarm & external voxel hooks:** Dynamic GPU instance buffer growth up to `1,052,672` slots, bit-31 GPU visibility picking, and `MALPHAS_SWARM_MODE_EXTERNAL_VOXEL` (`docs/VOXEL_GPU_SWARM.md`) for GPU-first destructible voxel projects.
- **Headless Lavapipe visual CI:** Automated software-Vulkan visual regression workflow (`docs/VISUAL_TESTING.md`) without duplicating a CPU rasterizer.

### Physics, Animation, Audio & Gameplay
- **Full 3D physics & character dynamics:** SoA rigid-body solver with 3D rotational dynamics, exact OBB/capsule/sphere raycasts/sweeps/overlaps, fixed/distance/explicit-axis hinge joints, and full-capsule character motion (`packages/physics/`).
- **Animation & Phoenix audio:** Skeleton/IBM hierarchy, SIMD skinning, clip state machine (looping, exit-time detection, default clip routing), 2-bone IK, and Phoenix FOA/HRTF spatial audio with modal synthesis, FDTD room response, and verified null/native host audio delivery.
- **Freestanding third-person vertical slice:** Reusable `sim_runtime` gameplay module and Sanctum playable demo (`examples/sanctum_demo/`).

### Workbench, CLI, Packaging & Cross-Platform PAL
- **Malphas Workbench & Player parity:** Lossless `.mscene` save/reopen, DFS scene tree, multi-select, group/align/distribute, 3D transform gizmos, stable authored entity/mesh refs, shared `project_runtime` for Play/Player parity, clean Play audio reset, exact Stop rollback, per-subsystem memory HUD, trace comparator, welcome banner, filterable console, `F5`/`F`/`Ctrl+K` shortcuts, and bilingual command bus / `malphas-ctl` IPC.
- **Native C11 multi-dir `AssetWatcher`:** Non-blocking file watching (`inotify` / `ReadDirectoryChangesW` / POSIX fallback) with ASan/UBSan test coverage for live hot-reload (`docs/HOT_RELOAD.md`).
- **Unified `malphas` CLI & zero-Pixi installers:** `malphas doctor`, `malphas new` (`blank`, `third-person`, `voxel`), `malphas dev`, `malphas play`, and `malphas pack --profile debug|release`, plus `./install.sh` and `scripts/install.ps1` (`docs/GETTING_STARTED.md`).
- **Cross-platform PAL & 7/7 CI gates:** Linux x86-64 zero-RPATH bundles (with verified zero-editor-symbol Player isolation), Win64 MSVC `/W4 /WX` ZIP packaging, macOS Apple Silicon Cocoa + MoltenVK PAL, and Android ARM64 NDK API 31+ linked shared library.
- **Auto-updating maturity radar charts:** Stdlib SVG generator (`scripts/update_status_charts.py`) backed by `docs/maturity.json` with zero-drift `--check` verification.
