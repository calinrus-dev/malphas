# Changelog

All notable changes to **Malphas** are documented in this file.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and Semantic Versioning.

## [Unreleased]

### Added
- Navigation: `NavGrid.bake_heights` bakes terrain heightfields with slope and cliff rejection, `NavGrid.height_at` queries ground height, and `NavObstacles` adds refcounted dynamic box and circle obstacles over caller-owned storage (#535).
- Networking: `packages/net` adds freestanding packet links (`NetLink`) with selective ACKs, sequence wrapping, and disconnect tracking (#536).

### Changed
- Networking: unified frame numbers onto `FrameNumber = UInt32` and `Optional` return types instead of `-1` sentinels (`docs/migration.d/net-frame-numbers.md`) (#536).
- Workbench: routed text buffers and host tables through typed accessors, cutting `runtime/workbench/` `unsafe_from_address` sites from `326` to `15` (locked by `WORKBENCH_RAW_ADDRESS_BUDGET`) and Workbench `MOJO-001` allowlist entries from `63` to `0` (#537).
- Workbench: broke the 21-module import cycle in `runtime/workbench/` and added a `graphlib` import-cycle gate to `scripts/check_hygiene.py` (#538).
- Audio and Gameplay: replaced the single resonator per material with a 16-voice pooled spatial modal bank (`WORKBENCH_SCHEMA_HASH` bumped to `0x6D616C7068617328`), removed `--fp-mode contract=off` from gameplay tests, and retired the duplicate `ThirdPersonCameraRig` from `modules/sim_runtime/` (`docs/migration.d/third-person-camera-rig.md`) (#539).
- ECS and Audio: made `EcsWorld` and `MalphasAudioWorld` move-only (`docs/migration.d/noncopyable-worlds.md`) (#540).

### Fixed
- Tier 0 rendering: traced sun shadows through the shared `sdf_trace` path (cutting mean sun-mask error across 8 views from 13.42% to 7.91%), bound the previous frame's written TAA slot for reflections, and added exterior-shell `MESH_HULL` entries to the far occluder tree for meshes too large for an SDF volume (#541).
- PAL and Shaders: built replacement Vulkan pipelines alongside live ones during shader hot reload so corrupt SPIR-V keeps live rendering intact, accumulated elapsed `dt` for volumetric fog instead of `frame_index * dt`, and isolated assistant child processes in their own process group with a 1.5 s `SIGTERM` deadline before `SIGKILL` (#541).
- Runtime and Modules: dispatched Workbench timeline cues during Play by `CueKind` (`audio`, `vfx`, `gameplay`), synced shared skin slots only from their single live owner, guarded `PlayerWorldState` hot reload under its own `PLAYER_SCHEMA_HASH`, clipped `hud_overlay` raster loops before iterating, and excluded `COMP_PREFAB` rows in the render planner (#542).
- Audio PAL (`deps/phoenix`): reopened lost audio output devices across ALSA, PipeWire, WASAPI, AAudio, and CoreAudio, fixed ALSA MMAP startup and its `SCHED_FIFO` disconnect spin loop, and fixed the `IID_IAudioClient3` typo that kept Windows WASAPI falling back to the null backend (`calinrus-dev/phoenix#4`).

## [0.2.1] - 2026-12-26

### Changed
- Projects: `malphas play` and packed games open at the `width` and `height` of `malphas.project`, where they opened at 1280x720. `--width` and `--height` on the command line still win.
- Workbench: `WORKBENCH_SCHEMA_HASH` goes from `0x6D616C7068617326` to `0x6D616C7068617327`, so a running `v0.2.0` Workbench cannot hot reload a core of this version. Save the scene and restart it.
- Updates: Workbench `v0.2.0` keeps its layout and theme in `.malphas/`, which that version does not ignore in Git. In a checkout that has the folder, `pixi run --frozen update --apply` stops with `MANUAL`. Remove the folder, or move it out to keep those settings, and run the update again. Git ignores it from this version on.
- ECS: on an i7-12700H, inserting 10,000 entities into a new world takes 105 us one by one and 19 us in a batch, where 0.2.0 took 187 and 86 us. The 0.2.0 notes blamed the 31-bit generations, which stay. Most of the cost was page faults in worlds created again on freed memory. On the new pages that the engine maps for a world the gain is smaller, from 183 to 170 us one by one.
- Tier 0: without ray tracing, at 1080p on an RTX 3070 Ti Laptop GPU, mean GPU time drops by 13 to 16% in Bistro Exterior, 12 to 13% in Intel Sponza and 6 to 7% in the emissive hall. Sponza takes 7.3 to 8.5 ms, where it took 8.4 to 9.7 ms. The SDF clipmap is refilled only after a change.
- Exposure: automatic exposure counts pixels down to a luminance of 2^-12, where it dropped those below 2^-8, so dark scenes come out brighter. The mean level of the Sponza atrium capture goes from 41 to 49 of 255.
- macOS: a separate workflow builds the PAL and runs its C tests on pushes to `main`, every night and on demand. Pull requests do not wait for it.
- CI: Visual CI runs the guide BVH and SDF clipmap probes on Lavapipe, and `verify_abi.py` runs eight C test programs that no job executed on Linux.
- Documentation: the README and the setup guides name the CPU that the engine cores need, `x86-64-v3` with AVX2, FMA and BMI2. The requirement is the same as in 0.2.0.

### Fixed
- Packaging: every bundle ships the sampling tables of `assets/luts/`. Without them `v0.2.0` logged six warnings at startup and used procedural noise.
- Packed games: a `release` bundle starts without the `zstd` command or Python 3.14. Its launcher unpacked an archive without meshes, which the renderer then rejected. The launchers of all bundles work through symbolic links.
- CLI: `malphas play --max-frames 60` no longer takes `60` for the project folder, and `malphas pack` works from a checkout while `MALPHAS_HOME` points to an installed bundle. `malphas dev`, `malphas play` and `pixi run project-editor` load the scene pack that `pak=` names, as packed games do.
- Hosts: when Vulkan, the window or the project cannot start, the Linux and Windows hosts print the reason and exit with code 3. Linux exited with 0 and no message, Windows left an empty window, and the Player showed the demo scene instead of a project that failed to load. `--help` lists the options, and an unknown option exits with code 2, where it was taken for a core library. The window title is `Malphas Player` or `Malphas Workbench`.
- Tier 0: sun shadows have the penumbra of the sun disc. Its size counted twice, so their edges were too soft.
- Physics: Play and the Player grow a full physics world up to the entity limit. Play reserved room for 256 bodies, or for 64 more than the scene had entities, and dropped the rest without a message.
- Physics: joints that close loops no longer wake threads that have nothing to solve. Measured alone, a net of 870 balls and 1,711 joints takes 0.77 ms with one thread and with eight.
- Workbench: an idle or headless window no longer alternates between the interface before and after a change.

## [0.2.0] - 2026-12-26

The [migration guide](docs/MIGRATION.md#v01-to-v02) lists what a project, a tool or a C client has to change.

### Added
- **Standalone packages and SDK:** expanded from 10 to 17 standalone Mojo 1.3.0 packages with isolated `-O0`/`-O3` `--Werror` verification (`pixi run test-standalone`) and package guides in `docs/STANDALONE_PACKAGES.md`. Added `packages/tween` (easing, closed-form damped springs, `TweenPool`, timelines, hit stop/slow motion), `packages/nav`, `packages/hud`, `packages/foley`, `packages/behavior`, `packages/net`, and `packages/procgen`. Note: `packages/net`, `packages/procgen`, `NavCrowd` (in `packages/nav`), and `AssetServer` (in `packages/vfs`) are verified standalone (and via `libmalphas_nav.so` for `NavCrowd`) and do not yet have an engine-runtime consumer.
- **Playable vertical slice and gameplay kit:** added `modules/gameplay/` (wall-aware spring-arm camera, trigger volumes, checkpoints, collectibles, jump timing), `modules/hud_overlay/`, GPU particle bursts, and `samples/playable_slice/` (`pixi run play-slice`), wired with `foley`, `hud`, `tween`, `behavior`, and `nav` (`NavGrid`/`nav_find_path`) and verified in headless Lavapipe visual CI.
- **ECS composition and safety:** added `Plugin`, `State`/`NextState`, `packages/ecs/signals.mojo` (`SignalBus`), compile-time view invalidation checks (`tests/test_ecs_rejects.py`), `ecs_set_rotation`, and basis inheritance (`ecs_add_basis`). Routed `packages/ecs/` raw storage addresses through typed accessors (`474` down to `48`, locked by `ECS_RAW_ADDRESS_BUDGET`).
- **WebAssembly target:** added `scripts/build_wasm.py` and `sdk/wasm/` (`pixi run test-wasm`), building the freestanding ECS and physics C ABI to a zero-import `wasm32` module and running the unmodified C SDK tests in Node.
- **VFS and animation:** added typed `AssetServer` (`packages/vfs/asset_server.mojo`), streaming pak reads (`test_vfs_pak_stream.mojo`), 1D/2D blendspaces, pose inertialization, masked additive layers, ragdoll pose blending, and XPBD cloth (`packages/animation/`).
- **Tier 0:** imported meshes are lit and shaded through per-mesh SDF volumes, including non-uniformly scaled instances. Without ray tracing every mesh stood in as its solid box, so building interiors rendered black. Reflection rays that leave the screen return the walls and their lighting, planar walls bounce the light they receive, and planar emitters are single-sided. GI bounces and reflections use the material of the surface they hit, where they used a constant grey albedo. The Golden Master mean rises from 21.6 to 26.3 dB. The distance field takes 18 MiB of VRAM, 12 MiB more than before.
- **Physics:** convex hulls, collision layers and bit-exact rollback snapshots. A step splits its loops over the job threads of the host. Joints gain limits, motors, cone limits and sliders, and joint trees without loops hold loads of 1,000 times their own weight. Bodies, rays and characters collide with static triangle meshes, and characters ride moving platforms.
- **ECS:** `ecs_set_rotation` sets a 3D rotation, and children with a basis (`ecs_add_basis`) inherit the rotation and scale of their parent.
- **C SDK:** 61 functions for components, change tracking, relations, prefabs, world settings, fixed steps and queries. Existing structs and ABI versions do not change.
- **Navigation SDK:** `libmalphas_nav` exposes grid pathfinding and crowd steering to C11, Python and Rust, in caller-owned buffers.
- **Batched worlds:** `examples/sim_batch/` steps parallel physics worlds from Python through zero-copy NumPy and DLPack arrays.
- **Colliders:** Play and the Player derive default colliders from meshes: a sphere mesh gets a sphere collider and a tall one a capsule, so they roll instead of sliding as boxes. A Collider component sets shape, size, friction, restitution and mass, or takes an object out of collision.
- **Workbench:** 3D rotation with viewport rings, degrees in the inspector and `set_rotation` for agents. Children follow the rotation of their parent, and reparenting and grouping preserve it.
- **Workbench:** a recovery copy next to each scene, offered in a banner after a crash.
- **Workbench:** a `.glb` file dropped on the window is imported without a bake. Its textures are not loaded, and `.mscene` files do not store the mesh.
- **Scenes:** `.mscene` files carry component overrides for entities inside nested prefab instances, and Workbench keeps them across save, load and Play.
- **Assistant tools:** a stdio MCP server (`scripts/malphas_mcp.py`) exposes scene commands, workspace files, checkpoints and viewport capture. Undo, redo and checkpoint restore refuse to revert the edits of another session.
- **Projects:** `pak=` in `malphas.project` names a scene pack that `malphas pack` ships with the game.
- **Navigation:** `packages/nav` bakes a walkable grid from boxes, finds paths and steers crowds with collision avoidance. It depends only on `math` and works in caller-owned memory.
- **HUD:** `packages/hud` builds bars, a minimap, world markers and bitmap text as a renderer-agnostic quad list. It depends only on `math`. A project draws up to 512 quads through `sim_hud(world)`. The Player shows them over the frame and Workbench inside the viewport.
- **Project sounds:** systems queue foley and impacts on metal, stone, wood or glass through `sim_cues(world)`, up to 32 per tick. Play and the Player place them in the spatial mix.
- **Foley:** `packages/foley` synthesizes footsteps, jumps, landings, wall thuds and pickup chimes, with up to 64 voices and wall occlusion. `audio_play_foley` places them in the spatial mix of the engine.
- **Behavior:** `packages/behavior` has behavior trees that many agents share, with callbacks for cancelled actions, typed blackboards, and utility scoring with response curves and hysteresis.
- **Networking:** `packages/net` encodes delta snapshots of entities, selects the entities near a viewer and rolls back mispredicted inputs, including inputs that arrive while their frame runs. It depends only on `math` and leaves the transport to the caller.
- **Procedural generation:** `packages/procgen` has seeded noise and fractals, terrain with height and normal queries, splines sampled by distance, and Poisson-disk scatter. It depends only on `math` and works in caller-owned memory.

### Changed
- **Performance:** on an i7-12700H with an RTX 3070 Ti Laptop GPU, between 22 and 26 December, Bistro Exterior with ray queries goes from 13.2-16.6 to 10.1-12.0 ms of GPU time at 1080p, a 12-level hierarchy of 10,000 entities from 30.0 to 7.5 us, the dirty-tile broadphase from 1136 to 399 us and the skinning of 2,000 rigs from 404 to 174 us. Without ray tracing Intel Sponza costs more, 8.4-9.7 ms where it took 7.4-8.2 ms. The [benchmark reports](bench/README.md) list every case and the losses against other engines.
- **Physics:** `physics_step` solves contacts and joints together in substeps, with friction cones, persistent contacts and sleeping islands. When it landed, most scenes cost 2.3 to 4 times more than before and dense piles of small bodies a fifth. Later work cut the single-thread step of the recorded scenes by 1.2 to 6.6 times. `cell_size` is gone from `physics_world_init*`, and `PhysicsEvent.pad0` is now `began`.
- **Animation:** `RootMotionDelta` is expressed in the root frame at the start of the step. Transitions play only the target clip and decay the offset from the displayed pose. A transition with a trigger and an exit time needs both, and keeps the trigger until the exit.
- **ECS:** `despawn`, `remove`, `load_snapshot`, `flush_commands` and `insert` of a new component refuse while a query loop is alive. They moved rows during iteration, and a loop that despawned its own entities skipped most of them. The callbacks of `each_slab`, `each_slab_ctx` and `par_each_slab` count as query loops too. A row, tile, slab or span used after a call that takes a mutable `World` no longer compiles: take `world.commands()` before the loop and flush after it. `StorageOrigin[origin_of(world)]` replaces `origin_of(world)` in the type of a stored span. `ecs_world_reset` keeps entity generations, so ids after a reset are not those of a new world. `Schedule` is movable and no longer trivially copyable. `add_system` registers a component that the world does not know. A component or resource type that owns memory no longer compiles, and `add_relation[ChildOf]` sets the parent of the hierarchy. Calls that fill a caller-owned buffer take `Span[mut=True, ...]`, where they wrote through a read-only one.
- **Entity handles:** generations have 31 bits instead of 16, so a slot can be reused far more often before an old handle matches again. Inserts pay for it: on the same i7-12700H, 10,000 entities take 187 us one by one and 86 us in a batch, where they took 99 and 20 us.
- **Documentation and status checks:** replaced README percentage maturity radar SVGs with an automated 4-column `Status` table (`CI verified`, `Measured manually`, `Experimental`) backed by live evidence probes (`scripts/update_status_charts.py --check`), separated local desktop and datacenter benchmark tables, and added `docs/API_POLICY.md`, `docs/MIGRATION.md` + `docs/migration.d/` (`API-001` gate), a `TEST-001` suite-coverage gate and a `VER-001` gate that ties version constants and archive names to `pixi.toml`.
- **Golden Master:** scenes use the lighting of their path-traced references, so the figures do not compare with those of 0.1.0.
- **Sky and exposure:** the visible sky now matches the radiance that lights and reflects. It was drawn twice as bright, so it is darker and lit surfaces are unchanged. Automatic exposure adapts to dim scenes by up to 4 stops, up from 1.
- **macOS:** CI no longer builds or tests it.
- **Builds:** host cores and packed projects target `x86-64-v3`. `clang` and `llvm-tools` need version 23.
- **C SDK:** `mecs_despawn` and `mphys_despawn_body` return -2 for a stale handle, a failed `mecs_spawn` returns `MECS_INVALID_ENTITY`, and invalid physics queries return -1.
- **Workbench:** Open refuses while the scene has unsaved changes, and Save refuses if the file changed on disk.

### Fixed
- **Tier 0:** box and sphere occluders block the sky, the sun and lamps at any distance. Without ray tracing they blocked nothing beyond 30 m from the camera, and a thin wall close to a lamp leaked its light. Imported meshes of other shapes and objects outside the scene pack still do not occlude beyond 30 m.
- **Projects:** a systems library built from other engine sources is rejected when the layout of the physics world, the HUD or the sound queue differs. Only the sizes of the ECS world and the input map were compared, so such a library read the wrong memory. The Player logs the rejection, where it continued without systems and reported nothing. Workbench reports it once per Play and build and shows **Systems failed**, where one line per frame flooded the console.
- **Play and Player:** the rotation of rigid bodies reaches the renderer, and child entities follow it. Bodies were drawn upright whatever the simulation did.
- **Voxels:** distant edits in one frame copy and update only the voxels that changed. Two edits in a world of a million took 0.7 ms of GPU time and a copy of 32 MiB.
- **Physics:** long rays, rays on shared mesh edges and capsule sweeps against rotated boxes return the right hit. Spinning bodies stop at thin walls, a fast top stays upright, and simultaneous impacts add no energy. Jointed bodies stay attached when one of them hits the floor. A body in free flight no longer falls asleep under weak gravity, and the spin of a ball no longer depends on the contents of an empty body slot.
- **Math:** precision of the octahedral, RGB9E5, inverse and projection helpers at small scales and range limits, with matching CPU and GPU results.
- **Input:** F5 starts and stops Play in the Workbench. Keys held while the window loses focus are released on every platform.
- **Input replay:** a modifier released without another event is recorded.
- **Render graph:** the first use of aliased transient memory waits for the resource that held it before.
- **Sirius GI:** off-screen surfaces light the visible ones over several bounces. The Golden Master means rise from 25.5 to 28.4 dB with ray tracing and from 20.1 to 21.6 dB without. Reservoir reuse counts samples that found no light, so it no longer brightens shadowed regions. Emissive shadow rays end at the light sample. An emitter in a mirrored instance, or with backward vertex normals, emits from its front face. The SDF clipmap and World Cache follow the camera. Normal noise on a flat wall no longer spreads it over up to four World Cache cells. World Cache probes cover all of their directions, where they sampled the middle half of each bin and rooms came out 3% too bright. In a scene of imported meshes such as Sponza, indirect light settles in 64 frames instead of 128.
- **Edges and closed rooms:** edge pixels reuse the light and shadow of their neighbours instead of an open sky, and an HDRI no longer leaks into rooms without windows. A World Cache cell no longer keeps the light of another place when two probes collide on one slot. Without ray tracing, a ray at grazing incidence to a wall ends there and no longer sees the sky.
- **Tier 0:** walls thinner than a voxel are stored in the SDF clipmap at least one voxel thick, so they block light. The Golden Master mean rises from 18.3 to 20.0 dB. A non-uniformly scaled box stores distances in metres along every axis. They were too short by the ratio of its longest side to its shortest.
- **Rendering:** invalid barriers, and entities or scene data lost when a table grows or a pack fails to reload. Hidden entities are not drawn, and a small window no longer stops the renderer. The far plane is at 1,000 m, and an imported mesh is no longer culled while part of it is in view. The sun angles of the Environment rotate the sun. Under an authored sky, fog density 0 draws no haze. Decals, glass and other blended surfaces take the shadow and indirect light of the surface behind them, so they no longer glow in the shade.
- **Play:** the simulation keeps real time down to 4 fps, colliders follow the entities that a project moves, spawns or despawns, and a jump press is buffered once. The third-person camera and the direction of sounds match the view.
- **Animation:** IK reach and chains, Hermite tangents, root motion over several cycles and clocks that stopped after days. Skeletons of 129 to 256 joints play the selected clip, where they always looped the first one.
- **ECS:** observers that change entities, `Changed[T]` after a row moves, exact snapshots and incomplete hierarchies. A handle from before a reset stays invalid, tile loads stay inside the column, and `add_tag` honours `CoreDisabled` and `CorePrefab`. A snapshot matches its runtime components by schema hash, independent of registration order.
- **Audio:** impact volume follows the speed that the lighter body loses, so heavy bodies no longer always strike at full volume. Impact sound banks load with the right layout, survive a reset and ring out. Rooms use their baked reverb time, and a full mixer drops the least audible voice.
- **Hot reload:** scene hooks point at the new core. The watcher handles replaced directories and dropped events.
- **Workbench:** Duplicate copies lights, materials, cameras and project components in any storage, Undo keeps the edited object selected, the rotate ring follows the pointer, and a typed value survives a click on another row. Assets drop under the pointer. Pause holds the skeletal pose, and a surface needs a mesh. Animation commands change the entity and can be undone, and the last layout change is saved. Delete and Duplicate act on the whole selection, a second Environment is refused, and the AI panel shows only the settings its provider uses. In a narrow viewport the recovery banner no longer lies under the orientation axes, which took the click.
- **Windows:** games and projects open from non-ASCII paths on Windows 10 1903 and later.
- **Projects:** `malphas pack` refuses assets that link to files outside the project. `malphas dev` and `malphas play` open the scene of the project. An update compares `third-person` and `voxel` projects with their own template. The avatar of the `third-person` template uses a character controller that collides with the scene, jumps with J and carries a spring-arm camera. It ignored input before.
- **Scene files:** a load matches components by schema, so a scene edited over two sessions loads in the Player.
- **Assistant tools:** `read_file` refuses `.env*`, escaped text is decoded, unknown names are refused, and `spatial_view` lists the entities in view first.
- **Hosts:** the Linux host exits when the X server dies. The Win32 host asks before closing, keeps drags that leave the window, releases keys on focus loss, handles Alt+F4 and follows the display scale.
- **glTF import:** normal maps without authored tangents are no longer inverted. Bake those packs again. Sparse accessors and shared texture transforms are applied, and a missing image or an oversized mesh stops the bake. A material without textures keeps its factors, and a skinned mesh stays under a moved armature. A primitive keeps only the vertices it uses, so its bounds are its own.
- **Android:** the library is linked with 16 KiB pages. The image stays upright on a rotated surface, a frame lost to an outdated swapchain is drawn again, and a new touch no longer jumps the camera.
- **Window:** a failed swapchain rebuild is retried on the next frame instead of drawing without a swapchain.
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
