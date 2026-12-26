## net: frames are FrameNumber, and None replaces -1

`RollbackSession` counts frames with `FrameNumber`, the `UInt32` that snapshots already used, where it took and returned `Int`. `received_through` and `confirmed_frame` return `Optional[FrameNumber]`, `None` where they returned -1. Callers that keep frames in an `Int` or test for -1 have to change.

Before:

```mojo
var acknowledged = session.received_through(player)  # -1 before the first input
if session.confirmed_frame() >= 0:
    checksum = saved[session.confirmed_frame() & 15]
_ = session.add_input(player, Int(r.read_varuint()), input)
```

After:

```mojo
var acknowledged = session.received_through(player)  # None before the first input
var confirmed = session.confirmed_frame()
if confirmed:
    checksum = saved[Int(confirmed.value() & 15)]
_ = session.add_input(player, r.read_varuint(), input)
```

`encode_snapshot` returns `NetStatus.malformed` for a baseline newer than the frame, and `read_snapshot_header` sets it for a baseline from before frame 0. Both used to wrap around. Valid snapshots keep their bytes.
