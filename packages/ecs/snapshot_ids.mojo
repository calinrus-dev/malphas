"""Component ids of a saved world."""

from std.bit import pop_count
from ecs.archetype import MAX_ARCHETYPES
from ecs.registry import MAX_COMPONENTS, CompMask256
from ecs.sparse_rel import MAX_SPARSE_POOLS
from ecs.world_snapshot_val import (
    SNAP_FLAG_EXACT_HANDLES, SNAP_FLAG_HAS_RELATIONS, SNAP_FLAG_HAS_SPARSE, _align_up_4,
    _read_u8, _read_u16, _read_u32, _read_u64_align4, _write_u8, _write_u16, _write_u64_align4,
)


def ecs_snapshot_renumber(addr: UInt64, size: UInt64, ids: Pointer[UInt8, ImmAnyOrigin]) -> Bool:
    """Replaces each component id `i` of a snapshot with `ids[i]`, in place. Ids below 64 are fixed.

    Load the result into a world that registered the same components under other ids. Returns False if a
    section does not fit in `size` bytes.
    """
    if size < 32:
        return False
    var flags = _read_u32(addr + 24)
    var handle_bytes = UInt64(0)
    if (flags & SNAP_FLAG_EXACT_HANDLES) != 0:
        handle_bytes = 8
    elif (flags & (SNAP_FLAG_HAS_SPARSE | SNAP_FLAG_HAS_RELATIONS)) != 0:
        handle_bytes = 4
    var off = UInt64(32)
    for _ in range(min(Int(_read_u32(addr + 12)), MAX_ARCHETYPES)):
        if size - off < 48:
            return False
        var at = addr + off
        var old = CompMask256(0, _read_u64_align4(at + 8), _read_u64_align4(at + 16), _read_u64_align4(at + 24))
        var mask = CompMask256.zero()
        for cid in range(64, MAX_COMPONENTS):
            if old.has(cid):
                mask = mask.with_bit(Int(ids[unsafe_offset=cid]))
        _write_u64_align4(at + 8, mask.w1)
        _write_u64_align4(at + 16, mask.w2)
        _write_u64_align4(at + 24, mask.w3)
        var rows = UInt64(_read_u32(at + 40))
        var data = rows * (handle_bytes + UInt64(pop_count(_read_u16(at + 44))) * 4)
        var columns = UInt64(_read_u8(at + 46)) + UInt64(_read_u8(at + 47))
        off += 48
        if columns * 4 > size - off:
            return False
        for c in range(Int(columns)):
            var column = addr + off + UInt64(c * 4)
            _write_u8(column, ids[unsafe_offset=Int(_read_u8(column))])
            data += _align_up_4(rows * UInt64(_read_u16(column + 2)))
        off += columns * 4
        if data > size - off:
            return False
        off += data
    if size - off < 12:
        return False
    var pools = min(Int(_read_u32(addr + off)), MAX_SPARSE_POOLS)
    off += 12
    for _ in range(pools):
        if size - off < 16:
            return False
        var at = addr + off
        var cid = Int(_read_u16(at + 8))
        if cid >= MAX_COMPONENTS:
            return False
        _write_u16(at + 8, UInt16(ids[unsafe_offset=cid]))
        var data = UInt64(_read_u32(at + 12)) * (8 + _align_up_4(UInt64(_read_u16(at + 10))))
        off += 16
        if data > size - off:
            return False
        off += data
    return True
