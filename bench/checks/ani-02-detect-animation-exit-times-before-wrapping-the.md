# Detect animation exit times before wrapping the loop clock

## Original behavior

With exit time 1.0 on a looping one-second clip, the skin graph stayed in state 0 for 64 steps of 1/32 s. The standalone state machine reached state 1. Both paths succeeded at threshold 0.75.

## Regression checks

Run `pixi run test-skin-runtime` from the repository root. The `test_loop_exit_*` cases exercise both evaluators, including an update spanning multiple loops.

1. Create two one-second states and an automatic 0 to 1 transition with normalized exit 1.0. Advance both evaluators at 1/32 s per step. Require state 0 at step 31, state 1 at step 32 and state 1 at step 64.
2. Start the looping state at 0.98 s and advance 0.04 s with a 0.25 s fade. Require one transition to state 1 with state 0 as the blend source. Repeat with a 2.04 s advance and check that the transition starts only once.

## Source references

- [`modules/anim_runtime/skin_anim_graph.mojo`](../../modules/anim_runtime/skin_anim_graph.mojo)
- [`packages/animation/state_machine.mojo`](../../packages/animation/state_machine.mojo)
- [`tests/test_skin_runtime.mojo`](../../tests/test_skin_runtime.mojo)
