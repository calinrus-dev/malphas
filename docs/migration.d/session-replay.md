## `sim_runtime.replay` and `input`: one replay codec with raw input events

`replay_encode` and `replay_decode` take `RecordedInput` from `input` in place of `ReplayTickEvent`, which is gone. A project that wrote one action mask per tick now writes the events of the tick, and replays them through its `InputActionMap`.

Before:

```mojo
from sim_runtime.replay import ReplayTickEvent, replay_encode

events.append(ReplayTickEvent(tick, action_mask, axis_x, axis_y, pointer_x, pointer_y, buttons, 0))
```

After:

```mojo
from input import INPUT_EVENT_POINTER_MOV, RawInputEvent, RecordedInput
from sim_runtime.replay import replay_encode

events.append(RecordedInput(tick, modifiers, RawInputEvent(INPUT_EVENT_POINTER_MOV, 0, pointer_x, pointer_y)))
```

`replay_decode` now also fills its header when it returns `err_overflow`, so a caller can pass empty spans first and allocate room for the counts of a sound file. To record a running game, use `SessionTape` from `sim_runtime`.

A host that calls `sim_step_frame` passes a `SessionTape` after the clock. `SessionTape()` records nothing.

These symbols of `input` are gone: `ReplayStream`, `ReplayMode`, `ReplayRecord`, `ReplayStatus`, `ReplayHeader`, `ReplayCheckpoint`, `REPLAY_MAGIC`, `REPLAY_VERSION`, `REPLAY_MAX_EVENTS`, `REPLAY_MAX_CHECKPOINTS`, `verify_replay_layouts`, `RecordedInput.empty`, `fnv1a_64_init`, `fnv1a_64_bytes` and `fnv1a_64_mix_f32`. Use the types of `sim_runtime.replay`, `FNV64_OFFSET_BASIS` for `fnv1a_64_init()`, a loop over `fnv1a_64_mix_u8` for `fnv1a_64_bytes`, and `replay_fnv64_mix_f32` of `sim_runtime.replay` for `fnv1a_64_mix_f32`.

The `.mlrp` format goes to version 2, and version 1 files are refused with `err_version`. Record them again.
