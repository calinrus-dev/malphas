# `malphas_ecs` (`packages/ecs`)

Standalone Planar SoA Entity-Component-System for Mojo 1.3.0 (depends only on `math`), with C11, Python, Rust, and WebAssembly (`wasm32`) bindings through `libmalphas_ecs.so`.

## Quick Start

```mojo
from ecs import Mut, Read, World

var world = World.create(my_alloc, my_free)
var e = world.spawn(Pos(0.0, 0.0, 0.0), Vel(1.0, 0.0, 0.0))
var q = world.query[Mut[Pos], Read[Vel]]()
for slab in q.slabs(world):
    slab.fma_all[Pos, Vel](dt)
```

## Main Exports

- Safe owned API (`packages/ecs/api.mojo`, `handle.mojo`, `access.mojo`): `World`, `Entity`, `ComponentId`, `Spawner`, `Query`, `Commands`, `Schedule`, `EventWriter`, `EventReader`, `StorageOrigin`, `ChildOf`, `Mut`, `Read`, `Opt`, `Changed`, `With`, `Without`, `MutRes`, `ReadRes`.
- Composition and lifecycle: `Plugin`, `State`, `NextState`, observers, access-marker DAG scheduling (`access_is_disjoint`, `ecs_schedule_add_typed`), `ChildOf` wave hierarchy propagation, M:N relations, prefabs, and validated binary snapshots. (Typed signals live in submodule `ecs.signals`: `SignalBus`, `SignalId`, `SignalRecord`, `SignalConnection`.)
- C ABI and WASM: [`sdk/include/malphas_ecs.h`](../../sdk/include/malphas_ecs.h), [`sdk/README.md`](../../sdk/README.md), and [`sdk/wasm/README.md`](../../sdk/wasm/README.md).

## Test and Build

```bash
pixi run test-standalone
pixi run test-ecs-api
pixi run test-sdk
pixi run test-wasm
```

## Limits

- Components and resources must be trivial value types that do not own heap memory (enforced at compile time).
- Structural changes (`despawn`, `remove`, `load_snapshot`, `flush_commands`, or adding a new component) are rejected while a query or slab callback is active; record mutations into `world.commands()` before iterating and flush after.
- Keeping a row, tile, slab, or `Span` across a mutable `World` call is rejected at compile time (verified by `tests/test_ecs_rejects.py`).
- Raw `EcsWorld` is an internal storage handle used by the engine runtime; external callers should use `World` or the C SDK.
