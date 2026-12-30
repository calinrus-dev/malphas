from std.sys import size_of
from ecs.types import AllocPagesFn, FreePagesFn
from ecs.registry import (
    STORAGE_TABLE_BLOB,
    STORAGE_TABLE_COLD,
    STORAGE_TABLE_PLANAR_SOA,
    STORAGE_SPARSE_SET,
    STORAGE_TAG_ZERO, COMP_FLAG_UNBOUND,
    MAX_COMPONENTS,
    MAX_RESOURCES,
    RESOURCE_HASH,
    RESOURCE_HELD, RESOURCE_PENDING, RESOURCE_SAVE,
    RESOURCE_SESSION,
    MAX_EVENT_CHANNELS,
    EVENT_CHANNEL_CAP,
    ComponentDesc,
    ResourceOpFn,
    ResourceSlot,
    EventRecord,
    EventChannel,
    EventReader,
)
from ecs.planar_meta import saved_name_hash
from ecs.saved_state import SavedRecord, StateWriter
from ecs.sparse_rel import (
    REL_FLAG_EXCLUSIVE,
    REL_FLAG_ON_DELETE_REMOVE,
    MAX_SPARSE_POOLS,
    sparse_pool_init,
    sparse_pool_set,
    sparse_pool_get,
    sparse_pool_remove,
    relation_store_init,
    relation_store_ensure_edge_cap,
    relation_register_type,
    relation_add_pair,
    relation_remove_pair,
    relation_has_pair,
    relation_collect_targets,
    relation_collect_sources,
)
from ecs.archetype import (
    ENTITY_GEN_MASK,
    INVALID_ENTITY,
    REL_ISA,
    OBS_ON_ADD,
    OBS_ON_REMOVE,
    OBS_ON_SET,
    HOOK_MASK_DYN_SENTINEL,
    entity_index,
)
from ecs.world_core import (
    POOL_EVENTS_BYTES,
    EcsWorld,
    _alloc_raw,
    _round_page_4k,
    _copy_raw_bytes,
    _zero_raw_bytes,
    ecs_drop_resource,
    ecs_is_alive,
    free_pages,
    _fire_comp_lifecycle,
    _fire_observers_comp_id,
    _has_comp_callbacks,
)


def _ensure_wave_slots(mut world: EcsWorld, alloc_fn: AllocPagesFn) -> Bool:
    if world.wave_slots_ptr != 0:
        return True
    var bytes = _round_page_4k(UInt64(Int(world.max_entities) * 4))
    var p = _alloc_raw(alloc_fn, bytes)
    if p == 0:
        return False
    _zero_raw_bytes(p, Int(bytes))
    world.wave_slots_ptr = p
    return True


# =========================================================================
# Dynamic Component Registry (256 IDs, Hot/Cold/Sparse/Tag) & FieldDescs
# =========================================================================
def ecs_register_component_at_id(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    cid: Int,
    name_hash: UInt64,
    size_bytes: Int,
    align_bytes: Int,
    storage_kind: UInt8 = STORAGE_TABLE_BLOB,
    dtor_fn: UInt64 = 0,
    on_add_fn: UInt64 = 0,
    on_remove_fn: UInt64 = 0,
    on_set_fn: UInt64 = 0,
    hook_ctx: UInt64 = 0,
    free_fn: Optional[FreePagesFn] = None,
) -> Int:
    """Registers a component at an explicit ID (used by binary snapshot exact-ID restoration)."""
    if cid < 8 or cid >= MAX_COMPONENTS:
        return -1
    var descs = world.comp_descs()
    if descs[unsafe_offset=cid].name_hash != 0:
        return -1
    var sp_idx: Int32 = -1
    if storage_kind == STORAGE_SPARSE_SET:
        var s_n = Int(world.sparse_pool_count)
        if s_n >= MAX_SPARSE_POOLS:
            return -1
        if not sparse_pool_init(
            world.sparse_pools()[unsafe_offset=s_n],
            alloc_fn,
            free_fn,
            UInt16(cid),
            size_bytes,
            Int(world.max_entities),
        ):
            return -1
        sp_idx = Int32(s_n)
        world.sparse_pool_count = UInt32(s_n + 1)

    var eff_align = max(align_bytes, 1)
    var eff_size = max(size_bytes, 1) if storage_kind == STORAGE_SPARSE_SET else max(size_bytes, 0)
    descs[unsafe_offset=cid] = ComponentDesc(
        name_hash if name_hash != 0 else UInt64(cid + 0x2000),
        on_add_fn,
        on_remove_fn,
        on_set_fn,
        dtor_fn,
        hook_ctx,
        UInt16(cid),
        UInt16(eff_size),
        UInt16(eff_align),
        storage_kind,
        0,
        sp_idx,
        0,
        0,
    )
    if (on_add_fn | on_remove_fn | on_set_fn | dtor_fn) != 0:
        if cid < 64:
            world.comp_hook_mask_lo |= UInt64(1) << UInt64(cid)
        else:
            world.comp_hook_mask_lo |= HOOK_MASK_DYN_SENTINEL
    if UInt32(cid + 1) > world.comp_count:
        world.comp_count = UInt32(cid + 1)
    return cid


