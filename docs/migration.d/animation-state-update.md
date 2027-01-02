## `animation`: `AnimStateMachine.update` removed

Code that drives an `AnimStateMachine` directly has to act. `update` sampled the clips of a new transition, started its inertial offset and then called `step`. Objects that the engine animates do not change.

Before:

```mojo
fsm.update(dt, clips, clip_count)
```

After:

```mojo
if fsm.inertia_pending:
    # Sample both clips, each at two times, and pass the poses to the offset.
    # _sample_pose used the state's looping flag rather than clip.looping, and
    # set source speed to 0 when prev_holding was true and the state did not loop.
    fsm.inertia.begin(source, source_other, source_dt, target, target_other, target_dt, fsm.blend_duration_s)
    fsm.inertia_pending = False
var state = fsm.states[fsm.current_state]
fsm.step(dt, 1.0, clips[unsafe_offset=Int(state.clip_idx)].duration, state.looping)
```

`anim_velocity_sample` of `animation.inertia` gives the second time of each clip and the `dt` between the two.
