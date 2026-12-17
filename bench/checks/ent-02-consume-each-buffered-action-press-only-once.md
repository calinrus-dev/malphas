# Consume each buffered action press only once

## Observed behavior

Two consecutive calls to consume_buffered(0) both succeed during the first frame of a Space press. Clearing the timer leaves the initial press eligible for another consumer.

## Acceptance criteria

1. Bind Space to action 0 with a 150 ms window. After one down event in a 16 ms frame, require true then false from two calls to consume_buffered(0). A read of action_just_pressed(0) should remain true.
2. In fresh runs, delay consumption by 50 ms or 160 ms after a tap. Expect exactly one success at 50 ms and none at 160 ms. A second press should become eligible again.

## Source references

- [`packages/input/input.mojo`](../../packages/input/input.mojo)
- [`tests/test_input_standalone.mojo`](../../tests/test_input_standalone.mojo)
