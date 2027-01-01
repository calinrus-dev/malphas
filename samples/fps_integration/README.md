# First-person integration sample

A small first-person game that starts at a title, saves, loads, changes scene and ends. Its only asset is `assets/foe.mpak`, a cube for the rooms and a foe of two boxes on two joints. The HUD and the crosshair are quads.

```bash
pixi run play-fps
```

| Input | Action |
| --- | --- |
| W A S D, Shift, Space | Walk, run and jump |
| Mouse, or Left and Right | Turn. The first click captures the pointer and also shoots |
| Click or F | Shoot, once per press |
| P | Open or close the pause menu, with **RESUME**, **SAVE** and **QUIT** |
| R | Leave the game for the title |

A foe walks straight to a player it sees, takes three shots and strikes within 1.6 m. A strike lands 0.42 s after it starts and takes 10 health, unless the player has stepped back by then. Clear the yard, step on the green pad and clear the vault. A win or a death returns to the title, where **CONTINUE** loads the saved game.

## Where things are

- [`run.mojo`](systems/run.mojo) holds the progress as one resource with `SavedState` and `SessionState`, so it goes into the saved game and into the next scene. The ECS snapshot keeps the positions of the player and the foes.
- [`menu.mojo`](systems/menu.mojo) draws the title and the pause menu, and asks the host to save, load, change scene and quit.
- [`combat.mojo`](systems/combat.mojo) moves the player and the foes, and shoots with `physics_raycast`. A foe plays clip 0 to walk and clip 1 to strike. The strike has the custom cue `blow` with the damage as its value, which `sim_crossed_cues(world)` delivers.
- [`build_scenes.py`](build_scenes.py) bakes `assets/foe.mpak`, and writes `yard.mscene` and `vault.mscene` with the cues through a headless Workbench. With `--check` it compares them with the committed files.

## Limits

A saved game does not hold the velocity of the player, so a load starts at rest. The time until the next blow is the clock of the clip, which the saved game has. The sample has no dynamic bodies. It therefore says nothing about spin, sleep, contacts, joint impulses or the order in which freed entity slots are reused after a load, which issue #669 tracks.

## Verify it

With Xvfb, Lavapipe and the products of `build-pal`, `build-shaders`, `build-player` and `build-editor`:

```bash
LVP_ICD="$(ls /usr/share/vulkan/icd.d/lvp_icd*.json /etc/vulkan/icd.d/lvp_icd*.json 2>/dev/null | head -n 1)"
VK_ICD_FILENAMES="$LVP_ICD" MALPHAS_DISABLE_RT=1 pixi run test-fps
```

[`test_fps_integration.py`](../../tests/test_fps_integration.py) plays the packaged Player with X11 input until the win, with a save that a second process loads. It also repeats a script of ticks with a kill in Workbench and compares the state hashes, checks the scenes and the pack against their script, lets the foes kill an idle player, and steps back from a strike before it lands.
