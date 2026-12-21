# Sanctum Third-Person Vertical Slice

Playable third-person gameplay vertical slice powered by the freestanding Mojo 1.3 module
[`modules/sim_runtime/gameplay.mojo`](../../modules/sim_runtime/gameplay.mojo).

## What Is Included

- `malphas.project` — `schema=1` project manifest matching the Workbench/Player manifest parser.
- `systems/sanctum_systems.mojo` — Project systems entrypoint wiring `InputActionMap` and ECS roles (`ROLE_MOVE`, `ROLE_SPIN`) to `sim_runtime.gameplay`.
- `SanctumDemoArena` — Deterministic Sanctum nave physics and gameplay arena:
  - Ground plane (`y = 0`), raised stepped dais (`0.24 m` auto-step), obstructing colonnade wall for camera spring-arm occlusion tests, central Sanctum pedestal, checkpoint trigger volume, and goal trigger volume.
  - `ThirdPersonController` wired to `physics_move_character` with gravity, jump buffering, coyote time, sprint, `LocomotionState` transitions (`idle`, `walk`, `run`, `jump`, `fall`, `land`), modal stone footstep/landing audio cues, and `GameplayTriggerKind` overlap detection.
  - `ThirdPersonCameraRig` with smooth yaw/pitch orbit and exact `physics_sweep_sphere` spring-arm occlusion pull-in and smooth recovery.

## Running & Verifying

Run the deterministic 180-tick vertical-slice verification suite with warnings treated as errors:

```bash
pixi run mojo run --Werror -I packages -I modules -I runtime -I deps/stolas/src -I deps/phoenix/src tests/test_gameplay_sanctum.mojo
```

Verify static architecture hygiene and Play/Player runtime parity:

```bash
pixi run test-hygiene
pixi run test-project-parity
```
