# `malphas_nav` (`packages/nav`)

Standalone freestanding Mojo 1.3.0 grid navigation, integer A* pathfinding with string pulling, and crowd avoidance library (depends only on `math`), plus C11, Python, and Rust bindings via `libmalphas_nav.so`.

## Quick Start

```mojo
from math import Vec3f
from nav import NavAgentShape, NavGrid, NavNode, NavScratch, nav_find_path

var cells = List[UInt32](length=64 * 64, fill=0)
var nodes = List[NavNode](length=64 * 64, fill=NavNode.empty())
var turns = List[Vec3f](length=32, fill=Vec3f(0.0, 0.0, 0.0))
var grid = NavGrid(Span(cells), 64, 64, Vec3f(-16.0, 0.0, -16.0), 0.5)
grid.block_aabb(Vec3f(-1.0, 0.0, -8.0), Vec3f(1.0, 2.0, 8.0), NavAgentShape(0.4, 1.8, 0.3))
grid.build()
var scratch = NavScratch(Span(nodes))
var path = nav_find_path(grid, scratch, Vec3f(-8.0, 0.0, 0.0), Vec3f(8.0, 0.0, 0.0), Span(turns))
```

## Terrain

`bake_heights` takes one height per cell in row order, from any source. The samples of a `procgen.Heightfield` lie at the cell centers of a grid with the same `columns` and `rows` whose `min_corner` is half a cell before its own.

```mojo
grid.bake_heights(Span(heights), max_slope_deg=45.0, max_step_height=0.6)
grid.build()
# After the search, waypoints lie at `min_corner.y`. Put them on the ground:
for i in range(path.count):
    turns[i].y = grid.height_at(Span(heights), turns[i])
```

It blocks slopes over `max_slope_deg`, both sides of a step higher than `max_step_height`, and samples that are NaN or infinite. The step limit also applies between the cells of a ramp, so keep it above `cell_size * tan(max_slope_deg)`. `block_aabb` still measures from `min_corner.y`: on terrain, lower the box by how far the ground under it lies above that level.

## Dynamic Obstacles

`NavObstacles` puts boxes and circles on a built grid and takes them off again, in time proportional to the cells they cover. Each cell counts the obstacles over it, and returns to the static grid after the last one.

```mojo
var covers = List[NavCover](length=64 * 64, fill=NavCover.empty())
var slots = List[NavObstacle](length=128, fill=NavObstacle.empty())
var obstacles = NavObstacles(grid, Span(covers), Span(slots), agent_radius=0.4)
var door = obstacles.add_obstacle_aabb(grid, Vec3f(-1.0, 0.0, 8.0), Vec3f(1.0, 0.0, 10.0))
var barrel = obstacles.add_obstacle_circle(grid, Vec3f(4.0, 0.0, 0.0), 0.5)
obstacles.move_obstacle(grid, barrel, Vec3f(4.0, 0.0, 2.0))
obstacles.remove_obstacle(grid, door)
if planned_revision != grid.revision:  # A cell opened or closed since the last search.
    path = nav_find_path(grid, scratch, position, goal, Span(turns))
    planned_revision = grid.revision
```

A removed handle raises `NavError.stale_obstacle`, and a full table `NavError.storage_too_small`. After another `build` the table raises `NavError.grid_rebuilt`: to change walls or heights, bake a new grid, make a new table and add the obstacles again.

## Main Exports

- Grid baking (`grid.mojo`): `NavGrid` (`columns`, `rows`, `revision`, `bake_heights`, `height_at`), `NavAgentShape`, `NavError`, `NAV_MAX_SIDE`.
- Dynamic obstacles (`obstacles.mojo`): `NavObstacles`, `NavObstacleHandle`, and its storage `NavCover` and `NavObstacle`.
- Pathfinding (`pathfind.mojo`): `NavNode`, `NavScratch`, `NavPath`, `NavPathStatus`, `nav_find_path`.
- Crowd steering (`crowd.mojo`): `NavCrowd` (constructed with `capacity` over buffers sized by `nav_crowd_storage(capacity)`), `NAV_MAX_NEIGHBORS`, `nav_crowd_storage`, `nav_crowd_step(crowd, grid, dt_s)`.
- C11 SDK: [`sdk/include/malphas_nav.h`](../../sdk/include/malphas_nav.h) (`libmalphas_nav.so`, `13` exported symbols, `0` internal allocations).

## Test and Build

```bash
pixi run test-standalone
pixi run test-sdk
```

## Limits

- All grid, scratch, path, and crowd buffers belong to the caller; no call allocates.
- `NavGrid` has a single layer: a bridge and the ground under it cannot both be walkable, and a ledge needs three cells of width.
- Paths, line tests and crowds treat dynamic obstacles like walls. A search for a goal that they cut off visits every cell it can reach, because regions come from the static grid.
- The C11 SDK exports neither `bake_heights` nor `NavObstacles`.
- In `NavCrowd`, an agent touching `NAV_MAX_NEIGHBORS` stands still until neighbors separate, and `NavCrowd` is currently verified standalone and via C SDK rather than inside the playable slice (`NavGrid` + `nav_find_path` are wired into `samples/playable_slice/`).