def ecs_register_component(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    name_hash: UInt64,
    size_bytes: Int,
    align_bytes: Int,
    storage_kind: UInt8 = STORAGE_TABLE_BLOB,
    dtor_fn: UInt64 = 0,
    on_add_fn: UInt64 = 0,
    on_remove_fn: UInt64 = 0,
    on_set_fn: UInt64 = 0,
    hook_ctx: UInt64 = 0,
    free_fn: Optional[FreePagesFn] = None,
) -> Int:
    """Registers an arbitrary runtime component (up to 256 IDs).

    - IDs 0..7 are built-in planar SIMD core components
    - IDs 8..63 hold zero-byte tags (56 slots in w0)
    - IDs 64..255 hold STORAGE_TABLE_BLOB (hot), STORAGE_TABLE_COLD (cold sibling), or STORAGE_SPARSE_SET
    """
    var cid: Int = -1
    var descs = world.comp_descs()
    if storage_kind == STORAGE_TAG_ZERO:
        for i in range(8, 64):
            if descs[unsafe_offset=i].name_hash == 0:
                cid = i
                break
        if cid < 0:
            for i in range(64, MAX_COMPONENTS):
                if descs[unsafe_offset=i].name_hash == 0:
                    cid = i
                    break
    else:
        for i in range(64, MAX_COMPONENTS):
            if descs[unsafe_offset=i].name_hash == 0:
                cid = i
                break
    if cid < 0:
        return -1
    return ecs_register_component_at_id(
        world, alloc_fn, cid, name_hash, size_bytes, align_bytes, storage_kind,
        dtor_fn, on_add_fn, on_remove_fn, on_set_fn, hook_ctx, free_fn,
    )


@always_inline
def ecs_get_component_field_range(
    world: EcsWorld,
    comp_id: Int,
    mut out_start: Int,
    mut out_count: Int,
) -> Bool:
    """Returns (start_index, count) into world.field_descs() for automatic Inspector reflection."""
    if comp_id < 0 or comp_id >= MAX_COMPONENTS:
        out_start = 0
        out_count = 0
        return False
    var cd = world.comp_descs()[unsafe_offset=comp_id]
    out_start = Int(cd.field_desc_start)
    out_count = Int(cd.field_desc_count)
    return out_count > 0


def ecs_get_comp_name(
    world: EcsWorld,
    comp_id: Int,
    out_ptr: Pointer[UInt8, MutUntrackedOrigin],
    max_len: Int,
) -> Int:
    """Copies the component name after its last dot into out_ptr (null-terminating if space allows); returns length."""
    if comp_id < 0 or comp_id >= MAX_COMPONENTS or max_len <= 0:
        return 0
    var entry = world.comp_names()[unsafe_offset=comp_id]
    var start = entry.name_len()
    while start > 0 and entry.name_byte(start - 1) != 46: start -= 1  # '.'
    var n = min(entry.name_len() - start, max_len)
    for i in range(n):
        out_ptr[unsafe_offset=i] = entry.name_byte(start + i)
    if n < max_len:
        out_ptr[unsafe_offset=n] = 0
    return n


def ecs_find_component_by_hash(world: EcsWorld, schema_hash: UInt64) -> Int:
    """Cold-plane O(N<=256) lookup returning registered comp_id matching schema_hash, or -1. A claimed one comes first."""
    if schema_hash == 0:
        return -1
    var descs = world.comp_descs()
    var lim = min(Int(world.comp_count), MAX_COMPONENTS)
    var found = -1
    for cid in range(lim):
        if descs[unsafe_offset=cid].name_hash == schema_hash:
            if (descs[unsafe_offset=cid].flags & COMP_FLAG_UNBOUND) == 0: return cid
            found = cid
    return found


