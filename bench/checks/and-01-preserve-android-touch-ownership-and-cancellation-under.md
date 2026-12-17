# Preserve Android touch ownership and cancellation under load

## Observed behavior

The Android PAL forwarded two presses and a release for contacts 0 down, 1 down and 1 up while contact 0 remained active. A press followed by 63 moves filled the 64-event queue and dropped the subsequent cancel, including on the next tick.

## Acceptance criteria

1. Send DOWN(0), DOWN(1), UP(1), then tick. Require one press, zero releases and contact 0 still held. Send UP(0) and require one release and zero held buttons.
2. Send DOWN(7), then 62, 63 and 64 moves in separate runs followed by CANCEL. Each run must deliver one release, leave no active button and produce no duplicate release on the next tick. Repeat across resize and resume on a device.

## Source references

- [`pal/pal_android.c`](../../pal/pal_android.c)
- [`pal/pal_android.h`](../../pal/pal_android.h)
- [`tests/test_android_lifecycle.c`](../../tests/test_android_lifecycle.c)
- [`packages/input/input.mojo`](../../packages/input/input.mojo)
