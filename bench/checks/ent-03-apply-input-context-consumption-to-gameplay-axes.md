# Apply input context consumption to gameplay axes

## Observed behavior

A UI action consumes W and reports active, yet the gameplay W/S axis still reads +1. Axis evaluation reads physical keys without applying the higher-priority consumption mask.

## Acceptance criteria

1. Enable the UI context with a consuming W action and bind gameplay axis 0 to W/S. Hold W and expect UI active and axis 0 equal to 0. Disable UI while W remains held and expect +1.
2. With the consuming UI context enabled, hold W and S together and expect -1 from S. Release S and expect 0 while W is still consumed.

## Source references

- [`packages/input/input.mojo`](../../packages/input/input.mojo)
- [`tests/test_input_standalone.mojo`](../../tests/test_input_standalone.mojo)
