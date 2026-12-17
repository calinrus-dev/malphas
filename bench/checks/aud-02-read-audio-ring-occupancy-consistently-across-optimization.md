# Read audio ring occupancy consistently across optimization levels

## Observed behavior

At 120 Hz with synchronous null playback, the optimized build disagrees with the PAL prefill reading on 119 of 120 ticks. An unoptimized build and an optimized test writing directly into the initialized world telemetry both agree on every tick.

## Acceptance criteria

1. Use the null backend at 48 kHz and a 440 Hz voice. Distribute 375 reads of 128 frames over 120 ticks capped at 4 blocks each. Compare the PAL reading immediately before audio_tick_host to its stored prefill value with no intervening consumer. Require zero mismatches in both builds.
2. Repeat at 60 Hz with 8 blocks per tick and a 1024-frame target. Expect 48,128 frames rendered and accepted, 48,000 consumed and 128 queued. At 120 Hz with the same target, expect 48,512 accepted and 512 queued.

## Source references

- [`modules/audio/audio.mojo`](../../modules/audio/audio.mojo)
- [`pal/pal_audio.c`](../../pal/pal_audio.c)
- [`tests/test_audio_integration.mojo`](../../tests/test_audio_integration.mojo)
