# Keep audio supplied across Workbench frame rates

## Observed behavior

With the null backend at 48 kHz, four 128-frame blocks per Workbench tick deliver 30,720 frames in one second at 60 Hz and leave 135 of 375 callbacks short. At 30 Hz, raising the limit to 16 still leaves 135 underruns with the current fill target.

## Acceptance criteria

1. Set MALPHAS_AUDIO_BACKEND=null and play a continuous 440 Hz voice. Distribute 375 stereo reads of 128 frames over one second at 30, 60 and 120 graphics ticks per second. Require 48,000 frames requested, positive signal energy, zero underruns and bounded occupancy.
2. At 30 Hz, pause playback for 3 graphics ticks, resume and pump another 375 blocks of 128 frames. Check that the first resumed callback has audio and the underrun counter stays unchanged throughout resumed playback.

## Source references

- [`runtime/workbench/app.mojo`](../../runtime/workbench/app.mojo)
- [`modules/audio/audio.mojo`](../../modules/audio/audio.mojo)
- [`tests/test_audio_integration.mojo`](../../tests/test_audio_integration.mojo)
- [`tests/test_pal_audio.c`](../../tests/test_pal_audio.c)