def ecs_component_rows(world: EcsWorld, comp_id: Int) -> Int:
    """Number of entities with a component of any storage kind."""
    var pool = Int(world.comp_descs()[unsafe_offset=comp_id].sparse_pool_idx)
    var rows = Int(world.sparse_pools()[unsafe_offset=pool].count) if pool >= 0 else 0
    for a in range(Int(world.archetype_count)):
        if world.archetypes()[unsafe_offset=a].mask256().has(comp_id): rows += Int(world.archetypes()[unsafe_offset=a].entity_count)
    return rows


# =========================================================================
# Typed World Resources & Double-Buffered Pull Events
# =========================================================================
def ecs_claim_resource(
    mut world: EcsWorld, name_hash: UInt64, type_hash: UInt64, size_bytes: Int, align_bytes: Int = 64
) -> Int:
    """The slot of a type name, with a block of `size_bytes` that holds no value yet. `align_bytes` is a power of two up to
    4096, and the block is aligned to 64 at least. What it held before is destroyed, also if another build of the type put
    it there. Without memory, or with `MAX_RESOURCES` other names in the world, it returns -1 and changes nothing else than
    `resource_refused`."""
    var slots = world.resources(); var count = Int(world.resource_count); var rid = 0
    while rid < count and slots[unsafe_offset=rid].name_hash != name_hash: rid += 1
    var old = slots[unsafe_offset=rid] if rid < count else ResourceSlot.empty()
    var align = max(align_bytes, 64); var size = max(size_bytes, 1); var address = old.address
    # `aligned_alloc` wants a multiple of the alignment, and the host frees with the size it was asked for. Only
    # alignments above 64 are rounded here: allocators round to 64 themselves.
    var bytes = UInt32((size + align - 1) & ~(align - 1) if align > 64 else size)
    if old.size_bytes != bytes or (old.address & UInt64(align - 1)) != 0:
        var alloc_fn = Pointer(to=world.alloc_fn_addr).unsafe_bitcast[AllocPagesFn]()[]
        address = _alloc_raw(alloc_fn, UInt64(bytes), UInt32(align)) if rid < MAX_RESOURCES else UInt64(0)
        if address == 0:
            world.resource_refused = max(world.resource_refused, 1)
            return -1
    if rid < count: ecs_drop_resource(world, rid)
    if address != old.address and old.address != 0:
        free_pages(Pointer(to=world.free_fn_addr).unsafe_bitcast[FreePagesFn]()[], old.address, UInt64(old.size_bytes))
    slots[unsafe_offset=rid] = ResourceSlot(type_hash, name_hash, address, 0, bytes, world.change_epoch, 0, old.misread)
    world.resource_count = UInt32(max(count, rid + 1))
    return rid


def ecs_register_resource(mut world: EcsWorld, type_hash: UInt64, size_bytes: Int, align_bytes: Int = 16) -> Int:
    """A zeroed resource of plain bytes under a constant, for the engine. `align_bytes` can be 64 at most."""
    var rid = ecs_claim_resource(world, type_hash, type_hash, size_bytes)
    if rid >= 0:
        ref slot = world.resources()[unsafe_offset=rid]
        _zero_raw_bytes(slot.address, Int(slot.size_bytes))
        slot.flags = RESOURCE_HELD
    return rid


def ecs_set_resource(mut world: EcsWorld, res_id: Int, data_addr: UInt64, size_bytes: Int) -> Bool:
    if res_id < 0 or res_id >= Int(world.resource_count):
        return False
    var slots = world.resources()
    var slot = slots[unsafe_offset=res_id]
    if (slot.flags & RESOURCE_HELD) == 0 or size_bytes > Int(slot.size_bytes):
        return False
    _copy_raw_bytes(slot.address, data_addr, size_bytes)
    slot.changed_epoch = world.change_epoch
    slots[unsafe_offset=res_id] = slot
    return True


@always_inline
def ecs_get_resource(world: EcsWorld, res_id: Int) -> UInt64:
    if res_id < 0 or res_id >= Int(world.resource_count):
        return 0
    var slot = world.resources()[unsafe_offset=res_id]
    return slot.address if (slot.flags & RESOURCE_HELD) != 0 else UInt64(0)


