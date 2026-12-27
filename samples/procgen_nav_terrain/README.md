# Procedural Terrain and Navigation Sample

End-to-end sample connecting `malphas_procgen` (`packages/procgen`) and `malphas_nav` (`packages/nav`):

- Deterministic heightfield terrain generation with noise bases, fractal FBM/ridged layers, domain warp, and Worley fields.
- Arc-length parameterized `Spline3D` road sampling over the terrain surface.
- Poisson-disk boulder scattering (`poisson_disk_scatter`) registered as dynamic `NavObstacles` on a height-baked `NavGrid`.
- Obstacle-avoiding A* pathfinding (`nav_find_path`) and 4-agent `NavCrowd` steering to the goal.

## Run

```bash
pixi run mojo run -O0 -I packages -I modules -I deps/stolas/src -I deps/phoenix/src samples/procgen_nav_terrain/main.mojo
```
