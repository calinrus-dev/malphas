"""Standalone Malphas rollback and snapshot replication library (`malphas_net`).

The library performs no I/O and never allocates. Buffers belong to the caller, and the caller moves the bytes.
"""

from .bitstream import PACKED_QUAT_IDENTITY, BitReader, BitWriter, NetStatus, pack_quat, unpack_quat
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
