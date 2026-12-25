# Playable slice

[`playable_slice/`](playable_slice/) is a small game made as an ordinary Malphas project: a walled room, obstacles, a character that walks, runs and jumps, and a camera that follows it. It runs in the same Player and Workbench as any other project.

## Play it

From a source checkout on Linux, with a desktop session and a Vulkan 1.3 driver:

```bash
pixi run play-slice
```

| Input | Action |
| --- | --- |
| W A S D | Move relative to the camera |
| Shift | Run |
| J | Jump |
| Mouse | Orbit the camera |
| Space | Pause and resume the simulation |
| R | Restart from the authored scene |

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

[`tests/test_playable_slice.py`](../tests/test_playable_slice.py) opens the packaged Player in an X11 window under Xvfb. It presses keys through the XTEST extension, so the X server delivers them and the XCB host reads them as it does on a desktop. The character has to fall to the floor, walk right with D, stop at the wall without entering it, jump with J, and land. The test reads positions from the `PLAYER` lines that the project prints and compares window captures. It saves them as `build/visual-ci/slice_*.png`, and [Visual CI](../docs/VISUAL_TESTING.md) runs it on Lavapipe.

NVIDIA driver 580.82.07 did not present to Xvfb. On such a driver, render the fall and landing without a window:

```bash
build/playable_slice/bin/malphas-project-player --headless-render --max-frames 900 --screenshot "$PWD/build/slice.ppm"
```

## Add a system

[`systems/__init__.mojo`](playable_slice/systems/__init__.mojo) runs the systems of the slice in order. A new one is a file beside [`character.mojo`](playable_slice/systems/character.mojo) and one more call in `tick`. State that outlives a frame goes in an ECS resource, as `SlicePlayer` does, so that R clears it.

| Next system | Where it connects |
| --- | --- |
| Navigation | Sweep and overlap against `sim_physics(world)`, the physics world that the host has already stepped this frame. |
| Behavior | Run before `tick_character` and move each agent with its own `ThirdPersonInput` and `ThirdPersonController`. |
| Animation | Read `SlicePlayer.controller.locomotion` and `facing_yaw` after `tick_character` to select and orient a clip. |
| GPU particles | Write to the host swarm table, which arrives as an [ECS resource](../docs/VOXEL_GPU_SWARM.md). A change in `landing_count` or `footstep_count` of the controller marks when to emit. |

[`build_scene.py`](playable_slice/build_scene.py) regenerates `main.mscene` through a headless Workbench. Edit its `BOXES` table to change the room. The test depends on the position of the teal wall.
