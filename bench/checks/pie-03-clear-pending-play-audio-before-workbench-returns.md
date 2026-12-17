# Clear pending Play audio before Workbench returns to idle

## Observed behavior

After one second at 60 Hz with the null backend, Stop restores the original ECS world and releases physics but leaves 28,288 modal frames pending. The next edit tick renders 512 frames and the following three idle ticks leave 27,776 pending.

## Acceptance criteria

1. On the null backend, run a unit box resting on the floor at Y = 0.5 for 60 ticks at 60 Hz, then issue Stop while a modal tail is active. Check that the original world is restored, physics storage is released and no Play audio remains when idle is requested.
2. Repeat for 120 ticks at 120 Hz. Allow four edit ticks, start a silent scene, and read four 128-frame stereo blocks. Require zero residual samples from the previous session and no active Play voices.

## Source references

- [`runtime/workbench/play_session.mojo`](../../runtime/workbench/play_session.mojo)
- [`runtime/workbench/app.mojo`](../../runtime/workbench/app.mojo)
- [`modules/audio/audio.mojo`](../../modules/audio/audio.mojo)
- [`tests/test_workbench_play_recovery.mojo`](../../tests/test_workbench_play_recovery.mojo)
