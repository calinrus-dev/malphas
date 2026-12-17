# Keep Player camera movement independent of tick rate

## Observed behavior

Holding W for one simulated second while paused moves the camera 4 units at 60 Hz and 7.99998 at 480 Hz. At 480 Hz the Player also requests idle on 479 ticks while the axis remains active.

## Acceptance criteria

1. Pause simulation and send W down once. Keep ticking for one second at 60, 240 and 480 Hz without key repeats. The horizontal camera displacement must be 4 ± 0.001 units at each rate.
2. At 480 Hz, keep W held for 480 ticks and require zero idle requests. Release W and verify that an empty tick can request idle once pending render work has cleared.

## Source references

- [`runtime/player/entry_player.mojo`](../../runtime/player/entry_player.mojo)
- [`tests/test_player_lifecycle.c`](../../tests/test_player_lifecycle.c)