def ecs_find_resource_by_hash(world: EcsWorld, type_hash: UInt64, name_hash: UInt64 = 0) -> Int:
    """Returns registered resource slot index matching type_hash, or -1. A type that changed its `STATE_NAME` in a reload
    leaves a slot with the same type_hash, which `name_hash` tells apart."""
    if type_hash == 0:
        return -1
    var slots = world.resources()
    for i in range(Int(world.resource_count)):
        var s = slots[unsafe_offset=i]
        if (s.flags & RESOURCE_HELD) != 0 and s.type_hash == type_hash and (name_hash == 0 or s.name_hash == name_hash):
            return i
    return -1


def ecs_hash_resource(world: EcsWorld, res_id: Int) -> UInt64:
    """Hash of a value and its type, or 0 if the type is not `Hashable`."""
    var slot = world.resources()[unsafe_offset=res_id]
    if (slot.flags & RESOURCE_HELD) == 0 or slot.op_fn == 0:
        return 0
    var op = Pointer(to=slot.op_fn).unsafe_bitcast[ResourceOpFn]()[]
    return op(slot.block[NoneType, MutUntrackedOrigin](), RESOURCE_HASH, slot.type_hash)


def ecs_save_resources(world: EcsWorld, mut data: StateWriter) -> UInt32:
    """Writes a record for each `SavedState` and returns how many. One that no type has claimed since the last load goes
    on as it is."""
    var count = UInt32(0)
    for i in range(Int(world.resource_count)):
        var slot = world.resources()[unsafe_offset=i]
        if (slot.flags & RESOURCE_PENDING) != 0:
            data.write_bytes(Span(unsafe_ptr=slot.block[UInt8, MutUntrackedOrigin](), length=Int(slot.size_bytes)))
            count += 1
        elif (slot.flags & RESOURCE_HELD) != 0 and slot.op_fn != 0:
            var op = Pointer(to=slot.op_fn).unsafe_bitcast[ResourceOpFn]()[]
            count += UInt32(op(slot.block[NoneType, MutUntrackedOrigin](), RESOURCE_SAVE, UInt64(Int(Pointer(to=data)))))
    return count


def ecs_restore_resources(mut world: EcsWorld, var place: Pointer[UInt8, MutUntrackedOrigin], count: UInt32) -> Bool:
    """Keeps the records of a saved game until the project asks for their types. False without memory or a free slot."""
    for _ in range(count):
        ref record = place.unsafe_bitcast[SavedRecord]()[]
        var size = size_of[SavedRecord]() + (Int(record.size) + 7) // 8 * 8
        if place.unsafe_bitcast[UInt64]()[] != 0x2E736168706C616D:  # "malphas.", which is optional for a reader
            var rid = ecs_claim_resource(world, saved_name_hash(Span(unsafe_ptr=place, length=32)), 0, size)
            if rid < 0: return False
            ref slot = world.resources()[unsafe_offset=rid]
            _copy_raw_bytes(slot.address, UInt64(Int(place)), size)
            slot.flags = RESOURCE_PENDING | (RESOURCE_SESSION if record.session != 0 else 0)
        place = place.unsafe_offset(size)
    return True


def ecs_restore_free_list(mut world: EcsWorld, order: Span[UInt32, _]) -> Bool:
    """Sets the order in which spawns reuse the free entity slots, the last one first. False, without a change, unless `order`
    has each of them once."""
    comptime SEEN = ~ENTITY_GEN_MASK  # No generation has this bit
    var generations = world.generations(); var valid = len(order) == Int(world.free_count)
    for i in range(len(order) if valid else 0):
        var slot = order[i]
        valid = 0 < slot < world.next_entity_index and not world.entities()[unsafe_offset=Int(slot)].is_alive()
        valid = valid and generations[unsafe_offset=Int(slot)] & SEEN == 0
        if not valid: break
        generations[unsafe_offset=Int(slot)] |= SEEN
    for i in range(1, Int(world.next_entity_index)): generations[unsafe_offset=i] &= ENTITY_GEN_MASK
    for i in range(len(order) if valid else 0): world.free_list()[unsafe_offset=i] = order[i]
    return valid


