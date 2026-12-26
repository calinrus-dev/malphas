# `malphas_net` (`packages/net`)

Standalone freestanding Mojo 1.3.0 bit packing, entity delta-snapshot replication, interest management, deterministic input rollback and packet link library (depends only on `math`). It performs no I/O and never allocates: the caller owns the sockets, the buffers and the clock.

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

## Frame Numbers

Snapshots and rollback count frames with `FrameNumber`, 32 bits as in the packets. A frame number starts at 0 and never wraps, which lasts 828 days at 60 Hz. `encode_snapshot` and `read_snapshot_header` report `NetStatus.malformed` for a baseline newer than its frame or older than frame 0. `RollbackSession.received_through` and `confirmed_frame` return `None` until there is such a frame.

## Rollback Needs the Same Build on Every Peer

A rollback session sends inputs, never state, so each peer must compute the same bits from them. Give every peer the same build of the simulation: the same source, Mojo version, optimization level, floating-point flags and CPU target. For example, `-O3` can fuse `a * b + c` into one rounding where `-O0` rounds twice, and from then on the states differ. This package packs the same bits at `-O0` and `-O3`. The simulation around it has no such guarantee.

Send a hash of the build after the header of `connect`, and close with `DisconnectReason.protocol_mismatch` if it differs. During the game, `compare_checksum` finds a `desync` in a confirmed frame. It cannot repair one.

## Links

A `NetLink` is one end of a connection between two peers. It numbers and checks their packets, and both ends run the same loop:

```mojo
from net import (
    BitReader, BitWriter, LinkState, NetLink, PacketKind, PacketResult, read_packet_header, write_packet_header,
)

def send(mut link: NetLink, kind: PacketKind, mut socket: Socket):
    var buf = Array[UInt8, 1200](fill=0)
    var w = BitWriter(Span(buf))
    write_packet_header(w, link.next_header(kind))
    # The payload goes here, for example encode_snapshot(w, ...).
    socket.send(Span(buf)[: w.finish()])

def receive(mut link: NetLink, packet: Span[UInt8, _], mut socket: Socket, now_ms: UInt64):
    var r = BitReader(packet)
    guard case .some(header) = read_packet_header(r) else:
        return
    var receipt = link.receive(header, now_ms)
    if receipt.result != PacketResult.fresh:
        return
    if header.kind == PacketKind.disconnect:
        send(link, PacketKind.ack, socket)
    # Read the payload of the other kinds from `r`. `sequence in receipt.acked` tells whether a packet arrived.

def tick(mut link: NetLink, mut socket: Socket, now_ms: UInt64):
    _ = link.poll_timeout(now_ms, timeout_ms=5000)
    var control = link.control_kind()
    if control:  # The session opens or closes.
        send(link, control.value(), socket)
    elif link.state == LinkState.connected:
        send(link, PacketKind.input, socket)
```

- `link.connect(session, now_ms)` asks for a session, on one side or on both at once. Take an id that the two peers have not used before, such as a random number. If both ask, the higher id wins. If it times out, ask again with another id. A side that does not ask accepts what the peer asks for, or calls `disconnect(DisconnectReason.refused)`.
- `link.disconnect(reason)` closes it, and the other side reads the reason in `link.reason`. `link.reset()` drops it without telling the other side.
- Data is `fresh` once, and only while the link is connected. A `duplicate`, a packet more than 32 behind the newest one (`stale`) and one from another session or after the end (`wrong_session`) carry nothing to read.
- `receipt.acked` holds the packets of this side that the peer acknowledges for the first time, such as the snapshots that can now serve as a baseline. It never holds a packet that did not arrive, and misses one if the headers that acknowledged it got lost or came after a much newer one.
- Only fresh packets hold back `poll_timeout`. A side with nothing to send still needs an `ack` from time to time.

### Packet Layout

Bits go from the least significant one up. The payload follows without padding.

| Field | Bits | Content |
| --- | ---: | --- |
| Tag | 32 | `MLN` and a byte that changes with this layout or the coding of the payloads |
| Kind | 4 | `connect`, `connect_ack`, `input`, `snapshot`, `ack`, `ping`, `pong`, `disconnect` from 0 to 7 |
| `session` | 32 | Id of the session |
| `sequence` | 32 | Number of the packet. It wraps, and RFC 1982 decides which of two is newer |
| Has `ack` | 1 | Clear until the sender has received a packet of this session |
| `ack`, `ack_bits` | 64 | Newest packet received, and one bit for each of the 32 before it. Only after a set bit |
| `reason` | 3 | Only in a `disconnect`: `requested`, `timeout`, `refused`, `protocol_mismatch`, `peer_error` from 0 to 4 |

`read_packet_header` returns `None` for any other tag, kind or reason (`NetStatus.malformed`) and for a packet that ends early (`NetStatus.truncated`).

## Main Exports

- Bitstream and quaternion compression (`bitstream.mojo`): `BitWriter`, `BitReader`, `NetStatus`, `FrameNumber`, `PACKED_QUAT_IDENTITY`, `pack_quat`, `unpack_quat`.
- Delta snapshots and interest filtering (`snapshot_delta.mojo`): `NetEntityState` (`net_id`, `quantize`, `rotation`), `InterestArea`, `encode_snapshot(...) -> NetStatus`, `decode_snapshot`, `read_snapshot_header`, `select_relevant(...) -> Optional[Int]`, `snapshot_checksum`.
- Input rollback (`rollback.mojo`): `RollbackSession` (`begin_frame`, `end_frame`, `add_input`, `take_rollback`, `compare_checksum`), `InputResult`, `ChecksumResult`.
- Packet links (`transport.mojo`): `NetLink` (`connect`, `disconnect`, `reset`, `poll_timeout`, `control_kind`, `next_header`, `receive`), `LinkState`, `PacketHeader`, `PacketKind`, `DisconnectReason`, `PacketReceipt`, `PacketResult`, `PacketSet`, `read_packet_header`, `write_packet_header`.

## Test and Build

```bash
pixi run test-standalone
```

Verified at `-O0` and `-O3` with `--Werror` (`tests/test_net_standalone.mojo`), including snapshots, rollback and links over a simulated network that drops, repeats, delays and reorders packets.

## Limits

- The caller sends and receives the bytes. The library does not resend, split, encrypt or pace packets.
- The session id keeps out late packets and guesses. It does not stop somebody who can read the traffic.
- A link refuses a new session until the open one has ended, so a peer that restarts gets in after the other side times out.
- `net_id` must be assigned uniquely by the game without slot reuse, and spans passed to `encode_snapshot` must be strictly ascending by `net_id` (otherwise `encode_snapshot` returns `NetStatus.malformed`).
- Currently tested standalone without an engine-runtime multiplayer consumer.
