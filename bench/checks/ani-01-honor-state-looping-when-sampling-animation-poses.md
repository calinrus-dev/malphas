# Honor state looping when sampling animation poses

## Observed behavior

At 1.25 s a one-second linear clip moving a bone from Z = 0 to 4 yields Z = 1 for both state settings if the clip loops. With looping disabled on the clip, both settings yield Z = 4.

## Acceptance criteria

1. Create a one-bone clip with Z keys 0 and 4 at 0 and 1 s. Sample at 1.25 s with state looping enabled. Require Z = 1 for each of the two clip flag values.
2. Disable state looping and repeat both clip flag values at 1.25 s. Require Z = 4. Set the clock to 0.5 s, force a looping state on the same clip with a 2.5 s fade and advance 1.25 s. Only the target plays, plus half of the 2 m offset left at the transition: expect Z = 2.

## Source references

- [`packages/animation/state_machine.mojo`](../../packages/animation/state_machine.mojo)
- [`packages/animation/skeleton.mojo`](../../packages/animation/skeleton.mojo)
- [`tests/test_animation_standalone.mojo`](../../tests/test_animation_standalone.mojo)