def ecs_move_session_resources(mut source: EcsWorld, mut target: EcsWorld):
    """Gives the `SessionState` values to a world without project resources and with the same allocator. Their blocks change
    owner and stay where they are. One that finds no slot ends with `source`."""
    for i in range(Int(source.resource_count)):
        ref slot = source.resources()[unsafe_offset=i]
        if (slot.flags & RESOURCE_SESSION) == 0 or (slot.flags & (RESOURCE_HELD | RESOURCE_PENDING)) == 0:
            continue
        var other = 0
        while other < Int(target.resource_count) and target.resources()[unsafe_offset=other].name_hash != slot.name_hash: other += 1
        if other < Int(target.resource_count): continue  # A saved game has it too
        if target.resource_count == UInt32(MAX_RESOURCES):
            target.resource_refused = 1
            return
        slot.changed_epoch = target.change_epoch
        target.resources()[unsafe_offset=Int(target.resource_count)] = slot
        target.resource_count += 1
        slot = ResourceSlot.empty()


def ecs_find_event_channel_by_hash(world: EcsWorld, type_hash: UInt64) -> Int:
    """Returns registered event channel index matching type_hash, or -1."""
    if type_hash == 0:
        return -1
    var chs = world.event_channels()
    for i in range(Int(world.event_channel_count)):
        var ch = chs[unsafe_offset=i]
        if ch.active != 0 and ch.type_hash == type_hash:
            return i
    return -1


def ecs_find_relation_by_hash(world: EcsWorld, name_hash: UInt64) -> UInt32:
    """Returns registered relation ID matching name_hash, or 0 if not registered."""
    if name_hash == 0 or world.relations.types_ptr == 0:
        return 0
    var types = world.relations.types()
    for i in range(Int(world.relations.type_count)):
        var td = types[unsafe_offset=i]
        if td.name_hash == name_hash:
            return td.rel_id
    return 0


def ecs_register_event_channel(mut world: EcsWorld, alloc_fn: AllocPagesFn, type_hash: UInt64) -> Int:
    var cid = Int(world.event_channel_count)
    if cid >= MAX_EVENT_CHANNELS:
        return -1
    if world.events_ptr == 0:
        world.events_ptr = _alloc_raw(alloc_fn, POOL_EVENTS_BYTES)
        if world.events_ptr == 0:
            return -1
    world.event_channels()[unsafe_offset=cid] = EventChannel(type_hash, 0, 0, 0, 0, 1)
    world.event_channel_count = UInt32(cid + 1)
    return cid


def ecs_send_event(mut world: EcsWorld, channel_id: Int, ev: EventRecord) -> Bool:
    if channel_id < 0 or channel_id >= Int(world.event_channel_count) or world.events_ptr == 0:
        return False
    var chs = world.event_channels()
    var ch = chs[unsafe_offset=channel_id]
    if Int(ch.cur_count) >= EVENT_CHANNEL_CAP:
        return False
    var bank_off = (channel_id * 2 + Int(ch.cur_bank)) * EVENT_CHANNEL_CAP + Int(ch.cur_count)
    world.events()[unsafe_offset=bank_off] = ev
    ch.cur_count += 1
    chs[unsafe_offset=channel_id] = ch
    return True


def ecs_events_swap_frame(mut world: EcsWorld):
    """Double-buffer frame flip: events survive 2 full frames for all independent readers."""
    var chs = world.event_channels()
    for c in range(Int(world.event_channel_count)):
        var ch = chs[unsafe_offset=c]
        ch.base_seq += UInt64(ch.prev_count)
        ch.prev_count = ch.cur_count
        ch.cur_count = 0
        ch.cur_bank = 1 - ch.cur_bank
        chs[unsafe_offset=c] = ch


def ecs_read_events(
    world: EcsWorld,
    mut reader: EventReader,
    out_buf: Pointer[EventRecord, MutUntrackedOrigin],
    max_out: Int,
) -> Int:
    """Non-destructive pull read advancing only this reader's cursor."""
    var cid = Int(reader.channel_id)
    if cid < 0 or cid >= Int(world.event_channel_count) or world.events_ptr == 0:
        return 0
    var ch = world.event_channels()[unsafe_offset=cid]
    var buf = world.events()
    var start_seq = max(reader.next_seq, ch.base_seq)
    var end_seq = ch.base_seq + UInt64(ch.prev_count) + UInt64(ch.cur_count)
    if start_seq >= end_seq:
        return 0
    var prev_bank = 1 - Int(ch.cur_bank)
    var prev_end = ch.base_seq + UInt64(ch.prev_count)
    var written = 0
    var seq = start_seq
    while seq < end_seq and written < max_out:
        if seq < prev_end:
            var idx = Int(seq - ch.base_seq)
            out_buf[unsafe_offset=written] = buf[unsafe_offset=(cid * 2 + prev_bank) * EVENT_CHANNEL_CAP + idx]
        else:
            var idx = Int(seq - prev_end)
            out_buf[unsafe_offset=written] = buf[unsafe_offset=(cid * 2 + Int(ch.cur_bank)) * EVENT_CHANNEL_CAP + idx]
        written += 1
        seq += 1
    reader.next_seq = seq
    return written


