# Malphas Workbench · Editing a scene

Use **Edit** to author a scene and **Play** to try a disposable copy. **Stop** returns to the authored world. On Linux, [closing the window](#closing-the-linux-window) prompts you to save a modified scene. Save regularly in case of interruption.

[First scene](#build-and-reopen-your-first-scene) · [Projects](#open-a-project) · [Controls](#viewport-and-keyboard-controls) · [Files and playback](#files-and-playback) · [Troubleshooting](#troubleshooting) · [Host services](#connecting-host-services)

## Choose a launcher

Run the commands below from the repository root on Linux. Follow the [Quick Start](../README.md#quick-start) for Pixi, the recursive submodules and the Vulkan desktop requirements. Both editor tasks build the shaders, native host and editor core.

| Goal | Command | What opens |
|---|---|---|
| Edit a project or a built-in scene | `pixi run project-editor` | Built-in cube, sphere and torus. Choose **Open Project** from the top-left application menu. Project code stays off. |
| Test a trusted project's Mojo systems | `pixi run project-editor "../My Game"`, or `malphas dev "../My Game"` once the engine is built | The first scene in the manifest, with a separate build of the project's systems. Press Play to run them. |
| Explore the architectural showcase | `pixi run run-editor` | The baked showcase pack. Its mesh slots differ from the built-in project slots. |

A scene stores mesh slot numbers. Keep the matching geometry available when you reopen it. Workbench cannot infer which object occupied a slot in another pack. The objects of a `.glb` imported into a project need no such care: the scene stores [the path of the file](ASSETS.md#drop-a-file-on-workbench).

## Build and reopen your first scene

Use the project beside the engine from [Linux setup](SETUP.md). If you already created it, skip the first command. For an existing game with your own edits, create a separate practice project under another name.

```sh
pixi run new-project "../My Game"
pixi run project-editor
```

1. Choose **Open Project**, enter `../My Game` and check the folder and `main` scene in the status bar. Expect **Data only**. The project already has a cube and a sphere.
2. Before moving the view, press Ctrl+N for **New Scene**. Expect one root and an untitled document in the same project. If the editor reports unsaved changes, first save them under a fresh name.
3. In **Scene**, use **Create** to add the objects below. Select each row and enter its local position in the inspector. Focus the numeric field first. Clear the existing digits with Backspace, type the new value and press Enter. Outside text entry, Backspace can delete the selected object. For the two meshes, set the three scale values separately. Keep the root at the origin.

| Object | Local position (X, Y, Z) | Scale (X, Y, Z) | Inspector edit |
|---|---|---|---|
| Cube | (0, 0.1, 0) | (4, 0.2, 4) | Leave it as the base. |
| Sphere | (0, 0.7, 0) | (1, 1, 1) | In **Material**, open **Albedo tint**, enter `#800AFF` and apply. |
| Point light | (1, 2, 1) | — | In **Light**, set intensity to 15. |

4. Select the sphere and press F to focus. The base top and sphere bottom meet at Y = 0.2. Change the sphere's local X to 1. Ctrl+Z should restore 0 and Ctrl+Shift+Z should restore 1. Undo once more to center the sphere. If the selection changes during undo, select the sphere again before reading its position.
5. Press Ctrl+Shift+S, enter `pedestal`, choose **Continue**, check the destination and choose **Save**. Expect **Scene saved** and no `*` beside the name. The file is `../My Game/pedestal.mscene`. The startup scene remains `main`.
6. Press Space to start Play, Space again to pause, then Ctrl+K and **Step One Frame**. Choose **Stop**. Check the original sphere at (0, 0.7, 0). A scene with static objects can look identical during playback.
7. With no pending edits, close Workbench and launch `pixi run project-editor` again. Reopen `../My Game`. It starts at `main`. Press Ctrl+Shift+O and enter `pedestal`. Expect four rows including the root. Select the sphere to verify its position and tint, then the light to verify intensity 15.

![Saved pedestal scene with four tree rows, the sphere selected at Y = 0.7 and the purple tint visible in the inspector](assets/workbench_pedestal.png)

For a larger exercise with a reference image and supplied scenes, see [Build and reopen a small Sanctum](#build-and-reopen-a-small-sanctum).

## Open a project

Choose **Open Project** and enter a folder path such as `../My Game`, relative to the process working directory, or an absolute path. Supply the folder containing `malphas.project`. The limit is 240 bytes. Agents use `{"tool":"open_project","path":"../My Game"}`. Stop Play and save changes before switching.

**Recent projects** lists the last four successfully opened folders, including agent requests. Each row opens the project's startup scene. Long paths show their trailing portion. Workbench stores the paths as entered in `.malphas-recent` in its working directory. In an extracted release that is the project folder, so each project keeps its own list. A read-only or unrecognized file can leave changes to this list in memory only. Reopen the folder manually if it is missing from the list.

### Project files and startup order

`pixi run new-project "../My Game"` copies the [project template](../examples/project/) into a new directory. Keep the hidden [template baseline](PROJECT_UPDATES.md#what-changes) with the project. The manifest `malphas.project` is plain text.

```ini
schema=1
scenes=main
assets=assets
systems=systems
width=1280
height=720
```

- Include these six keys exactly once. `pak` is an optional seventh: `pak=level` names `level.mpak` in the assets folder as the scene pack. `malphas dev`, `malphas play` and `pixi run project-editor` start with it, and `malphas pack` ships it unchanged. With a scene pack loaded, Workbench opens such a project only from the folder it was started with. It compares the folder path as text and does not check which pack is loaded, so relaunch after you change `pak`. If the pack is missing or damaged, the session uses the built-in shapes. Without `pak`, these commands use the built-in shapes. Use one `key=value` per line without extra spaces. Blank lines and lines beginning with `#` are allowed. The file limit is 4,096 bytes.
- `scenes` is a comma-separated list up to 255 bytes. Write basenames without `.mscene`. For example, `scenes=pedestal,main` opens `pedestal.mscene` first. Make sure that file exists beside the manifest before changing the order.
- Scene and `pak` basenames and the `assets` and `systems` subfolder names accept 1–31 ASCII letters, digits, underscores or hyphens. The editor rejects `CON`, `PRN`, `AUX`, `NUL`, `COM0` through `COM9` and `LPT0` through `LPT9` regardless of case. The project folder itself may contain spaces.
- `width` and `height` set the size of the Player window, from 1 to 16,384 pixels per axis, in `malphas play` and in packed projects. `--width` and `--height` on the command line replace them. They leave the Workbench window unchanged.
- **New Scene**, **Open by name** and **Save As** use the open project's folder. Save As changes the active destination and leaves the manifest alone. Without an open project, named files use the process working directory. Check the destination after undoing a document change.

### Play with project systems

On Linux, `pixi run project-editor "../My Game"` resolves the project path, launches the editor and compiles the systems of the project into a separate shared library. Only pass trusted projects. Native user code runs in the editor process and is not sandboxed. The launcher without an argument remains data-only. Opening a different folder in the same process does not load or reuse the first project's systems.

In a Linux project session, [Update](WORKBENCH_UPDATE.md) checks the engine release and starter systems in the background. Review changes in the bottom bar. Save and stop playback before applying project changes. Use `MALPHAS_OFFLINE=1` to skip the release lookup.

The status bar shows the project folder and scene, with `*` for unsaved edits. **Data only** means Play skips user code. **Compiling systems** waits for the first build. **Systems ready** becomes **Systems active** during Play. After a reload error, **Last good build** keeps the previous module running, while **Systems failed** means no module is available, or that it refuses to run because it comes from other engine sources than Workbench.

Open the template's `main` scene. With **Systems ready**, press **Play** to spin the orange cube and use WASD to move the green sphere. The template turns the cube at one radian per second and moves the sphere at two units per second. **Pause** freezes the simulation and **Stop** restores the authored world. Primitives record their semantic `AuthoredMeshRef` so reopening a scene against a reordered mesh catalog remaps their slots automatically. System targets resolve generation-exact `SceneRoleBindings` (`ROLE_SPIN`, `ROLE_MOVE`) stored on the scene root. Deleting and recreating an entity in a reused slot invalidates stale bindings until you bind them again [in the Inspector](#roles) or with `{"tool":"bind_role","role":"move","entity_id":3}`. Both Workbench Play and the standalone Player execute the same shared `modules/sim_runtime/` project lifecycle; build a relocatable zero-editor project Player bundle with `python3 scripts/package_dist.py --project-bundle "../My Game"` (or run `pixi run test-project-parity`).

Workbench Play and the Player pass a project the same input map, fed with the same key, mouse and gamepad events. Until the project [binds its own](#bind-keys-and-keep-settings), it is `make_third_person_input_map` of `sim_runtime`:

| Input of `keys` | Keyboard | Gamepad |
|---|---|---|
| Axis 0, right is positive | D and A | Left stick or D-pad |
| Axis 1, forward is positive | W and S | Left stick or D-pad |
| `GAMEPLAY_ACTION_JUMP` | Space or J | A |
| `GAMEPLAY_ACTION_SPRINT` | Q. `third_person_input_from_map` also takes Shift | |
| `HUD_ACTION_ACCEPT` | Enter | A |
| `HUD_ACTION_NEXT` | Tab, Down or Right | D-pad down or right |
| `HUD_ACTION_PREVIOUS` | Shift+Tab, Up or Left | D-pad up or left |
| `HUD_ACTION_PRESS` | Left mouse button | |
| `HUD_AXIS_STICK`, down is positive | | Left stick |

- In the Player, R restarts the running scene as its file has it, until the project binds its own map. If the restart fails, the game goes on and the log reports it. F11 enters and leaves fullscreen, and Escape releases a [captured pointer](#camera-and-pointer-of-a-game). No other key or button acts on the host. Without a project, the Player shows its built-in scene. There Space or gamepad A pauses, G toggles Sirius GI and L toggles the guide lobes.
- In Workbench Play, the editor keeps F1, F5, F11, Escape and the Ctrl shortcuts while project systems run. Every other key goes to the project, so pause with the **Pause** button. Once paused, Space resumes. Without systems, as in **Data only**, Space also pauses.

The configured systems package exports `tick(mut world: World, keys: InputActionMap, dt: Float32)`. It runs after the physics step of the same tick, in Workbench Play and in the Player. A tick is always 1/60 s and `dt` says so, at any frame rate: at 30 FPS a frame runs two, and at 144 FPS most frames run none and show the scene between the last two ticks. Presses, pointer motion and scroll wait for the next tick, which reads them once. A frame over 0.25 s runs 15 ticks and drops the rest of its time. So that a 60 Hz display runs one tick per frame, the game follows its rate from 59.64 to 60.36 Hz and gains up to 0.7 % on displays from about 53 to 70 Hz. A project that needs the wall clock must not count ticks. Compiled code can import the libraries in `packages/` and the engine modules, but not `ui`, `phx_audio`, `player` or `workbench`, which belong to the hosts. During the tick, `sim_hud(world)` holds the HUD to draw, up to 512 quads, and `sim_cues(world)` takes up to 32 synthesized sounds. `sim_crossed_cues(world)` lists the `custom` cues that the animations crossed in the tick before, in order of entity: compare `cue.tag_hash` with `cue_tag("blow")`, and read the damage or whatever else the cue carries from `cue.payload_u32` and `cue.payload_f32`. Every system of the tick can read the list, which holds 256 cues and is empty in the first tick of a world. Workbench shows the HUD inside the viewport, also while Play is paused. [Buttons in the HUD](#buttons-in-the-hud) take the pointer, the keyboard and a gamepad. Check the Console for build and load failures and the launching terminal for complete diagnostics. Run `pixi run test-project-systems` to build the systems of every `malphas new` template and play `blank` and `third-person` through their shared libraries.

### Buttons in the HUD

A system passes its whole list of buttons to `choose` once per tick, and gets the ID of the one chosen in that tick, or 0. Each ID is unique and not 0. Draw the buttons afterwards, so that they show the new focus:

```mojo
ref overlay = sim_hud(world).value()[]
var buttons: Array[HudButton, 2] = [HudButton(RESUME, top, True), HudButton(RESPAWN, bottom, True)]
var chosen = overlay.choose(Span(buttons))
var focus = overlay.focus
var list = HudDrawList(overlay.storage(), canvas.area)
draw_button(list, buttons[0], "RESUME", focus, canvas.px(6.0))
```

- A click counts when the button is pressed and released over the same `HudButton`. The pointer chooses nothing while the project asks for it, so a menu calls `scene_capture_pointer(world, False)`.
- The focus starts at the first enabled button. The first tick of a list chooses nothing, and a tick without `choose` forgets the focus.
- Gamepad A also jumps, so a project must not run its game in a tick with a menu, including the one that closes it. Do not pause with `scene_set_sim_running(world, 0)`: without ticks no button answers.

[`menu.mojo`](../samples/playable_slice/systems/menu.mojo) of the playable slice is a pause menu with four buttons.

### Bind keys and keep settings

A system replaces the input map of the project, and keeps one value between sessions:

```mojo
var map = make_third_person_input_map()
_ = map.rebind_key_action(GAMEPLAY_ACTION_JUMP, UInt32(ord("K")))
_ = sim_bind_input(world, map)
_ = sim_store_settings(world, Controls(UInt32(ord("K"))))
var stored = sim_load_settings[Controls](world)
```

- `sim_bind_input` acts from the next tick, and the last call of a tick counts. Keys that are down stay down without a new press. Start from `make_third_person_input_map` to keep the `HUD_*` actions, which the buttons of the HUD need.
- The map goes on in the next scene, in a restart with `sim_change_scene` and in a loaded game. Stop in Workbench drops it, so bind it in the first tick of each session.
- From the first call on, R belongs to the project, also if its map does not use it. F11 and Escape stay with the host.
- The value of the settings has the `SavedState` trait, as in [a saved game](#save-and-load-a-game), and both calls act at once. Each project has one file, `settings.mset`, beside its saved games.
- `sim_store_settings` returns `False` and leaves the old file if the new one would exceed 64 KiB or cannot be written. Android has no folder for it, so the call returns `False` there.
- `sim_load_settings` returns `None` without a file. It also does for one that cannot be read, is damaged, too large, from a newer Malphas or of another type, and the log says which.

[`controls.mojo`](../samples/fps_integration/systems/controls.mojo) of the first-person sample lets the player choose a key and a gamepad button for three actions.

### Create objects while the game runs

A system copies an object that the scene binds to a role, with everything below it:

```mojo
var foe = sim_spawn(world, "foe", Vec3f(0.0, 0.9, 2.5), yaw)
if foe:
    _ = world.insert(foe.value(), Foe(3))
```

- Give the template the role in the Inspector and hide it, so that it neither draws nor collides. Hiding an object leaves its children visible, so hide each of them too. Every part of the copy is visible.
- The position is relative to the parent of the template. The copy has no role and takes every component except an Environment. Its bodies exist from the next physics step, so a ray of the same tick misses them.
- The result is `None`, and nothing of the copy stays, if no object has the role, the scene or the memory is full, or the call is inside a loop over a query. Collect the entities first, and then copy.
- A scene pack poses 64 animated objects by themselves. Later copies show the pose of another one.

`sim_view_projection(world, overlay.width, overlay.height)` gives `project_world_marker` of `hud` the matrix of the game view, after the system has placed the camera. The tick draws the markers and the host draws the view between two ticks, so anchor the quads of a marker to its point, and the host moves them with the camera:

```mojo
var first = list.count
draw_world_marker(list, marker, canvas.px(18.0), amber)
if marker.on_screen: overlay.anchor(point, first, list.count - first)
```

Each tick has 64 anchors, and quads beyond them stay where the tick drew them. The motion of the object itself between two ticks is not followed. The [first-person sample](../samples/fps_integration/README.md) places its markers with `sim_view_projection`.

### Move characters around obstacles

`NavAgents` of `gameplay` walks characters around the physics bodies and each other. Keep it in a resource, and name each agent by a slot key of your own:

```mojo
var grid = NavGrid(Span(cells), SIDE, SIDE, CORNER, CELL)
nav_block_bodies(grid, sim_physics(world).value()[], SHAPE, Span(skip))
grid.build()
var scratch = NavScratch(Span(nodes))
var status = agents.send(slot_key, goal, grid, scratch)
agents.step(grid, dt)
var at = agents.position(slot_key)
```

- Call `add` once per character and `remove` when it goes. `add` raises `NavError.storage_too_small` when the agents are as many as `NavAgents[capacity]` holds.
- Put the body handles of the characters in `skip` with `sim_body_of`, or each one starts inside a blocked cell. A triangle mesh blocks its whole box, so skip the terrain too and add it with `NavGrid.bake_heights`.
- An agent sent to a place that it cannot reach on the built grid stops at the closest one that it can, and `send` returns `NavPathStatus.unreachable`. Send it again after the grid changes, after `truncated` (the path needs more than `turns` waypoints) or `start_blocked`, or when others have pushed it off its path.
- The agents have x and z only. Write the position to the entity yourself. A saved game does not have them, so add them again after a load.

[`combat.mojo`](../samples/fps_integration/systems/combat.mojo) of the first-person sample moves its foes this way.

### Change the scene

A system asks for another scene with its name in `scenes=`:

```mojo
if chosen == NEW_GAME and sim_change_scene(world, "main"):
    return
```

The rest of that tick still runs. Then the host loads the file and replaces the world, in Workbench Play and in the Player. The last valid call in a tick counts, and the name of the running scene loads it again.

- The new scene starts at tick 0 with its own entities, bodies, camera and HUD. Voices stop, and the gain of the buses returns to 1.
- A resource goes on in the next scene if its type has the `SessionState` trait of `ecs`: `struct Score(Movable, SessionState)`. Do not keep an `Entity` in it. The other resources end with their world.
- Keys and buttons that are down stay down without a second press. A captured pointer stays captured if the new scene asks for it in its first tick.
- `sim_change_scene` returns `False` for a name that the manifest cannot hold. If the scene is not in `scenes=`, its file is missing or damaged, or memory runs out, the game goes on in the running scene and the log says why. Only the last name that failed is remembered: calls with it return `False` until another scene loads or another name fails.
- Loading takes place inside the frame, so a large scene shows as a pause.
- While the host has R, it restarts the scene that runs in the Player, without the `SessionState` resources. Stop in Workbench returns to the open scene. If the project comes back to that scene during Play, it loads the saved file, without unsaved edits.

### Save and load a game

A system saves the running game to a slot, and loads it later:

```mojo
if chosen == SAVE:
    _ = sim_save_game(world, "slot1")
if chosen == CONTINUE and sim_load_game(world, "slot1"):
    return
```

A slot name follows the rules of a scene name, and cannot be a Windows device name such as `con` or `com1`. The host writes `slot1.msave` after the tick, in the folder `saves` of the project or the one in `MALPHAS_SAVE_DIR`. Workbench Play and the Player read the same files.

A saved game holds every object with its components, the camera and the resources with the `SavedState` trait of `ecs`:

```mojo
struct Score(Movable, SavedState):
    comptime STATE_NAME: StaticString = "game.score"
    var points: UInt32

    def __init__(out self, mut data: StateReader):
        self.points = data.read[UInt32]()

    def save(self, mut data: StateWriter):
        data.write(self.points)

    def __hash__(self, mut hasher: Some[Hasher]):
        self.points.__hash__(hasher)
```

- `STATE_NAME` identifies the state in the file, so keep it when you rename the type. Names that start with `malphas.` belong to the engine. `write_bytes` and `read_bytes` take the elements of a list. An `Entity` stays valid in the loaded game: write its `raw()`.
- After a load, `world.resource[Score]()` has the saved value as soon as a system asks for it. If the type reads more or fewer bytes than the file has, that state starts anew and the log says so.
- A resource with both `SavedState` and `SessionState` takes the value of the file. One with only `SessionState` goes on as in a change of scene. The others start anew.
- The bodies go on with their velocities, contacts, joint impulses and sleep, under the saved gravity, so the same build plays the same ticks as without the load. Another build or processor also loads the game, but its results can differ in the last bits. Voices stop.
- The tick, the order in which new entities get their handles, the queued impulses and velocities, the custom cues that no tick has read yet, and the clocks of the animations go on from the save. A crossfade under way loses its visual offset, so the pose can jump.
- Register the hulls and meshes of level colliders again after a load, in the same order, before any voxel collider. Their ids share one table and belong to the session, and the bodies that use them wake up without their contacts. Set the voxel colliders after them (order is free only among chunks), and call `sim_set_voxel_collider` again on any copy made with `sim_spawn`.
- `sim_save_result(world)` is `SaveResult.none` until the host has answered, and then `SaveResult.done` or `SaveResult.failed`. After a failure the log says why and the earlier file of the slot stays as it was.
- `sim_load_game` counts as a call of `sim_change_scene`, and the last one of the tick wins. A file that is missing, damaged or from a newer Malphas leaves the game as it was, and the log says why. A save comes before a load or a quit of the same tick, and cancels them if it fails. The game can then ask again without the save.
- While the host has R, it restarts the scene of the saved game in the Player, not the save. Stop in Workbench returns to the open scene. Workbench does not open an `.msave` as a scene.
- The limits are 64 MiB of objects, 1 MiB of state of the project and 64 MiB of state in all. The engine needs about 0.5 KB for a body with three contacts and 0.2 KB for one without. Android has no folder for saved games yet, so both calls fail there with a line in the log.

### Quit the game

A system ends the game with `sim_request_quit(world)`. The rest of that tick still runs, and no other tick follows. The Player then closes its window. In Workbench, Play stops as with **Stop**: the open scene and its selection come back, and the editor stays open. A captured pointer is released in both. If the same tick also calls `sim_change_scene`, the game quits and no scene loads, in either order of the calls.

### State of a project

`world` belongs to the host and remembers from tick to tick:

- A `Query` with `Changed[T]` skips every tile of eight rows that nobody wrote since its last read. Keep the query in a resource, as [this one](../tests/project_world_probe.mojo) does. A new query yields every row.
- An event can be read in the tick that sends it and in the next one. The host rotates the events after each tick, so do not call `world.swap_events()`.
- `par_each_slab` uses the threads of the host. A kernel must not write anything that another slab also uses.
- Observers and hooks belong to one build of the systems. See [how to register them](HOT_RELOAD.md#observers-and-hooks-of-project-systems).

After each physics step, the Velocity component of an object holds the speed of its body in m/s, along the axes of the world. A new object starts at the speed in its Velocity. From then on, writing the component does not move the body, and a system calls two functions of `sim_runtime`:

| Call | Effect on the next physics step |
|---|---|
| `sim_apply_impulse(world, entity, impulse)` | Adds an impulse in N s to the body. 2 N s give 2 m/s to an object of 1 kg. |
| `sim_set_velocity(world, entity, velocity)` | Replaces the linear velocity of the body, in m/s. |

The host applies them in the order of the calls and wakes the body. A call returns `False` and does nothing if the entity has no Velocity, the value is not finite or 128 motions already wait for the step. The log reports the first one that did not fit. An object whose [collider](#colliders-and-bodies) is **None** has no body, so neither call moves it. In the `third-person` template, the avatar slides the objects that it walks into and kicks them away at a run.

`sim_set_joint(world, entity, joint)` ties the body of an entity to that of another one, or to the ground, as a [joint in the Inspector](#joints) does. Build the `Joint` of `scene.scene_components` with `fixed`, `distance` or `hinge`. A slider takes the same values as a hinge: set the `kind` of one to `JOINT_COMP_SLIDER`. Call `sim_set_joint` again with other values while the game runs, and the next physics step applies them and wakes both bodies. A hinge keeps its angle through a new stiffness, damping, limit or motor. With another axis, anchor or target it counts from where the bodies are then. The cone of a ball joint takes another axis and still counts from the pose at the start. `world.remove[Joint](Entity.from_raw(entity))` lets go of them. The log reports the first joint that could not be applied, because a value is out of range or memory ran out.

A system plays WAV files of the project and sets the volume of the buses with these functions of `sim_runtime`. `AudioBus` comes from `audio`:

| Call | Effect after the tick |
|---|---|
| `sim_play_clip(world, path, gain, pan, looping)` | Plays a file on the `sfx` bus. |
| `sim_play_music(world, path, gain, fade_ms)` | Loops a file of any length on the `music` bus while it reads it from disk, and fades out the track before it. A system can ask for its track in every tick, because the one that already plays goes on. |
| `sim_stop_clip(world, play, fade_ms)` | Fades out the `ClipPlay` that one of the calls above returned. |
| `sim_set_bus_gain(world, bus, gain, fade_ms)` | Sets the linear gain of `AudioBus.master`, `AudioBus.music` or `AudioBus.sfx`. The sounds of `sim_cues(world)` and physics impacts follow `sfx`, and everything follows `master`. |
| `sim_set_bus_mute(world, bus, muted, fade_ms)` | Silences a bus or gives it back its gain. Its clips go on unheard. |

A path starts at the project folder, such as `"assets/door.wav"`. In `"assets/sounds.mpak/door.wav"` it names an entry of a pack. The files are mono or stereo, PCM16 or Float32, at any sample rate. The host reads and decodes the file of a clip in the frame that first plays it, and again after Stop or a restart, which also bring every bus back to a gain of 1.

Music plays from disk in reads of 64 KiB, and starts two frames after the call at the earliest. Two tracks take 1.2 MB together, whatever their length, so a third one during a fade cuts the oldest. At 48 kHz a read can take up to 1.3 s before the music pauses, and it then goes on where it stopped. After Stop, a restart, a change of scene or a load, a track starts at its first frame. Its samples have to start in the first 64 KiB of the file, at up to 192 kHz. Music inside an `.mpak` loads whole, as a clip.

A file that changes on disk [reloads while it plays](HOT_RELOAD.md#live-glb-and-wav-files), and one that was missing plays once it exists. A tick takes 32 of these calls at any frame rate. Up to 32 clips sound at once, from 64 files that take up to 32 MiB once decoded, or 95 s of stereo at 44.1 kHz. A call that does not fit in its tick, or has a number that is not finite, returns `ClipPlay.NONE` or `False` and does nothing. The log names each file that cannot be loaded and reports the first time that a limit is passed.

To check live reload, keep Play running and change `var step = 2 * dt` in `systems/gameplay.mojo` to `var step = -2 * dt`. Save, wait for **Project systems loaded** and press D. The sphere now moves left. Restore the original expression and save again. The launcher checks Mojo sources every 400 ms and compiles outside the editor process. The host checks a complete candidate at a frame boundary and calls `malphas_reload` before replacing the active module. A compiler or loader failure keeps the last good module and the live world. With no successful build yet, Play runs without user systems. Changing the manifest or systems directory requires relaunching the project.

### Camera and pointer of a game

Play and the Player look through the first **Camera** component in entity order whose entity is enabled. It draws from the position and rotation of its entity, so a camera below the avatar moves and turns with it, with the projection, field of view and clip planes of the component. **Rotation yaw** and **Pitch** turn it further, and a positive pitch looks down. A scene without a camera keeps the orbit saved with it, at 45 degrees.

- `scene_set_camera(world, yaw, pitch, distance, x, y, z)` of `scene.scene_state` places the view from code, as the `third-person` template does in each tick. From the first call until a restart the camera of the scene only gives its lens. `set_camera` of an agent does the same in Play.
- Sounds are heard from the view, and `scene_state_get(world)` holds its yaw, pitch and distance.
- In Edit the viewport always shows the orbit. During Play the camera of the scene draws, and the mouse buttons go to the game. **Pause** lets you orbit from the view of the game, through its lens, until it resumes.
- An orthographic view is the same from any distance, but keep its camera within a few meters of the scene. The highlights and, without ray tracing, the detail of the shadows still depend on where it stands.

`scene_capture_pointer(world, True)` asks for the pointer. The next click in the game hides it and holds it in place, and `keys.mouse_dx` and `keys.mouse_dy` then add up the motion of the mouse, which no longer ends at the edge of the window. Escape gives the pointer back, and so do losing the focus and, in Workbench, Pause, Stop and any menu. Another click captures it again. Until the first click, the same axes hold the motion of the visible pointer. The request lasts until `scene_capture_pointer(world, False)` or Stop.

`--fullscreen` opens either host in fullscreen, as in `malphas play --fullscreen`.

## Viewport and keyboard controls

Finish text entry with Enter or cancel with Escape before using shortcuts. F1 opens the shortcut overlay. Use Ctrl+K to search commands. Some entries depend on the selection and playback mode. During Play, [project systems](#play-with-project-systems) take most keys.

| Task | Input |
|---|---|
| Orbit in 3D | Drag with the right mouse button or Alt+left. |
| Pan and zoom | Middle drag or Shift+right drag to pan. Scroll in the viewport to zoom. Right drag also pans in 2D. |
| Fly in 3D | Start a right-button orbit drag, then hold W/S to move forward/back, A/D to strafe or Q/E to move down/up. Hold Shift during flight for more speed. |
| Frame a selection | F centers the orbit target. **Fit** estimates framing for the selection and its children. |
| Change view | 2 selects orthographic view and 3 returns to perspective. F11 or Shift+Space toggles the enlarged viewport, and Ctrl+F11 the fullscreen of the window. |
| Transform in Edit | W selects Move, E rotates and R scales. Release the camera drag first. V toggles the selected entity's Velocity component. |
| Duplicate or delete in Edit | Ctrl+D duplicates every selected entity with its children, except the scene root. Delete or Backspace removes every selected subtree. Each is one Undo step. Inspect children before deleting. |
| Inspect rendering | G toggles Sirius GI guiding. L toggles the guide lobes. Both affect the scene's saved settings. |
| Add an object in Edit | N spawns the next prefab. |
| Play | F5 starts and stops Play, and Escape stops it. If the game holds the pointer, the first Escape releases it. Space starts and resumes. It also pauses when no project systems run. |
| Restore panels | Ctrl+1 toggles Scene, Ctrl+2 Inspector, Ctrl+3 Assets and Ctrl+I the AI Assistant. B also toggles Assets. P toggles the profiler. The backtick key toggles Console. |
| Change the theme | T switches between dark and light. |

## Select and edit

1. Select an object in Scene or in the viewport. Click **Parent** in the inspector header to select the immediate parent and return to **All**. The scene root has no parent link. Search Scene by name or by an ID such as `#4`. An object of an imported `.glb` shows the name of its node, up to 63 bytes, until you replace its mesh. Clear filters if they hide the selection. With focus in the tree, use arrow keys to navigate, Left and Right to collapse or expand, and Home and End to jump.
2. Drag a value to preview a change. Enter a signed number for exact placement. Enter accepts valid input and Escape cancels. An unchanged field preserves the stored precision. Local position uses scene units, and the rotation (**RX**, **RY**, **RZ**) and the camera and sun angles use degrees. World values are read-only.
3. Use the inspector search icon to filter properties. **Changed** compares supported fields with their component defaults. Use Tab and Shift+Tab between numeric inputs. A curved arrow beside a changed number restores its default. **Reset** affects the indicated section. Use named light, projection, sky and tone map choices. Unknown enum values stay intact until explicitly replaced.
4. Ctrl-click to toggle members and Shift-click to select a range of visible rows. Mixed position and alignment controls appear above the primary object's properties. Individual property edits still affect the primary object. Select siblings for **Group**, **Align** or **Space**. Use **Ungroup** on the group to release the children. Drag a row onto another object to change its parent. Drop preserves world position by default. Hold Shift to retain local coordinates. Cycles are rejected.
5. Check the History tab after an edit. Ctrl+Z undoes and Ctrl+Shift+Z or Ctrl+Y redoes. History stores up to 32 snapshots including the starting state, and drops the oldest ones when they pass 512 MiB. A new edit branches from the current revision. If an edit runs out of history memory the editor warns you, keeps the change and discards incompatible redo entries. Save to preserve it. Undo returns to the last complete snapshot.

In **Scene**, click the swatch before an object ID to select the object and open **Material** for its albedo tint or **Light** for its light color. Lights take precedence when both components exist. Ctrl-click and Shift-click still select multiple rows.

In 3D Edit mode, click a light or camera icon in the viewport to select the object and open its inspector section. **Icons** hides the markers for an unobstructed view. Agents can send `{"tool":"set_scene_icons","enabled":0}` or use 1 to restore them. Select an object and use section 2 for Light or 3 for Camera. Markers are editor overlays and can show through geometry. They stay clear of viewport controls and skip overlaps. The scene tree remains available for hidden markers and scenes with more than 32 visible markers.

### Inspect the hierarchy from an agent

With Workbench running, open a second terminal at the repository root and run `pixi run ctl status` to check the connection. For a custom socket, set `MALPHAS_AI_IPC` to the same path for the client. The JSON examples in this guide are requests to the editor bridge. Send one with `pixi run ctl cmd '{"tool":"play_state"}'`. Agents can [play the game](#play-from-an-agent) and edit sibling hierarchy or layout with `group`, `ungroup`, `reparent` (`{"tool":"reparent","entity_id":4,"parent_id":2,"keep_world":true}`), `align` (`{"tool":"align","axis":"x"}`) and `distribute` (`{"tool":"distribute","axis":"x"}`). Use the command palette for **Restart from Authored Scene**.

End each request with a newline. The client connects only to a socket owned by its user, and a second editor leaves a live socket alone. Assistant and IPC `write_file` requests return `protected_path` for `.env*`, `.mcp.json` and anything under `.github/` or `.claude/`, and `read_file` does for `.env*`.

`pixi run ctl inspect` or `{"tool":"inspect_scene"}` returns the first page in ascending entity ID order. If `next_after` is 24, request `pixi run ctl inspect --after 24` or `{"tool":"inspect_scene","after":24}`. Stop at `"next_after":null`. The optional `--limit` or `limit` accepts 1–24 rows and defaults to 24. A page may be shorter to fit IPC. Use the cursor even when IDs have gaps. Each page reads the current scene, so restart after structural edits.

Each entity has a `parent_id` from the scene tree. A zero means no visible parent. For a parent of 7, send `{"tool":"set_selection","entity_id":7}` or run `pixi run ctl select 7`. Hidden objects are included. Prefab definitions are skipped.

`{"tool":"inspect_entity","entity_id":7}` returns the roles of an entity and its components, with the name and value of each field. A reply takes 4 KB. If it ends with `"truncated":true`, read one part with `"component":"Joint"`. An object of a dropped `.glb` has a `MeshAssetRef` with the path of the `file`. `set_field` takes the same names: `{"tool":"set_field","entity_id":7,"component":"Joint","field":"stiffness","value":0.5}`.

### Play from an agent

| Request | Effect |
| --- | --- |
| `{"tool":"play_toggle","paused":true}` | Starts Play paused at tick 0, or pauses a running session. Without `paused` it starts, pauses or resumes. `play_stop` ends the session. |
| `{"tool":"play_step","ticks":60,"keys":["D","SPACE"]}` | Advances 1 to 600 ticks of 1/60 s with up to eight keys held. The default is one tick without keys. Play stays paused or running, and pausing cancels the remaining ticks. |
| `{"tool":"play_record","name":"walk"}` | Starts Play in the open scene and records its input. `play_stop` writes `walk.mlrp` in the project folder, in place of an older one. |
| `{"tool":"play_replay","name":"walk","check":true}` | Starts Play in the open scene with that input and pauses after its last tick. With `check`, the default, it refuses to start if the recording started from another scene, and stops where the game differs from it. |
| `{"tool":"play_state","role":"move"}` | Returns `playing`, `paused`, `tick`, `pending_ticks`, the `generation` and `systems_status` of the project systems, `tape`, `state_hash`, `error_count`, and the `position` and `velocity` of the entity bound to that role. |
| `{"tool":"read_log","offset":16,"limit":8}` | Returns Console lines from line 16. Without `offset` it returns the newest. `limit` defaults to 16, with a maximum of 64. Pass `next_offset` as `offset` to continue. |

`play_step` replies at once and the editor runs one tick per frame at any frame time, so poll `play_state` until `pending_ticks` is 0. The project reads the keys from the same input map as keyboard input: letters, digits, `SPACE`, `ENTER`, `TAB`, `LEFT`, `RIGHT`, `UP`, `DOWN`, `SHIFT`, `CTRL` and `ALT`. A key named in consecutive steps stays held between them, and the first tick without it sees the release.

Without `role`, `play_state` lists every bound role. Scenes store role hashes, so a role other than `move` and `spin` has a name there only after this session has bound it. Positions are in world space. Velocities come from the physics body, and are zero for an object that the project moves through its transform.

`state_hash` covers the transform, mesh, material, components and relations of every entity. During Play it also covers the bodies, the clocks of the skins, the tick and the world resources whose type is `Hashable`. Compare it from tick 1 on between two sessions of the same build that took the same steps from the same scene: a different value means that they diverged, even if no bound role shows it. It leaves out other resources, contacts, queued motions, crossed cues, pending animation triggers, and the fields of a type that the engine cannot describe.

### Record and replay Play

A recording has the mouse, keys, gamepads and HUD size that each tick read, so a fault found by hand can be played again tick by tick, also in another scene that the game enters. Play by hand after `play_record`, and Stop saves the file. Both tools take a `name` like that of a scene, and `"paused":true` to wait at tick 0 for `play_toggle` or `play_step`. Pausing keeps a tape going. An agent records its own session with `play_step`, whose keys go into the file. In a replay `play_step` advances without `keys`, and with them it answers `tape_active`. By hand, **Record Play** and **Replay Recording** in the command palette use the file with the name of the open scene.

`tape` in `play_state` has the `mode` (`idle`, `recording`, `recorded`, `replaying`, `replayed` or `diverged`), the `file`, the `ticks` that ran, its `bytes` and `mismatch_tick`. The recording keeps a state hash at its start, every 60 ticks and at the end. `play_replay` refuses to start from another scene. The hash at the start leaves out the components of the project, which its first tick can move to newer types. A replay that differs later pauses there, and `mismatch_tick` is how many ticks had run. Hashes only hold for the build that recorded them: pass `"check":false` after a change to the engine or the project.

- A file holds up to 4 MiB, about 48 minutes of constant mouse movement, or about 12 minutes at 60 Hz (5 at 144 Hz) with two gamepad sticks moving. A full recording is saved with one line in the Console, and the game goes on. If Stop cannot write the file, `play_stop` still returns `ok:true`, with a `detail` that says so.
- Edits to objects during Play and moves of the editor orbital camera (when no `SceneCamera` is active) are not recorded. A game that reads a saved game or `settings.mset` needs the same files, and a replay writes its saves again.
- The packaged Player does not record.

### Connect an MCP client or the assistant

`python3 scripts/malphas_mcp.py` is an MCP server on standard input and output. It forwards each call to the running editor through the same socket. `malphas_play_step` waits for its ticks and returns the final play state. [`.mcp.json`](../.mcp.json) is the entry that this repository uses.

The **AI Assistant** panel (Ctrl+I) starts with OpenRouter and reads the key from `OPENROUTER_API_KEY`.

### Per-instance materials

**All** keeps the full component list. **Material**, **Light** and **Camera** focus on one component of the selection. Search still spans the entire object. Use the three adjacent RGB fields to edit individual linear values. Agents can select these sections with `{"tool":"set_inspector_section","section":1}` (0–3 in the same order).

Use **Studio** to check the selected material on a sphere under fixed lighting. **Albedo**, **Normal** and **Roughness** show the resolved channels on a plane. Flat colors indicate uniform channels. The sphere uses the pack textures and instance edits. Its lighting is independent of the scene and approximates transmission with coverage. Use the viewport for reflections and refraction in context. Preview changes leave the scene history untouched. Agents use `{"tool":"set_material_preview","mode":0}` with modes 0–3 in the same order.

On an existing mesh, choose **+ Edit material** to attach **PbrMaterial** and open its controls. An agent can send `{"tool":"add_material"}` and `{"tool":"set_inspector_section","section":1}` for the selection. Primitives already have this component. Use **Base material** under **All** to change the underlying asset while keeping your surface edits. **Albedo tint** multiplies the resolved base color in linear space. Set the tint to white to see the original color. Editing the tint leaves other instances and the asset pack unchanged. The native renderer accepts the 65,536 entity indices of the editor and Player worlds. Pre-seeded MINST scenes use their packed materials.

Roughness and metallic override the asset values. The GGX roughness range is 0.04 to 0.98. UV scale multiplies the texture coordinates. Emissive RGB times strength adds linear radiance to the baked emission. On the objects of a dropped `.glb`, roughness, metallic and emissive multiply the maps of the file instead. AO strength blends between unoccluded and the measured ambient visibility. Clearcoat adds a smooth dielectric layer for sunlight and the environment. The baked emitter sampling distribution stays fixed.

Choose **+ Alpha and transmission** under Surface properties to override one instance. Without this component the asset keeps its original coverage. Opaque ignores opacity. Mask discards pixels when opacity times texture alpha is below Cutoff. Blend composites back to front by object center. Transmission uses the existing screen-space refraction pass. All three scalars are in [0, 1] and are quantized to eight bits only for rendering. Intersecting surfaces can sort incorrectly and partial blends cast binary shadows.

Agents can issue `{"tool":"add_coverage"}` followed by `{"tool":"set_coverage","field":"mode","value":"mask"}`. Modes are `opaque`, `mask` and `blend`. Numeric fields are `opacity`, `cutoff` and `transmission`.

Click the color swatch for Albedo tint, Emission or Light color. Choose a color visually or type an sRGB hex value such as `#800AFF`. Apply or Enter writes one RGB edit. Cancel or Escape discards the draft. The numeric channels remain linear. Agents use the same command with `{"tool":"set_color","target":"albedo","hex":"#800AFF"}`. The other targets are `emission` and `light`. Omit `entity_id` to edit the selection. An explicit ID must identify a live entity. Only `set_selection` accepts zero to clear the selection. Use unsigned integer indices for components and fields.

## Place and inspect

Use **Create** or send `{"tool":"spawn_primitive","kind":"first","x":0,"y":1,"z":0}`. Positions are local to the root. The built-in pool provides **Cube**, **Sphere** and **Torus** in Create and the palette. Agents can use `cube`, `sphere` and `torus` or their existing aliases `first`, `second` and `third`. An asset pack without a shape catalog exposes only slot order. Use `inspect_scene` and read `mesh_kinds` for the current names. Light kinds are `point`, `spot` and `directional`. Both `camera` and `group` work independently of the catalog.

Use **+ Components** to attach a point light, camera, environment, animation, collider, [joint](#joints), [acoustic material](#sound-of-an-impact) or [role](#roles) to an existing entity, or a [component of the project](#components-of-a-project). The section of what it adds has a bin beside the title, which removes the component. Agents can send `{"tool":"add_light"}`, `add_camera`, `add_environment`, `add_animation` or `add_collider`, or name the component in `{"tool":"add_component","component":"Joint"}` and `remove_component`. These tools use the selection unless you supply `entity_id`. Repeating an attachment fails and preserves its values. A scene takes one Environment, so a second attachment fails and the status line names its owner. Attaching animation creates a `SceneAnimator` with default settings. The animation card of the Inspector edits the selected object if it has a pose of its own. For an object with a `SceneAnimator` but no pose, it says so and offers no controls. For any other selection it edits the object that drives slot 0. For agents, `{"tool":"set_animation","entity_id":7,"action":1,"value":2}` plays clip 2 on that object, and `slot` in place of `entity_id` names the driver of a slot. A request with both fails unless the object uses that slot. `{"tool":"add_cue","entity_id":7,"clip":1,"time":0.42,"kind":"custom","name":"blow","value":10}` adds a cue, as one step of Undo. `kind` is `audio`, `vfx`, `gameplay` or `custom`, and `custom` needs a `name` of up to 31 bytes. `value` and `weight` are its `payload_u32` and `payload_f32`. Without `clip` the cue acts in every clip. When `set_animation` refuses a slot, object, clip, morph target or action, `detail` in its reply gives the reason. Other failures return only `error`: `unknown_or_malformed_tool` for a malformed `slot` or `action`, `writes_locked`, `invalid_entity` for an ID that is not alive, `non_finite_value`, or `command_failed` if the edit could not be stored or, in Edit, its recovery checkpoint could not be captured.

An object with **Animation** also takes a **Blend space**, the component `AnimBlend`. It plays up to four clips by `param`, such as idle, walk and run by speed, wherever the base animation would play `clip0`. A layer does not blend: with `layer_clip` set to `clip0`, it plays that clip alone. A layer whose clip does not exist is ignored. Each `at` is the value of `param` at which its clip plays alone, in ascending order: `at0` 0 with `clip0`, `at1` 2 with `clip1`. A sample out of order, or whose clip does not exist, is ignored. With all fields at 0, `clip0` plays alone. The clips stay in phase. A cue of every clip keeps the times of `clip0`, and a cue of one clip acts at its own time while that clip weighs most. A project changes `param` in its systems.

An object with **Animation**, and each object below it, also takes a **Ragdoll bone**, the component `RagdollBone`. In Play, the body of that object drives bone `bone` of the nearest animated object, from itself up. `x`, `y` and `z` are the place of the bone in the body in meters, and the four `turn` fields its rotation as a quaternion, where all zeros is none. `weight` goes from 0, the clip, to 1, the body. Give each limb a velocity, a collider and a [joint](#joints) without a target, which then holds on to its parent. A system can copy such an object with `sim_spawn`, push it with `sim_apply_impulse` and raise the weights. If it replaces an object that the same tick removes, `sim_hand_pose(world, dead, heir)` lets it go on from the pose of that one, as the [first-person sample](../samples/fps_integration/README.md) does. Up to 16 objects are ragdolls at once. One more stays on its clip. Edit has no bodies and shows the clip.

For a camera, send `{"tool":"set_scene_choice","field":"proj_kind","value":1}` to choose orthographic projection. An optional `entity_id` targets a specific entity. Choose an integer from the table after attaching the component. Each change supports Undo and Redo. [Play and the Player](#camera-and-pointer-of-a-game) look through the camera, and the viewport in Edit does not.

| Component | Field | Options |
| --- | --- | --- |
| Camera | `proj_kind` | 0 perspective, 1 orthographic |
| Collider | `shape` | 0 from the mesh, 1 box, 2 sphere, 3 capsule, 4 none |
| Environment | `sky_mode` | 0 studio, 1 atmosphere, 2 dusk |
| Environment | `tonemap_mode` | 0 AgX, 1 ACES, 2 neutral |

- **Grid** toggles the perspective floor reference. **Fit** estimates framing from the selection and its children. The grid emphasizes every fifth division and fades toward the edges. Select an axis for a front, top or side view. **Back** restores the orbit from before the first axis change. **Home** restores the starting orbit. F11 or Shift+Space toggles the enlarged viewport.
- **World** and **Local** choose the axes for Move and Rotate. The rings turn the object about X, Y or Z, and the arrows and squares move it. Scale uses the axes of the object and clamps each value to 0.08-100. With a cataloged mesh selected, Ctrl+K -> **Drop to Floor** places the lowest point at world Y = 0. For a tilted object that is the lowest corner of the box around the mesh.
- Everything below an object turns and moves with it, and each part keeps its own size: the scale of a parent does not reach its children. **RX**, **RY** and **RZ** are the pitch, yaw and roll in the parent. The roll applies first and the yaw last. Agents send `{"tool":"set_rotation","pitch":0,"yaw":90,"roll":0}` in degrees, and an angle that they leave out stays. The scene root does not turn. Spot and directional lights aim with their object.
- Toggle **Snap** or hold Ctrl to snap temporarily. Click the interval to cycle move increments of 0.1, 0.5 or 1 unit, rotation increments of 5, 15 or 45 degrees and scale increments of 0.05, 0.1 or 0.25. Escape cancels the gesture.
- B opens Assets. Filter by type, search a title and click or drag a card. Pin a card for the session. Recent keeps eight distinct prefab IDs. Use a wide drawer for favorites and recent filters. Ctrl+1, Ctrl+2 and Ctrl+3 toggle Scene, Inspector and Assets. Use the application menu to reset the layout.
- P docks the profiler. On a wide display it can share the drawer with Assets. The 90-sample history shows reported GPU times and UI counts. A combined GPU pass includes other work. It cannot isolate UI rendering time. The body and contact counts are those of the last physics step.

## Light inspector

Select a light or attach **Point light** using **+ Components**. **Enabled** includes the light in the GPU list. Disabling it preserves its values. Range starts at 0.1 m. For a directional light or spot, set a new axis before clearing the previous one so the direction never reaches zero. The area option currently uses point attenuation.

Agents can issue `{"tool":"set_light","field":"intensity","value":35.5}` on the selection or supply `entity_id`. Fields include `enabled` (0 or 1), `kind` (0 directional, 1 point, 2 spot, 3 area), `color_r`, `color_g`, `color_b`, `intensity`, `range`, `dir_x`, `dir_y` and `dir_z`. Inspector and agent edits share the same validation, undo and redo.

For a spot light, set **Inner cone (deg)** below **Outer cone (deg)** between 0 and 90 degrees. The inspector and `set_light` fields `inner_deg` and `outer_deg` use degrees. The ECS retains cosines. **Cast shadows** (`shadows` set to 0 or 1) requests a shadow ray when local RT shadows are enabled and the six-ray per-pixel budget permits it. The SDF path has no local shadows.

## Colliders and bodies

Every mesh collides in Play. **Velocity** (V) makes an object move, and without it the object is a fixed obstacle. Its shape comes from the mesh: a ball for a sphere, a capsule for a sphere stretched upwards and a box for the rest, never thinner than 0.3 units. Choose **+ Components -> Collider** to change that.

An object of a [dropped `.glb`](ASSETS.md#drop-a-file-on-workbench) collides as it looks, at its scale on each axis. A fixed one has the triangles of its mesh, which stop what comes from their front side. One with Velocity has its convex hull, with up to 64 corners, or a thin box if the mesh is flat. Workbench and the Player build these shapes when the game starts, so a dense mesh delays it. Objects with the same mesh and scale share a shape. One that changes its scale in every tick builds a new shape each time.

| Property | Meaning |
| --- | --- |
| Shape | From the mesh, Box, Sphere, Capsule or None |
| Width, Height, Depth | Parts of the size of the object. A sphere takes the largest one. A capsule stands along the height and takes the larger side as its diameter |
| Friction, Restitution | From 0 to 1. Two bodies that touch use the geometric mean of their frictions and the lower restitution |
| Mass | Kilograms, for an object with Velocity |

A group with a collider is an invisible obstacle, 1 unit on each side before Width, Height and Depth. **None** lets everything pass, and with Velocity the object keeps moving at that speed. The parts of an object with Velocity do not collide, with a collider or without it.

Play and the Player grow the physics world and joint bank dynamically rather than capping them at a fixed body or joint count. Project code can also build a convex hull or a static triangle mesh from its own points (`sim_register_level_hull`, `sim_register_level_mesh`) and give it to an entity with `sim_set_level_collider`. It takes the scale of the entity. `+ Components` and MCP do not offer this.

`sim_set_voxel_collider(world, entity, solid, nx, ny, nz)` gives an entity without Velocity the surface of a grid of voxels. `solid` has one bit per voxel, `x + nx * (y + ny * z)`, from the lowest bit of byte 0 on. The grid starts at the entity, whose scale is the size of a voxel. Use one entity per chunk and call it again after an edit: the next physics step takes the new surface and wakes what rested on the old one. The time grows with the faces between solid and empty voxels, so collect the edits of a tick, set each chunk once and keep chunks small. Before you despawn a chunk for good, set it without solid voxels, or its triangles stay until the next call for any chunk. [`procgen_nav_terrain`](../samples/procgen_nav_terrain/README.md) digs craters this way.

Agents send `{"tool":"add_collider"}` and then `{"tool":"set_scene_choice","field":"shape","value":2}`. `set_field` writes the numbers.

### Layers and contacts

**+ Components -> Collision layers** (`CollisionLayers`) says in which layers a body is and which ones it touches, one bit per layer: 1, 2, 4 and so on. Two bodies touch if each is in a layer of the **Mask** of the other. Without the component, a body is in layer 1 and touches all. The editor and `set_field` write whole numbers up to 2^24, and a system can use all 32 bits. `physics_raycast`, `nav_block_bodies` and `ThirdPersonController.step` take a mask of the layers that they see.

A system reads which bodies began to touch in the physics step of its tick:

```mojo
for contact in sim_contacts(world):
    if (contact.a == door or contact.b == door) and contact.speed > 2.0: open_door(contact.point)
```

`a` and `b` are in no particular order, and the ground plane is an entity that is not alive. `speed` is the change of speed of the lighter body. The list has up to 64 pairs and drops the weakest. What rests on something when the scene starts is in the list of the first tick.

### Joints

A joint ties an object to another one or to the ground. One of the two needs **Velocity** to move. Choose **+ Components -> Joint**, then its kind:

| Kind | Holds | Leaves free |
| --- | --- | --- |
| Fixed | Position and rotation | Nothing |
| Distance | The two anchors **Rest length** units apart. At 0 it is a ball joint, which shows its **Axis** and under **Cone** a **High limit**. Above 0, that keeps the axis within that angle | Rotation |
| Hinge | The two anchors together | Rotation about its axis |
| Slider | Rotation | Movement along its axis |

**Other object (ID)** is the number that Scene shows beside an object. With 0 the joint holds on to the parent if that has a body, and otherwise to the ground. Adding a joint or entering an ID anchors the object where it stands. If you move one of the two later, or change the rest length, press **Anchor here**. Otherwise Play starts by pulling it back. A Distance joint keeps its rest length and moves the other anchor along the line between the two, or above the object if they were together.

The other anchor and the axis are in the frame of the other object, and the own anchor in that of this one, all without their scale. Limits and motor count from the pose at the start of Play, in radians for a hinge and in units for a slider. A low limit above the high one means no limits, and a motor force of 0 means no motor. A stiffness of 1 is rigid. During Play the section shows the angle or the travel of the joint.

Agents send `{"tool":"add_component","component":"Joint"}` and then `set_field` with the `target_entity` ID, a `kind` (0 fixed, 1 distance, 2 hinge, 3 slider) and the other fields. During Play, `inspect_entity` returns the angle or displacement as `travel`.

### Sound of an impact

A collision sounds like stone, or like metal for some of the built-in materials. **+ Components -> Acoustic material** chooses Metal, Stone, Wood or Glass instead (`material` 0 to 3 of `AcousticMaterial`). **Gain** goes from 0 to 2 and **Pitch scale** from 0.35 to 3.

### Roles

The systems of a project find an object by its role. In the templates, `move` is the one that the player controls. Select an object with a mesh, choose **+ Components -> Role** and click a name, or type a new one and press Enter. The roles that the object has are lit, and a click takes one away. A role names one object, so binding it to another one moves it there.

A scene holds eight roles and stores only their hashes. One that this session has not named shows as **Unnamed**. Agents send `{"tool":"bind_role","entity_id":3,"role":"move"}` or `{"tool":"unbind_role","role":"move"}`.

### Components of a project

After the first Play, **+ Components** also lists the components that the project registered, under the names of their structs. A new one starts with every field at zero. The Inspector and `set_field` edit its `Float32`, `Bool`, `Int`, `Int32` and `UInt32` fields, whole numbers up to 2^24. The scene stores the component, and a system reads it with `world.get[Health](entity)`. The scene keeps the names of its fields too, so a new session shows them before the first Play.

A struct whose fields change is another component. The scene keeps the old one until you remove it, and **+ Components** offers the new one. For an agent the name means the one that the object has, and the new one in `add_component`. Tags and components with sparse or cold storage are not listed.

## Files and playback

| Action | Input | Result |
|---|---|---|
| New Scene | Ctrl+N | Save changes first. New creates an untitled scene with one non-rendering root. The same command is available in the File menu, the palette and the agent bridge as `new_scene`. Undo and Redo switch documents. Save and Open prompt for a name until you choose a file. |
| Save As | Ctrl+Shift+S | Enter a local basename of 1–31 ASCII letters, digits, underscores or hyphens. The editor appends `.mscene`. Choose **Continue**, review the destination and choose **Save**. This replaces an existing file. |
| Save | Ctrl+S | Write the current scene in Edit. Save refuses a file that changed on disk, or one this document never read. Use Save As to replace it. The asterisk tracks edits, camera changes, Sirius GI and guide lobes since the last successful save or open. |
| Open by name | Ctrl+Shift+O | Enter a basename. Escape dismisses the dialog. |
| Reload current file | Ctrl+O | Save changes first. Load into a temporary world. A successful load selects the root and adds a history entry. Undo and Redo follow the scene name, saved revision, camera and lighting across Open. |
| Play or pause | Space, or **Pause** while project systems run | Start an isolated simulation or toggle pause. Editing files is disabled during simulation. |
| Step | Ctrl+K, Step One Frame | Advance a paused simulation by 1/60 second. Agents send [`play_step`](#play-from-an-agent), which also takes a tick count and held keys. |
| Restart | Ctrl+K, Restart from Authored Scene | Stop the simulation and create a fresh copy. |
| Stop | Stop or Escape after closing menus, help and the enlarged view | Discard the simulation and return to the original world and selection. |

Agents can send `{"tool":"save_scene","name":"hall"}` or `{"tool":"load_scene","name":"hall"}` using the same basename rules. A load requires a clean document. If a different destination already exists, or the active file changed on disk, an unconfirmed save returns `confirm_overwrite`. Supply `"confirm":true` only after confirming the replacement. Omit `name` to save or reload the active file.

### What survives a save

- **On disk** · A `.mscene` stores the Planar ECS snapshot, the name and fields of each component, editor camera and Sirius GI flags. Moving the orbit can mark a document modified even if no object moved. A camera component belongs to its entity, and in Play and the Player it draws the view in place of that orbit.
- **In memory** · Undo history and the Play world live in the current session. A successful Open stages the incoming world and a history entry before replacing the current world. Undo can return to the previous document while its entry remains available. It cannot reverse a disk replacement.
- **Outside the scene** · Keep the project manifest, systems sources and matching asset pack alongside your scene backups. Saving the scene does not bundle them or create a standalone Player build.

A scene holds up to 65,535 entities. When a game in Play or the Player fills it, the log says so once and new entities are not created. Save and Open allow up to 64 MiB for the ECS snapshot. The 96-byte header, up to 256 schema entries and up to 1024 field records of 48 bytes each are counted separately. A valid scene file can therefore exceed 64 MiB. If the Console says that a scene **is too large**, its snapshot exceeds the limit. The current scene stays open.

A component that no loaded type reads stays on its objects and in every later save. The Console names it once, such as `Health (objects: 3): kept, no loaded type reads it`: when the scene opens for a type of the engine, and after the first tick of Play for one of the project. `saved without field names` marks a component that a later build can only recognize while its struct does not change.

### Check a Play session

Play stages another world in memory. Pause leaves that copy active. **Step One Frame** advances it by 1/60 s and returns to Pause. **Restart from Authored Scene** discards the running copy and starts again. Stop returns to the authored world and restores the original selection if it is still live.

To test physics on a scratch copy of `pedestal`, select the sphere in Edit, set Y to 2 and ensure it has Velocity. Use V once if the component is absent. Start Play and open Ctrl+K → **Toggle Physics Bounds in Play**. Pause and step to compare the collision box with the visible mesh. Stop and check the authored Y of 2. Keep any experiment you want under a separate scene name.

- The built-in startup scene makes renderable objects with Velocity bob and turn during Play. Creating a scene or opening a saved scene disables this demo animation.
- At Play startup the editor adds a ground plane at Y = 0. Objects with Velocity are dynamic bodies. The rest are fixed obstacles when their world Y is above -0.2 or they have a [collider](#colliders-and-bodies). Disabled entities, prefab definitions, groups without a collider and the parts of an object with Velocity are skipped.
- Bodies follow what the project does to its entities: a spawned, despawned, resized or moved entity has its new collider at the next physics step. A child with Velocity keeps the pose of its body, so moving its transform has no effect. The world holds 64 bodies more than the scene had entities at startup, and never fewer than 256.
- A collider takes the rotation of its entity. An object with Velocity can tip over and roll. Its parts turn with it and keep their size. One that hangs from another object with Velocity shows only its yaw. The overlay checks at most the first 96 body slots.
- With a skinned mesh in the asset pack, **+Cue** in the **Animation & Morphs** card of the Inspector marks the current time of the clip on screen, and the cue acts only while that clip plays. During Play the mark sounds as a footstep at the animated object each time the clip crosses it. With a name in the field below, it is a `custom` cue for the [systems of the project](#play-with-project-systems) instead. Each row shows the clip, or `all` for a cue of every clip. A cue of one clip also acts when a layer plays the clip, on the clock of the layer. The preview in Edit stays silent and leaves a saved `fsm_trigger` for Play. Play starts every clip from the beginning, as the Player does. The card has a button for each clip and a field for each of up to eight morph weights, which a clip can move. Editing one stores all of them on the object as they are on screen, and they stay there until you remove **Morph weights** with its bin. Cues and morph weights belong to the object that has **Animation**: the scene stores them, Undo covers them and the Player plays them. An object holds up to 32 cues. Removing **Animation** removes both, the blend space and the ragdoll bones of the limbs, and the card hides their controls while no object drives the skin. Cues of scenes from v0.5.0 and earlier act in every clip, and never for a layer.
- Physics runs before the project's tick. While a text widget consumes the keyboard or the camera is being dragged, the project input map drops the presses, motion and scroll that no tick has read, and releases held keys, buttons and sticks. Release the drag or finish the edit, then press the key or move the stick again.

### Test a project with a script

`malphas playtest walk.json` builds the project in the current folder and runs the script in a headless Workbench. It exits with 0 if every step passes and with 1 otherwise. A second argument selects another project folder, and `--json` prints the result as JSON. It needs Linux, and a release archive or a checkout with the PAL, the shaders and the editor core built.

```json
{"scene": "main", "steps": [
  {"tool": "bind_role", "entity_id": 3, "role": "move"},
  {"play": true},
  {"ticks": 60, "keys": ["D"]},
  {"expect": {"role": "move", "axis": "x", "delta": 2.0, "tolerance": 0.05}},
  {"capture": "walk.png"},
  {"restart": 20},
  {"expect": {"errors": 0}}
]}
```

| Step | Effect |
| --- | --- |
| `play` | `true` starts Play paused at tick 0. `false` stops it. |
| `ticks` | Advances that many ticks of 1/60 s with `keys` held, as [`play_step`](#play-from-an-agent) does. |
| `expect` | Checks the displacement of `role` along `axis` since Play or the last restart began, within `tolerance` (0.01 by default). `errors` checks the number of errors logged by the editor. |
| `restart` | Stops and starts Play that many times. |
| `capture` | Writes the viewport to a PNG file, relative to the current folder. |
| `replay` | Starts Play with the [recording](#record-and-replay-play) of that name in the project folder and waits for its end. Play must be stopped before it. `"hashes": true` also compares the state hashes, for a run with the build that recorded them. |
| `record` | Starts Play paused at tick 0 and records the `ticks` after it under that name, until `{"play": false}`. A later `replay` of the same script can play it. The file goes away with the run, and the name must be one that the project does not use. |
| `tool` | Sends any other request to the editor. The starter scene binds no roles, so the example binds one. |

The first failed step ends the run and prints the newest Console lines. A run also fails if the game crashes or the editor leaks memory pages. `scene` is optional and defaults to the first scene of the project. The editor opens the project through symlinks and refuses to save through them, so its scenes stay unchanged.

### Closing the Linux window

Finish any active field edit, drag or file dialog before closing. A window close request stops Play or Pause and returns to the authored world. If Stop fails, the window stays open. A clean scene closes immediately. For a modified scene, choose one of the following actions.

- **Cancel** or **Esc** keeps the scene and edits open in Edit mode.
- **Save** closes after a successful write. An untitled scene first asks for a name and confirmation. Cancelling that dialog leaves the scene open. If a save fails, check write access and disk space, then retry or cancel and use Save As.
- **Discard** closes without writing the changes.

This prompt covers normal window close requests on Linux.

### Recovery copies

While a scene has unsaved edits, the editor writes `<name>.mscene.recovery` beside the scene file, or `+untitled.mscene.recovery` for an untitled one. The first copy is immediate, later ones wait 60 seconds or until the editor goes idle, and a failed write retries after five seconds. Entering Play writes one first, and so does an editor that stops for SIGTERM, a failed tick or a failed frame. Camera moves alone write none. Saving deletes the copy. **Discard** on close keeps it.

Opening a scene that has a copy from an earlier run shows **Recover** and **Discard copy**. Ignoring the offer keeps the copy and writes no new ones for that scene until you choose. Recover leaves the document modified, and Undo returns to the file's content. Edits made after the last write can still be lost.

## Troubleshooting

| Symptom | Check and next action |
|---|---|
| **Requires built-in meshes. Launch the project editor** or unexpected shapes | Save pending work separately. Relaunch with `pixi run project-editor` for the template and sample scenes. For another pack, reopen with the original mesh order before making edits. |
| **Launch the project editor with this project to load its pack** | The manifest names a `pak`, and this session has a scene pack but was not started with this folder path. Relaunch with `pixi run project-editor "../My Game"`. If you did, open the project by its absolute path without symbolic links, `..` or a trailing slash. This check does not compare the name in `pak`, and a session on the built-in shapes opens the project without its pack. |
| **Cannot read malphas.project or unsupported schema** | Check the selected folder and the [manifest fields](#project-files-and-startup-order). Remove spaces around separators and check for duplicate keys. A valid manifest also needs a readable first scene. |
| **Stop playback first** or **Save changes before changing documents** | Stop even if paused. Commit the current field, finish any drag, then save the document. Check whether orbit or guiding changes explain a remaining asterisk. |
| Save As appears to do nothing | The first confirmation shows a replacement warning for any destination. Review the basename. Choose **Save** only when the target is correct. If **Continue** is missing, check the name rules. |
| **Save failed** or **Save failed: snapshot overflow** | Keep the editor open. Check the destination directory, write access and disk space. Try a fresh basename for an I/O failure. A new name cannot increase snapshot capacity. Preserve the last known-good file and avoid reloading over unsaved work. |
| **Cannot read main.mscene** or **main.mscene is damaged** | Check the active project, basename and file size. The open scene stays in place. Preserve the suspect file and try a separate known-good copy. |
| **main.mscene needs a newer Malphas** | A later release saved it. The parentheses give the format, flags or snapshot version that this build does not know. Open it with that release. |
| **Edit applied without history. Save to keep it** | The change is live. Save a separate copy before undoing. The next Undo can return to the last complete snapshot and skip the unrecorded change. |
| **Play failed. Scene unchanged** or **PIE: Snapshot OOM** | The editor needs the authored world, a snapshot and the disposable world at the same time. Save in Edit. Try the small template to distinguish a scene-size problem from a launcher problem. |
| **Data only** after reopening the project | Launch the trusted folder explicitly. The systems loader compares the active project path byte for byte with the absolute launch path. A relative path to the same folder can give a different result. |
| **Last good build** or **Systems failed** | Read Console and the launch terminal. The former retains the previous code. The latter has no usable module. Correct the source, save and wait for **Project systems loaded**. Relaunch after changing the manifest or systems directory, and after **Incompatible project module**, which means that the engine sources changed since Workbench was built. |
| A scene is missing after closing | Reopen the project and use Ctrl+Shift+O with the saved basename. The recent list remembers folders. If edits were never saved, open the scene (or press Ctrl+N for an untitled one) and look for the recovery offer. |

## Build and reopen a small Sanctum

![A simplified Sanctum made in Workbench with the camera selected](assets/workbench_sanctum_editor.png)

The three [editable scenes](../examples/scenes/) use the built-in cube, sphere and torus. An asset pack can place unrelated geometry in those slots. On Linux, run these commands from the repository root to edit scratch copies using the built-in pool. The shell stays in the temporary directory for the reopen test.

```sh
pixi run build-shaders
pixi run build-pal
pixi run build-editor
engine="$PWD"
scratch="$(mktemp -d)"
cp examples/scenes/*.mscene "$scratch/"
cd "$scratch"
MALPHAS_RESOURCE_DIR="$engine" "$engine/build/verify/pal_posix" --core "$engine/build/host-editor/libmalphas_core.so" \
    --shaders "$engine/build/shaders" --pak @builtin --width 1440 --height 900
```

Open **sanctum**, **studio** or **terraces** with Ctrl+Shift+O. In Studio, select a sphere to inspect the two roughness gradients. In Terraces, move the stair blocks and adjust the emissive lamps. These examples demonstrate editing. Inspect the [Play collision rules](#check-a-play-session) before using them to test motion.

To build the pictured scene from an empty document, choose **File → New Scene**. Use **Create** in the tree. Enter local positions and scale in the inspector. Use the Material tab for surface values. The following dimensions are in scene units.

1. Make a 9 × 0.2 × 9 floor. Add an 8 × 4.8 × 0.24 back wall at (0, 2.4, −3.3) and a narrower teal inset. Stack two shallow slabs to form steps.
2. Place two pillars at X = ±3.16, Z = −1.56. Use 0.51 × 4.38 × 0.51 shafts, copper caps and bases. Add a lintel, two gold vertical strips beside the inset and two copper floor inlays.
3. Build the plinth from two boxes. Center a teal torus at (0, 2.11, −0.94) and a gold sphere at (0, 2.11, −0.88). Scale the torus to (2.65, 2.65, 0.98) and the sphere uniformly to 0.86. For the sphere use linear RGB (0.93, 0.62, 0.18), roughness 0.13 and metallic 0.98.
4. Add a warm point light at (−1.6, 2.1, 1.2) with intensity 15, a cool point at (1.6, 2.5, 0.9) with intensity 18 and a spot at (0, 4, 0) with intensity 12. Add a perspective camera with 45° field of view. The saved editor orbit looks at (0, 2, −1) from distance 10.45, yaw −0.15 and pitch 0.11 radians. To play from that same view, place the camera at (-1.55, 3.15, 9.27) with the yaw, pitch and distance of the orbit.
5. Check for 25 entities including the root, 20 meshes, three lights and one camera. Save as **my_sanctum**. Close Workbench, repeat the last launch command in the same directory, open **my_sanctum** and immediately save as **reopened**. Run `cmp my_sanctum.mscene reopened.mscene`. Expect no output and exit status 0 for this immediate, unchanged round trip. Avoid moving the viewport between Open and Save As.

**Check the saved revision.** In a scratch copy of **sanctum**, set entity 21’s albedo tint to `#800AFF` and save. Set light 22’s intensity to 35.5 and save again. Undo restores intensity 15 and shows `*`. Redo clears `*` if the camera and Sirius settings still match. Saving that same revision preserves its ECS epoch and reproduces the saved bytes, even after idle frames.

Now undo twice, saving after each step. The first save records the purple sphere and the light at 15. The second Undo restores the original gold tint and shows `*` again. Saving a different revision uses the live ECS epoch, so its checksum can differ from an older file with the same properties. Redo twice, saving after each step. Expect the purple tint first and intensity 35.5 second. A new edit after Undo discards the redo path.

Copy any scenes you want to keep out of the temporary directory. Run `cd "$engine"` before returning to Pixi tasks.

## Connecting host services

Rebuild the native host together with the editor. For unconfirmed agent saves to a different name, the host must support bit 0 of the write flags for atomic create-only publication and return `-9` when the destination exists. A probe with this flag, an empty path and zero bytes must return `1` without writing. An older host that ignores the flag cannot publish an unconfirmed Save As.

These entry points live in `runtime/workbench/`. Supply data on the editor thread between frames. The native host identifies its built-in geometry through `GpuTelemetry.reserved0` before the first tick, even without GPU timestamps. External pack catalogs still need a provider.

| Service | Editor entry point | Host responsibility and acceptance test |
|---|---|---|
| Spawnable geometry | `mesh_sources.mojo`, `state.meshes.begin_pack()` then `bind(kind, slot, mesh_count, bottom_y)` | Publish only real shapes. Each slot must be unique, below the active count and within 0–4095. Supply the unscaled local minimum Y in scene units. Verify Create, Replace, Drop to Floor and Undo against two pack orders. Without a provider, Create labels the first three slots by order. |
| Material menu | `asset_catalog.mojo`, `state.materials.begin_pack()` then `bind(handle, name)` | Publish up to 32 distinct handles from 1–65535 and printable ASCII or Latin-1 names of 1–48 UTF-8 bytes. Zero requests cycling. An empty published menu disables choices. Check each bind result. Without a catalog, the built-in pool uses the native palette. Other hosts fall back to the ten Sanctum slots and may mislabel other packs. |
| Close | [Window close](../runtime/workbench/window_close.mojo) and [host flags](../pal/malphas_abi.h) | Set `MALPHAS_FRAME_FLAG_CLOSE_REQUEST` on a native request and continue ticking. Destroy the window only after `MALPHAS_FRAME_FLAG_CLOSE_APPROVED`. Consume each request once. The Linux Wayland adapter clears the pinned Stolas backend’s private close latch after delivery. On macOS, Stolas itself keeps the window open after the click and reports it once. Recheck that behavior when updating Stolas. |

Reset all published catalogs when the active pack changes. Request a redraw after publishing. A file scan can find an archive that differs from the active GPU pool. The host must identify the active pack. Durable cross-pack remapping requires persistent asset identity in the scene format.

## Checks

Run `pixi run test-workbench` for the editor tests included in `pixi run test`. This includes two in-memory documents, history allocation failure, grouped colliders, playback and recovery. Each shard needs up to 7 GB, so only as many run at a time as fit in free memory. `--jobs N` overrides that. To measure CPU time and PAL allocations with a synthetic frame queue, run the session metrics separately.

```sh
pixi run mojo run -I packages -I modules -I runtime -I tests \
    -I deps/stolas/src -I deps/phoenix/src tests/test_workbench_session_metrics.mojo
```
