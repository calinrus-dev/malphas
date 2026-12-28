"""Component ids and schemas of a saved world."""

from std.bit import pop_count
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.archetype import MAX_ARCHETYPES, Archetype
from ecs.planar_meta import MAX_PLANAR_SOA_LEAVES
from ecs.registry import (
    COMP_FLAG_RETIRED, COMP_FLAG_UNBOUND, MAX_COMPONENTS, STORAGE_TABLE_BLOB, STORAGE_TABLE_PLANAR_SOA, STORAGE_TAG_ZERO,
    CompMask256, CompPlanarLayout,
)
from ecs.slab import MAX_BYTES_PER_ENTITY
from ecs.sparse_rel import MAX_SPARSE_POOLS
from ecs.world_core import EcsWorld, _alloc_raw, _copy_raw_bytes, _round_page_4k, free_pages
from ecs.world_snapshot_val import (
    SNAP_FLAG_EXACT_HANDLES, SNAP_FLAG_HAS_RELATIONS, SNAP_FLAG_HAS_SCHEMAS, SNAP_FLAG_HAS_SPARSE,
    SNAP_SCHEMA_BYTES, _align_up_4, _read_u8, _read_u16, _read_u32, _read_u64_align4, _schema_entry_bytes,
    _write_u8, _write_u16, _write_u32, _write_u64_align4,
)
from ecs.world_storage import ecs_register_component_at_id