# =========================================================================
# Hybrid Non-fragmenting SparsePool & First-Class M:N Entity Relationships
# =========================================================================
def ecs_set_sparse_component(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    entity_id: UInt64,
    comp_id: Int,
    data_addr: UInt64,
) -> Bool:
    if not ecs_is_alive(world, entity_id) or comp_id < 0 or comp_id >= MAX_COMPONENTS:
        return False
    var desc = world.comp_descs()[unsafe_offset=comp_id]
    if desc.storage_kind != STORAGE_SPARSE_SET or desc.sparse_pool_idx < 0:
        return False
    var idx = Int(entity_index(entity_id))
    var sp_i = Int(desc.sparse_pool_idx)
    var existed = sparse_pool_get(world.sparse_pools()[unsafe_offset=sp_i], idx) != 0
    if not existed and world.readers != 0:
        return False
    var ok = sparse_pool_set(
        world.sparse_pools()[unsafe_offset=sp_i],
        alloc_fn,
        free_fn,
        entity_id,
        idx,
        data_addr,
        world.change_epoch,
    )
    if ok and _has_comp_callbacks(world, comp_id):
        if not existed:
            _fire_observers_comp_id(world, comp_id, OBS_ON_ADD, entity_id)
            _fire_comp_lifecycle(world, comp_id, OBS_ON_ADD, entity_id)
        _fire_observers_comp_id(world, comp_id, OBS_ON_SET, entity_id)
        _fire_comp_lifecycle(world, comp_id, OBS_ON_SET, entity_id)
    return ok


@always_inline
def ecs_get_sparse_component(world: EcsWorld, entity_id: UInt64, comp_id: Int) -> UInt64:
    if not ecs_is_alive(world, entity_id) or comp_id < 0 or comp_id >= MAX_COMPONENTS:
        return 0
    var desc = world.comp_descs()[unsafe_offset=comp_id]
    if desc.storage_kind != STORAGE_SPARSE_SET or desc.sparse_pool_idx < 0:
        return 0
    return sparse_pool_get(world.sparse_pools()[unsafe_offset=Int(desc.sparse_pool_idx)], Int(entity_index(entity_id)))


@always_inline
def sparse_value[T: AnyType, origin: Origin](world: EcsWorld, entity_id: UInt64, comp_id: Int) -> Optional[Pointer[T, origin]]:
    """The value of sparse component `T`, or none for an entity without it."""
    var addr = ecs_get_sparse_component(world, entity_id, comp_id)
    if addr == 0:
        return None
    return Pointer[T, origin](unsafe_from_address=Int(addr))


def ecs_remove_sparse_component(mut world: EcsWorld, entity_id: UInt64, comp_id: Int) -> Bool:
    if not ecs_is_alive(world, entity_id) or comp_id < 0 or comp_id >= MAX_COMPONENTS:
        return False
    var desc = world.comp_descs()[unsafe_offset=comp_id]
    if desc.storage_kind != STORAGE_SPARSE_SET or desc.sparse_pool_idx < 0:
        return False
    var idx = Int(entity_index(entity_id))
    var sp_i = Int(desc.sparse_pool_idx)
    if world.readers != 0 or sparse_pool_get(world.sparse_pools()[unsafe_offset=sp_i], idx) == 0:
        return False
    if _has_comp_callbacks(world, comp_id):
        _fire_observers_comp_id(world, comp_id, OBS_ON_REMOVE, entity_id)
        _fire_comp_lifecycle(world, comp_id, OBS_ON_REMOVE, entity_id)
        if not ecs_is_alive(world, entity_id):
            return False
    return sparse_pool_remove(world.sparse_pools()[unsafe_offset=sp_i], idx)


