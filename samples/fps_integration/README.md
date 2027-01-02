# First-person integration sample

A small first-person game that starts at a title, saves, loads, changes scene and ends. Its only asset is `assets/foe.mpak`, a cube for the rooms and a foe of seven boxes, one for each of its bones. The HUD and the crosshair are quads.

```bash
pixi run play-fps
```

| Input | Action |
| --- | --- |
| W A S D, Shift, Space | Walk, run and jump |
| Mouse, or Left and Right | Turn. The first click captures the pointer and also shoots |
| Click or F | Shoot, once per press |
| P | Open or close the pause menu, with **RESUME**, **SAVE**, **CONTROLS** and **QUIT** |
| R | Leave the game for the title, except from a menu |

**CONTROLS** gives F, Space and R another key, or the middle or right mouse button, and each of them a gamepad button too. At first A jumps. Escape keeps the old one. W, A, S, D, Q, P, the D-pad and the guide button are taken. The sample remembers the choice in `settings.mset`, beside its saved game.

A foe walks straight to a player it sees and around what stands in its way. When it loses the player, it goes to where it last saw them, turns around there for a few seconds and walks back to its post, the place where it came in. It takes three shots and strikes within 1.6 m. A strike lands 0.42 s after it starts and takes 10 health, unless the player has stepped back by then. Foes come in two waves per scene, of 2 and 1 in the yard and of 3 and 2 in the vault. A dead foe falls along the last shot and stays as a corpse, up to four at once. Shots, the sight of a foe, the player and the other foes go through corpses. A marker and a health bar follow each foe alive, and the minimap shows them all. Clear the yard, step on the green pad and clear the vault. A win or a death returns to the title, where **CONTINUE** loads the saved game.

## Where things are

- [`run.mojo`](systems/run.mojo) holds the progress as one resource with `SavedState` and `SessionState`, so it goes into the saved game and into the next scene. `Foe` is a component with the health of a foe. The ECS snapshot keeps it, and the positions of the player and the foes. A save from before the waves does not fit `Run`, so the engine drops that state, logs it and the title shows.
- [`menu.mojo`](systems/menu.mojo) draws the title, the pause menu and the controls, and asks the host to save, load, change scene and quit.
- [`controls.mojo`](systems/controls.mojo) builds the input map for `sim_bind_input` and keeps the keys with `sim_store_settings`. While a row waits for a key, it binds a map whose context is off, so that Enter and R can be chosen too.
- [`combat.mojo`](systems/combat.mojo) moves the player and the foes, and shoots with `physics_raycast`. `sim_spawn` copies each foe from the hidden object with the role `foe`. All foes share one `BehaviorTree`, and each has a `Blackboard` with what it knows. `NavAgents` of `gameplay` walks them over a grid that `nav_block_bodies` fills from the physics bodies in each tick. A hit is a typed event, and its damage or the death of the foe a deferred command. A foe plays clip 0 to walk, clip 1 to strike and clip 2 while it stands still. The strike has the custom cue `blow` with the damage as its value, which `sim_crossed_cues(world)` delivers. A dead foe gives way to a copy of the hidden object with the role `fallen`, whose seven bodies hang together by joints. Each one has a `RagdollBone`, whose weight goes from 0 to 1 in 0.15 s and hands the bone from the clip to the body. `sim_hand_pose` gives the copy the pose in which the foe died, and `CollisionLayers` puts its bodies in a layer that the rays, the player and the paths leave out.
- [`build_scenes.py`](build_scenes.py) bakes `assets/foe.mpak`, and writes `yard.mscene` and `vault.mscene` with the cues through a headless Workbench. With `--check` it compares them with the committed files.

## Limits

A saved game does not hold the velocity of the player, so a load starts at rest. It does not hold the trees and the agents of the foes either. After a load, a foe stands where the save has it, forgets its search and walks to the nearest post, unless it sees the player. The time until the next blow is the clock of the clip, which the saved game has. The only dynamic bodies are those of the corpses, and no test loads a game while one still falls.

The bodies of a corpse start upright. What is drawn starts in the pose in which the foe died, and moves to the bodies in 0.15 s.

## Verify it

With Xvfb, Lavapipe and the products of `build-pal`, `build-shaders`, `build-player` and `build-editor`:

```bash
LVP_ICD="$(ls /usr/share/vulkan/icd.d/lvp_icd*.json /etc/vulkan/icd.d/lvp_icd*.json 2>/dev/null | head -n 1)"
VK_ICD_FILENAMES="$LVP_ICD" MALPHAS_DISABLE_RT=1 pixi run test-fps
```

[`test_fps_integration.py`](../../tests/test_fps_integration.py) plays the packaged Player with X11 input until the win, with a save that a second process loads. It rebinds two keys and finds them in a second process. It also repeats a script of ticks with a kill in Workbench and compares the state hashes, waits until a dead foe lies still, checks the scenes and the pack against their script, lets the foes kill an idle player, hides behind the cover until a foe comes around it, and steps back from a strike before it lands.
