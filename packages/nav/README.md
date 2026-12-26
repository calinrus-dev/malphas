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

## Main Exports

- Grid baking (`grid.mojo`): `NavGrid` (`columns`, `rows`), `NavAgentShape`, `NavError`, `NAV_MAX_SIDE`.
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
- `NavGrid` bakes a single-layer walkable height grid from AABB obstacles (multi-level navmesh polygons and dynamic obstacles over `Heightfield` are planned for `v0.3`).
- In `NavCrowd`, an agent touching `NAV_MAX_NEIGHBORS` stands still until neighbors separate, and `NavCrowd` is currently verified standalone and via C SDK rather than inside the playable slice (`NavGrid` + `nav_find_path` are wired into `samples/playable_slice/`).
