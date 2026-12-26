# `malphas_physics` (`packages/physics`)

Standalone freestanding Mojo 1.3.0 3D rigid-body physics library (depends only on `math`), with C11, Python, Rust, and WebAssembly (`wasm32`) bindings through `libmalphas_physics.so`, plus batched multi-world stepping via `VectorizedWorld`.

## Quick Start

```mojo
from physics import (
    BODY_DYNAMIC,
    BodyDesc,
    PhysicsWorld,
    physics_spawn_body,
    physics_step,
    physics_world_init_in_buffer,
    physics_world_required_bytes,
)
```

For caller-owned storage, query `physics_world_required_bytes(max_bodies)` and pass an aligned byte buffer to `physics_world_init_in_buffer`. For parallel batched environments from Python (NumPy/DLPack zero-copy), see [`examples/sim_batch/README.md`](../../examples/sim_batch/README.md).

## Main Exports

- Rigid-body world and shapes: `PhysicsWorld`, `BodyDesc`, `BodyKind`, `ShapeKind`, `ColliderShape` (`SphereShape`, `BoxShape`, `CapsuleShape`, `PlaneShape`), `PhysicsHull` (`physics_hull_build`, `physics_spawn_hull`), `PhysicsMesh` (`physics_mesh_build`, `physics_spawn_mesh`), `BODY_FLAG_CCD`.
- Queries and character motion: `RaycastHit`, `SweepHit`, `physics_spherecast`, `physics_sweep_capsule`, `physics_sweep_sphere`, `physics_mesh_raycast`, `physics_trimesh_raycast`, `CharacterConfig`, `CharacterState`, `physics_move_character`.
- Constraints, determinism and snapshots: `PhysicsJoint`, `PhysicsJointBank` (fixed, distance, hinge, slider), `PhysicsFixedStepper`, `physics_snapshot_bytes`, `physics_snapshot_save`, `physics_snapshot_load`.
- Batched simulation: `VectorizedWorld`, `ActionKind`, `OBS_PER_BODY`, `ACT_PER_BODY`, `physics_batch_init`, `physics_batch_destroy`.

## Test and Build

```bash
pixi run test-standalone
pixi run test-physics-batch
pixi run test-sim-batch
pixi run test-sdk
pixi run test-wasm
```

## Limits

- Single-threaded and 8-threaded stepping are bit-identical (`1T == 8T`).
- Tall unbraced stacks (40-box column) still topple under current solver iterations, and a single large connected island (`870 Net`) does not scale across threads.
- `PhysicsWorld` requires caller-allocated memory or explicit alloc/free callbacks; there is no hidden global allocator.
