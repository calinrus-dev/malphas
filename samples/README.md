# Playable slice

![The avatar collects a beacon in a burst of particles. The checkpoint pad, the patrol drone and the HUD are in view](../docs/assets/playable_slice.webp)

[`playable_slice/`](playable_slice/) is a small game made as an ordinary Malphas project: a walled room, obstacles, a character that walks, runs and jumps, three beacons to collect, a checkpoint pad and a patrol drone. The camera follows on a spring arm that shortens in front of a wall and shakes on landings and bumps. Footsteps, takeoffs, landings, pickups and the checkpoint each emit a burst of GPU particles and a sound. A bump into a wall only sounds. The beacons bob and pulse until they are collected. A theme plays in a loop.

The drone flies between three posts and plans its way around the obstacles on a navigation grid baked from the physics bodies. It follows a player it sees within 2.5 m, but not one who touches a pillar, because the grid is blocked there. It flees to a post when the player comes closer than 1.2 m. A patrol that the player cuts short ends with an alert. A siren sounds over a quieter theme for as long as the drone gives chase.

The HUD shows the beacons collected, the stamina and whether the next respawn is at the start or on the pad. The Player and Workbench draw it. P opens a menu that pauses the player and the drone, with buttons to resume, to return to the respawn point and to start a new game.

The slice runs in the same Player and Workbench as any other project. For generated terrain, GPU voxels and a crowd, see [`procgen_nav_terrain/`](procgen_nav_terrain/README.md).

## Play it

From a source checkout on Linux, with a desktop session and a Vulkan 1.3 driver:

```bash
pixi run play-slice
```

| Input | Action |
| --- | --- |
| W A S D, left stick or D-pad | Move relative to the camera |
| Shift | Run. Stamina lasts 2.5 s and refills in 4 s. Once empty, it has to reach 30% before the next run |
| Space, J or gamepad A | Jump |
| Mouse | Orbit the camera. A click captures the pointer, so the turn does not end at the edge of the window, and Escape releases it |
| P or gamepad Start | Open or close the menu. The mouse, Tab, the arrows, the D-pad or the left stick move between its buttons, and a click, Enter or gamepad A chooses |
| M | Mute or unmute all sound |
| R | Restart from the authored scene |
| F11 | Enter or leave fullscreen |

The task builds the Player and packages the project in `build/playable_slice`. To play again without a build, run `build/playable_slice/bin/malphas-project-player`. To edit the slice, run `pixi run project-editor samples/playable_slice` and press F5 to play it.

## Verify it

Install `xvfb` and `mesa-vulkan-drivers`, then:

```bash
pixi run build-pal
pixi run build-shaders
pixi run build-player
LVP_ICD="$(ls /usr/share/vulkan/icd.d/lvp_icd*.json /etc/vulkan/icd.d/lvp_icd*.json 2>/dev/null | head -n 1)"
VK_ICD_FILENAMES="$LVP_ICD" MALPHAS_DISABLE_RT=1 pixi run test-slice
```

[`tests/test_playable_slice.py`](../tests/test_playable_slice.py) opens the packaged Player in an X11 window under Xvfb. It presses keys through the XTEST extension, so the X server delivers them and the XCB host reads them as it does on a desktop. One test falls to the floor, walks right with D over the checkpoint and into a beacon, stops at the wall without entering it, jumps with Space and lands. The pickup burst and the landing dust have to appear in the window captures. Another test turns the camera with the mouse, backs into the wall and checks that the arm shortens in small steps with the eye inside the room. Then it jumps over the low wall with J and has to return to the checkpoint. The third test measures the bob and the pulse of a beacon over a few seconds of captures and follows the drone past both pillars. It then walks up to the drone until it gives chase, walks into it until it flees, and runs until the stamina bar shortens. The fourth test opens the menu, respawns with a click, resumes with the keyboard and checks that the player stands still in between. Then it collects a beacon, chooses **NEW GAME** and has to land at the start without the beacon or the checkpoint. A fifth one fails on purpose with a key down and checks that no process or display is left. The tests read positions, camera, score, sounds and drone state from the `PLAYER`, `BURST`, `CUE`, `DRONE`, `GUARD` and `MENU` lines that the project prints. The captures are saved as `build/visual-ci/slice_*.png`, and [Visual CI](../docs/VISUAL_TESTING.md) runs it on Lavapipe.

NVIDIA driver 580.82.07 did not present to Xvfb, and 620.85.02 does. On a driver that does not, render the fall, the landing burst and its shake without a window:

```bash
build/playable_slice/bin/malphas-project-player --headless-render --max-frames 900 --screenshot "$PWD/build/slice.ppm"
```

## Add a system

[`systems/__init__.mojo`](playable_slice/systems/__init__.mojo) runs the systems of the slice in order. A new one is a file beside [`character.mojo`](playable_slice/systems/character.mojo) and one more call in `tick`. State that outlives a frame goes in an ECS resource, as `SlicePlayer` does, so that R clears it.

[`arena.mojo`](playable_slice/systems/arena.mojo) finds the beacons and the pad by the role that the scene gives them, and [`effects.mojo`](playable_slice/systems/effects.mojo) holds the look of each burst. For a new effect, add a `Burst` there and pass it to `emit_burst` where the event happens. `emit_foley` and `emit_strike` queue its sound in `sim_cues(world)`, which the host plays after the tick. [`motion.mojo`](playable_slice/systems/motion.mojo) holds the tweens.

[`sound.mojo`](playable_slice/systems/sound.mojo) plays the WAV files of `assets/` with `sim_play_music` and `sim_play_clip`, and turns the music bus down during a chase. [`build_sounds.py`](playable_slice/build_sounds.py) writes both files. Run it after an edit.

[`readout.mojo`](playable_slice/systems/readout.mojo) draws the HUD with `malphas_hud` into `sim_hud(world)`, which holds up to 512 quads. Each letter costs the host one primitive, which samples the font atlas `assets/ui_atlas.mui`. Without that file the Player logs a warning and draws each filled pixel run of a letter as a rectangle.

[`menu.mojo`](playable_slice/systems/menu.mojo) passes its buttons to `HudOverlay.choose` and draws them. While it has the tick, the systems after it do not run. **NEW GAME** loads `main.mscene` again with [`sim_change_scene`](../docs/WORKBENCH.md#change-the-scene).

[`drone.mojo`](playable_slice/systems/drone.mojo) is an example of an agent: it bakes a `NavGrid` from `sim_physics(world)`, the physics world that the host has already stepped this frame, and plans again four times a second. A `BehaviorTree` chooses between patrol, chase and evasion from two flags on a `Blackboard`. When a flag changes, the tree halts, its `halted` hook drops the path of the running action, and it chooses again.

| Next system | Where it connects |
| --- | --- |
| Animation | Read `SlicePlayer.controller.locomotion` and `facing_yaw` after `tick_character` to select and orient a clip. |

[`build_scene.py`](playable_slice/build_scene.py) regenerates `main.mscene` through a headless Workbench. Edit its `BOXES` table to change the room and `REACTIVE` to move the beacons and the pad. The posts of the drone are in `drone.mojo`. The tests depend on the teal wall, the low wall, both pillars, the posts, the pad and `beacon_0`.
