# First-person integration sample

A small first-person game that starts at a title, saves, loads, changes scene and ends. It ships no asset files: the rooms and the foes are cubes of Workbench, and the HUD and the crosshair are quads.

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

A foe walks straight to a player it sees, takes three shots and hits within 1.6 m. Clear the yard, step on the green pad and clear the vault. A win or a death returns to the title, where **CONTINUE** loads the saved game.

## Where things are

- [`run.mojo`](systems/run.mojo) holds the progress as one resource with `SavedState` and `SessionState`, so it goes into the saved game and into the next scene. The ECS snapshot keeps the positions of the player and the foes.
- [`menu.mojo`](systems/menu.mojo) draws the title and the pause menu, and asks the host to save, load, change scene and quit.
- [`combat.mojo`](systems/combat.mojo) moves the player and the foes, and shoots with `physics_raycast`.
- [`build_scenes.py`](build_scenes.py) writes `yard.mscene` and `vault.mscene` through a headless Workbench. With `--check` it compares them with the committed files.

## Limits

A saved game does not hold the velocity of the player or the pause between two blows, so a load starts at rest. The sample has no dynamic bodies and no skinned meshes. It therefore says nothing about spin, sleep, contacts, joint impulses, animation clocks or the order in which freed entity slots are reused after a load, which issue #669 tracks.

## Verify it

With Xvfb, Lavapipe and the products of `build-pal`, `build-shaders`, `build-player` and `build-editor`:

```bash
LVP_ICD="$(ls /usr/share/vulkan/icd.d/lvp_icd*.json /etc/vulkan/icd.d/lvp_icd*.json 2>/dev/null | head -n 1)"
VK_ICD_FILENAMES="$LVP_ICD" MALPHAS_DISABLE_RT=1 pixi run test-fps
```

[`test_fps_integration.py`](../../tests/test_fps_integration.py) plays the packaged Player with X11 input until the win, with a save that a second process loads. It also repeats a script of ticks with a kill in Workbench and compares the state hashes, checks the scenes against their script, and lets the foes kill an idle player.
