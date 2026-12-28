## physics: `PhysicsFixedStepper` is gone

`PhysicsFixedStepper`, `physics_step_fixed`, `physics_stepper_init`, `physics_stepper_destroy`, `physics_stepper_forget` and `physics_stepper_interp_pos` are removed. No host used them. A program that uses `packages/physics` alone keeps its own accumulator. A project needs none, because the host calls it once per tick of 1/60 s.

Before:

```mojo
_ = physics_step_fixed(world, stepper, bank, frame_dt)
```

After:

```mojo
accumulator += min(frame_dt, 0.1)
while accumulator >= DT:
    physics_step(world, bank, DT)
    accumulator -= DT
_ = physics_collect_events(world, bank)
```

`physics_collect_events` returns the events of the last step. To have those of every step, call it inside the loop.
