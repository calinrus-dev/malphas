# Collect the requested number of Win32 benchmark samples

## Observed behavior

Win32 budgets warmup plus requested frames but starts recording only after two submissions. With 20 warmup frames, the production accumulator collected 0, 0 and 118 samples for requests of 1, 2 and 120 in a simulated loop.

## Acceptance criteria

1. Run --bench-warmup 20 with --bench-frames 1, 2 and 120 and no explicit frame limit. With uninterrupted readbacks, expect 23, 24 and 142 submissions and summaries containing exactly 1, 2 and 120 measured samples.
2. Request 120 samples with 20 warmup frames and --max-frames 140. Preserve the explicit limit and report the 118 collected samples as incomplete. Repeat without the cap and inject one draw retry, expecting 120 distinct samples.

## Source references

- [`pal/pal_win32.c`](../../pal/pal_win32.c)
- [`pal/pal_bench.c`](../../pal/pal_bench.c)
- [`pal/pal_posix.c`](../../pal/pal_posix.c)
