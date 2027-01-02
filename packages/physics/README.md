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

- Rigid-body world and shapes: `PhysicsWorld`, `BodyDesc`, `ColliderShape` (`SphereShape`, `BoxShape`, `CapsuleShape`, `PlaneShape`), `PhysicsHull` (`physics_hull_build`, `physics_spawn_hull`), `PhysicsMesh` (`physics_mesh_build`, `physics_spawn_mesh`), `BODY_FLAG_CCD`.
- Queries and character motion: `physics_body_of`, `physics_raycast`, `RaycastHit`, `SweepHit`, `physics_sweep_capsule`, `physics_sweep_sphere`, `CharacterConfig`, `CharacterState`, `physics_move_character`.
- Constraints, determinism and snapshots: `PhysicsJoint`, `PhysicsJointBank` (fixed, distance, hinge, slider), `physics_joint_bank_grow`, `physics_joint_set_axis`, `physics_joint_set_spring`, `physics_joint_remove`, `physics_snapshot_bytes`, `physics_snapshot_save`, `physics_snapshot_load`.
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
- Contacts between moving bodies are springs of 60 Hz, so a tall stack sags: a column of 40 boxes by 108 mm with sleep disabled, as in the [bench](../../bench/PHYSICS.md). It stands because a contact of three or four points keeps the offset between the centers of its bodies while that changes by up to 10 mm or a fifth of the smaller inner radius. A shift below that does not count in the balance of a stack. The sag follows from the sizes and masses of the bodies: the springs predict 174 mm for 40 slabs of 0.8 x 0.2 x 0.5 m, and 316 mm for 39 boxes of 1 kg under one of 40 kg. `test_physics_solver.mojo` checks six such columns against that value.
- From 512 ball joints in loops on, threads share them: eight load paths make a strip, and each strip is work for one thread. A net of 30 columns (`870 Net`) has four strips, so more than four threads gain nothing. A net that hangs from a few points has a single strip, and about half of its joints stay on one thread. Hinges, fixed joints and rods in loops always do.
- Threads share joint trees in contact, up to eight of them, but each tree is work for one: a single long chain gains nothing. The job count ignores how many colors the contacts need, so many chains pushing one moving body can keep helpers spinning while one thread works each color. Impacts of trees also stay on one thread, and so does part of the second sweep after a limit or a motor lets go.
- `PhysicsWorld` requires caller-allocated memory or explicit alloc/free callbacks; there is no hidden global allocator.
