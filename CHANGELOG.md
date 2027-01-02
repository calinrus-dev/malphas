# Changelog

All notable changes to **Malphas** are documented in this file.
Format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and Semantic Versioning.

## [Unreleased]

## [0.12.0] - 2027-01-02

### Changed
- Physics: the threads of a step share joint trees in contact, such as ragdolls or chains in a pile. Scenes with them no longer match v0.11.0 bit for bit, so record replays of them again. One thread and several still give the same bits. On the benchmark heap of 100 chains, eight threads on P-cores go from 4.785 to 1.404 ms (CPU time 6.925 to 11.2 ms), while one thread goes from 4.835 to 5.117 ms (+5.8%); see [`bench/PHYSICS.md`](bench/PHYSICS.md).
- Voxels: the checks for lamp noise and for the World Cache reset after a voxel pool is replaced or removed are stricter (#823, closes #803). Rendering does not change.
- Samples: Goetia passes its checks, tests, playtest and pack on the published `v0.11.0` archive. Its playtest records a dig session and replays it with matching hashes (`calinrus-dev/goetia#6`).

### Removed
- Animation: `AnimStateMachine.update` is gone, since no product used it. The migration guide has the replacement.

### Fixed
- Workbench: a distance joint of length 0 shows the axis and the high limit of its cone in the Inspector.
- Physics: `physics_joint_set_axis` turns the cone of a ball joint, and so does another axis in its `Joint` component during Play. Before, the joint kept the old axis.
- C SDK: the comment of `mphys_events` says that trigger overlaps are tested against the poses at the time of the call, and contacts are those of the last step.
- Projects: `malphas pack` refuses a bad `--out` before it compiles the systems, and replaces an earlier bundle only after the new one passes its checks. `malphas dev` resolves `--core`, `--shaders` and `--resource-dir` from the folder where you run it.
- Live reload: a resource follows the `SessionState` trait of the running build once a system calls `resource_mut`, so adding or removing the trait takes effect without a restart.

### Known limits
- Projects: a Linux bundle from `malphas pack` needs the Mojo runtime of the machine that packed it. Its systems library links `libKGENCompilerRTShared.so` through an absolute `RPATH`, and the bundle does not ship that file. Without it at the same path, the Player runs the game without its systems. Portable bundles are planned for `v0.13.0` (#824).

## [0.11.0] - 2027-01-02

### Added
- Voxels: reflections show the external voxels of a project, and voxels stop the sun in volumetric fog and the local lights that cast shadows, with and without ray query. Glossy voxels use their own roughness in reflections. Up to 1,024 emissive voxels near the camera are sampled as lamps, which lowers the noise of small ones, and an edit makes the cached light around it update sooner. A point light inside a voxel no longer shines out of it: move it beside the cube.
- Physics: put the bodies of an object in layers with `CollisionLayers`, which is also in **+ Components**, and read the pairs that began to touch in this tick with `sim_contacts(world)`, up to 64 with the place and the change of speed. `nav_block_bodies` and `ThirdPersonController.step` take a mask of layers. Objects without the component collide as before.
- Physics: a distance joint of length 0 keeps to a cone if its `high_limit` is above 0. `Joint.distance` leaves it at -1.
- Animation: `sim_hand_pose(world, dead, heir)` lets the copy that replaces a dead object go on from its pose. In `fps_integration` the chest of a foe killed in the middle of a strike no longer jumps, shots and the player go through corpses, and a foe that stands still plays its idle clip.
- Workbench: `play_step` works during a recording, with its keys, and advances a replay without them. A script of `malphas playtest` starts a recording with a `record` step. Removing **Animation** also removes the **Ragdoll bone** of the limbs below.
- C SDK: `mphys_events` copies the trigger and contact events of the last step. Triggers come first, also in `physics_collect_events`, so a full buffer no longer hides them.

### Removed
- Packages: 104 public symbols that no product used are gone from `animation`, `ecs`, `math`, `physics`, `sirius`, `tween` and `vfs`, with the helpers that only they used. The migration guide lists each one and what to use instead.
- Networking: the `net` package and the `net_loopback` sample are gone, since no game used them. The tag `v0.10.0` keeps both.
- Animation: `AnimStateMachine` changes state only through `force_state`. Its transition table is gone, and `step` returns nothing.

## [0.10.0] - 2027-01-02

### Added
- Voxels: the external voxels of a project cast and receive sun shadows, and stop and reflect indirect light, with and without ray query. A closed cave is dark, and an emissive voxel lights what is near it. This covers 56 to 72 cells on each side of the camera (depending on window position), where a cell is as wide as most visible voxels. Nothing to change in a project. A voxel pool takes 16 MiB more of GPU memory.
- Animation: bodies drive the bones of an animated object. Add `RagdollBone` to each limb, which names the bone, its place in the body and a weight from the clip to the body. Up to 16 objects are ragdolls at once, and one more stays on its clip. The foes of `fps_integration` now fall when they die. A corpse starts upright, so the chest of a foe killed in the middle of a strike jumps by up to 0.7 rad.

### Changed
- Voxel colliders: `sim_set_voxel_collider` refuses a mirrored entity or a negative scale, and a call that runs out of memory leaves the old surface in place.
- Workbench: the command palette has **Record Play** and **Replay Recording**. A replay that compares hashes is refused at once over another scene, so record again the tapes of earlier versions or pass `"check":false`. `play_stop` returns a `detail` if the recording could not be written.
- Gameplay: `NavAgents.send` returns the `NavPathStatus` of the path. Assign it, or write `_ =` before the call.
- Renderer: a change of the active camera cuts at any distance. An object that is deleted between two ticks no longer leaves its pose in the GPU slot of another one.
- API: part of the Mojo ECS has a stable tier, described in `docs/API_POLICY.md`.
- Physics: `VectorizedWorld` no longer has `obs_shape`, `act_shape`, `obs_strides` and `act_strides`. Use `num_envs`, `obs_dim` and `act_dim`.

## [0.9.0] - 2027-01-01

### Added
- Physics: `sim_set_voxel_collider` gives a chunk of voxels a collider for bodies, characters and rays. Call it again after an edit or a load. `CueQueue.strike` takes a pitch, and `sim_set_velocity` an `Entity`. In `procgen_nav_terrain`, Space blasts a crater whose fragments come to rest in it.
- Workbench: record a Play session with mouse, keys and gamepads to a `.mlrp` file in the project folder and replay it tick by tick, with the agent tools `play_record` and `play_replay` or a `replay` step of `malphas playtest`. A replay that differs pauses and names the tick.
- Gameplay: `NavAgents` walks characters around physics bodies and each other, and they can join and leave at any time. `nav_block_bodies` fills a `NavGrid` from the physics world. In the first-person sample, a foe that loses the player goes to where it last saw them, searches and returns to its post. `Blackboard.scalar` is gone: read the key with `get_f32`, `get_i32` or `get_bool`.

### Changed
- HUD: `HudOverlay.anchor` keeps up to 64 markers on their points of the world while the camera moves between two ticks. Rebuild project systems.
- Input: a held key no longer arrives as new presses on X11. The first-person sample rebinds gamepad buttons, and its v0.8.0 settings still load.
- Projects: a joint of a copied object holds on to what the template held when its parent is hidden or stands elsewhere. The log says when `settings.mset` cannot be read.
- glTF: the bounds of a mesh under several animated joints match their reach instead of growing by the root of 3 per joint. A skin that lists an animated joint above those of the first skin keeps the rest pose, with a warning. Bake the packs again.
- Renderer: the staging buffer of the font atlas is freed once the GPU has copied it.
- ECS and math: `App`, `Plugin`, `State`, `Schedule` and eight matrix and rotation methods are gone. The migration guide lists what to use instead.

## [0.8.0] - 2027-01-01

### Added
- Animation: every skin of a glTF pack plays its clips, and so do meshes on animated nodes without a skin, up to 256 joints and 16 animated meshes per pack. What does not fit keeps its rest pose, and the baker names it. A clip that the baker or the renderer rejects stays empty, so the next clips keep their index, and morph weights fade with the bones when the clip changes. Bake packs with several skins or animated nodes again, and check the clip indexes of a pack that had a rejected clip. Check saved `skin_slot` values too, as slots follow the order of the animated meshes and an animated node ahead of a character shifts them. In skins after the first, the bone indexes in `layer_root_bone` and `ik_bone` can change.
- Projects: `sim_spawn(world, "foe", at, yaw)` from `sim_runtime` copies the object with that role, hidden or not, and everything below it while the game runs. `sim_view_projection` gives `project_world_marker` the matrix of the game view. Rebuild the project library together with the host.
- Workbench: Duplicate copies the children of an object too, with tags and with joints between its parts, and refuses the scene root. Delete the children that you do not want from the copy.
- Samples: `fps_integration` plays waves of foes copied from one hidden template, with markers, health bars and a minimap. Its older saved games no longer load: the title shows, and the log says why.
- Projects: `sim_bind_input(world, map)` gives a project its own input map from the next tick on, also in the next scene and in a loaded game. From then on R belongs to the project, and the Player no longer restarts the scene with it. Rebuild the project library together with the host.
- Projects: `sim_store_settings` and `sim_load_settings` keep one `SavedState` value of up to 64 KiB between sessions, in `settings.mset` beside the saved games. Android has no folder for it.
- Samples: `fps_integration` has a CONTROLS screen that rebinds fire, jump and the return to the title, and remembers the keys.

### Changed
- CLI: `malphas test` compiles for the same CPU as `malphas build`, and refuses a `systems=` name that an engine module has, because that folder would hide the module. Rename the folder.
- Renderer: a font atlas whose four channels match takes one byte per texel on the GPU instead of four, and the same in its staging buffer. macOS keeps four. `ui_atlas_rgba_ptr` still takes RGBA8.
- ECS: 30 methods that no product used are gone, such as `Query.each_slab`, `MutSlab.fma_field` and `World.into_raw`. The migration notes give the replacement of each.

## [0.7.0] - 2027-01-01

### Added
- Animation: glTF `weights` animations play in Workbench and the Player, also on meshes without a skin. The Inspector shows all eight morph weights and every clip, the first edit keeps the other weights as they are on screen, and paused Play shows each edit at once. Bake the pack again to get them. The baker warns about the animation channels that it leaves out, and refuses `weights` channels whose keys are not `LINEAR`, which it ignored before. Host ABI 7: rebuild the host, the core and every project library together.
- CLI: `malphas test` runs the `tests/test_*.mojo` files of a project without a host, also from an extracted release, and new projects start with one. `--only`, `--profile` and `--json` choose the test, the optimization and the output.
- CLI: `malphas pack -o game.tar.gz` writes an archive with one top folder, and `-o game.zip` does with `--target win64`. Both names gave a directory before. Move such a directory away first, because `pack` does not delete it.
- Projects: `sim_emit_particles`, `sim_configure_voxels` and `sim_write_voxels` from `sim_runtime` reach the GPU particles and voxels without raw addresses. The voxels of a world now go away on a scene change, on a restart and when Play stops. Code that reads the swarm table address from its resource still works, but voxels that it configures itself stay until the host exits. Rebuild the project library together with the host.
- Procgen: `layer_seed(seed, layer)` gives each layer of a world its own 32-bit seed from one 64-bit seed.
- Samples: `procgen_nav_terrain` is now a project, with a voxel landscape and walkers that cross it.

### Changed
- Physics: a step asks the host for one share per job instead of 16, so the updated Stolas job pool wakes only the threads that have work (an older pool gives the same bits with fewer helpers). Results keep their bits.
- Packages: `sirius`, `physics`, `vfs` and `tween` drop 32 functions, types and methods that no product called. The migration note lists them with their replacements.

## [0.6.0] - 2027-01-01

### Added
- Animation: a timeline cue can belong to one clip, and systems read `custom` cues with `sim_crossed_cues(world)` in the next tick. `+Cue` marks the clip on screen and takes a name, and agents have `add_cue`. Cues of older scenes still act in every clip. Rebuild project systems with the engine, because the types they share with it changed.

### Changed
- Physics: uneven loop-joint strips count as serial work in `count_loop_jobs`, and `deps/stolas` advances to `f238c7d` (selective wake is available for `grain_size > 0`; physics `grain_size=0` dispatch remains tracked in `#766`).

### Fixed
- Assets: a `.glb` whose nodes change their order reloads in time proportional to its objects, instead of their square.
- Workbench: after a shared `.glb` changes size, Undo and Redo into another saved scene with its objects show that scene as unsaved.
- Audio: music that was missing when a system asked for it no longer loads whole into the clip memory once its file appears. The next request streams it.
- Audio: the log names a music track that failed even if another track takes its place before the next tick.
- Renderer: `cs_sirius_invalidate` ties its dirty-box scan limit to `DIRTY_AABB_CAPACITY` via `docs/contracts/limits.json`, `run_bistro_bench.py` drops the stale 4,096 upload check, and Tier 0 guide march boundaries above 8,192 slots are documented and covered in `test_guide_bvh.c`.

## [0.5.0] - 2027-01-01

The migration guide lists what a project, a tool or a C client has to change [from v0.4](docs/MIGRATION.md#v04-to-v05).

### Added
- Assets: reload changed `.glb` and `.wav` files in the open scene in Workbench and Player without reopening the scene.
- Audio: `sim_play_music` plays loose `.wav` files of any length from disk. A song no longer has to fit in the 32 MiB of the clips, and its first play no longer reads the whole file in one frame. Music inside an `.mpak` still loads whole.

### Changed
- Physics: threads share the ball joints of large nets and cloth-like grids, from 512 joints in loops on. The result still has the same bits with any number of threads, but such a net no longer moves bit for bit as in the last release. Rebuild project systems, because the layout of `PhysicsJointBank` changed.
- HUD: the Player and Workbench Play draw HUD text from the font atlas with proportional letters, and packed games ship `assets/ui_atlas.mui`. Text widths and the line pitch change, so size panels with `measure_text_ascii` and rebuild project systems with the engine.
- Projects: `malphas pack` without a folder packs the project in the current one. If `pal_win32.exe`, another input of the bundle, or both `mojo` and Pixi are missing, the error says where to get them.
- Packaging: every bundle with `ui_atlas.mui` also ships `THIRD_PARTY_NOTICES.md`, with the SIL Open Font License of the Fira Sans glyphs in it. Keep that file when you redistribute a packed game.
- Workbench: a library reload keeps the size of the font atlas when its file is gone, and the renderer keeps the last atlas when it has no memory for a new one.
- Assets: a changed `.glb` that reloads without enough memory is logged and keeps its last version. Its objects no longer turn into cubes.
- Scenes: a scene holds 65,535 entities instead of 4,095, and its snapshot 64 MiB instead of 4 MiB. A `.glb` file can have 65,535 objects. The Player and Workbench log when a running scene is full. History keeps up to 32 steps within 512 MiB. Rebuild hosts, cores and project systems together, because the host ABI is now version 6.

## [0.4.0] - 2026-12-31

`v0.3.0` shipped without a section of its own, so this one has the changes since `v0.2.1`. The migration guide lists what a project, a tool or a C client has to change [from v0.3](docs/MIGRATION.md#v03-to-v04) and [from v0.2](docs/MIGRATION.md#v02-to-v03).

### Added
- Camera: Play and the Player look through the first enabled `SceneCamera` of the scene, with its projection, field of view, clip planes and the pose of its entity. A project that calls `scene_set_camera` places the view itself and keeps the lens. Until now the component had no effect.
- Pointer and window: `scene_capture_pointer(world, True)` lets a project have the pointer after a click, so that `mouse_dx` and `mouse_dy` go on past the edge of the window. Escape and losing the focus release it. F11 in the Player and Ctrl+F11 in Workbench toggle fullscreen, and `--fullscreen` opens either host in it. The X11, Wayland, macOS and Windows hosts implement both, Windows with raw input (`deps/stolas` `bdcae60`).
- Release archives: `malphas dev`, `play`, `build`, `check`, `playtest` and `pack` compile the systems of a project without a source checkout. The archive ships the engine sources that they import, and refuses a Mojo version other than the one in `manifest.json`. `malphas dev` and `play` ran the project without its systems, and `playtest` and `pack` did not start.
- CLI: `malphas pack --target win64` packs a project for Windows x64 from Linux. It needs a `pal_win32.exe` built on Windows, and systems that need a runtime or libm symbol missing from the freestanding shim, such as heap allocation or `tan`, do not link yet.
- CLI: `malphas playtest script.json` builds a project and runs a scripted playtest in a headless Workbench: ticks with held keys, expected displacement and error count, restarts and PNG captures. It exits non-zero on a failed step, a crash or a page leak, and `--json` prints the result.
- Assistant tools: `play_step` takes `ticks` and `keys` and also works while Play runs, `play_toggle` takes `paused` to start at tick 0, `play_state` returns the tick, the systems status, a hash of the scene state and the kinematics of bound roles, and `read_log` pages through the Console. The MCP server exposes them as `malphas_play_step`, `malphas_play_state` and `malphas_read_log`.
- PAL: the POSIX and Win32 hosts count the pages that the core allocates and report those still live after shutdown. With `MALPHAS_STRICT=1`, which Visual CI sets, a leak exits with code 6. SIGTERM shuts the Linux host down cleanly.
- CLI: `malphas build` compiles the systems of a project and `malphas check` also has the Player load it and run a tick. With `--json`, both print each compiler diagnostic with the file, line and column in the project.
- Navigation: `NavGrid.bake_heights` bakes terrain heightfields with slope and cliff rejection, `NavGrid.height_at` queries ground height, and `NavObstacles` adds refcounted dynamic box and circle obstacles over caller-owned storage (#535).
- Networking: `packages/net` adds freestanding packet links (`NetLink`) with selective ACKs, sequence wrapping, and disconnect tracking (#536).
- CI and Gates: added `REACH-001` symbol-level and method-level reachability (`scripts/symbol_reach.py --why`), `REACH-002` test-only PAL header detection, `RAW-001`, which rejects `.raw()` and `.raw_mut()` in samples, examples and templates, `DOCS-001` source-derived documentation checks, derived `ABI-001` hashes, `EXEC-001`, repo-wide unsafe budgets, a closed `gates` CI scope, three-shard Mojo CI, and nightly `-O3 --Werror` verification (#545, #546, #561, #569).
- Physics and Sim Runtime: wired convex hull and static triangle mesh level colliders (`sim_register_level_mesh`), `Joint` component with live parameter sync and growing joint bank, bounded 128-slot body impulse/velocity queue (`sim_apply_impulse`, `sim_set_velocity`) syncing simulated velocity to ECS, O(1) `sim_body_of` lookup on `PhysicsWorld`, and parallel broadphase sweep across `StepCrew` (#550, #551, #562, #572, #573).
- Audio and Samples: added per-entity `AcousticMaterial` modal impact component, camera-eye audio listener sync in Player and Workbench, `blend_tree`/`ragdoll` runtime wiring, `StreamTable` bridge over `pal_stream` (ABI v2), and `net_loopback`, `procgen_nav_terrain`, and `minimal_3d` samples (#552, #553, #554, #555, #556, #557).
- Audio and Projects: added WAV clips to project systems, from loose files or `.mpak` entries (`sim_play_clip`, `sim_play_music`, `sim_stop_clip`), and master, music and effects buses with gain and mute (`sim_set_bus_gain`, `sim_set_bus_mute`). `MalphasAudioWorld` mixes them with `ClipMixer` of `deps/phoenix` ahead of the true-peak limiter. `malphas pack` ships WAV files and packs beside the release archive, and the playable slice has a theme, a siren and a mute key.
- PAL and Input: wired Win32 Dekker job pool and cross-platform gamepad input (evdev/XInput with `SYN_DROPPED` resync and pending-first delivery via `deps/stolas`) and macOS close prompt + `--project` `.dylib` parity (#563, #567, #570).
- HUD and text input: the built-in font of `packages/hud` covers Latin-1, so `draw_text_ascii` shows accented letters and the rest of `U+00A0..U+00FF` where it drew `?`. `HudText` keeps them as UTF-8, two bytes of its capacity each. The Windows host types them too: its window is now a Unicode one, because an ANSI window would get the UTF-8 bytes of each letter. Workbench accepts them in the names of a pack and no longer cuts a letter in half at the end of a long message.
- Workbench: a dropped `.glb` shows its base color, normal, metallic-roughness and emission maps. The host decodes embedded PNG and JPEG images, and a message counts the KTX2 and WebP ones that it skips.
- Workbench and projects: a project keeps the `.glb` files imported into it. Workbench copies the file to the assets folder, the scene stores its path, and Workbench and the Player load its meshes and textures with the scene. The objects collide as they look, at their scale on each axis: with their triangles, or with their convex hull if they have Velocity. `malphas pack` ships the files. `MALPHAS_ABI_VERSION` 4 brought `MalphasHostRenderTable.import_glb`, `MalphasAiBridgeTable.take_drop` and the material index and triangles of an import, so build the host and the core together.
- Workbench: the Inspector attaches, edits and removes `Joint` and `AcousticMaterial`, binds roles, and offers the components that a project registered in its last Play. A joint starts anchored where its object stands, and during Play its section shows the angle or the travel. What **+ Components** adds has a bin that removes it. Agents do the same with `add_component`, `remove_component`, `unbind_role` and a `set_field` that takes the names of a component and a field, and read them with `inspect_entity` (`malphas_inspect_entity` in the MCP server). Both write the same scene file.
- Projects: `sim_runtime` has typed calls for roles and transforms: `find_role`, `get_position`, `set_position`, `translate`, `rotate_y`, `set_yaw` and `set_scale`. The templates, examples and samples use them and `World`, without `.raw()`, `.raw_mut()`, slab columns or allocator callbacks. `TweenPool` is `Copyable`, so a resource can hold one.
- Animation: the new `AnimBlend` component blends up to four clips by one parameter, such as idle, walk and run by speed, in place of the clip `clip0`. Add **Blend space** to an object with **Animation** in Workbench, and change `param` from the systems of a project. The Inspector also edits `layer_clip` and `layer_root_bone` of `SceneAnimator`.
- Samples: `pixi run play-fps` plays a small first-person game without asset files, with a title, a pause menu, a saved game and two scenes. Visual CI plays it from the title to the win.
- Projects: `sim_request_quit(world)` ends the game after the tick. The Player closes its window, and Workbench stops Play and stays open. The menu of the playable slice has a **QUIT** button. Rebuild project systems.
- Workbench: the objects of an imported `.glb` show the names of their nodes in the scene tree, the inspector, the search and the replies to agents. A saved scene finds each object by that name, so a new export may change the order of the nodes. An object whose node was renamed or removed shows a cube. Save older scenes once to store the names.
- Host ABI: version 5 adds file removal, renaming and listing, a folder for saved games and the node names of an imported `.glb`. The host creates `saves` in the project, or uses the folder in `MALPHAS_SAVE_DIR`. Rebuild hosts, cores and project systems together.
- Workbench: saving a scene deletes its recovery copy instead of leaving an empty file.
- HUD: `HudOverlay.choose` and `draw_button` give a project buttons for the pointer, the keyboard and a gamepad, with the same result in Workbench Play and the Player. While project systems run, the arrows and Enter no longer move the selection of the scene tree. Rebuild project systems.
- Workbench and Player: timeline cues and morph weights belong to the animated object. A scene stores them, Undo covers them, and cues also fire in the Player. Removing Animation from an object removes both.
- Projects: `sim_save_game(world, "slot1")` writes the running game after the tick and `sim_load_game` reads it back, in Workbench Play and the Player. A save that fails cancels a quit or a load of the same tick, and `sim_save_result` tells how it went. Resources with the `SavedState` trait go into the file. The tick, the order of entity handles, bodies with their contacts and joints, queued motions and animation clocks go on from the save. A crossfade under way loses its visual offset. The state of a project takes up to 1 MiB, and that of the engine 3 MiB more. Rebuild project systems.
- Projects: `sim_change_scene(world, "name")` loads another scene of `malphas.project` after the tick, in Workbench Play and the Player. Resources with the `SessionState` trait go on in it. Stop no longer damages the component table of the open scene when Play ends in another one. Rebuild project systems.
- Animation: up to 64 more objects can share the skinned meshes of a pack, each with its own clip, state machine, IK, cues and morph weights. Before, all objects with the same `skin_slot` showed the pose of one. An object needs a `SceneAnimator` that names the slot and the mesh of that slot.
- Renderer: the last 64 of the 2,048 mesh rows are set aside for those objects, so `.glb` imports stop at 1,984 meshes.

### Changed
- Sim Runtime: a level collider (`sim_set_level_collider`) takes the scale of its entity and the size of its `Collider`, which it ignored. One with a triangle mesh and Velocity collides with the convex hull of the mesh, not with a box.
- Camera: a scene with a `SceneCamera` can look different in Play and in the Player, which drew the saved orbit at 45 degrees. The cameras of the templates, the samples and the example scenes match their orbit. Disable the entity of a camera to go back to the orbit.
- CLI: `malphas dev` and `malphas play` take the project of the current directory and compile its systems. Without a project they stop with a hint. They opened the Sanctum showcase, which now needs `--demo`. `malphas play` keeps its libraries in `.malphas/systems`: new projects ignore that folder in Git, older ones have to add `.malphas/` to `.gitignore`.
- ECS and Runtime: migrated `modules/` (`scene`, `sim_runtime`, `renderer`, `anim_runtime`), `runtime/` (`PlayerWorldState`, `EditorWorldState`), and the project systems boundary from `EcsWorld` to owned `World` (`0` `EcsWorld` references outside `packages/ecs/` and pure-ECS tests) (#549, #564, #565).
- Cleanup and Hygiene: retired unconsumed `render_graph`, `renderer/graph`, unused Sirius copies, `mixer_buses`, `curve_sync`, `behavior/utility`, `splines`, `viewport_split`, `ecs/signals`, and `ecs/reflect_ui` (bringing standalone packages to 16); lowered raw-address budgets in `vfs`, `scene`, `sim_runtime`, and `player`; broke physics import cycles and made `PhysicsWorld` and `PhysicsJointBank` move-only; split ABI constants to keep all source files under 800 lines; bumped workspace version to `0.3.0` (#547, #548, #558, #559, #560, #566).
- Networking: unified frame numbers onto `FrameNumber = UInt32` and `Optional` return types instead of `-1` sentinels (#536).
- Workbench: routed text buffers and host tables through typed accessors, cutting `runtime/workbench/` `unsafe_from_address` sites from `326` to `15` (locked by `WORKBENCH_RAW_ADDRESS_BUDGET`) and Workbench `MOJO-001` allowlist entries from `63` to `0` (#537).
- Workbench: broke the 21-module import cycle in `runtime/workbench/` and added a `graphlib` import-cycle gate to `scripts/check_hygiene.py` (#538).
- Audio and Gameplay: replaced the single resonator per material with a 16-voice pooled spatial modal bank (`WORKBENCH_SCHEMA_HASH` bumped to `0x6D616C7068617328`), removed `--fp-mode contract=off` from gameplay tests, and retired the duplicate `ThirdPersonCameraRig` from `modules/sim_runtime/` (#539).
- ECS and Audio: made `EcsWorld` and `MalphasAudioWorld` move-only (#540).
- Physics: the threads of a step leave when there is little for them to do, where they used to spin until its end. The solver keeps those that find work between the joints and impacts of one thread, and all leave before the sorting or coloring of a very large step. A heap of chains takes less time on eight threads and a sixth of the processor time ([bench](bench/PHYSICS.md#processor-time-of-the-threads)). `dispatch_jobs` is now called with a grain of 0.
- Documentation: each pull request adds its changelog entry as a file in `docs/changelog.d/`, and `scripts/check_docs.py` checks it. The ECS table of the README comes from `bench/baseline_linux_x86_64.json`.
- Packaging: the launcher of a packed game keeps saved games in the data folder of the user. Set `MALPHAS_SAVE_DIR` to choose another folder.
- Host files: every host refuses NTFS short names such as `GIT~1`, the console names `CONIN$` and `CONOUT$`, and device names with spaces before the dot. Rename any project file that uses one.

### Removed
- CLI: the `voxel` template of `malphas new`. A project made from it keeps its systems, and an update reports it as `manual`.
- Engine: 62 symbols that no product used, among them `JumpAssist`, the trigger zones of `ThirdPersonController`, the Sanctum arena, the tone voices of the audio world and query kernels of `packages/ecs`. `TweenPool.pause` and `resume` lost their only consumer with the recorder of Play states, which nothing could play back. `REACH-001` now rejects an exception without an owner.
- VFS: `AssetServer` and `PakStreamCache`, with the Player code that polled their empty queues on each tick.
- Engine: `ResMut.is_changed` and `ecs_set_acoustic_material`.
- Workbench: the schedule in the profiler. It drew eight fixed systems that nothing ran. The counts of the last physics step take its place.
- Packages and Workbench: retired unused helpers `TriggerContacts.stayed`, `Joint.slider`, `SceneEnvironment.outdoor_daylight`, `HudDrawList.narrow_clip`, `AnimStateMachine.blend_alpha`, `BoneMask.weights_span`, `BoneTransform.to_mat3x4`, `PoseBuffer.bones_span`, `skin_graph_apply_ragdoll`, `AssetShelf.set_name` (and pack name storage), `EditorIdTable.release_slot`, `EditorIdTable.resolve_entity`, and three `SubsystemMemoryStats` unit helpers. The migration guide has the replacements.

### Fixed
- Workbench: the Inspector shows the project components of a scene. They were invisible, and saving the scene dropped their names from its schema table.
- Projects: Workbench opens before the first build and shows **Compiling systems**, where a project without a build showed **Systems failed**. The Console names the file and line of a build error. The Player logs once that a project has no systems library, where the game stood still without a message.
- Project Input and Lifecycle: isolated Workbench Edit hotkeys from Play mode, unified keyboard and gamepad bindings via `make_third_person_input_map` so Space and Gamepad A no longer hijack project mode, passed the persistent host `World` across project ticks (`par_each_slab`, `Changed[T]`, `swap_events()`, extended `project_layout_hash()`, cleared hooks on reload), and freed joint and collider banks on Play/Stop and shutdown while validating replacement worlds before teardown (#568, #570, #571).
- Tier 0 rendering: traced sun shadows through the shared `sdf_trace` path (cutting mean sun-mask error across 8 views from 13.42% to 7.91%), bound the previous frame's written TAA slot for reflections, and added exterior-shell `MESH_HULL` entries to the far occluder tree for meshes too large for an SDF volume (#541).
- PAL and Shaders: built replacement Vulkan pipelines alongside live ones during shader hot reload so corrupt SPIR-V keeps live rendering intact, accumulated elapsed `dt` for volumetric fog instead of `frame_index * dt`, and isolated assistant child processes in their own process group with a 1.5 s `SIGTERM` deadline before `SIGKILL` (#541).
- Runtime and Modules: dispatched Workbench timeline cues during Play by `CueKind` (`audio`, `vfx`, `gameplay`), synced shared skin slots only from their single live owner, guarded `PlayerWorldState` hot reload under its own `PLAYER_SCHEMA_HASH`, clipped `hud_overlay` raster loops before iterating, and excluded `COMP_PREFAB` rows in the render planner (#542).
- Audio: kept several FEM impacts at once from pushing the limiter to -10 dB. The mode gains of a contact zone now add up to 3 at most. Those that Workbench and the Player load, at the edge of a bar, added up to 12.9, so a single impact comes out 12.6 dB quieter there (closes #275).
- Audio PAL (`deps/phoenix`): reopened lost audio output devices across ALSA, PipeWire, WASAPI, AAudio, and CoreAudio, fixed ALSA MMAP startup and its `SCHED_FIFO` disconnect spin loop, and fixed the `IID_IAudioClient3` typo that kept Windows WASAPI falling back to the null backend (`calinrus-dev/phoenix#4`, #544, #561).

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

## [0.1.0] - 2026-12-21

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