def _ensure_relations_init(mut world: EcsWorld, alloc_fn: AllocPagesFn, free_fn: FreePagesFn) -> Bool:
    if world.relations.edges_ptr != 0:
        return True
    var edge_cap = Int(world.max_entities) * 2
    if not relation_store_init(world.relations, alloc_fn, free_fn, Int(world.max_entities), edge_cap):
        return False
    # Register REL_ISA first so its rel_id == REL_ISA (1) matches the canonical constant!
    world.isa_rel_id = relation_register_type(
        world.relations,
        0x4953415F50524546,
        REL_FLAG_EXCLUSIVE | REL_FLAG_ON_DELETE_REMOVE,
    )
    world.childof_rel_id = relation_register_type(
        world.relations,
        0x4348494C444F46,
        REL_FLAG_EXCLUSIVE | REL_FLAG_ON_DELETE_REMOVE,
    )
    return True


@always_inline
def _find_isa_target(world: EcsWorld, entity_id: UInt64) -> UInt64:
    return _find_exclusive_target(world, entity_id, world.isa_rel_id if world.isa_rel_id != 0 else REL_ISA)


@always_inline
def _find_exclusive_target(world: EcsWorld, entity_id: UInt64, rel_id: UInt32) -> UInt64:
    """O(deg_out) lookup for the target of an exclusive (entity_id, rel_id, *) pair, or INVALID_ENTITY."""
    if world.relations.edges_ptr == 0:
        return INVALID_ENTITY
    var idx = Int(entity_index(entity_id))
    if idx <= 0 or idx >= Int(world.relations.max_entities):
        return INVALID_ENTITY
    var edges = world.relations.edges()
    var cur = Int(world.relations.src_heads()[unsafe_offset=idx])
    var steps = 0
    while cur >= 0 and steps < 1024:
        var ed = edges[unsafe_offset=cur]
        if ed.alive != 0 and ed.rel_id == rel_id and ed.source_entity == entity_id:
            return ed.target_entity
        cur = Int(ed.next_src_edge)
        steps += 1
    return INVALID_ENTITY


def ecs_register_relation(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    name_hash: UInt64,
    flags: UInt32 = REL_FLAG_ON_DELETE_REMOVE,
) -> UInt32:
    if not _ensure_relations_init(world, alloc_fn, free_fn):
        return 0
    return relation_register_type(world.relations, name_hash, flags)


@always_inline
def ecs_add_relation(
    mut world: EcsWorld,
    alloc_fn: AllocPagesFn,
    free_fn: FreePagesFn,
    source_entity: UInt64,
    rel_id: UInt32,
    target_entity: UInt64,
    payload_u32: UInt32 = 0,
) -> Bool:
    if not ecs_is_alive(world, source_entity) or not ecs_is_alive(world, target_entity):
        return False
    if world.relations.edges_ptr == 0:
        if not _ensure_relations_init(world, alloc_fn, free_fn):
            return False
    if world.relations.free_edge_head < 0 and world.relations.edge_used >= world.relations.edge_cap:
        if not relation_store_ensure_edge_cap(world.relations, alloc_fn, free_fn):
            return False
    return relation_add_pair(world.relations, source_entity, rel_id, target_entity, payload_u32)


def ecs_remove_relation(mut world: EcsWorld, source_entity: UInt64, rel_id: UInt32, target_entity: UInt64) -> Bool:
    return ecs_is_alive(world, source_entity) and relation_remove_pair(world.relations, source_entity, rel_id, target_entity)


@always_inline
def ecs_has_relation(world: EcsWorld, source_entity: UInt64, rel_id: UInt32, target_entity: UInt64) -> Bool:
    return ecs_is_alive(world, source_entity) and relation_has_pair(world.relations, source_entity, rel_id, target_entity)


def ecs_query_relation_targets(
    world: EcsWorld,
    source_entity: UInt64,
    rel_id: UInt32,
    out_targets: Pointer[UInt64, MutUntrackedOrigin],
    max_out: Int,
) -> Int:
    if not ecs_is_alive(world, source_entity):
        return 0
    return relation_collect_targets(world.relations, source_entity, rel_id, out_targets, max_out)


def ecs_query_relation_sources(
    world: EcsWorld,
    rel_id: UInt32,
    target_entity: UInt64,
    out_sources: Pointer[UInt64, MutUntrackedOrigin],
    max_out: Int,
) -> Int:
    if not ecs_is_alive(world, target_entity):
        return 0
    return relation_collect_sources(world.relations, rel_id, target_entity, out_sources, max_out)
