# Match the Player viewport to the framebuffer dimensions

## Observed behavior

For a 320 × 240 framebuffer, Player reports a 640 × 360 viewport. The renderer receives a 16:9 aspect ratio for a 4:3 surface.

## Acceptance criteria

1. Tick Player with a 320 × 240 host framebuffer. Require viewport origin (0, 0), size 320 × 240 and projection aspect 4/3.
2. Resize from 640 × 360 through 0 × 0 to 360 × 640. Check finite camera data throughout and a final 360 × 640 viewport with aspect 9/16.

## Source references

- [`runtime/player/entry_player.mojo`](../../runtime/player/entry_player.mojo)
- [`modules/renderer/planner.mojo`](../../modules/renderer/planner.mojo)
- [`tests/test_player_lifecycle.c`](../../tests/test_player_lifecycle.c)
