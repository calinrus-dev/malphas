# Preserve press and release events within a single frame

## Observed behavior

A Space press and release in the same 16 ms frame leave pressed, released and buffered all false. A G tap in one Player tick also leaves Sirius guiding enabled, while a standalone press toggles it.

## Acceptance criteria

1. Bind Space to action 0 with a 150 ms buffer. In a 16 ms frame send down then up. Expect pressed, released and buffered to be true and held to be false. The next empty frame must have no new edges.
2. Start Player with guiding set to 1. Send G down, repeated down and up in one tick. Require exactly one toggle to 0, then no change on an empty tick.

## Source references

- [`packages/input/input.mojo`](../../packages/input/input.mojo)
- [`runtime/player/entry_player.mojo`](../../runtime/player/entry_player.mojo)
- [`tests/test_input_standalone.mojo`](../../tests/test_input_standalone.mojo)
- [`tests/test_player_lifecycle.c`](../../tests/test_player_lifecycle.c)
