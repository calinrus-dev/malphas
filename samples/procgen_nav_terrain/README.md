# Procedural terrain and navigation

A Malphas project that generates a 32 m landscape from one seed, draws it with GPU voxels and sends four walkers back and forth across it.

- [`systems/terrain.mojo`](systems/terrain.mojo) uses `malphas_procgen` for the heights, the colors, the road with its lamps and the boulders. Each of them takes its own seed from `layer_seed`. The heights, the gate and the boulders go into a `NavGrid`. A boulder that shuts the road moves outwards, or goes away if that does not help.
- [`systems/walkers.mojo`](systems/walkers.mojo) plans with `nav_find_path` and steers a `NavCrowd`. A walker plans again when it arrives, and when the others have pushed it out of sight of its next waypoint.
- [`systems/__init__.mojo`](systems/__init__.mojo) asks for the voxels with `sim_configure_voxels`, writes the landscape at the start and after a blast, and the walkers in every tick with `sim_write_voxels`, and marks each arrival with `sim_emit_particles`. Each walker is an entity with a `Walker` component: `spawn_batch_into` creates them, one query writes their columns and another reads them to fill the voxels. The host frees the voxels when the world goes.

The ground is made of voxels of 1 x 0.5 x 1 m, in four chunks. `sim_set_voxel_collider` gives each one a collider. Space, or A on a gamepad, blasts a crater under the next walker: the chunks that it touches get a new collider, `sim_spawn` throws a fragment from each voxel that went away, up to 24, and the `NavGrid` is baked again. `sim_contacts` tells where the fragments land, and each hit above 1.5 m/s raises dust. The crater rises by one voxel per cell, so the walkers cross it.

`main.mscene` has the light, the sky, the objects `ground_0` to `ground_3` where the chunks start, and the hidden `fragment`. A masked material with opacity 0 keeps the ground objects out of the picture, because hiding them would also take their bodies. [`build_scene.py`](build_scene.py) writes the scene, and with `--check` only compares it:

```bash
pixi run build-shaders && pixi run build-editor && pixi run build-pal
pixi run python3 samples/procgen_nav_terrain/build_scene.py
```

## Run

```bash
pixi run project-editor samples/procgen_nav_terrain
```

Press F5 to play and Space to blast. Without a GPU the walkers still walk, and each arrival prints a `WALKER` line.

## Verify

`pixi run test-project-systems` compiles the systems as a project and runs [`test_procgen_nav_terrain.mojo`](../../tests/test_procgen_nav_terrain.mojo), which plays them against a fake swarm table.
