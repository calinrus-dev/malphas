# Count completed macOS frames and propagate render failures

## Observed behavior

With a two-frame limit, a stubbed macOS loop returned success and advanced to frame 2 even when every tick returned -2 or every draw returned -3. A draw retry returning 1 consumed the same budget.

## Acceptance criteria

1. Set the limit to two frames. Inject tick = -2 and require zero draws, then inject tick = 0 and draw = -3 and require one attempted draw. Both runs must fail with zero completed frames.
2. Return draw statuses [1,0,0] under the same limit. Require three draw attempts, two completed frames and a successful exit. Force renderer startup to return -2 and require a nonzero process exit for --headless-render.

## Source references

- [`pal/pal_macos_win.c`](../../pal/pal_macos_win.c)
- [`pal/pal_posix.c`](../../pal/pal_posix.c)
- [`pal/vk_renderer.c`](../../pal/vk_renderer.c)
