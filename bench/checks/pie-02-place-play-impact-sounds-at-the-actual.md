# Place Play impact sounds at the actual contact

## Observed behavior

In an unoptimized Workbench run, only box B at X = 20 contacts the floor, yet the modal source appears at X = 0.09992 on box A. Play picks the first low dynamic body whenever any contact exists.

## Acceptance criteria

1. At 60 Hz with a floor at Y = 0, create unit boxes A at (0, 0.60, 0) with Vx = 6 and B at (20, 0.50, 0). On the first tick check that only B touches the floor and the sound source is within 0.5 units of X = 20. Reverse creation order and repeat.
2. Raise the contact surface to Y = 3 and drop a unit box from (20, 4, 0). Require one initial impact near (20, 3, 0) and no retrigger during 30 settled ticks.

## Source references

- [`runtime/workbench/play_session.mojo`](../../runtime/workbench/play_session.mojo)
- [`modules/audio/audio.mojo`](../../modules/audio/audio.mojo)
- [`tests/test_workbench_play_recovery.mojo`](../../tests/test_workbench_play_recovery.mojo)
