# Route default animation triggers to every registered clip

## Observed behavior

A seven-clip graph registers seven states and 30 transitions. Trigger 5 selects state 5, while trigger 6 leaves the graph in state 0.

## Acceptance criteria

1. Initialize a default graph with seven one-second clips at state 0. Send trigger 6 and step 0.016 s at speed 1. Expect state 6, then verify trigger 0 can return to state 0.
2. Register 16 clips and exercise all targets from 0 through 15. Trigger 16 must leave the current state unchanged. Verify an explicit rule can override default routing without exhausting the 32 transition slots.

## Source references

- [`modules/anim_runtime/skin_anim_graph.mojo`](../../modules/anim_runtime/skin_anim_graph.mojo)
- [`packages/animation/state_machine.mojo`](../../packages/animation/state_machine.mojo)
- [`tests/test_skin_runtime.mojo`](../../tests/test_skin_runtime.mojo)
