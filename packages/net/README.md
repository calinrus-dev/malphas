# `malphas_net` (`packages/net`)

Standalone freestanding Mojo 1.3.0 bit packing, entity delta-snapshot replication, interest management, and deterministic input rollback library (depends only on `math`).

## Quick Start

```mojo
from math import Quat, Vec3f
from net import (
    BitWriter,
    NetEntityState,
    NetStatus,
    encode_snapshot,
)

var buf = List[UInt8](length=512, fill=0)
var w = BitWriter(Span(buf))
var empty = List[NetEntityState]()
var states = List[NetEntityState]()
states.append(
    NetEntityState.quantize(
        net_id=1,
        position=Vec3f(1.0, 2.0, 3.0),
        rotation=Quat.identity(),
        velocity=Vec3f(0.0, 0.0, 0.0),
        data=0,
    )
)
var status = encode_snapshot(w, frame=1, baseline_frame=1, baseline=Span(empty), current=Span(states))
```

## Main Exports

- Bitstream and quaternion compression (`bitstream.mojo`): `BitWriter`, `BitReader`, `NetStatus`, `PACKED_QUAT_IDENTITY`, `pack_quat`, `unpack_quat`.
- Delta snapshots and interest filtering (`snapshot_delta.mojo`): `NetEntityState` (`net_id`, `quantize`, `rotation`), `InterestArea`, `encode_snapshot(...) -> NetStatus`, `decode_snapshot`, `read_snapshot_header`, `select_relevant(...) -> Optional[Int]`, `snapshot_checksum`.
- Input rollback (`rollback.mojo`): `RollbackSession` (`begin_frame`, `end_frame`, `add_input`, `take_rollback`, `compare_checksum`), `InputResult`, `ChecksumResult`.

## Test and Build

```bash
pixi run test-standalone
```

Verified at `-O0` and `-O3` with `--Werror` (`tests/test_net_standalone.mojo`, including loopback snapshot and rollback coverage).

## Limits

- Performs no socket I/O, framing, ACKs, congestion control, or disconnect handling; the caller transports the byte buffers.
- `net_id` must be assigned uniquely by the game without slot reuse, and spans passed to `encode_snapshot` must be strictly ascending by `net_id` (otherwise `encode_snapshot` returns `NetStatus.malformed`).
- Deterministic rollback requires identical simulation binaries on every peer.
- Currently tested standalone without an engine-runtime multiplayer consumer.
