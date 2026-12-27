# Net Loopback Sample

Two-peer in-memory loopback demonstration of `malphas_net` (`packages/net`):

- Packet framing and handshake via `NetLink`, `PacketHeader`, `write_packet_header`, and `read_packet_header`.
- Fixed-timestep prediction, 2-frame latency injection, rollback replay, and checksum confirmation via `RollbackSession`.
- Interest filtering (`InterestArea` + `select_relevant`) and delta-compressed snapshot replication (`encode_snapshot` / `decode_snapshot`).

## Run

```bash
pixi run mojo run -O0 -I packages -I modules -I deps/stolas/src -I deps/phoenix/src samples/net_loopback/main.mojo
```
