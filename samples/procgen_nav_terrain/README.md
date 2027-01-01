# Procedural terrain and navigation

A Malphas project that generates a 32 m landscape from one seed, draws it with GPU voxels and sends four walkers back and forth across it.

- [`systems/terrain.mojo`](systems/terrain.mojo) uses `malphas_procgen` for the heights, the colors, the road with its lamps and the boulders. Each of them takes its own seed from `layer_seed`. The heights, the gate and the boulders go into a `NavGrid`. A boulder that shuts the road moves outwards, or goes away if that does not help.
- [`systems/walkers.mojo`](systems/walkers.mojo) plans with `nav_find_path` and steers a `NavCrowd`. A walker plans again when it arrives, and when the others have pushed it out of sight of its next waypoint.
- [`systems/__init__.mojo`](systems/__init__.mojo) asks for the voxels with `sim_configure_voxels`, writes the landscape once and the walkers in every tick with `sim_write_voxels`, and marks each arrival with `sim_emit_particles`. Each walker is an entity with a `Walker` component: `spawn_batch_into` creates them, one query writes their columns and another reads them to fill the voxels. The host frees the voxels when the world goes.

`main.mscene` is the starter scene of `malphas new`. It gives the light and the sky.

## Run

```bash
pixi run project-editor samples/procgen_nav_terrain
```

Press F5 to play. Without a GPU the walkers still walk, and each arrival prints a `WALKER` line.

## Verify

`pixi run test-project-systems` compiles the systems as a project and runs [`test_procgen_nav_terrain.mojo`](../../tests/test_procgen_nav_terrain.mojo), which plays them against a fake swarm table.