def ecs_snapshot_renumber(addr: UInt64, size: UInt64, ids: Pointer[UInt8, ImmAnyOrigin]) -> Bool:
    """Replaces each component id `i` of a snapshot with `ids[i]`, in place. Only a tag can go below 64, and none below 8.

    Load the result into a world that registered the same components under other ids. Returns False if a
    section does not fit in `size` bytes, or if `ids` gives a component in use another id than that. Writes nothing
    when no id changes.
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
        var old = CompMask256(_read_u64_align4(at), _read_u64_align4(at + 8), _read_u64_align4(at + 16), _read_u64_align4(at + 24))
        var mask = CompMask256.from_lo(old.w0 & 0xFF)
        for cid in range(8, MAX_COMPONENTS):
            if old.has(cid):
                if ids[unsafe_offset=cid] < 8 or mask.has(Int(ids[unsafe_offset=cid])):
                    return False
                mask = mask.with_bit(Int(ids[unsafe_offset=cid]))
        if not mask.equals(old):
            _write_u64_align4(at, mask.w0)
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
            var cid = _read_u8(column)
            if ids[unsafe_offset=Int(cid)] < 64:
                return False
            if ids[unsafe_offset=Int(cid)] != cid:
                _write_u8(column, ids[unsafe_offset=Int(cid)])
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
        if cid >= MAX_COMPONENTS or ids[unsafe_offset=cid] < 64:
            return False
        if Int(ids[unsafe_offset=cid]) != cid:
            _write_u16(at + 8, UInt16(ids[unsafe_offset=cid]))
        var data = UInt64(_read_u32(at + 12)) * (8 + _align_up_4(UInt64(_read_u16(at + 10))))
        off += 16
        if data > size - off:
            return False
        off += data
    if (flags & SNAP_FLAG_HAS_SCHEMAS) == 0:
        return True
    var schemas = UInt64(_read_u32(addr + 28))
    if schemas < off or (schemas & 3) != 0 or schemas + 4 > size:
        return False
    off = schemas + 4
    for _ in range(Int(_read_u32(addr + schemas))):
        if size - off < SNAP_SCHEMA_BYTES:
            return False
        var at = addr + off
        var cid = Int(_read_u32(at))
        var bytes = _schema_entry_bytes(at)
        if cid >= MAX_COMPONENTS or ids[unsafe_offset=cid] < 8 or bytes > size - off:
            return False
        if Int(ids[unsafe_offset=cid]) != cid:
            _write_u32(at, UInt32(ids[unsafe_offset=cid]))
        off += bytes
    return True


def ecs_snapshot_keeps(world: EcsWorld, arch: Archetype) -> Bool:
    """Whether a snapshot stores an archetype. It leaves out one without objects that has a component of a replaced type."""
    for cid in range(8, Int(world.comp_count) if arch.entity_count == 0 else 8):
        if (world.comp_descs()[unsafe_offset=cid].flags & COMP_FLAG_RETIRED) != 0 and arch.mask256().has(cid): return False
    return True


def _snapshot_write_schemas(world: EcsWorld, out_addr: UInt64, buf_bytes: UInt64, mut off: UInt64) -> Bool:
    """Appends the schema section at `off` if the snapshot holds a registered id of 64 or more. False if it does not fit."""
    var used = CompMask256.zero()
    for a in range(Int(world.archetype_count)):
        var arch = world.archetypes()[unsafe_offset=a]
        if not ecs_snapshot_keeps(world, arch): continue
        used = CompMask256(0, used.w1 | arch.comp_mask_hi, used.w2 | arch.comp_mask_w2, used.w3 | arch.comp_mask_w3)
    var pools = world.sparse_pools()
    for p in range(Int(world.sparse_pool_count)):
        if pools[unsafe_offset=p].active != 0 and pools[unsafe_offset=p].count > 0:
            used = used.with_bit(Int(pools[unsafe_offset=p].comp_id))

    var start = off
    var at = start + 4
    var count: UInt32 = 0
    for cid in range(64, MAX_COMPONENTS):
        var d = world.comp_descs()[unsafe_offset=cid]
        if not used.has(cid) or d.name_hash == 0:
            continue
        var lay = CompPlanarLayout.empty()
        if d.storage_kind == STORAGE_TABLE_PLANAR_SOA:
            lay = world.comp_planar_layouts()[unsafe_offset=cid]
        var bytes = SNAP_SCHEMA_BYTES + UInt64(lay.leaf_count) * 4
        if at + bytes > buf_bytes:
            return False
        var entry = out_addr + at
        _write_u32(entry, UInt32(cid))
        _write_u64_align4(entry + 4, d.name_hash)
        _write_u16(entry + 12, d.size_bytes)
        _write_u16(entry + 14, d.align_bytes)
        _write_u8(entry + 16, d.storage_kind)
        _write_u8(entry + 17, lay.leaf_count)
        _write_u16(entry + 18, UInt16(lay.flags))
        for k in range(Int(lay.leaf_count)):
            _write_u32(entry + SNAP_SCHEMA_BYTES + UInt64(k * 4), UInt32(lay.leaf_sizes[k]) | (UInt32(lay.leaf_struct_offsets[k]) << 16))
        at += bytes
        count += 1
    if count == 0:
        return True
    if start > 0xFFFFFFFF:  # The header holds the offset in 32 bits
        return False
    _write_u32(out_addr + start, count)
    _write_u32(out_addr + 24, _read_u32(out_addr + 24) | SNAP_FLAG_HAS_SCHEMAS)
    _write_u32(out_addr + 28, UInt32(start))
    off = at
    return True


def _schema_entry_is_valid(entry: UInt64) -> Bool:
    var size = Int(_read_u16(entry + 12))
    var kind = _read_u8(entry + 16)
    var leaves = Int(_read_u8(entry + 17))
    if kind < STORAGE_TABLE_BLOB or kind > STORAGE_TABLE_PLANAR_SOA or size > MAX_BYTES_PER_ENTITY:
        return False
    if (size == 0 or _read_u32(entry) < 64) and kind != STORAGE_TAG_ZERO:
        return False
    if leaves > (MAX_PLANAR_SOA_LEAVES if kind == STORAGE_TABLE_PLANAR_SOA else 0):
        return False
    for k in range(leaves):
        var leaf = entry + SNAP_SCHEMA_BYTES + UInt64(k * 4)
        var bytes = Int(_read_u8(leaf))
        var offset = Int(_read_u16(leaf + 2))
        if (bytes != 1 and bytes != 2 and bytes != 4 and bytes != 8) or offset % bytes != 0 or offset + bytes > size:
            return False
    return True


def _snapshot_match_schemas(
    world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, mut addr: UInt64, size: UInt64,
) -> Int32:
    """Finds each saved component in `world` by its hash. Points `addr` to a renumbered copy if an id changes.

    The caller frees the copy. Returns 0, or a negative load error: -3 damaged, -4 no memory, -5 an id that
    belongs to another component.
    """
    var schemas = UInt64(_read_u32(addr + 28))
    if schemas < 32 or (schemas & 3) != 0 or schemas + 4 > size:
        return -3
    var count = Int(_read_u32(addr + schemas))
    var descs = world.comp_descs()
    var ids = Array[UInt8, MAX_COMPONENTS](fill=0)
    var id_of = ids.unsafe_ptr()
    # An id without an entry stays 0, which the renumbering refuses, if the world uses it for something else
    for cid in range(MAX_COMPONENTS):
        if cid < 64 or descs[unsafe_offset=cid].name_hash == 0:
            id_of[unsafe_offset=cid] = UInt8(cid)
    var seen = CompMask256.zero()
    var taken = CompMask256.zero()
    var off = schemas + 4
    for _ in range(count):
        if size - off < SNAP_SCHEMA_BYTES:
            return -3
        var entry = addr + off
        var cid = Int(_read_u32(entry))
        var hash = _read_u64_align4(entry + 4)
        var bytes = _schema_entry_bytes(entry)
        if cid < 8 or cid >= MAX_COMPONENTS or seen.has(cid) or hash == 0:
            return -3
        if bytes > size - off or not _schema_entry_is_valid(entry):
            return -3
        seen = seen.with_bit(cid)
        if descs[unsafe_offset=cid].name_hash == hash:
            id_of[unsafe_offset=cid] = UInt8(cid)
            taken = taken.with_bit(cid)
        off += bytes

    var moved = False
    off = schemas + 4
    for _ in range(count):
        var entry = addr + off
        var cid = Int(_read_u32(entry))
        var hash = _read_u64_align4(entry + 4)
        off += _schema_entry_bytes(entry)
        if descs[unsafe_offset=cid].name_hash == hash:
            continue
        # A hash can be registered twice, with two storage kinds
        var found = 0
        while found < MAX_COMPONENTS and (descs[unsafe_offset=found].name_hash != hash or taken.has(found) or descs[unsafe_offset=found].storage_kind != _read_u8(entry + 16)):
            found += 1
        if found == MAX_COMPONENTS:
            if descs[unsafe_offset=cid].name_hash != 0:
                return -5
            continue
        id_of[unsafe_offset=cid] = UInt8(found)
        taken = taken.with_bit(found)
        moved = True

    var source = addr
    if moved:
        addr = _alloc_raw(alloc_fn, _round_page_4k(size))
        if addr == 0:
            return -4
        _copy_raw_bytes(addr, source, Int(size))
    if not ecs_snapshot_renumber(addr, size, id_of.as_imm()):
        if moved:
            free_pages(free_fn, addr, _round_page_4k(size))
        return -3
    return 0


def _snapshot_register_schemas(mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn, addr: UInt64) -> Bool:
    """Registers the saved components that the world lacks, with their hash and planar layout."""
    var entry = addr + UInt64(_read_u32(addr + 28)) + 4
    for _ in range(Int(_read_u32(entry - 4))):
        var cid = Int(_read_u32(entry))
        if world.comp_descs()[unsafe_offset=cid].name_hash == 0:
            if not _schema_entry_is_valid(entry): return False
            var size = _read_u16(entry + 12)
            if ecs_register_component_at_id(
                world, alloc_fn, cid, _read_u64_align4(entry + 4), Int(size), Int(_read_u16(entry + 14)),
                _read_u8(entry + 16), 0, 0, 0, 0, 0, free_fn,
            ) < 0:
                return False
            world.comp_descs()[unsafe_offset=cid].flags = COMP_FLAG_UNBOUND
            var lay = CompPlanarLayout.empty()
            lay.leaf_count = _read_u8(entry + 17)
            lay.struct_size = size
            lay.flags = UInt32(_read_u16(entry + 18))
            for k in range(Int(lay.leaf_count)):
                var leaf = entry + SNAP_SCHEMA_BYTES + UInt64(k * 4)
                lay.leaf_sizes[k] = _read_u8(leaf)
                lay.leaf_struct_offsets[k] = _read_u16(leaf + 2)
                lay.max_leaf_bytes = max(lay.max_leaf_bytes, lay.leaf_sizes[k])
            world.comp_planar_layouts()[unsafe_offset=cid] = lay
        entry += _schema_entry_bytes(entry)
    return True
