"""Standalone Malphas rollback, snapshot replication and packet link library (`malphas_net`).

The library performs no I/O and never allocates. Buffers belong to the caller, and the caller moves the bytes.
"""

from .bitstream import PACKED_QUAT_IDENTITY, BitReader, BitWriter, FrameNumber, NetStatus, pack_quat, unpack_quat
from .snapshot_delta import (
    InterestArea,
    NetEntityState,
    decode_snapshot,
    encode_snapshot,
    read_snapshot_header,
    select_relevant,
    snapshot_checksum,
)
from .rollback import ChecksumResult, InputResult, RollbackSession
from .transport import (
    DisconnectReason,
    LinkState,
    NetLink,
    PacketHeader,
    PacketKind,
    PacketReceipt,
    PacketResult,
    PacketSet,
    read_packet_header,
    write_packet_header,
)
